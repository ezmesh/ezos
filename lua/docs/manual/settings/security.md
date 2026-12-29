# Identity passphrase

Menu > Settings > Identity passphrase encrypts your identity key
with a passphrase that you type at every boot. The identity key
proves who you are on the mesh and opens your direct messages.

Without a passphrase, the default, anyone with a USB cable can copy
the key from the device and send messages as you.

This is not the [Screen lock](lockscreen.md), which stops someone
from using the device, and not the [Key lock](../input-lock.md),
which stops pocket presses.

## What it protects

- Protected: the identity key, and with it your saved message
  history, which only opens after you unlock.
- Not protected: your node name, contacts, channel passwords and
  other files on the device and the SD card.
- After you unlock, the key is in memory until the next restart.
  Someone who has the unlocked device in hand can use it. Add a
  screen lock against that.

## If you forget the passphrase

There is no recovery. Without the passphrase the key cannot be
read. The only way on is to erase the device with the web flasher
and start with a new identity, which your contacts see as a new
node. Choose a passphrase you will remember, and make
it long. A short one can be guessed by someone who copies the
encrypted key to a computer.

## Set a passphrase

1. Select Set passphrase.
2. Type a passphrase of at least 6 characters, twice.
3. Confirm. The screen shows "Working..." for about a second, then
   "Identity is encrypted."

From the next start on, the device asks for the passphrase before
the mesh starts.

If power is lost while the passphrase is being set, the device
starts without a passphrase on the same identity. Nothing is lost.
Set the passphrase again.

## Unlock at boot

The first screen after a start asks for the passphrase. Until you
enter it, no adverts and no messages are sent, received direct
messages cannot be read, and the unlock screen cannot be closed.

After a wrong passphrase you wait before the next try: 1, 2, 4, 8,
16, 32 and then 60 seconds.

## Change or remove the passphrase

Both rows appear once a passphrase is set and the identity is
unlocked.

- Change passphrase asks for the current passphrase and the new one
  twice.
- Remove passphrase asks for the current passphrase and stores the
  key without encryption again. The device no longer asks at boot.
