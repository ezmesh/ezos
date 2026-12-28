# Settings

## Quick settings

Press Shift+Alt+Q on any screen, or Q on the Desktop, for a panel
with the switches you change most:

- Wi-Fi: on reconnects to the saved network, off disconnects but
  keeps the saved password. Greyed out until a network is saved in
  Settings > Wi-Fi.
- Bluetooth: the MeshCore phone app link.
- Brightness: Left/Right in 5 % steps.
- Do Not Disturb: the manual switch (quiet hours stay as set).
- GPS: Off, On demand or Always on.
- UI sounds.
- Battery percentage and power tier.
- Lock now: only shown when a lockscreen PIN or passphrase is set.

Alt+M in the panel lists the full settings screen for each row.
Back closes it.

Open Settings from the app menu: the SETTINGS tab of the Menu. Its
rows are grouped under four labels:

- CONNECTIONS: Wi-Fi, Bluetooth, Radio, GPS, Home node, Remote
  control.
- DEVICE: Display, Sound, Notification settings, Power, Time,
  Keyboard, Accessibility, Map settings, Storage.
- PRIVACY AND SECURITY: Privacy, Screen lock, Identity passphrase.
- SYSTEM: Apps, Firmware, Rollback firmware, Developer mode, What's
  new, Repeat onboarding, About and, last, Power off.

Developer mode (off by default) shows two extra menu tabs after
Settings: DIAG (Diagnostics: radio, Wi-Fi, touch and log tools) and
DEV (Dev OTA, widget kitchen sink, prefs editor). Select the row to
switch it on or off; the row shows On or Off and the tabs appear or
disappear at once.

Rollback firmware marks the running firmware bad and restarts into
the previous one. Use it if an update leaves the device unusable.

Each section persists its values under `ez.storage.set_pref`, so
changes survive reboots.

Three different things are called a lock:

- Key lock (Shift+Alt+L / Shift+Alt+U) ignores keys and touch until
  you unlock it. No code. See Key lock.
- Screen lock (Settings > Screen lock) asks for a PIN or passphrase
  before the screen comes back after the screensaver.
- Identity passphrase (Settings > Identity passphrase) encrypts your
  identity key. It is asked for once at boot.

## Display

- Accent: the row shows a dot in the current accent and its name.
  Enter opens the Accent screen: Left/Right walks the six presets
  (Mint, Sky, Iris, Orchid, Lime, Frost) and repaints the screen as a
  live preview, Enter applies, Back leaves without changing it.
  "Custom colour" opens a colour picker; "Use as accent" saves any
  colour, and the device derives the matching deep shade and ink.
  The accent is used for focus, buttons, toggles, counters and the
  wallpaper lines, independent from the theme.
- Text size: Enter cycles Normal / Large / Extra large (also under
  Accessibility). Bigger pixel fonts and taller rows on every screen
  except games, the map and the terminal, so long lists scroll sooner.
- Animated wallpaper: moving contour lines behind the Desktop. The
  lines stop moving after 25 s without input, which saves battery, and
  start again with the next key press, trackball step or touch.
- Wallpaper style: Enter cycles the look of the animated wallpaper.
  Lines (the default) draws thin contour lines with every fourth one
  brighter. Terraces fills the bands between lines with alternating
  accent shades, like a relief map. Ripple is Lines with the bright
  line moving from band to band, so a bright wave travels across the
  field. Dither draws the lines as a coarse 4x4 halftone pattern. All
  styles use the accent colour; the boot splash always uses Lines.
- Scroll momentum (under Touch): on by default. After a quick swipe a
  list keeps gliding and slows to a stop; lift the finger after a pause
  and it stops where it is. Touch the screen or press any key to stop
  a glide.
- Dark mode: Dark / Light. Affects every screen including the map tiles.
- Backlight: Screen and Keyboard sliders, in percent. Left/Right
  adjusts in 5 % steps.
- Keys light timeout: the keyboard light (off by default; set the
  Keyboard slider above 0 to use it) comes on with any key or touch and
  goes off 5 / 10 / 30 / 60 s after the last one, default 10 s.
  "Keys: stay lit" keeps it on until the screensaver starts.
- Wallpaper: pick from the bundled set, or set any JPEG via the
  Files app's "Set as wallpaper" action. The "Rotate" dropdown
  controls when the wallpaper changes: Off, On boot, or Every time
  the desktop is shown.
