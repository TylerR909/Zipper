local _, ns = ...
local L = ns.L

ns.Viz:Register({
	id = "share",
	label = L["Group Kill %"],
	title = L["Group Kill %"],
	note = "",
	display = "share",
	displays = { "stacks", "share", "pyramid" },
	Build = function(summary)
		return ns.Viz:CompanyModel(summary)
	end,
})
