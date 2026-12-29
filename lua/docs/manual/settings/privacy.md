# Settings -- Privacy

Settings > Privacy gates the signals the device sends to other nodes
about the user's behaviour. v1 covers a single toggle: DM read
receipts.

Changes apply immediately. Each pref persists to NVS, so picks
survive reboots.

## Send DM read receipts

Default off. When on, opening a DM conversation tells the sender that
their message was read -- the receiver emits a short `ack/v1` share
URL through the same DM crypto / flood path the message rode in on.
The word under the sender's message changes from "delivered" to
"read" when the receipt arrives.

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

## Restore screens after a crash

Default on. After a crash, a watchdog reset or a brownout, the device
reopens the screens you had open at once: the menu tab, the focused
row, the open folder, the map view, the reader position and unsent
chat drafts. If the restored screens crash again within about 10
seconds, the next start goes to the Desktop.

After the power switch, the reset button or a flat battery, the
device starts on the Desktop with a "Resume: ..." card. Open it to
get the screens back (without drafts). The card goes away when you
open something else, or after 10 minutes.

A restart from the menu, an update, Power off and the first boot
after new firmware start on the Desktop with no card.

The list of screens is a small file in flash (`/fs/ui_state.txt`).
Drafts and other typed text are kept only in RAM that survives a
crash, never in flash, so they are gone once power is cut. Turning the
toggle off clears both.

## Delivery acks

DMs use MeshCore's protocol-level ACK to confirm delivery; that is
always on. The word under your sent message changes to "delivered"
once the ACK arrives. If none arrives within the retries (about a
minute) it reads "no ack" in amber: the message may still have
arrived. Delivery acks are independent of read receipts: a delivered
message that the recipient never opens stays "delivered" and never
reads "read". [Messages](../messages.md) lists every state.

### Accept late ACKs for

A "no ack" message still changes to "delivered" if its ACK arrives
later, for example when the recipient was away and collects it from
a home node's mailbox. Pick how long to keep listening: 1, 3, 7
(default) or 30 days. The hashes are kept with the message, so
this survives a reboot.
