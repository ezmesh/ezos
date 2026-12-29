# Install ezOS

You install ezOS from a computer, over USB, with the web console. It
takes about five minutes. This page also covers installing from a
downloaded image, updating, preparing an SD card and going back to
another firmware.

## What you need

- A LilyGo T-Deck Plus. ezOS is tested on no other device.
- A USB-C cable that carries data. Many charging cables do not.
- A desktop computer with Chrome, Edge, Brave or Opera. The console
  uses Web Serial, which Firefox and Safari do not have.

Installing replaces the firmware on the device, including its saved
settings and identity. If the device runs another firmware that you
want to keep data from, save that data first.

## Install with the web console

1. Open [ezme.sh/console](https://ezme.sh/console/) and connect the
   T-Deck to the computer with the USB cable. Turn the T-Deck on.
2. Pick a release. `rolling-main` is the latest stable build;
   `rolling-test` is the preview channel, with newer and less tested
   changes.
3. Under **Image**, keep **Full image** for a first install. Keep
   **Pre-seed first-boot settings** checked.
4. Fill in the settings you want to set now: node name, region and
   radio preset, Wi-Fi network, timezone, theme. All of them are
   optional, and each one you fill in is a wizard screen you skip on
   the device. Pick the region your local mesh uses. The wrong
   frequency band can be illegal in your country.
5. Select **Connect and flash**, choose the T-Deck's serial port in
   the browser's dialog and wait. Do not unplug the cable until the
   console says the flash completed.
6. Unplug the T-Deck and plug it in again, or turn it off and on.

The device starts on the desktop if you filled in the settings, or
in the first-boot wizard if you did not. See
[First boot](first-boot.md).

The console runs in your browser. The settings you type are written
to the device over USB and are not sent anywhere else.

### If the browser cannot connect

- Check that the cable carries data: the computer should list a new
  serial port when you plug the T-Deck in.
- Close every other program that has the serial port open, such as a
  serial monitor or another flasher tab.
- Put the T-Deck in download mode: turn it off, hold the trackball
  pressed, turn it on, then release the trackball. The screen stays
  dark. Select **Connect and flash** again. After flashing, turn the
  device off and on.

## Install from a downloaded image

Without a Chromium browser, download `firmware-full.bin` from the
[latest release](https://github.com/ezmesh/ezos/releases/latest) and
write it to address 0 with any ESP32 flasher. With esptool:

```sh
esptool --chip esp32s3 write-flash 0x0 firmware-full.bin
```

The [MeshCore Web Flasher](https://flasher.meshcore.co/) also accepts
the file as a custom firmware. Installed this way, ezOS knows none of
your settings and starts with the first-boot wizard.

## Update an installed ezOS

On the device: connect to Wi-Fi, then open Menu > Settings >
Firmware. The device downloads the update, checks its signature and
restarts. Your identity, contacts, messages and settings are kept.

With the console: pick the release and choose **App only** under
**Image**. That image leaves the settings on the device untouched.
**Full image** erases them, also without **Erase entire flash**.

## Prepare an SD card

ezOS reads cards with a FAT file system. A card it cannot read, such
as a new exFAT card, can be formatted on the device: open
Menu > Apps > Files, press Alt+M and choose **Format SD card**. The
item is only there while a card is inserted that cannot be read.
Formatting erases the card.

Map files go in a folder named `maps` at the top of the card. See
[Get maps onto the SD card](offline-maps.md).

## Go back to another firmware

ezOS changes nothing on the device that another firmware cannot
overwrite. Flash the other firmware with its own installer, for
example the MeshCore Web Flasher for MeshCore, and choose its full
image or its erase option. That removes ezOS and everything it
stored, including your ezOS identity. Contacts will see the device
as a new node afterwards.
