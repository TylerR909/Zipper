local _, ns = ...
local L = ns.L

ns.Viz:Register({
	id = "pyramid",
	label = L["Solo / Group Pyramid"],
	title = L["Solo / Group Pyramid"],
	note = "",
	display = "pyramid",
	displays = { "stacks", "share", "pyramid" },
	Build = function(summary)
		return ns.Viz:CompanyModel(summary)
	end,
})
