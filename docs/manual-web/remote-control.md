# Remote control (USB and Wi-Fi)

`tools/remote/ez_remote.py` drives a running ezOS from a computer: it runs
Lua, sends keys, takes screenshots and reads what the screen shows. Use it
to try code without flashing, to script tests and to make screenshots. The
same commands work over USB, over Wi-Fi and on the
[Simulator](simulator.md).

Remote control is full control of the device. Over USB it is always
available to whoever holds the cable. Over Wi-Fi it is off until you turn
it on, and only computers you paired can connect.

## Set up

In a clone of the [ezOS repository](https://github.com/ezmesh/ezos):

```sh
python3 -m pip install -r tools/remote/requirements.txt
```

This installs `pyserial`, `Pillow` (for screenshots) and `cryptography`
(for Wi-Fi).

## Connect over USB

Connect the T-Deck with a data cable and run the tool with the serial
port and no other option:

```sh
python3 tools/remote/ez_remote.py /dev/ttyACM0
```

```text
T-Deck connected!
```

The examples below write `PORT` for the port. On Linux it is usually
`/dev/ttyACM0`; `ls /dev/ttyACM*` lists the candidates. On macOS look at
`ls /dev/cu.usb*`.

Close any serial monitor on the same port first. Two programs on one port
steal each other's bytes.

If the device has a lock screen PIN or an identity passphrase and is
locked, only the connection test, `--info` and `--lock-status` work. Other
commands answer `Locked: unlock first`. Unlock on the device, or run
`ez_remote.py PORT --unlock`, which asks for the PIN or passphrase.
Unlocking this way works over USB only.

## Connect over Wi-Fi

Both the device and the computer must be on the same local network.

1. On the device, open **Menu > Settings > Remote control** and turn on
   **Remote control over Wi-Fi**. The line below the switch shows the
   address, for example `192.168.1.10:5003`. The status bar shows `RC`
   while it is on.
2. Select **Pair a host**. The device waits 2 minutes.
3. On the computer, run:

```sh
python3 tools/remote/ez_remote.py --ip 192.168.1.10 --pair
```

4. Both sides show a 6-digit code. If the codes match, select **Pair** on
   the device. If they differ, select **Reject**.

The first `--pair` creates the key file `~/.config/ezremote/key.json`.
Keep it private: it is what lets that computer in. From then on, give
`--ip 192.168.1.10` where the USB examples give the port.

What to expect from the Wi-Fi link:

- It is off after every reboot, and turns itself off when it has been idle
  for the time under **Turn off when idle for** (10, 30, 60 or 120
  minutes; 30 by default), when Wi-Fi disconnects and when the device
  joins another network.
- Up to 4 computers can be paired. **Paired hosts** lists them by key
  fingerprint; select one to forget it.
- One computer can be connected at a time, and only from a private network
  address (10.x, 172.16-31.x, 192.168.x, 169.254.x).
- The traffic is encrypted, and a recording of it cannot be replayed.
- `--monitor` and `--unlock` are USB only.

## Run Lua

`-e` runs a chunk and prints what it returns as JSON. `-f` does the same
for a file.

```sh
python3 tools/remote/ez_remote.py PORT -e "return ez.display.get_width()"
python3 tools/remote/ez_remote.py PORT -e "return 1 + 1, 'two values'"
python3 tools/remote/ez_remote.py PORT -f counter.lua
```

```text
320
[
  2,
  "two values"
]
null
```

A chunk without `return` prints `null`. A Lua error is printed and the
exit status is 1:

```text
Error: Lua execution failed: remote:1: x
```

One request carries at most 16 KiB of Lua source.

To open a built-in screen, push it by path:

```sh
python3 tools/remote/ez_remote.py PORT \
    -e "require('ezui').push_screen('\$screens/tools/terminal.lua')"
```

`--reload lua/screens/tools/clock.lua` uploads a changed built-in module
and swaps it in without flashing. The upload is removed at the next boot,
so flash the firmware to keep the change.

## Send keys

```sh
python3 tools/remote/ez_remote.py PORT -k enter
python3 tools/remote/ez_remote.py PORT -k m --alt
python3 tools/remote/ez_remote.py PORT -k a
```

```text
Sent key: enter
Sent key: 'm'
Sent key: 'a'
```

Key names: `enter`, `backspace` (Back), `up`, `down`, `left`, `right`,
and a single character for itself. `--alt` and `--shift` add the
modifiers the T-Deck has.

The tool can also send `escape`, `tab`, `delete`, `home`, `end`, `--ctrl`
and `--fn`. The T-Deck keyboard cannot, so a screen that only reacts to
those is unusable on the device. Test Back with `-k backspace`.

## Look at the screen

`-s FILE` saves a screenshot as PNG or BMP. `--crop X,Y,W,H` cuts a
region out of it.

```sh
python3 tools/remote/ez_remote.py PORT -s shot.png
```

`--text` prints the strings drawn in the next frame, top to bottom. It is
faster than a screenshot and you can search the output. `--text --raw`
gives positions and colours:

```text
[
  {
    "x": 12,
    "y": 32,
    "color": 59293,
    "text": "Count: 0"
  },
  ...
]
```

`--primitives` does the same for rectangles, lines and bitmaps.

Both wait for the next frame, and a screen that is not changing draws no
frame: after 2 seconds the tool reports
`Error: Wait frame text failed: Timeout`. Ask for a redraw half a second
ahead, then capture:

```sh
python3 tools/remote/ez_remote.py PORT \
    -e "ez.system.set_timer(500, function() require('ezui.screen').invalidate() end)"
python3 tools/remote/ez_remote.py PORT --text
```

`--info` prints the panel size:

```text
{
  "width": 320,
  "height": 240,
  "cols": 53,
  "rows": 18
}
```

## Status and logs

`--status` prints radio settings, mesh counters and memory. `--nodes`
lists the nodes the device has heard. `--watch "EXPR"` evaluates a Lua
expression every second and prints it when it changes; without an
expression it watches the received-packet count.

`--logs` prints the last 100 lines of the device log; `--lines N`
changes the count. It writes pending lines to `/fs/logs/system.log`
first, so the output is current. When the log service is not running
(for example because `boot.lua` failed), it prints the last Lua error
instead.

```sh
python3 tools/remote/ez_remote.py PORT --logs --lines 20
```

`--monitor` prints the raw serial stream until you press Ctrl+C (USB
only).

## Run the test suite

The tests under `tools/remote/tests` use the same connection. Set the port
or address in `EZ_REMOTE_PORT`:

```sh
EZ_REMOTE_PORT=/dev/ttyACM0 pytest tools/remote/tests
EZ_REMOTE_PORT=192.168.1.10 pytest tools/remote/tests
```

## If it does not connect

| Symptom | Cause and fix |
|---------|---------------|
| `Timeout waiting for response` | The device is still booting, the cable carries power only, or another program has the port open. |
| `Permission denied` on Linux | Your user may not open serial ports. Run `sudo usermod -a -G dialout $USER`, then log out and in. |
| `Locked: unlock first` | The device is locked. See "Connect over USB". |
| Wi-Fi: connection closes at once | Remote control over Wi-Fi is off (it turns off after a reboot and when idle), the computer is not paired, or the identity is still locked. |

The byte format of requests and responses is in the technical note
[Remote control protocol](../remote-control.md).
