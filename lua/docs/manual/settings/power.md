# Settings -- Power

## Profiles

The top of the page lists three profiles. Each one sets a group of
existing settings at once; nothing else changes, and DMs and radio
receive work the same in all three.

| Setting                      | Performance | Balanced | Battery saver |
|------------------------------|-------------|----------|---------------|
| Screen brightness (0-255)    | 230         | 140      | 90            |
| Screensaver after            | 10 min      | 2 min    | 1 min         |
| Auto-dim before screensaver  | off         | on       | on            |
| Screensaver brightness       | 50 %        | 30 %     | 20 %          |
| Screen off after screensaver | 15 min      | 2 min    | 1 min         |
| Animated wallpaper           | on, 12 fps  | on, 8 fps | off (4 fps if turned on) |
| Slow CPU when idle           | off         | on       | on            |
| Light sleep when idle        | off         | on       | on            |
| Keyboard light off after     | 30 s        | 10 s     | 5 s           |
| GPS power (when GPS is on)   | Always on   | On demand | On demand    |
| Wi-Fi off when idle           | never       | 15 min   | 5 min         |

The backlight is the largest consumer left (about 40 mA at
brightness 200), so the profiles differ most in brightness and in how
soon the screen dims and turns off. Performance keeps the CPU at full
speed and never light-sleeps, so it uses the most.

Picking a profile applies it at once. If you later change one of
these settings yourself, the page shows "Profile: Custom"; pick a
profile again to reset them. The battery tiers below still apply on
top of any profile. The onboarding wizard asks for a profile too
(Balanced by default).

A battery-aware policy that backs off non-essential radio, GPS, NTP,
and display activity as the battery drains. Three tiers with
hysteresis so the device doesn't flap at the boundary:

| Battery | Tier      | What changes                                                                          |
|---------|-----------|---------------------------------------------------------------------------------------|
| > 30 %  | Normal    | Default. Everything runs at full cadence.                                             |
| 10 - 30 % | Frugal  | Automatic adverts half as often (interval x2). GPS clock sync paused.                 |
| < 10 %  | Survival  | Automatic adverts a quarter as often (interval x4). GPS clock sync and NTP stopped. Non-DM custom packets suppressed. Display brightness clamped to <= 30 %. TX power dropped one notch. |

Hysteresis: Frugal leaves at >= 35 %, Survival leaves at >= 15 %.
Charging is treated as full battery -- the device snaps out of any
backed-off tier as soon as you plug it in.

DM traffic is never gated by Power. Someone in trouble might be on
4 % battery; their DMs go through.

## Power off

