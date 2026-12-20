-- DCS Live Map: sends your position to the Live Map app on this PC.
-- Uses the export functions DCS documents in Scripts/Export.lua, plus list_indication
-- (read-only: the text a cockpit screen is showing) for the F-16's HSI.
-- It never reads or changes game files, never sends commands to DCS, and
-- respects the server's export settings.

local HOST, PORT = "127.0.0.1", 42691
local OWN_EVERY, UNITS_EVERY, ROUTE_EVERY = 0.1, 1.0, 5.0 -- seconds
local UNITS_PER_MESSAGE = 40
local SHOTS_EVERY = 0.2       -- only while a missile is flying
local SHOTS_SHARE = 0.01      -- and never more than 1% of the time

local socket, udp
local nextOwn, nextUnits, nextRoute = 0, 0, 0
local unitsSeq = 0
local nextShots, shotsFlying = 0, false

local function note(text)
	if log and log.write then log.write("LiveMap", log.INFO, text) end
end

-- Calls a DCS function; nil if it is missing, blocked by the server or fails.
local function ask(fn, ...)
	if type(fn) ~= "function" then return nil end
	local ok, a, b = pcall(fn, ...)
	if ok then return a, b end
	return nil
end

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\" }
local function quote(s)
	s = tostring(s):gsub('["\\]', ESCAPES):gsub("%c", " ")
	return '"' .. s .. '"'
end

local function num(v, decimals)
	if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then return "null" end
	return string.format("%." .. decimals .. "f", v)
end

local function bool(v) return v and "true" or "false" end

local function send(text) udp:send(text) end

local function geo(x, z)
	local p = ask(LoLoCoordinatesToGeoCoordinates, x, z)
	if type(p) == "table" and p.latitude and p.longitude then return p.latitude, p.longitude end
	return nil
end

-- DCS headings are relative to its flat map grid. This is the angle from true
-- north to grid north here, so the aircraft points the right way on a real map.
local function gridAngle(position)
	if type(position) ~= "table" then return 0 end
	local lat1, lon1 = geo(position.x, position.z)
	local lat2, lon2 = geo(position.x + 1000, position.z)
	if not (lat1 and lat2) then return 0 end
	return math.atan2((lon2 - lon1) * math.cos(math.rad(lat1)), lat2 - lat1)
end

-- Flight checks: a few lines in dcs.log (search for "LiveMap check") that show what DCS
-- really reports for your side, your fuel and weapons in flight. Each thing is written once.
local checked, checkedCount = {}, 0
local function check(key, text)
	if checked[key] or checkedCount >= 60 then return end
	checked[key] = true
	checkedCount = checkedCount + 1
	note("check: " .. text)
end

local function levels(o)
	local t = type(o.Type) == "table" and o.Type or {}
	return tostring(t.level1) .. "/" .. tostring(t.level2) .. "/" .. tostring(t.level3) .. "/" .. tostring(t.level4)
end

-- Fuel, read once a second. DCS documents kg; some aircraft report a share of a full tank instead.
local fuel, nextFuel = nil, 0
local function readFuel(now, me)
	if now < nextFuel then return end
	nextFuel = now + 1
	fuel = nil
	local e = ask(LoGetEngineInfo)
	if type(e) ~= "table" then
		check("nofuel", "no engine data from DCS (blocked by the server, or not in a cockpit)")
		return
	end
	local flow = type(e.FuelConsumption) == "table" and e.FuelConsumption or {}
	fuel = { e.fuel_internal, e.fuel_external, flow.left, flow.right }
	check("fuel:" .. tostring(me and me.Name), "fuel in " .. tostring(me and me.Name) .. ": internal=" .. tostring(e.fuel_internal)
		.. " external=" .. tostring(e.fuel_external) .. " flow left=" .. tostring(flow.left) .. " right=" .. tostring(flow.right))
end

