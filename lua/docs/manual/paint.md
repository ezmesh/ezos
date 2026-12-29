# Paint

Menu > Apps > Paint is a pixel drawing app. You move a cursor with the
trackball or the arrow keys, or draw with a finger on the touchscreen.
The canvas starts at 320x240 with white as the background.

Paint does not save by itself. Save with Alt+M > Save.... Back (the
back-arrow key) asks before it throws away a drawing you changed.

## Keys

| Key            | Action                                        |
|----------------|-----------------------------------------------|
| Trackball      | Move the cursor 1 pixel (with Alt: 8 pixels)  |
| Shift+arrows   | Move the view when the canvas is bigger than the screen |
| Space          | Draw at the cursor with the current tool      |
| 1 to 8         | Pick a palette colour (Alt layer on the keyboard) |
| B              | Next brush size: 1, 2, 4 or 6 pixels          |
| E              | Eraser on or off                              |
| Y              | Spray on or off                               |
| R              | Select on or off                              |
| F              | Fill the area under the cursor                |
| C              | Clear the canvas                              |
| U              | Undo (up to 8 steps)                          |
| Z / X          | Zoom in / out (1x to 8x)                      |
| P              | Paste the clipboard at the cursor             |
| H              | Hide or show the toolbar                      |
| M              | Mouse cursor mode on or off                   |
| Back           | Leave Paint                                   |

Turning off the eraser, spray or select tool goes back to the pencil.
Picking a colour also goes back to the pencil.

With H the toolbar and the hint bar are hidden and the canvas uses the
whole screen. Press H again to bring them back.

## Selecting, copying and pasting

1. Press R for the select tool.
2. Move to one corner and press Space.
3. Move to the opposite corner and press Space. The area is selected.
4. Press Alt+M and choose Copy, Cut, Move, Delete or Clear selection.

Paste at cursor (P) puts the clipboard down with its top-left corner at
the cursor. White pixels in the clipboard are left out, so a shape
drawn on white can be pasted onto a coloured area.

## Actions menu

Alt+M lists every key above, plus:

- Colour...: pick a palette slot.
- Save...: asks for a path. The extension picks the format: `.png`,
  `.jpg` or `.bmp`. The first suggestion is `/sd/paint/painting.png`;
  after a save, the last path is suggested.
- Canvas size...: 80x60, 160x120, 320x240, 480x360 or 640x480.
  Changing the size clears the canvas.
- Pick custom colour...: replaces the colour in the active palette
  slot.

To use a saved picture as wallpaper, press M on it in
[Files](files.md) and choose Set as Wallpaper.
