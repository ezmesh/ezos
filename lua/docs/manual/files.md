# Files

Menu > Apps > Files shows the files on the internal flash (`/fs`) and
on the SD card (`/sd`). The line under the title says which of the
two you are on and how much of it is used. Folders come first, then
files, in alphabetical order.

## Keys

| Key   | Action                                    |
|-------|-------------------------------------------|
| Enter | Open the folder or file                   |
| M     | Actions for the selected file or folder   |
| S     | Switch between the flash and the SD card  |
| Back  | Up one folder (the back-arrow key)        |
| Alt+M | Actions for the current folder            |

Back at the top of the flash or the card leaves Files. In the grid
view the arrow keys move between tiles.

## Open a file

Enter opens a file in the app for its type:

- `.jpg`, `.jpeg`, `.png`: the image viewer. In the list, an image
  also shows a small preview in the corner after a moment.
- `.txt`, `.md`: [Reader](reader.md).
- `.ezwiki`: an offline wiki, also described under Reader.
- `.ezpkg`: installs the app. See [Install apps](install-apps.md).
- Any other file: the file actions.

To edit a text file, press M and choose "Open in Text Editor". That
works for `.md`, `.txt`, `.log`, `.csv`, `.lua`, `.json`, `.ini` and
`.conf` files. See [Editor and Terminal](editor.md).

## File actions

Press M on a file, hold a finger on it, or press Alt+M and then
"File actions...":

- Size: shown on the first row.
- Open in: one row per app that can open this type.
- Set as Wallpaper: for `.jpg`, `.jpeg` and `.png` files.
- Rename.
- Copy to SD Card, or Copy to Flash: copies the file to the top
  folder of the other storage, under the same name.
- Transfer: sends the file to a contact over the mesh. It is greyed
  out when you have no contacts.
- Delete: asks first. Choose Delete to remove the file or Back to
  keep it. A deleted file cannot be brought back.

## Actions on a folder

Press M on a folder, hold a finger on it, or press Alt+M and then
"Folder actions...":

- Open.
- Rename: asks for the new name.
- Delete: asks first. Only an empty folder can be deleted; for a
  folder with files in it the message "Delete failed" appears.

## The Alt+M menu

Alt+M lists:

- File actions... or Folder actions... for the selected entry.
- Switch to SD card, or Switch to internal flash.
- Switch to grid view, or Switch to list view. The grid shows icons
  and small pictures of images. Files remembers the choice.
- New folder: asks for a name and makes it in the current folder.
- Receive file here: saves the next file a contact sends you in this
  folder. A progress screen opens. "Stop receiving" cancels.
- Format SD card: see below.

## Format an SD card

"Format SD card" appears in Alt+M only when you are on `/sd` and a
card is inserted that the T-Deck cannot read, for example a new or
exFAT card. A card that works cannot be formatted here.

Warning: formatting erases everything on the card.

Choose Format to confirm. The message "SD card formatted" or "Format
failed" follows.

## When the flash is full

ezOS keeps 16 KB of the internal flash free. When less is left,
saving to `/fs` fails with an error and the device keeps running.
Delete files you do not need or copy them to the SD card, then try
again. Settings > Storage shows what uses the space.
