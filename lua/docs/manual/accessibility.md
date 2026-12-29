# Accessibility

Menu > Settings > Accessibility keeps the device usable when the
touchscreen or the trackball stops working, and has options for low
vision and for pressing one key at a time. For dead or faulty keys
see [Broken keys](settings/broken-keys.md).

Shift+Alt+A opens this screen from any screen.

If a broken input stops you from reaching the screen, set the same
options before the first boot in the web flasher, under
"Accessibility & input hardware". To undo a setting from a
computer, see "Recover over USB" in
[Broken keys](settings/broken-keys.md).

## Ignore a broken touchscreen or trackball

- Ignore touchscreen: for a dead screen, or one that registers
  touches nobody made. Touches are dropped and no longer wake the
  screen.
- Ignore trackball: for a ball that is stuck, drifts or clicks by
  itself. Rolling and clicking are ignored and no longer wake the
  screen. The keyboard keeps working.

## Move with letter keys

When the trackball is unusable, letter keys can move the focus.
Pick a layout under Keyboard navigation:

- W A S D: W up, A left, S down, D right, E next control, Q
  previous control.
- I J K L: I up, J left, K down, L right, O next control, U
  previous control.
- Auto, the default: W A S D while Ignore trackball is on, otherwise
  off.
- Off.

Next and previous always move to the neighbouring control, also
where a slider or grid would keep the arrow keys for itself.

The status bar shows `nav` while letter keys move the focus. They
type letters again where text is expected:

- In a form, move to a text field and press Enter to type. Press
  Enter again when you are done.
- The editors, the terminal and text prompts always take letters
  as text.

With W A S D, Q no longer quits a screen. Use Back (the back-arrow
key).

## Press one key at a time

Turn on Sticky Shift / Alt / Sym. Tap a modifier and it applies to
the next key, so Alt+M becomes Alt, then M. Tap the same modifier
again to cancel. Holding a modifier still works. The status bar
shows the waiting modifier, for example `+A` for Alt.

With this on, Shift+Alt+A is Shift, then Alt, then A.

## See the screen better

- Text size: Normal, Large or Extra large. Fonts, rows and buttons
  grow on every screen, so lists scroll sooner and long names are
  cut short. Games, the map and the terminal keep the Normal size.
- High contrast: makes secondary text, borders, the accent colour
  and status colours stand out more from the background. Your accent
  is kept, but made lighter or darker where needed.
- Strong focus outline: draws a white frame (black in the light
  theme) around the focused control, so focus does not depend on
  colour.
- Large readout of focused item: shows the label, value and main
  action of the focused control in large text at the bottom of the
  screen.

## Keep popups on screen longer

A notification popup normally stays 4 seconds, or 8 for an
important one. Under Timing choose 10 seconds, 30 seconds or Until
dismissed. A popup you missed is always in the notifications list.

## Screens that need touch or digit keys

On Paint and the map, every action is also in the actions menu
(Alt+M), so they work without the touchscreen and without digit or
punctuation keys.
