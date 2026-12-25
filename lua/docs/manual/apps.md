# Everyday apps

Open Menu to browse the Apps, Tools and Games tabs. Each tab remembers
the item you last had selected until the device restarts, so switching
tabs or closing and reopening the menu returns you to the same row. The screenshots in
this guide's web edition show real T-Deck screens with demonstration text.

## Text Editor

Open a text file from Files with Open in -> Text Editor. Lua files receive
syntax highlighting. Alt+M opens Save, Run and Quit actions. Backspace
edits text; on an empty buffer it exits. Use Quit to leave a nonempty file.

## Terminal

Tools > Terminal opens the shell at /fs. Type `help` for available commands.
`lua` enters the Lua REPL; `.exit` returns to the shell. Backspace on an
empty prompt exits. Commands can modify files, so check paths before use.

## Games

The Games tab has Solitaire, Minesweeper, Sudoku, Breakout, Tetris and
Snake built in, plus Wasteland and Starshot as packages. Follow each
game's on-screen hints for selection and movement. Backspace returns to
the menu.

Wasteland and Starshot are optional packages, not part of the firmware.
Until you install them, their rows in the Games tab open an install
page with a **Get from App Store** button. High scores from the
built-in versions are kept.

## App Store

Menu > Apps > Get more apps (also Settings > Apps > Get more apps)
lists the apps you can install over Wi-Fi. It needs a Wi-Fi connection;
Bluetooth pauses while the store is open and comes back when you
leave.

The store follows your firmware release channel (Settings > Firmware
update: main or test). The list has three groups:

- **Update available** -- a newer build of an app you have.
- **Installed** -- up to date. `withdrawn` means this version was
  pulled from the store; update or uninstall it.
- **Available** -- apps you do not have yet. Apps that need a newer
  firmware are not shown.

Keys:

- Enter -- install or update the app, or open it if it is installed.
- Alt+M -- actions for the selected app: Install, Update, Open,
  Uninstall, Details, and Refresh.
- Backspace -- back. While an install runs, wait for it to finish.

Every store app is signed by the ezOS store. The device checks the
signature on the app list, the checksum of each download, and the
signature and checksums inside the package, so store apps install
with sideloading turned off. A withdrawn version is refused.

The screen stays on during a download. If Wi-Fi drops, the install
stops and the installed version is left as it was.
