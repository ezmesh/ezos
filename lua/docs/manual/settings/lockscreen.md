# Screen lock

Menu > Settings > Screen lock makes the device ask for a PIN or a
passphrase before it can be used. It is off by default.

This is not the [Key lock](../input-lock.md), which has no code and
only stops pocket presses, and not the
[Identity passphrase](security.md), which encrypts your identity
key.

## Set a PIN or passphrase

1. Under Mode pick PIN or Passphrase.
2. Type it under PIN or Passphrase and again under Confirm. A PIN
   is 4 to 8 digits. Type digits as Alt plus a letter: Alt+Q to
   Alt+P are 1 2 3 4 5 6 7 8 9 0.
3. Select Set PIN or Set passphrase. The screen answers "Lockscreen
   enabled."

To remove it, pick Off under Mode and select Turn off screen lock.

## When the device locks

- At every boot.
- When the screensaver starts. The key that ends the screensaver
  brings you to the unlock prompt.
- At once when you press Shift+Alt+K on any screen, or Lock now in
  quick settings.

While locked, keys, trackball and touch go to the unlock prompt
only. Back (the back-arrow key) does not close it. Notifications
still pop up over the prompt.

## Wrong attempts

After a wrong PIN or passphrase you wait before the next try: 1, 2,
4, 8, 16, 32 and then 60 seconds. A restart does not skip the wait.
The count is kept, and the full wait starts again at boot. A
correct entry resets it.

The device never erases itself after wrong attempts.

## Remote control while locked

While the device is locked, the remote-control tool can only see
that the device is there and whether it is locked. Running
commands, keys, screenshots and files are refused. You can unlock
over USB. The tool asks for the PIN or passphrase, and the same
waits apply:

```
python tools/remote/ez_remote.py /dev/ttyACM0 --unlock
```

Unlocking over Wi-Fi is not possible.

## What it does not protect

The screen lock does not encrypt anything. Someone with a USB cable
and enough time can still read the storage of the device, and can
try PINs on a computer far faster than on the device. For that
case, also set an [Identity passphrase](security.md).

If you forget the PIN, flash the device over USB with the web
flasher and tick "Erase entire flash". This also deletes your
identity, contacts, messages and settings.
