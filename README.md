# HeaterBar

A macOS menu bar app for Philips Wi-Fi heaters (tested with CX3120 and CX5120).
It talks to them directly on the local network, no Philips account or cloud.

```sh
./build.sh --run
```

The first run adds HeaterBar to the login items, so it opens when you log in
(remove it in System Settings > General > Login Items). Rebuilding keeps it there.

- Heaters are found automatically on the Mac's local network and remembered.
- Local protocol: CoAP on UDP 5683, encrypted as in the open-source `aioairctrl`.
  Status keys: `D03102` power, `D0310E` target °C, `D03224` room °C × 10.
- Some models (CX5120) publish their status only after a command, so the app
  sends an empty one to ask. Their first reading can take 10–15 seconds.
- Each heater is always reached from the same local port and subscription token,
  so restarts replace the old subscription instead of piling up new ones.

## Logs for analysis

`~/Library/Application Support/HeaterBar/logs/YYYY-MM-DD.csv`, kept 30 days: one
line each time a heater's state changes (room-only changes are not logged).
The table button at the bottom of the menu opens today's file in your
spreadsheet app. Where the region uses a decimal comma (Belgium), Numbers and
Excel expect semicolons between fields, so the button opens a converted copy
instead: semicolons, decimal commas, and the event in quotes when it contains
a ";". The copy is `~/Library/Caches/HeaterBar/HeaterBar log YYYY-MM-DD.csv`,
replaced each time. The log itself stays comma-separated for scripts. An
event is always one line: line breaks in its text become spaces.
A copy of each file is kept for good in this project's `logs/` folder (not
in git: it is personal data).

`logs/minutes/YYYY-MM-DD.csv`, kept for good: one line per heater per minute
(time, heater, room, target, heating, eco, energy_wh, outdoor, desk,
desk_humidity, on, present, vent, outdoor_humidity), the data for learning how the room behaves over a winter.
It is written as each minute ends, and at launch any day it lacks is filled
in from the week-long `history.json`. `on` is whether the heater was switched
on; `present` whether someone was at the Mac at any point in the minute (not
locked or idle for 10 minutes). No line at all means the Mac was asleep or off.
`vent` is the window vent of the room this Mac is in, as set by hand with the
wind button left of the leaf on its card (teal when open; also logged as an event in the daily CSV), to
measure what it does to the humidity and the temperature.

| Column | Code | Values |
|---|---|---|
| power | D03102 | 1 on, 0 off |
| selected_mode | D0310C | 0 Auto+ or Auto (told apart by D03180, set in Air+: 1 Auto+, 0 Auto; the card shows whichever is set), 65 High, 67 Medium, 66 Low, −127 Fan (−16 when off) |
| running_mode | D0313F | what actually runs: 65/66/67 heating, −16 Auto+ idle, 0 fan |
| level | D0310D | 1–3 heating power, 4 fan, 0 idle (always 1 on the CX5120: its running mode tells High from Low) |
| function | D0310A | 3 heater, 1 fan only |
| target | D0310E | °C |
| room | D03224 | °C |
| oscillation | D0320F | 0 off; on is 45 on the CX3120, 17920 on the CX5120 (which is switched on with 17222) |
| timer_step | D03110 | 0 off, 1 = 30 min, n = n − 1 hours. The card counts it down: the CX3120 reports the minutes left (D03211), the CX5120 only the setting, so HeaterBar counts from when it saw it set. Switching on clears a timer, so it can only be set while on |
| estimated_watts | | from the level at Philips' rated power. CX3120: Low 800, Medium 1,200, High 2,000 W, fan 2 W (until 2026-10-28 10:4x: measured 900 / 1,100 / 1,900). CX5120: Low 1,200, High 2,000 W, fan 8 W (until 2026-10-28 19:1x it used the CX3120 figures). +3 W oscillating |
| outdoor | | °C outside: from the Netatmo station's outdoor module (sheltered at the house) since 2026-11-26 12:0x, Open-Meteo's model before then and whenever Netatmo has nothing newer than 30 min (added 2026-10-28 10:1x) |
| away | | 1 while nobody is at the Mac (see Eco when away) |
| desk | | °C from the desk thermometer, on the Office lines only (added 2026-10-30 20:4x; files from that day on were given the empty columns) |
| desk_humidity | | % from the desk thermometer |
| event | | on lines of their own: each command HeaterBar sent, why, and the heater's answer, e.g. `command D03102=1 (eco: you are back): accepted`; a command re-sent because the heater accepted it but reported otherwise 12 s later ends in `, check`, and `check: no report since …; not sent again` when a heater that only reports changes (CX5120) stayed silent; also `unreachable: no answer to ping`, `reachable again`, and `fault code N` / `fault cleared` (D03240, 0 when all is well; Philips does not document the codes) |

