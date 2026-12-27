-- Stand-in for DCS: an F-16 flying east of Batumi with other units around.
-- args: script, seconds, mode (sp | mp | blocked), result file
local script, seconds, mode, resultPath = arg[1], tonumber(arg[2]), arg[3], arg[4]
local out = io.open(resultPath, "w")
local function rec(s) out:write(s .. "\n"); out:flush() end
log = { INFO = 1, write = function(_, _, t) rec("LOG " .. t) end }
package.path = package.path .. ";.\\LuaSocket\\?.lua"
local socket = require("socket")
local t0 = socket.gettime()
local function T() return socket.gettime() - t0 end
-- flat grid rotated 3 degrees from true north, like a real DCS map edge
local LAT0, LON0, ROT = 42.85, 41.1, math.rad(5.5)
function LoLoCoordinatesToGeoCoordinates(x, z)
	local n, e = x * math.cos(ROT) - z * math.sin(ROT), x * math.sin(ROT) + z * math.cos(ROT)
	return { latitude = LAT0 + n / 111320, longitude = LON0 + e / (111320 * math.cos(math.rad(LAT0))) }
end
local function object(name, x, z, alt, hdg, coalition, l1, l2, extra)
	local g = LoLoCoordinatesToGeoCoordinates(x, z)
	local o = { Name = name, Type = { level1 = l1, level2 = l2 }, CoalitionID = coalition, Heading = hdg,
		LatLongAlt = { Lat = g.latitude, Long = g.longitude, Alt = alt }, Position = { x = x, y = alt, z = z }, Flags = { Born = true } }
	for k, v in pairs(extra or {}) do o.Flags[k] = v end
	return o
end
local HDG = math.rad(60)
local F18 = arg[5] == "f18" -- fifth argument "f18": fly an F/A-18C instead
local C130 = arg[5] == "c130" -- fifth argument "c130": fly a C-130J instead
local function me() return object(C130 and "C-130J-30" or F18 and "FA-18C_hornet" or "F-16C_50", 5000 + 230 * T() * math.cos(HDG), 230 * T() * math.sin(HDG), 6100, HDG, 2, 1, 1) end
function LoGetSelfData() if mode == "blocked" then return nil end return me() end
function LoIsOwnshipExportAllowed() return mode ~= "blocked" end
function LoIsObjectExportAllowed() return mode == "sp" end
function LoGetPlayerPlaneId() return 1 end
function LoGetAltitudeAboveSeaLevel() return 6100 end
function LoGetAltitudeAboveGroundLevel() return 5400 end
function LoGetMagneticYaw() return HDG + ROT - math.rad(6.5) end
function LoGetIndicatedAirSpeed() return 175 end
function LoGetTrueAirSpeed() return 230 end
function LoGetEngineInfo() return { fuel_internal = 2900 - T() * 1.2, fuel_external = 450, FuelConsumption = { left = 1.2, right = 0 },
	RPM = { left = 92.4, right = 0 }, Temperature = { left = 640, right = 0 } } end
