# Editor and Terminal

The Editor changes text and Lua files on the flash and the SD card.
The Terminal is a small shell for files and a Lua prompt.

## Open a file in the Editor

- Menu > Apps > Editor starts with an empty file.
- In [Files](files.md), press M on a text file and choose "Open in
  Text Editor".
- In the Editor, press Alt+O and type the path. A path that does not
  exist starts an empty file, which is created when you save.

## Editor keys

Letters always type text, so every command uses Alt.

| Key       | Action                               |
|-----------|--------------------------------------|
| Arrows    | Move the cursor (the trackball too)  |
| Enter     | New line                             |
| Backspace | Delete the character on the left     |
| Alt+S     | Save                                 |
| Alt+O     | Open another file                    |
| Alt+N     | New empty file                       |
| Alt+Z     | Undo, up to 100 steps                |
| Alt+Q     | Quit                                 |
| Alt+M     | Actions menu                         |

Tap a line to move the cursor there.

Alt+S asks for the path, filled in with the current one, and creates
a missing folder. The line at the bottom then says "Saved" or "Save
failed".

Alt+Q asks before it throws away unsaved changes. So does Backspace
at the very start of the file, which also leaves the Editor. Alt+O
and Alt+N do not ask: save first.

Alt+M lists Save, Open, New, Undo and Quit, and Run for Lua files.

## Lua files

Files that end in `.lua` get coloured syntax and a strip of keyword
suggestions while you type.

| Key                  | Action                     |
|----------------------|----------------------------|
| Space                | Accept the suggestion      |
| Alt+Left, Alt+Right  | Pick another suggestion    |
| Alt+Space            | Type a space               |

Alt+M > Run runs the file. The bottom line shows what it printed, the
value it returned, or the error. A script can do anything the system
can, including deleting files and sending on the mesh. Run only code
you trust.

## Terminal

Menu > Tools > Terminal opens a shell in `/fs`, the internal flash.
The SD card is `/sd`. Type a command and press Enter.

| Command           | Action                         |
|-------------------|--------------------------------|
| `ls`, `cd`, `pwd` | List and change folders        |
| `cat <file>`      | Print a file                   |
| `cp`, `mv`, `rm`  | Copy, move or rename, delete   |
| `mkdir <dir>`     | Make a folder                  |
| `run <file>`      | Run a Lua file                 |
| `lua`             | Start the Lua prompt           |
| `logs [n]`        | Last lines of the system log   |
| `mem`             | Memory use                     |
| `clear`           | Clear the screen               |
| `reboot`          | Restart the device             |
| `exit`            | Close the Terminal             |

`help` prints this list on the device. Up and Down scroll the output.
Back (the back-arrow key) on an empty line closes the Terminal. What
is on screen is kept until the device restarts.

In the Lua prompt each line runs as Lua, and variables stay between
lines. `.exit` returns to the shell.

`rm` and `mv` do not ask before they delete or overwrite. Check the
path first.