- Screensaver: pick a timeout (Off / 1 min / 2 min / 5 min /
  10 min / 30 min). After that long without input the screen turns
  into a mesh radar. You sit in the middle of three dotted hop rings;
  the 12 most recently heard neighbours circle on the ring for their
  hop count, labelled with the first three characters of their key
  (grey = not heard for 6 hours). When a packet arrives, a dot hops
  inward along its path and your box flashes. Bottom left: time and
  date. Bottom right: your node name, node count and unread messages. Every 10
  minutes a beam sweeps once around the screen so every pixel is lit,
  which protects the panel from burn-in. Any key or touch wakes the
  device (the wake press is not passed on). Setting the timeout to
  Off disables the dim and panel-off stages below too. On low battery
  (the "lp" tag in the top bar) arriving packets are not animated.
- Auto-dim: on by default. About 30 s before the screensaver fires
  the LCD steps down to the "Screensaver brightness" level below,
  as a heads-up that the screen is about to blank. Turn off if you
  want the display to stay at full brightness right up to the
  screensaver edge. Skipped automatically when the screensaver
  timeout is shorter than the pre-dim lead so the dim never lands
  on top of the screensaver itself.
- Screensaver brightness: 10-100 %, default 30. The level both the
  auto-dim stage and the screensaver clamp the LCD to.
  Lower values save more power; pick the lowest value that's still
  comfortable to glance at in your usual lighting.
- Turn off screen after: Never / 1 / 2 / 5 / 15 / 30 min, default
  5. How long after the screensaver fires the device takes the
  next step: backlight to 0, the LCD controller put to sleep, and
  the render loop suspended until
  input arrives or a notification posts. Any key, a roll or click of
  the trackball, or an incoming high-priority notification (DM, file
  transfer, low battery, OTA available) restores the screen. The
  touchscreen sleeps while the screen is off, so a touch does not
  wake it; that also keeps it from waking in a pocket. Set to Never
  to keep the screensaver running indefinitely without ever blanking
  the panel.

## Sound

UI sound effects on / off. The audio engine drives both UI sounds
and any in-app audio (games, alerts).

Notification sounds is a separate toggle: a sound for each new DM,
mention of you, and channel message, even with UI sounds off. It
follows mutes, channel notify modes and Do Not Disturb, and stays
quiet while the conversation is on screen. See
`settings/notifications.md`.

## Home node

Pair with an ezOS home node (Heltec V3) to manage it and to collect
DMs it stored while you were away. See `settings/home-node.md`. The
node can also fetch a weather forecast for you (Tools > Weather, see
`weather.md`).

## Bluetooth

Link for the official MeshCore phone app, paired with a code shown on
screen. Off by default; the first time on needs a restart. See
`settings/bluetooth.md`.

## Remote control

Control the device from a paired computer over Wi-Fi with the remote
tool. Off after every reboot. See `settings/remote-control.md`.

## Keyboard

Trackball sensitivity and key repeat tuning.

## Accessibility

Ignore a broken touchscreen or trackball, move focus with letter
keys, remap dead keys, sticky modifiers, high contrast, a strong
focus outline and longer notification popups. Shift+Alt+A opens it
from any screen. See "Accessibility and broken inputs" for details.

## Radio

LoRa channel parameters. The defaults match the public mesh; only
change these if you know what you are doing -- a mismatched config
isolates you from the rest of the network.

- Preset: the suggested radio settings of the official MeshCore tool
  (config.meshcore.io), listed below. Picking one sets frequency,
  bandwidth, SF and coding rate, plus path hash size where the source
  defines one, and re-tunes the radio immediately. "Custom" is shown
  when the saved values match no preset; picking it changes nothing.
  All nodes in your mesh must use the same frequency, bandwidth, SF
  and CR, and the right band depends on your country, so use the
  preset your local community uses. The defaults are the Netherlands
  preset (869.618 MHz, bandwidth 62.5 kHz, SF7, coding rate 4/5,
  2-byte path hashes, region "nl"); it is the only one that also sets
  the region. Below it you can change each value:
  - Bandwidth, Spreading factor, Coding rate: every node in your mesh
    must use the same values.
  - Path hash: bytes per hop in the path of packets this device
    starts (1, 2 or 3). Packets you only pass on keep the size their
    sender chose.
  - Region: the scope your floods are tagged with. Repeaters only
    forward regions they carry, so pick the one your local repeaters
    use. Leave it empty to send untagged floods. Each channel and
    contact can override it with Alt+M -> Reach, see "Reach" in Mesh
    basics. Near a border, keep this a narrow home region and set
    channels that cross the border to Everywhere.
  All of these are saved and applied again at boot.
