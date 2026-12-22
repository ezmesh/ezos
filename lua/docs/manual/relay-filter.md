# Relay spam filter

When this device repeats (Settings -> Power -> Repeater) it can refuse to
repeat some packets. The filter never hides a message sent to you and never
stops your own messages; it only decides what the repeater passes on.

Open it from Settings -> Radio -> Relay spam filter.

## What a repeater can see

A repeater cannot read DMs or private channels. It sees:

- adverts: the full, signed key of the sender
- DMs, requests and replies: one byte of the sender key and one byte of the
  receiver key (many nodes share each byte)
- channel messages: only the channel; the sender is inside the encrypted part.
  The path shows the first repeater, not the sender.

The filter works with that and nothing else.

## Modes

- Off (default): no lists. The rate limits below still apply.
- Block list: drops adverts from a blocked key, DMs and requests whose sender
  byte matches a blocked node, and floods that a blocked repeater relayed
  first. A sender byte shared with one of your contacts is never dropped.
- Allow list: repeats only what it can tie to an allowed node or a contact:
  adverts from them, and DMs or requests from or to them. Acks, traces and
  other small packets with no sender are always repeated. For channel
  messages pick Relay all (default), Relay none, or First relay allowed
  (repeat when the first repeater on the path is allowed; a message heard
  straight from its sender has no relay yet and is dropped).
  Add all contacts copies your contacts onto the list. With an empty list
  only contacts are repeated, and the screen warns you.

## Block or allow a node

In Contacts, press Enter on a contact and pick Relay filter, or move to a
contact or a heard node and press Alt+M. Block for 1 h, 24 h, 7 days or
permanently, or allow. Timed entries need the clock set. The list holds 32
entries. Select an entry in the settings screen to remove it.

## Rate limits

- Adverts per node (default 4, then 1 per 10 minutes): a node that adverts
  more often is not repeated until it slows down.
- Per sender (default off): repeated packets per sender byte, or per first
  repeater for channel messages.
- Drop malformed packets (default on): packets too short to be valid.

The counters show how many packets were checked and why any were dropped.
Settings are saved in /fs/spam.bin.