local function sendOwn(me)
	local objects = ask(LoIsObjectExportAllowed)
	local ownship = ask(LoIsOwnshipExportAllowed)
	if not (me and me.LatLongAlt) then
		send('{"t":"own","ok":false,"allowed":' .. bool(ownship ~= false) .. "}")
		return
	end
	local p = me.LatLongAlt
	local sideKey = "side:" .. tostring(me.Name) .. ":" .. tostring(me.CoalitionID)
	if not checked[sideKey] then
		check(sideKey, "you are " .. tostring(me.Name) .. ", CoalitionID=" .. tostring(me.CoalitionID)
			.. ", Coalition=" .. tostring(me.Coalition) .. ", Country=" .. tostring(me.Country))
	end
	local f = fuel or {}
	local flow = (type(f[3]) == "number" or type(f[4]) == "number")
		and ((type(f[3]) == "number" and f[3] or 0) + (type(f[4]) == "number" and f[4] or 0)) or nil
	send(table.concat({
		'{"t":"own","ok":true',
		',"fuel":', num(f[1], 3), ',"fuelx":', num(f[2], 3), ',"flow":', num(flow, 4),
		',"name":', quote(me.Name or "?"),
		',"lat":', num(p.Lat, 6), ',"lon":', num(p.Long, 6),
		',"alt":', num(ask(LoGetAltitudeAboveSeaLevel) or p.Alt, 1),
		',"agl":', num(ask(LoGetAltitudeAboveGroundLevel), 1),
		',"hdg":', num(me.Heading, 4), ',"grid":', num(gridAngle(me.Position), 4),
		',"mag":', num(ask(LoGetMagneticYaw), 4),
		',"ias":', num(ask(LoGetIndicatedAirSpeed), 1),
		',"tas":', num(ask(LoGetTrueAirSpeed), 1),
		',"side":', num(me.CoalitionID, 0),
		',"objects":', bool(objects ~= false), "}",
	}))
end

-- Systems page: flight, configuration, engine and stores readouts, twice a second.
-- Anything an aircraft or server does not report is sent as null and the page hides it.
local SYS_EVERY, STORES_EVERY = 0.1, 1.0
local nextSys, nextStores, stores = 0, 0, "null"

local function both(t, decimals) -- {left, right}
	if type(t) ~= "table" then return "null" end
	return "[" .. num(t.left, decimals) .. "," .. num(t.right, decimals) .. "]"
end

local function part(m, key) -- 0 = in or up, 1 = out or down
	local p = type(m) == "table" and m[key]
	return num(type(p) == "table" and p.value or nil, 2)
end

