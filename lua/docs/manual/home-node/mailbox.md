# Mailbox and weather

A paired home node keeps the direct messages (DMs) your contacts send
while you are away, and fetches a weather forecast for your T-Deck.
Both need a node you own, see
[Set up and pair a home node](setup.md).

## How the mailbox works

The node sees every packet it hears. While you are away, it
keeps a copy of each DM that is addressed to you and comes from one of
your contacts. It keeps the encrypted packet as it was sent. The node
does not have your key and cannot read the text.

When your T-Deck is back, it collects the copies, shows them as normal
DMs in Messages, and confirms delivery to each sender. Then the node
deletes them.

To know who your contacts are, the T-Deck sends the node a short code
per contact when you pair and whenever your contacts change. The code
is one byte of each contact's public key. No names or full keys leave
the T-Deck.

## When the node treats you as away

- While the T-Deck is on the same Wi-Fi as the node, it checks in every
  5 minutes. You are at home.
- When the T-Deck loses Wi-Fi, it tells the node "away" over the mesh.
- If the node hears nothing from your T-Deck for 15 minutes, it treats
  you as away. This also covers a T-Deck that is switched off.
- After a restart of the node you are away until the T-Deck checks in.

Check-ins use the LAN only. On another Wi-Fi network, such as a phone
hotspot, the node does not hear them and keeps treating you as away.

If the T-Deck turns its own Wi-Fi off to save power, it does not report
"away", but the check-ins stop. After 15 minutes the node starts
keeping your DMs. You still receive them over the radio while you are
in range. The T-Deck drops the node's copies as duplicates when it
collects them.

## Collect messages

Collection starts by itself when the T-Deck is back on the home Wi-Fi
and the node holds messages.

To collect by hand, open Menu > Settings > Home node and select
**Collect from all**, or select a node and then **Collect now**. This
also works over the mesh when you are not at home. Over the LAN the
T-Deck fetches three messages per request, over the mesh one, so a full
mailbox takes a while over the mesh. A long message can be too large
for the mesh. It stays on the node until you collect over the LAN.

**Sync contacts** sends the contact codes again. Use it when messages
from a new contact are not kept.

## Limits

- The node keeps up to 512 messages, and at most 64 from senders that
  share one contact code. When it is full, the oldest go first.
- A message is kept for at most 7 days.
- Only DMs are kept. Channel messages are not.
- Only messages from contacts are kept, and only for the primary
  owner. Other owners can read the stored list but not delete it, and
  admins have no mailbox.
- A sender on another MeshCore app may see the message as failed,
  because that app stopped waiting before you collected it.

## Several home nodes

Home nodes linked on the same LAN share their stored messages. The
T-Deck collects from every node it owns, shows each message once and
tells every node to delete it. When the LAN between two linked nodes is
down for 5 minutes or longer, they share stored messages over the mesh,
a few packets a minute.

## Weather

The node fetches a forecast once an hour over its Wi-Fi and passes it
to paired devices on request, over the LAN or the mesh. The node must
know where you are:

1. On the T-Deck, open Menu > Tools > Weather.
2. Select **Set location from GPS**. Only an owner can do this. The
   position is rounded to about 11 km before it is sent.
3. Wait a minute, then select **Refresh**.

"No forecast yet" means the node has no Wi-Fi or no location. For the
forecast screen, see [Weather](../weather.md).
