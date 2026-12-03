local _, ns = ...

-- Dungeon and raid runs derived from saved instance door events.
--
-- Run detection lives behind ns.Runs.detector (ShouldMerge / KeepRun) so how
-- visits stitch into runs (corpse runs, raid lockouts, future reset signals,
-- etc.) can be redesigned without touching Replay, Viz, or DB callers.
--
-- Memory discipline: never call DB:Track here. Closed sessions cache their
-- extracted raw visits in weak-keyed tables keyed by session and validated by
-- TrackCounts/TrackGen; path samples are only consulted lazily for rare
-- death-before-leave corpse-run checks.

ns.Runs = {}

local CORPSE_RUN_MAX = 30 * 60
local EXIT_DEATH_WINDOW = 180
local ZERO_SAMPLE_CORPSE_MAX = 120
local MIN_EMPTY_RUN_SECONDS = 60

local visitSessionCache = setmetatable({}, { __mode = "k" })
local ghostGapCache = setmetatable({}, { __mode = "k" })
local collectCache = setmetatable({}, { __mode = "k" })

local function SessionLockoutFor(session, instID, t0, t1)
	local list = session and session.lockouts
	if type(list) ~= "table" or not instID or instID <= 0 then
		return nil
	end
	local fallback
	local matches = 0
	for i = 1, #list do
		local row = list[i]
		if type(row) == "table" and row.m == instID and type(row.l) == "string" and row.l ~= "" then
			matches = matches + 1
			fallback = row.l
			if type(row.t) == "number" and row.t >= (t0 - 10) and row.t <= (t1 + 10) then
				return row.l
			end
		end
	end
	if matches == 1 then
		return fallback
	end
	return nil
end

