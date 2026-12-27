-- DCS Live Map: sends your position to the Live Map app on this PC.
-- Uses the export functions DCS documents in Scripts/Export.lua, plus list_indication
-- (read-only: the text a cockpit screen is showing) for the F-16's HSI and DED, the C-130J's CNI-MU and a few other screens.
-- It never changes game files (it only reads the page layouts of the F-16's DED and the C-130J's CNI-MU) and respects
-- the server's export settings. The one thing it ever does in the cockpit: when you tap a key on the app's CNI page in a
-- C-130J, it presses that same CNI-MU key, the way a mouse click does. Nothing else can be pressed.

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

-- The F-16's DED (the small data entry display) is a text screen of 5 lines of 24 characters. list_indication gives the
-- text of each field but not where it sits. The jet's own page layouts say where: they are plain files in the game
-- folder, read here once (read-only, nothing is changed) so every field lands where the cockpit shows it.
local DED_DIR = "Mods/aircraft/F-16C/Cockpit/Scripts/Displays/Common/indicator/DED/"
local dedPages, dedId, dedScanAt, dedReadAt, dedLast = nil, nil, 0, 0, "null"

local function gameOpen(path) -- reads a file of the game, never writes. DCS runs with the game folder as the current folder; try next to it as well
	local roots = { "" }
	local ok, lfs = pcall(require, "lfs")
	if ok and type(lfs) == "table" and lfs.currentdir then
		local dir = tostring(lfs.currentdir()):gsub("[/\\]+$", "")
		roots[#roots + 1] = dir .. "/"
		roots[#roots + 1] = dir .. "/../"
	end
	for _, root in ipairs(roots) do
		local f = io.open(root .. path, "r")
		if f then
			local text = f:read("*a")
			f:close()
			return text
		end
	end
	return nil
end
local function dedOpen(rel) return gameOpen(DED_DIR .. rel) end

local function dedLayouts() -- a list of pages, each: field name -> { column, line, inverse }
	if dedPages ~= nil then return dedPages end
	dedPages = false
	local ok, why = pcall(function()
		local index = dedOpen("DED_Pages_init.lua")
		if not index then error("layout files not found") end
		local pages, seen = {}, {}
		for rel in index:gmatch('DED_PagesPath%s*%.%.%s*"([^"]+%.lua)"') do
			local source = not seen[rel] and dedOpen("Pages/" .. rel)
			seen[rel] = true
			local chunk = source and loadstring(source, rel)
			if chunk then
				local at = {}
				local function put(name, pos, inverse)
					if type(name) == "string" and type(pos) == "table" and tonumber(pos[1]) and tonumber(pos[2]) then
						at[name] = { tonumber(pos[1]), tonumber(pos[2]), inverse }
					end
				end
				local env = {
					addText = function(name, _, pos, inv)
						put(name, pos, inv == true)
						if type(inv) == "table" then put(tostring(name) .. "_inv", pos, true) end
					end,
					addAsteriscs = function(name, pos, length)
						if type(pos) ~= "table" then return end
						put(tostring(name) .. "_lhs", pos, false)
						put(tostring(name) .. "_rhs", { (tonumber(pos[1]) or 0) + (tonumber(length) or 0) + 1, pos[2] }, false)
					end,
					addLocalPlaceholder = function(name) return { name = name } end,
					addBigOFF = function() return {} end,
					dofile = function() end,
				}
				setfenv(chunk, setmetatable(env, { __index = _G }))
				pcall(chunk) -- whatever a page managed to declare before failing is kept
				if next(at) then pages[#pages + 1] = at end
			end
		end
		if #pages == 0 then error("no page layouts could be read") end
		dedPages = pages
		check("dedpages", "F-16 DED layouts read: " .. #pages .. " pages")
	end)
	if not ok then check("dedpages", "F-16 DED layouts not available: " .. tostring(why)) end
	return dedPages
end

local function dedRule(l) return l ~= nil and #l > 20 and l:match("^%-+$") ~= nil end
local function dedItems(id) -- the fields a screen is showing now, in order: { name, text }
	local ok, text = pcall(list_indication, id)
	if not ok or type(text) ~= "string" then return nil end
	local lines, out = {}, {}
	for l in (text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = l end
	for i = 1, #lines - 1 do
		if dedRule(lines[i]) and not dedRule(lines[i + 1]) then
			local v = lines[i + 2]
			if v == nil or dedRule(v) or v == "children are {" or v == "}" then v = "" end
			out[#out + 1] = { lines[i + 1], v }
		end
	end
	return out, text
end

local function dedScore(items, pages) -- for each page: how many of the shown fields it declares
	local score, best = {}, 0
	for p, at in ipairs(pages) do
		local n = 0
		for _, it in ipairs(items) do if at[it[1]] then n = n + 1 end end
		score[p] = n
		if n > best then best = n end
	end
	return score, best
end

local function ded(now, me)
	if me.Name ~= "F-16C_50" or type(list_indication) ~= "function" then return "null" end
	if now < dedReadAt then return dedLast end
	dedReadAt = now + 0.25
	dedLast = "null"
	local pages = dedLayouts()
	if not pages then return dedLast end
	if not dedId then
		if now < dedScanAt then return dedLast end
		dedScanAt = now + 5
		local most, raw = 2, nil
		for id = 0, 40 do -- the HUD can repeat the DED; the later screen is the DED itself
			local items, text = dedItems(id)
			if items then
				local _, n = dedScore(items, pages)
				if n >= most and n > 2 then most, dedId, raw = n, id, text end
			end
		end
		if not dedId then check("noded", "F-16 DED display not found (is the jet powered?)") return dedLast end
		check("ded", "F-16 DED is display " .. dedId .. ": " .. raw:gsub("%-%-%-+", "|"):gsub("%s+", " "):sub(1, 900))
	end
	local items = dedItems(dedId)
	if not items then dedId = nil return dedLast end
	local score = dedScore(items, pages)
	local text, mark = {}, {}
	for l = 0, 4 do
		text[l], mark[l] = {}, {}
		for c = 0, 23 do text[l][c], mark[l][c] = " ", "0" end
	end
	for _, it in ipairs(items) do
		local pos, top = nil, 0
		for p, at in ipairs(pages) do
			if at[it[1]] and score[p] > top then pos, top = at[it[1]], score[p] end
		end
		if pos and text[pos[2]] then
			for k = 1, #it[2] do
				local c, ch = pos[1] + k - 1, it[2]:sub(k, k)
				if c >= 0 and c <= 23 and (ch ~= " " or pos[3]) then
					local b = ch:byte()
					text[pos[2]][c] = (b < 32 or b > 126) and "?" or ch
					mark[pos[2]][c] = pos[3] and "1" or "0"
				end
			end
		end
	end
	local l, i = {}, {}
	for n = 0, 4 do
		l[#l + 1] = quote(table.concat(text[n], "", 0, 23))
		i[#i + 1] = '"' .. table.concat(mark[n], "", 0, 23) .. '"'
	end
	dedLast = '{"l":[' .. table.concat(l, ",") .. '],"i":[' .. table.concat(i, ",") .. "]}"
	return dedLast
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

-- ---- C-130J CNI-MU (the three keyboard-and-screen units). Each is a text screen of 14 lines. list_indication gives the text
-- of everything a screen is showing, in the order it is drawn, but not where it sits, and most items have no fixed name.
-- The aircraft's own page layouts say where: they are plain files in the game folder, run here once in a closed box
-- (read-only, nothing is changed, they can reach nothing of DCS) to list each page's items in drawing order with their
-- line, column, size and whether they are drawn inverse. What a screen shows is then matched, in order, to the page.
local CNI_DIR = "Mods/aircraft/C130J/Cockpit/Scripts/"
local cniChunks, cniPagesList, cniCmds, cniBad = {}, nil, nil, {}
local cniBlank = setmetatable({}, {}) -- stands in for everything of the game's drawing system the layouts mention
do
	local m, zero = getmetatable(cniBlank), function() return 0 end
	m.__index = function() return cniBlank end
	m.__newindex = function() end
	m.__call = function() return cniBlank end
	m.__add, m.__sub, m.__mul, m.__div, m.__mod, m.__pow, m.__unm = zero, zero, zero, zero, zero, zero, zero
	m.__concat = function(a, b) return (rawequal(a, cniBlank) and "" or tostring(a)) .. (rawequal(b, cniBlank) and "" or tostring(b)) end
end
-- The names of the drawing system the layout files use without defining them. Any other name they have not set reads as
-- nil, as it would in the game.
local CNI_GIVEN = { h_clip_relations = true, default_box_indices = true, METERS = true, DISPLAY_DEFAULT_LEVEL = true,
	indicator_types = true, render_purpose = true, MILLYRADIANS = true, DEGREES = true, LockOn_Options = true }

local function cniChunk(rel)
	local c = cniChunks[rel]
	if c == nil then
		local source = gameOpen(CNI_DIR .. rel)
		c = source and loadstring(source, "=" .. rel) or false
		cniChunks[rel] = c
	end
	return c
end

-- Runs one of the aircraft's layout files in the closed box. els collects every item it adds, in order.
local function cniRun(rel, els)
	local env, guid, wrapper = {}, 0, nil
	env.LockOn_Options = { script_path = "S:/", common_script_path = "C:/" }
	env.CreateElement = function(kind) return { kind_ = kind } end
	env.Add = function(el) if type(el) == "table" and not rawequal(el, cniBlank) then els[#els + 1] = el end end
	env.AddGeneral = env.Add
	env.create_guid_string = function() guid = guid + 1 return "#" .. guid end
	env.SetScale = function() end
	env.GetScale = function() return 1 end
	env.GetAspect = function() return 1 end
	env.MakeMaterial = function() return "" end
	env.require = function() return cniBlank end
	env.print = function() end
	env.dofile = function(path)
		if type(path) ~= "string" or path:sub(1, 10) ~= "S:/CNI_MU/" then return end -- only the CNI's own files; the rest is drawing code
		local chunk = cniChunk(path:sub(4))
		if not chunk then error("missing " .. path) end
		setfenv(chunk, env)
		chunk()
		local add = rawget(env, "add_cni_el") -- every text item goes through this: note the line it was asked for
		if type(add) == "function" and add ~= wrapper then
			wrapper = function(alignment, hpos, vpos, ...)
				local before = #els
				-- COMM TUNE asks for a line 13 that the game's table of lines does not have. The game carries on (its
				-- elements take a missing height as 0), so the same is done here: the item sits just below the middle.
				local lost = type(vpos) ~= "number"
				add(alignment, hpos, lost and 0 or vpos, ...)
				for i = before + 1, #els do els[i].y_ = lost and -0.01 or vpos end
			end
			env.add_cni_el = wrapper
		end
	end
	for _, k in ipairs({ "math", "string", "table", "pairs", "ipairs", "type", "tostring", "tonumber", "unpack", "select", "next", "pcall", "error", "assert" }) do env[k] = _G[k] end
	setmetatable(env, { __index = function(_, k) if CNI_GIVEN[k] then return cniBlank end return nil end })
	local chunk = cniChunk(rel)
	if not chunk then return nil end
	setfenv(chunk, env)
	local ok, why = pcall(chunk) -- whatever a file managed to declare before failing is kept
	return env, ok, why
end

-- "%s/%03.f^" -> a pattern that the text made from it matches
local function cniPattern(fmt)
	local out, i = { "^" }, 1
	while i <= #fmt do
		local c = fmt:sub(i, i)
		local spec, after = fmt:match("^%%[%-%+ #0]*%d*%.?%d*([%a%%])()", i)
		if spec then
			if spec == "%" then out[#out + 1] = "%%"
			elseif spec == "d" or spec == "i" or spec == "u" then out[#out + 1] = "%s*[%+%-]?%d+%s*"
			elseif spec == "f" or spec == "e" or spec == "g" or spec == "F" or spec == "E" or spec == "G" then out[#out + 1] = "%s*[%+%-]?%d+%.?%d*%s*"
			elseif spec == "c" then out[#out + 1] = "."
			else out[#out + 1] = ".*" end
			i = after
		else
			out[#out + 1] = c:match("%w") and c or ("%" .. c)
			i = i + 1
		end
	end
	out[#out + 1] = "$"
	return table.concat(out)
end

local function cniLoadPage(rel)
	local els = {}
	local env, ran, why = cniRun(rel, els)
	if env and not ran then cniBad[#cniBad + 1] = rel .. ": " .. tostring(why) end
	if not env or #els == 0 then return nil end
	local lg =tonumber(rawget(env, "line_gap")) or 0.00535
	local b1 = tonumber(rawget(env, "b1")) or 0.021
	local lpos = tonumber(rawget(env, "lpos")) or -0.0494
	local big, small, small0 = rawget(env, "LARGE_FONT_CNI"), rawget(env, "SMALL_FONT_CNI"), rawget(env, "SMALL_FONT_CNI0")
	local cw = type(big) == "table" and tonumber(big[2]) or 0.003944
	local byName, roots, page = {}, {}, { rel = rel, name = rel:match("([^/]+)%.lua$") or rel }
	for _, el in ipairs(els) do
		local pos = type(el.init_pos) == "table" and el.init_pos or {}
		local x, y = tonumber(pos[1]) or 0, tonumber(el.y_) or tonumber(pos[2]) or 0
		local a = tostring(el.alignment or "")
		local d = { isText = el.kind_ == "ceStringPoly" }
		-- 14 lines: the title, then a small label line and a data line for each of the six keys, then the scratchpad
		d.row = math.max(0, math.min(13, math.floor((b1 + lg - y) / lg + 0.5) + 1))
		d.col = (x - lpos) / cw
		d.align = a:sub(1, 6) == "Center" and 1 or a:sub(1, 5) == "Right" and 2 or 0
		d.small = el.stringdefs ~= nil and (el.stringdefs == small or el.stringdefs == small0)
		d.inv = el.material == "cni_font_green_invert"
		d.title, d.scratch = el.name == "cni_title", el.name == "cni_scratchpad"
		if not d.isText then d.text = ""
		elseif el.value ~= nil and not rawequal(el.value, cniBlank) then d.text = tostring(el.value)
		else
			local f = el.formats
			if type(f) == "string" then f = { f } end
			d.pats, d.formats = {}, f
			if type(f) == "table" then
				for _, one in ipairs(f) do
					if type(one) == "string" then d.pats[#d.pats + 1] = cniPattern(one) end
				end
			end
			if #d.pats == 0 then d.pats[1] = "^.*$" end
		end
		if type(el.name) == "string" then byName[el.name] = d end
		local parent = type(el.parent_element) == "string" and byName[el.parent_element]
		if parent then
			parent.kids = parent.kids or {}
			parent.kids[#parent.kids + 1] = d
		else roots[#roots + 1] = d end
		if d.title and not page.title then page.title = d end
	end
	page.roots = roots
	return page
end

-- The page layouts are read a few at a time (never more than a few thousandths of a second in one go), so the game never
-- stutters. Returns the pages, false when they cannot be read, or nil while still reading.
local cniLoading
local function cniPages()
	if cniPagesList ~= nil then return cniPagesList end
	if not cniLoading then
		local ok, why = pcall(function()
			local env = cniRun("CNI_MU/init_gen.lua", {})
			local subsets = env and rawget(env, "page_subsets")
			if type(subsets) ~= "table" then error("layout files not found") end
			local seen, files = {}, {}
			for _, path in pairs(subsets) do
				if type(path) == "string" and path:sub(1, 10) == "S:/CNI_MU/" and not seen[path] then
					seen[path] = true
					files[#files + 1] = path:sub(4)
				end
			end
			if #files == 0 then error("no page layouts listed") end
			table.sort(files)
			cniLoading = { files = files, at = 0, pages = {} }
		end)
		if not ok then
			cniPagesList = false
			check("cnipages", "C-130J CNI layouts not available: " .. tostring(why))
		end
		return cniPagesList
	end
	local started, load = socket.gettime(), cniLoading
	while load.at < #load.files and socket.gettime() - started < 0.004 do
		load.at = load.at + 1
		local okPage, page = pcall(cniLoadPage, load.files[load.at])
		if okPage and page then load.pages[#load.pages + 1] = page end
	end
	if load.at < #load.files then return nil end
	cniLoading = nil
	if #load.pages == 0 then
		cniPagesList = false
		check("cnipages", "C-130J CNI layouts not available: no page could be read")
	else
		cniPagesList = load.pages
		check("cnipages", "C-130J CNI layouts read: " .. #load.pages .. " pages" .. (#cniBad > 0 and (", " .. #cniBad .. " only in part: " .. table.concat(cniBad, "; "):sub(1, 600)) or ""))
	end
	return cniPagesList
end

-- What a screen shows, as a tree: { n = item name, v = its text, kids = the items inside it }
local function cniParse(text)
	local lines = {}
	for l in (text .. "\n"):gmatch("(.-)\r?\n") do lines[#lines + 1] = l end
	local i, n = 1, #lines
	local function rule(l) return #l >= 35 and l:match("^%-+$") ~= nil end
	local function items(depth)
		local out = {}
		while i <= n do
			local l = lines[i]
			if rule(l) then
				local node = { n = lines[i + 1] or "", v = "" }
				i = i + 2
				local first = true
				while i <= n and not rule(lines[i]) and lines[i] ~= "children are {" and not (depth > 0 and lines[i] == "}") do
					if first then node.v = lines[i] first = false end
					i = i + 1
				end
				if lines[i] == "children are {" then
					i = i + 1
					node.kids = items(depth + 1)
					if lines[i] == "}" then i = i + 1 end
				end
				out[#out + 1] = node
			elseif depth > 0 and l == "}" then return out
			else i = i + 1 end
		end
		return out
	end
	return items(0)
end

-- Can the shown items S be the items D of a page, in the same order with some of D not showing? Returns, for each shown
-- item, the first and the last place in D it can be (or false). mem holds what earlier readings of this screen settled
-- for each item (its name is unique to it for the whole flight), which narrows it down further every time.
local cniFit
local function cniOk(s, d, mem, loose)
	if (s.n == "cni_title") ~= d.title or (s.n == "cni_scratchpad") ~= d.scratch then return false end
	local sure = 3 -- how telling the match is: 3 a fixed text, 2 a value written a certain way, 1 any text at all
	if d.text then
		if s.v ~= d.text then return false end
	elseif loose then sure = 1
	else
		sure = 0
		for _, p in ipairs(d.pats) do
			if s.v:match(p) then sure = math.max(sure, p == "^.*$" and 1 or 2) end
		end
		if sure == 0 then return false end
	end
	if s.kids and #s.kids > 0 then
		if not d.kids or not cniFit(s.kids, d.kids, mem, loose) then return false end
	end
	return sure
end
cniFit = function(S, D, mem, loose)
	local n, m = #S, #D
	if n > m then return false end
	local lo, hi, j = {}, {}, 0
	for i = 1, n do
		local s = S[i]
		local known = mem and mem[s.n]
		local found
		for k = math.max(j + 1, known and known[1] or 1), math.min(m - (n - i), known and known[2] or m) do
			if cniOk(s, D[k], mem, loose) then found = k break end
		end
		if not found then return false end
		lo[i], j = found, found
	end
	j = m + 1
	for i = n, 1, -1 do
		local s = S[i]
		local known = mem and mem[s.n]
		hi[i] = lo[i]
		for k = math.min(j - 1, known and known[2] or m), lo[i] + 1, -1 do
			if cniOk(s, D[k], mem, loose) then hi[i] = k break end
		end
		j = hi[i]
	end
	return lo, hi
end

-- Writes the matched items out: [line, column, 0 left / 1 centre / 2 right, 1 small + 2 inverse + 4 not sure, text]
local function cniCell(d, text) -- the first character cell a text takes on its line
	local len = #text
	return math.floor((d.align == 0 and d.col or d.align == 2 and d.col - len or d.col - len / 2) + 0.5)
end
local function cniClash(used, d, text) -- would this text be written over one already placed?
	local row = d.isText and used[d.row]
	if not row then return false end
	local x = cniCell(d, text)
	for k = 1, #text do
		if text:byte(k) ~= 32 and row[x + k - 1] then return true end
	end
	return false
end
local function cniEmit(S, D, lo, hi, mem, loose, out, used, unsure)
	local last = 0
	for i, s in ipairs(S) do
		-- Where several places fit: the most telling match first (a fixed text, then a value written a certain way, then
		-- any text), and of those the first one where the text is not written over another, since a screen never shows
		-- two texts on top of each other.
		local pick, best, first, start = nil, 0, nil, last + 1
		for k = math.max(start, lo[i]), hi[i] do
			local sure = cniOk(s, D[k], mem, loose)
			if sure then
				first = first or k
				if sure > best and not cniClash(used, D[k], s.v) then pick, best = k, sure end
				if best == 3 then break end
			end
		end
		pick = pick or first or hi[i]
		last = pick
		local d = D[pick]
		local maybe = unsure
		-- Two items of a page can be the same text in the same place, one drawn large or inverse (the chosen one) and one
		-- small. Only one shows at a time and nothing tells them apart, so such an item is marked "not sure".
		local sizeKnown = not maybe -- the twins can still agree on the size, and differ only in being inverse
		if not maybe and hi[i] > lo[i] then
			for k = lo[i], hi[i] do
				local o = D[k]
				if k ~= pick and ((o.kids and d.kids) or (o.row == d.row and o.align == d.align and math.abs(o.col - d.col) < 0.6 and (o.inv ~= d.inv or o.small ~= d.small)))
					and cniOk(s, o, mem, loose) then
					maybe = true
					if (o.kids and d.kids) or o.small ~= d.small then sizeKnown = false end
				end
			end
		end
		if mem and not loose and s.n:sub(1, 1) == "{" then mem[s.n] = { lo[i], hi[i] } end
		if d.isText and s.v:find("%S") and #out < 160 then
			-- Could it just as well be somewhere else on the screen? Then it is marked "place not sure".
			local where = 0
			if hi[i] > lo[i] then
				for k = math.max(start, lo[i]), hi[i] do
					local o = D[k]
					if k ~= pick and o.isText and (o.row ~= d.row or o.align ~= d.align or math.abs(o.col - d.col) >= 0.6) and not cniClash(used, o, s.v) then
						local sure = cniOk(s, o, mem, loose)
						if sure and sure >= best then where = 8 break end
					end
				end
			end
			out[#out + 1] = "[" .. d.row .. "," .. num(d.col, 1) .. "," .. d.align .. "," .. ((maybe and (4 + ((sizeKnown and d.small) and 1 or 0)) or ((d.small and 1 or 0) + (d.inv and 2 or 0))) + where) .. "," .. quote(s.v) .. "]"
			local row, x = used[d.row] or {}, cniCell(d, s.v)
			used[d.row] = row
			for k = 1, #s.v do
				if s.v:byte(k) ~= 32 then row[x + k - 1] = true end
			end
		end
		if s.kids and d.kids then
			local l2, h2 = cniFit(s.kids, d.kids, mem, loose)
			if l2 then cniEmit(s.kids, d.kids, l2, h2, mem, loose, out, used, maybe) end
		end
	end
end

local function cniTitleFits(page, title)
	local d = page.title
	if not title then return d == nil end
	if not d then return false end
	if d.text then return d.text == title end
	for _, p in ipairs(d.pats) do
		if title:match(p) then return true end
	end
	return false
end

-- One unit's screen as a message for the app. st: what is remembered about that unit.
local function cniBuild(u, st, raw)
	local head = '{"t":"cni","u":' .. u .. ',"p":'
	local S = cniParse(raw)
	if #S == 0 then return head .. 'null,"l":[]}' end
	local pages = cniPagesList
	local title
	for _, s in ipairs(S) do
		if s.n == "cni_title" then title = s.v break end
	end
	local page, lo, hi, loose = nil, nil, nil, false
	if pages then
		if st.page and title == st.title and not st.loose then -- still the page it was: the usual case
			lo, hi = cniFit(S, st.page.roots, st.mems[st.page], false)
			if lo then page = st.page else st.mems[st.page] = nil end
		end
		for pass = 1, 3 do -- 1: pages with this title; 2: the same, without checking how the values are written; 3: every page
			if page then break end
			local bestScore
			for _, p in ipairs(pages) do
				if pass == 3 or cniTitleFits(p, title) then
					local l, h = cniFit(S, p.roots, nil, pass == 2)
					if l then
						local score = 0
						for i = 1, #S do
							local d = p.roots[l[i]]
							if d.text and d.text ~= "" then score = score + 1 end
						end
						score = score * 1000 - #p.roots
						if not bestScore or score > bestScore then page, bestScore, lo, hi, loose = p, score, l, h, pass == 2 end
					end
				end
			end
		end
	end
	st.page, st.title, st.loose = page, title, loose
	local out = {}
	if page then
		if not loose and not st.mems[page] then st.mems[page] = {} end
		cniEmit(S, page.roots, lo, hi, not loose and st.mems[page] or nil, loose, out, {}, false)
		return head .. quote(page.name) .. ',"l":[' .. table.concat(out, ",") .. "]}"
	end
	-- A page that is not known (a new one in a game update, say): its text is still shown, one item a line.
	local row = 0
	local function list(items)
		for _, s in ipairs(items) do
			if s.v:find("%S") and #out < 60 then
				if s.n == "cni_title" then out[#out + 1] = "[0,12.5,1,0," .. quote(s.v) .. "]"
				elseif s.n == "cni_scratchpad" then out[#out + 1] = "[13,0,0,0," .. quote(s.v) .. "]"
				elseif row < 12 then
					row = row + 1
					out[#out + 1] = "[" .. row .. ",0,0,0," .. quote(s.v) .. "]"
				end
			end
			if s.kids then list(s.kids) end
		end
	end
	list(S)
	check("cniRaw:" .. tostring(title), "C-130J CNI page not recognised: " .. raw:gsub("%-%-%-%-%-%-%-%-+", "|"):gsub("%s+", " "):sub(1, 900))
	return head .. '"?","l":[' .. table.concat(out, ",") .. "]}"
end

-- The three units are displays 8, 9 and 10 (pilot, copilot, third crew member) in the aircraft's device_init.lua. They
-- are looked for by what they show, in case a game update moves them.
local cni
local function cniReset()
	cni = { ids = { 8, 9, 10 }, at = 0, scanAt = 0, turn = 0, live = false, focus = nil, focusUntil = 0, unit = {} }
	for u = 0, 2 do cni.unit[u] = { raw = nil, json = nil, sentAt = 0, mems = {} } end
end
cniReset()
local function cniMarked(text) return type(text) == "string" and (text:find("cni_scratchpad", 1, true) or text:find("cni_title", 1, true)) ~= nil end
local function cniFind()
	local marked = {}
	for id = 0, 40 do
		local ok, text = pcall(list_indication, id)
		if ok and cniMarked(text) then marked[#marked + 1] = id end
	end
	if #marked >= 3 then cni.ids = { marked[1], marked[2], marked[3] }
	elseif #marked > 0 and (marked[1] < 8 or marked[#marked] > 10) then cni.ids = { marked[1], marked[1] + 1, marked[1] + 2 } end
	if #marked > 0 then check("cniIds", "C-130J CNI screens are displays " .. table.concat(cni.ids, ", ")) end
end
-- Ten times a second one unit is read, each in turn (the one a key was just pressed on comes first for a moment). A
-- screen is worked out again only when what it shows has changed, and sent then and every two seconds.
local function cniStep(now, me)
	if type(me.Name) ~= "string" or me.Name:sub(1, 6) ~= "C-130J" or type(list_indication) ~= "function" then return end
	if now < cni.at then return end
	cni.at = now + 0.09
	-- The green EXEC lamp of each unit: a cockpit value (3990, 3992, 3994), read the way DCS documents for gauges and lamps.
	local okPanel, panel = pcall(GetDevice, 0)
	if okPanel and panel and type(panel.get_argument_value) == "function" then
		local lamps = {}
		for i, arg in ipairs({ 3990, 3992, 3994 }) do
			local okArg, v = pcall(panel.get_argument_value, panel, arg)
			lamps[i] = (okArg and type(v) == "number" and v > 0.3) and 1 or 0
		end
		local text = '{"t":"cnix","x":[' .. table.concat(lamps, ",") .. "]}"
		if text ~= cni.lamps or now - (cni.lampsAt or 0) >= 2 then
			if cni.lamps and text ~= cni.lamps then check("cniLamp", "C-130J CNI EXEC lamp seen changing: " .. text) end
			cni.lamps, cni.lampsAt = text, now
			send(text)
		end
	end
	if cniPages() == nil then return end -- still reading the page layouts
	if not cni.live and now >= cni.scanAt then
		cni.scanAt = now + 10
		cniFind()
	end
	local u = cni.turn
	cni.turn = (u + 1) % 3
	if cni.focus and now < cni.focusUntil then u = cni.focus end
	local st = cni.unit[u]
	local ok, raw = pcall(list_indication, cni.ids[u + 1])
	if not ok or type(raw) ~= "string" then raw = "" end
	if cniMarked(raw) then cni.live = true end
	if raw ~= st.raw then
		st.raw = raw
		local built, json = pcall(cniBuild, u, st, raw)
		if not built then check("cniFail", "C-130J CNI could not be read: " .. tostring(json)) end
		st.json = built and json or ('{"t":"cni","u":' .. u .. ',"p":null,"l":[]}')
		st.sentAt = 0
	end
	if now - st.sentAt >= 2 then
		st.sentAt = now
		send(st.json)
	end
end

-- Keys. The app sends "cni <unit> <key>" back over the same local connection this script sends on (so it can only come from
-- the app on this PC). Only the CNI-MU's own keys are accepted, only in a C-130J, and each is pressed and let go the way a
-- mouse click does it (the cockpit's own clickable action). The key numbers are read from the aircraft's own files.
local CNI_KEYS = {}
for _, k in ipairs({ "COMM_TUNE", "TOLD", "NAV_CTRL", "INDEX", "MC_INDX", "DIR", "LEGS", "MARK", "IFF", "NAV_TUNE", "MSN", "CAPS", "EXEC", "NEXT", "PREV",
	"DEL", "CLR", "KBD_DOT", "KBD_PLUSMINUS", "KBD_SLASH", "KBD_SPACE" }) do CNI_KEYS[k] = true end
for i = 1, 12 do CNI_KEYS["SELECT_" .. i] = true end
for i = 0, 9 do CNI_KEYS["KBD_" .. i] = true end
for c = 65, 90 do CNI_KEYS["KBD_" .. string.char(c)] = true end
local cniQueue, cniHeld, cniNext, ownName = {}, nil, 0, nil

local function cniCommands() -- for each unit: its device number and its table of key numbers
	if cniCmds ~= nil then return cniCmds end
	cniCmds = false
	local ok, why = pcall(function()
		local a, b = cniRun("devices.lua", {}), cniRun("command_defs.lua", {})
		local dev, out = a and rawget(a, "devices"), {}
		for u, name in ipairs({ "P_CNI", "C_CNI", "AC_CNI" }) do
			local id, keys = type(dev) == "table" and dev[name], b and rawget(b, name)
			if type(id) ~= "number" or type(keys) ~= "table" then error(name .. " not found") end
			out[u - 1] = { id, keys }
		end
		cniCmds = out
		check("cnikeys", "C-130J CNI keys ready: devices " .. out[0][1] .. ", " .. out[1][1] .. ", " .. out[2][1] .. ", first key " .. tostring(out[0][2].SELECT_1))
	end)
	if not ok then check("cnikeys", "C-130J CNI keys not available: " .. tostring(why)) end
	return cniCmds
end

local function cniPress(key, value)
	local all = cniCommands()
	local unit = all and all[key[1]]
	local cmd = unit and unit[2][key[2]]
	if type(cmd) ~= "number" or type(GetDevice) ~= "function" then return end
	local dev = GetDevice(unit[1])
	if dev then dev:performClickableAction(cmd, value) end
end

local function cniKeys(now) -- every frame: take what the app sent, press one key at a time
	for _ = 1, 8 do
		local msg = udp:receive()
		if type(msg) ~= "string" then break end
		local u, name = msg:match("^cni ([012]) ([%u%d_]+)$")
		if u and CNI_KEYS[name] and #cniQueue < 40 then cniQueue[#cniQueue + 1] = { tonumber(u), name } end
	end
	if type(ownName) ~= "string" or ownName:sub(1, 6) ~= "C-130J" then -- not in a C-130J: nothing is ever pressed
		cniQueue, cniHeld = {}, nil
		return
	end
	if cniHeld and now >= cniHeld.at then
		pcall(cniPress, cniHeld, 0)
		cniHeld, cniNext = nil, now + 0.06
	end
	if not cniHeld and cniQueue[1] and now >= cniNext then
		local key = table.remove(cniQueue, 1)
		local ok, why = pcall(cniPress, key, 1)
		if not ok then check("cniPressFail", "C-130J CNI key could not be pressed: " .. tostring(why)) end
		key.at = now + 0.12
		cniHeld = key
		cni.focus, cni.focusUntil, cni.at = key[1], now + 1.5, 0 -- show the result of the key at once
	end
end

if type(LiveMapTest) == "table" then LiveMapTest.cniPages, LiveMapTest.cniBuild = cniPages, cniBuild end -- for dev-tools/cni-pages.lua only; DCS has no such table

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
		',"stores":', stores, ',"f16":', cockpit(me), ',"ehsi":', ehsi(now, me), ',"ded":', ded(now, me), ',"f18":', hornet(now, me), ',"c130":', hercules(now, me),',"warn":[', table.concat(warn, ","), "]}",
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
	cniReset() -- a new mission: the screens' items get new names
	cniQueue, cniHeld, cniNext, ownName = {}, nil, 0, nil
	note("sending to " .. HOST .. ":" .. PORT)
end

local function step()
	if not udp then return end
	local now = socket.gettime()
	pcall(cniKeys, now)
	if now < nextOwn then return end
	nextOwn = now + OWN_EVERY
	local me = ask(LoGetSelfData)
	ownName = me and me.Name or nil
	readFuel(now, me)
	sendOwn(me)
	if me and me.LatLongAlt and now >= nextSys then
		nextSys = now + SYS_EVERY
		sendSys(now, me)
	end
	if me and me.LatLongAlt then
		local ok, why = pcall(cniStep, now, me)
		if not ok then check("cniStepFail", "C-130J CNI: " .. tostring(why)) end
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
