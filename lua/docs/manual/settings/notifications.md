# Notification settings

Menu > Settings > Notification settings decides which events may
alert you and when the device stays quiet. The list of notifications
itself is described in [Notifications](../notifications.md).

## Do Not Disturb

Do Not Disturb stops pop-ups, sounds and screen wake until you turn
it off. Notifications still go to the list and unread counts still
go up, so nothing is lost. You can also switch it from quick
settings (Q on the Desktop) and with D in the Notifications list.

## Quiet hours

Quiet hours schedule does the same every day between two times.

1. Turn on Quiet hours schedule. It is off by default.
2. Set Start and End with Left/Right, in steps of 15 minutes. The
   default is 22:00 to 07:00. When End is earlier than Start, the
   quiet time runs past midnight.
3. Optional: turn on Allow channel mentions. A channel message that
   mentions you, or that contains one of your trigger words, then
   alerts you during quiet hours and during Do Not Disturb.

An incoming SOS alert always comes through. Clock alarms and timers
come through too, unless Respect DND is on in the Clock app.

Do Not Disturb and quiet hours are separate. Do Not Disturb also
silences the device outside quiet hours and stays on until you turn
it off.

Quiet hours need a clock. Until the clock is set after a start (by
GPS or internet time), quiet hours do not apply and notifications
come through. Do Not Disturb works without a clock.

## Mentions and trigger words

You are mentioned when a channel message contains `@[Your Name]`:
an `@` and your node name in square brackets. Upper and lower case
do not matter. Your name without the brackets does not count.

Trigger words are extra words that count as a mention of you. They
are for channels set to notify on Mentions only. For example, set
a "lost and found" channel to Mentions only and add the word dog.

1. Select Trigger words.
2. Type the words, separated by commas, and select Save.

A trigger word matches anywhere in a message, also inside a longer
word, and ignores case. The list is shared by all channels. An
empty list turns trigger words off.

## Sources

One switch per kind of notification, all on by default: Direct
messages, Channel messages, Reactions, File transfers, Event
reminders, Clock alarms and timers, Low battery, Power saving tier,
SD card, GPS, Firmware updates and Bluetooth.

Off hides that kind completely, also outside quiet hours. It does
not go to the list. System messages, such as the one after a crash,
cannot be turned off.

## Sounds

A notification that is not silenced plays a sound when Notification
sounds is on in Menu > Settings > Sound:

- a chime for a direct message,
- a warning tone for a channel message that mentions you,
- a short blip for any other channel message.

There is no sound when the source is off, when the channel's notify
mode filters the message out, during Do Not Disturb or quiet hours
(unless Allow channel mentions lets the message through), or while
that conversation is open on screen. The UI sounds switch does not
affect these sounds.
