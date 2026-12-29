# Write a screen on the device

You can write and run Lua on the T-Deck itself, with the Editor and the
Terminal. This page shows the shortest way to a working screen. The longer
developer guides are on the website:
[ezme.sh/manual](https://ezme.sh/manual/first-app.html).

Code you run this way has the same access as built-in apps. Run only code
you trust.

## Write and run a screen

1. Open Menu > Apps > Editor.
2. Type this. Indentation is optional.

```lua
local ui = require("ezui")
local S = { title = "Hello" }
function S:build(state)
return ui.vbox({ padding = 12 }, {
ui.text_widget("Taps: " .. state.n),
ui.button("Tap", { on_press = function()
self:set_state({ n = state.n + 1 })
end }),
})
end
ui.push(ui.create_screen(S, { n = 0 }))
```

3. Press Alt+S. The path field shows `/sd/scripts/untitled.lua`. Change
   it if you like, keep the `.lua` ending, and press Enter. The status
   line shows "Saved". Without an SD card, save under `/fs/` instead.
4. Press Alt+M and select Run. The Hello screen opens. Press Enter to
   count taps, and Back (the back-arrow key) to return to the Editor.

Run is only in the menu when the file name ends in `.lua`.

`build` returns what the screen shows. `set_state` stores new values and
calls `build` again. Every screen closes on Back unless it handles that
key itself.

## When it fails

The Editor status line shows the result of Run:

- `ok`: the script ran.
- `Parse: ...`: a syntax error, with the line number.
- `Error: ...`: the script stopped with an error.
- `Out: ...`: what the script printed with `print`.

An error inside `build` opens the screen with "This screen hit an error"
and the message. Back closes it.

## Editor keys

- Alt+S: save. Alt+O: open a file by path. Alt+N: new file.
- Alt+Z: undo. Alt+Q: quit.
- Space accepts the suggested Lua keyword when one is shown. Alt+Space
  types a plain space. Alt+Left and Alt+Right change the suggestion.
- Back deletes the character to the left. With the cursor at the start
  of the file it closes the Editor. Unsaved changes are asked about
  first.

There is no Ctrl key on the T-Deck. Use Alt+letter for shortcuts in your
own screens, and never rely on Esc.

## Run from the Terminal

Open Menu > Tools > Terminal. The shell starts in `/fs`.

```text
run /sd/scripts/untitled.lua
```

`run` executes a Lua file and prints what it printed or returned. `ls`,
`cd`, `cat`, `cp`, `mv` and `rm` work on files; `help` lists every
command.

`lua` starts an interactive Lua prompt. A bare expression prints its
value, and variables stay until you leave with `.exit`. Each line must be
complete: there is no multi-line input.

```text
lua> x = 5
lua> x * 2
10
```

Inside the prompt, `ezui`, `services` and `screens` load their modules on
first use, so `ezui.theme.name` works without `require`. In a script file
you need `require("ezui.theme")`.

More to try from the prompt: [Customize from the Terminal](customization.md).
