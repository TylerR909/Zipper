local _, ns = ...
local L = ns.L

local PART_KILLS = { key = "xpKills", text = "Kills", r = 1.00, g = 0.25, b = 0.20 }
local PART_DUNGEONS = { key = "xpDungeons", text = "Dungeons", r = 1.00, g = 0.40, b = 0.70 }
local PART_QUESTS = { key = "xpQuests", text = "Quests", r = 0.24, g = 0.70, b = 0.44 }
local PART_OTHER = { key = "xpOther", text = "Other", r = 0.93, g = 0.78, b = 0.35 }

ns.Viz:Register({
	id = "xp",
	label = L["XP sources"],
	title = L["XP by level"],
	note = L["Share of XP from kills, dungeons, quests, and other sources."],
	display = "share",
	displays = { "share", "stacks", "groups" },
	Build = function(summary)
		local levels = summary.levels or {}
		local rows = {}
		local totalXP = 0
		local hasDungeons = false
		local hasOther = false
		local hasOlder = summary.olderXP and true or false
		for i = 1, #levels do
			local row = levels[i]
			local k = row.xpKills or 0
			local d = row.xpDungeons or 0
			local q = row.xpQuests or 0
			local o = row.xpOther or 0
			local sum = k + d + q + o
			if sum > 0 then
				totalXP = totalXP + sum
				if d > 0 then
					hasDungeons = true
				end
				if o > 0 then
					hasOther = true
				end
				rows[#rows + 1] = {
					label = string.format(L["Lv %d"], row.lv),
					xpKills = k,
					xpDungeons = d,
					xpQuests = q,
					xpOther = o,
				}
			end
		end
		if #rows == 0 then
			return {
				empty = hasOlder and L["Older sessions did not record XP sources."]
					or L["No XP source data recorded in this selection yet."],
			}
		end
		local parts = { PART_KILLS }
		if hasDungeons then
			parts[#parts + 1] = PART_DUNGEONS
		end
		parts[#parts + 1] = PART_QUESTS
		if hasOther then
			parts[#parts + 1] = PART_OTHER
		end
		local footer = string.format(L["%s XP total."], ns.Viz:Comma(totalXP))
		if hasOlder then
			footer = footer .. "  " .. L["Older sessions did not record XP sources."]
		end
		return {
			rows = rows,
			parts = parts,
			percent = true,
			footer = footer,
		}
	end,
})