## Eco when away

The leaf button on the Office card (the room this Mac is in) chooses what that heater does while nobody is at the
Mac: nothing, lower the target by 1° or 2°, or switch off. Away means the screen
locked, or no keyboard or mouse input, for 10 minutes, or the Mac going to sleep
(acted on at once). Back means unlocked and used again: the target is restored,
or the heater switched back on, unless it was changed meanwhile. If the
heater does not answer (the Mac just woke, a Wi-Fi drop), that is tried
again 30 seconds later or once it is reachable again, up to 5 times. Only heaters
that are on are touched; each change is a command, so it beeps.

The same menu can also switch the heater off after a long absence (1, 2 or 4
hours). It uses the heater's own timer, set in the same command as the lower
target (one beep), so it works even while the Mac sleeps. On return the timer
is cancelled, or the heater switched back on with its target restored. A timer
you set yourself is left alone. The Office (which counts its timer down) also
offers 30 minutes.

Heaters elsewhere (the Bathroom) get only auto-off in that menu: whenever the
heater is switched on, here, in Air+ or on the heater, without a timer, its
timer is set (1, 2 or 4 hours) as soon as it reports being on: not in the
"on" command itself, which the heater drops while switching on, so two beeps
wherever it was switched on. At launch, if it is on without a timer, setting that timer is also
what makes it report, one beep instead of the two of the timer on/off check.

When the Mac shuts down, HeaterBar switches off the heaters
that are on before it quits (macOS waits for it, 4 seconds at most), so
none is left heating with nobody to watch it. Each heater can be kept on
instead, in its leaf menu ("On shutdown"). A restart, logging out, or Quit
in the menu, leaves them as they are. The log shows it as
`command D03102=0 (Mac shutting down): accepted`.

## Desk thermometer

