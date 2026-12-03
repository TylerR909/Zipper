local _, ns = ...
local L = ns.L

-- Display types. A chart module picks one by name. The model is a plain table
-- from that module's Build. Shapes:
--   pie      { slices = { label, value, r, g, b }, foot }
--   meters   { rows = slices, percent }
-- Pie and meters read slices, or rows when slices is absent. A chart can list
-- both and keep one Build.
--   columns  { rows = { label, kills, turnins, r, g, b }, footer }
--   groups   parts, when the model has them (one shared normalized axis).
--            Otherwise kills and turn-ins on separate scales.
--   stacks   { rows, parts = { key, text, r, g, b }, footer, clock }
--   share    parts, when the model has them. Otherwise grouped and solo.
--            clock formats stacks and that share as hours.
--   pyramid  { rows = { label, grouped, solo }, footer }
--   zones    { zones, footer }
-- ns.Viz:SetDisplay(chartId, displayId) swaps the drawing when the chart lists
-- that display. The window shows the list when it has more than one name.

local KILL_R, KILL_G, KILL_B = 1.00, 0.25, 0.20
local TURNIN_R, TURNIN_G, TURNIN_B = 0.24, 0.70, 0.44
local GROUP_R, GROUP_G, GROUP_B = 0.35, 0.62, 0.95
local SOLO_R, SOLO_G, SOLO_B = 0.78, 0.76, 0.70
local ZONE_R, ZONE_G, ZONE_B = 0.93, 0.78, 0.35

local DEFAULT_SHARE_PARTS = {
	{ key = "grouped", text = "Grouped", r = GROUP_R, g = GROUP_G, b = GROUP_B },
	{ key = "solo", text = "Solo", r = SOLO_R, g = SOLO_G, b = SOLO_B },
}

local PCT_STR = {}
for pct = 0, 100 do
	PCT_STR[pct] = pct .. "%"
end

local function ShownSlices(slices)
	local shown = {}
	local total = 0
	for i = 1, #slices do
		local value = slices[i].value or 0
		if value > 0 then
			shown[#shown + 1] = slices[i]
			total = total + value
		end
	end
	return shown, total
end

local function DrawLegend(viz, shown, total, rowY)
	for i = 1, #shown do
		local slice = shown[i]
		local swatch = viz:Bar()
		swatch:SetPoint("TOPLEFT", 0, -rowY)
		swatch:SetSize(10, 10)
		swatch:SetVertexColor(slice.r, slice.g, slice.b, 1)
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 16, -(rowY - 2))
		name:SetWidth(math.floor(viz:Width() * 0.42))
		name:SetTextColor(0.78, 0.76, 0.70)
		name:SetText(slice.label)
		local value = viz:Font()
		value:SetPoint("TOPRIGHT", 0, -(rowY - 2))
		value:SetWidth(math.floor(viz:Width() * 0.5))
		value:SetJustifyH("RIGHT")
		value:SetTextColor(0.93, 0.90, 0.78)
		local pct = math.floor((slice.value / total) * 100 + 0.5)
		value:SetText(string.format("%s   %d%%", ns.Viz:Clock(slice.value), pct))
		rowY = rowY + 18
	end
	return rowY
end

