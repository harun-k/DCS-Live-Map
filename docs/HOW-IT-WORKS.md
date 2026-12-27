# How DCS Live Map works

    DCS export script (Lua) --UDP 127.0.0.1:42691, JSON--> DCS Live Map.exe (C#, WinForms)
        --TCP 8642: web page + server-sent events /events--> browser on the tablet (canvas map, Esri tiles)

## The rule everything follows

Never change a file in the DCS game folder. Reading it is fine. Only `Saved Games\DCS` is written to.
The app also does not work around a server that hides other units.

## Parts

- `app/source/dcs/LiveMap.lua`: the export script. Chains any existing `LuaExportStart` / `LuaExportAfterNextFrame` /
  `LuaExportStop`, wraps everything in `pcall`. Sends these messages:
  - `own` (10 Hz): position, heading, speed, altitude, fuel
  - `sys` (10 Hz, stores once a second): flight data, mechanics, engine, stores, and per-aircraft blocks `f16`, `ehsi`, `f18`, `c130`
  - `units` (1 Hz, in parts of 40), `route` (every 5 s), `shots` (missiles, only while one is flying), `stop`
- `app/source/src/LiveMap.cs`: `Program` (arguments below), `DcsScript` (installs the Lua script into Saved Games),
  `AutoStart` (the "open with DCS" watcher), `Hub` (UDP relay), `Server` (page, pairing, `/events`, `/marks`, `/page/N`), `MainForm`.
- `app/source/src/Zones.cs`: map projection, a data-only Lua table parser, the reader for F10 marks in `.trk` / `.miz`,
  and a watcher that follows `Logs\dcs.log` for the mission being loaded.
- `app/source/src/Airfields.cs`: generated airfield data. `Qr.cs`: QR encoder.
- `app/source/src/index.html`: the whole tablet page, no libraries.

Command line: `--local` (this PC only), `--saves=<folder>` (use another Saved Games\DCS folder), `--minimized`,
`--watch` (background watcher), `--install-script`, `--remove-script`.

The compiler is the .NET Framework 4 one that ships with Windows, so the C# is version 5: no `$""`, no `?.`.

## Where aircraft data comes from

- Documented `LoGet*` export functions for everything general.
- `GetDevice(0):get_argument_value(n)` for needles and lamps (F-16C, F/A-18C). Argument numbers and scales are taken
  from each module's `mainpanel_init.lua` and `MainPanel\lamps.lua`.
- `list_indication(id)` for values that only exist as text on a cockpit screen: the F-16 EHSI, the F/A-18 IFEI, the
  C-130J overhead number windows. The C-130J's items have no names, so its windows are found by shape: the total-fuel
  window is followed by tank windows whose amounts add up to it.

The script writes what it found to `dcs.log` once per mission (lines containing `LiveMap` and `check:`). That is the
way to see what a real aircraft reports.

## The C-130J CNI-MU

The three units are screens 8, 9 and 10 of `list_indication`. Their items have no usable places, so the script runs the
game's own page files (`Mods\aircraft\C130J\Cockpit\Scripts\CNI_MU\pages\*.lua`, read-only, in a sandbox) to learn where
each item of each page sits, and fits what the screen shows to that. Message: `cni` {u: unit, p: page, l: [[row, col,
align, flags, text], ...]}; `cnix` carries the three EXEC lamps (cockpit arguments 3990, 3992, 3994).

Keys: the page posts `<unit> <KEY>` to `/cni`; the app sends it by UDP to the script, which checks it against a fixed
list and calls `GetDevice(25|26|27):performClickableAction`. `dev-tools/cni-test.lua` and `cni-pages.lua` test this
without the game.

## The designer

`design.html` is served at `/design` and shows the real page in a frame. The layout is one line of JSON in `layout.json`
next to the exe (`GET/POST /config`, POST from the PC only) and is sent to every open page as `cfg`.

## Pairing

An 8-character code travels in the URL fragment, is posted to `/pair`, and is exchanged for an HttpOnly, SameSite
cookie. Ten wrong tries lock pairing for a minute. The code is stored in `pairing-code.txt` next to the exe.

## F10 zones

DCS writes `Saved Games\DCS\Tracks\Multiplayer\<mission>-<date>-<time>.trk` (a zip) when you leave a server, so zones
are from your last visit, not live. Files are opened with full sharing so DCS is never blocked.

`track/net` inside the zip: `BIN`, then records: double time, int32 kind, uint32 seq, int32 length, 4 bytes, payload.
Payload type is a big-endian int: `0x2B3` add mark, `0x2B5` change, `0x2B6` remove (id at 8), `0x13F` update (u16 sub at
8: 2 line colour, 3 fill, 4 text; id at 10). Add mark: id at 8, three u16-length strings, doubles z then x, side byte
(1 red, 2 blue, -1 all), 4 bytes time, then a top bit meaning "already removed"; from 12 bytes after the side byte the
fields are shifted by 2 bits: type, stroke RGBA, line style, radius, fill RGBA, count, points (z, x doubles).
Types: 0 pin, 1 line, 2 circle, 5 text, 6 quad, 7 polygon. Only shapes for everyone and for the player's own side are
sent to the tablet.

Projection constants are checked for Caucasus, Syria, PersianGulf, MarianaIslands and Kola. To add a map, derive the
transverse Mercator central meridian and false easting / northing from that map's `beacons.lua` (`position` against
`positionGeo`).

## Airfield data

`dev-tools/genfields.ps1` builds `Airfields.cs` from two sources: tower frequencies and beacons from the files DCS
ships (`Mods\terrains\<map>\Radio.lua`, `Beacons.lua`, dumped by `dev-tools/dump.lua` run with DCS's `bin\luae.exe`,
read-only), and positions and runways from pydcs. ILS entries are kept only when the localizer agrees with the runway.

## Testing without DCS

`dev-tools/flight4.lua` is a stand-in for DCS. Run it with DCS's own `bin\luae.exe`, with the DCS folder as the working
directory (read-only):

    luae.exe flight4.lua <path to LiveMap.lua> <seconds> sp|mp|blocked <result file> [f18|c130]

It flies an F-16 (or an F/A-18C or C-130J) with units, SAM sites and missile launches. To test next to a running copy
of the app, build a second copy with other ports (replace 42691, 8642 and the mutex names).
