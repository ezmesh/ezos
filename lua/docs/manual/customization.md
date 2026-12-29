# Customize from the Terminal

Settings covers the theme, brightness and six accent colours. This page
lists what you can change beyond that from the Lua prompt.

Open Menu > Tools > Terminal, type `lua` and press Enter. Type each
snippet as one line. `.exit` returns to the shell. How the prompt works is
in [Write a screen on the device](dev-on-device.md).

## Any accent colour

Pass a 24-bit colour as hex:

```lua
ezui.theme.set_accent_hex(0xFFC0E0)
```

Focus rings, buttons, toggles, section labels, the contour wallpaper and
the boot logo change at once, and the colour is saved. A colour that is
too dark to read is lightened until it has enough contrast with the
background. The same picker is under Settings > Display > Accent > Custom
colour.

From red, green and blue values of 0 to 255:

```lua
ezui.theme.save_accent(ez.display.rgb(255, 32, 200))
```

Back to the default, Mint:

```lua
ezui.theme.save_accent(0)
```

Amber (warnings) and red (destructive actions) do not follow the accent.

## How colours are stored

The display uses 16 bits per pixel: 5 for red, 6 for green, 5 for blue
(RGB565). `ez.display.rgb(r, g, b)` packs three 0-255 values into that
number by dropping the low bits, so two close colours can come out the
same. Greys can show a slight colour tint, because green has one bit
more than red and blue.

## Change one colour for now

`ezui.theme.colors()` is the palette in use. Change an entry and redraw:

```lua
ezui.theme.colors().TEXT = ez.display.rgb(255, 220, 160)
```

```lua
ezui.screen.rebuild_all()
```

The change lasts until the theme or accent is applied again, or until
reboot. The accent-derived entries (`ACCENT`, `ACCENT_DEEP`, `ACCENT_INK`,
`SELECTION`) are overwritten whenever the accent is applied.

Main names: `INK` (background), `S1`, `S2` (surfaces), `LINE`, `TEXT`,
`MUTED`, `AMBER`, `RED`.

## Your own palette

A palette is a table with every colour name. It is too long for one line,
so write it as a script in the Editor, save it as `/sd/scripts/sand.lua`,
and start it with `run /sd/scripts/sand.lua` in the Terminal shell:

```lua
local theme = require("ezui.theme")
local rgb = ez.display.rgb
local p = {}
for k, v in pairs(theme.colors()) do
  p[k] = v
end
p.INK  = rgb(40, 32, 20)
p.S1   = rgb(56, 46, 30)
p.S2   = rgb(74, 62, 42)
p.LINE = rgb(110, 94, 66)
p.BG, p.SURFACE = p.INK, p.S1
p.SURFACE_ALT, p.BORDER = p.S2, p.LINE
p.STATUS_BG, p.SCROLLBAR = p.INK, p.LINE
theme.register("sand", p)
theme.set("sand")
require("ezui.screen").rebuild_all()
```

The script copies the current palette and replaces the surfaces. `BG`,
`SURFACE`, `SURFACE_ALT` and `BORDER` are older names that many screens
still read, so set them too.

Limits: a registered palette is gone after a reboot, so run the script
again. The Dark mode switch in Settings replaces it. The map draws with
its dark tile colours.

## Read and write a pref

Settings are stored as prefs: a key of at most 15 characters and a
string, number or boolean.

```lua
ez.storage.get_pref("accent_color", 0)
```

```lua
ez.storage.set_pref("screen_bright", 60)
```

`set_pref` returns `false` when the key is too long. Most prefs are read
at boot, so restart with `ez.system.restart()` to see the effect. Setting
a key to `nil` removes it, and the default applies again.

`ez.storage.clear_prefs()` removes every pref: all settings, and data
that services keep in prefs, such as your contacts. There is no undo.
