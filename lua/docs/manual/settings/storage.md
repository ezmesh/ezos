# Settings -- Storage

Settings -- Storage shows how much space is used on the internal
flash and on the SD card, and what uses it.

## What it shows

For internal flash and, when one is inserted, the SD card:

- Used, total and free space.
- DM history, channel history (one line per channel), maps, GPS
  tracks, apps (packages), logs, the node store, and everything else.

The numbers come from a scan that runs in the background the first
time you open the screen. Choose Rescan to measure again.

## Clearing history

- Clear DM history deletes every direct message, on flash and on the
  SD card. Not possible while the identity is locked.
- Clear <channel> deletes the messages of that channel.

Both ask first. Deleted messages cannot be brought back.

## Saved message history

Messages are kept across reboots in encrypted files:

- Direct messages are saved by default.
- Channels are saved only when you turn it on: answer Save when asked
  after joining a channel, or use Save history in the channel's
  settings (Alt+M in the channel, then Settings). #Public is not
  saved unless you turn it on.

The newest 50 messages of each conversation stay on the internal
flash. With an SD card inserted, a longer archive goes to the card:
up to 500 messages per DM conversation and up to the channel's
history limit for channels. Removing the card is safe: the flash
copy keeps working, and the next time the card is inserted the
messages from both are combined.

The files are encrypted with a key derived from your identity key.
Someone who takes the SD card cannot read them, and they cannot be
read on another device. If you protect the identity with a
passphrase (Settings -- Security), saved messages appear only after
you unlock.

Removing the SD card while a channel is cleared or left can leave
the older copy on the card; clear it again with the card inserted to
remove it there too.
