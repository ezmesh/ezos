# Update firmware

Menu > Settings > Firmware downloads a new ezOS build over Wi-Fi and
installs it. Your settings, contacts and messages are kept. The
previous firmware stays on the device, so you can go back to it.

Before you start: connect to Wi-Fi, and charge the device or plug it
in. Without a connection the screen shows "Wi-Fi not connected."

## Install an update

1. Open Menu > Settings > Firmware. The screen shows the build you
   run under Current build and the newest one under Latest.
2. Read the What's new list. What's changed opens the full list.
   "Up to date." means there is nothing to install.
3. Select Install update. Open apps are closed to free memory. The
   screen shows the bytes written so far. Back (the back-arrow key)
   does nothing until the download ends.
4. When the screen shows "Reboot to apply", select Reboot now. The
   device starts the new firmware. If the new firmware crashes
   before the Desktop appears, the device returns to the previous
   one by itself.

If the connection drops, the download waits and continues where it
stopped ("Connection lost, retrying"). After 6 attempts it gives up
with "Update failed" and keeps the current firmware.

## Choose a release channel

The dropdown under Release channel picks which builds you follow.

- main, the default: the regular release.
- test: builds with newer features that have had less testing.

## Let the device check for updates

Check in background is on by default. The device looks for a newer
build about a minute after boot and then every 4 hours, when Wi-Fi
is connected or was switched off by the idle timer. It downloads a
few kilobytes and installs nothing. In the Frugal battery tier it
checks every 8 hours, in Survival not at all.

When a newer build exists, the Desktop shows an Update card. Press U
on the Desktop or select the card to open this screen.

## When the update asks about the bootloader

Some updates come with a new bootloader or partition table, the
parts of the flash that start the device and divide it up. The
install then stops after the download and asks what to do. Nothing
is downloaded again, whichever you pick.

- Keep bootloader (safe) installs the new firmware and leaves the
  bootloader alone. This cannot break the device. It is not offered
  when the partition table changes.
- Write anyway (at own risk) also replaces the bootloader or the
  partition table. If power is lost during this step, the device
  does not start until you flash it again over USB. Keep it charged
  and plugged in.
- Cancel update keeps the current firmware.

Some partition changes cannot be installed over the air at all. The
screen then says so and offers only Cancel update. Use the web
flasher at [ezme.sh/console](https://ezme.sh/console/) over USB.

## Install an older build

When the published build is older than yours, the screen warns
about it and the button reads Install (downgrade). It asks once more
before it starts.

## Go back to the previous firmware

If an update leaves the device hard to use, select Menu > Settings >
Rollback firmware, then Rollback and reboot. The device marks the
running firmware as bad and starts the one it ran before.

"Rollback failed" means there is no other valid firmware on the
device. Flash it over USB with the web flasher instead.

## If the update is refused

- "OTA signing not configured on this device." The firmware was
  built without the key that releases are signed with, for example
  a build you compiled yourself. Flash a release with the web
  flasher once.
- "Signature mismatch -- update refused." or "Signature fetch
  failed -- update refused." The download did not match the ezOS
  signature. Nothing is installed. Try again later.
- "Manifest fetch failed" with a number. The release server could
  not be reached. Check the Wi-Fi connection.
