# Encrypted SD backups

Open System -> Backup. Insert an SD card and choose Create backup.
Use a unique passphrase of at least 12 characters and type it again to
confirm. The masked prompt uses Alt+D to delete a character; Back cancels.
There is no passphrase hint, saved passphrase, or recovery if forgotten.

The device writes and decrypts a readback copy before reporting success.
Files are `/sd/backups/<time>-<device>-<random>.ezbkp`. Keep another copy
of this encrypted file somewhere safe. The label and creation time are
visible without the passphrase; the contents are encrypted.

A backup contains the identity, contacts, joined channel passwords and
selected display/audio/GPS/map preferences. Wi-Fi credentials, home-node
pairing/counters, OTA tokens, session locks, accessibility hardware flags,
and one-shot state are excluded. Existing values outside the selected
preference list are left alone on restore.

Tracks / assets includes files under `/sd/tracks`, `/sd/wallpapers`,
`/fs/wallpapers`, `/sd/assets`, and `/fs/assets`. Put custom wallpapers in
one of the wallpaper folders. Directories may be four levels deep, with
ASCII letters, digits, spaces, dots, underscores or hyphens in names.
Hidden/traversal paths are rejected. Maps and installed packages are not
included; copy those separately. A recording should be stopped first.

History is optional and off by default. It includes the current DM and
channel histories. Channel history normally lives only in RAM: restored
channel history loads at the next boot and then follows that same rule.
DM history continues using its ordinary persistent storage.

Limits: 64 contacts, 256 asset files, 400 KiB of combined file/history
data, and a 512 KiB serialized bundle. An oversized selection fails
without truncating files. Omit history/assets and copy large files
separately. There is no scheduled backup because the passphrase is not
stored. The two optional switches apply to creation, not restore.

## Restore

Choose Restore from backup, select the identity option, then a file from
`/sd/backups`. The default replaces the destination identity. Select
Keep this device when you only want the other state. Enter the backup
passphrase; review contact/channel/file counts and the overwrite warning.
Back cancels the confirmation without writing anything.

Restore replaces contacts and joined channels, overwrites included
preferences and files, and reboots. Files not in the bundle remain.
Previous versions of overwritten files remain beside them as `.bkp-old`.
The radio stops before any writes. After a power loss or write error it
stays stopped across boots; System -> Backup offers Resume restore.
Reinsert the same SD backup and enter the passphrase to retry with the
original identity choice. Do not remove that backup until restore succeeds.

A wrapped identity stays wrapped inside the backup. Its original identity
passphrase is ALSO required to unlock after restore; the backup passphrase
does not replace it. A plaintext identity restores as plaintext.
Home-node pairing is not migrated: restoring another identity can require
pairing the destination with the home node separately.

## Transfer and lost-device recovery

Ordinary backups leave the source active. Transfer identity is a separate
confirmed action ON THE SOURCE: create and verify a backup, then persist
retirement and stop its radio and home-node admin/mailbox activity.
Retirement survives reboot. After restoring
on a replacement, keep the source retired. Unretire requires a separate
confirmation and reboot; only do it when every replacement using that
identity is powered off.

Recovery from an ordinary backup is allowed when the source is lost or
broken. It cannot retire an unavailable source. If that source is recovered,
keep it powered off: two active devices must not share the same identity.
