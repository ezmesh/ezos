# First boot

On first boot ezOS creates an identity for the device (a key pair)
and joins the public channel. What you see next depends on how ezOS
was installed.

## Installed with the web console

The console at [ezme.sh/console](https://ezme.sh/console/) can write
your settings together with the firmware. In that case the device
starts on the desktop and skips the wizard.

## Installed any other way

A wizard asks for the settings the device cannot guess. Press Enter
to go to the next screen and Back (the back-arrow key) to return to
the previous one. The top bar counts the screens.

1. Welcome: what the device does.
2. Keyboard: numbers and most symbols are Alt + a letter, the
   back-arrow key goes back, Alt+M opens a screen's actions. A field
   lets you try it.
3. Node name: how other people see this device. Up to 32 characters,
   ASCII only.
4. Region: your country or region. The screen shows the frequency
   that goes with it. Every node in your mesh must use the same one,
   and the wrong band can be illegal where you live.
5. Timezone: for the clock in the top bar.
6. Theme: dark or light, and an accent colour.
7. Power: Balanced, Battery saver or Performance. See
   [Power](settings/power.md).

Three optional screens follow, each with a Skip button:

- Wi-Fi: pick a network. Once connected, the clock sets itself and
  the device checks for a firmware update.
- Phone app: turns Bluetooth on and shows the pairing code for the
  MeshCore phone app.
- Identity: your short ID and public key, to give to someone else.

After the wizard, every boot starts on the desktop. To run the wizard
again, open Menu > Settings > Repeat onboarding. Every answer can
also be changed in Settings.

## If the top bar shows !RF

The LoRa radio did not start. Nothing can be sent or received until
it does. Turn the device off and on again. If `!RF` stays, the radio
module has a hardware problem.

Next: [Find your way around](basics.md).
