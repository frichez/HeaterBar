# HeaterBar

A macOS menu bar app for the heating at home. From one panel you can see and control:

- the Philips Wi-Fi heaters (tested with the CX3120 and the CX5120), directly on the local network, with no Philips
  account or cloud;
- a Nest thermostat (Gen 2) running [No Longer Evil](https://nolongerevil.com), which drives the boiler and heats the
  whole house;
- the readings of a Netatmo weather station (outdoor, living room, bedroom) and of a Bluetooth desk thermometer.

It also saves energy when nobody is at the Mac or at home, notices a wood fire in the fireplace, and keeps logs
to learn how the rooms behave over a winter.

```sh
./build.sh --run
```

The first run adds HeaterBar to the login items, so it opens when you log in. You can remove it in System Settings >
General > Login Items, and rebuilding keeps it there. When the menu bar icon is hidden (behind the notch on a laptop
screen), open HeaterBar again from Spotlight or Finder while it runs: the panel then opens in a normal window.

## The panel

- **Menu bar icon**: outlined when every heater is off, filled when one is on, orange while one heats, and blue while
  the desk air is too humid (orange wins).
- **Header**: the outdoor temperature and humidity with the weather symbol, and a button that searches the network
  and refreshes everything.
- **Cards**: the Living room (the Nest) first, then one card per heater. Heaters are found on the network by
  themselves and remembered.
- **Footer**: how many heaters are heating or idle, a button that opens today's log in your spreadsheet app, and Quit.

Every control explains itself on hover.

## Heater cards

- **Power** switches the heater on or off.
- **Target**: the temperature that Auto and Auto+ keep.
- **Modes**:
  - Auto or Auto+ (whichever is set in the Philips Air+ app): the heater chooses its level to keep the target.
  - High, Medium and Low heat all the time, at 2,000, 1,200 and 800 W. The CX5120 has no Medium.
  - Fan only.
- **Oscillation** sweeps the airflow from side to side.
- **Timer** switches the heater off after 30 minutes to 12 hours, and counts down on the card. It can only be set
  while the heater is on, because switching on clears it.
- **Energy**: an estimate of today's energy and cost (from the heating level at Philips' rated power, at €0.39/kWh).
  Click it to switch every card between today and the total.