local function DrawFoot(viz, text, rowY)
	if text and text ~= "" then
		local note = viz:Font()
		note:SetPoint("TOPLEFT", 0, -(rowY + 6))
		note:SetPoint("RIGHT", viz.content, "RIGHT", 0, 0)
		note:SetWordWrap(true)
		note:SetTextColor(0.62, 0.60, 0.54)
		note:SetText(text)
		local width = viz:Width()
		local lines = 2
		if width > 40 then
			lines = math.ceil(#text / math.floor(width / 6))
		end
		if lines < 1 then
			lines = 1
		elseif lines > 4 then
			lines = 4
		end
		rowY = rowY + 6 + (lines * 14)
	end
	viz:ContentHeight(rowY + 4)
end

-- Filled wedges are spokes from the center. CreateLine does not fill, and a
-- line inside the scroll child does not draw. A cooldown wedge in that same
-- child also draws nothing. A pixel plug over the middle cuts the tips off.
local function DrawPie(viz, slices, foot)
	local shown, total = ShownSlices(slices)
	if total <= 0 then
		viz:Empty()
		return
	end
	local width = viz:Width()
	local radius = 58
	if width < (radius * 2) + 8 then
		radius = math.floor((width - 8) / 2)
	end
	if radius < 32 then
		radius = 32
	end
	local cx = width / 2
	local cy = 8 + radius
	local steps = 96
	local used = 0
	local angle = -math.pi / 2
	for i = 1, #shown do
		local count
		if i == #shown then
			count = steps - used
		else
			count = math.floor((shown[i].value / total) * steps + 0.5)
			if count < 1 then
				count = 1
			end
			local reserve = #shown - i
			if used + count > steps - reserve then
				count = steps - used - reserve
			end
			if count < 1 then
				count = 0
			end
		end
		if count > 0 then
			local sweep = (count / steps) * (math.pi * 2)
			local step = sweep / count
			for n = 0, count - 1 do
				local mid = angle - ((n + 0.5) * step)
				local thick = (radius * step) + 2
				if thick < 2 then
					thick = 2
				end
				-- Width is the radius. Rotation 0 is horizontal, and a positive
				-- angle turns counter-clockwise. One pixel past the middle
				-- closes the hole where spokes meet.
				local spoke = viz:Bar()
				spoke:SetSize(radius + 2, thick)
				local ox = math.cos(mid) * (radius / 2)
				local oy = math.sin(mid) * (radius / 2)
				spoke:SetPoint("CENTER", viz.content, "TOPLEFT", cx + ox, -(cy + oy))
				spoke:SetRotation(-mid)
				spoke:SetVertexColor(shown[i].r, shown[i].g, shown[i].b, 1)
			end
			angle = angle - sweep
			used = used + count
		end
	end
	DrawFoot(viz, foot, DrawLegend(viz, shown, total, cy + radius + 12))
end

local function DrawMeters(viz, rows, withPercent)
	local shown = {}
	local maxValue = 0
	local total = 0
	for i = 1, #rows do
		local value = rows[i].value or 0
		if value > 0 then
			shown[#shown + 1] = rows[i]
			total = total + value
			if value > maxValue then
				maxValue = value
			end
		end
	end
	if maxValue <= 0 then
		viz:Empty()
		return
	end
	local width = viz:Width()
	local labelW = 96
	local valueW = withPercent and 108 or 64
	local barMax = width - labelW - valueW - 8
	if barMax < 16 then
		barMax = 16
	end
	local y = 4
	for i = 1, #shown do
		local row = shown[i]
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(labelW)
		name:SetTextColor(row.r, row.g, row.b)
		name:SetText(row.label)
		local bar = viz:Bar()
		local w = math.max(2, math.floor((row.value / maxValue) * barMax + 0.5))
		bar:SetPoint("TOPLEFT", labelW, -(y + 2))
		bar:SetSize(w, 10)
		bar:SetVertexColor(row.r, row.g, row.b, 1)
		local value = viz:Font()
		value:SetPoint("TOPRIGHT", 0, -y)
		value:SetWidth(valueW)
		value:SetJustifyH("RIGHT")
		value:SetTextColor(0.93, 0.90, 0.78)
		if withPercent and total > 0 then
			local pct = math.floor((row.value / total) * 100 + 0.5)
			value:SetText(string.format("%s   %d%%", ns.Viz:Clock(row.value), pct))
		else
			value:SetText(ns.Viz:Clock(row.value))
		end
		y = y + 18
	end
	viz:ContentHeight(y + 4)
end

-- Two counted columns. The bar is the count against the next power of ten,
-- so a selection of 100 and a selection of 700 do not both fill the column.
local function Axis(maxValue)
	local axis = 1
	while axis < maxValue and axis < 1000000 do
		axis = axis * 10
	end
	return axis
end

local function DrawColumns(viz, rows, footer)
	if #rows == 0 then
		viz:Empty()
		return
	end
	local maxA, maxB = 0, 0
	for i = 1, #rows do
		local kills = rows[i].kills or 0
		local turnins = rows[i].turnins or 0
		if kills > maxA then
			maxA = kills
		end
		if turnins > maxB then
			maxB = turnins
		end
	end
	maxA = Axis(maxA)
	maxB = Axis(maxB)
	local width = viz:Width()
	local nameW = 108
	if width < 240 then
		nameW = 72
	end
	local gap = 8
	local col = math.floor((width - nameW - gap) / 2)
	if col < 52 then
		col = 52
	end
	local numW = 36
	local barMax = col - numW - 6
	if barMax < 4 then
		barMax = 4
	end
	local rightA = nameW + col
	local rightB = nameW + col + gap + col
	local y = 2
	local function head(text, right, r, g, b)
		local font = viz:Font()
		font:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", right, -y)
		font:SetWidth(col)
		font:SetJustifyH("RIGHT")
		font:SetTextColor(r, g, b)
		font:SetText(text)
	end
	head(L["Kills"], rightA, KILL_R, KILL_G, KILL_B)
	head(L["Turn-ins"], rightB, TURNIN_R, TURNIN_G, TURNIN_B)
	y = y + 16
	local function cell(value, maxValue, right, r, g, b)
		if value > 0 and maxValue > 0 then
			local bar = viz:Bar()
			local w = math.floor((value / maxValue) * barMax + 0.5)
			if w < 2 then
				w = 2
			end
			bar:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", right - numW - 4, -(y + 3))
			bar:SetSize(w, 8)
			bar:SetVertexColor(r, g, b, 1)
		end
		local num = viz:Font()
		num:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", right, -y)
		num:SetWidth(numW)
		num:SetJustifyH("RIGHT")
		if value > 0 then
			num:SetTextColor(0.93, 0.90, 0.78)
		else
			num:SetTextColor(0.45, 0.43, 0.38)
		end
		num:SetText(ns.Viz:Comma(value))
	end
	for i = 1, #rows do
		local row = rows[i]
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(nameW - 4)
		name:SetTextColor(row.r, row.g, row.b)
		name:SetText(row.label)
		cell(row.kills or 0, maxA, rightA, KILL_R, KILL_G, KILL_B)
		cell(row.turnins or 0, maxB, rightB, TURNIN_R, TURNIN_G, TURNIN_B)
		y = y + 18
	end
	DrawFoot(viz, footer, y)
end

-- Grouped horizontal bars. Kills and turn-ins each have their own axis, so
-- a small turn-in count can still draw a long bar when the turn-in axis is low.
local function DrawGroups(viz, rows, footer)
	if #rows == 0 then
		viz:Empty()
		return
	end
	local maxKills, maxTurnins = 0, 0
	for i = 1, #rows do
		local kills = rows[i].kills or 0
		local turnins = rows[i].turnins or 0
		if kills > maxKills then
			maxKills = kills
		end
		if turnins > maxTurnins then
			maxTurnins = turnins
		end
	end
	local killAxis = Axis(maxKills)
	local turnAxis = Axis(maxTurnins)
	local width = viz:Width()
	local nameW = 108
	local numW = 44
	local gap = 6
	local barMax = width - nameW - numW - gap
	if barMax < 24 then
		barMax = 24
	end
	local y = 2
	local killsLeg = viz:Font()
	killsLeg:SetPoint("TOPLEFT", 0, -y)
	killsLeg:SetWidth(72)
	killsLeg:SetTextColor(KILL_R, KILL_G, KILL_B)
	killsLeg:SetText(L["Kills"])
	local turnLeg = viz:Font()
	turnLeg:SetPoint("TOPLEFT", 80, -y)
	turnLeg:SetWidth(96)
	turnLeg:SetTextColor(TURNIN_R, TURNIN_G, TURNIN_B)
	turnLeg:SetText(L["Turn-ins"])
	y = y + 16
	local function line(value, axis, r, g, b, lineY)
		local num = viz:Font()
		num:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", nameW + barMax + gap + numW, -lineY)
		num:SetWidth(numW)
		num:SetJustifyH("RIGHT")
		if value > 0 then
			num:SetTextColor(0.93, 0.90, 0.78)
			if axis > 0 then
				local bar = viz:Bar()
				local w = math.floor((value / axis) * barMax + 0.5)
				if w < 2 then
					w = 2
				end
				bar:SetPoint("TOPLEFT", nameW, -(lineY + 3))
				bar:SetSize(w, 8)
				bar:SetVertexColor(r, g, b, 1)
			end
		else
			num:SetTextColor(0.45, 0.43, 0.38)
		end
		num:SetText(ns.Viz:Comma(value))
	end
	for i = 1, #rows do
		local row = rows[i]
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(nameW - 4)
		if row.r ~= nil and row.g ~= nil and row.b ~= nil then
			name:SetTextColor(row.r, row.g, row.b)
		else
			name:SetTextColor(0.93, 0.90, 0.78)
		end
		name:SetText(row.label)
		line(row.kills or 0, killAxis, KILL_R, KILL_G, KILL_B, y)
		line(row.turnins or 0, turnAxis, TURNIN_R, TURNIN_G, TURNIN_B, y + 14)
		y = y + 32
	end
	DrawFoot(viz, footer, y)
end

-- Rounded share percents that sum to 100 across non-zero parts, matching
-- the on-chart share columns and row tooltips.
local function PartPercents(row, parts, total)
	local pcts = {}
	local nParts = #parts
	if total <= 0 then
		for p = 1, nParts do
			pcts[p] = 0
		end
		return pcts
	end
	local lastPart = 0
	for p = 1, nParts do
		if (row[parts[p].key] or 0) > 0 then
			lastPart = p
		end
	end
	local used = 0
	for p = 1, nParts do
		local value = row[parts[p].key] or 0
		if value > 0 then
			local pct
			if p == lastPart then
				pct = math.max(0, 100 - used)
			else
				pct = math.floor((value / total) * 100 + 0.5)
				if used + pct > 100 then
					pct = 100 - used
				end
				used = used + pct
			end
			pcts[p] = pct
		else
			pcts[p] = 0
		end
	end
	return pcts
end

-- Grouped horizontal bars for multi-part models (e.g. XP sources). Every part
-- shares one baseline and one normalized scale across the selection.
local function DrawPartGroups(viz, rows, parts, footer, clock)
	if #rows == 0 or #parts == 0 then
		viz:Empty()
		return
	end
	local nParts = #parts
	local function amount(value)
		if clock then
			return ns.Viz:Clock(value)
		end
		return ns.Viz:Comma(value)
	end
	local maxValue = 0
	for i = 1, #rows do
		local row = rows[i]
		for p = 1, nParts do
			local value = row[parts[p].key] or 0
			if value > maxValue then
				maxValue = value
			end
		end
	end
	local axis = maxValue > 0 and maxValue or 1
	local width = viz:Width()
	local probe = viz:Font()
	local labelW = 0
	for i = 1, #rows do
		probe:SetText(rows[i].label or "")
		local w = math.ceil(probe:GetStringWidth() or 0)
		if w > labelW then
			labelW = w
		end
	end
	probe:SetText(amount(maxValue))
	local numW = math.ceil(probe:GetStringWidth() or 0) + 4
	probe:Hide()
	if labelW < 36 then
		labelW = 36
	end
	labelW = labelW + 6
	if numW < 36 then
		numW = 36
	end
	local gap = 6
	local barMax = width - labelW - numW - gap
	if barMax < 24 then
		local shrink = math.min(24 - barMax, math.max(0, labelW - 24))
		labelW = labelW - shrink
		barMax = width - labelW - numW - gap
	end
	if barMax < 24 then
		local shrink = math.min(24 - barMax, math.max(0, numW - 24))
		numW = numW - shrink
		barMax = width - labelW - numW - gap
	end
	if barMax < 0 then
		barMax = 0
	end
	local y = 2
	local x = 0
	for p = 1, nParts do
		local part = parts[p]
		local text = L[part.text]
		local w = (#text * 6) + 18
		if x > 0 and x + w > width then
			y = y + 14
			x = 0
		end
		local swatch = viz:Bar()
		swatch:SetPoint("TOPLEFT", x, -(y + 2))
		swatch:SetSize(8, 8)
		swatch:SetVertexColor(part.r, part.g, part.b, 1)
		local font = viz:Font()
		font:SetPoint("TOPLEFT", x + 10, -y)
		font:SetWidth(w - 10)
		font:SetTextColor(part.r, part.g, part.b)
		font:SetText(text)
		x = x + w
	end
	y = y + 18
	for i = 1, #rows do
		local row = rows[i]
		if i > 1 then
			local sep = viz:Bar()
			sep:SetPoint("TOPLEFT", 0, -(y - 2))
			sep:SetSize(width, 1)
			sep:SetVertexColor(0.35, 0.32, 0.26, 0.35)
			y = y + 3
		end
		local groupTop = y
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(labelW - 4)
		name:SetTextColor(0.93, 0.90, 0.78)
		name:SetText(row.label)
		local total = 0
		for p = 1, nParts do
			total = total + (row[parts[p].key] or 0)
		end
		local pcts = PartPercents(row, parts, total)
		local tipLines = {}
		for p = 1, nParts do
			local part = parts[p]
			local value = row[part.key] or 0
			if value > 0 and barMax > 0 then
				local bar = viz:Bar()
				local w = math.floor((value / axis) * barMax + 0.5)
				if w < 2 then
					w = math.min(2, barMax)
				end
				bar:SetPoint("TOPLEFT", labelW, -(y + 2))
				bar:SetSize(w, 8)
				bar:SetVertexColor(part.r, part.g, part.b, 1)
			end
			local num = viz:Font()
			num:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", labelW + barMax + gap + numW, -y)
			num:SetWidth(numW)
			num:SetJustifyH("RIGHT")
			if value > 0 then
				num:SetTextColor(0.93, 0.90, 0.78)
			else
				num:SetTextColor(0.45, 0.43, 0.38)
			end
			num:SetText(amount(value))
			local rightText = amount(value)
			if total > 0 then
				rightText = string.format("%s (%d%%)", rightText, pcts[p])
			end
			tipLines[#tipLines + 1] = {
				left = L[part.text],
				right = rightText,
				r = part.r,
				g = part.g,
				b = part.b,
			}
			y = y + 13
		end
		if total > 0 then
			tipLines[#tipLines + 1] = {
				left = L["Total"],
				right = amount(total),
				r = 0.78,
				g = 0.76,
				b = 0.70,
			}
		end
		local hit = viz:Hit()
		local hitTop = groupTop - 1
		local hitH = (y - groupTop) + 1
		hit:SetPoint("TOPLEFT", 0, -hitTop)
		hit:SetSize(width, hitH)
		hit.topY = hitTop
		hit.botY = hitTop + hitH
		hit.tipTitle = row.label
		hit.tipLines = tipLines
		y = y + 4
	end
	DrawFoot(viz, footer, y)
end

-- One horizontal bar per row with a pinned interactive legend above the scroll.
-- Numbers stay out of the way until hovering a legend button (reveals that
-- part's % down every row) or hovering a row (full breakdown tooltip). Clicking
-- a legend button isolates that part; clicking again or right-clicking restores all.
local function DrawStacks(viz, rows, parts, footer, share, clock)
	if #rows == 0 or #parts == 0 then
		viz:Empty()
		return
	end
	local nParts = #parts
	local nRows = #rows
	local function amount(value)
		if clock then
			return ns.Viz:Clock(value)
		end
		return ns.Viz:Comma(value)
	end

	-- Validate any active legend isolation against this chart's parts.
	local isolatedIdx = nil
	if viz.isolatedPart ~= nil then
		for p = 1, nParts do
			if parts[p].key == viz.isolatedPart then
				isolatedIdx = p
				break
			end
		end
		if not isolatedIdx then
			viz.isolatedPart = nil
		end
	end

	-- Pre-calculate part labels, selection totals, per-row totals, and rounded
	-- percents once per Draw so hover interactions do zero allocations.
	local partLabels = {}
	local partActiveLabels = {}
	local partTotals = {}
	local grandTotal = 0
	for p = 1, nParts do
		local label = L[parts[p].text] or ""
		partLabels[p] = label
		partActiveLabels[p] = "› " .. label
		partTotals[p] = 0
	end

	local rowTotals = {}
	local rowPcts = {}
	local maxTotal = 0
	local maxIsolated = 0
	local isolatedKey = isolatedIdx and parts[isolatedIdx].key or nil
	for i = 1, nRows do
		local row = rows[i]
		local total = 0
		for p = 1, nParts do
			local value = row[parts[p].key] or 0
			total = total + value
			partTotals[p] = partTotals[p] + value
		end
		grandTotal = grandTotal + total
		rowTotals[i] = total
		rowPcts[i] = PartPercents(row, parts, total)
		if total > maxTotal then
			maxTotal = total
		end
		if isolatedKey then
			local isoVal = row[isolatedKey] or 0
			if isoVal > maxIsolated then
				maxIsolated = isoVal
			end
		end
	end

	local selectionRow = {}
	for p = 1, nParts do
		selectionRow[parts[p].key] = partTotals[p]
	end
	local selectionPcts = PartPercents(selectionRow, parts, grandTotal)

	local axis = isolatedIdx and maxIsolated or maxTotal
	if axis < 1 then
		axis = 1
	end

	local width = viz:Width()
	local probe = viz:Font()
	local labelW = 0
	for i = 1, nRows do
		probe:SetText(rows[i].label or "")
		local w = math.ceil(probe:GetStringWidth() or 0)
		if w > labelW then
			labelW = w
		end
	end
	if labelW < 36 then
		labelW = 36
	end
	labelW = labelW + 8

	local isolatedMagnitude = (isolatedIdx ~= nil and not share)
	if isolatedMagnitude then
		probe:SetText(amount(maxIsolated))
	else
		probe:SetText("100%")
	end
	local readoutW = math.ceil(probe:GetStringWidth() or 0) + 6
	if readoutW < 34 then
		readoutW = 34
	end

	local btnWidths = {}
	for p = 1, nParts do
		probe:SetText(partLabels[p])
		local w = math.ceil(probe:GetStringWidth() or 0) + 26
		if w < 44 then
			w = 44
		end
		if w > width then
			w = width
		end
		btnWidths[p] = w
	end
	probe:Hide()

	local gap = 6
	local barMax = width - labelW - readoutW - gap
	if barMax < 24 then
		local avail = width - readoutW - gap - 24
		if avail < labelW then
			labelW = math.max(24, avail)
		end
		barMax = width - labelW - readoutW - gap
		if barMax < 12 then
			barMax = 12
		end
	end

	local rowViews = {}
	local function applyLegendHover(hoverIdx)
		if isolatedIdx then
			return
		end
		local showPart = hoverIdx and parts[hoverIdx] or nil
		for i = 1, nRows do
			local rv = rowViews[i]
			if rv then
				local readout = rv.readout
				if hoverIdx then
					local value = rows[i][showPart.key] or 0
					local pct = rowPcts[i][hoverIdx] or 0
					readout:SetText(PCT_STR[pct] or (pct .. "%"))
					if value > 0 then
						readout:SetTextColor(showPart.r, showPart.g, showPart.b)
					else
						readout:SetTextColor(0.45, 0.43, 0.38)
					end
					readout:Show()
				else
					readout:Hide()
				end
				local segBars = rv.segBars
				for p = 1, nParts do
					local bar = segBars[p]
					if bar then
						if hoverIdx == nil or p == hoverIdx then
							bar:SetAlpha(1)
						else
							bar:SetAlpha(0.22)
						end
					end
				end
			end
		end
	end

	-- Pinned interactive legend above the scroll area.
	local btnH = 20
	local btnGapX = 4
	local btnGapY = 4
	local lx, ly = 0, 0
	for p = 1, nParts do
		local part = parts[p]
		local w = btnWidths[p]
		if lx > 0 and lx + w > width then
			lx = 0
			ly = ly + btnH + btnGapY
		end
		local btn = viz:LegendButton()
		if btn then
			local isIsolated = (isolatedIdx == p)
			local isDimmed = (isolatedIdx ~= nil and not isIsolated)
			btn:SetPoint("TOPLEFT", viz.legendBar, "TOPLEFT", lx, -ly)
			btn:SetSize(w, btnH)
			btn.swatch:SetVertexColor(part.r, part.g, part.b, 1)
			btn.label:SetText(partLabels[p])
			btn.label:SetTextColor(part.r, part.g, part.b)
			local function paintBtn(hovered)
				if isIsolated then
					btn:SetBackdropColor(0.24, 0.19, 0.08, 0.95)
					btn:SetBackdropBorderColor(0.93, 0.78, 0.35, 1)
					btn:SetAlpha(1)
				elseif hovered then
					btn:SetBackdropColor(0.16, 0.14, 0.10, 0.95)
					btn:SetBackdropBorderColor(part.r, part.g, part.b, 0.9)
					btn:SetAlpha(1)
				elseif isDimmed then
					btn:SetBackdropColor(0.06, 0.05, 0.05, 0.65)
					btn:SetBackdropBorderColor(0.20, 0.18, 0.14, 0.6)
					btn:SetAlpha(0.45)
				else
					btn:SetBackdropColor(0.09, 0.08, 0.07, 0.85)
					btn:SetBackdropBorderColor(0.28, 0.24, 0.16, 0.9)
					btn:SetAlpha(1)
				end
			end
			paintBtn(false)
			local partTotal = partTotals[p]
			local selPct = selectionPcts[p] or 0
			local partTipRight = nil
			btn.onEnter = function(self)
				paintBtn(true)
				applyLegendHover(p)
				if not GameTooltip then
					return
				end
				if not partTipRight then
					if grandTotal > 0 then
						partTipRight = string.format("%s (%d%%)", amount(partTotal), selPct)
					else
						partTipRight = amount(partTotal)
					end
				end
				GameTooltip:SetOwner(self, "ANCHOR_LEFT")
				GameTooltip:SetText(partLabels[p], part.r, part.g, part.b)
				GameTooltip:AddDoubleLine(L["Total"], partTipRight, 0.78, 0.76, 0.70, 0.93, 0.90, 0.78)
				GameTooltip:AddLine(isIsolated and L["Click to show all."] or L["Click to isolate."], 0.62, 0.60, 0.54, true)
				GameTooltip:Show()
			end
			btn.onLeave = function(self)
				paintBtn(false)
				applyLegendHover(nil)
				if GameTooltip and GameTooltip:IsOwned(self) then
					GameTooltip:Hide()
				end
			end
			btn.onClick = function(_, mouseButton)
				if mouseButton == "RightButton" then
					if viz.isolatedPart == nil then
						return
					end
					viz.isolatedPart = nil
				elseif viz.isolatedPart == part.key then
					viz.isolatedPart = nil
				else
					viz.isolatedPart = part.key
				end
				viz:Draw()
			end
		end
		lx = lx + w + btnGapX
	end
	viz:SetLegendHeight(ly + btnH)

	local barH = 12
	local rowStep = 20
	local y = 2
	for i = 1, nRows do
		local row = rows[i]
		local total = rowTotals[i]
		local pcts = rowPcts[i]
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -(y + 3))
		name:SetWidth(labelW - 4)
		name:SetTextColor(0.78, 0.76, 0.70)
		name:SetText(row.label)

		-- Subtle full-width groove behind every row so stacked magnitude and
		-- isolated share are immediately readable against 100%.
		local track = viz:Bar()
		track:SetPoint("TOPLEFT", labelW, -(y + 4))
		track:SetSize(barMax, barH)
		track:SetVertexColor(0.10, 0.09, 0.08, 1)

		local segBars = {}
		local segs = {}
		if isolatedIdx then
			local part = parts[isolatedIdx]
			local value = row[part.key] or 0
			if value > 0 then
				local w
				if share then
					w = total > 0 and math.floor((value / total) * barMax + 0.5) or 0
				else
					w = math.floor((value / axis) * barMax + 0.5)
				end
				if w < 2 then
					w = math.min(2, barMax)
				elseif w > barMax then
					w = barMax
				end
				if w > 0 then
					local bar = viz:Bar()
					bar:SetPoint("TOPLEFT", labelW, -(y + 4))
					bar:SetSize(w, barH)
					bar:SetVertexColor(part.r, part.g, part.b, 1)
					segBars[isolatedIdx] = bar
					segs[1] = { x0 = labelW, x1 = labelW + w, p = isolatedIdx, bar = bar }
				end
			end
		elseif total > 0 and (share or axis > 0) then
			local full = barMax
			if not share then
				full = math.floor((total / axis) * barMax + 0.5)
				if full < 2 then
					full = math.min(2, barMax)
				end
			end
			local used = 0
			local lastPart = 0
			for p = 1, nParts do
				if (row[parts[p].key] or 0) > 0 then
					lastPart = p
				end
			end
			for p = 1, nParts do
				local value = row[parts[p].key] or 0
				if value > 0 and used < full then
					local w
					if p == lastPart then
						w = full - used
					else
						w = math.floor((value / total) * full + 0.5)
						if w < 1 then
							w = 1
						end
						if used + w > full then
							w = full - used
						end
					end
					if w > 0 then
						local bar = viz:Bar()
						bar:SetPoint("TOPLEFT", labelW + used, -(y + 4))
						bar:SetSize(w, barH)
						bar:SetVertexColor(parts[p].r, parts[p].g, parts[p].b, 1)
						segBars[p] = bar
						segs[#segs + 1] = { x0 = labelW + used, x1 = labelW + used + w, p = p, bar = bar }
						used = used + w
					end
				end
			end
		end

		local readout = viz:Font()
		readout:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", width, -(y + 3))
		readout:SetWidth(readoutW)
		readout:SetJustifyH("RIGHT")
		if isolatedIdx then
			local part = parts[isolatedIdx]
			local value = row[part.key] or 0
			if isolatedMagnitude then
				readout:SetText(amount(value))
			else
				local pct = pcts[isolatedIdx] or 0
				readout:SetText(PCT_STR[pct] or (pct .. "%"))
			end
			if value > 0 then
				readout:SetTextColor(part.r, part.g, part.b)
			else
				readout:SetTextColor(0.45, 0.43, 0.38)
			end
		else
			readout:Hide()
		end
		rowViews[i] = { readout = readout, segBars = segBars }

		local hit = viz:Hit()
		hit:SetPoint("TOPLEFT", 0, -y)
		hit:SetSize(width, rowStep)
		hit.topY = y
		hit.botY = y + rowStep
		hit.tipTitle = row.label
		hit.segs = segs
		hit.tipBuilder = function()
			local tipLines = {}
			for p = 1, nParts do
				local part = parts[p]
				local value = row[part.key] or 0
				local rightText = amount(value)
				if total > 0 then
					rightText = string.format("%s (%d%%)", rightText, pcts[p])
				end
				tipLines[#tipLines + 1] = {
					partIndex = p,
					left = partLabels[p],
					activeLeft = partActiveLabels[p],
					right = rightText,
					r = part.r,
					g = part.g,
					b = part.b,
				}
			end
			if total > 0 then
				tipLines[#tipLines + 1] = {
					left = L["Total"],
					right = amount(total),
					r = 0.78,
					g = 0.76,
					b = 0.70,
				}
			end
			return tipLines
		end
		y = y + rowStep
	end
	DrawFoot(viz, footer, y)
end

local function ZoneBarColor(instType)
	if instType and ns.Viz and ns.Viz.WhereOrder then
		local order = ns.Viz.WhereOrder
		for i = 1, #order do
			if order[i].key == instType then
				return order[i].r, order[i].g, order[i].b
			end
		end
	end
	return ZONE_R, ZONE_G, ZONE_B
end

-- Time is the bar. Kills and turn-ins stay numbers, because they are not hours.
local function DrawZones(viz, zones, footer)
	local shown = {}
	local maxSeconds = 0
	for i = 1, #(zones or {}) do
		local row = zones[i]
		local seconds = row.seconds or 0
		local kills = row.kills or 0
		local turnins = row.turnins or 0
		if seconds >= 60 or kills > 0 or turnins > 0 then
			shown[#shown + 1] = row
			if seconds > maxSeconds then
				maxSeconds = seconds
			end
		end
	end
	if #shown == 0 then
		viz:Empty()
		return
	end
	local width = viz:Width()
	local nameW = 120
	local clockW = 48
	local killW = 36
	local turnW = 72
	local gap = 6
	local barMax = width - nameW - clockW - killW - turnW - gap
	if barMax < 16 then
		nameW = 88
		barMax = width - nameW - clockW - killW - turnW - gap
	end
	if barMax < 12 then
		barMax = 12
	end
	local y = 2
	local clockRight = nameW + barMax + gap + clockW
	local killsRight = clockRight + killW
	local turnRight = killsRight + turnW
	local function head(text, right, width, r, g, b)
		local font = viz:Font()
		font:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", right, -y)
		font:SetWidth(width)
		font:SetJustifyH("RIGHT")
		font:SetTextColor(r, g, b)
		font:SetText(text)
	end
	head(L["Time"], clockRight, clockW, ZONE_R, ZONE_G, ZONE_B)
	head(L["Kills"], killsRight, killW, KILL_R, KILL_G, KILL_B)
	head(L["Turn-ins"], turnRight, turnW, TURNIN_R, TURNIN_G, TURNIN_B)
	y = y + 16
	for i = 1, #shown do
		local row = shown[i]
		local seconds = row.seconds or 0
		local kills = row.kills or 0
		local turnins = row.turnins or 0
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(nameW - 4)
		name:SetTextColor(0.93, 0.90, 0.78)
		local label
		if row.instType then
			label = ns.Replay:InstanceName(row.inst, row.instType)
		else
			label = ns.Replay:PlaceName(row.map)
		end
		name:SetText(label or L["Unknown zone"])
		if seconds > 0 and maxSeconds > 0 then
			local bar = viz:Bar()
			local w = math.floor((seconds / maxSeconds) * barMax + 0.5)
			if w < 2 then
				w = 2
			end
			bar:SetPoint("TOPLEFT", nameW, -(y + 3))
			bar:SetSize(w, 8)
			local r, g, b = ZoneBarColor(row.instType)
			bar:SetVertexColor(r, g, b, 1)
		end
		local clock = viz:Font()
		clock:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", clockRight, -y)
		clock:SetWidth(clockW)
		clock:SetJustifyH("RIGHT")
		if seconds > 0 then
			clock:SetTextColor(0.93, 0.90, 0.78)
		else
			clock:SetTextColor(0.45, 0.43, 0.38)
		end
		clock:SetText(ns.Viz:Clock(seconds))
		local function count(value, right, width)
			local num = viz:Font()
			num:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", right, -y)
			num:SetWidth(width)
			num:SetJustifyH("RIGHT")
			if value > 0 then
				num:SetTextColor(0.93, 0.90, 0.78)
			else
				num:SetTextColor(0.45, 0.43, 0.38)
			end
			num:SetText(ns.Viz:Comma(value))
		end
		count(kills, killsRight, killW)
		count(turnins, turnRight, turnW)
		y = y + 18
	end
	DrawFoot(viz, footer, y)
end

-- Population pyramid: left-aligned row labels, solo left and grouped right
-- meeting at a shared center spine, normalized to the selection's max.
local function DrawPyramid(viz, rows, footer)
	if #rows == 0 then
		viz:Empty()
		return
	end
	local maxValue = 0
	for i = 1, #rows do
		local solo = rows[i].solo or 0
		local grouped = rows[i].grouped or 0
		if solo > maxValue then
			maxValue = solo
		end
		if grouped > maxValue then
			maxValue = grouped
		end
	end
	local axis = maxValue > 0 and maxValue or 1
	local width = viz:Width()
	local probe = viz:Font()
	local labelW = 0
	for i = 1, #rows do
		probe:SetText(rows[i].label or "")
		local w = math.ceil(probe:GetStringWidth() or 0)
		if w > labelW then
			labelW = w
		end
	end
	probe:SetText(ns.Viz:Comma(maxValue))
	local numW = math.ceil(probe:GetStringWidth() or 0) + 4
	probe:Hide()
	if labelW < 24 then
		labelW = 24
	end
	labelW = labelW + 6
	if numW < 28 then
		numW = 28
	end
	local leftNumLeft = labelW + 2
	local numGap = 6
	local spineW = 1
	local spineGap = 2
	local function computeWing()
		return math.floor((width - leftNumLeft - (2 * numW) - (2 * numGap) - spineW - (2 * spineGap)) / 2)
	end
	local wingMax = computeWing()
	if wingMax < 12 then
		local need = (12 - wingMax) * 2
		local shrinkLabel = math.min(need, math.max(0, labelW - 20))
		labelW = labelW - shrinkLabel
		leftNumLeft = labelW + 2
		wingMax = computeWing()
	end
	if wingMax < 12 then
		local needEach = 12 - wingMax
		local shrinkNum = math.min(needEach, math.max(0, numW - 20))
		numW = numW - shrinkNum
		wingMax = computeWing()
	end
	if wingMax < 0 then
		wingMax = 0
	end
	local leftWingLeft = leftNumLeft + numW + numGap
	local spineX = leftWingLeft + wingMax + spineGap
	local rightWingLeft = spineX + spineW + spineGap
	local rightNumLeft = rightWingLeft + wingMax + numGap
	local y = 2
	local legW = wingMax + numW
	local soloLeg = viz:Font()
	soloLeg:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", spineX - spineGap, -y)
	soloLeg:SetWidth(legW)
	soloLeg:SetJustifyH("RIGHT")
	soloLeg:SetTextColor(SOLO_R, SOLO_G, SOLO_B)
	soloLeg:SetText(L["Solo"])
	local groupLeg = viz:Font()
	groupLeg:SetPoint("TOPLEFT", rightWingLeft, -y)
	groupLeg:SetWidth(legW)
	groupLeg:SetJustifyH("LEFT")
	groupLeg:SetTextColor(GROUP_R, GROUP_G, GROUP_B)
	groupLeg:SetText(L["Grouped"])
	y = y + 16
	local rowsTop = y
	local spine = viz:Bar()
	spine:SetPoint("TOPLEFT", spineX, -(rowsTop - 2))
	spine:SetSize(spineW, (#rows * 18) + 2)
	spine:SetVertexColor(0.45, 0.42, 0.36, 0.55)
	for i = 1, #rows do
		local row = rows[i]
		local solo = row.solo or 0
		local grouped = row.grouped or 0
		local total = solo + grouped
		local name = viz:Font()
		name:SetPoint("TOPLEFT", 0, -y)
		name:SetWidth(labelW - 4)
		name:SetJustifyH("LEFT")
		name:SetTextColor(0.78, 0.76, 0.70)
		name:SetText(row.label)
		local soloNum = viz:Font()
		soloNum:SetPoint("TOPLEFT", leftNumLeft, -y)
		soloNum:SetWidth(numW)
		soloNum:SetJustifyH("RIGHT")
		if solo > 0 then
			soloNum:SetTextColor(0.93, 0.90, 0.78)
			if wingMax > 0 then
				local w = math.floor((solo / axis) * wingMax + 0.5)
				if w < 2 then
					w = math.min(2, wingMax)
				end
				local bar = viz:Bar()
				bar:SetPoint("TOPRIGHT", viz.content, "TOPLEFT", spineX - spineGap, -(y + 2))
				bar:SetSize(w, 10)
				bar:SetVertexColor(SOLO_R, SOLO_G, SOLO_B, 1)
			end
		else
			soloNum:SetTextColor(0.45, 0.43, 0.38)
		end
		soloNum:SetText(ns.Viz:Comma(solo))
		local groupNum = viz:Font()
		groupNum:SetPoint("TOPLEFT", rightNumLeft, -y)
		groupNum:SetWidth(numW)
		groupNum:SetJustifyH("LEFT")
		if grouped > 0 then
			groupNum:SetTextColor(0.93, 0.90, 0.78)
			if wingMax > 0 then
				local w = math.floor((grouped / axis) * wingMax + 0.5)
				if w < 2 then
					w = math.min(2, wingMax)
				end
				local bar = viz:Bar()
				bar:SetPoint("TOPLEFT", rightWingLeft, -(y + 2))
				bar:SetSize(w, 10)
				bar:SetVertexColor(GROUP_R, GROUP_G, GROUP_B, 1)
			end
		else
			groupNum:SetTextColor(0.45, 0.43, 0.38)
		end
		groupNum:SetText(ns.Viz:Comma(grouped))
		local soloRight = ns.Viz:Comma(solo)
		local groupRight = ns.Viz:Comma(grouped)
		if total > 0 then
			local soloPct = math.floor((solo / total) * 100 + 0.5)
			if solo > 0 and grouped > 0 then
				if soloPct < 1 then
					soloPct = 1
				elseif soloPct > 99 then
					soloPct = 99
				end
			end
			local groupPct = 100 - soloPct
			soloRight = string.format("%s (%d%%)", soloRight, soloPct)
			groupRight = string.format("%s (%d%%)", groupRight, groupPct)
		end
		local tipLines = {
			{ left = L["Solo"], right = soloRight, r = SOLO_R, g = SOLO_G, b = SOLO_B },
			{ left = L["Grouped"], right = groupRight, r = GROUP_R, g = GROUP_G, b = GROUP_B },
		}
		if total > 0 then
			tipLines[#tipLines + 1] = {
				left = L["Total"],
				right = ns.Viz:Comma(total),
				r = 0.78,
				g = 0.76,
				b = 0.70,
			}
		end
		local hit = viz:Hit()
		local hitTop = y - 1
		hit:SetPoint("TOPLEFT", 0, -hitTop)
		hit:SetSize(width, 16)
		hit.topY = hitTop
		hit.botY = hitTop + 16
		hit.tipTitle = row.label
		hit.tipLines = tipLines
		y = y + 18
	end
	DrawFoot(viz, footer, y)
end

local function modelRows(model)
	if type(model) ~= "table" then
		return {}, nil
	end
	return model.rows or {}, model.footer
end

-- One list of { label, value, r, g, b }. Pie stores it as slices. Meters
-- stores it as rows. Either drawer can draw either chart.
local function SliceList(model)
	if type(model) ~= "table" then
		return {}
	end
	if type(model.slices) == "table" then
		return model.slices
	end
	return model.rows or {}
end

ns.Viz:RegisterDisplay("pie", {
	label = L["Pie"],
	Draw = function(viz, model)
		model = model or {}
		DrawPie(viz, SliceList(model), model.foot)
	end,
})

ns.Viz:RegisterDisplay("meters", {
	label = L["Bars"],
	Draw = function(viz, model)
		model = model or {}
		DrawMeters(viz, SliceList(model), model.percent and true or false)
	end,
})

ns.Viz:RegisterDisplay("columns", {
	label = L["Columns"],
	Draw = function(viz, model)
		local rows, foot = modelRows(model)
		DrawColumns(viz, rows, foot)
	end,
})

ns.Viz:RegisterDisplay("groups", {
	label = L["Grouped bars"],
	Draw = function(viz, model)
		model = model or {}
		local parts = model.parts
		if type(parts) == "table" and #parts > 0 then
			DrawPartGroups(viz, model.rows or {}, parts, model.footer, model.clock and true or false)
		else
			local rows, foot = modelRows(model)
			DrawGroups(viz, rows, foot)
		end
	end,
})

ns.Viz:RegisterDisplay("stacks", {
	label = L["Stacked bars"],
	Draw = function(viz, model)
		model = model or {}
		DrawStacks(viz, model.rows or {}, model.parts or {}, model.footer, false, model.clock and true or false)
	end,
})

ns.Viz:RegisterDisplay("share", {
	label = L["Normalized"],
	Draw = function(viz, model)
		model = model or {}
		local parts = model.parts
		if type(parts) ~= "table" or #parts == 0 then
			parts = DEFAULT_SHARE_PARTS
		end
		DrawStacks(viz, model.rows or {}, parts, model.footer, true, model.clock and true or false)
	end,
})

ns.Viz:RegisterDisplay("pyramid", {
	label = L["Pyramid"],
	Draw = function(viz, model)
		local rows, foot = modelRows(model)
		DrawPyramid(viz, rows, foot)
	end,
})

ns.Viz:RegisterDisplay("zones", {
	label = L["Zones"],
	Draw = function(viz, model)
		model = model or {}
		DrawZones(viz, model.zones, model.footer)
	end,
})
