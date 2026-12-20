# Settings -- Privacy

Settings -- Privacy gates the signals the device sends to other nodes
about the user's behaviour. v1 covers a single toggle: DM read
receipts.

Changes apply immediately. Each pref persists to NVS, so picks
survive reboots.

## Send DM read receipts

Default off. When on, opening a DM conversation tells the sender that
their message was read -- the receiver emits a short `ack/v1` share
URL through the same DM crypto / flood path the message rode in on.
The sender's chat bubble flips its accent ring to "read" when the
receipt lands.

The ack ride-along has no visible cost on the receiver's side -- no
outgoing chat bubble is created and no extra unread counter advances.
The radio cost is one TXT_MSG per unique inbound message hash that
hasn't been receipted before. The "already receipted" flag is
persisted, so a reboot doesn't re-flood the channel with one ack per
historical message on the next "mark read" tick.

Why default off: read receipts are privacy-sensitive. Some people
don't want their reading habits broadcast, and the airtime cost on
LoRa is non-zero. Per-contact overrides aren't here yet -- they
would naturally live on the contact's detail screen alongside the
notification mute toggle.

## Delivery acks

DMs use MeshCore's protocol-level ACK to confirm delivery; that is
always on. The square on your sent bubble turns the accent colour
once the ACK lands. If none arrives within the retries (about a
minute) it turns amber: "unconfirmed", meaning it may still have
arrived. Delivery acks are independent of read receipts: a delivered
message the recipient never opens never shows the second "read"
square.

### Accept late ACKs for

An unconfirmed message still turns delivered if its ACK arrives
later, for example when the recipient was away and collects it from
a home node's mailbox. Pick how long to keep listening: 1, 3, 7
(default) or 30 days. The hashes are kept with the message, so
this survives a reboot.