local function ExtractSessionVisits(journey, session)
	local live = ns.DB.session
	local pts, evs = ns.DB:TrackCounts(session, journey)
	local lockCount = type(session.lockouts) == "table" and #session.lockouts or 0
	if evs <= 0 then
		return nil
	end
	local rgen = ns.DB:TrackGen(session)
	local stop = ns.DB:SessionStop(session) or session.s or 0
	if session ~= live then
		local cached = visitSessionCache[session]
		if cached and cached.pts == pts and cached.evs == evs and cached.seen == (session.seen or 0) and cached.rgen == rgen and cached.locks == lockCount then
			return cached.visits
		end
	end
	local Kind = ns.Kind
	local PARTY, RAID = ns.Instance.PARTY, ns.Instance.RAID
	local visits = {}
	local open
	local function closeVisit(endT, isOpen)
		if not open then
			return
		end
		if endT < open.t0 then
			endT = open.t0
		end
		open.t1 = endT
		open.open = isOpen and true or false
		if open.instType == RAID and open.instID > 0 then
			open.lockout = SessionLockoutFor(session, open.instID, open.t0, endT)
		end
		open.exitedDead = (not isOpen)
			and open.lastDeath ~= nil
			and (endT - open.lastDeath) >= 0
			and (endT - open.lastDeath) <= EXIT_DEATH_WINDOW
		open.lastDeath = nil
		visits[#visits + 1] = open
		open = nil
	end
	ns.DB:EachEvent(journey, session, function(offset, kind, _, _, _, extra)
		local when = (session.s or 0) + (offset or 0)
		if kind == Kind.INSTANCE_ENTER then
			if open then
				closeVisit(when, false)
			end
			local instType, instID = ns.DB:ReadInstance(extra)
			if instType == PARTY or instType == RAID then
				-- Never store `session` inside cached visit tables (Lua 5.1 weak-key
				-- tables are not ephemerons, so a strong ref to the key prevents GC).
				open = {
					t0 = when,
					t1 = when,
					open = false,
					instType = instType,
					instID = instID or 0,
					lockout = nil,
					kills = 0,
					bosses = 0,
					deaths = 0,
					turnins = 0,
					lastDeath = nil,
					exitedDead = false,
				}
			end
		elseif kind == Kind.INSTANCE_LEAVE then
			if open then
				closeVisit(when, false)
			end
		elseif open then
			if kind == Kind.KILL then
				open.kills = open.kills + 1
			elseif kind == Kind.BOSS then
				open.bosses = open.bosses + 1
			elseif kind == Kind.DEATH then
				open.deaths = open.deaths + 1
				open.lastDeath = when
			elseif kind == Kind.QUEST_TURNIN then
				open.turnins = open.turnins + 1
			end
		end
	end)
	if open then
		closeVisit(stop, session == live)
	end
	if session ~= live then
		visitSessionCache[session] = {
			pts = pts,
			evs = evs,
			seen = session.seen or 0,
			rgen = rgen,
			locks = lockCount,
			visits = visits,
		}
	end
	return visits
end

-- Check whether every outdoor path sample between leaveT and enterT was a ghost
-- walk back into the portal (and not a Spirit Healer res + alive travel).
local function ReenteredAsGhost(journey, prevSession, nextSession, leaveT, enterT)
	if not prevSession or not nextSession or not leaveT or not enterT or enterT < leaveT then
		return false
	end
	local live = ns.DB.session
	local cacheable = (prevSession ~= live) and (nextSession ~= live)
	local cacheTarget = nextSession
	local gapKey
	if cacheable then
		local pts, evs = ns.DB:TrackCounts(cacheTarget, journey)
		local rgen = ns.DB:TrackGen(cacheTarget)
		local slot = ghostGapCache[cacheTarget]
		if not slot or slot.pts ~= pts or slot.evs ~= evs or slot.rgen ~= rgen then
			slot = { pts = pts, evs = evs, rgen = rgen, gaps = {} }
			ghostGapCache[cacheTarget] = slot
		end
		gapKey = tostring(prevSession.id or "") .. ":" .. tostring(leaveT) .. ":" .. tostring(enterT)
		local hit = slot.gaps[gapKey]
		if hit ~= nil then
			return hit
		end
	end
	local GHOST = ns.Travel and ns.Travel.GHOST or 3
	local sawGhost = false
	local sawAlive = false
	local lastMode = nil
	local function scanSession(session)
		local track = ns.DB:ReadTrack(session, journey)
		local times = track and track.t
		local modes = track and track.mode
		if type(times) ~= "table" or #times == 0 or type(modes) ~= "table" then
			return
		end
		local origin = session.s or 0
		for i = 1, #times do
			local t = origin + (times[i] or 0)
			if t > enterT then
				break
			end
			if t >= leaveT then
				local mode = modes[i] or 0
				lastMode = mode
				if mode == GHOST then
					sawGhost = true
				else
					sawAlive = true
				end
			end
		end
	end
	scanSession(prevSession)
	if nextSession ~= prevSession then
		scanSession(nextSession)
	end
	local result
	if sawAlive then
		result = false
	elseif sawGhost then
		result = (lastMode == GHOST)
	else
		-- Graveyard right outside the door with zero samples in a short window.
		result = (enterT - leaveT) <= ZERO_SAMPLE_CORPSE_MAX
	end
	if cacheable and gapKey then
		ghostGapCache[cacheTarget].gaps[gapKey] = result
	end
	return result
end

-- Default swappable run detector.
-- Redesigning run boundaries only requires updating or replacing ns.Runs.detector.
ns.Runs.detector = {
	ShouldMerge = function(run, visit, ctx)
		if run.instType ~= visit.instType then
			return false
		end
		if run.instID ~= visit.instID then
			return false
		end
		-- Legacy pre-instanceID events only stitch inside the same session.
		if run.instID == 0 and run.lastSession ~= ctx.visitSession then
			return false
		end
		-- Locked raids match by exact Raid Lockout ID across days and sessions
		-- (e.g. Tuesday -> Monday, or 3-day raid resets).
		if run.instType == ns.Instance.RAID then
			if run.lockout and visit.lockout then
				return run.lockout == visit.lockout
			end
		end
		-- Corpse run continuation: died right before leaving, returned within
		-- the corpse-run window, and zoned back in as a ghost (not Spirit Healer).
		local gap = (visit.t0 or 0) - (run.t1 or 0)
		if gap < 0 or gap > CORPSE_RUN_MAX then
			return false
		end
		if not run.exitedDead then
			return false
		end
		return ctx.ReenteredAsGhost(run.lastSession, ctx.visitSession, run.t1, visit.t0)
	end,

	KeepRun = function(run)
		if run.open then
			return true
		end
		if (run.duration or 0) >= MIN_EMPTY_RUN_SECONDS then
			return true
		end
		if (run.kills or 0) > 0 or (run.bosses or 0) > 0 or (run.deaths or 0) > 0 or (run.turnins or 0) > 0 then
			return true
		end
		return false
	end,
}

local function AppendVisit(run, visit, session)
	local dur = (visit.t1 or visit.t0) - visit.t0
	if dur < 0 then
		dur = 0
	end
	run.t1 = visit.t1
	run.duration = run.duration + dur
	run.open = visit.open
	run.kills = run.kills + (visit.kills or 0)
	run.bosses = run.bosses + (visit.bosses or 0)
	run.deaths = run.deaths + (visit.deaths or 0)
	run.turnins = run.turnins + (visit.turnins or 0)
	run.entries = run.entries + 1
	run.exitedDead = visit.exitedDead
	run.lastSession = session
	if visit.lockout and not run.lockout then
		run.lockout = visit.lockout
	end
	run.segments[#run.segments + 1] = {
		t0 = visit.t0,
		t1 = visit.t1,
		session = session,
	}
	if not run.sessionSet[session] then
		run.sessionSet[session] = true
		run.sessions[#run.sessions + 1] = session
	end
end

local function NewRun(visit, session)
	local dur = (visit.t1 or visit.t0) - visit.t0
	if dur < 0 then
		dur = 0
	end
	return {
		key = tostring(visit.instType) .. ":" .. tostring(visit.instID) .. ":" .. tostring(visit.t0),
		instType = visit.instType,
		instID = visit.instID,
		lockout = visit.lockout,
		t0 = visit.t0,
		t1 = visit.t1,
		duration = dur,
		open = visit.open,
		kills = visit.kills or 0,
		bosses = visit.bosses or 0,
		deaths = visit.deaths or 0,
		turnins = visit.turnins or 0,
		entries = 1,
		exitedDead = visit.exitedDead,
		lastSession = session,
		segments = {
			{ t0 = visit.t0, t1 = visit.t1, session = session },
		},
		sessions = { session },
		sessionSet = { [session] = true },
	}
end

local function CollectStamp(journey)
	local sessions = journey and journey.sessions
	local count = type(sessions) == "table" and #sessions or 0
	local last = count > 0 and sessions[count] or nil
	local live = (journey == ns.DB.record) and ns.DB.session or nil
	local lastStop = last and (ns.DB:SessionStop(last) or last.seen or last.s) or 0
	local seenBucket = (last and last == live) and math.floor(lastStop / 5) or lastStop
	local lastEvs = 0
	if last then
		local _, evs = ns.DB:TrackCounts(last, journey)
		lastEvs = evs or 0
	end
	local lockCount = (last and type(last.lockouts) == "table") and #last.lockouts or 0
	local det = ns.Runs.detector
	return table.concat({
		tostring(count),
		tostring(last and last.id or ""),
		tostring(seenBucket),
		tostring(lastEvs),
		tostring(lockCount),
		tostring(ns.DB.repackGen or 0),
		tostring(det),
	}, ":")
end

function ns.Runs:Collect(journey)
	journey = journey or ns.DB.char
	if type(journey) ~= "table" then
		return {}
	end
	local stamp = CollectStamp(journey)
	local cached = collectCache[journey]
	if cached and cached.stamp == stamp then
		return cached.runs
	end
	local sessions = journey.sessions or {}
	local detector = self.detector
	local ctx = {
		journey = journey,
		ReenteredAsGhost = function(prevSession, nextSession, leaveT, enterT)
			return ReenteredAsGhost(journey, prevSession, nextSession, leaveT, enterT)
		end,
	}
	local rawRuns = {}
	local byLockout = {}
	local lastRun = nil
	for s = 1, #sessions do
		local session = sessions[s]
		if type(session) == "table" then
			local visits = ExtractSessionVisits(journey, session)
			if visits then
				for v = 1, #visits do
					local visit = visits[v]
					ctx.visitSession = session
					local target = nil
					-- Locked raids can span multiple days with dungeons in between;
					-- look up the matching raid lockout first.
					if visit.instType == ns.Instance.RAID and visit.instID > 0 and visit.lockout then
						local lockKey = tostring(visit.instID) .. ":" .. visit.lockout
						local prior = byLockout[lockKey]
						if prior and detector.ShouldMerge(prior, visit, ctx) then
							target = prior
						end
					end
					if not target and lastRun and detector.ShouldMerge(lastRun, visit, ctx) then
						target = lastRun
					end
					if target then
						AppendVisit(target, visit, session)
						if target.instType == ns.Instance.RAID and target.instID > 0 and target.lockout then
							byLockout[tostring(target.instID) .. ":" .. target.lockout] = target
						end
						lastRun = target
					else
						local run = NewRun(visit, session)
						rawRuns[#rawRuns + 1] = run
						if run.instType == ns.Instance.RAID and run.instID > 0 and run.lockout then
							byLockout[tostring(run.instID) .. ":" .. run.lockout] = run
						end
						lastRun = run
					end
				end
			end
		end
	end
	local runs = {}
	for i = 1, #rawRuns do
		local run = rawRuns[i]
		run.sessionSet = nil
		run.lastSession = nil
		run.exitedDead = nil
		if not detector.KeepRun or detector.KeepRun(run) then
			run.index = #runs + 1
			runs[#runs + 1] = run
		end
	end
	collectCache[journey] = { stamp = stamp, runs = runs }
	return runs
end

function ns.Runs:Invalidate(journey)
	if journey then
		collectCache[journey] = nil
	else
		for k in pairs(collectCache) do
			collectCache[k] = nil
		end
	end
end

-- Merge selected runs [lo..hi] into normalized time clips and ordered sessions.
function ns.Runs:SelectionSegments(journey, lo, hi)
	local runs = self:Collect(journey)
	if #runs == 0 or not lo then
		return {}, {}, 0, nil, nil, {}
	end
	hi = hi or lo
	if lo > hi then
		lo, hi = hi, lo
	end
	if lo < 1 then
		lo = 1
	end
	if hi > #runs then
		hi = #runs
	end
	local raw = {}
	local picked = {}
	local seenSession = {}
	for i = lo, hi do
		local run = runs[i]
		if run then
			picked[#picked + 1] = run
			for j = 1, #run.segments do
				local seg = run.segments[j]
				if seg.t1 > seg.t0 then
					raw[#raw + 1] = { seg.t0, seg.t1 }
				end
				if seg.session then
					seenSession[seg.session] = true
				end
			end
		end
	end
	table.sort(raw, function(a, b)
		return a[1] < b[1]
	end)
	local clips = {}
	local seconds = 0
	for i = 1, #raw do
		local a, b = raw[i][1], raw[i][2]
		local last = clips[#clips]
		if last and a <= last[2] then
			if b > last[2] then
				seconds = seconds + (b - last[2])
				last[2] = b
			end
		else
			clips[#clips + 1] = { a, b }
			seconds = seconds + (b - a)
		end
	end
	local sessions = {}
	local allSessions = (journey and journey.sessions) or ns.DB:Sessions()
	for i = 1, #allSessions do
		local s = allSessions[i]
		if seenSession[s] then
			sessions[#sessions + 1] = s
		end
	end
	local t0 = clips[1] and clips[1][1] or nil
	local t1 = clips[#clips] and clips[#clips][2] or nil
	return clips, sessions, seconds, t0, t1, picked
end

function ns.Runs:ClipsForSession(clips, session)
	local out = {}
	if type(clips) ~= "table" or #clips == 0 or type(session) ~= "table" then
		return out
	end
	local startAt = session.s
	local stopAt = ns.DB:SessionStop(session) or startAt
	if not startAt or not stopAt or stopAt <= startAt then
		return out
	end
	for i = 1, #clips do
		local a, b = clips[i][1], clips[i][2]
		if a > stopAt then
			break
		end
		if b > startAt then
			local ca = a < startAt and startAt or a
			local cb = b > stopAt and stopAt or b
			if cb > ca then
				out[#out + 1] = { ca, cb }
			end
		end
	end
	return out
end

function ns.Runs:TimeInClips(clips, when)
	if type(clips) ~= "table" or type(when) ~= "number" then
		return false
	end
	for i = 1, #clips do
		local a, b = clips[i][1], clips[i][2]
		if when < a then
			return false
		end
		if when <= b then
			return true
		end
	end
	return false
end

function ns.Runs:OverlapClips(clips, startT, endT)
	if type(clips) ~= "table" or not startT or not endT or endT <= startT then
		return 0
	end
	local total = 0
	for i = 1, #clips do
		local a, b = clips[i][1], clips[i][2]
		if a >= endT then
			break
		end
		if b > startT then
			local ca = a < startT and startT or a
			local cb = b > endT and endT or b
			if cb > ca then
				total = total + (cb - ca)
			end
		end
	end
	return total
end
