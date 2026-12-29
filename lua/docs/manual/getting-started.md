# Getting started

ezOS boots straight to the desktop. It shows the time and date (the
top bar counts the nodes heard) and a dock of four shortcuts:
Messages, Contacts, Map, and Menu (the full app menu). A number on
the Messages tile counts unread direct messages.
Move between them with the trackball or left/right, press Enter to
open one, or press M (or Alt+M) for the menu. N opens the notification
list, S opens Search, Q opens quick settings and W switches to the next
wallpaper.

The right side of the desktop shows up to three notice cards when
something needs you, most important first:

- "N services failed" -- a part of the system did not start; opens
  the log viewer.
- "N unread from name" -- private messages you have not read; opens
  that conversation. With unread messages from several people it reads
  "N unread messages" and opens the newest.
- "N notifications" -- unread notifications; opens the list.
- "Battery NN%" -- the battery is low and the device saves power
  (frugal or survival tier, not while charging); opens Power settings.
- "Update ..." -- a newer firmware is published on your release
  channel; opens Firmware update. U on the desktop does the same.

Press Up from the dock to reach the cards, Up/Down to move between
them, Enter (or tap) to open one, and Down to go back to the dock.

Every screen draws with pixel fonts: Ark Pixel (TakWolf, SIL Open Font
License) for words, Cozette (MIT license) for numbers and status text,
and Spleen (BSD license) for the clock and Large text. To make the text
bigger, open Menu > Settings > Display and set Text size to Large or
Extra large. Pick the accent
colour (Mint, Sky, Iris, Orchid, Lime or Frost) under Display > Accent
colour. The license texts ship in the source tree
under `src/fonts/LICENSES/`.

## First boot

On first boot the device generates a fresh Ed25519 identity and joins
the public mesh channel automatically.

What happens next depends on **how the device was flashed**:

- **Flashed from the ezOS Console**
  (<https://ezme.sh/console/>): the console pre-seeds
  the values below into NVS before the firmware ever boots, so the
  device skips the wizard entirely and lands on the desktop. To
  re-run the wizard anyway, open `Menu > Settings > Repeat
  onboarding`.

- **Flashed from a bare image** (esptool, MeshCore Web Flasher, an
  OTA upgrade from an earlier ezOS, etc.): a short onboarding wizard
  walks through the must-set fields:

  1. **Welcome** -- a one-screen recap of what the device does.
  2. **Keyboard** -- numbers and most symbols are Alt + letter, the
     back-arrow key goes back, Alt+M opens a screen's actions. A
     field lets you try Alt+W, Alt+E, Alt+R.
  3. **Node name** -- how this device shows up on the mesh. Letters,
     digits, and basic punctuation; ASCII only (32 characters max).
  4. **Region** -- your country or region; the frequency it uses is
     shown after the name. All nodes in your mesh must use the same
     one.
  5. **Timezone** -- the wall-clock region the status-bar clock uses.
  6. **Theme** -- dark or light, plus an accent colour.
  7. **Power** -- Balanced (default), Battery saver or Performance.
     See `Settings > Power`.

  The step counter in the top bar counts all ten screens; the last
  three are marked Optional. TX queue spacing is not asked; change
  it in `Settings > Radio` if your mesh needs it.

  After the required steps the device is "onboarded" and every later boot lands
  straight on the desktop. Optional screens follow before the
  desktop appears, each with a Skip button:

  - **Wi-Fi** -- opens the network list. Once connected, the clock
    sets itself and the device checks for a firmware update.
  - **Phone app** -- switches Bluetooth on and shows the pairing code
    for the MeshCore phone app.
  - **Identity** -- your short ID and public key, to share with
    another node.

To re-run the wizard later in either case, open
`Menu > Settings > Repeat onboarding`.

If `!RF` shows in the status bar, the LoRa radio failed to initialize.
Check the wiring and reboot. Until that clears, mesh features are
unavailable.

## Status bar

The left of the top bar shows your node name (on the Desktop) or a
back arrow and the screen title. The right side shows, from left to
right, only what applies:

- A small square blinking: the device is busy (loading, saving).
- A small accent square and a number: mesh nodes heard. `128+`
  means the node list is full.
- Wi-Fi bars: connected to Wi-Fi.
- `lp` / `LP` in amber: battery saving (Frugal / Survival).
- `GPS`: grey while searching for satellites (normal indoors), in the
  accent colour once it has a position fix.
- Battery level, with `+` while charging.
- The current time.
- Three dots at the far right: the screen has an actions menu (Alt+M,
  or tap the dots).

## Powering off

Hold the power button for one second. The device resumes where you
left off when you turn it back on.
