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
