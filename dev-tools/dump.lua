local out = io.open(arg[1], "w")
dofile = function() end
package.loaded["i_18n"] = { translate = function(x) return x end }
setmetatable(_G, { __index = function(_, k) return k end })
for _, t in ipairs({ "Caucasus", "Syria", "PersianGulf", "MarianaIslands" }) do
  radio, beacons = {}, {}
  assert(loadfile("Mods/terrains/" .. t .. "/Radio.lua"))(); assert(loadfile("Mods/terrains/" .. t .. "/Beacons.lua"))()
  local function mhz(f, k) local v = f and f[k]; return v and v[2] and string.format("%.3f", v[2] / 1e6) or "" end
  for _, v in ipairs(radio) do out:write(table.concat({ t, "R", v.radioId or "", mhz(v.frequency, "UHF"), mhz(v.frequency, "VHF_HI"), mhz(v.frequency, "VHF_LOW") }, "|"), "\n") end
  for _, v in ipairs(beacons) do out:write(table.concat({ t, "B", v.beaconId or "", (v.type or ""):gsub("BEACON_TYPE_", ""), v.callsign or "", tostring(v.frequency or ""), tostring(v.channel or ""), tostring(v.position[1]), tostring(v.position[3]), tostring(v.direction or ""), (v.display_name or "") }, "|"), "\n") end
end
out:close()