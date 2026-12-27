# DCS Live Map

A moving map and glass-cockpit display for DCS World that runs on your iPad, phone or any second screen, in the browser. No app to install on the tablet.

It was built to see how far you can go **without failing the integrity check**: nothing in the DCS game folder is changed, ever. The only thing added to DCS is one small export script in your `Saved Games` folder.

> Unofficial. Not made by, or connected with, Eagle Dynamics or any module developer.

![The map page with the HSI, route, units and SAM rings](docs/screenshots/map.jpg)

| | |
| --- | --- |
| ![ALL page, F-16C](docs/screenshots/all-f16.jpg) | ![SYS page, F-16C](docs/screenshots/sys-f16.jpg) |
| ![SMS page, F-16C](docs/screenshots/sms-f16.jpg) | ![SYS page, C-130J](docs/screenshots/sys-c130j.jpg) |

![CNI page, C-130J: the CNI-MU screen with working keys](docs/screenshots/cni-c130j.jpg)

*Map, ALL, SYS and SMS pages for the F-16C, and the SYS and CNI pages for the C-130J. Pictures taken with simulated flight data.*

## What you get

**Map page**
- Your aircraft on a street or satellite map, north-up or heading-up, with trail and route
- An HSI drawn over the map (the F-16 uses the course, range and mode from the jet's own HSI)
- Friendly and enemy units, missiles in flight and SAM range rings, **only when the server shares them**
- F10 zones, borders and labels from your last visit to a server, bullseye, nearest friendly base
- Airfield cards: runways, tower frequencies, TACAN, ILS, VOR, NDB
- The server's kneeboard pages, night mode, map dimming

**Display pages** (ALL, SYS, FLT, SMS, DED, CNI), laid out like a cockpit display with touch keys around the edge
- FLT: attitude, HSI, speeds, altitudes, G, AoA, wind. Works for every aircraft. The F-16 also gets its DED here.
- SMS: what hangs on each station, chaff, flare, gun. Works for every aircraft that reports its stores.
- SYS: engine, fuel, hydraulics and cautions, with its own layout for:

| Aircraft | What SYS shows |
| --- | --- |
| F-16C | RPM, FTIT, oil, nozzle, fuel flow, fuel by system, hydraulics A/B, EPU, cabin altitude, caution lights, and the **DED** (all pages, laid out as in the jet) |
| F/A-18C | Both engines (RPM, EGT, fuel flow, oil), fuel total / internal / bingo, hydraulics 1/2, brake pressure, cautions |
| C-130J | Fuel in every tank, APU, bleed air, aux hydraulics, fuel pressure, cabin altitude and pressure, DC volts |
| Everything else | Plain tiles with whatever DCS reports (gear, flaps, RPM, temperature, fuel) |

- DED: the F-16's data entry display on a page of its own.
- CNI: a virtual **C-130J CNI-MU**. The screen shows what the pilot's, copilot's or aug crew's unit shows, and the keys on the tablet press the keys in the cockpit. The EXEC light is shown too.

The aircraft is recognised by itself when you get into the cockpit.

**Make it yours**

Click **Customize the display...** in the app window. A designer opens that shows the real tablet page: add pages, drag and resize the panels, choose which pages the keys open, then click **Save to iPad**. The tablet changes right away.

## Install

You need Windows 10 or 11 and DCS World. Nothing else.

1. Download `DCS-Live-Map.zip` from the [Releases](../../releases) page and unpack it anywhere (for example your Desktop).
2. Close DCS, then open **DCS Live Map.exe**.
   - Windows may say it "protected your PC" because the program is not signed. Click **More info**, then **Run anyway**.
3. The app asks to install its DCS script. Click **Yes**.
4. When Windows asks about network access, tick **Private networks** and click **Allow**. (Without this the iPad cannot reach your PC.)
5. On your iPad or phone, on the same Wi-Fi as the PC, point the camera at the QR code in the app window and open the link.
6. Start DCS and fly. The map follows you as soon as you are in a cockpit.

Tip: tick **Open by itself when DCS starts** and you never have to think about it again.

To use it on the PC itself (a second monitor), click **Open in browser**.

### Updating

Download the new zip, replace the exe, open it. If the DCS script changed, the app says "an update is ready": close DCS and click **Update DCS script**.

### Removing

Click **Remove from DCS** in the app window, then delete the exe. That takes out the one line it added to `Export.lua` and deletes its script. Your original `Export.lua` is also kept as `Export.lua.before-livemap.bak`.

## Is it safe for the integrity check?

- It never writes to the DCS game folder. It reads a few data files there (for example the F-16's DED page layouts) and nothing more.
- It adds `Saved Games\DCS\Scripts\LiveMap\LiveMap.lua` and one line at the end of `Saved Games\DCS\Scripts\Export.lua`. If you already have an `Export.lua` (SRS, Tacview, DCS-BIOS...), your lines are kept and a backup is made.
- The script uses the export functions DCS documents for this purpose, plus `list_indication`, which only reads the text a cockpit screen is already showing.
- The C-130J CNI keys are pressed with `performClickableAction`, the same call other export tools use for cockpit buttons. Only the CNI-MU's own keys can be pressed, only in a C-130J, and only from a paired device. Untick **iPad can press the C-130J CNI keys** in the app window to switch it off.
- **Servers stay in charge.** If a server switches off object export, you do not see other units. This app does not work around that, and it will not be changed to do so.

## What it cannot show

- Units on servers that hide them.
- TACAN and ILS needles (DCS does not give out the station position).
- Radar, RWR and targeting pod pictures.
- F/A-18C: nozzle position, fuel per tank, its own HSI page.
- C-130J: the four engines' gauges and the caution lights (so far).

## How well tested is it?

Honestly: it was built by one pilot for their own setup.

- Map, missiles, sides, F-16 panels and the C-130J overhead values have been checked in real flights.
- The F/A-18C panels and the SMS station order have so far only been checked against a stand-in for DCS.
- The C-130J CNI: the screen text has been read in a real flight. The key presses and the EXEC light have so far only been checked against a stand-in for DCS. A few items on a few CNI pages may sit in the wrong place; those the script is not sure about are drawn in amber.
- Maps with zones and airfield data: Caucasus, Syria, Persian Gulf, Marianas, Kola. Other maps still show your position, but not zones.

If something reads wrong in your aircraft, open an issue and attach the lines containing `LiveMap` from `Saved Games\DCS\Logs\dcs.log`. The script writes what the aircraft really reported there, once per mission.

## Privacy and network

- Everything stays on your home network. The app talks to DCS on your own PC and serves a page to devices on your Wi-Fi.
- The page is protected by a pairing code (it is inside the QR code). Use **New pairing code** to lock out a device.
- The only thing fetched from the internet is the map picture, from Esri's public map tiles.

## Build it yourself

No tools needed: the C# compiler that ships with Windows is enough.

Double-click `Build.cmd`. The result is `build\DCS Live Map.exe`.

- `app/source/src/` is the Windows app (C# 5, WinForms), `index.html`, the whole tablet page, and `design.html`, the designer.
- `app/source/dcs/LiveMap.lua` is the DCS export script. It is packed inside the exe.
- `dev-tools/` has a stand-in for DCS for testing without the game, and the airfield data generator.
- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) explains the design.

## Credits

- Map tiles: Esri World Street Map and World Imagery.
- Airfield positions and runways: [pydcs](https://github.com/pydcs/dcs). Frequencies and beacons: read from the data files DCS ships.
- The idea of a tablet glass cockpit for a flight sim comes from the BMS community. This is an independent project with its own code and design.

## Licence

MIT. See [LICENSE](LICENSE).
