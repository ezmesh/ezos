# Your first app

In this tutorial you write a screen with a counter and a button, run it in
the ezOS simulator, change it, and then run the same file on a T-Deck. The
screen is 14 lines of Lua.

You need a Linux computer with Python 3 and git for the simulator part. On
macOS or Windows, skip steps 2 and 3 and use a T-Deck over USB (step 7). The
[browser simulator](https://ezme.sh/sim/) needs no install, but it cannot
load a file from your computer: you would have to type the code into its
Editor. See [Simulator](simulator.md).

## 1. Get the tools

Clone the repository and install the Python packages of the remote tool:

```sh
git clone https://github.com/ezmesh/ezos.git
cd ezos
python3 -m pip install -r tools/remote/requirements.txt
```

`tools/remote/ez_remote.py` is the tool you use in every later step. It
sends Lua, keys and screenshot requests to a running ezOS, in the simulator
or on a device.

## 2. Build the simulator

The simulator compiles the firmware sources for your PC. It needs a C++17
compiler, the SDL2 development files (`libsdl2-dev` on Debian and Ubuntu)
and the libraries PlatformIO downloads for the firmware.

```sh
python3 -m pip install platformio
pio pkg install -e t-deck-plus
make -C tools/sim
```

The result is `tools/sim/build/native/ezos-sim`. If the build cannot find
SDL2, read the prerequisites in the
[simulator README](https://github.com/ezmesh/ezos/blob/main/tools/sim/README.md).

## 3. Start the simulator

A new state directory starts in the first-boot wizard. Mark the wizard as
done, then start the simulator with a remote-control port at `/tmp/ezsim`:

```sh
cd tools/sim
./build/native/ezos-sim --data sim-data --exit-after 3000 \
    --lua "ez.storage.set_pref('onboarded', '1')"
./build/native/ezos-sim --data sim-data --remote-pty /tmp/ezsim
```

The first command prints boot log lines and exits after 3 seconds. The
second opens a window with the ezOS Desktop and prints:

```text
[sim] remote control: python tools/remote/ez_remote.py /tmp/ezsim
```

Leave it running. In a second terminal, in the repository root, check the
connection:

```sh
python3 tools/remote/ez_remote.py /tmp/ezsim
```

```text
T-Deck connected!
```

## 4. Write the screen

Save this as `counter.lua` in the repository root:

```lua
local ui = require("ezui")

local Counter = { title = "Counter" }

function Counter:build(state)
    return ui.vbox({ gap = 8, padding = 12 }, {
        ui.text_widget("Count: " .. state.count),
        ui.button("Add one", { on_press = function()
            self:set_state({ count = state.count + 1 })
        end }),
    })
end

ui.push(ui.create_screen(Counter, { count = 0 }))
```

`Counter` is a screen definition: a table with a title and a `build`
function. `build` returns what the screen shows for the current state. The
last line creates a screen with `count = 0` and puts it on top of the
Desktop.

## 5. Run it

Send the file to the simulator:

```sh
python3 tools/remote/ez_remote.py /tmp/ezsim -f counter.lua
```

```text
null
```

`null` is the return value of the script. The simulator window now shows
the Counter screen with `Count: 0` and a focused **Add one** button.

Press Enter in the simulator window twice. The text changes to `Count: 2`:
`set_state` stores the new count and ezui calls `build` again.

You can also press keys and look at the screen from the terminal:

```sh
python3 tools/remote/ez_remote.py /tmp/ezsim -k enter
python3 tools/remote/ez_remote.py /tmp/ezsim -s counter.png
```

```text
Sent key: enter
Taking screenshot...
Saved: counter.png
```

Press Backspace in the simulator window to leave the screen. On the T-Deck
this is Back (the back-arrow key). You did not write code for it: every
ezui screen closes on Back unless it handles the key itself.

A mistake shows up in one of two places. A syntax error stops the script
before anything opens, and the tool prints it with the line number. With
`local Counter = = {` on line 3:

```text
Error: Lua execution failed: remote:3: unexpected symbol near '='
```

An error inside `build`, such as `ui.buton` instead of `ui.button`, opens
the screen with this text in place of your content. Press Back to close it:

```text
This screen hit an error
Stage: build
remote:8: attempt to call a nil value (field 'buton')
```

## 6. Change it

Add a second button after the first one, inside the same list:

```lua
        ui.button("Reset", { on_press = function()
            self:set_state({ count = 0 })
        end }),
```

Make sure the Counter screen is closed (the Desktop is showing), then run
the file again:

```sh
python3 tools/remote/ez_remote.py /tmp/ezsim -f counter.lua
```

The screen now has two buttons. Press Enter a few times, press the Down
arrow to move the focus to **Reset**, and press Enter. The count returns
to 0.

Each run pushes a new screen. If you run the file while the old Counter is
still open, the new one opens on top of it and Back returns to the old one.

## 7. Run it on a T-Deck

Connect the T-Deck with a USB cable that carries data and run the same
command with the serial port instead of `/tmp/ezsim`:

```sh
python3 tools/remote/ez_remote.py /dev/ttyACM0 -f counter.lua
```

The port is `/dev/ttyACM0` on most Linux systems, `/dev/cu.usbmodem...` on
macOS and `COM3` or similar on Windows. If the device has a lock screen
PIN, unlock it first. [Remote control (USB and Wi-Fi)](remote-control.md)
covers the port, permissions and Wi-Fi.

Without a computer connection, copy `counter.lua` to a `scripts` folder on
the SD card and run it from the device:

1. Open **Menu > Apps > Editor**.
2. Press Alt+O. The path field shows `/sd/scripts/`. Type `counter.lua`
   and press Enter. The file opens.
3. Press Alt+M and select **Run**. The Counter screen opens. Back returns
   to the Editor, where the status line shows `ok`.

## Next steps

- [Build screens with ezui](ezui.md) explains state, layout, keys, dialogs
  and timers.
- [Build and publish a package](packages.md) turns `counter.lua` into an
  app with its own Menu entry.
- [Use services and Lua modules](lua-modules.md) covers contacts,
  notifications, the message bus and background work.
- The [Lua API reference](../api/) lists every function.