local function readStores()
	local p = ask(LoGetPayloadInfo)
	if type(p) ~= "table" then stores = "null" return end
	local names, counts, stations = {}, {}, {}
	if type(p.Stations) == "table" then
		local order = {}
		for i in pairs(p.Stations) do
			if type(i) == "number" then order[#order + 1] = i end
		end
		table.sort(order)
		for n = 1, math.min(#order, 24) do
			local i = order[n]
			local s = p.Stations[i]
			local w = type(s) == "table" and s.weapon
			local name
			if type(w) == "table" and type(s.count) == "number" and s.count > 0 then
				name = ask(LoGetNameByType, w.level1, w.level2, w.level3, w.level4)
				if type(name) ~= "string" or name == "" then name = "Store" end
				if not counts[name] then names[#names + 1] = name; counts[name] = 0 end
				counts[name] = counts[name] + s.count
			end
			stations[#stations + 1] = '{"i":' .. num(i, 0) .. ',"n":' .. (name and quote(name) or "null")
				.. ',"c":' .. num(name and s.count or 0, 0) .. "}"
		end
	end
	table.sort(names)
	local items = {}
	for i = 1, math.min(#names, 12) do
		items[i] = '{"n":' .. quote(names[i]) .. ',"c":' .. num(counts[names[i]], 0) .. "}"
	end
	if #names > 0 then check("stations", "stations as DCS numbers them: " .. table.concat(stations, " ")) end
	local gun = type(p.Cannon) == "table" and p.Cannon.shells or nil
	stores = '{"gun":' .. num(gun, 0) .. ',"now":' .. num(p.CurrentStation, 0) .. ',"list":[' .. table.concat(items, ",")
		.. '],"st":[' .. table.concat(stations, ",") .. "]}"
end

-- F-16 cockpit gauges, read from the instrument panel the way DCS documents (GetDevice(0)).
-- Each gauge: panel argument, real values, needle positions (from the aircraft's mainpanel_init.lua).
local PSI = { { 0, 500, 1000, 2000, 3000, 3500, 4000 }, { 0, 0.170, 0.302, 0.496, 0.694, 0.828, 1 } }
local TANK = { { 0, 500, 1000, 1500, 2000, 2500, 3000, 3500, 4000, 4200 }, { 0, 0.1, 0.2, 0.301, 0.401, 0.502, 0.603, 0.702, 0.801, 0.84 } }
local F16_GAUGES = {
	{ "rpm", 95, { 0, 20, 40, 60, 65, 70, 80, 90, 100, 110 }, { 0, 0.114, 0.233, 0.346, 0.377, 0.437, 0.57, 0.705, 0.855, 1 }, 1 },
	{ "ftit", 96, { 0, 200, 700, 800, 900, 1000, 1100, 1200 }, { 0, 0.026, 0.341, 0.530, 0.708, 0.882, 0.940, 1 }, 0 },
	{ "oil", 93, { 0, 100 }, { 0, 1 }, 0 },
	{ "noz", 94, { 0, 20, 40, 60, 80, 100, 103 }, { 0, 0.185, 0.36, 0.533, 0.715, 0.894, 1 }, 0 },
	{ "hyda", 615, PSI[1], PSI[2], 0 }, { "hydb", 616, PSI[1], PSI[2], 0 },
	{ "epu", 617, { 0, 20, 40, 60, 80, 100 }, { 0, 0.258, 0.416, 0.573, 0.731, 1 }, 0 },
	{ "al", 613, TANK[1], TANK[2], 0 }, { "fr", 614, TANK[1], TANK[2], 0 },
	{ "cabin", 618, { 0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50 }, { 0, 0.094, 0.194, 0.294, 0.394, 0.496, 0.597, 0.698, 0.798, 0.899, 1 }, 1 },
}
local F16_LIGHTS = {
	{ 117, "MASTER CAUTION" }, { 126, "ENG FIRE" }, { 127, "ENGINE" }, { 129, "HYD/OIL PRESS" }, { 130, "FLCS" }, { 131, "DBU ON" },
	{ 133, "TO/LDG CONFIG" }, { 134, "CANOPY" }, { 135, "OXY LOW" }, { 121, "TF FAIL" },
	{ 630, "FLCS FAULT" }, { 631, "ENGINE FAULT" }, { 632, "AVIONICS FAULT" }, { 633, "SEAT NOT ARMED" }, { 634, "ELEC SYS" }, { 635, "SEC" },
	{ 636, "EQUIP HOT" }, { 637, "NWS FAIL" }, { 638, "PROBE HEAT" }, { 639, "FUEL/OIL HOT" }, { 640, "RADAR ALT" }, { 641, "ANTI SKID" },
	{ 642, "CADC" }, { 643, "INLET ICING" }, { 644, "IFF" }, { 645, "HOOK" }, { 646, "STORES CONFIG" }, { 647, "OVERHEAT" },
	{ 649, "OBOGS" }, { 650, "ATF NOT ENGAGED" }, { 651, "EEC" }, { 653, "CABIN PRESS" }, { 654, "FWD FUEL LOW" }, { 655, "BUC" },
	{ 658, "AFT FUEL LOW" }, { 512, "MAIN GEN" }, { 515, "STBY GEN" }, { 513, "FLCS PMG" }, { 517, "EPU GEN" }, { 516, "EPU PMG" },
	{ 521, "ACFT BATT FAIL" }, { 526, "EPU RUN" }, { 524, "HYDRAZN" }, { 523, "EPU AIR" }, { 446, "JFS RUN" },
	{ 113, "AR RDY" }, { 114, "AR/NWS" }, { 115, "AR DISC" },
}

local function real(v, values, needle) -- needle position back to the value it points at
	if type(v) ~= "number" then return nil end
	if v <= needle[1] then return values[1] end
	for i = 2, #needle do
		if v <= needle[i] then
			return values[i - 1] + (values[i] - values[i - 1]) * (v - needle[i - 1]) / (needle[i] - needle[i - 1])
		end
	end
	return values[#values]
end

-- Three counter drums (ten-thousands, thousands, hundreds) read as one number.
local function drums(panel, big, mid, small)
	local a, b, c = panel:get_argument_value(big), panel:get_argument_value(mid), panel:get_argument_value(small)
	if type(a) ~= "number" or type(b) ~= "number" or type(c) ~= "number" then return nil end
	a, b, c = a * 10, b * 10, c * 10
	local thousands = math.floor(b + (c < 9.7 and 0.02 or 0)) % 10
	local tens = math.floor(a + (b < 9.7 and 0.02 or 0)) % 10
	return tens * 10000 + thousands * 1000 + (c % 10) * 100
end

local function f16Gauges()
	local panel = GetDevice(0)
	if type(panel) ~= "table" and type(panel) ~= "userdata" then return nil end
	if panel.update_arguments then panel:update_arguments() end
	local out = {}
	for _, g in ipairs(F16_GAUGES) do
		out[#out + 1] = '"' .. g[1] .. '":' .. num(real(panel:get_argument_value(g[2]), g[3], g[4]), g[5])
	end
	local total, flow = drums(panel, 730, 731, 732), drums(panel, 88, 89, 90)
	out[#out + 1] = '"tot":' .. num(total, 0)
	out[#out + 1] = '"ff":' .. num(flow, 0)
	local lit = {}
	for _, l in ipairs(F16_LIGHTS) do
		local v = panel:get_argument_value(l[1])
		if type(v) == "number" and v > 0.3 then lit[#lit + 1] = '"' .. l[2] .. '"' end
	end
	if not checked.f16 then
		check("f16", "F-16 gauges: " .. table.concat(out, " ") .. ", lit " .. table.concat(lit, " ") .. ", fuel drums "
			.. tostring(panel:get_argument_value(730)) .. " " .. tostring(panel:get_argument_value(731)) .. " " .. tostring(panel:get_argument_value(732))
			.. ", flow drums " .. tostring(panel:get_argument_value(88)) .. " " .. tostring(panel:get_argument_value(89)) .. " " .. tostring(panel:get_argument_value(90)))
	end
	return "{" .. table.concat(out, ",") .. ',"lit":[' .. table.concat(lit, ",") .. "]}"
end

local function cockpit(me)
	if me.Name ~= "F-16C_50" or type(GetDevice) ~= "function" then return "null" end
	local ok, text = pcall(f16Gauges)
	if ok and text then return text end
	if not ok then check("f16fail", "F-16 gauges could not be read: " .. tostring(text)) end
	return "null"
end

-- The F-16's HSI is a small screen, not needles, so its values are read as the text it shows
-- (list_indication, read-only): the mode, the course you dialled in and the range window.
local function shownText(id)
	local ok, text = pcall(list_indication, id)
	if not ok or type(text) ~= "string" then return nil end
	local out, lines = {}, {}
	for l in (text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = l end
	for i = 1, #lines - 2 do
		if lines[i]:match("^%-%-%-+$") then out[lines[i + 1]] = lines[i + 2] end
	end
	return out, text
end
-- Finds the cockpit screen that shows a given item (by name), remembers which one it is, and returns its text.
local screenId, nextScreenScan = {}, {}
local function screen(now, marker, what)
	if type(list_indication) ~= "function" then return nil end
	if not screenId[marker] then
		if now < (nextScreenScan[marker] or 0) then return nil end
		nextScreenScan[marker] = now + 5
		for id = 0, 40 do
			local t, raw = shownText(id)
			if t and t[marker] then
				screenId[marker] = id
				check("screen" .. marker, what .. " is display " .. id .. ": " .. raw:gsub("%-%-%-+", "|"):gsub("%s+", " "):sub(1, 700))
				break
			end
		end
		if not screenId[marker] then check("noscreen" .. marker, what .. " display not found (is the jet powered?)") return nil end
	end
	local t = shownText(screenId[marker])
	if not t or not t[marker] then screenId[marker] = nil return nil end
	return t
end

local function ehsi(now, me)
	if me.Name ~= "F-16C_50" then return "null" end
	local t = screen(now, "Course Indicator Value", "F-16 HSI")
	if not t then return "null" end
	local left, right = t["Mode Left"] or "", t["Mode Right"] or ""
	local whole, tenth = tonumber(t["Range Indicator Value"] or ""), tonumber(t["Range Indicator DIGIT"] or "")
	return table.concat({
		'{"pls":', left == "PLS" and "true" or "false",
		',"mode":', (right == "TCN" or right == "NAV") and ('"' .. right .. '"') or "null",
		',"crs":', num(tonumber(t["Course Indicator Value"]), 0),
		',"rng":', num(whole and (whole + (tenth or 0) / 10) or nil, 1), "}",
	})
end

-- F/A-18C: needles and lamps from the instrument panel (numbers from the aircraft's mainpanel_init.lua and lamps.lua),
-- engine and fuel figures from the text on the IFEI (the engine and fuel display).
local F18_GAUGES = {
	{ "hyd1", 310, { 0, 5000 }, { 0, 1 }, 0 }, { "hyd2", 311, { 0, 5000 }, { 0, 1 }, 0 },
	{ "brk", 242, { 0, 1000, 2000, 3000, 4000, 5000 }, { 0, 0.036, 0.338, 0.636, 0.924, 1 }, 0 },
	{ "cabin", 285, { 0, 5, 10, 15, 20, 25, 30, 35, 40, 45, 50 }, { 0, 0.117, 0.2245, 0.3225, 0.411, 0.506, 0.609, 0.717, 0.823, 0.914, 1 }, 1 },
}
local F18_LIGHTS = {
	{ 13, "MASTER CAUTION" }, { 10, "FIRE LEFT" }, { 26, "FIRE RIGHT" }, { 29, "FIRE APU" }, { 17, "L BLEED" }, { 18, "R BLEED" },
	{ 298, "CK SEAT" }, { 299, "APU ACC" }, { 300, "BATT SW" }, { 301, "FCS HOT" }, { 302, "GEN TIE" }, { 304, "FUEL LO" },
	{ 305, "FCES" }, { 307, "L GEN" }, { 308, "R GEN" }, { 376, "APU READY" }, { 19, "SPD BRK" }, { 294, "HOOK" },
	{ 166, "NOSE GEAR" }, { 165, "LEFT GEAR" }, { 167, "RIGHT GEAR" }, { 163, "HALF FLAPS" }, { 164, "FULL FLAPS" }, { 162, "FLAPS" },
}
local function digits(s) return type(s) == "string" and tonumber((s:gsub("[^%d%.]", ""))) or nil end
local function f18Gauges(now)
	local panel = GetDevice(0)
	if type(panel) ~= "table" and type(panel) ~= "userdata" then return nil end
	if panel.update_arguments then panel:update_arguments() end
	local out = {}
	for _, g in ipairs(F18_GAUGES) do
		out[#out + 1] = '"' .. g[1] .. '":' .. num(real(panel:get_argument_value(g[2]), g[3], g[4]), g[5])
	end
	local t = screen(now, "txt_RPM_L", "F/A-18 IFEI") or {}
	local function pair(name, scale)
		local l, r = digits(t[name .. "_L"]), digits(t[name .. "_R"])
		return '"' .. name:sub(5):lower() .. '":[' .. num(l and l * scale, 0) .. "," .. num(r and r * scale, 0) .. "]"
	end
	out[#out + 1] = pair("txt_RPM", 1)
	out[#out + 1] = pair("txt_TEMP", 1)
	out[#out + 1] = pair("txt_FF", 100) -- the display shows pounds per hour in hundreds
	out[#out + 1] = pair("txt_OilPress", 1)
	-- The two fuel lines are marked T (total) and I (internal) in the normal mode.
	local up, down = t.txt_FUEL_UP or "", t.txt_FUEL_DOWN or ""
	local total = up:find("T") and digits(up) or down:find("T") and digits(down) or digits(up)
	local inside = down:find("I") and digits(down) or up:find("I") and digits(up) or nil
	out[#out + 1] = '"tot":' .. num(total, 0)
	out[#out + 1] = '"int":' .. num(inside, 0)
	out[#out + 1] = '"bingo":' .. num(digits(t.txt_BINGO), 0)
	local lit = {}
	for _, l in ipairs(F18_LIGHTS) do
		local v = panel:get_argument_value(l[1])
		if type(v) == "number" and v > 0.3 then lit[#lit + 1] = '"' .. l[2] .. '"' end
	end
	if not checked.f18 then check("f18", "F/A-18 gauges: " .. table.concat(out, " ") .. ", lit " .. table.concat(lit, " ")) end
	return "{" .. table.concat(out, ",") .. ',"lit":[' .. table.concat(lit, ",") .. "]}"
end
local function hornet(now, me)
	if me.Name ~= "FA-18C_hornet" or type(GetDevice) ~= "function" then return "null" end
	local ok, text = pcall(f18Gauges, now)
	if ok and text then return text end
	if not ok then check("f18fail", "F/A-18 gauges could not be read: " .. tostring(text)) end
	return "null"
end

-- C-130J: the overhead panel's number windows are small screens, read as the text they show (list_indication, read-only).
-- Their items have no fixed names, so the values are taken in the order they are drawn, and the block of windows is
-- found by its shape: the total-fuel window is followed by eight tank windows whose amounts add up to the total.
-- Window order from the aircraft's device_init.lua: DC volts, total fuel, tanks 1-4, aux L/R, ext L/R, APU NG, APU EGT,
-- bleed, air cond x2, cabin rate, cabin alt, diff press, landing alt, fuel press, aux hydraulic press.
local function shownList(id)
	local ok, text = pcall(list_indication, id)
	if not ok or type(text) ~= "string" then return nil end
	local out, lines = {}, {}
	for l in (text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = l end
	for i = 1, #lines - 2 do
		-- each window starts with a background item that has no text: skip those
		if lines[i]:match("^%-%-%-+$") and lines[i + 2] ~= "" and not lines[i + 2]:match("^%-%-%-%-%-%-%-%-+$") then out[#out + 1] = lines[i + 2] end
	end
	return out
end
local hercAt, hercText, nextHerc, hercDumpAt = nil, "null", 0, nil
-- Once, half a minute into a C-130J flight: write what the larger screens show (engine and system pages, flight computer,
-- radio) to dcs.log, so their layout can be worked out from a real flight. Read-only, and only ever done one time.
local function hercDump()
	local lines = 0
	for id = 0, 70 do
		local t = shownList(id)
		if t and #t > 3 and lines < 24 then
			lines = lines + 1
			note("check: C-130J screen " .. id .. " (" .. #t .. " items): " .. table.concat(t, " | "):gsub("%s+", " "):sub(1, 1500))
		end
	end
end
local function hercRead()
	local function first(id) local t = shownList(id) return t and tonumber(t[1]) or nil end
	if not hercAt then
		local seen = {}
		for id = 0, 70 do
			local t = shownList(id)
			if t and #t > 0 and #t <= 3 then seen[#seen + 1] = id .. ":[" .. table.concat(t, ",") .. "]" end
		end
		check("hercAll", "C-130J number windows: " .. table.concat(seen, " "):sub(1, 900))
		for id = 1, 60 do
			local total, sum, okAll = first(id), 0, true
			if total and total > 0 then
				for k = 1, 8 do
					local v = first(id + k)
					if not v and k <= 6 then okAll = false break end -- the two external tanks show dashes when not fitted
					sum = sum + (v or 0)
				end
				if okAll and math.abs(sum - total) <= math.max(200, total * 0.03) then hercAt = id break end
			end
		end
		if not hercAt then check("hercNone", "C-130J fuel windows not found (is the aircraft powered?)") return "null" end
		check("hercAt", "C-130J total fuel is display " .. hercAt)
	end
	local k = hercAt
	local function decimal(id) -- windows drawn as whole part, dot, tenths
		local t = shownList(id)
		local whole = t and tonumber(t[1])
		return whole and (whole + (tonumber(t[3]) or 0) / 10) or nil
	end
	local total = first(k)
	if not total then hercAt = nil return "null" end
	local function list(from, to)
		local out = {}
		for id = from, to do out[#out + 1] = num(first(id), 0) end
		return "[" .. table.concat(out, ",") .. "]"
	end
	return table.concat({
		'{"tot":', num(total, 0), ',"tanks":', list(k + 1, k + 4), ',"aux":', list(k + 5, k + 6), ',"ext":', list(k + 7, k + 8),
		',"apuN":', num(first(k + 9), 0), ',"apuEgt":', num(first(k + 10), 0), ',"bleed":', num(first(k + 11), 0),
		',"cabin":', num(first(k + 15), 0), ',"diff":', num(decimal(k + 16), 1), ',"fpress":', num(first(k + 18), 0),
		',"hyd":', num(first(k + 19), 0), ',"dcv":', num(decimal(k - 1), 1), "}",
	})
end
local function hercules(now, me)
	if type(me.Name) ~= "string" or me.Name:sub(1, 6) ~= "C-130J" or type(list_indication) ~= "function" then return "null" end
	hercDumpAt = hercDumpAt or now + 30
	if hercDumpAt and now >= hercDumpAt and not checked.hercDump then
		checked.hercDump = true
		pcall(hercDump)
	end
	if now >= nextHerc then
		nextHerc = now + (hercAt and 0.5 or 5)
		local ok, text = pcall(hercRead)
		hercText = ok and text or "null"
		if not ok then check("hercFail", "C-130J windows could not be read: " .. tostring(text)) end
		if hercText ~= "null" then check("herc", "C-130J values: " .. hercText) end
	end
	return hercText
end

local function sendSys(now, me)
	if now >= nextStores then
		nextStores = now + STORES_EVERY
		readStores()
	end
	local e = ask(LoGetEngineInfo)
	if type(e) ~= "table" then e = {} end
	local m = ask(LoGetMechInfo)
	local acc = ask(LoGetAccelerationUnits)
	local snares = ask(LoGetSnares)
	local wind = ask(LoGetVectorWindVelocity)
	local from, speed
	if type(wind) == "table" and type(wind.x) == "number" and type(wind.z) == "number" then
		speed = math.sqrt(wind.x * wind.x + wind.z * wind.z)
		from = math.atan2(-wind.z, -wind.x) + gridAngle(me.Position) -- where it blows from, true
	end
	local warn = {}
	local mcp = ask(LoGetMCPState)
	if type(mcp) == "table" then
		for k, v in pairs(mcp) do
			if v == true and k ~= "AutopilotOn" then warn[#warn + 1] = quote(k) end
		end
		table.sort(warn)
	end
	local key = "sys:" .. tostring(me.Name)
	if not checked[key] then
		check(key, "systems in " .. tostring(me.Name) .. ": gear/flaps " .. (type(m) == "table" and "yes" or "no")
			.. ", stores " .. (stores ~= "null" and "yes" or "no") .. ", chaff/flare " .. (type(snares) == "table" and "yes" or "no")
			.. ", warnings " .. (type(mcp) == "table" and "yes" or "no") .. ", engine " .. (next(e) and "yes" or "no")
			.. ", wind x=" .. tostring(type(wind) == "table" and wind.x) .. " z=" .. tostring(type(wind) == "table" and wind.z)
			.. ", G=" .. tostring(type(acc) == "table" and acc.y) .. ", AoA=" .. tostring(ask(LoGetAngleOfAttack))
			.. ", RPM left=" .. tostring(type(e.RPM) == "table" and e.RPM.left) .. " right=" .. tostring(type(e.RPM) == "table" and e.RPM.right))
	end
	local pitch, bank = ask(LoGetADIPitchBankYaw)
	send(table.concat({
		'{"t":"sys","pitch":', num(pitch, 4), ',"bank":', num(bank, 4),
		',"mach":', num(ask(LoGetMachNumber), 3),
		',"g":', num(type(acc) == "table" and acc.y or nil, 2),
		',"aoa":', num(ask(LoGetAngleOfAttack), 4),
		',"vv":', num(ask(LoGetVerticalVelocity), 1),
		',"ralt":', num(ask(LoGetRadarAltimeter), 1),
		',"wd":', num(from, 3), ',"ws":', num(speed, 1),
		',"gear":', part(m, "gear"), ',"flaps":', part(m, "flaps"), ',"brake":', part(m, "speedbrakes"),
		',"hook":', part(m, "hook"), ',"canopy":', part(m, "canopy"),
		',"rpm":', both(e.RPM, 1), ',"temp":', both(e.Temperature, 0),
		',"chaff":', num(type(snares) == "table" and snares.chaff or nil, 0),
		',"flare":', num(type(snares) == "table" and snares.flare or nil, 0),
		',"stores":', stores, ',"f16":', cockpit(me), ',"ehsi":', ehsi(now, me), ',"f18":', hornet(now, me), ',"c130":', hercules(now, me),',"warn":[', table.concat(warn, ","), "]}",
	}))
end

local function kind(o)
	local t = o.Type
	local level = type(t) == "table" and t.level1 or 0
	if level == 1 then return (t.level2 == 2) and "heli" or "air" end
	if level == 3 then return "sea" end
	return "ground"
end

-- wsTypes.lua: level1 4 is a weapon, level2 4 is a missile.
local function weapon(o)
	local t = o.Type
	if type(t) ~= "table" or t.level1 ~= 4 then return false, false end
	local key = "weapon:" .. tostring(o.Name)
	if not checked[key] then check(key, "weapon in flight: " .. tostring(o.Name) .. ", type levels " .. levels(o)
		.. ", CoalitionID=" .. tostring(o.CoalitionID) .. (t.level2 == 4 and " (shown as a missile)" or " (not shown)")) end
	return true, t.level2 == 4
end

local function shot(id, o, me)
	local p = o.LatLongAlt
	return table.concat({
		'{"id":', quote(id), ',"n":', quote(o.Name or "?"),
		',"f":', bool(o.CoalitionID ~= nil and o.CoalitionID == me.CoalitionID),
		',"lat":', num(p.Lat, 5), ',"lon":', num(p.Long, 5), ',"hdg":', num(o.Heading, 3), "}",
	})
end

local function sendShots(shots, started)
	if #shots > 0 or shotsFlying then -- one empty message at the end clears them
		send('{"t":"shots","list":[' .. table.concat(shots, ",", 1, math.min(#shots, UNITS_PER_MESSAGE)) .. "]}")
	end
	shotsFlying = #shots > 0
	local now = socket.gettime()
	nextShots = now + math.max(SHOTS_EVERY, (now - started) / SHOTS_SHARE)
end

-- Between two full scans, look only at missiles.
local function trackShots(me)
	local started, shots = socket.gettime(), {}
	local objects = me and ask(LoGetWorldObjects, "units")
	if type(objects) == "table" then
		for id, o in pairs(objects) do
			local _, missile = weapon(o)
			if missile and o.LatLongAlt then shots[#shots + 1] = shot(id, o, me) end
		end
	end
	sendShots(shots, started)
end

local function sendUnits(me)
	local started, shots = socket.gettime(), {}
	unitsSeq = unitsSeq + 1
	local items = {}
	local myId = ask(LoGetPlayerPlaneId)
	local objects = me and ask(LoGetWorldObjects, "units")
	if type(objects) == "table" then
		for id, o in pairs(objects) do
			local p = o.LatLongAlt
			local flags = type(o.Flags) == "table" and o.Flags or {}
			local isWeapon, missile = weapon(o)
			if missile and p then shots[#shots + 1] = shot(id, o, me) end
			if id ~= myId and p and not isWeapon and flags.Born ~= false and not flags.Static then
				items[#items + 1] = table.concat({
					'{"id":', quote(id), ',"n":', quote(o.Name or "?"),
					',"k":"', kind(o), '","f":', bool(o.CoalitionID ~= nil and o.CoalitionID == me.CoalitionID),
					',"lat":', num(p.Lat, 5), ',"lon":', num(p.Long, 5),
					',"alt":', num(p.Alt, 0), ',"hdg":', num(o.Heading, 3), "}",
				})
			end
		end
	end
	if #items > 0 and not checked.units then
		local sides = {}
		for _, o in pairs(objects) do
			local k = tostring(o.CoalitionID) .. "=" .. tostring(o.Coalition)
			sides[k] = (sides[k] or 0) + 1
		end
		local list = {}
		for k, n in pairs(sides) do list[#list + 1] = k .. " x" .. n end
		table.sort(list)
		check("units", "the server shares units. CoalitionID=Coalition and how many: " .. table.concat(list, ", "))
	end
	local parts = math.max(1, math.ceil(#items / UNITS_PER_MESSAGE))
	for part = 1, parts do
		local first = (part - 1) * UNITS_PER_MESSAGE + 1
		local last = math.min(part * UNITS_PER_MESSAGE, #items)
		send('{"t":"units","seq":' .. unitsSeq .. ',"part":' .. part .. ',"parts":' .. parts
			.. ',"list":[' .. table.concat(items, ",", first, last) .. "]}")
	end
	sendShots(shots, started)
end

local function sendRoute()
	local r = ask(LoGetRoute)
	if type(r) ~= "table" or type(r.route) ~= "table" then return end
	local points = {}
	for _, w in pairs(r.route) do
		if type(w) == "table" and type(w.world_point) == "table" then points[#points + 1] = w end
	end
	table.sort(points, function(a, b) return (a.this_point_num or 0) < (b.this_point_num or 0) end)
	local items = {}
	for _, w in ipairs(points) do
		local lat, lon = geo(w.world_point.x, w.world_point.z)
		if lat then
			items[#items + 1] = '{"n":' .. num(w.this_point_num, 0)
				.. ',"lat":' .. num(lat, 5) .. ',"lon":' .. num(lon, 5) .. "}"
		end
	end
	local goal = type(r.goto_point) == "table" and r.goto_point.this_point_num
	send('{"t":"route","next":' .. num(goal, 0) .. ',"list":[' .. table.concat(items, ",") .. "]}")
end

local function open()
	if udp then return end
	package.path = package.path .. ";.\\LuaSocket\\?.lua"
	package.cpath = package.cpath .. ";.\\LuaSocket\\?.dll"
	socket = require("socket")
	local s = assert(socket.udp())
	s:settimeout(0)
	assert(s:setpeername(HOST, PORT))
	udp = s
	nextOwn, nextUnits, nextRoute = 0, 0, 0
	nextShots, shotsFlying = 0, false
	checked, checkedCount, fuel, nextFuel = {}, 0, nil, 0
	nextSys, nextStores, stores = 0, 0, "null"
	note("sending to " .. HOST .. ":" .. PORT)
end

local function step()
	if not udp then return end
	local now = socket.gettime()
	if now < nextOwn then return end
	nextOwn = now + OWN_EVERY
	local me = ask(LoGetSelfData)
	readFuel(now, me)
	sendOwn(me)
	if me and me.LatLongAlt and now >= nextSys then
		nextSys = now + SYS_EVERY
		sendSys(now, me)
	end
	if now >= nextUnits then
		nextUnits = now + UNITS_EVERY
		sendUnits(me)
	elseif shotsFlying and now >= nextShots then
		trackShots(me)
	end
	if now >= nextRoute then
		nextRoute = now + ROUTE_EVERY
		if me then sendRoute() end
	end
end

local function close()
	if not udp then return end
	pcall(send, '{"t":"stop"}')
	udp:close()
	udp = nil
end

-- Run the export functions that were already installed, then ours.
local prevStart, prevAfter, prevStop = LuaExportStart, LuaExportAfterNextFrame, LuaExportStop
local failed = false

function LuaExportStart()
	if prevStart then prevStart() end
	failed = false
	local ok, err = pcall(open)
	if not ok then note("could not start: " .. tostring(err)) end
end

function LuaExportAfterNextFrame()
	if prevAfter then prevAfter() end
	local ok, err = pcall(step)
	if not ok and not failed then
		failed = true -- log once, not every frame
		note("error: " .. tostring(err))
	end
end

function LuaExportStop()
	pcall(close)
	if prevStop then prevStop() end
end
