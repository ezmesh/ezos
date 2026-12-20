# Accessibility and broken inputs

Settings > Accessibility keeps the device usable when the trackball,
the touchscreen or individual keys stop working, and adds a few
options for low vision and for typing one key at a time.

Open it in any of these ways:

- Shift+Alt+A from any screen. With sticky modifiers on, tap Shift,
  then Alt, then A.
- Settings > Accessibility in the app menu.
- Search for "accessibility", "trackball" or "touch".

The browser flasher can set every option below before the first
boot, in its "Accessibility & input hardware" section. Use that when
the broken input would stop you reaching this page on the device.

## Broken hardware

- Ignore touchscreen: for a dead screen or one that registers touches
  nobody made. Touches are dropped before any app sees them, and they
  no longer wake the screen. Lists also drop the larger row height
  they use for fingers.
- Ignore trackball: for a ball that is stuck, drifts or clicks by
  itself. Both rolling and clicking are ignored, and the ball no
  longer wakes the screen. The keyboard keeps working.

## Keyboard navigation

When the trackball is unusable, letter keys can move focus instead.
Pick a layout:

| Layout | Up | Left | Down | Right | Next control | Previous control |
|--------|----|------|------|-------|--------------|------------------|
| WASD   | W  | A    | S    | D     | E            | Q                |
| IJKL   | I  | J    | K    | L     | O            | U                |

"Auto", the default, uses WASD while Ignore trackball is on and is
off otherwise. "Next" and "Previous" always move to the neighbouring
control, even when a slider or grid would keep the arrow keys for
itself.

The status bar shows `nav` while navigation keys are active. They
only apply outside text entry:

- In a form, focus a text field and press Enter to type into it.
  Press Enter again when you are done; letters then navigate again.
- The text editor, code editor, terminal and prompt dialogs always
  receive letters as text.

With WASD active, Q moves to the previous control instead of
quitting. Use Backspace to go back.

## Sticky modifiers

Tap Shift, Alt or Sym on its own and it applies to the next key you
press, so Alt+M becomes Alt then M. Tap the same modifier again to
cancel it. Holding a modifier still works. The status bar shows the
latched modifier, for example `+A` for Alt.

## Remapping keys

If a key is dead, make another key do its job. Type space-separated
`key=target` pairs into "Remap keys" and press Enter to save. The
target is a single character or one of these names:

| Target | Effect                                   |
|--------|------------------------------------------|
| ENTER  | Enter                                    |
| BACK   | Backspace (deletes in text, else back)   |
| UP, DOWN, LEFT, RIGHT | Arrow / trackball direction |
| NEXT, PREV | Next or previous control             |
| SPACE  | Space                                    |
| ALT, SHIFT, SYM | Latch that modifier for the next key |
| PALETTE | Open the on-screen action palette       |
| MENU   | Alt+M, the actions menu                  |

Examples:

- `$=ENTER` makes the `$` key act as Enter.
- `0=BACK q=ALT` uses the mic key as Back and Q as a one-shot Alt.

Remapping works on the physical key, before the keyboard layers are
applied, so a dead Alt, Shift or Sym key can be replaced too: for
example `z=SYM` makes Z latch the symbol layer for the next key. The
status bar shows the latched modifier. A remapped key no longer types
its own character. A letter on the
left matches both lower and upper case. Pick keys you rarely type.

## Faulty keys

Turn on "Ignore faulty keys" if a key chatters or sticks. A key that
registers more than 8 presses in one second is ignored for 30 seconds
and a notification names it. A key held down for 10 seconds stops
repeating. "Reset ignored keys" clears the list. The trackball is not
filtered; use "Ignore trackball" for it.

## Action palette

If keys such as Enter or Backspace are dead, turn on "On-screen action
palette" and open it with Shift+Alt+O (or map a working key to
PALETTE). It lists Select, Back, Delete character, Next / Previous
control, the four directions, Space, the actions menu (Alt+M), the
notification action (Alt+Enter) and "Type a character...". Back and
Delete are separate entries: while typing, "Done editing" leaves the
text field without deleting anything. The character picker has four
pages (abc, ABC, 123, symbols); move with the trackball or navigation
keys, press Enter or tap a character to type it.

## Visibility

- Text size: Normal, Large or Extra large. Fonts, rows, bars and
  buttons grow together on every screen, so long lists scroll sooner
  and long names are cut with "..". Games, the map and the terminal
  keep the Normal size so their fixed layouts stay intact. The same
  choice is under Display > Text size and in the browser flasher.
- High contrast: raises secondary text, borders, the accent colour
  and status colours to at least 4.5:1 against the background. Your
  accent choice is kept, but made lighter or darker where needed.
- Large readout of focused item: shows the label, value and main
  action of the focused control in large text at the bottom of the
  screen.
- Strong focus outline: draws a white (black in light mode) frame
  around the focused control, so focus does not rely on colour.

## Timing

Notification popups normally stay 4 seconds, or 8 for important
ones. Choose 10 or 30 seconds, or "Until dismissed" to keep them up
until you press a key. Missed popups are always in the
notifications list. The screensaver timeout lives under Display.

## Recovery over USB

If a setting leaves the device unusable, connect it to a computer
and clear the setting with the remote tool, for example:

    python tools/remote/ez_remote.py /dev/ttyACM0 \
        -e "ez.storage.remove_pref('touch_off')"

Then reboot. Keys sent by the remote tool are never blocked by these
settings.

## Screens with extra controls

Every action on these screens can be reached from the actions menu
(Alt+M, or "Actions menu" in the palette), without the touchscreen,
punctuation keys or digit keys:

- Paint: tool, brush size, colour, zoom, fill, clear, paint at cursor.
- Map: zoom in / out, labels, centre on my position.