On the Office card the room temperature is the desk's (humidity and battery
on hover), with the heater's own sensor, next to the heater, small below it.
The desk humidity is shown beside it, in grey, or blue when over 60 % (with
the dew point: condensation on the window, mould) and orange under 35 %, with
advice on hover. While it is over 60 % the menu bar icon turns blue too
(orange, heating, wins). It comes from a
Xiaomi Monitor 3 Mini (MJWSD06MMC) running pvvx's
[ATC_MiThermometer](https://github.com/pvvx/ATC_MiThermometer) firmware
(`MJ6_v…`), which broadcasts them in the open BTHome format: no pairing, no
key, no Xiaomi account once flashed. HeaterBar listens to those Bluetooth
broadcasts (macOS asks once for Bluetooth access) and remembers the first
thermometer it hears. The graph draws it as a blue line beside the heater's,
and its °C | % switch shows the desk humidity instead (40–60 % shaded), on its
own scale rather than a second axis. A reading older
than 5 minutes is not shown.

Flashing the factory firmware (2.1.1.0009) over Bluetooth needed its Mi Token
and Bind Key once: add it in Mi Home, get both with
[Xiaomi-cloud-tokens-extractor](https://github.com/PiotrMachowski/Xiaomi-cloud-tokens-extractor),
then log in and flash in pvvx's
[TelinkMiFlasher](https://pvvx.github.io/ATC_MiThermometer/TelinkMiFlasher.html) in Chrome.

`history.json` in the same folder holds one reading per minute, kept a week (room, target, Eco,
heating, energy) for the graph, which shows one day at a time. `energy.json` keeps each heater's energy per day for good,
for the total (click the energy line on a card to switch between today and the total) and for the day shown on the back. `logs/2026-10-28-office-raw-status.log` in this
project is the raw capture from the day the codes were mapped.

## Nest thermostat

A Nest thermostat (Gen 2) running [No Longer Evil](https://nolongerevil.com) gets
its own card, "Living room", below the heaters: room temperature and humidity,
the target (0.5° steps, sent once the clicks stop), heating on or off, and
whether the boiler is heating, in Eco or away. It is read once a minute through
No Longer Evil's hosted API. A target change holds until the next change in
the thermostat's own schedule, and can take a few minutes to reach a sleeping
thermostat.

The leaf button lowers the target to the thermostat's eco temperature (15°)
until the program's next step, which then takes over; a second click goes back
to the program at once. (The hosted API's "away" only arms the thermostat's own
motion-based Eco, so it is not used.) A small green leaf beside the target is
Nest's own, shown when the target saves energy. Under the temperatures, a strip
shows today's program (darker is warmer) with the boiler's runs marked under it
and the present as a white line, then the program's next two changes, e.g.
"Next 22:30 → 19° · 07:00 → 20°". The line above the boiler time gives the last
run and the day's starts ("Last ran 19:40–20:05 · 6 starts today"): many short
runs mean the boiler is cycling. The target's help says until when it holds;
the graph draws the program as a purple dotted step line. While the boiler heats, Nest's own estimate shows, e.g.
"21° in 25 min".

Beside the Wi-Fi icon, a house means home, and an orange walking figure
means away: Nest's own Auto-Away (its motion sensor saw no one for a while,
`auto_away` in the status's shared bucket, read-only: 0 home, above 0 no one
seen), counted only while Auto-Away is on, or the phones' away below. The
sensor's flag is set even with Auto-Away off, and the thermostat then ignores
it (2026-11-27: `auto_away` 1, target 20°, eco "schedule"). A person icon before it
always shows the sensor's own state, Auto-Away on or off: a standing figure
when it has seen someone recently, a crossed-out person when it has seen no
one for a while. Its help says since when (and, with Auto-Away on, that no
one seen sends the Nest away), and each change is in the event log ("nest
sensor: no one seen"). Away set by hand isn't shown. The thermostat has no away
on its menu, and the No Longer Evil app's away (`away` in the device bucket)
and the API's /away (the user bucket) never reach this Gen 2. Auto-Away counts as on when `auto_away_enable` in the device bucket is
true and `auto_away_learning` is `ready`.

**Phone away.** When the family's phones are set up (see below), the house is
a button. Click it to let the phones send the Nest away and back; it turns
blue while this is on, and its help says who is home. As soon as a read finds
nobody home, the Nest's
target goes to its eco temperature (15°). As soon as a phone is
back, the target returns to the program's temperature. The API's away isn't
used: on 2026-11-26 away set in the No Longer Evil app (it writes `away` in
the device bucket; the API's /away writes the user bucket) never reached the
thermostat, whose screen kept showing 20° and no away. The structure bucket,
where Nest kept away, has no away flag on this server. While away,
the schedule's next step is undone, at most every 15 minutes. A target set by
hand (on the thermostat, or with the card's buttons) ends the away: someone
is home without a phone. Only a change in who is home acts, so the phones
don't fight that person. Switching phone away off while away goes back to
the program. While Nest's own Auto-Away is on, the thermostat manages home
and away itself: the house icon is no longer a button, phone away does
nothing and who is home isn't read, and a phone away in progress when
Auto-Away is switched on goes back to the program. When who is home isn't known (the presence service not
running, unable to read the router, or its reply over 25 minutes old),
nothing is decided. Each command is in the event log, marked
"(phones)".

Who is home comes from PresenceBar on this Mac (`get PresenceBar` through
AppLink, `Sources/AppLink.swift`), which reads the
family's iPhones from the TP-Link Archer router's client list. HeaterBar
reads it every minute while phone away is on (a local read costs nothing, so
away follows the service's own 10-minute router check with almost no delay), and at once when it is
switched on; while it is off, it isn't read. Whether a phone that just left
the Wi-Fi still counts as home is the service's call. HeaterBar no longer
signs in to the router itself: the router allows one admin session at a
time, so two apps reading it shut each other out. The event log records a
change in who is home and a failed read, on the first try and then hourly
("presence read failed (service not running), try 1").

Beside the humidity, the living room's CO₂ in ppm comes from the Netatmo
station's main module (see Outdoor temperature and humidity), in the Netatmo
app's colours: green below 1,000 ppm, yellow to 1,400, orange to 1,700, red
above. It is not archived: Netatmo keeps its history.

The card only appears when an API key (read and write, `nle_…`) is saved in
`~/.config/nle/api_key`, never in this repository. The thermostat's minutes go
in the same archive as the heaters', as `Living room`, with its humidity in
`room_humidity`, the motion sensor in `nest_sensor` (1 someone seen recently,
0 no one seen for a while, Auto-Away on or off) and the phones in
`phones_home` (1 someone home, 0 nobody, empty when not read), so the two
ways of telling whether anyone is home can be compared later; the boiler starting and
stopping is logged as an event. It
drives the boiler, so its heating periods show when the radiators warm the
rest of the house too.

## Outdoor temperature and humidity

The panel's header shows the outdoor temperature and humidity. They come from
the Netatmo weather station's outdoor module, read every 10 minutes from
Netatmo's cloud API (the module sends a reading about every 10 minutes). The
keys are in `~/.config/netatmo/credentials.json` (`client_id`,
`client_secret`, `refresh_token`), shared with `~/Projects/netatmo/netatmo.py`.
Both write the new access and refresh tokens back to that file. Without the
file, or when the latest Netatmo reading is older than 30 minutes, the values
come from Open-Meteo's weather model for the house's location, read from
`~/.config/heaterbar/location.json` (`{"place", "latitude", "longitude"}`, kept
out of the repo). Open-Meteo always supplies
the weather symbol. The help on the label says which source is in use.

The Bathroom card also shows the bedroom, the other room upstairs, from the
station's extra indoor module (named "Chambre"): "Bedroom 20.5° · 51 % ·
1497 ppm", with the CO₂ in the same colours as the Living room's. Netatmo's
readings are not archived here, since its API keeps their history.

When the menu bar icon is hidden (behind the notch on the laptop screen), open HeaterBar again from Spotlight or Finder while it runs: its panel then opens in a normal window.

## API (AppLink)

Other apps on this Mac use HeaterBar through AppLink (`Sources/AppLink.swift`, `Sources/HeaterAPI.swift`):
distributed notifications, no port and no server. The protocol is described in CommandBridge's README
(`~/Projects/CommandBridge`).

- `get HeaterBar`: each heater (id, name, model, on, target, room temperature, heating, mode, stale, problem),
  the Nest, the bedroom and outdoor readings, and the target range.
- `do HeaterBar set_power {"heater": "Office", "on": true}` switches heating on or off (the target is kept), and
  `set_target {"heater": "Office", "target": 20}` sets the temperature to reach (5–37°). The Nest is the heater
  `"Living room"`: `set_power` is heat or off, and `set_target` is 9–32° (halves allowed, heat mode as the panel
  does). The answer comes once the heater or No Longer Evil accepted, or says it didn't. These switch real devices at
  once; whether to confirm with a person first is the caller's choice.

- event `heating` `{"heater": "Living room", "heating", "room_temperature", "target"}` when the Nest's boiler
  starts or stops heating (from its status, read once a minute; nothing at launch).

CommandBridge uses these for "Alexa, température…" and "Alexa, chauffage…" (done at once, no confirmation).
All the voice handling is in CommandBridge.
