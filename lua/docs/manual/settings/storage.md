# Storage

Menu > Settings > Storage shows how much space is used on the
internal flash and on the SD card, what uses it, and how to free
some.

## Read the overview

The Overview section has one line per store, with the share in use.

- Firmware: the size of the running firmware and of its slot.
- Internal files: files on the internal flash.
- SD card, when one is inserted.
- Settings: the small store that holds settings, contacts, keys and
  the Wi-Fi network.
- Internal RAM and PSRAM: free memory and the largest free block.
  With less than about 20 KB of internal RAM free, Wi-Fi downloads
  can fail.
- Lua heap: memory used by apps and screens.

Below that, for the internal flash and for the SD card:

- Used, total and free space.
- The space taken by direct message history, channel history (one
  line per channel), maps, GPS tracks, apps, logs, the node list
  and everything else.
- The largest folders.

The numbers come from a scan that runs in the background when you
open the screen. "Measuring storage..." shows while it runs. Select
Rescan to measure again.

## When the flash is full

The device keeps 16 KB of the internal flash free. A save that
would use that reserve fails with an error and writes nothing. The
device keeps running. To free space, delete files in Files, clear
the cache, clear history, or move files to the SD card.

## Clear the cache

Clear cache deletes temporary files, such as decoded wallpapers
left by older firmware. Nothing you made is stored there.

## Clear message history

- Clear DM history deletes every direct message, on the flash and
  on the SD card. The row reads Locked until you have entered your
  identity passphrase.
- Clear, followed by a channel name, deletes the messages of that
  channel.

Both ask first. Deleted messages cannot be brought back.

If the SD card is out while you clear or leave a channel, its older
copy stays on the card. Clear again with the card inserted.

## Which messages are saved

- Direct messages are saved by default.
- A channel is saved only when you turn it on: answer Save when
  asked after joining, or turn on Save history in the channel's
  settings (Alt+M in the channel, then Settings). #Public is not
  saved unless you turn it on.

The newest 50 messages of each conversation are kept on the
internal flash. With an SD card, a longer history goes to the card:
up to 500 messages per direct conversation, and up to the channel's
history limit for a channel. You can take the card out at any time.
The flash copy keeps working, and both are combined when the card is
back.

Saved messages are encrypted with a key made from your identity
key. Someone who takes the SD card cannot read them, and another
device cannot read them either. If you set an
[Identity passphrase](security.md), saved messages appear only
after you unlock.
