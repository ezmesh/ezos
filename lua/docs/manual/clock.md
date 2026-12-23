# Clock

Open Tools -> Clock for Timers, Stopwatch and Alarms. Select a section,
then scroll down to its controls. Enter or a tap activates a row; Back
leaves the app. Timing continues while another screen is open or the
panel is off.

## Timers

Choose New timer and enter 1-86400 seconds (up to 24 hours). Up to eight
countdowns can run together. Each has a number and remaining time;
select a running timer to cancel it. Timers use elapsed time, so setting
the wall clock does not affect them. Timers do not survive a reboot.

## Stopwatch

Start/Pause controls elapsed time. Lap records the cumulative elapsed
time, up to 32 laps. Reset clears elapsed time and laps; if running, it
continues from zero. The stopwatch continues outside the app but resets
on reboot. Display precision is one second.

## Daily alarms

Choose New daily alarm and enter local time as HH:MM (24-hour format).
Up to eight alarms are saved across reboots. Select an alarm to toggle
it on or off; its Delete row asks for confirmation.

NTP is on by default and syncs the clock each time WiFi connects (turn it off under Settings -> Time -> NTP server).

The clock must be set (GPS, NTP or Settings -> Time). Alarms fire once
per local date during their chosen minute. They do not catch up on
minutes missed while powered off or after a forward clock correction.
A backwards clock correction will not repeat an already delivered date.
The device must remain powered on; alarms cannot wake powered-off hardware.
If alarm storage is full or fails, edits report an error; delivery waits
until its last-fired date can be saved to avoid duplicate reboot alerts.

## Alerts and Do Not Disturb

A finished timer or alarm plays a 1.5-second tone, wakes the panel and
adds a sticky notification. Open Communication -> Notifications to dismiss it.
The tone uses the current speaker volume, independently of UI sounds;
a muted speaker remains muted.

By default clock alerts bypass Do Not Disturb. Enable Respect DND in
Clock to suppress their tone, toast and panel wake during quiet hours.
The sticky notification is still saved in the notification list. This
choice applies to all timers and alarms and survives reboot.
