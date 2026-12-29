# GPS

Menu > Settings > GPS sets when the GPS receiver is powered, how it
sets the clock, and how densely a track is recorded. The receiver
uses a lot of battery while it runs, so the default keeps it asleep
until something needs a position.

## Choose when the GPS is on

The dropdown under Power has three choices.

- On demand (recommended), the default. The receiver sleeps until
  something needs a position and goes back to sleep 30 s after the
  last user is done.
- Always on. The receiver runs all the time.
- Off. No positions at all. The map hides your position. An active
  SOS still turns the receiver on.

These things wake the receiver in On demand: the map, navigation,
this screen, track recording, live location, the coverage walk, SOS,
"Share my location" in a chat (for up to 2 minutes) and the clock
sync.

While asleep the receiver keeps its satellite data, so the next fix
usually takes seconds. The status bar shows GPS in amber while the
receiver searches and in the accent colour once it has a fix. It
shows nothing while the receiver sleeps.

On a low battery the receiver sleeps sooner: after 10 s in the
Frugal tier and at once in Survival. In Survival only SOS and things
you start yourself wake it, also when the mode is Always on. See
[Power](power.md).

"Share my location" in a chat wakes a sleeping receiver and asks you
to try again. If there is still no fix on the next try, your home
point is sent instead, when you have set one.

## Set the clock from GPS

Clock sync has three modes.

- Never.
- At boot, the default: once after each start, for up to 5 minutes.
- Hourly: every hour, for up to 2 minutes.

The sync is skipped when internet time set the clock in the last
2 hours, and it only runs in the Normal battery tier. Sync clock now,
at the bottom of the screen, sets the clock from the current GPS
time.

## Record denser or lighter tracks

You start and stop a track on the map (Alt+M > Start recording
route). The track is saved on the SD card. The two values under
Track recording decide when a point is saved.

- Min interval: 1, 2, 5, 10 or 30 s between points. Default 5 s.
- Min distance: Off, 2, 5, 10 or 25 m from the last point. Default
  5 m.

A point is saved only when both are met. Smaller values make the
file grow faster. Larger values can cut corners on a winding path.

## Read the status

- Chip: the receiver model, once detected.
- Constellations: one switch per satellite system the chip lets you
  turn off. A change the chip refuses is reported on the screen.
- Status: whether the receiver is on and what uses it, the current
  fix, the satellites used and in view, and counters for the data
  coming from the receiver. Reset counters sets the counters to zero.

If Status shows no bytes arriving for more than a few seconds while
the receiver is on, the receiver is not talking to the device.
