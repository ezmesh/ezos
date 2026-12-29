# Power off

Power off turns the device off after saving everything. It is the
last row of the Settings tab and also under Menu > Settings > Power.

## Turn the device off

1. Select Power off, then confirm with Power off.
2. The device saves message history, the node list and a GPS track
   that is being recorded, shows "Powering off..." and goes dark.

While it is off nothing is received, neither direct messages nor
channel messages. A paired home node keeps direct messages in its
mailbox until you collect them.

During a firmware update the device answers "Power off postponed".
Wait until the update finishes.

## Turn it back on

Hold the trackball click for about a second. A shorter press, for
example in a pocket, is ignored. The device then starts as usual,
which takes a few seconds.

## What the hardware switch loses

The hardware power switch cuts the battery at once, and nothing gets
a chance to save. What a sudden cut can lose:

- Direct messages and unread counts: the last 2 seconds.
- Saved channel history: the last 5 seconds.
- Contacts and settings: nothing. They are saved at once.
- GPS track: nothing that was recorded. The track is closed at the
  next boot.
- Node list: new nodes and renames from the last 10 seconds. For
  known nodes, positions and advert times from the last 10 minutes.
- Log: the last second.

Use Power off when you can.

## Power off before the battery is empty

Auto power off, on the Power screen, turns the device off at a
battery level you pick: 2 %, 3 % or 5 %. It is off by default.

1. Without a charger, a "Battery critical" notification appears at
   2 % above that level.
2. When the battery stays at or below the level for about a minute,
   a 20 second countdown opens.
3. Press any key to cancel. The device then waits 5 minutes before
   it asks again. Plugging in a charger also cancels.
4. At zero the device saves everything and powers off as above.

Without this setting the device runs until the battery is flat,
which is the same as using the hardware switch.