- Protocol: switches the radio between MeshCore (the default) and
  Meshtastic. The radio can only be on one mesh at a time: while
  Meshtastic is selected no MeshCore messages are received or sent,
  and nothing is repeated. Switching retunes the frequency and
  modulation for the chosen protocol and puts your MeshCore values
  back when you return. Region, preset, channels and the messages
  themselves are under Tools > Meshtastic; see the Meshtastic page.
  The top bar shows MT while Meshtastic is selected.

### Radio presets

Source: the "suggested radio settings" list that
https://config.meshcore.io/ loads from
https://api.meshcore.nz/api/v1/config (entries marked "Deprecated"
there are left out). A "-" means the source sets no path hash size and
the saved one is kept. "Netherlands" also uses path hash 2 and region
nl, which come from the Dutch community settings.

| Preset | MHz | BW kHz | SF | CR | Path hash |
|---|---|---|---|---|---|
| Netherlands | 869.618 | 62.5 | 7 | 4/5 | 2 |
| Australia | 915.8 | 250 | 10 | 4/5 | 2 |
| Australia (Narrow) | 916.575 | 62.5 | 7 | 4/7 | 2 |
| Australia (Mid) | 915.075 | 125 | 9 | 4/5 | 2 |
| Australia: SA, WA | 923.125 | 62.5 | 8 | 4/8 | 2 |
| Australia: QLD | 923.125 | 62.5 | 8 | 4/5 | 2 |
| Brazil | 923.125 | 62.5 | 8 | 4/8 | - |
| Canada | 910.525 | 62.5 | 7 | 4/5 | 3 |
| Costa Rica | 910.525 | 125 | 11 | 4/5 | - |
| EU/UK (Narrow) | 869.618 | 62.5 | 8 | 4/8 | - |
| Czech Republic (Narrow) | 869.432 | 62.5 | 7 | 4/5 | 2 |
| EU 433MHz (Long Range) | 433.65 | 250 | 11 | 4/5 | - |
| EU 433MHz (Narrow) | 433.65 | 62.5 | 8 | 4/8 | - |
| Hungary | 869.618 | 62.5 | 7 | 4/5 | 2 |
| Netherlands (Limburg) | 869.618 | 62.5 | 8 | 4/8 | 2 |
| New Zealand (Narrow) | 917.375 | 62.5 | 7 | 4/5 | 2 |
| New Zealand (Gisborne) | 917.375 | 250 | 11 | 4/5 | 1 |
| Portugal 433 | 433.375 | 62.5 | 9 | 4/6 | 2 |
| Portugal 868 | 869.618 | 62.5 | 7 | 4/6 | 2 |
| Slovakia | 869.618 | 62.5 | 7 | 4/5 | 2 |
| Switzerland | 869.618 | 62.5 | 8 | 4/8 | - |
| Thailand | 921 | 62.5 | 7 | 4/5 | - |
| USA | 910.525 | 62.5 | 7 | 4/5 | - |
| USA - Southern California | 927.875 | 62.5 | 7 | 4/5 | 3 |
| Vietnam (Narrow) | 920.25 | 62.5 | 8 | 4/5 | - |
- TX queue spacing: minimum gap between queued transmissions.
  200 ms is the default and works well in most meshes; 400 or 800 ms
  leave more air-time for neighbours in busy channels. The first-run
  wizard asks you to pick a value; you can change it here later.
- Auto-advert: periodic flood announce so neighbouring nodes can
  discover this one. Disabled by default; pick an interval and
  toggle on. "Send advert now" sends a one-shot announce.
- Moving mode: for travelling. A direct message normally follows the
  route the other device last sent back, which starts at the repeater
  that was near you then. After you have moved a few km that repeater
  may no longer hear you, and the message only gets through on the last
  retry. While moving, a stored route is only used if it was learned
  within 500 m of where you are and less than 10 minutes ago; otherwise
  the first try floods, and the reply teaches a route from your new
  place. "Auto (GPS)" (default) switches on when the GPS sees you going
  faster than walking pace for a minute, or more than 300 m in 2
  minutes, and off after 3 minutes standing still. It only uses the GPS
  when it is already on and never turns it on itself; without a fix
  Auto counts as not moving. "Always on" and "Off" override it. The
  status bar shows MV while moving mode is active.