-- F-16 panel: needle positions for 92% RPM, about 760 C, oil 45, nozzle 20%, hyd 3000/3000, EPU 100%, AL 2500, FR 2900,
-- cabin 8, fuel drums 7,350 lb falling, flow 9,500 pph, master caution and FWD FUEL LOW lit now and then.
function list_indication(id) -- stand-in for the F-16 HSI screen: NAV mode, course 070, 12.3 nm
	local d = "-----------------------------------------\n"
	if C130 then -- overhead number windows, unnamed items: DC volts at 23, total fuel 24, tanks 25-32, then APU, bleed, cabin, hyd
		-- as a real flight logged them on 20 Dec 2026: each window starts with an item that has no text, tanks show one number,
		-- external tanks and APU EGT show dashes when not fitted or off
		local w = { [23] = { 28, ".", 1 }, [24] = { 26270 }, [25] = { 6920 }, [26] = { 6200 }, [27] = { 6180 }, [28] = { 6880 }, [29] = { 50 }, [30] = { 50 },
			[31] = { "----" }, [32] = { "----" }, [33] = { 0 }, [34] = { "---" }, [35] = { 7 }, [36] = { 86, 86 }, [37] = { 86, 86 }, [38] = { 0 }, [39] = { 3000 }, [40] = { "0", ".", 0 },
			[41] = { 3000 }, [42] = { 3 }, [43] = { 3101 }, [2] = { "ENG", "NG", 95, "MGT", 640, "HP", 3200 } }
		local out = w[id] and (d .. "{GUID-" .. id .. "-base}\n\n") or ""
		for i, v in ipairs(w[id] or {}) do out = out .. d .. "{GUID-" .. id .. "-" .. i .. "}\n" .. tostring(v) .. "\n" end
		return out
	end
	if F18 then -- the IFEI: 88/87 % RPM, 640/635 C, 5,600/5,500 pph, oil 60/62, 10,780 total, 9,880 internal, bingo 3,000
		if id ~= 5 then return "" end
		return d .. "txt_RPM_R\n87\n" .. d .. "txt_RPM_L\n88\n" .. d .. "txt_TEMP_R\n635\n" .. d .. "txt_TEMP_L\n640\n" .. d .. "txt_FF_R\n55\n" .. d .. "txt_FF_L\n56\n"
			.. d .. "txt_OilPress_R\n62\n" .. d .. "txt_OilPress_L\n60\n" .. d .. "txt_BINGO\n3000\n" .. d .. "txt_FUEL_UP\n" .. math.floor(10780 - T() * 3) .. "T\n" .. d .. "txt_FUEL_DOWN\n9880I\n"
	end
	if id == 6 then -- the DED, fields named as the jet names them: the CNI page, and the STPT page for 15 s of every 40
		local function f(name, text) return d .. name .. "\n" .. text .. "\n" end
		if (T() % 40) > 25 then
			return f("STEERPOINT LABEL", "STPT") .. f("STEERPOINT NUMBER_placeholder_inv", "children are {") .. f("STEERPOINT NUMBER_inv", "  2") .. "}\n"
				.. f("STEERPOINT IncDecSymbol", "a") .. f("STEERPOINT NUMBER Asteriscs_lhs", "*") .. f("STEERPOINT NUMBER Asteriscs_rhs", "*")
				.. f("STEERPOINT SEQUENCE", "MAN") .. f("STEERPOINT LAT LON STATE PH", "children are {") .. f("STEERPOINT Latitude", "LAT")
				.. f("STEERPOINT Latitude Value", "N 42o51.480'") .. f("STEERPOINT Longitude", "LNG") .. f("STEERPOINT Longitude Value", "E041o07.920'")
				.. f("STEERPOINT Elevation", "ELEV") .. f("STEERPOINT Elevation Value", "    43FT") .. f("STEERPOINT Time over current STP", "TOS")
				.. f("STEERPOINT TOS Value", "10:22:30") .. "}\n"
		end
		return f("UHF Mode Rotary_placeholder", "children are {") .. f("UHF Mode Rotary", "UHF") .. "}\n" .. f("UHF Status", "") .. f("Selected UHF Frequency", "305.00")
			.. f("VHF Label_placeholder", "children are {") .. f("VHF Label", "VHF") .. "}\n" .. f("Selected VHF Frequency", "127.50")
			.. f("DED CNI IFF PH", "children are {") .. f("IFF Modes Label", "M") .. f("IFF Modes Enabled", "1 3 C") .. f("Active Mode 3 Code", "1200") .. "}\n"
			.. f("Steerpoint Use", "STPT") .. f("Selected Steerpoint", "  2") .. f("WPT IncDecSymbol", "a")
			.. f("System Time", string.format("10:15:%02d", math.floor(T()) % 60)) .. f("Hack Time", "")
			.. f("DED CNI TACAN PH", "children are {") .. f("TACAN Label", "T") .. f("TACAN Channel", " 31") .. f("TACAN Band", "X") .. "}\n"
	end
	if id ~= 12 then return "" end
	return d .. "Mode Left\n\n" .. d .. "Mode Right\nNAV\n" .. d .. "Course Indicator Value\n070\n" .. d .. "Course Indicator Label\nCRS\n"
		.. d .. "Range Indicator Value\n012\n" .. d .. "Range Indicator DIGIT\n3\n"
end
function GetDevice(n)
	if F18 then -- hyd 3000/2950, brake 3000, cabin 8,000 ft, master caution and FUEL LO now and then, APU READY
		local lamp = (T() % 40) > 30 and 1 or 0
		local a = { [310] = 0.6, [311] = 0.59, [242] = 0.636, [285] = 0.18, [13] = lamp, [304] = lamp, [376] = 1 }
		return { update_arguments = function() end, get_argument_value = function(_, k) return a[k] or 0 end }
	end
	local fuelLb = 7350 - T() * 2.6
	local function drum(total, place) return (total / place % 10) / 10 end
	local args = { [95] = 0.735, [96] = 0.455, [93] = 0.45, [94] = 0.185, [615] = 0.694, [616] = 0.694, [617] = 1, [613] = 0.502, [614] = 0.583,
		[618] = 0.155, [730] = math.floor(fuelLb / 10000) / 10, [731] = math.floor(fuelLb / 1000 % 10) / 10, [732] = drum(fuelLb, 100),
		[88] = 0, [89] = 0.9, [90] = 0.5, [117] = (T() % 40) > 30 and 1 or 0, [654] = (T() % 40) > 30 and 1 or 0, [113] = 0 }
	return { update_arguments = function() end, get_argument_value = function(_, a) return args[a] or 0 end }
