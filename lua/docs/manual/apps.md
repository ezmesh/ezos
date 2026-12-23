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

Tools -> Terminal opens the shell at /fs. Type `help` for available commands.
`lua` enters the Lua REPL; `.exit` returns to the shell. Backspace on an
empty prompt exits. Commands can modify files, so check paths before use.

## Games

The Games tab includes Minesweeper and Solitaire. Follow each game's
on-screen hints for selection and movement. Backspace returns to the menu.

Wasteland and Starshot are optional packages, not part of the firmware.
Until you install them, their rows in the Games tab open an install
page. To install one:

1. Download `wasteland.ezpkg` or `shooter.ezpkg` (Starshot) from the
   ezOS release page on GitHub.
2. Copy it to `/pkg/inbox/` on the SD card.
3. Turn on Settings -> Apps -> Allow sideloading.
4. Press the game's row in the Games tab, then **Install**.

High scores from the built-in versions are kept.