- Mesh time: the timestamp sent with adverts, direct messages and
  channel messages. Other MeshCore apps ignore an advert that is not
  newer than the last one they saw from you, so it always goes up, also
  after a restart, and no two messages share one. "Clock" (default)
  uses the real time once it is set (GPS, Wi-Fi, manual); before that it
  estimates the time from the last session or from nearby nodes.
  "Counter only" never uses a clock; choose it if this device's time is
  often wrong. Other apps then show your messages with dates in 1970.

## GPS

GPS has three modes:

- On demand (recommended, default): the receiver sleeps until something
  needs a position, and goes back to sleep 30 s after the last user
  is done (10 s in Frugal power, at once in Survival). Users are: the
  Map, Navigation, this GPS screen, track recording, live location,
  the coverage walk, SOS, "Share my location" (up to 2 minutes) and
  the clock sync (up to 5 minutes at boot, or 2 minutes every hour).
  In Survival only things you started, and SOS, can wake it; the
  clock sync waits.
- Always on: the receiver runs all the time (it still sleeps in
  Survival unless you use it).
- Off: no positions at all. An active SOS still turns the receiver on.

While asleep the receiver keeps its satellite data, so the next fix
usually takes seconds. The status bar shows GPS in amber while the
receiver searches and in the accent colour once it has a fix; nothing
while it sleeps. The Status section lists what is keeping it on.

"Share my location" in a chat wakes the receiver if it is asleep and
asks you to try again. If it still has no fix on the next try, the
broadcast home point is sent instead (when one is set).

### Track recording

Controls the sampling rule the track recorder uses. The recorder
itself is started and stopped from the Map screen (Alt+M -> Record
track / Stop track); this panel only decides when a new point is
written to the `.eztrack` file.

- Min interval: minimum seconds between recorded points. Choices:
  1, 2, 5 (default), 10, 30 seconds.
- Min distance: minimum metres from the previous recorded point.
  Choices: Off, 2, 5 (default), 10, 25 metres.

A point is recorded only when BOTH thresholds clear. Tighter rules
grow the file faster; looser rules can lose corners on a winding
track.

## Time

Set the system clock. GPS supplies time when a fix is available.

## Wi-Fi

The top card shows the connected network, the device's IP address,
the Wi-Fi signal in dBm and a word for it: GOOD, OK or WEAK. "Forget
network..." opens a sheet at the bottom of the screen; Left/Right
pick Cancel or Forget, Enter confirms and Backspace cancels.
Forgetting disconnects and clears the saved password. "Scan for
networks" lists nearby access points, strongest first; secured ones
show a lock and ask for the password.

"Turn off when idle" (Never, 2, 5, 15, 30 or 60 min; Enter cycles)
switches the Wi-Fi radio off after that long with nothing using the
network. The saved network is kept. While Wi-Fi is on the processor
cannot light-sleep, so this saves a lot of battery. Wi-Fi comes back by
itself when something needs it: opening this screen, the Firmware
update, Home node, Remote control or Dev OTA screens, a background
update check that is due, or receiving a file. It does not turn off
while the remote control, Dev OTA server or a file transfer is active.
The battery profiles set it too (Balanced 15 min, Battery saver 5 min,
Performance never).

"Wi-Fi power saving" (off by default) lets the Wi-Fi radio doze between
the access point's beacons while nothing is using the network. It stays
fully awake while you use the device, during updates, file transfers,
remote control and Home node requests, and for a few seconds after
each. The connection is kept; data that arrives while the radio dozes
comes in a fraction of a second later. While dozing the device checks
once a minute that the router still answers and reconnects if it does
not. It is off by default because in testing a device restarted once in
an hour of use with it on; turn it off again if Wi-Fi becomes unreliable
or the device restarts by itself.

## System

Device-level operations.

- Repeat onboarding: re-runs the first-run wizard from the welcome
  screen. The flow over-writes prefs idempotently, so it's safe to
  rerun on an already-onboarded device.

## Identity passphrase

Encrypts the Ed25519 identity private key at rest behind a user
passphrase. By default the key is stored in plaintext NVS and anyone
with USB / serial access can read it. Enabling encryption wraps the
private key with PBKDF2-SHA256 + AES-256-GCM keyed off your
passphrase; the wrapped blob is asked for at every subsequent boot.
A new or changed passphrase must be at least 6 characters.

There is no recovery if you forget the passphrase. See the dedicated
Identity passphrase page (Settings > Identity passphrase on the device, or
`settings/security.md` in the manual) for the full set / change /
remove ceremonies and the trust model notes.

## Storage

Flash and SD card usage, split by category (DM and channel history,
maps, tracks, apps, logs, node store), plus Clear DM history and
clear-history actions per channel. DMs are saved encrypted by
default; channels only when Save history is on. See the Storage
settings page (`settings/storage.md` in the manual).

