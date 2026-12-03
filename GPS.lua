local _, ns = ...

-- Path points come from movement and turning events, then get thrown away
-- unless the character actually went somewhere.
--
-- While traveling, a point is kept about every 2 seconds. In combat that
-- stretches to 3 seconds, because movement there is bursty. Stopping always
-- keeps a point, including when a fight starts mid-run. Releasing the mouse
-- after an out-of-combat arc can add one more point. PLAYER_STARTED_TURNING
-- is ignored. While standing, only a jump of about 40 yards is kept.

ns.GPS = {
	active = false,
	moving = false,
	onTaxi = false,
	activities = {},
	activityEvents = {},
	activeSpans = {},
	spanGen = {},
}

local Kind = ns.Kind
local TRAVEL_SECONDS = 2
local COMBAT_SECONDS = 3
local STEP_YARDS = 3
local STOP_YARDS = 2
local JUMP_YARDS = 40
local CORNER_FACING = 0.35
local InstanceByType = {
	party = ns.Instance.PARTY,
	raid = ns.Instance.RAID,
	pvp = ns.Instance.PVP,
	arena = ns.Instance.ARENA,
	scenario = ns.Instance.SCENARIO,
}

local function Notify()
	if ns.OnDataChanged then
		ns.OnDataChanged()
	end
end

local function IsHearthSpell(spellID)
	if spellID == 8690 or spellID == 556 then
		return true
	end
	if not spellID or not C_Spell or not C_Spell.GetSpellInfo then
		return false
	end
	local info = C_Spell.GetSpellInfo(spellID)
	local name = info and info.name
	return type(name) == "string" and string.find(name, "Hearth", 1, true) ~= nil
end

local function IsPlainNumber(value)
	if type(value) ~= "number" then
		return false
	end
	-- Combat can hand back a secret number. type() still says "number", and any
	-- compare or arithmetic on it errors while this addon is tainted.
	if issecretvalue and issecretvalue(value) then
		return false
	end
	return true
end

-- UnitIsAFK / IsMounted / UnitOnTaxi can return a secret boolean. `secret and true`
-- is a boolean test and throws while Zipper is tainted.
local function PlainBool(value, fallback)
	if issecretvalue and issecretvalue(value) then
		if fallback == nil then
			return nil
		end
		return fallback and true or false
	end
	if value == nil then
		if fallback == nil then
			return nil
		end
		return fallback and true or false
	end
	return value and true or false
end

local function PlainString(value)
	if type(value) ~= "string" then
		return nil
	end
	if issecretvalue and issecretvalue(value) then
		return nil
	end
	if value == "" then
		return nil
	end
	return value
end

local function SpellName(spellID)
	if not IsPlainNumber(spellID) or not C_Spell or not C_Spell.GetSpellInfo then
		return nil
	end
	local info = C_Spell.GetSpellInfo(spellID)
	local name = info and info.name
	if type(name) ~= "string" then
		return nil
	end
	if issecretvalue and issecretvalue(name) then
		return nil
	end
	if name == "" then
		return nil
	end
	return name
end

function ns.GPS:PlainNumber(value)
	return IsPlainNumber(value)
end

function ns.GPS:PlainBool(value, fallback)
	return PlainBool(value, fallback)
end

function ns.GPS:SpellName(spellID)
	return SpellName(spellID)
end

function ns.GPS:AuraIndexSecret(index)
	-- GetBuffDataByIndex throws while auras are secret and the caller is tainted.
	-- The predicate is safe. inCombat is the fallback when that API is missing.
	if C_Secrets and C_Secrets.ShouldUnitAuraIndexBeSecret then
		local secret = PlainBool(C_Secrets.ShouldUnitAuraIndexBeSecret("player", index))
		if secret == nil then
			return true
		end
		return secret
	end
	return self.inCombat and true or false
end

local CAMPFIRE_AURA = 1283391

local PLAYER_UNIT_EVENTS = {
	UNIT_AURA = true,
	UNIT_SPELLCAST_START = true,
	UNIT_SPELLCAST_STOP = true,
	UNIT_SPELLCAST_FAILED = true,
	UNIT_SPELLCAST_INTERRUPTED = true,
	UNIT_SPELLCAST_SUCCEEDED = true,
	UNIT_SPELLCAST_CHANNEL_START = true,
	UNIT_SPELLCAST_CHANNEL_STOP = true,
}

function ns.GPS:PlayerAura(spellID)
	local aura = C_UnitAuras.GetPlayerAuraBySpellID(spellID)
	if not aura or (issecretvalue and issecretvalue(aura)) then
		return nil
	end
	return aura
end

-- Skip duration/stack-only aura ticks; Rest and Meal only react to added,
-- removed, or full-update aura changes.
function ns.GPS:AuraChanged(updateInfo)
	if type(updateInfo) ~= "table" or (issecretvalue and issecretvalue(updateInfo)) then
		return true
	end
	local full = PlainBool(updateInfo.isFullUpdate)
	if full == nil or full then
		return true
	end
	local added = updateInfo.addedAuras
	if added ~= nil then
		if (issecretvalue and issecretvalue(added)) or type(added) ~= "table" or #added > 0 then
			return true
		end
	end
	local removed = updateInfo.removedAuraInstanceIDs
	if removed ~= nil then
		if (issecretvalue and issecretvalue(removed)) or type(removed) ~= "table" or #removed > 0 then
			return true
		end
	end
	return false
end

-- Single buff pass shared by Rest and Meal during a UNIT_AURA dispatch.
function ns.GPS:ReadBuffSignals()
	local cached = self.auraScan
	if cached then
		return cached[1], cached[2], cached[3], cached[4]
	end
	local camp, sleep, earned, meal = false, false, false, false
	if self:AuraIndexSecret(1) then
		return nil
	end
	if C_UnitAuras and C_UnitAuras.GetPlayerAuraBySpellID and self:PlayerAura(CAMPFIRE_AURA) then
		camp = true
	end
	if C_UnitAuras and C_UnitAuras.GetBuffDataByIndex then
		for i = 1, 40 do
			if self:AuraIndexSecret(i) then
				return nil
			end
			local aura = C_UnitAuras.GetBuffDataByIndex("player", i)
			if not aura then
				break
			end
			if issecretvalue and issecretvalue(aura) then
				return nil
			end
			local name = aura.name
			local spellID = aura.spellId
			if issecretvalue and issecretvalue(name) then
				name = nil
			end
			if not IsPlainNumber(spellID) then
				spellID = nil
			end
			local which, ready = ns.RestSignal(name, spellID)
			if which == "sleep" then
				-- Well-Rested is ready=true only. A future non-ready sleep aura would
				-- mean real proximity; do not treat lingering earned rest as in-bag.
				if ready then
					earned = true
				else
					sleep = true
				end
			elseif which == "camp" then
				if ready then
					earned = true
				else
					camp = true
				end
			end
			if not meal and ns.MealSignal(name) then
				meal = true
			end
		end
	end
	if self.auraScanArmed then
		self.auraScan = { camp, sleep, earned, meal }
	end
	return camp, sleep, earned, meal
end

