# Remote control over Wi-Fi

Settings > Remote control lets a paired computer on the same network
use the remote tool (`tools/remote/ez_remote.py`) without a USB cable:
screenshots, captured text, keys, Lua and file reads and writes. This is
full control of the device, so it is protected:

- It is off after every reboot. Only you can turn it on, on the device.
- Only computers you paired here can connect. Everything they send and
  receive is encrypted, and recorded traffic cannot be replayed.
- Only addresses on the local network (10.x, 172.16-31.x, 192.168.x,
  169.254.x) are answered. One computer at a time.
- It turns itself off after the idle time (default 30 min), when Wi-Fi
  disconnects and when the device joins another network.
- While it is on, the status bar shows `RC`.

Remote control over USB keeps working as before.

## Turn it on

1. Connect to Wi-Fi (Settings > Wi-Fi).
2. Open Settings > Remote control and switch on "Remote control over
   Wi-Fi". The line below shows the address, for example
   `192.168.1.20:5003`.

If the identity is passphrase-locked, unlock it first.

## Pair a computer

On the computer, once: `pip install pyserial pillow cryptography`.

1. On the device: Remote control on, then "Pair a host". The device
   waits 2 minutes for a computer.
2. On the computer: `python ez_remote.py --ip 192.168.1.20 --pair`.
   This creates the key file `~/.config/ezremote/key.json` the first
   time. Keep it private: it is what lets that computer in.
3. Both show a 6-digit code. Choose Pair on the device only if the
   codes match; otherwise choose Reject.

Up to 4 computers can be paired. "Paired hosts" lists them by key
fingerprint; select one to forget it.

## Use it

Every remote tool command works with `--ip` instead of a serial port:

    python ez_remote.py --ip 192.168.1.20 -s shot.png
    python ez_remote.py --ip 192.168.1.20 --text
    python ez_remote.py --ip 192.168.1.20 -e "return 1+1"

The test suite runs over Wi-Fi with
`EZ_REMOTE_PORT=192.168.1.20 pytest tools/remote/tests`.

`--logs` works, but `--monitor` (the raw serial stream) is USB only.

## Turn off when idle for

How long the listener stays on without a request: 10, 30 (default), 60
or 120 minutes. The change applies the next time you switch it on.