## Apps

Installed app packages (`.ezpkg`): list, open, uninstall, install
from `/pkg/inbox/` on the SD card, and the "Allow sideloading" switch
for packages that are not signed by the ezOS store. See
`settings/apps.md` in the manual for details.
A package with the same name as a built-in app (for example the
Wasteland package) is not listed a second time in the menu; the
built-in entry opens. It still shows, and can be opened or removed,
under Settings > Apps.

## Firmware

Pull the latest rolling build from GitHub and install it over the
air.

A channel dropdown at the top picks which release to track:

- `main`: the production rolling release. Cut from `main` after
  every merged PR. This is the default and what most users want.
- `test`: the staging rolling release, cut from the `test` branch.
  May be less stable -- it's where new features land for shake-out
  before they get promoted to `main`. Useful if you want to try
  upcoming changes.

Both channels are signed by the same key, so a swapped manifest is
detected by the signature check below. The device also refuses any
manifest whose embedded `tag` does not match the channel you asked
for, so a channel swap can't slip past even with a valid signature.

The screen shows the SHA of the running build and the SHA of the
build currently published on the chosen channel. Wi-Fi must be
connected; the device fetches a small manifest plus its detached
Ed25519 signature, verifies the signature against a public key
baked into the firmware, then -- and only then -- uses the URL and
SHA-256 from the manifest to install.

When the published build differs from yours, a "What's new" list
under the version and size names up to five features and fixes it
brings (taken from the release changelog), with "and N more" when
there are more. "What's changed" opens the full list.

"Check in background" (on by default) lets the device check the
chosen channel by itself: about a minute after boot and then every
4 hours, only while Wi-Fi is connected (or turned off by "Turn off
when idle", in which case it reconnects for the check), every 8 hours in the
frugal power tier and never in survival. It downloads only the small
signed manifest and checks its signature like this screen does. When
a newer build is found, the desktop shows an "Update" card; press U
on the desktop or select the card to come here. Nothing is installed
until you choose "Install update".

Trust is rooted in the signature, not in TLS. A swapped or
corrupted asset is rejected on two grounds: the manifest signature
fails, or the SHA-256 computed while writing the firmware does
not match the manifest's claim.

- "Install update" downloads the firmware straight into the
  inactive OTA partition and stages it. Progress shows the bytes
  written so far.
- Before the download starts, open apps are closed and the device
  frees memory for the transfer. If the update fails you are back on
  this screen, with the other apps closed.
- If the connection drops, the download waits a few seconds and
  continues where it stopped ("Connection lost, retrying"). It gives
  up after 6 attempts and keeps the current firmware.
- If the new firmware comes with a different bootloader or
  partition table (this happens when the underlying ESP-IDF version
  changes), the install pauses after the download with three
  choices. Nothing is downloaded again whichever you pick:
  - "Keep bootloader (safe)" installs the new firmware on the
    bootloader you already have. Only offered when the partition
    table is unchanged.
  - "Write anyway (at own risk)" also replaces the bootloader and/or
    partition table. If power is lost during this step the device
    won't boot until it is reflashed over USB with the web flasher,
    so keep it charged and plugged in. Not offered when the new
    partition table moves the app or update-state partitions: the
    device could not boot after that, so the screen points you to the
    USB web flasher instead.
  - "Cancel update" keeps the current firmware.
- "Reboot now" appears once the install finishes (or if a previous
  install is already staged). The device boots into the new image
  and confirms it's healthy after the UI comes up.

If the manifest's build timestamp is older than the running
firmware's, the screen shows a yellow downgrade warning and the
button changes to "Install (downgrade)". Tapping it pops a
confirmation dialog before the install actually starts. This is
the rollback-attack guard: a signature-only trust model is
otherwise vulnerable to an attacker replaying any older,
legitimately-signed manifest. Downgrades are still allowed --
useful when a freshly-rolled main breaks something -- but only
through the explicit two-step gate.

Devices flashed before the project's signing key was configured
display "OTA signing not configured on this device" and refuse to
install. The fix is to flash a firmware whose embedded public key
matches the one CI signs releases with.

## What's new

A scrollable changelog of the firmware running on the device, plus
(when an update is staged from the Firmware screen) the new entries
from the rolling release waiting to be installed. The list is fed
from `lua/docs/changelog.json`, which the release pipeline
generates from commit messages. Each entry shows the version,
date, scope, description, and short commit hash.
