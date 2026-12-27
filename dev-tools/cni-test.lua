-- Stand-in for DCS in a C-130J, to test the CNI-MU part of LiveMap.lua without the game.
-- Run with the game's own Lua from the game folder (it only reads):
--   bin\luae.exe <this file> <LiveMap.lua> <port> <screens file> <seconds> [keep]
-- <screens file>: text with sections "===== list_indication(N) =====" followed by what that screen shows (a dump made in a
-- real flight). The script plays the app's side too: it listens on <port>, prints every CNI message that changes, sends a
-- few key presses back and prints which cockpit keys the script then pressed.
-- With "keep" it does not listen: the messages go to a test copy of the app that is listening on <port>, and its keys are pressed.
local script, port, screensPath, seconds, keep = arg[1], tonumber(arg[2]), arg[3], tonumber(arg[4]), arg[5] == "keep"
package.path = package.path .. ";.\\LuaSocket\\?.lua"
package.cpath = package.cpath .. ";.\\LuaSocket\\?.dll"
local socket = require("socket")
local t0 = socket.gettime()
local function T() return socket.gettime() - t0 end

local screens, at = {}, nil
for line in io.lines(screensPath) do
	local id = line:match("^===== list_indication%((%d+)%) =====")
	if id then at = tonumber(id) screens[at] = {}
	elseif line:match("^=====") then at = nil
	elseif at then screens[at][#screens[at] + 1] = line end
end
for id, lines in pairs(screens) do screens[id] = table.concat(lines, "\n") .. "\n" end
local show = { [8] = screens[8], [9] = screens[9], [10] = screens[10] }

log = { INFO = 1, write = function(_, _, t) print("LOG " .. t) end }
function LoGetSelfData()
	return { Name = "C-130J-30", Type = { level1 = 1, level2 = 1 }, CoalitionID = 2, Heading = 1,
		LatLongAlt = { Lat = 42.2, Long = 41.9, Alt = 1500 }, Position = { x = 0, y = 1500, z = 0 }, Flags = { Born = true } }
end
function LoIsOwnshipExportAllowed() return true end
function LoIsObjectExportAllowed() return true end
function list_indication(id) return show[id] or "" end
local pressed = {}
function GetDevice(id)
	return { performClickableAction = function(_, cmd, value) pressed[#pressed + 1] = "device " .. id .. " command " .. cmd .. " value " .. value .. " at " .. string.format("%.2f", T()) end,
		update_arguments = function() end, get_argument_value = function(_, arg) return (arg == 3992 and math.floor(T() / 4) % 2 == 1) and 1 or 0 end } -- the copilot's EXEC lamp goes on and off every 4 s
end

local server
if not keep then
	server = assert(socket.udp())
	assert(server:setsockname("127.0.0.1", port))
	server:settimeout(0)
end
local f = assert(io.open(script, "r"))
local source = f:read("*a"):gsub("local HOST, PORT = \"127.0.0.1\", %d+", "local HOST, PORT = \"127.0.0.1\", " .. port)
f:close()
assert(loadstring(source, "=LiveMap.lua"))()
LuaExportStart()

local last, from, sent, swapped, count, worst = {}, nil, {}, false, 0, 0
while T() < seconds do
	local before = socket.gettime()
	LuaExportAfterNextFrame()
	worst = math.max(worst, socket.gettime() - before)
	while server do
		local msg, ip, p = server:receivefrom()
		if not msg then break end
		from = { ip, p }
		if msg:sub(1, 10) == '{"t":"cni"' then
			count = count + 1
			local u = msg:match('"u":(%d)')
			if last[u] ~= msg then last[u] = msg print(string.format("%.2f ", T()) .. msg) end
		end
	end
	-- the app's side: three allowed keys, and four things that must be refused
	local function key(when, text) if server and from and T() > when and not sent[text] then sent[text] = true server:sendto(text, from[1], from[2]) end end
	key(1.0, "cni 0 KBD_A") key(1.0, "cni 0 SELECT_7") key(1.3, "cni 1 EXEC")
	key(1.5, "cni 0 BRT_UP") key(1.5, "cni 3 KBD_A") key(1.5, "cni 0 sync_page") key(1.5, "anything else")
	if T() > 2.5 and not swapped then swapped = true show[8], show[9] = screens[9], screens[8] end -- the pilot changes page
	socket.sleep(0.016)
end
LuaExportStop()
print("CNI messages: " .. count .. ", slowest frame " .. string.format("%.1f", worst * 1000) .. " ms")
for _, p in ipairs(pressed) do print("PRESSED " .. p) end
