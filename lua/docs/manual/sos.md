# SOS

SOS sends your position to up to four contacts as direct messages,
and repeats until you stop it. It is not a connection to emergency
services. The messages need radio coverage like any other message,
and the screen reports them as queued, not as delivered.

## Set it up before you need it

1. Open Menu > Chat > SOS, or press Shift+Alt+S on any screen. The
   shortcut also works while the Key lock is on. It only opens the
   screen and never sends by itself.
2. Under "Send to (up to 4)", switch on the contacts to alert.
3. Optional: select Interval to change how often SOS repeats, from 1
   to 60 minutes. The default is 5.
4. Optional: select Message to change the text, up to 40 plain ASCII
   characters. The default is "Please help".

## Start and stop

1. Open the SOS screen and select Start SOS...
2. Confirm with Start SOS. The first message goes out at once, and
   the status bar shows SOS.
3. To end it, open the screen and select Stop SOS.

Back (the back-arrow key) leaves the screen and does not stop SOS.
Messages that are already queued cannot be recalled.

SOS survives a restart. About 30 seconds after the device starts
again it sends the next message, and an "SOS still active"
notification appears. SOS stops by itself 24 hours after it started.

## What is sent

Each message holds your coordinates, the age of the GPS fix in
seconds and your text, or "no position" when there is no fix. An old
fix is not your current position, so the receiver should check the
age.

While SOS is on, the GPS stays available even when you turned GPS
off in Settings or the battery is in the Survival tier (see
[Power](settings/power.md)). Your GPS setting is not changed.

## When you receive an SOS

An SOS from one of your contacts gives a notification that stays
until you dismiss it and that passes Do Not Disturb. Show on map
opens the position when the message has one. You need an offline map
that covers the place.

People with another MeshCore app receive the SOS as a normal text
message.
