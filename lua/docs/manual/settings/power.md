# Power

Menu > Settings > Power has two things that save battery. A profile
is your choice of brightness and sleep timings. A battery tier is
what the device does by itself when the battery runs low. The tiers
work on top of whichever profile you picked.

Direct messages and radio receive work the same in every profile
and every tier.

## Pick a profile

Select one of the three rows at the top. It applies at once.

Performance. Shortest battery life.

- Screen 90 %, screensaver after 10 min at 50 %, no auto-dim, screen
  off 15 min later.
- Wallpaper animated at 12 frames per second.
- Processor always at full speed and never asleep.
- Key light off after 30 s. GPS always on. Wi-Fi never off.

Balanced, the default.

- Screen 55 %, screensaver after 2 min at 30 %, auto-dim, screen off
  2 min later.
- Wallpaper animated at 8 frames per second.
- Slow CPU and light sleep when idle.
- Key light off after 10 s. GPS on demand. Wi-Fi off after 15 min
  idle.

Battery saver. Longest battery life.

- Screen 35 %, screensaver after 1 min at 20 %, auto-dim, screen off
  1 min later.
- Wallpaper not animated.
- Slow CPU and light sleep when idle.
- Key light off after 5 s. GPS on demand. Wi-Fi off after 5 min
  idle.

The backlight uses the most power, so the profiles differ most in
brightness and in how soon the screen dims and turns off.

A profile only sets these settings. If you change one of them
later, the heading reads Profile: Custom. Pick a profile again to
put them all back. The first-boot wizard asks for a profile too.

## Battery tiers

The device moves between three tiers by battery level. The line
Current tier shows where it is, and the status bar shows lp or LP
left of the battery.

Normal, above 30 %. Nothing is reduced.

Frugal, from 30 % down. Shown as "Low power" and lp.

- Automatic adverts go out half as often (interval x2).
- The GPS no longer sets the clock.
- The GPS receiver sleeps 10 s after use, and the background update
  check runs every 8 hours.

Survival, from 10 % down. Shown as "Survival" and LP.

- Automatic adverts go out a quarter as often (interval x4).
- The GPS no longer sets the clock, and internet time stops.
- Transmit power drops from 22 to 17 dBm.
- The screen is capped at about 30 % brightness.
- Signal tests and other extras that send their own packets are
  held back. Direct messages and channel messages still go out.
- Only SOS and things you start yourself wake the GPS.
- No background update check.

The device leaves Frugal at 35 % and Survival at 15 %, so it does
not flip back and forth at the edge. On a charger it returns to
Normal within about a minute.

A notification tells you when the device enters Frugal or Survival.
The tiers do not touch Wi-Fi or the screensaver timings.

The percentages cannot be changed. Two switches override them, and
turning one on turns the other off:

- Always Normal keeps the device in Normal at any battery level,
  for example on a powered desk.
- Force Survival now keeps it in Survival, to make the battery last
  a few more hours.

## Idle savers

- Slow CPU when idle: on by default. While nothing happens on
  screen the processor runs at a third of its speed. It is back at
  full speed on a key, a touch, a message or an animation. Turn it
  off if something feels slower than it should.
- Wi-Fi off when idle: the same setting as on the [Wi-Fi](wifi.md)
  page. Select to cycle Never, 2, 5, 15, 30 and 60 min.
- Light sleep when idle: on by default. The processor sleeps
  between tasks, also with the screen on. It does not sleep while
  USB is connected to a computer (a charger is fine), while Wi-Fi
  or GPS is on, or while sound plays or records. Messages, a touch
  and the trackball wake it at once. Turn it off if input feels
  slow.

## Other rows on this screen

- Power off... and Auto power off: see [Power off](power-off.md).
- Repeater: lets this device repeat packets for others, see
  [Repeater](../repeater.md).
- Battery log...: records the battery level every minute on the SD
  card, for comparing firmware builds. The guide is on the website:
  ezme.sh/manual/battery-log.html
