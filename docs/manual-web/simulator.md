# Simulator

The simulator runs ezOS on a computer. It is built from the firmware's own
C++ sources and the same embedded Lua, against a host layer in place of the
ESP32 hardware, so screens and services behave as they do on the T-Deck.
The radio, Wi-Fi, Bluetooth, audio and firmware updates are not simulated.

There are two builds from one source tree, `tools/sim/`:

- The browser simulator at [ezme.sh/sim](https://ezme.sh/sim/). Nothing to
  install.
- The native simulator, a Linux program with a window. You can drive it
  with the remote tool and run your own Lua files in it.

## Browser simulator

Open [ezme.sh/sim](https://ezme.sh/sim/) and click the screen to give it
the keyboard. The page lists the keys and has a key strip for phones.

It starts in a demo world: 12 made-up nodes around Greenwich Park, a
`#demo` channel, a contact named Juniper that answers direct messages, a
GPS position that walks a loop, and a small bundled map. None of it leaves
the page.

Settings and files in internal storage (`/fs`) are kept in the browser
between visits. The SD card (`/sd`) is reset on every reload.

Options go in the URL:

| Parameter | Effect |
|-----------|--------|
| `?screen=NAME` | Open one screen after boot. See the list below. |
| `?size=480x222` | Panel size in pixels. The default is `320x240`. |
| `?demo=0` | Start without the demo world. |
| `?nosd=1` | Start without an SD card. |
| `?onboarding=1` | Run the first-boot wizard. Only on fresh state, so combine it with `reset=1`. |
| `?reset=1` | Erase the saved state of this browser first. |

Combine parameters with `&`, for example
`https://ezme.sh/sim/?screen=paint&demo=0`.

`screen` accepts `desktop`, `menu`, `messages`, `contacts`, `nearby`,
`calculator`, `clock`, `paint`, `help`, `settings`, `radio`,
`radio-monitor`, `packet-sniffer`, `snake` and `tetris`.

The browser simulator cannot load a file from your computer, and the
remote tool cannot connect to it. To try your own code there, type it into
the Editor (Menu > Apps > Editor), save it with a `.lua` name and choose
Run from the Alt+M menu. For anything longer than a few lines, use the
native simulator or a device.

## Native simulator

### Build

You need a C++17 compiler, the SDL2 development files and Python 3, plus
the libraries PlatformIO downloads for the firmware:

```sh
pio pkg install -e t-deck-plus
cd tools/sim
make
```

This writes `build/native/ezos-sim`. The
[simulator README](https://github.com/ezmesh/ezos/blob/main/tools/sim/README.md)
explains how to build without a system-wide SDL2 package and how to build
the browser version with Emscripten.

### Run

Start it from `tools/sim`:

```sh
make run
```

`make run` keeps state in `tools/sim/sim-data/` and copies the sample SD
card there on first use. A new state directory starts in the first-boot
wizard, like a new device. To skip the wizard, set the pref once:

```sh
./build/native/ezos-sim --data sim-data --exit-after 3000 \
    --lua "ez.storage.set_pref('onboarded', '1')"
```

The options you are most likely to need:

| Option | Meaning |
|--------|---------|
| `--data DIR` | State directory: `DIR/fs` is `/fs`, `DIR/sd` is `/sd`, `DIR/nvs.txt` holds the prefs. Default `./sim-data`. |
| `--size WxH` | Panel size, default `320x240`. |
| `--zoom N` | Window scale, default 2. |
| `--demo` | Run the demo world described above. |
| `--no-sd` | Start without an SD card. |
| `--headless` | No window, for scripts and CI. |
| `--remote-pty LINK` | Accept the remote tool on a pseudo-terminal linked at `LINK`. |
| `--lua CODE` | Run a Lua chunk before exit. Use with `--exit-after MS`. |
| `--screenshot FILE` | Write a BMP of the screen on exit. |

The README has the full table, including scripted key input (`--keys`).

Files you put in `DIR/sd` appear under `/sd` in the simulator. The prefs
file is plain text, one `namespace key type hex-value` line per pref, and
you can edit it while the simulator is not running.

### Keys

| PC | T-Deck |
|----|--------|
| Letters, digits, punctuation | The same characters |
| Left Alt + key | alt + key (shortcuts, Alt+M menus) |
| Backspace | Back (the back-arrow key), and delete while typing |
| Enter, middle mouse button | Enter or trackball click |
| Arrow keys, mouse wheel | Trackball |
| Left mouse button | Touch screen |

Esc, Tab, Delete, Home and End are passed through as well, and Ctrl+key
arrives with the ctrl flag set. The T-Deck has none of those keys, so a
screen must not depend on them.

### Drive it with the remote tool

Start the simulator with `--remote-pty`, then give the link to
`ez_remote.py` where you would give a serial port:

```sh
./build/native/ezos-sim --data sim-data --remote-pty /tmp/ezsim
```

```sh
python3 tools/remote/ez_remote.py /tmp/ezsim -e "return ez.display.get_width()"
```

```text
320
```

The commands in [Remote control (USB and Wi-Fi)](remote-control.md) work
the same way on this link. Without `--remote-pty`, the firmware log is
printed on standard output.

## What is not simulated

| Area | In the simulator |
|------|------------------|
| LoRa radio | Sends complete and nothing is received. With the demo world, its nodes are heard. |
| Wi-Fi, sockets, ESP-NOW, Bluetooth | Reported as off. Other calls return `nil` and an error text. |
| HTTP and firmware update | Not available. |
| Audio and voice | Silent. |
| GPS | No fix, except the walking position of the demo world. |
| Battery | Reads full, except the demo world's 40-minute cycle. |
| USB drive mode, SD format | Refused. |
| Keyboard remapping | Accepted but not applied. |
| Remote control over Wi-Fi | Off. Use `--remote-pty`. |

Timing differs too: a PC is much faster than the ESP32-S3, so a screen
that is smooth in the simulator can still be slow on the device.
