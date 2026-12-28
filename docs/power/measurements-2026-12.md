# Power measurements, December 2026

Raw data for the release write-up of the power work (issues #308, #309,
#312, #327, PRs #311, #313, #315, #316, #317, #319, #321, #328, #329, #330).

## Method

- Device: LilyGo T-Deck Plus "Node-F7A575". Every build was measured on
  this one device, so device differences don't affect the comparison.
- Wall charger -> USB current meter -> T-Deck. No PC, so the firmware
  does not see a USB host (a USB host blocks light sleep on C and later).
  Battery full, readings taken once stable.
- Brightness 200, `ss_timeout` = 180 s, `disp_off_delay` = 1 min, so one
  idle cycle covers: Desktop with the animated contour wallpaper (0-3 min),
  screensaver / mesh radar (3-4 min), panel off (after 4 min). WiFi off
  (credentials not set). One key press starts the cycle.
- Readings in mA, as the meter showed them (ranges = the value moved).

## Builds

| Build | Commit | What it contains |
|---|---|---|
| A | `09baaa8` (branch `bench/power-a`) | Before all power work (test before #311) plus the battery logger |
| B | `9c521c7` | Loop pacing and event-driven main loop (#311, #313), 80 MHz idle clock (#315), screen-off light sleep, off by default (#316) |
| C | `af99d59` | B plus ESP-IDF built from source (#319), esp_pm clock scaling (#321), light sleep with the screen on, default on (#329) |
| C + GPS on demand | `715ae29` | C plus GPS receiver in u-blox backup mode when nothing needs it (#328) |
| D | `ff40879` | C + GPS on demand plus the panel-off loop fix (#330), ST7789 sleep at panel off (#334) and fewer idle wakes, keyboard light timeout, fewer GPS NMEA sentences, mic codec power-down (#342). WiFi off for the run (WiFi blocks light sleep). |

## Results (2026-12-21)

| Situation | A | B | C, GPS on | C, GPS off (software only) | C + GPS on demand | D |
|---|---|---|---|---|---|---|
| Desktop | 149-151 | 136-138 | 132-134 | 120 | 83 | 83-85 (46 at the dim step) |
| Screensaver | 130-132 | 111-120 | 107-117 | 85-100 | 50-70 (rises during animations) | 50-66 |
| Panel off | 122-124 | ~111-120 | 116 | 116 | 73 (steady) | 27 |

"GPS off (software only)" means the GPS preference was off: the software
ignores the receiver, which allows light sleep, but the receiver itself
still had power. "GPS on demand" powers the receiver down (UBX-RXM-PMREQ
backup) until something needs a position.

No visible backlight flicker with light sleep and the screen on (C).

## Takeaways

- A to C + GPS on demand: Desktop -45 %, screensaver about -50 %, panel
  off -40 %.
- The GPS receiver was the largest single consumer (roughly 35-40 mA).
- Panel off was not the lowest state in any of these builds. Cause: at
  idle stage 3 the screensaver's frame timer never advanced, so the main
  loop spun (477 passes/s, CPU 78 % busy, 0 % light sleep). Fixed in #330
  (34 passes/s, 11 % busy, 48 % light sleep, measured with loop counters
  on Node-6C9859). With that fix plus ST7789 sleep (#334) and fewer idle
  wakes (#342), panel off is now the lowest state: 27 mA (build D).
- A to D: Desktop -44 %, screensaver about -55 %, panel off -78 %
  (123 -> 27 mA).
- WiFi on blocks light sleep completely, so WiFi was off for run D.

## Pending

- Battery runtime: rough estimate only (2000 mAh / 27 mA ~ 74 h with the
  panel off on D, vs ~16 h on A). A full discharge run with the battery logger
  (`services/battery_log`) would confirm it.
- Home node (Heltec V3, #312: 80 MHz, event wait, OLED timeout): not
  measured yet.

## Internal-counter profile (2026-12-27)

No meter for this round: both T-Decks were on USB, so current could not be
read. The numbers below are `ez.bench.loop_stats()` counters, taken by the
device itself over a 40 s window (22 s for the dim step) with
`ez.bench.light_sleep_ignore_usb()` so light sleep ran as it does on
battery. Node-6C9859, WiFi off, GPS powered down, brightness 140,
`ss_timeout` 120 s, trackball in interrupt mode. "Before" is test at
`b26d22e`, "after" the same commit plus the changes in the PR that added
this section.

The "S3 mA" column is an estimate, not a measurement: share of time per
state times the ESP32-S3 datasheet current for that state (one core busy
at 240 MHz 66 mA, at 80 MHz 28 mA, awake but idle 25 mA, light sleep
0.24 mA). It covers the processor only, not the backlight, LoRa receiver,
keyboard controller or touch controller. It agrees with the meter table
above where the two can be compared: Desktop minus Desktop-at-dim was
38 mA on the meter, the estimate gives 29 mA for the processor and the
rest is the backlight step.

| State | | Lua passes/s | CPU busy % | Asleep % | S3 mA (est.) |
|---|---|---|---|---|---|
| Desktop, animated wallpaper | before | 24.5 | 51 | 38 | 36-37 |
| | after | 16.5 | 50 | 41 | 35 |
| Desktop, static wallpaper (`wall_anim` 0) | after | 5.0 | 12 | 82 | 5 |
| Static screen (Messages list) | before | 22.3 | 20-21 | 70-72 | 8-10 |
| | after | 4.6 | 13 | 80 | 5.6 |
| Dim step (Desktop, 30 s before the screensaver) | before | 30 | 19-20 | 69-70 | 10 |
| | after | 4.5 | 12 | 80 | 5.7 |
| Panel off | before | 12.4-13 | 9-11 | 86-88 | 3.5-4.1 |
| | after | 4.6 | 5.2 | 92.7 | 2.2 |
| Panel off, trackball polling mode (`kb_tb_intr` 0) | before | - | 9 | 0 | ~25 |
| | after | 5.0 | 6.7 | 91 | 2.7 |

The screensaver is left out: its frame rate follows mesh traffic (2 fps
idle, 15 fps while a packet animates), and the runs saw 79 to 363 frames
in 40 s, so before and after are not comparable.

What the time went to before (share of the 40 s window, Messages list):
Lua main loop 7.2 %, touch poll 3.7 %, keyboard scan task 3.7 %, timers
and bus 2.2 %, arming the wake pins 2.2 %, the rest about 1.7 %; roughly
7 % more is light-sleep entry and exit (77 sleeps a second, about 0.9 ms
each). After: Lua 1.4 %, everything else unchanged.

Findings behind the changes:

- One `ez.storage.get_pref` took 2.8 ms at 80 MHz (three NVS lookups).
  The idle ladder read four prefs a second and the repeater policy read
  one on every mesh poll (20 a second with the panel on).
- The mesh was polled every 50 ms unless the panel was off, which ran the
  whole Lua main loop 20 times a second on a screen that showed nothing
  new.
- The Desktop's wallpaper timer kept firing 8 times a second while the
  device was dimmed, on the screensaver or with the panel off.
- Trackball polling mode (1 ms timer) entered light sleep 24 000 times a
  second and stayed asleep 0 % of the time.

The animated wallpaper is the largest processor cost with the screen on:
about 30 mA (estimate) between the animated and the static Desktop. A
frame takes 49 ms at 240 MHz: 22 ms of Lua drawing for the icons, labels
and status bar, 11 ms for the contour field and 15.5 ms for the SPI push.
