# Files

Menu > Apps > Files browses the internal flash (`/fs`) and the SD card
(`/sd`). The line under the title shows which storage you are on and
how much of it is used.

## Keys

| Key       | Action                                              |
|-----------|-----------------------------------------------------|
| Enter     | Open the folder or file                             |
| M         | Actions for the selected file or folder             |
| S         | Switch between flash and the SD card                |
| Backspace | Up one folder; at the top of a storage, leave Files |
| Alt+M     | Actions for the current folder                      |

Folders are listed first, then files, both in alphabetical order.

## Opening a file

Enter opens a file in the app that handles its type:

- `.jpg`, `.jpeg`, `.png` -- the image viewer. In the list, an image
  also shows a small preview in the bottom-right corner when you stay
  on it for a moment.
- `.txt`, `.md` -- Reader.
- `.ezwiki` -- Wiki.
- `.ezpkg` -- Install package (see Settings > Apps).
- Other files -- the file's actions.

Text files (`.md`, `.txt`, `.log`, `.csv`, `.lua`, `.json`, `.ini`,
`.conf`) can also be opened in the Text Editor (the same editor as Apps >
Editor) from the file's actions.

## File actions

Press M on a file (or Alt+M, then File actions...) to see:

- Size of the file.
- Open in ... -- one row per app that can open this type.
- Set as Wallpaper -- for `.jpg`, `.jpeg` and `.png` files.
- Rename.
- Copy to SD Card / Copy to Flash -- copies the file to the top of the
  other storage under the same name.
- Transfer -- sends the file to a contact over the mesh. Greyed out
  when you have no contacts.
- Delete -- asks first in a sheet at the bottom of the screen. Press
  Delete to remove the file, or Back to keep it.

Press M on a folder for Open, Rename and Delete. Delete asks
first, like it does for files. A folder must be empty before you can
delete it; if it is not, a "Delete failed" message appears.

## Folder actions

Alt+M in Files lists:

- File actions... -- the actions of the selected file.
- Switch to SD card / Switch to internal flash.
- Switch to grid view / Switch to list view. The grid shows icons and
  small image thumbnails. Files remembers your choice.
- New folder -- in the current folder.
- Receive file here -- accepts the next file a contact sends you and
  saves it in this folder. A progress screen opens. Choose Stop
  receiving to cancel.
- Format SD card -- only shown when a card is inserted but cannot be
  read. It creates a new FAT file system. Everything on the card is
  lost.

## When the flash is full

The device keeps a small reserve on the internal flash. When less than
16 KB is free, saving to `/fs` fails with an error instead of
writing, and the device keeps running. Delete files you do not need, or move
them to the SD card, then try again. Settings > Storage shows what uses
the space.

See also: Reader, Everyday apps (Text Editor), Settings -- Storage.
