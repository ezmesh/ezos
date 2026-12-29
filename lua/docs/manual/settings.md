# Settings

Settings is the SETTINGS tab of the menu. Each row opens one screen,
and most screens have their own page in this manual. Changes apply at
once and are kept across restarts.

## Where each setting is

The rows are grouped under four labels.

CONNECTIONS:

- [Wi-Fi](settings/wifi.md)
- [Bluetooth](settings/bluetooth.md): the link to the MeshCore phone
  app.
- [Radio](settings/radio.md)
- [GPS](settings/gps.md)
- Home node: see [What a home node does](home-node/overview.md).
- Remote control: control the device from a computer over Wi-Fi.
  The guide is on the website: ezme.sh/manual/remote-control.html

DEVICE:

- [Display](settings/display.md)
- Sound, Time and Keyboard:
  [Sound, time and keyboard](settings/sound-time-keyboard.md)
- [Notification settings](settings/notifications.md)
- [Power](settings/power.md)
- [Accessibility](accessibility.md)
- [Map settings](settings/map.md): which pins the map shows.
- [Storage](settings/storage.md)

PRIVACY AND SECURITY:

- [Privacy](settings/privacy.md)
- [Screen lock](settings/lockscreen.md)
- [Identity passphrase](settings/security.md)

SYSTEM:

- Apps: see [Install apps](install-apps.md).
- Firmware and Rollback firmware:
  [Update firmware](settings/firmware.md)
- Developer mode: select the row to switch it on or off. On adds two
  menu tabs after SETTINGS: DIAG (diagnostic tools) and DEV (developer
  tools). It is off by default.
- What's new: the changelog of the firmware on the device.
- Repeat onboarding: runs the first-boot wizard again. Your identity,
  contacts and messages are kept.
- About: version, credits and licences.
- Power off: see [Power off](settings/power-off.md).

Menu > Tools > Search also finds a setting by name.

## Quick settings

Press Q on the Desktop, or Shift+Alt+Q on any other screen, for a
panel with the switches you change most:

- Wi-Fi. On reconnects to the saved network. Off disconnects and
  keeps the saved password. The switch is greyed out until you have
  saved a network in Menu > Settings > Wi-Fi.
- Bluetooth.
- Brightness, in steps of 5 %.
- Do Not Disturb. This is the manual switch. A quiet-hours schedule
  stays as you set it.
- GPS: Off, On demand or Always on.
- UI sounds.
- The battery level and the current battery tier (read only).
- Lock now. Shown only when a screen lock is set.

Alt+M in the panel lists the full settings screen behind each row.
Back (the back-arrow key) closes the panel.

## The three locks

Three different things are called a lock.

- [Key lock](input-lock.md) ignores keys and touch until you press
  Shift+Alt+U, so the device does nothing in a pocket.
- [Screen lock](settings/lockscreen.md) asks for a PIN or passphrase
  at every boot and after the screensaver, so nobody else can use
  the device.
- [Identity passphrase](settings/security.md) encrypts your identity
  key in storage and is asked for once at every boot, so the key
  cannot be copied over USB.
