# Troubleshooting

Find the line that matches what you see. Each entry gives the cause and
what to do. Pages named here are in the Help list under that title.

## Radio and messages

**The status bar shows `!RF`.** The LoRa radio did not start. Restart
the device. If `!RF` stays, the radio module or its connection is
faulty, and no setting fixes that.

**No nodes appear.** Nobody nearby uses the same radio settings, or
nobody announced themselves yet.

- In Menu > Settings > Radio, check that the preset matches the one
  the people around you use.
- Select **Send advert now** there and ask the other person to do the
  same. Automatic adverts are off by default.
- Go outside or to a window. Walls cost a lot of range.

**A message stays on "no ack".** No confirmation arrived within about
a minute. The message may still have arrived. A late confirmation
changes the word to "delivered".

**A message shows "not delivered".** Every try failed. Move to the
message, press Enter and select **Retry Send**. If it keeps failing,
the contact is out of range or switched off. Signal test, described
in [Diagnostics](diagnostics.md), measures the link to one contact.

## GPS and maps

**No GPS fix.** The receiver needs open sky. Indoors it often finds
nothing. The first fix after a long time off can take minutes. In Menu
> Settings > GPS, check that GPS is not set to Off. The status bar shows
GPS in amber while it searches.

**The SD card is not read.** Take the card out and put it back in. A
blank or exFAT card does not work until the T-Deck formats it: open
Files, go to `/sd/`, press Alt+M and select **Format SD card**. This
erases the card.

**"No .tdmap archives found."** The Map found no map file. Map files
go in the folder `maps` on the SD card. See
[Get maps onto the SD card](offline-maps.md).

## Firmware update

**"Wi-Fi not connected."** The update needs Wi-Fi. Connect in Menu >
Settings > Wi-Fi first.

**"OTA signing not configured on this device."** This firmware was
built without the release key, for example a build you compiled
yourself. It cannot check official updates. Install an official build
over USB with the web installer at
[ezme.sh/console](https://ezme.sh/console/).

**"Signature mismatch -- update refused." or "Manifest fetch
failed".** The download was incomplete or was changed on the way. The
device keeps the current firmware. Try again on another network.

**The device misbehaves after an update.** Select Menu > Settings >
Rollback firmware. The device restarts into the build it ran before.

## Keys, touch and locks

**Keys and touch do nothing, and a bar says "Locked".** Key lock is
on. Press Shift+Alt+U.

**I forgot the screen lock PIN.** There is no reset on the device, and
the USB tool is refused while the screen is locked. The way back is to
install the firmware again with the web installer and erase the device.
That removes your identity, contacts and settings.

**I forgot the identity passphrase.** It cannot be recovered. Erase the
device as above and start with a new identity. Your contacts see you as
a new node.

**The device is unusable after I changed a setting** (touch off,
trackball off, a key mapped away). Connect it to a computer over USB
and clear the setting with the remote tool, for example:

```
python tools/remote/ez_remote.py /dev/ttyACM0 -e "ez.storage.remove_pref('touch_off')"
```

Then restart. See "Recovery over USB" in
[Accessibility and broken inputs](accessibility.md).

## Home node

**"No answer. Check the node is on and in range."** The home node did
not answer within 30 seconds.

- Check that the node has power.
- At home, check that the T-Deck is on the same Wi-Fi as the node.
- Away from home, requests go over the mesh. That needs a radio path
  to the node and takes longer. Try again.
- If the node switched its Wi-Fi off to save power, it answers over
  the mesh only. See
  [Run a home node on battery or a powerbank](home-node/power.md).

**"No home node answered" when you search.** See "If it does not
work" in [Set up and pair a home node](home-node/setup.md).

## Battery

**The battery drains fast.** Check these in order:

- Menu > Settings > Power: choose the **Battery saver** profile.
- The same screen: **Repeater** on "always" keeps the radio sending.
  Set it to "off" or "charging".
- Menu > Settings > GPS: "Always on" costs more than "On demand".
- Screen brightness in Menu > Settings > Display.

If none of these explains it, [Diagnostics](diagnostics.md) lists tools
that show what the radio is doing.
