local ADDON_NAME, ns = ...
local L = ns.L

Zipper = ns

local boot = CreateFrame("Frame")
boot:RegisterEvent("ADDON_LOADED")
boot:RegisterEvent("PLAYER_ENTERING_WORLD")
boot:RegisterEvent("PLAYER_LOGOUT")
boot:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" and arg1 == ADDON_NAME then
		ZipperDB = ZipperDB or {}
		ns.DB:Init()
		ns.Replay:Init()
	elseif event == "PLAYER_ENTERING_WORLD" and not ns.started then
		-- Once per UI load. Zoning also fires this event; the open session stays open.
		-- A reload within a few minutes of the last logout stamp continues that session.
		ns.started = true
		ns.DB:BindPlayer()
		local migrated = ns.DB.pendingNotice
		ns.DB.pendingNotice = nil
		if ns.DB.privateLoadFailed then
			ns:Print(L["This character's per-character data did not load. Recording stays off until the per-character save is available."])
		elseif migrated == "toPrivate" then
			ns:Print(string.format(L["Moved %s to a per-character save."], ns.DB:JourneyLabel(ns.DB.record)))
		elseif migrated == "toGlobal" then
			ns:Print(string.format(L["Moved %s back to the Global save."], ns.DB:JourneyLabel(ns.DB.record)))
		elseif migrated == "purgePrivate" then
			ns:Print(string.format(L["Finished deleting %s's local data."], ns.DB:JourneyLabel(ns.DB.record)))
		end
		if ns.DB.record and ns.Config:SkipQuiet() then
			local skipped = ns.DB:DropQuietTail()
			if skipped == 1 then
				ns:Print(L["Discarded 1 inactive session from your last login."])
			elseif skipped > 1 then
				ns:Print(string.format(L["Discarded %d inactive sessions from previous logins."], skipped))
			end
		end
		if ns.DB.record then
			local _, continued = ns.DB:Open(ns.DB:Now(), false)
			ns.GPS:Start(continued)
			ns.Social:Start()
			ns:Print(L["Recording started. /zipper opens the replay."])
		end
		ns.Config:StartReminder()
		ns.Config:StartSizePoll()
	elseif event == "PLAYER_LOGOUT" then
		ns.Social:Stop()
		ns.GPS:Stop()
		ns.DB:Flush()
	end
end)

-- Do not RegisterEvent from inside the ADDON_LOADED handler. This client
-- treats that as a forbidden action and the call throws. Register at file load.
ns.GPS:EnsureEvents()
ns.Social:EnsureEvents()

function ns:Print(...)
	print("|cff33ddffZipper|r:", ...)
end

local function ClassColorName(name, classFile)
	local color = classFile and RAID_CLASS_COLORS and RAID_CLASS_COLORS[classFile]
	if type(color) ~= "table" then
		return name
	end
	local r, g, b = color.r, color.g, color.b
	if type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" then
		return name
	end
	if issecretvalue and (issecretvalue(r) or issecretvalue(g) or issecretvalue(b)) then
		return name
	end
	return string.format("|cff%02x%02x%02x%s|r", math.floor(r * 255 + 0.5), math.floor(g * 255 + 0.5), math.floor(b * 255 + 0.5), name)
end

SLASH_ZIPPER1 = "/zipper"
SLASH_ZIPPER2 = "/zip"
SlashCmdList.ZIPPER = function(msg)
	local raw = (msg or ""):match("^%s*(.-)%s*$") or ""
	local head, tail = raw:match("^(%S+)%s*(.-)%s*$")
	head = head and head:lower() or ""
	tail = tail or ""
	if raw == "" then
		ns.Replay:Toggle()
		return
	end
	if head == "help" and tail == "" then
		ns:Print(L["/zipper — open the map replay"])
		ns:Print(L["/zipper config — open settings"])
		ns:Print(L["/zipper status — show session count and current recap"])
		ns:Print(L["/zipper ding [level] — recap your last level-up, or a specific level (e.g. /zipper ding 28)"])
		ns:Print(L["/zipper search <name> — search players you've grouped with"])
		ns:Print(L["/zipper rivals — list PvP rivals and head-to-head scores"])
		return
	end
	if (head == "config" or head == "options" or head == "settings") and tail == "" then
		ns.Config:Toggle()
		return
	end
	if head == "ding" then
		local rest = tail:lower()
		local level
		if rest ~= "" then
			if not rest:match("^%d+$") then
				ns:Print(L["Use /zip ding or /zip ding 28."])
				return
			end
			level = tonumber(rest)
		end
		local playerLevel = UnitLevel and UnitLevel("player")
		if type(playerLevel) ~= "number" or (issecretvalue and issecretvalue(playerLevel)) or playerLevel < 1 then
			playerLevel = nil
		end
		local maxLevel = GetMaxPlayerLevel and GetMaxPlayerLevel()
		if type(maxLevel) ~= "number" or (issecretvalue and issecretvalue(maxLevel)) or maxLevel < 1 then
			maxLevel = nil
		end
		ns:Print(ns.DB:DingCommand(level, playerLevel, maxLevel))
		return
	end
	if head == "status" and tail == "" then
		local sessions, points, events = ns.DB:Stats()
		ns:Print(string.format(L["%d sessions, %d points, %d events."], sessions, points, events))
		local current = ns.DB:Current()
		if current then
			ns:Print(ns.DB:RecapText({ current }))
		end
		return
	end
	if head == "rivals" and tail == "" then
		local journey = ns.DB.record or ns.DB.char
		local rows = ns.DB:RivalReport(journey)
		if #rows == 0 then
			ns:Print(L["No rivals recorded yet."])
			return
		end
		local shown = math.min(10, #rows)
		for i = 1, shown do
			local r = rows[i]
			local colored = ClassColorName(r.name, r.classFile)
			local score
			if r.killsOn > 0 then
				score = string.format(L["You %d – %d Them"], r.killsOn, r.deathsTo)
			elseif r.deathsTo == 1 then
				score = L["Killed you once"]
			else
				score = string.format(L["Killed you %d times"], r.deathsTo)
			end
			ns:Print(colored .. " — " .. score)
		end
		if #rows > shown then
			ns:Print(string.format(L["%d more"], #rows - shown))
		end
		return
	end
	if head == "search" then
		local code, rows, total = ns.DB:SearchPeople(tail)
		if code == "short" then
			ns:Print(L["Type at least 2 letters. Try /zip search heart."])
			return
		end
		if code ~= "ok" then
			ns:Print(string.format(L["No one matching \"%s\"."], tail))
			return
		end
		for i = 1, #rows do
			local row = rows[i]
			local colored = ClassColorName(row.name, row.classFile)
			ns:Print(colored .. row.text:sub(#row.name + 1))
		end
		if total > #rows then
			ns:Print(string.format(L["Showing %d of %d. Try a longer name."], #rows, total))
		end
		return
	end
	ns:Print(L["Unknown command. Try /zipper help."])
end