end
function LoGetMachNumber() return 0.72 end
function LoGetADIPitchBankYaw() return math.rad(8) * math.sin(T() / 5), math.rad(35) * math.sin(T() / 3), HDG end
function LoGetAccelerationUnits() return { x = 0.1, y = 1 + 2.5 * math.abs(math.sin(T() / 4)), z = 0 } end
function LoGetAngleOfAttack() return math.rad(4.2) end
function LoGetVerticalVelocity() return 7.6 * math.sin(T() / 6) end
function LoGetRadarAltimeter() return 5400 end
function LoGetVectorWindVelocity() return { x = -6, y = 0, z = 4 } end -- blows to the south-east
function LoGetSnares() return { chaff = 60, flare = 58 - math.floor(T() / 20) } end
function LoGetMechInfo()
	local down = (T() % 40) > 25 and 1 or 0
	return { gear = { status = down, value = down }, flaps = { status = 0, value = down * 0.5 }, speedbrakes = { status = 0, value = 0 },
		hook = { status = 0, value = 0 }, canopy = { status = 0, value = 0 } }
end
function LoGetPayloadInfo()
	return { CurrentStation = 1, Cannon = { shells = 510 }, Stations = {
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 106 }, count = 1 },
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 106 }, count = 1 },
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 136 }, count = 2 },
		{ container = false, weapon = { level1 = 4, level2 = 5, level3 = 9, level4 = 31 }, count = 4 },
		{ container = false, weapon = { level1 = 0, level2 = 0, level3 = 0, level4 = 0 }, count = 0 },
		{ container = false, weapon = { level1 = 4, level2 = 5, level3 = 9, level4 = 31 }, count = 4 },
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 136 }, count = 2 },
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 106 }, count = 1 },
		{ container = false, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 106 }, count = 1 },
		{ container = true, weapon = { level1 = 4, level2 = 4, level3 = 7, level4 = 136 }, count = 1 } } }
end
function LoGetNameByType(a, b, c, d) return ({ [106] = "AIM-120C", [136] = "AIM-9M", [31] = "Mk-82" })[d] end
function LoGetMCPState() return { MasterWarning = (T() % 40) > 30, HydraulicsFailure = (T() % 40) > 30, AutopilotOn = true, RadarFailure = false } end
function LoGetWorldObjects()
	if mode ~= "sp" then return nil end
	local r = { [1] = me(),
		[2] = object('FA-18C "Uzi"', 12000, 9000, 7200, math.rad(80), 2, 1, 1),
		[3] = object("AH-64D", -2000, 12000, 300, math.rad(200), 2, 1, 2),
		[4] = object("CVN-73", 8000, -20000, 0, 0, 2, 3, 12),
		[5] = object("Su-27", 25000, 35000, 8000, math.rad(230), 1, 1, 1),
		[6] = object("not spawned", 9000, 9000, 0, 0, 2, 1, 1, { Born = false }) }
	r[7] = object("Kub 2P25 ln", 45000, 30000, 100, 0, 1, 2, 16); r[8] = object("Kub 2P25 ln", 45200, 30100, 100, 0, 1, 2, 16); r[9] = object("Kub 1S91 str", 45100, 30050, 100, 0, 1, 2, 16)
	r[10] = object("SA-11 Buk LN 9A310M1", 20000, 90000, 100, 0, 1, 2, 16); r[11] = object("SA-11 Buk SR 9S18M1", 20000, 90500, 100, 0, 1, 2, 16)
	r[12] = object("Hawk ln", 3000, 6000, 10, 0, 2, 2, 16); r[13] = object("Osa 9A33 ln", 60000, 5000, 100, 0, 1, 2, 16)
	calls = calls + 1
	local c = T() % 45
	if c > 8 and c < 33 then
		flying = flying + 1
		local d = (c - 8) * 900
		r[501] = object("weapons.missiles.AIM_120C", 9000 + d * 0.5, 7000 + d * 0.87, 9000, math.rad(60), 2, 4, 4)
		r[502] = object("P_77", 25000 - d * 0.6, 35000 - d * 0.8, 8000, math.rad(233), 1, 4, 4)
		r[503] = object("Mk-82", 9000, 9000, 3000, 0, 2, 4, 5)
	end
	if slow then local e = socket.gettime() + slow; while socket.gettime() < e do end end
	for i = 1, 95 do r[100 + i] = object("M-1", 1000 + i * 120, 15000 + (i % 7) * 300, 30, 0, 2, 2, 17) end
	return r
end
function LoGetRoute()
	local function wp(n, x, z) return { this_point_num = n, world_point = { x = x, y = 0, z = z } } end
	return { goto_point = wp(2, 22000, 26000), route = { wp(1, 5000, 0), wp(3, 45000, 30000), wp(2, 22000, 26000) } }
end
calls, flying, slow = 0, 0, tonumber(arg[5] or "")
local after = 0
function LuaExportStart() rec("PREV start") end
function LuaExportAfterNextFrame() after = after + 1 end
function LuaExportStop() rec("PREV stop") end
dofile(script)
LuaExportStart()
while T() < seconds do LuaExportAfterNextFrame(); socket.sleep(0.015) end
LuaExportStop()
rec("PREV after-frame calls: " .. after .. ", object scans " .. calls .. ", with missiles " .. flying .. " in " .. seconds .. " s")
out:close()
