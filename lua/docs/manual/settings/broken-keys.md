# Broken keys

When a key is dead, sticks or chatters, these options in Menu >
Settings > Accessibility (Shift+Alt+A) keep the device usable. For a
broken touchscreen or trackball see
[Accessibility](../accessibility.md).

## Give a dead key's job to another key

Under Remap keys, type pairs of `key=target` separated by spaces and
press Enter to save. The screen answers "Saved", or "Not saved:"
with the reason.

This makes the `$` key act as Enter, the 0 key go back, and Q hold
Alt for the next key:

```
$=ENTER 0=BACK q=ALT
```

The target is one character or one of these names:

- ENTER, SPACE.
- BACK: deletes a character while typing, otherwise goes back.
- UP, DOWN, LEFT, RIGHT.
- NEXT, PREV: the next or previous control.
- ALT, SHIFT, SYM: applies that modifier to the next key. Use this
  to replace a dead modifier key.
- MENU: Alt+M, the actions menu.
- PALETTE: opens the action palette, see below.

A remapped key no longer types its own character, so pick keys you
rarely type. A letter matches both lower and upper case. An empty
field removes all remapping.

## Silence a key that sticks or chatters

Turn on Ignore faulty keys. A key that registers 8 or more presses
in one second is ignored for 30 seconds, and a notification names
it. A key held for 10 seconds stops repeating. Reset ignored keys
clears the list.

The trackball is not covered. Use Ignore trackball for it.

## Use the action palette

The palette is a list on screen that stands in for keys you do not
have. Turn on On-screen action palette, then open it with
Shift+Alt+O or with a key you mapped to PALETTE.

It lists Select, Back, Delete character, next and previous control,
the four directions, Space, the actions menu, the notification
action and "Type a character...". Back and Delete are separate
entries. While you type, "Done editing" leaves the text field
without deleting anything.

"Type a character..." opens a picker with four pages: abc, ABC, 123
and symbols. Move with the trackball or the navigation keys, and
press Enter or tap to type a character.

## Recover over USB

If a setting leaves the device unusable, clear it from a computer
with the remote-control tool from the ezOS repository. Keys and
commands sent by the tool are never blocked by these settings.

1. Connect the device with a USB cable.
2. Clear the setting. This example turns Ignore touchscreen off:

```
python tools/remote/ez_remote.py /dev/ttyACM0 \
    -e "ez.storage.remove_pref('touch_off')"
```

3. Restart the device.

The setting names are `touch_off` (Ignore touchscreen), `tb_off`
(Ignore trackball), `nav_keys` (letter-key navigation), `key_map`
(remapped keys) and `sticky_mods` (sticky modifiers).

If the screen lock is on, unlock first, see
[Screen lock](lockscreen.md).