-- Activities/index.xml registers stateful standing-still detectors here.
-- Shared span lifecycle keeps AFK suppression, Idle clearing, and grace timers
-- in one place instead of repeating them per activity.
function ns.GPS:RegisterActivity(activity)
	if type(activity) ~= "table" or type(activity.id) ~= "string" then
		return
	end
	self.activities[#self.activities + 1] = activity
	if type(activity.events) == "table" then
		for i = 1, #activity.events do
			local ev = activity.events[i]
			local list = self.activityEvents[ev]
			if not list then
				list = {}
				self.activityEvents[ev] = list
			end
			list[#list + 1] = activity
		end
	end
end

function ns.GPS:NotifyActivities(method, ...)
	local list = self.activities
	for i = 1, #list do
		local fn = list[i][method]
		if fn then
			fn(list[i], self, ...)
		end
	end
end

function ns.GPS:DispatchActivityEvent(event, ...)
	local list = self.activityEvents[event]
	if not list then
		return
	end
	for i = 1, #list do
		local fn = list[i].OnEvent
		if fn then
			fn(list[i], self, event, ...)
		end
	end
end

function ns.GPS:ClearStill()
	self:NotifyActivities("OnClearStill")
end

function ns.GPS:SpanActive(kind)
	return self.activeSpans[kind] == true
end

function ns.GPS:AnyActivityBlocksAFK()
	for kind in pairs(self.activeSpans) do
		local spec = ns.EventSpec and ns.EventSpec[kind]
		if spec and spec.blocksAFK then
			return true
		end
	end
	return false
end

function ns.GPS:AnyActivityBlocksIdle()
	for kind in pairs(self.activeSpans) do
		local spec = ns.EventSpec and ns.EventSpec[kind]
		if spec and spec.blocksIdle then
			return true
		end
	end
	return false
end

function ns.GPS:BeginSpan(kind)
	if not ns.Config:WantsKind(kind) then
		return false
	end
	self.spanGen[kind] = (self.spanGen[kind] or 0) + 1
	if self.activeSpans[kind] then
		return true
	end
	local spec = ns.EventSpec and ns.EventSpec[kind]
	self:ClearStill()
	if spec and spec.blocksAFK and self.afk then
		self.afk = false
		self:Mark(Kind.AFK_END, 0)
	end
	self.activeSpans[kind] = true
	self:Mark(kind, 0)
	return true
end

function ns.GPS:EndSpan(kind)
	self.spanGen[kind] = (self.spanGen[kind] or 0) + 1
	if not self.activeSpans[kind] then
		return false
	end
	self.activeSpans[kind] = nil
	self:Mark(kind, 1)
	self:ClearStill()
	self:SyncAFK()
	return true
end

function ns.GPS:ScheduleEndSpan(kind, seconds, keepGoing)
	if not self.activeSpans[kind] then
		return
	end
	self.spanGen[kind] = (self.spanGen[kind] or 0) + 1
	local gen = self.spanGen[kind]
	if C_Timer and C_Timer.After then
		C_Timer.After(seconds, function()
			if self.active and self.activeSpans[kind] and self.spanGen[kind] == gen then
				if keepGoing and keepGoing() then
					return
				end
				self:EndSpan(kind)
			end
		end)
	else
		self:EndSpan(kind)
	end
end

function ns.GPS:ReadPosition()
	local mapID = C_Map.GetBestMapForUnit("player")
	if not mapID then
		return nil
	end
	local first, second = C_Map.GetPlayerMapPosition(mapID, "player")
	local x, y
	if type(first) == "number" then
		x, y = first, second
	elseif first then
		x, y = first.x, first.y
	end
	if not IsPlainNumber(x) or not IsPlainNumber(y) then
		return nil
	end
	if x <= 0 and y <= 0 then
		return nil
	end
	return mapID, x, y
end

function ns.GPS:StillPlanted(minYards)
	if not self.lastMap or not IsPlainNumber(self.lastWorldX) or not IsPlainNumber(self.lastWorldY) or self.lastInstance == nil then
		return false
	end
	if not UnitPosition then
		return false
	end
	local px, py, _, instance = UnitPosition("player")
	if not IsPlainNumber(px) or not IsPlainNumber(py) or (issecretvalue and issecretvalue(instance)) or instance ~= self.lastInstance then
		return false
	end
	local dx = px - self.lastWorldX
	local dy = py - self.lastWorldY
	return (dx * dx + dy * dy) < (minYards * minYards)
end

function ns.GPS:FarEnough(mapID, x, y, minYards)
	if not self.lastMap or mapID ~= self.lastMap then
		return true
	end
	local px, py, _, instance = UnitPosition("player")
	if IsPlainNumber(px) and IsPlainNumber(py) and IsPlainNumber(self.lastWorldX) and not (issecretvalue and issecretvalue(instance)) and instance == self.lastInstance then
		local dx = px - self.lastWorldX
		local dy = py - self.lastWorldY
		return (dx * dx + dy * dy) >= (minYards * minYards)
	end
	local dx = x - (self.lastNormX or x)
	local dy = y - (self.lastNormY or y)
	local minNorm = 0.003
	if minYards <= STOP_YARDS then
		minNorm = 0.0005
	elseif minYards <= STEP_YARDS then
		minNorm = 0.0008
	elseif minYards >= JUMP_YARDS then
		minNorm = 0.008
	end
	return (dx * dx + dy * dy) >= (minNorm * minNorm)
end

function ns.GPS:NoteSampled()
	self.lastSampleAt = GetTime()
end

function ns.GPS:Due(seconds)
	if not self.lastSampleAt then
		return true
	end
	return (GetTime() - self.lastSampleAt) >= seconds
end

function ns.GPS:RememberWorld()
	local px, py, _, instance = UnitPosition("player")
	if IsPlainNumber(px) and IsPlainNumber(py) and not (issecretvalue and issecretvalue(instance)) then
		self.lastWorldX = px
		self.lastWorldY = py
		self.lastInstance = instance
	end
	if GetPlayerFacing then
		local facing = GetPlayerFacing()
		if IsPlainNumber(facing) then
			self.lastFacing = facing
		end
	end
end

function ns.GPS:IsGhost()
	if not UnitIsGhost then
		return false
	end
	return PlainBool(UnitIsGhost("player"), self.ghost) == true
end

function ns.GPS:SyncGhost()
	local ghost = self:IsGhost()
	if self.ghostReady and ghost == self.ghost then
		return
	end
	local changed = self.ghostReady and ghost ~= self.ghost
	self.ghost = ghost
	self.ghostReady = true
	if changed then
		self:ConsiderSample(0, true)
	end
end

function ns.GPS:TravelMode()
	if self.ghost then
		return ns.Travel.GHOST
	end
	if self.onTaxi then
		return ns.Travel.FLIGHT
	end
	if self.mounted then
		return ns.Travel.MOUNT
	end
	return ns.Travel.FOOT
end

function ns.GPS:SpeedPercent()
	if not GetUnitSpeed then
		return self.lastSpeed or 100
	end
	local current = GetUnitSpeed("player")
	if not IsPlainNumber(current) then
		return self.lastSpeed or 100
	end
	-- GetUnitSpeed's second return (run) already includes mounts and buffs, so
	-- dividing by it always gave 100%. Scale against base ground speed (7 yd/s).
	local base = (IsPlainNumber(BASE_MOVEMENT_SPEED) and BASE_MOVEMENT_SPEED > 0) and BASE_MOVEMENT_SPEED or 7
	local pct = math.floor((current / base) * 100 + 0.5)
	if pct < 0 then
		pct = 0
	elseif pct > 1000 then
		pct = 1000
	end
	self.lastSpeed = pct
	return pct
end

function ns.GPS:NoteReach()
	local session = ns.DB.session
	if not session or not UnitPosition then
		return
	end
	local px, py, _, instance = UnitPosition("player")
	if not IsPlainNumber(px) or not IsPlainNumber(py) or (issecretvalue and issecretvalue(instance)) then
		return
	end
	if not IsPlainNumber(session.ax) or not IsPlainNumber(session.ay) or session.ai == nil then
		session.ax = px
		session.ay = py
		session.ai = instance
		if type(session.reach) ~= "number" then
			session.reach = 0
		end
		return
	end
	if instance ~= session.ai then
		local far = ns.QUIET_YARDS or 250
		if (session.reach or 0) < far then
			session.reach = far
		end
		return
	end
	local dx = px - session.ax
	local dy = py - session.ay
	local dist = math.sqrt((dx * dx) + (dy * dy))
	if dist > (session.reach or 0) then
		session.reach = math.floor(dist + 0.5)
	end
end

function ns.GPS:ConsiderSample(minYards, force)
	local mapID, x, y = self:ReadPosition()
	if not mapID then
		return false
	end
	self:NoteReach()
	if not force and not self:FarEnough(mapID, x, y, minYards) then
		return false
	end
	local now = ns.DB:Now()
	local stored = ns.DB:AddSample(mapID, x, y, now, self:TravelMode(), self:SpeedPercent())
	self.lastMap = mapID
	self.lastNormX = x
	self.lastNormY = y
	self:RememberWorld()
	if stored then
		self:NoteSampled()
		Notify()
	end
	return stored
end

function ns.GPS:SampleClock()
	local seconds = TRAVEL_SECONDS
	if self.inCombat and not self.onTaxi then
		seconds = COMBAT_SECONDS
	end
	if not self:Due(seconds) then
		return false
	end
	return self:ConsiderSample(STEP_YARDS, false)
end

function ns.GPS:Mark(kind, extra)
	return self:MarkAt(kind, extra, ns.DB:Now())
end

function ns.GPS:MarkAt(kind, extra, when)
	if not ns.Config:WantsKind(kind) then
		return true
	end
	if type(when) ~= "number" then
		when = ns.DB:Now()
	end
	self:ConsiderSample(0, true)
	local mapID, x, y = self:ReadPosition()
	if not mapID then
		return false
	end
	ns.DB:AddEvent(kind, mapID, x, y, when, extra or 0)
	Notify()
	return true
end

-- For events that still matter when ReadPosition returns nil (such as kills,
-- boss kills, deaths, level-ups, and quests inside instances): use live coords
-- when available, else store mapID 0 so charts and company count them without
-- dropping fake pins on the open-world map.
function ns.GPS:MarkOrUnplaced(kind, extra, when)
	self:SyncInstance()
	if self:MarkAt(kind, extra, when) then
		return true
	end
	if type(when) ~= "number" then
		when = ns.DB:Now()
	end
	if not ns.DB:AddEvent(kind, 0, 0, 0, when, extra or 0) then
		return false
	end
	Notify()
	return true
end

-- For non-map state transitions (such as role changes inside instances where
-- ReadPosition returns nil): attach live coords when available, else last known.
function ns.GPS:MarkAny(kind, extra, when)
	if not ns.Config:WantsKind(kind) then
		return true
	end
	if type(when) ~= "number" then
		when = ns.DB:Now()
	end
	local mapID, x, y = self:ReadPosition()
	if not mapID then
		mapID = self.lastMap or 0
		x = self.lastNormX or 0
		y = self.lastNormY or 0
	end
	ns.DB:AddEvent(kind, mapID, x, y, when, extra or 0)
	Notify()
	return true
end

function ns.GPS:ReadRole()
	if C_SpecializationInfo and C_SpecializationInfo.IsInitialized then
		if not PlainBool(C_SpecializationInfo.IsInitialized(), false) then
			return nil
		end
	end
	-- Trust explicit TANK or HEALER group role; NONE or DAMAGER may just be a default.
	if UnitGroupRolesAssigned then
		local assigned = UnitGroupRolesAssigned("player")
		if type(assigned) == "string" and not (issecretvalue and issecretvalue(assigned)) then
			if assigned == "TANK" then
				return ns.Role.TANK
			elseif assigned == "HEALER" then
				return ns.Role.HEALER
			end
		end
	end
	local classFile, classID
	if UnitClass then
		local _
		_, classFile, classID = UnitClass("player")
	end
	-- Fall back to active specialization / dominant talent tree.
	if C_SpecializationInfo and C_SpecializationInfo.GetSpecializationInfo then
		local specIndex = C_SpecializationInfo.GetSpecialization and C_SpecializationInfo.GetSpecialization() or nil
		if IsPlainNumber(specIndex) and specIndex > 0 then
			local _, _, _, _, role = C_SpecializationInfo.GetSpecializationInfo(specIndex)
			if type(role) == "string" and not (issecretvalue and issecretvalue(role)) then
				local parsed = ns.RoleFromString(role)
				if parsed ~= ns.Role.NONE then
					return parsed
				end
			end
		end
		local isTalentTab = GetSpecializationSystem
			and Enum
			and Enum.SpecializationSystem
			and GetSpecializationSystem() == Enum.SpecializationSystem.TalentTab
		local numSpecs = (isTalentTab and IsPlainNumber(classID) and C_SpecializationInfo.GetNumSpecializationsForClassID)
			and C_SpecializationInfo.GetNumSpecializationsForClassID(classID)
			or 0
		if IsPlainNumber(numSpecs) and numSpecs > 0 then
			local bestPoints, bestRole, tied = 0, ns.Role.NONE, false
			for i = 1, numSpecs do
				local _, _, _, _, role, _, pointsSpent = C_SpecializationInfo.GetSpecializationInfo(i)
				if IsPlainNumber(pointsSpent) and pointsSpent > 0 then
					if type(role) == "string" and not (issecretvalue and issecretvalue(role)) then
						local parsed = ns.RoleFromString(role)
						if parsed ~= ns.Role.NONE then
							if pointsSpent > bestPoints then
								bestPoints = pointsSpent
								bestRole = parsed
								tied = false
							elseif pointsSpent == bestPoints and parsed ~= bestRole then
								tied = true
							end
						end
					end
				end
			end
			if bestRole ~= ns.Role.NONE and not tied then
				return bestRole
			end
		end
	end
	-- Pure DPS classes are always DPS even before talents unlock.
	if type(classFile) == "string" and not (issecretvalue and issecretvalue(classFile)) and ns.PureDamageClass[classFile] then
		return ns.Role.DAMAGER
	end
	return ns.Role.NONE
end

function ns.GPS:SyncRole()
	local session = ns.DB:Current()
	if not session then
		return
	end
	local role = self:ReadRole()
	if role == nil then
		return
	end
	if self.roleReady ~= true then
		if self.continued then
			local lastRole = ns.DB:LastSessionRole(session)
			if lastRole == nil then
				session.role = role
			elseif lastRole ~= role then
				self:MarkAny(Kind.ROLE, role)
			end
		else
			session.role = role
		end
		self.role = role
		self.roleReady = true
		return
	end
	if role == self.role then
		return
	end
	self.role = role
	self:MarkAny(Kind.ROLE, role)
end

function ns.GPS:ReadInstance()
	local inside, kind = IsInInstance()
	if not inside or kind == nil or kind == "none" then
		return nil
	end
	return InstanceByType[kind] or ns.Instance.OTHER
end

function ns.GPS:ReadInstanceID()
	if not GetInstanceInfo then
		return 0
	end
	local _, _, _, _, _, _, _, instanceID = GetInstanceInfo()
	if not IsPlainNumber(instanceID) or instanceID < 0 then
		return 0
	end
	return instanceID
end

function ns.GPS:InstanceExtra(inst)
	inst = inst or self:ReadInstance()
	if not inst then
		return nil
	end
	return ns.DB:PackInstance(inst, self:ReadInstanceID())
end

function ns.GPS:ReconcileInstance()
	local inst = self:ReadInstance()
	local extra = inst and self:InstanceExtra(inst) or nil
	self.instance = inst
	self.instanceExtra = extra
	self.instanceReady = true
	local kind, doorExtra, session = ns.DB:LastInstanceDoor()
	if kind == Kind.INSTANCE_ENTER and session and session ~= ns.DB.session then
		ns.DB:CloseInstance(session, doorExtra)
		kind, doorExtra, session = ns.DB:LastInstanceDoor()
	end
	local openHere = kind == Kind.INSTANCE_ENTER and session == ns.DB.session
	if inst and not openHere then
		self:MarkAny(Kind.INSTANCE_ENTER, extra)
	elseif not inst and openHere then
		self:MarkAny(Kind.INSTANCE_LEAVE, doorExtra)
	end
	if inst == ns.Instance.RAID then
		self:RequestRaidLockout()
	end
end

function ns.GPS:RequestRaidLockout(delay)
	if self.instance ~= ns.Instance.RAID or not RequestRaidInfo then
		return
	end
	local now = GetTime and GetTime() or 0
	if not delay and self.lastRaidInfoAt and (now - self.lastRaidInfoAt) < 10 then
		return
	end
	local function ask()
		if not self.active or self.instance ~= ns.Instance.RAID then
			return
		end
		self.lastRaidInfoAt = GetTime and GetTime() or 0
		RequestRaidInfo()
	end
	if delay and C_Timer and C_Timer.After then
		C_Timer.After(delay, ask)
	else
		ask()
	end
end

function ns.GPS:SyncRaidLockout()
	if self.instance ~= ns.Instance.RAID or not GetInstanceInfo or not GetNumSavedInstances or not GetSavedInstanceInfo then
		return
	end
	local instName, _, difficultyID, _, _, _, _, instanceID = GetInstanceInfo()
	if not IsPlainNumber(instanceID) or instanceID <= 0 then
		return
	end
	if not IsPlainNumber(difficultyID) or difficultyID <= 0 then
		difficultyID = nil
	end
	instName = PlainString(instName)
	local count = GetNumSavedInstances()
	if not IsPlainNumber(count) or count <= 0 then
		return
	end
	for i = 1, count do
		local savedName, lockoutId, _, savedDiff, locked, _, mostSig, _, _, _, _, _, _, savedMapID = GetSavedInstanceInfo(i)
		if PlainBool(locked, false) and IsPlainNumber(lockoutId) and lockoutId > 0 then
			local mapMatched = (IsPlainNumber(savedMapID) and savedMapID == instanceID)
				or (not IsPlainNumber(savedMapID) and instName and PlainString(savedName) == instName)
			local diffMatched = not difficultyID or not IsPlainNumber(savedDiff) or savedDiff <= 0 or savedDiff == difficultyID
			if mapMatched and diffMatched then
				local key = (IsPlainNumber(mostSig) and mostSig > 0)
					and (tostring(mostSig) .. ":" .. tostring(lockoutId))
					or tostring(lockoutId)
				if ns.DB:NoteRaidLockout(instanceID, key, ns.DB:Now()) then
					Notify()
				end
				return
			end
		end
	end
end

function ns.GPS:SyncInstance()
	local inst = self:ReadInstance()
	if not self.instanceReady then
		self:ReconcileInstance()
		return
	end
	local extra = inst and self:InstanceExtra(inst) or nil
	if inst == self.instance then
		if not inst then
			return
		end
		local _, prevID = ns.DB:ReadInstance(self.instanceExtra)
		local _, nextID = ns.DB:ReadInstance(extra)
		if nextID == 0 or nextID == prevID then
			return
		end
		if prevID == 0 then
			self.instanceExtra = extra
			if ns.DB:UpdateOpenInstanceExtra(extra) then
				Notify()
			end
			if inst == ns.Instance.RAID then
				self:RequestRaidLockout()
			end
			return
		end
	end
	local prevInst = self.instance
	if prevInst then
		self:MarkAny(Kind.INSTANCE_LEAVE, self.instanceExtra or prevInst)
	end
	self.instance = inst
	self.instanceExtra = extra
	if prevInst == ns.Instance.PVP or prevInst == ns.Instance.ARENA then
		self:ResolvePendingDeathRecaps(false)
	end
	if inst then
		self:MarkAny(Kind.INSTANCE_ENTER, self.instanceExtra)
		if inst == ns.Instance.RAID then
			self:RequestRaidLockout(1)
		end
	end
end

function ns.GPS:OnBossKill(encounterID)
	self:SyncInstance()
	if not IsPlainNumber(encounterID) or encounterID < 0 then
		encounterID = 0
	end
	local now = GetTime and GetTime() or ns.DB:Now()
	-- Bosses can fire both ENCOUNTER_END (success=1) and BOSS_KILL; dedupe
	-- within a short window so a single kill is never recorded twice.
	if self.lastBossAt then
		local age = now - self.lastBossAt
		if encounterID > 0 and self.lastBossID == encounterID and age < 10 then
			return
		end
		if encounterID == 0 and age < 3 then
			return
		end
	end
	self.lastBossID = encounterID
	self.lastBossAt = now
	self:MarkOrUnplaced(Kind.BOSS, encounterID)
	if self.instance == ns.Instance.RAID then
		self:RequestRaidLockout(1.5)
	end
end

function ns.GPS:SyncTaxi()
	local taxi = PlainBool(UnitOnTaxi("player"))
	if taxi == nil then
		return
	end
	if self.taxiReady ~= true then
		self.onTaxi = taxi
		if self.continued or not taxi then
			self.taxiReady = true
			return
		end
		if self:Mark(Kind.FLIGHT_START, 0) then
			self.taxiReady = true
		end
		return
	end
	if taxi == self.onTaxi then
		return
	end
	self.onTaxi = taxi
	self:NotifyActivities("OnTaxi", taxi)
	self:Mark(taxi and Kind.FLIGHT_START or Kind.FLIGHT_END, 0)
end

function ns.GPS:SyncMount()
	local mounted = PlainBool(IsMounted())
	if mounted == nil then
		return
	end
	if self.mountReady ~= true then
		self.mounted = mounted
		self.mountReady = true
		return
	end
	if mounted == self.mounted then
		return
	end
	self.mounted = mounted
	self:NotifyActivities("OnMount", mounted)
	self:Mark(mounted and Kind.MOUNT or Kind.DISMOUNT, 0)
end

function ns.GPS:SyncAFK()
	local afk = PlainBool(UnitIsAFK("player"))
	if afk == nil then
		return
	end
	if self:AnyActivityBlocksAFK() then
		if self.afk then
			self.afk = false
			self:Mark(Kind.AFK_END, 0)
		end
		self.afkReady = true
		return
	end
	if self.afkReady ~= true then
		self.afk = afk
		if self.continued or not afk then
			self.afkReady = true
			return
		end
		if self:Mark(Kind.AFK_START, 0) then
			self.afkReady = true
		end
		return
	end
	if afk == self.afk then
		return
	end
	self.afk = afk
	self:Mark(afk and Kind.AFK_START or Kind.AFK_END, 0)
end

function ns.GPS:OnStopTurning()
	if self.inCombat or (not self.moving and not self.onTaxi) then
		return
	end
	if GetPlayerFacing and self.lastFacing then
		local facing = GetPlayerFacing()
		if IsPlainNumber(facing) and IsPlainNumber(self.lastFacing) then
			local delta = math.abs(facing - self.lastFacing)
			if delta > math.pi then
				delta = (math.pi * 2) - delta
			end
			if delta < CORNER_FACING then
				return
			end
		end
	end
	self:ConsiderSample(STEP_YARDS, false)
end

function ns.GPS:OnCombat(entered)
	local was = self.inCombat and true or false
	self.inCombat = entered and true or false
	if was == self.inCombat then
		return
	end
	self:NotifyActivities("OnCombat", self.inCombat)
	if self.moving or self.onTaxi then
		self:ConsiderSample(STEP_YARDS, false)
	end
end

function ns.GPS:OnConfirmSummon()
	self.summonUntil = ns.DB:Now() + 120
	local px, py, _, instance = UnitPosition("player")
	if IsPlainNumber(px) and IsPlainNumber(py) and not (issecretvalue and issecretvalue(instance)) then
		self.summonX, self.summonY, self.summonInstance = px, py, instance
	else
		self.summonX = nil
	end
	self.summonMap = C_Map.GetBestMapForUnit("player")
	self.summonerName = nil
	if C_SummonInfo and C_SummonInfo.GetSummonConfirmSummoner then
		local name = C_SummonInfo.GetSummonConfirmSummoner()
		if type(name) == "string" and not (issecretvalue and issecretvalue(name)) and name ~= "" then
			self.summonerName = name
		end
	end
end

function ns.GPS:CheckSummon()
	if not self.summonUntil then
		return
	end
	local now = ns.DB:Now()
	if now > self.summonUntil then
		self.summonUntil = nil
		self.summonerName = nil
		return
	end
	if self.hearthUntil and now < self.hearthUntil then
		return
	end
	if self:IsGhost() then
		return
	end
	if PlainBool(UnitOnTaxi("player")) == true then
		return
	end

	local jumped = false
	local px, py, _, instance = UnitPosition("player")
	if IsPlainNumber(px) and IsPlainNumber(py) and IsPlainNumber(self.summonX) and IsPlainNumber(self.summonY) and not (issecretvalue and issecretvalue(instance)) and instance == self.summonInstance then
		local dx = px - self.summonX
		local dy = py - self.summonY
		jumped = (dx * dx + dy * dy) >= (80 * 80)
	else
		local mapID = C_Map.GetBestMapForUnit("player")
		jumped = mapID and self.summonMap and mapID ~= self.summonMap
	end
	if jumped then
		self.summonUntil = nil
		self:Mark(Kind.SUMMON, 0)
		if self.summonerName then
			ns.DB:NoteSummoner(self.summonerName, ns.DB:Now())
			self.summonerName = nil
		end
	end
end

function ns.GPS:OnTrainer()
	if self.trainerSeen then
		return
	end
	self.trainerSeen = true
	local trainerType = 0
	if C_Trainer and C_Trainer.GetTrainerType then
		local value = C_Trainer.GetTrainerType()
		if IsPlainNumber(value) then
			trainerType = value
		end
	end
	local profession = 0
	local trades = Enum and Enum.TrainerType and Enum.TrainerType.Tradeskills
	if trainerType == trades and GetTrainerServiceSkillLine then
		local line = GetTrainerServiceSkillLine(1)
		if type(line) == "string" and not (issecretvalue and issecretvalue(line)) then
			profession = ns.ProfessionId(line)
		end
	end
	self:Mark(Kind.TRAINER, ns.DB:PackTrainer(trainerType, profession))
end

function ns.GPS:TargetClassification()
	if not UnitExists or not UnitExists("target") or not UnitClassification then
		return nil
	end
	local class = UnitClassification("target")
	if not class or (issecretvalue and issecretvalue(class)) then
		return nil
	end
	return class
end

function ns.GPS:TargetIsElite()
	local class = self:TargetClassification()
	return class == "elite" or class == "rareelite" or class == "worldboss"
end

function ns.GPS:TargetIsRare()
	local class = self:TargetClassification()
	return class == "rare" or class == "rareelite"
end

local function PlayerInfoForGuid(guid, fallbackName)
	local info = {}
	if type(guid) == "string" and guid:sub(1, 7) == "Player-" and GetPlayerInfoByGUID then
		local _, englishClass, _, _, _, name, second = GetPlayerInfoByGUID(guid)
		englishClass = PlainString(englishClass)
		name = PlainString(name)
		second = PlainString(second)
		if englishClass then
			info.c = englishClass
		end
		if name then
			info.fn = name
			if second then
				info.sn = second
				if RegionalUniqueNamesEnabled and RegionalUniqueNamesEnabled() then
					info.n = name .. " " .. second
				else
					local home = GetRealmName and PlainString(GetRealmName())
					if home and second == home then
						info.n = name
					else
						info.n = name .. "-" .. second
					end
				end
			else
				info.n = name
			end
		end
	end
	if not info.n then
		local fb = PlainString(fallbackName)
		if fb then
			info.n = fb
		end
	end
	-- Supplement class from live target/mouseover if GUID matches and wasn't cached yet.
	if not info.c and type(guid) == "string" and UnitGUID and UnitClass then
		local tGuid = PlainString(UnitGUID("target"))
		if tGuid == guid then
			local _, cls = UnitClass("target")
			info.c = PlainString(cls)
		end
	end
	return info
end

local function ParseRecapID()
	if not C_DeathRecap or not C_DeathRecap.GetRecapLink then
		return nil
	end
	local link = PlainString(C_DeathRecap.GetRecapLink())
	if not link then
		return nil
	end
	local id = link:match("death:(%d+)")
	return id and tonumber(id) or nil
end

local function ReadRecapKillingBlow(recapID)
	if not C_DeathRecap or not C_DeathRecap.GetRecapEvents then
		return nil, false
	end
	if C_DeathRecap.HasRecapEvents then
		local has = PlainBool(C_DeathRecap.HasRecapEvents(recapID))
		if has == false then
			return nil, false
		end
	end
	local ok, events = pcall(C_DeathRecap.GetRecapEvents, recapID)
	if not ok or type(events) ~= "table" then
		return nil, false
	end
	if (issecretvalue and issecretvalue(events)) or (canaccesstable and not canaccesstable(events)) then
		return nil, true
	end
	local blow = events[1]
	if type(blow) ~= "table" then
		return nil, false
	end
	if (issecretvalue and issecretvalue(blow)) or (canaccesstable and not canaccesstable(blow)) then
		return nil, true
	end
	local hideCaster = PlainBool(blow.hideCaster, false)
	if hideCaster then
		return nil, false
	end
	local rawGuid = blow.sourceGUID
	local guidSecret = (issecretvalue and issecretvalue(rawGuid)) and true or false
	local sourceGUID = guidSecret and nil or PlainString(rawGuid)
	local sourceName = PlainString(blow.sourceName)
	local spellID = IsPlainNumber(blow.spellId) and blow.spellId or 0
	return {
		guid = sourceGUID,
		guidSecret = guidSecret,
		name = sourceName,
		spellID = spellID,
	}, guidSecret
end

function ns.GPS:CurrentMapID()
	if C_Map and C_Map.GetBestMapForUnit then
		local mapID = C_Map.GetBestMapForUnit("player")
		if IsPlainNumber(mapID) and mapID > 0 then
			return mapID
		end
	end
	return self.lastMap or 0
end

function ns.GPS:IsInPvPMatch()
	if C_PvP and C_PvP.IsMatchActive and PlainBool(C_PvP.IsMatchActive(), false) then
		return true
	end
	local inst = self.instance or self:ReadInstance()
	return inst == ns.Instance.PVP or inst == ns.Instance.ARENA
end

function ns.GPS:QueuePendingDeathRecap(recapID, name, spellID, now, mapID)
	self.pendingDeathRecaps = self.pendingDeathRecaps or {}
	local list = self.pendingDeathRecaps
	if #list >= 20 then
		table.remove(list, 1)
	end
	list[#list + 1] = {
		id = recapID,
		name = name,
		spellID = spellID or 0,
		t = now,
		map = mapID or 0,
	}
end

function ns.GPS:CheckPvPDeath(now, retried)
	if not ns.Config:Enabled("pvp") then
		return
	end
	local blow, wasSecret = ReadRecapKillingBlow(nil)
	if not blow and not wasSecret then
		if not retried and C_Timer and C_Timer.After then
			C_Timer.After(0.25, function()
				if self.active then
					self:CheckPvPDeath(now, true)
				end
			end)
		end
		return
	end
	local me = UnitGUID and PlainString(UnitGUID("player")) or nil
	local mapID = self:CurrentMapID()
	if blow and blow.guid then
		if blow.guid:sub(1, 7) == "Player-" and blow.guid ~= me then
			local info = PlayerInfoForGuid(blow.guid, blow.name)
			if ns.DB:NoteRivalDeath(blow.guid, info, now, mapID, blow.spellID) then
				Notify()
			end
		end
		return
	end
	-- Inside an active PvP match, DeathRecap fields can be secret until match end.
	-- Stash the recapID / sourceName and resolve once PVP_MATCH_COMPLETE fires.
	if (wasSecret or (blow and blow.guidSecret) or (blow and blow.name)) and self:IsInPvPMatch() then
		self:QueuePendingDeathRecap(ParseRecapID(), blow and blow.name or nil, blow and blow.spellID or 0, now, mapID)
	end
end

function ns.GPS:ResolvePendingDeathRecaps(fromMatchComplete)
	local list = self.pendingDeathRecaps
	if type(list) ~= "table" or #list == 0 then
		return
	end
	self.pendingDeathRecaps = nil
	if not ns.Config:Enabled("pvp") then
		return
	end
	local me = UnitGUID and PlainString(UnitGUID("player")) or nil
	local scoreByName
	if fromMatchComplete and C_PvP and C_PvP.GetScoreInfo and GetNumBattlefieldScores then
		local n = GetNumBattlefieldScores()
		local myFaction = GetBattlefieldArenaFaction and GetBattlefieldArenaFaction() or nil
		if IsPlainNumber(n) and n > 0 and IsPlainNumber(myFaction) then
			scoreByName = {}
			for i = 1, n do
				local score = C_PvP.GetScoreInfo(i)
				if type(score) == "table" and not (issecretvalue and issecretvalue(score)) then
					local fac = IsPlainNumber(score.faction) and score.faction or nil
					local sName = PlainString(score.name)
					local sGuid = PlainString(score.guid)
					local sClass = PlainString(score.classToken)
					if fac and fac ~= myFaction and sName then
						scoreByName[sName] = { guid = sGuid, name = sName, classFile = sClass }
						local short = sName:match("^([^%-]+)")
						if short and short ~= sName and not scoreByName[short] then
							scoreByName[short] = { guid = sGuid, name = sName, classFile = sClass }
						end
					end
				end
			end
		end
	end
	local changed = false
	for i = 1, #list do
		local item = list[i]
		local blow = item.id and ReadRecapKillingBlow(item.id) or nil
		local guid = blow and blow.guid or nil
		local name = (blow and blow.name) or item.name
		local spellID = (blow and blow.spellID and blow.spellID > 0) and blow.spellID or item.spellID
		if guid and guid:sub(1, 7) == "Player-" and guid ~= me then
			local info = PlayerInfoForGuid(guid, name)
			if ns.DB:NoteRivalDeath(guid, info, item.t, item.map, spellID) then
				changed = true
			end
		elseif name and scoreByName then
			local matched = scoreByName[name]
			if not matched then
				local short = name:match("^([^%-]+)")
				matched = short and scoreByName[short] or nil
			end
			if matched then
				local key = (matched.guid and matched.guid:sub(1, 7) == "Player-") and matched.guid or ("Name:" .. matched.name)
				local info = (key:sub(1, 7) == "Player-") and PlayerInfoForGuid(key, matched.name) or { n = matched.name }
				if matched.classFile and not info.c then
					info.c = matched.classFile
				end
				if ns.DB:NoteRivalDeath(key, info, item.t, item.map, spellID) then
					changed = true
				end
			end
		end
	end
	if changed then
		Notify()
	end
end

function ns.GPS:InitHK()
	self.hkBaseline = nil
	if not GetPVPSessionStats then
		return
	end
	local hk = GetPVPSessionStats()
	if IsPlainNumber(hk) and hk >= 0 then
		self.hkBaseline = hk
	end
end

function ns.GPS:SyncHK()
	if not ns.Config:Enabled("pvp") or not GetPVPSessionStats then
		return
	end
	local hk = GetPVPSessionStats()
	if not IsPlainNumber(hk) or hk < 0 then
		return
	end
	if self.hkBaseline == nil then
		self.hkBaseline = hk
		return
	end
	if hk > self.hkBaseline then
		local delta = hk - self.hkBaseline
		self.hkBaseline = hk
		if ns.DB:NoteHonorableKills(delta) then
			Notify()
		end
	elseif hk < self.hkBaseline then
		-- Daily session counter rolled over.
		self.hkBaseline = hk
	end
end

function ns.GPS:OnMatchComplete(winner)
	self:ResolvePendingDeathRecaps(true)
	if not ns.Config:Enabled("pvp") then
		return
	end
	local now = ns.DB:Now()
	if type(self.lastMatchAt) == "number" and (now - self.lastMatchAt) < 15 then
		return
	end
	local winTeam = IsPlainNumber(winner) and winner or nil
	if winTeam == nil and C_PvP and C_PvP.GetActiveMatchWinner then
		local raw = C_PvP.GetActiveMatchWinner()
		if IsPlainNumber(raw) then
			winTeam = raw
		end
	end
	local myFaction = GetBattlefieldArenaFaction and GetBattlefieldArenaFaction() or nil
	if not IsPlainNumber(winTeam) or not IsPlainNumber(myFaction) then
		return
	end
	local enemyFaction = (myFaction + 1) % 2
	if winTeam ~= myFaction and winTeam ~= enemyFaction then
		return
	end
	self.lastMatchAt = now
	if ns.DB:NoteMatchOutcome(winTeam == myFaction) then
		Notify()
	end
end

local function CompileDuelPattern(fmt)
	if type(fmt) ~= "string" or fmt == "" then
		return nil, nil
	end
	local order = {}
	local escaped = fmt:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1")
	local pattern = escaped:gsub("%%%%(%d+)%%%$s", function(idx)
		order[#order + 1] = tonumber(idx)
		return "(.+)"
	end)
	if #order == 0 then
		local n = 0
		pattern = escaped:gsub("%%%%s", function()
			n = n + 1
			order[n] = n
			return "(.+)"
		end)
	end
	if #order < 2 then
		return nil, nil
	end
	return "^" .. pattern .. "$", order
end

function ns.GPS:EnsureDuelPatterns()
	if self.duelPatternsReady then
		return
	end
	self.duelPatternsReady = true
	self.duelPatterns = {}
	local candidates = { DUEL_WINNER_KNOCKOUT, DUEL_WINNER_RETREAT }
	for i = 1, #candidates do
		local pat, order = CompileDuelPattern(candidates[i])
		if pat and order then
			self.duelPatterns[#self.duelPatterns + 1] = { pat = pat, order = order }
		end
	end
end

function ns.GPS:IsLocalPlayerName(candidate)
	if type(candidate) ~= "string" or candidate == "" then
		return false
	end
	local display = ns.UnitDisplayName and ns.UnitDisplayName("player") or nil
	if display and (candidate == display or candidate == display:gsub(" ", "-")) then
		return true
	end
	if UnitName then
		local first, second = UnitName("player")
		first = PlainString(first)
		second = PlainString(second)
		if first and candidate == first then
			return true
		end
		if first and second and (candidate == (first .. " " .. second) or candidate == (first .. "-" .. second)) then
			return true
		end
	end
	return false
end

function ns.GPS:OnSystemMessage(text)
	if not ns.Config:Enabled("pvp") then
		return
	end
	text = PlainString(text)
	if not text then
		return
	end
	self:EnsureDuelPatterns()
	local patterns = self.duelPatterns
	if not patterns or #patterns == 0 then
		return
	end
	for i = 1, #patterns do
		local entry = patterns[i]
		local a, b = text:match(entry.pat)
		if a and b then
			local winner = (entry.order[1] == 1) and a or b
			local loser = (entry.order[1] == 1) and b or a
			local outcome, opponent
			if self:IsLocalPlayerName(winner) then
				outcome = ns.Duel.WIN
				opponent = loser
			elseif self:IsLocalPlayerName(loser) then
				outcome = ns.Duel.LOSS
				opponent = winner
			end
			if outcome then
				if self.duelMakgora then
					outcome = outcome + ns.Duel.MAKGORA
				end
				self.duelMakgora = false
				local now = ns.DB:Now()
				self:MarkOrUnplaced(Kind.DUEL, outcome, now)
				ns.DB:NoteDuel(opponent, outcome, now)
				Notify()
			end
			return
		end
	end
end

function ns.GPS:OnKill(attackerGUID, targetGUID)
	-- Forever forbids registering COMBAT_LOG_EVENT_UNFILTERED. PARTY_KILL is the
	-- kill-credit event, and it also fires for other people in the party.
	-- Inside instances Forever marks PARTY_KILL's GUIDs secret
	-- (SecretWhenUnitIdentityRestricted), so we cannot match attackerGUID to
	-- the player there; accept secret kills only inside PvE instances so dungeon
	-- and raid kills still count without inflating open-world or battleground kills.
	local attackerSecret = (issecretvalue and issecretvalue(attackerGUID)) and true or false
	if not attackerSecret and not attackerGUID then
		return
	end
	local me = UnitGUID and PlainString(UnitGUID("player")) or nil
	if attackerSecret then
		self:SyncInstance()
		if not self.instance or self.instance == ns.Instance.PVP or self.instance == ns.Instance.ARENA then
			return
		end
	else
		if not me or attackerGUID ~= me then
			return
		end
	end
	local targetSecret = (issecretvalue and issecretvalue(targetGUID)) and true or false
	if targetSecret then
		targetGUID = nil
	end
	if type(targetGUID) == "string" and targetGUID:sub(1, 7) == "Player-" and targetGUID ~= me then
		if ns.Config:Enabled("pvp") then
			local now = ns.DB:Now()
			local mapID = self:CurrentMapID()
			local info = PlayerInfoForGuid(targetGUID)
			self:MarkOrUnplaced(Kind.PVP_KILL, 0, now)
			ns.DB:NotePvPKill(targetGUID, info, now, mapID)
			Notify()
		end
		return
	end
	if targetSecret and not attackerSecret and self:IsInPvPMatch() then
		if ns.Config:Enabled("pvp") then
			self:MarkOrUnplaced(Kind.PVP_KILL, 0)
		end
		return
	end
	local mobID = ns.DB:CreatureID(targetGUID)
	local extra = ns.DB:PackKill(mobID, self:TargetIsElite(), self:TargetIsRare())
	if not self:MarkOrUnplaced(Kind.KILL, extra) then
		ns.DB:AddKill()
	end
end

function ns.GPS:ResetXP()
	self.xpLevel = nil
	self.xpValue = nil
	self.xpMax = nil
	self.xpPending = {}
	self.xpSkipped = {}
	self.xpPendingQuest = 0
	self.xpSawCombat = false
	self.xpSawDungeon = false
	self.xpFlushGen = (self.xpFlushGen or 0) + 1
	self.xpFlushRetries = 0
end

function ns.GPS:InitXP()
	self:ResetXP()
	local level = UnitLevel and UnitLevel("player")
	local xp = UnitXP and UnitXP("player")
	local maxXP = UnitXPMax and UnitXPMax("player")
	if IsPlainNumber(level) and level > 0 and IsPlainNumber(xp) and xp >= 0 and IsPlainNumber(maxXP) and maxXP > 0 then
		self.xpLevel = level
		self.xpValue = xp
		self.xpMax = maxXP
	end
end

function ns.GPS:SampleXP()
	local level = UnitLevel and UnitLevel("player")
	local xp = UnitXP and UnitXP("player")
	local maxXP = UnitXPMax and UnitXPMax("player")
	if not IsPlainNumber(level) or level <= 0 or not IsPlainNumber(xp) or xp < 0 or not IsPlainNumber(maxXP) then
		return false
	end
	local maxLevel = GetMaxPlayerLevel and GetMaxPlayerLevel()
	if maxXP <= 0 and (not IsPlainNumber(maxLevel) or level < maxLevel) then
		return false
	end
	if not self.xpLevel then
		if maxXP > 0 then
			self.xpLevel = level
			self.xpValue = xp
			self.xpMax = maxXP
		end
		return false
	end
	if level < self.xpLevel then
		return false
	end
	local gained = false
	self.xpPending = self.xpPending or {}
	self.xpSkipped = self.xpSkipped or {}
	if level == self.xpLevel then
		local delta = xp - (self.xpValue or 0)
		if delta <= 0 then
			-- Never overwrite the baseline downward (e.g. stale 0 or pre-level-up wrap).
			return false
		end
		self.xpPending[level] = (self.xpPending[level] or 0) + delta
		gained = true
	else
		local rem = (self.xpMax or 0) - (self.xpValue or 0)
		if rem > 0 then
			self.xpPending[self.xpLevel] = (self.xpPending[self.xpLevel] or 0) + rem
			gained = true
		end
		if level > self.xpLevel + 1 then
			for mid = self.xpLevel + 1, level - 1 do
				self.xpSkipped[#self.xpSkipped + 1] = mid
			end
		end
		if xp > 0 and maxXP > 0 then
			self.xpPending[level] = (self.xpPending[level] or 0) + xp
			gained = true
		end
	end
	self.xpLevel = level
	self.xpValue = xp
	self.xpMax = maxXP
	return gained
end

function ns.GPS:FlushXP(force, skipSample)
	if not skipSample then
		self:SampleXP()
	end
	local pending = self.xpPending
	local levels = {}
	if type(pending) == "table" then
		for lv, amount in pairs(pending) do
			if type(lv) == "number" and type(amount) == "number" and amount > 0 then
				levels[#levels + 1] = lv
			end
		end
	end
	local questLeft = (type(self.xpPendingQuest) == "number" and self.xpPendingQuest > 0) and self.xpPendingQuest or 0
	local sawCombat = self.xpSawCombat and true or false
	local sawDungeon = self.xpSawDungeon and true or false
	if #levels == 0 then
		if not force and (questLeft > 0 or sawCombat) and (self.xpFlushRetries or 0) < 2 then
			self.xpFlushRetries = (self.xpFlushRetries or 0) + 1
			self:ScheduleXPFlush(0.2)
			return
		end
		self.xpPending = {}
		self.xpSkipped = {}
		self.xpPendingQuest = 0
		self.xpSawCombat = false
		self.xpSawDungeon = false
		self.xpFlushRetries = 0
		return
	end
	local skipped = self.xpSkipped or {}
	self.xpPending = {}
	self.xpSkipped = {}
	self.xpPendingQuest = 0
	self.xpSawCombat = false
	self.xpSawDungeon = false
	self.xpFlushRetries = 0
	table.sort(levels)
	local changed = false
	-- Attribute quest XP from newest (highest) level down so a preceding kill
	-- in the same window stays credited as a kill rather than quest overflow.
	local assigned = {}
	for i = #levels, 1, -1 do
		local lv = levels[i]
		local total = pending[lv]
		local q = 0
		if questLeft > 0 then
			q = math.min(total, questLeft)
			questLeft = questLeft - q
		end
		local rest = total - q
		local k, o, d = 0, 0, 0
		if rest > 0 then
			if sawCombat then
				if sawDungeon then
					d = rest
				else
					k = rest
				end
			else
				o = rest
			end
		end
		assigned[lv] = { k, q, o, d }
	end
	-- Multi-level jump (e.g. a low-level quest dinging 2+ levels): distribute
	-- any remaining quest reward across the skipped intermediate levels.
	if questLeft > 0 and #skipped > 0 then
		local n = #skipped
		local each = math.floor(questLeft / n)
		local used = 0
		for i = 1, n do
			local lv = skipped[i]
			local share = (i == n) and (questLeft - used) or each
			used = used + share
			if share > 0 then
				if assigned[lv] then
					assigned[lv][2] = assigned[lv][2] + share
				else
					assigned[lv] = { 0, share, 0, 0 }
					levels[#levels + 1] = lv
				end
			end
		end
		table.sort(levels)
	end
	for i = 1, #levels do
		local lv = levels[i]
		local row = assigned[lv]
		if row and ns.DB:NoteXP(lv, row[1], row[2], row[3], row[4]) then
			changed = true
		end
	end
	if changed then
		Notify()
	end
end

function ns.GPS:ScheduleXPFlush(delay)
	local gen = (self.xpFlushGen or 0) + 1
	self.xpFlushGen = gen
	if C_Timer and C_Timer.After then
		C_Timer.After(delay or 0.15, function()
			if self.active and self.xpFlushGen == gen then
				self:FlushXP(false)
			end
		end)
	else
		self:FlushXP(true)
	end
end

function ns.GPS:CombatLocked()
	if not InCombatLockdown then
		return false
	end
	-- In combat this boolean can be secret. Treat unknown as locked so we do
	-- not RegisterEvent while the client would forbid it.
	local locked = PlainBool(InCombatLockdown())
	if locked == nil then
		return true
	end
	return locked
end

function ns.GPS:EnsureEvents()
	if self.eventsReady then
		return true
	end
	if self:CombatLocked() then
		return false
	end
	if not self.frame then
		self.frame = CreateFrame("Frame")
		self.frame:SetScript("OnEvent", function(_, event, ...)
			self:OnEvent(event, ...)
		end)
	end
	local frame = self.frame
	local registered = {}
	local function add(ev)
		if not registered[ev] then
			registered[ev] = true
			if PLAYER_UNIT_EVENTS[ev] and frame.RegisterUnitEvent then
				frame:RegisterUnitEvent(ev, "player")
			else
				frame:RegisterEvent(ev)
			end
		end
	end
	add("PLAYER_STARTED_MOVING")
	add("PLAYER_STOPPED_MOVING")
	add("PLAYER_STOPPED_TURNING")
	add("PLAYER_REGEN_DISABLED")
	add("PLAYER_REGEN_ENABLED")
	add("PLAYER_MOUNT_DISPLAY_CHANGED")
	add("PLAYER_FLAGS_CHANGED")
	add("PLAYER_DEAD")
	add("PLAYER_LEVEL_UP")
	add("PLAYER_LEVEL_CHANGED")
	add("PLAYER_XP_UPDATE")
	add("CHAT_MSG_COMBAT_XP_GAIN")
	add("PLAYER_UNGHOST")
	add("QUEST_ACCEPTED")
	add("QUEST_TURNED_IN")
	add("CONFIRM_SUMMON")
	add("UNIT_SPELLCAST_SUCCEEDED")
	add("TRAINER_SHOW")
	add("TRAINER_UPDATE")
	add("TRAINER_CLOSED")
	add("PARTY_KILL")
	add("BOSS_KILL")
	add("ENCOUNTER_END")
	add("UPDATE_INSTANCE_INFO")
	add("PLAYER_PVP_KILLS_CHANGED")
	add("PVP_MATCH_COMPLETE")
	add("DUEL_REQUESTED")
	add("DUEL_TO_THE_DEATH_REQUESTED")
	add("DUEL_FINISHED")
	add("CHAT_MSG_SYSTEM")
	add("PLAYER_CONTROL_LOST")
	add("PLAYER_CONTROL_GAINED")
	add("PLAYER_ROLES_ASSIGNED")
	add("PLAYER_TALENT_UPDATE")
	add("ACTIVE_TALENT_GROUP_CHANGED")
	add("PLAYER_SPECIALIZATION_CHANGED")
	add("CHARACTER_POINTS_CHANGED")
	for ev in pairs(self.activityEvents) do
		add(ev)
	end
	self.eventsReady = true
	return true
end

function ns.GPS:Tick()
	if not self.active then
		return
	end
	if not self.eventsReady then
		self:EnsureEvents()
	end
	if ns.Social and ns.Social.active and not ns.Social.eventsReady then
		ns.Social:EnsureEvents()
	end
	ns.DB:NoteProgress()
	self:SyncGhost()
	self:SyncTaxi()
	self:SyncInstance()
	self:SyncRole()
	self:CheckSummon()
	self:NotifyActivities("OnTick")
	if self.needAnchor then
		if self:ReadPosition() then
			self:ConsiderSample(0, true)
			self.needAnchor = false
		end
		return
	end
	if self.moving or self.onTaxi then
		self:SampleClock()
	else
		-- Standing still skips AddSample; keep seen moving so the open session
		-- duration and replay end bound do not freeze at the last footstep.
		if self:StillPlanted(JUMP_YARDS) or not self:ConsiderSample(JUMP_YARDS, false) then
			ns.DB:Touch(ns.DB:Now())
		end
	end
end

function ns.GPS:OnEvent(event, ...)
	if not self.active then
		return
	end
	if event == "PLAYER_STARTED_MOVING" then
		self.moving = true
		self:NotifyActivities("OnMoveStart")
		self:ConsiderSample(STOP_YARDS, false)
	elseif event == "PLAYER_STOPPED_MOVING" then
		self.moving = false
		self:ConsiderSample(STOP_YARDS, false)
		self:NotifyActivities("OnMoveStop")
	elseif event == "PLAYER_STOPPED_TURNING" then
		self:OnStopTurning()
	elseif event == "PLAYER_REGEN_DISABLED" then
		self:OnCombat(true)
	elseif event == "PLAYER_REGEN_ENABLED" then
		self:OnCombat(false)
	elseif event == "PLAYER_MOUNT_DISPLAY_CHANGED" then
		self:SyncMount()
	elseif event == "PLAYER_FLAGS_CHANGED" then
		local unit = ...
		if unit == "player" then
			self:SyncAFK()
			self:SyncGhost()
		end
	elseif event == "PLAYER_DEAD" then
		local now = ns.DB:Now()
		self:MarkOrUnplaced(Kind.DEATH, 0, now)
		self:CheckPvPDeath(now)
	elseif event == "PLAYER_LEVEL_UP" then
		local level = ...
		if type(level) == "number" and not (issecretvalue and issecretvalue(level)) then
			local stored = ns.DB:NoteLevelUp(level)
			self:MarkOrUnplaced(Kind.LEVEL, level)
			if stored then
				local function announce()
					local text = ns.DB:LevelRecapText(level)
					if text then
						ns:Print(text)
					end
					if ns.Config and ns.Config:MilestoneSummaries() then
						local milestones = ns.DB:MilestoneSummaryTexts(level)
						for i = 1, #milestones do
							ns:Print(milestones[i])
						end
					end
				end
				if C_Timer and C_Timer.After then
					C_Timer.After(1, announce)
				else
					announce()
				end
			end
		end
	elseif event == "PLAYER_LEVEL_CHANGED" then
		if self:SampleXP() then
			self:ScheduleXPFlush()
		end
	elseif event == "PLAYER_XP_UPDATE" then
		local unit = ...
		if unit == nil or (not (issecretvalue and issecretvalue(unit)) and unit == "player") then
			if self:SampleXP() then
				self:ScheduleXPFlush()
			end
		end
	elseif event == "CHAT_MSG_COMBAT_XP_GAIN" then
		local inInst = self:ReadInstance() ~= nil
		if self.xpSawCombat and self.xpSawDungeon ~= inInst then
			self:FlushXP(true, true)
		end
		self.xpSawCombat = true
		self.xpSawDungeon = inInst
		self:SampleXP()
		self:ScheduleXPFlush()
	elseif event == "PLAYER_UNGHOST" then
		self:SyncGhost()
	elseif event == "QUEST_ACCEPTED" then
		local questID = ...
		self:MarkOrUnplaced(Kind.QUEST_ACCEPT, questID or 0)
	elseif event == "QUEST_TURNED_IN" then
		local questID, xpReward = ...
		self:MarkOrUnplaced(Kind.QUEST_TURNIN, questID or 0)
		if IsPlainNumber(xpReward) and xpReward > 0 then
			self.xpPendingQuest = (self.xpPendingQuest or 0) + xpReward
			self:SampleXP()
			self:ScheduleXPFlush()
		end
	elseif event == "CONFIRM_SUMMON" then
		self:OnConfirmSummon()
	elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
		local unit, _, spellID = ...
		if not (issecretvalue and issecretvalue(unit)) and unit == "player" and IsPlainNumber(spellID) then
			if IsHearthSpell(spellID) then
				self.hearthUntil = ns.DB:Now() + 20
				self:Mark(Kind.HEARTH, spellID)
			else
				local name = SpellName(spellID)
				local cast = ns.TravelCast(name)
				if cast == "portal" then
					self:Mark(Kind.PORTAL, spellID)
				elseif cast == "ritual" then
					self:Mark(Kind.SUMMON, spellID)
				end
			end
		end
	elseif event == "TRAINER_SHOW" then
		self.trainerSeen = false
		if C_Timer and C_Timer.After then
			C_Timer.After(0.2, function()
				if self.active then
					self:OnTrainer()
				end
			end)
		end
	elseif event == "TRAINER_UPDATE" then
		self:OnTrainer()
	elseif event == "TRAINER_CLOSED" then
		self.trainerSeen = false
	elseif event == "PARTY_KILL" then
		local attackerGUID, targetGUID = ...
		self:OnKill(attackerGUID, targetGUID)
	elseif event == "BOSS_KILL" then
		local encounterID = ...
		self:OnBossKill(encounterID)
	elseif event == "ENCOUNTER_END" then
		local encounterID, _, _, _, success = ...
		if IsPlainNumber(success) and success == 1 then
			self:OnBossKill(encounterID)
		end
	elseif event == "UPDATE_INSTANCE_INFO" then
		self:SyncRaidLockout()
	elseif event == "PLAYER_PVP_KILLS_CHANGED" then
		self:SyncHK()
	elseif event == "PVP_MATCH_COMPLETE" then
		local winner = ...
		self:OnMatchComplete(winner)
	elseif event == "DUEL_REQUESTED" then
		self.duelMakgora = false
	elseif event == "DUEL_TO_THE_DEATH_REQUESTED" then
		self.duelMakgora = true
	elseif event == "DUEL_FINISHED" then
		if self.duelMakgora and C_Timer and C_Timer.After then
			C_Timer.After(1, function()
				self.duelMakgora = false
			end)
		else
			self.duelMakgora = false
		end
	elseif event == "CHAT_MSG_SYSTEM" then
		local text = ...
		self:OnSystemMessage(text)
	elseif event == "PLAYER_CONTROL_LOST" or event == "PLAYER_CONTROL_GAINED" then
		self:SyncTaxi()
	elseif
		event == "PLAYER_ROLES_ASSIGNED"
		or event == "PLAYER_TALENT_UPDATE"
		or event == "ACTIVE_TALENT_GROUP_CHANGED"
		or event == "CHARACTER_POINTS_CHANGED"
	then
		self:SyncRole()
	elseif event == "PLAYER_SPECIALIZATION_CHANGED" then
		local unit = ...
		if unit == nil or (not (issecretvalue and issecretvalue(unit)) and unit == "player") then
			self:SyncRole()
		end
	end
	if event == "UNIT_AURA" then
		self.auraScanArmed = true
		self.auraScan = nil
		self:DispatchActivityEvent(event, ...)
		self.auraScanArmed = nil
		self.auraScan = nil
		return
	end
	self:DispatchActivityEvent(event, ...)
end

function ns.GPS:Start(continued)
	self.active = true
	self.continued = continued and true or false
	local moving = false
	if IsPlayerMoving then
		moving = PlainBool(IsPlayerMoving(), false) == true
	end
	self.moving = moving
	self.inCombat = PlainBool(UnitAffectingCombat and UnitAffectingCombat("player"), false) == true
	self.needAnchor = not self.continued
	self.instanceReady = false
	self.instanceExtra = nil
	self.lastBossID = nil
	self.lastBossAt = nil
	self.taxiReady = false
	self.mountReady = false
	self.afkReady = false
	self.roleReady = false
	self.role = nil

	local session = ns.DB:Current()
	local track = session and ns.DB:Track(session) or nil
	local n = track and #track.t or 0
	if n > 0 then
		self.lastMap = track.m[n]
		self.lastNormX = track.x[n] / ns.COORD_SCALE
		self.lastNormY = track.y[n] / ns.COORD_SCALE
	else
		self.lastMap = nil
	end
	self.lastWorldX = nil
	if self.continued then
		self:RememberWorld()
	end

	self:SyncMount()
	self:SyncAFK()
	self:SyncTaxi()
	self:SyncRole()
	self:InitXP()
	self:InitHK()
	self.pendingDeathRecaps = nil
	self.duelMakgora = false
	self:NotifyActivities("OnStart")

	if not self.ticker then
		self.ticker = C_Timer.NewTicker(1, function()
			self:Tick()
		end)
	end
	self:Tick()
end

function ns.GPS:Stop()
	self:FlushXP(true)
	self:NotifyActivities("OnStop")
	self.activeSpans = {}
	self.active = false
	self.moving = false
	ns.DB:NoteProgress()
	ns.DB:Touch(ns.DB:Now())
end
