-- Checks every C-130J CNI-MU page layout that LiveMap.lua reads from the game: for each page it makes up what the screen
-- would show (all of its items, then only some of them) and checks that the script recognises that page again and puts
-- every item back on the line and column the layout says. Run with the game's own Lua from the game folder (it only reads):
--   bin\luae.exe <this file> <LiveMap.lua> [page name to print]
local script, printPage = arg[1], arg[2]
package.path = package.path .. ";.\\LuaSocket\\?.lua"
package.cpath = package.cpath .. ";.\\LuaSocket\\?.dll"
log = { INFO = 1, write = function() end }
LiveMapTest = {}
local f = assert(io.open(script, "r"))
assert(loadstring(f:read("*a"):gsub("local HOST, PORT = \"127.0.0.1\", %d+", "local HOST, PORT = \"127.0.0.1\", 42799"), "=LiveMap.lua"))() -- never the real app's port
f:close()
LuaExportStart() -- opens the socket module the loader's clock uses; nothing listens, nothing is sent that matters
local pages
repeat pages = LiveMapTest.cniPages() until pages ~= nil
assert(pages, "the page layouts could not be read")

local RULE = string.rep("-", 41)
local function sample(d) -- a text this item could show
	if d.text then return d.text end
	local fmt = d.formats and d.formats[1]
	if type(fmt) ~= "string" then return "X" end
	local args = {}
	for spec in fmt:gmatch("%%[%-%+ #0]*%d*%.?%d*([%a%%])") do
		if spec == "s" then args[#args + 1] = "AB" elseif spec ~= "%" then args[#args + 1] = 7 end
	end
	local ok, text = pcall(string.format, fmt, unpack(args))
	return ok and text or "X"
end
local guid = 0
local function show(defs, keep, out, expect) -- what DCS would list for these items
	for _, d in ipairs(defs) do
		if keep(d) then
			guid = guid + 1
			local text = sample(d)
			out[#out + 1] = RULE
			out[#out + 1] = d.title and "cni_title" or d.scratch and "cni_scratchpad" or ("{G" .. guid .. "}")
			out[#out + 1] = text
			if d.isText and text:find("%S") then expect[#expect + 1] = { d.row, d.col, d.align, text } end
			if d.kids then
				out[#out + 1] = "children are {"
				show(d.kids, keep, out, expect)
				out[#out + 1] = "}"
			end
		end
	end
end
local function twins(defs, skip) -- of two items that are the same text in the same place, only the first shows
	for i = 2, #defs do
		local a, b = defs[i - 1], defs[i]
		if (a.text ~= nil and a.text == b.text or a.formats and b.formats and a.formats[1] == b.formats[1]) and ((a.kids ~= nil) == (b.kids ~= nil)) and (a.kids or (a.row == b.row and a.align == b.align and math.abs(a.col - b.col) < 0.6)) then skip[b] = true end
		if b.kids then twins(b.kids, skip) end
	end
	if defs[1] and defs[1].kids then twins(defs[1].kids, skip) end
end

local bad, done, wrongPlace = 0, 0, 0
local unsure, total, unsurePages = { 0, 0 }, { 0, 0 }, { {}, {} }
for n, page in ipairs(pages) do
	local skip = {}
	twins(page.roots, skip)
	local count = 0
	for variant = 1, 2 do
		local out, expect = {}, {}
		show(page.roots, function(d)
			if skip[d] then return false end
			count = count + 1
			return variant == 1 or d.text ~= nil or d.title or d.scratch or count % 3 ~= 0 -- variant 2: every third value is not showing
		end, out, expect)
		local raw = table.concat(out, "\n") .. "\n"
		local st = { mems = {} }
		local json = LiveMapTest.cniBuild(0, st, raw)
		local got = json:match('"p":"([^"]*)"')
		done = done + 1
		local same = st.page == page
		if not same and st.page then -- another page that is identical in what it shows is as good
			local other = {}
			show(st.page.roots, function() return true end, other, {})
			same = #st.page.roots == #page.roots and st.page.title and page.title and st.page.title.text == page.title.text
		end
		if not same then
			bad = bad + 1
			print("NOT RECOGNISED  " .. page.name .. " (variant " .. variant .. ") -> " .. tostring(got))
		else
			local items = {}
			for row, col, align, flags, text in json:gmatch('%[(%d+),([%d%.%-]+),(%d),(%d+),"(.-)"%]') do
				items[#items + 1] = { tonumber(row), tonumber(col), tonumber(align), text }
				if tonumber(flags) >= 8 then unsure[variant] = unsure[variant] + 1 unsurePages[variant][page.name] = (unsurePages[variant][page.name] or 0) + 1 end
				total[variant] = total[variant] + 1
			end
			local off = 0
			if variant == 1 then
				for i, e in ipairs(expect) do
					local g = items[i]
					if not g or g[1] ~= e[1] or math.abs(g[2] - e[2]) > 0.06 or g[3] ~= e[3] then
						off = off + 1
						if printPage == page.name then print(string.format("  item %d '%s': layout says line %d col %.1f align %d, got line %s col %s align %s", i, e[4], e[1], e[2], e[3], tostring(g and g[1]), tostring(g and g[2]), tostring(g and g[3]))) end
					end
				end
			end
			if off > 0 or (variant == 1 and #items ~= #expect) then
				wrongPlace = wrongPlace + 1
				print("WRONG PLACE     " .. page.name .. ": " .. off .. " of " .. #expect .. " items (" .. #items .. " sent)")
			end
		end
		if printPage == page.name and variant == 1 then print(raw) print(json) end
	end
end
print(#pages .. " pages, " .. done .. " checks, " .. bad .. " not recognised, " .. wrongPlace .. " with items in the wrong place")
for variant = 1, 2 do
	local names = {}
	for name, n in pairs(unsurePages[variant]) do names[#names + 1] = name .. " " .. n end
	table.sort(names)
	print("variant " .. variant .. ": " .. unsure[variant] .. " of " .. total[variant] .. " items marked 'place not sure', on " .. #names .. " pages: " .. table.concat(names, ", "):sub(1, 1500))
end