**Power off...** (also in the menu's Settings tab) really turns the
device off. After you confirm, it saves message history, the node
list and any GPS track being recorded, puts the radio, GPS and screen
to sleep and switches off the power to the keyboard, touch, LoRa,
GPS and audio. Only the main chip keeps a tiny standby current.

While it is off nothing is received: no DMs, no channel messages. A
paired home node keeps DMs in its mailbox until you collect them.

If you use the hardware power switch instead, the battery is cut at
once and nothing gets a chance to save. What a sudden cut can lose:

- DMs and their unread counts: the last 2 seconds.
- Saved channel history: the last 5 seconds.
- Contacts, the DM replay list, settings: nothing (saved at once).
- GPS track: nothing already recorded; the track is closed at the
  next boot.
- Node list: new nodes and renames from the last 10 seconds; for
  nodes already known, position and advert times from the last 10
  minutes.
- Log: the last second.

Use **Power off...** when you can.

To turn it back on, **hold the trackball click for about a second**.
A short press (for example in a pocket) is ignored and the device
stays off. Starting up is a normal boot of a few seconds.

**Auto power off** (Off, 2 %, 3 % or 5 %; off by default): without a
charger, a "Battery critical" toast appears at 2 % above the chosen
level. When the battery stays at or below the level for about a
minute, a 20 second countdown opens. Press any key to cancel it; it
then waits 5 minutes before asking again. Plugging in a charger also
cancels it. At zero the device saves the GPS track, messages and logs
and powers off the same way as above, instead of running flat and
browning out.

## Manual overrides

Two toggles let the user pin a tier:

- **Always Normal** -- pin the device to Normal regardless of
  battery. Useful when sat on a powered desk and Frugal kicking in
  at 30 % is more annoying than helpful.
- **Force Survival now** -- pin the device to Survival regardless of
  battery. Useful when "I need this to last another four hours."

The two are mutually exclusive: turning one on turns the other off.

## Slow CPU when idle

On by default. While nothing happens on screen, the processor runs at
80 MHz instead of 240 MHz. It switches back to full speed as soon as you
press a key, touch the screen, a message arrives, or something animates
(the Desktop wallpaper, the screensaver, games), and stays there for
half a second after. Radio, Wi-Fi and USB keep working at either speed.
Turn it off if something feels slower than it should.

## Wi-Fi off when idle

The same setting as Settings > Wi-Fi > Turn off when idle; Enter
cycles Never, 2, 5, 15, 30 and 60 min. Wi-Fi on keeps the processor
from light-sleeping, so after this long with nothing using the network
the radio is switched off (the saved network stays). It reconnects by
itself when an app or service needs the network.

## Light sleep when idle

On by default. Whenever nothing is happening, the processor sleeps
between tasks instead of waiting awake, also with the screen on: the
backlight keeps running while it sleeps, so the screen does not flicker.
It only sleeps while:

- USB is not connected to a computer (USB stops during sleep; a plain
  charger is fine),
- Wi-Fi is off,
- GPS is off, and no sound is playing or recording,
- the trackball is in interrupt mode (the default). In polling mode it
  only sleeps while the screen is off.

Incoming messages, a touch and the trackball wake it at once. The
keyboard cannot wake it by itself: keys are checked every 20 ms (50 ms
while the screen is off), which you should not notice while typing.
Turn this off if input ever feels sluggish.

## Surfacing

- The status bar gains a small "lp" tag in Frugal and "LP" in
  Survival, just left of the battery glyph.
- The first entry into Frugal or Survival posts a one-shot
  notification so the user isn't surprised by missed traffic.

## What is NOT changed

- DM TXT_MSG traffic flows at full cadence in every tier.
- The battery tiers do not touch Wi-Fi; only the profiles' "Wi-Fi off
  when idle" does.
- The screensaver / idle ladder is unaffected by the tier; pick a
  short `ss_timeout` in Settings > Display if you want it tighter.

## Limitations

- Threshold customization (override which percentage enters which
  tier) is not yet exposed in the UI. Defaults are baked in.
- NTP frugal-mode interval is the default lwIP SNTP cadence; the
  service can stop NTP but cannot reach into lwIP to slow it down.
  Survival still stops NTP cleanly.

## Battery log

Settings > Power > Battery log records how the battery drains, so
runs on different firmware builds can be compared.

- **Log battery every minute** starts a new file in `/sd/batlog/`
  and keeps logging after a reboot until you turn it off. Each file
  is named `<start time>-<build>.csv` (`n<number>-<build>.csv` when
  the clock is not set yet).
- **Label** is written into the header of the file, e.g. `B desk
  screen on`. Changing it while logging starts a new file.
- Pick a log to see its graph: battery % in the accent colour
  (0-100 on the left), voltage in amber (3.0-4.4 V on the right),
  against hours since you unplugged USB: the part of the log
  recorded while a computer was connected is skipped, so a run can
  sit on USB before the test starts. Enter shows the whole log;
  "still on USB" means it has not been unplugged yet. Left/Right
  switch logs.

Each row holds the time, uptime, battery %, battery millivolts, the
charging guess, the screen idle stage (0 on, 1 dim, 2 screensaver,
3 off), the CPU clock and whether a USB host is connected. Every row is written and closed on its
own, so when the battery runs flat at most the last minute is lost.
The logger uses a plain timer and does not keep the screen or CPU
awake.

To compare runs on a computer, copy the files off the card (or pull
them over USB) and run:

    python tools/battery/plot_batlog.py --pull /dev/ttyACM0 -o runs.png
    python tools/battery/plot_batlog.py a.csv b.csv -o runs.png

It draws all runs on one chart, each starting at its unplug moment,
and prints hours logged, hours to 0 %, and the drain in %/h and mV/h
for each run. Add `--include-usb` to keep the time on USB.