- **Graph button**: turns the card over to show its temperature graph (see [Graph](#graph)).
- **Wi-Fi icon**: the heater's signal, or a crossed-out icon when it doesn't answer.

Each command makes the heater beep. That includes the commands HeaterBar sends by itself, and the one it sends at
launch to make a CX5120 report its state.

### Office: desk thermometer

On the Office card, the big room temperature is the desk thermometer's. The heater's own reading, taken right next to
the heater, is shown small below it. Beside it is the desk humidity: grey when fine, blue over 60 % (condensation on
the window, mould) and orange under 35 %, with advice and the dew point on hover. A reading older than 5 minutes isn't
shown.

The thermometer is a Xiaomi Monitor 3 Mini (MJWSD06MMC) running pvvx's
[ATC_MiThermometer](https://github.com/pvvx/ATC_MiThermometer) firmware (see [Setup](#setup)). HeaterBar listens to
its Bluetooth broadcasts, so there is no pairing. macOS asks once for Bluetooth access.

### Office: window vent

The wind button, left of the leaf, records by hand whether the window vent is open (teal when it is). The logs then
show what airing does to the humidity and the temperature.

### Eco when away, auto-off, shutdown

The leaf menu chooses what a heater does when nobody is around.

- **Office (the room this Mac is in)**: while nobody is at the Mac, it can do nothing, lower the target by 1° or 2°,
  or switch off.
  - Away means the screen locked, or no keyboard or mouse input for 10 minutes, or the Mac going to sleep. Sleep is
    acted on at once.
  - Back means the Mac is unlocked and used again. The target is then restored, or the heater switched back on,
    unless someone changed it meanwhile.
  - If the heater doesn't answer (the Mac just woke, a Wi-Fi drop), HeaterBar tries again, up to 5 times.
  - The same menu can also switch the heater off after 30 minutes, 1, 2 or 4 hours away. This uses the heater's own
    timer, so it works even while the Mac sleeps; the card's timer then reads "Off in 1h · away". A timer you set
    yourself is left alone.
- **Other rooms (the Bathroom)**: auto-off. Whenever the heater is switched on without a timer (here, in Air+ or on
  the heater), its timer is set to 1, 2 or 4 hours, so it is never forgotten on. That means a second beep.
- **Eco from another app** (every heater): the same menu's first choice (lower by 1° or 2°, or switch off) is also
  what eco does when another app switches it on (`set_eco`, see [API](#api-applink); e.g. CommandBridge). It holds
  until that app switches eco off, then the heater is put back as above. Leaving the Mac and coming back don't end
  it, and it sets no timer. The card then reads "Eco · target lowered". With "Do nothing", `set_eco` answers that no
  eco is set.
- **On shutdown** (every heater, on by default): when the Mac shuts down, the heaters that are on are switched off
  first, so none keeps heating with nobody watching. A restart, logging out or Quit leaves them as they are.

### Bathroom: the bedroom

The Bathroom card also shows the bedroom, the other room upstairs: its temperature, humidity and CO₂, from the
Netatmo station's extra indoor module (named "Chambre").

## Living room card (Nest)

The thermostat drives the boiler, so this card is about the whole house.

- **Room temperature**:
  - With a recent Netatmo reading (under 30 minutes old), the big number is the Netatmo main module's, which sits in
    the living room and measures in 0.1° steps. The thermostat's own reading is shown small after it ("Room ·
    thermostat 19.8°"). The thermostat reports in steps of about 0.5°, on average 0.4° above the Netatmo, and its
    reading is the one it heats by.
  - Without a Netatmo reading, the big number is the thermostat's.
- **Humidity and CO₂**: the humidity is the thermostat's. The CO₂ is the Netatmo's, in the Netatmo app's colours:
  green below 1,000 ppm, yellow to 1,400, orange to 1,700, red above.
- **Target**:
  - − and + change it by 0.5°, sent once the clicks stop.
  - A change holds until the next step of the thermostat's own schedule, and can take a few minutes to reach a
    sleeping thermostat.
  - Nest's own small green leaf shows when the target saves energy.
  - While the boiler heats, Nest's own estimate shows, e.g. "21° in 25 min".
- **Heating** on (following the target) or off.
- **Eco leaf**: lowers the target to the eco temperature (15°) until the program's next step, which then takes
  over. A second click goes back to the program at once. The leaf is also green when eco comes from elsewhere, and
  its help says why:
  - another app switched eco on (CommandBridge, when nobody is home): held until it switches eco off;
  - heating switched off from another app ("Alexa, éteins le chauffage du salon"): held until "allume le chauffage
    du salon";
  - Nest's own Auto-Away.
- **Program strip**: today's program (darker is warmer), the boiler's runs under it, and the present as a white line.
  Then come the next two changes ("Next 22:30 → 19° · 07:00 → 20°"), the last run and the day's starts ("Last ran
  19:40–20:05 · 6 starts today"; many short runs mean the boiler is cycling).
- **Today · boiler 2h10**: the time the boiler heated today, on the last line as on the heaters' cards. Click it
  to switch every card between today and the total; here the total is the boiler's time and starts since HeaterBar
  started following the thermostat ("Total · boiler 38h46 · 130 starts", from the minute archive).

The boiler also heats the hot water, but the thermostat only controls the heating, so the hot water is invisible to
HeaterBar.

### Icons beside the name

- **Wi-Fi**: the thermostat's signal, or crossed out when No Longer Evil doesn't answer.
- **Person**: what the thermostat's motion sensor saw. A standing figure means someone was seen recently, a
  crossed-out person means no one for a while. Each change is in the event log.
- **Flame**: a wood fire in the fireplace (see below).

### Eco while nobody is home

HeaterBar doesn't know who is home, and asks no app. CommandBridge listens to PresenceBar's arrivals and departures:
when nobody is home any more it switches the living room's eco on (`set_eco`, see [API](#api-applink)), and off
when someone is back. Nothing is polled.

- Eco on: the target goes to the eco temperature (15°), and the schedule's next steps are undone until eco off.
- Eco off: the target returns to the program's temperature.
- A target set by hand, or a click on the leaf, ends it: someone is home without a phone. CommandBridge only sends
  a change, so it doesn't fight that person.
- If the heating was switched off from another app ("Alexa, éteins le chauffage du salon") when eco comes on, eco
  takes over, so eco off brings the program back.
- When CommandBridge isn't running, nobody switches eco, so the Nest stays as it is.

Each command is in the event log, marked with the app that sent it, e.g. "(CommandBridge)".

### Fire in the fireplace

A wood fire warms the living room fast while the boiler is off, and that is how HeaterBar tells one is lit:

- **With the Netatmo**: the room rose 0.5° in about 30 minutes, with the boiler off during that time and the 30
  minutes before. On the days measured, the room never rose more than 0.3° in 30 minutes without a fire then, and a
  fire gave 0.6° or more.
- **Without the Netatmo**: the thermostat's reading rose 0.9° within an hour, with the boiler off for the 2 hours
  before. The thermostat is coarser, so this is slower to notice.

A boiler run under 5 minutes doesn't count, because it can't warm the room. On 2026-12-05, a 1-minute run at 12:31,
just before the heating was switched off by voice, held back a fire lit at 12:45 until 14:28.

The fire counts as out once the room is back 0.5° (Netatmo) or 1° (thermostat) below its warmest since the fire was
lit, or once the boiler heats again. While it burns, an orange flame shows beside the name, and the graph shades the
time. "fire lit" and "fire out" go in the event log with the reason. The fire is remembered across restarts.

The method has limits:

- a fire lit while the boiler heats is only noticed once the boiler has been off long enough;
- opening a window can make a fire seem out early.

## Graph

The graph button turns a card over to show one day of temperatures, one reading per minute, kept for a week. The day
picker in its corner chooses the day, and the line at the bottom gives that day's energy, cost and heating time.

- **Lines**:
  - the room temperature (the heater's, or the thermostat's for the Living room);
  - the target, dashed;
  - on the Office, the desk thermometer in blue;
  - on the Living room, the program as a purple dotted step line.
- **Shading**: the heating periods, Eco, the window vent open (Office) and, in red, a fire (Living room).
- **°C | %** (Office): switches to the desk humidity, with 40–60 % shaded.

Hovering over the graph shows the values at that minute.

## Logs

The logs are for analysis. Both kinds also go to this project's `logs/` folder, which is not in git because it is
personal data.

**Event log**: `~/Library/Application Support/HeaterBar/logs/YYYY-MM-DD.csv`, kept 30 days. It has a line each time a
heater's state changes (a change in the room temperature alone isn't logged), and lines of their own for events:

- each command HeaterBar sent, why, and the answer;
- a heater unreachable or reachable again, and fault codes;
- the boiler starting and stopping;
- the Nest's sensor, eco from another app, and fire lit or out;
- the window vent.

The footer's table button opens today's file. In regions that use a decimal comma, Numbers and Excel expect
semicolons, so the button opens a converted copy instead, `~/Library/Caches/HeaterBar/HeaterBar log YYYY-MM-DD.csv`.
The log itself stays comma-separated for scripts. Columns: see [Technical notes](#technical-notes).

**Minute archive**: `logs/minutes/YYYY-MM-DD.csv` in this project, kept for good. It has one line per heater (and
`Living room` for the Nest) per minute. It is written as each minute ends, and at launch any missing day is filled in
from the week-long graph history. No line at all means the Mac was asleep or off.

| Column | Meaning |
|---|---|
| time, heater | the minute and the card's name |
| room, target | °C; the Living room's room is the thermostat's |
| heating | 1 if the heater or boiler heated at any time in the minute |
| eco | 1 if Eco when away had lowered the target or switched the heater off |
| energy_wh | estimated energy that minute (heaters only) |
| outdoor, outdoor_humidity | °C and % outside |
| desk, desk_humidity | the desk thermometer (Office only) |
| on | whether the heater was switched on |
| present | whether someone was at the Mac at any time in the minute |
| vent | the window vent (Office only) |
| room_humidity | the thermostat's humidity (Living room) |
| nest_sensor | 1 someone seen recently, 0 no one seen for a while (Living room) |
| phones_home | 1 someone home, 0 nobody, empty when not read (Living room) |
| fire | 1 during a fire in the fireplace (Living room) |

The Netatmo's own readings (CO₂, the living room's and bedroom's temperatures) aren't archived, because Netatmo keeps
their history.

**Other files** in `~/Library/Application Support/HeaterBar/`:

- `history.json` is the week of minutes behind the graph.
- `energy.json` keeps each heater's energy per day for good.

## Setup

The heaters need nothing: they are found on the local network. Everything else is optional, and its card or reading
only appears once it is set up. Keys stay in `~/.config`, never in this repository.

- **Nest thermostat**: a read-and-write No Longer Evil API key (`nle_…`) in `~/.config/nle/api_key`. The thermostat is
  read once a minute through No Longer Evil's hosted API.
- **Netatmo station**: `~/.config/netatmo/credentials.json` with `client_id`, `client_secret` and `refresh_token`,
  shared with `~/Projects/netatmo/netatmo.py`. Both write the new tokens back to it. The station is read every 10
  minutes.
- **Outdoor fallback**: without the Netatmo, or when its reading is over 30 minutes old, the outdoor values come from
  Open-Meteo's weather model, for the location in `~/.config/heaterbar/location.json`
  (`{"place", "latitude", "longitude"}`, kept out of the repo). Open-Meteo always supplies the weather symbol, and the
  header's help says which source is in use.
- **Who is home**: nothing to set up in HeaterBar, which depends on no other app. CommandBridge switches the living
  room's eco from PresenceBar's events (PresenceBar reads the family's iPhones from the TP-Link Archer router).
- **Desk thermometer**: flash the Xiaomi thermometer once with pvvx's firmware:
  1. Add it in Mi Home.
  2. Get its Mi Token and Bind Key with
     [Xiaomi-cloud-tokens-extractor](https://github.com/PiotrMachowski/Xiaomi-cloud-tokens-extractor).
  3. Flash it with [TelinkMiFlasher](https://pvvx.github.io/ATC_MiThermometer/TelinkMiFlasher.html) in Chrome. It
     then broadcasts in the open BTHome format, with no key and no Xiaomi account.

  HeaterBar remembers the first thermometer it hears.

## API (AppLink)

HeaterBar's public API, for the other apps on this Mac. It runs over AppLink (`Sources/AppLink.swift`), which uses
distributed notifications: no port, no server, nothing reachable from the network. The handlers are in
`Sources/HeaterAPI.swift`; the protocol is described in CommandBridge's README (`~/Projects/CommandBridge`). From a
shell, CommandBridge can call it: `CommandBridge get HeaterBar`.

HeaterBar asks no other app for anything: it answers requests and sends events. Actions switch real devices at once;
whether to confirm with a person first is the caller's choice.

### Reading: `get HeaterBar`

```json
{
  "api": 1,
  "heaters": [{"id": "…", "name": "Office", "model": "CX3120/01", "on": true, "target": 19,
               "room_temperature": 18.6, "humidity": 52, "heating": true, "mode": "autoPlus",
               "eco": false, "eco_held": false, "stale": false, "problem": null}],
  "target_range": [5, 37],
  "living_room": {"name": "Living room", "on": true, "target": 20, "room_temperature": 19.3, "humidity": 49,
                  "heating": false, "eco": false, "eco_held": false, "away_held": false,
                  "target_range": [9, 32], "co2": 650},
  "bedroom": {"name": "Chambre", "temperature": 17.4, "humidity": 68, "co2": 1392},
  "outdoor": {"temperature": 3.2, "humidity": 93}
}
```

- A value not known or too old is `null`. `room_temperature` and `humidity` of a heater come from the desk
  thermometer when it is near that heater.
- A heater's `eco`: in eco now (lowered or switched off), when leaving the Mac or by `set_eco`. `eco_held`: by
  `set_eco`, until `set_eco` off.
- `living_room` is the Nest thermostat. `eco`: the target is at the eco temperature for any reason (the leaf,
  `set_eco`, `set_power` off, or Nest's Auto-Away). `eco_held`: by `set_eco`, until `set_eco` off. `away_held`: by
  `set_power` off, until `set_power` on.
- `living_room.co2` is the Netatmo main module's.

### Actions: `do HeaterBar <action> {args}`

| Action | Args | What it does |
|---|---|---|
| `set_power` | `{"heater": "Office", "on": true}` | Switches a heater on or off; the target is kept. |
| `set_target` | `{"heater": "Office", "target": 20}` | Sets the temperature to reach: 5–37° for a heater, 9–32° (halves allowed) for the Nest. |
| `set_eco` | `{"heater": "Office", "on": true, "by": "CommandBridge"}` | Eco on until eco off. A Philips heater does its leaf menu's eco choice (lower by 1° or 2°, or switch off), then is put back. The Nest goes to its eco temperature (15°), held across the schedule's steps, then back to its program. `by` names the caller in the event log. |

- `heater` is a name or an id. The Nest is `"Living room"`.
- `set_power` and `set_target` answer with the whole state once the heater or No Longer Evil has accepted the
  command, or fail saying it didn't. `set_eco` answers at once with the state plus `"done"`, what it did ("eco on
  until eco off", "eco on: lower the target by 1°", "eco already on", "no eco set for Bathroom: …", "the Nest is off:
  nothing to lower", …).
- The Nest's `set_power` doesn't switch the thermostat off:
  - `"on": false` is away: the eco temperature (15°), held across the schedule's steps. The house never gets
    cold.
  - `"on": true` switches heating on if needed and goes back to the program's temperature.
  - A target set by hand, on the thermostat or in the panel, also ends the away.
  - `set_eco` on takes over from it, so `set_eco` off brings the program back.

  The panel's own switch still switches the thermostat really off. A real off never ends by itself, because the
  schedule only changes the target.
- `set_eco` sent twice does nothing the second time. A target set by hand, or the leaf, ends a held eco; sending
  `set_eco` on again lowers it again, so a caller should send only changes (CommandBridge does).

### Events

Sent to whoever listens (`AppLink.onEvent(from: "HeaterBar")`), only on a change, never at launch.

| Event | Body | When |
|---|---|---|
| `heating` | `{"heater": "Living room", "heating": true, "room_temperature": 18.6, "target": 19}` | The Nest's boiler started (`true`) or stopped heating (read once a minute). |
| `power` | `{"heater": "Bathroom", "on": true, "by": "heater", "reason": null, "room_temperature": 18}` | A Philips heater reported switching on or off. |
| `air` | `{"room": "living room", "co2": 1530, "high": true}` | A Netatmo CO2 reached 1500 ppm (`high`: true) or fell back under 1000 (false). `room`: `"living room"` or `"bedroom"`. |
| `fire` | `{"fire": true, "room_temperature": 21.3}` | A wood fire noticed lit (true) or out (false). |
| `frost` | `{"frost": true, "temperature": -0.4}` | Outside reached 0° (true) or climbed back to 1° (false). |

`power`'s `by` says who switched the heater, as far as HeaterBar can tell:
- `"heater"`: its button or the Philips app (HeaterBar can't tell which);
- `"timer"`: its timer ran out;
- `"HeaterBar"`: a command from here, with `reason` (`"you"` in the panel, `"AppLink"`, `"auto-off: …"`, Eco when
  away, …).

Switches by `"heater"` or `"timer"` also go in the event log, e.g. `switched on at the heater or in the Philips app`.

CommandBridge uses these for "Alexa, température…" and "Alexa, chauffage…" (done at once, no confirmation). All the
voice handling is in CommandBridge.

## Technical notes

### Philips local protocol

- The heaters use CoAP on UDP 5683, encrypted as in the open-source `aioairctrl`.
- Each heater is always reached from the same local port and subscription token. Restarts therefore replace the old
  subscription instead of piling up new ones.
- The CX5120 publishes its status only after a real change. To make it report at launch, or when it is back after
  being unreachable, HeaterBar sets its timer to 30 minutes and straight back to none (two beeps). Its first
  reading can take 10–15 seconds.
- The ask always ends with no timer, because a timer set on a heater that is off switches it on when it runs out.
  On 2026-11-30, the Bathroom heater's auto-off switched it off while it was unreachable. On its return, the ask
  put back its 1-hour timer, and the heater came on by itself an hour later. A heater that turns out to be on gets
  its auto-off timer again once it reports.
- A command the heater accepted but then reported otherwise 12 seconds later is sent again.
- `logs/2026-10-28-office-raw-status.log` is the raw capture from the day the codes were mapped.

Event log columns and status codes:

| Column | Code | Values |
|---|---|---|
| power | D03102 | 1 on, 0 off |
| selected_mode | D0310C | 0 Auto+ or Auto (told apart by D03180, set in Air+: 1 Auto+, 0 Auto), 65 High, 67 Medium, 66 Low, −127 Fan (−16 when off) |
| running_mode | D0313F | what actually runs: 65/66/67 heating, −16 Auto+ idle, 0 fan |
| level | D0310D | 1–3 heating power, 4 fan, 0 idle (always 1 on the CX5120: its running mode tells High from Low) |
| function | D0310A | 3 heater, 1 fan only |
| target | D0310E | °C |
| room | D03224 | °C × 10 in the status |
| oscillation | D0320F | 0 off; on is 45 on the CX3120, 17920 on the CX5120 (switched on with 17222) |
| timer_step | D03110 | 0 off, 1 = 30 min, n = n − 1 hours. The CX3120 reports the minutes left (D03211); the CX5120 only the setting, so HeaterBar counts from when it saw it set |
| estimated_watts | | from the level at Philips' rated power. CX3120: Low 800, Medium 1,200, High 2,000 W, fan 2 W (until 2026-10-28 10:4x: 900 / 1,100 / 1,900). CX5120: Low 1,200, High 2,000 W, fan 8 W (until 2026-10-28 19:1x: the CX3120 figures). +3 W oscillating |
| outdoor | | °C outside: the Netatmo outdoor module since 2026-11-26 12:0x, Open-Meteo before then and as the fallback (added 2026-10-28 10:1x) |
| away | | 1 while nobody is at the Mac |
| desk, desk_humidity | | the desk thermometer, Office lines only (added 2026-10-30 20:4x) |
| event | | on lines of their own, e.g. `command D03102=1 (eco: you are back): accepted`; `…, check` when re-sent after a mismatched report; `check: no report since …; not sent again` when a CX5120 stayed silent; `unreachable: no answer to ping`, `reachable again`, `fault code N` / `fault cleared` (D03240, 0 when all is well; Philips doesn't document the codes) |

An event is always one line: line breaks in its text become spaces. In the spreadsheet copy, an event that contains a
";" is quoted.

### Nest (No Longer Evil)

- The status has buckets: `shared.`, `device.`, `schedule.`, `structure.`, `user.`.
- The server sometimes rebuilds the shared bucket from the thermostat's last partial update, and the thermostat
  resends a field only when it changes. HeaterBar therefore keeps the last value of each field. When the target is
  missing, it falls back to the program's temperature.
- Auto-Away state:
  - `auto_away` in the shared bucket is the motion sensor: 0 means someone seen, above 0 means no one seen. It is
    read-only, and set even with Auto-Away off, when the thermostat ignores it. For example, on 2026-11-27 it was 1
    with a target of 20° and eco on "schedule".
  - Auto-Away counts as on when `auto_away_enable` in the device bucket is true and `auto_away_learning` is `ready`.
  - When `auto_away` is missing from a reply, the person icon is hidden.
- Away isn't used, because none of these reaches this Gen 2:
  - the hosted API's "away" only arms the thermostat's motion-based Eco;
  - the No Longer Evil app's away writes `away` in the device bucket, and on 2026-11-26 it never reached the
    thermostat;
  - the API's /away writes the user bucket;
  - the structure bucket has no away flag on this server.

  Eco from another app (`set_eco`) sets the eco temperature as the target instead.
- The thermostat is wired for heating only (W1, C, Rh), with no hot water control.
