# Key bindings

Most screens follow the same conventions. App-specific keys are
listed in each app's section.

## Global

| Key             | Action                                  |
|-----------------|-----------------------------------------|
| Arrows / ball   | Navigate menus and lists                |
| Enter           | Select / confirm                        |
| Backspace       | Go back (the back-arrow key)            |
| Shift+Alt+L     | Key lock: ignore keys and touch (see Key lock) |
| Shift+Alt+U     | Unlock input                            |
| Shift+Alt+K     | Screen lock now (PIN / passphrase, if set) |
| Shift+Alt+A     | Open Settings > Accessibility           |
| Shift+Alt+O     | Open the on-screen action palette (turn it on in Settings > Accessibility) |
| Shift+Alt+Q     | Open quick settings (Q on the Desktop)  |
| Shift+Alt+S     | Open SOS (works even while input is locked) |

A notification shows as a banner at the top. Alt+Enter (or a tap on
the banner) runs its action, such as opening the message. Other keys
close it, except while you are typing: then it stays up until it
times out, so a message arriving mid-word can still be read.

Without a working trackball, turn on keyboard navigation (W A S D
by default) in Settings > Accessibility. See "Accessibility and
broken inputs".

The bar at the bottom of a screen lists its keys: each boxed key is
what to press, followed by what it does. The return arrow is Enter,
the backspace shape is Backspace (back), and the two triangles are
the trackball.

On the touchscreen, tap the back arrow and screen name at the top left
to go back. It does the same as Backspace, so a screen that asks before
discarding changes still asks.

The keys in the hint bar can be tapped too: a tap on a key (or its
label) does the same as pressing it.

The hint bar follows the selected row: on a switch it shows "toggle",
on a slider "adjust", on a list of choices "choose". The screen's own
keys follow, and Back is always shown. When the bar is too narrow (for
example with Large text), labels are shortened first; keys that still
do not fit move into the Alt+M menu, and the bar shows "Alt+M more".

In games whose board fills the screen (Snake, Solitaire, Tetris, Pixel
Fix), the hint bar shows for three seconds when a game starts and stays
while the game is over, so it does not cover play.

Screens that cannot be left with Back (the welcome screen, the lock
screen, the unlock-at-boot passphrase) show no back arrow at the top.

On the touchscreen, tapping the back arrow or the title next to it in
the top bar does the same as Backspace, on every screen that shows the
arrow, the main menu included.

Games and other full-screen views have no top bar. Backspace leaves
them, and on the touchscreen you can hold a finger in the top-left
corner for a second to do the same. The first time you touch such a
view, a small "Hold" tab with a back arrow appears in that corner for
two seconds to show where to hold. Tapping the tab does nothing extra;
only the hold goes back.

## Actions menu

Screens with extra actions have an actions menu. Open it with Alt+M,
or on the touchscreen tap the three dots at the right end of the top
bar. In a game or other full-screen view, hold a finger in the
top-right corner for a second instead. When a screen has a menu but its
hint bar does not list Alt+M, the hint bar adds "Alt+M more".

Every letter shortcut on a screen is also an item in its actions menu,
so you can reach it with the trackball or by touch. The letter is shown
on the right of the item.

## Dialogs

Confirm, prompt and actions-menu dialogs open as a panel at the
bottom of the screen; the screen behind stays visible through a
dotted dim. In a confirm dialog the safe choice (Cancel) has focus
first, so Enter on its own never deletes anything. Backspace cancels.
In a text prompt Backspace deletes a character, and cancels once the
field is empty. Holding Backspace to erase stops at the empty field;
release it and press again to cancel.

In a chat, the compose box is ready for typing when the conversation
opens. Up moves to the newest message so you can open its actions,
Alt+M opens the conversation menu, and typing any letter goes back to
the compose box.

Password, passphrase, PIN and channel-key fields show one `*` per
character. While typing in one, Alt+Enter shows the text; press it
again (or leave the screen) to hide it.

## Lists and forms

- Up / Down: move focus
- Left / Right: switch between fields where applicable
- Enter: activate the focused row or button
- Alt+M: open the actions menu (see above). Desktop, Messages, Files
  and the map list also accept a bare M, because they have no text
  field.

## Files

- Enter: open the folder or file (images open in the viewer)
- M on a file: actions for it (rename, copy, transfer, delete). The
  Alt+M menu lists them as "File actions..."
- S: switch between flash and the SD card
- Backspace: up one folder; at the top of a storage, back out
- Alt+M: switch storage, switch between the list and the icon grid,
  new folder, receive a file

## Text Editor

Letters always type text here, so every command uses Alt.

- Alt+S: save (asks for the path), Alt+O: open, Alt+N: new file
- Alt+Z: undo, Alt+Q: quit (asks first if there are unsaved changes)
- Alt+M: the same actions, plus Run for Lua files
- Backspace: delete left; at the start of the file it goes back
- Lua files: Space accepts the highlighted keyword, Alt+Left /
  Alt+Right picks another, Alt+Space types a plain space

## System Log

- F: follow new lines, R: reload, C: clear the log
- D: clear a waiting crash dump (shown in a red banner)

## Map

- Arrows: pan
- + / -: zoom in / out (also PgUp / PgDn)
- L: toggle labels
- T: toggle dark / light theme (legacy; the same toggle lives in
  Settings > Display)
- G: jump to GPS fix; press again to follow
- H: jump once to GPS fix without follow
- Touch: drag to pan, tap to center, two-finger pinch to zoom (see
  Maps)
