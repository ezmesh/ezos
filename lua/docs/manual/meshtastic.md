# Meshtastic

Menu > Tools > Meshtastic lets the device listen to a Meshtastic mesh and
exchange text messages with it. ezOS is a MeshCore device, and here
it is a guest on the Meshtastic mesh, not a full Meshtastic node.

The radio can only be on one mesh at a time. While Meshtastic is on,
MeshCore messages are neither received nor sent, and the top bar shows
MT. Stop it to return to MeshCore. Your MeshCore frequency and
modulation are restored.

## Start listening

1. Open Menu > Tools > Meshtastic.
2. Under "Region and preset", pick the region you are in and the preset
   the local mesh uses. The defaults are EU_868 and LongFast.
3. Select Start. The first line shows the frequency in use.

The frequency is worked out the way Meshtastic does it, from the
region, the preset and the name of the primary channel. Received
messages appear under Messages, heard nodes under Nodes with their
name, hop count and signal strength. Messages are kept in memory only
and are gone after a restart. Node names and keys (see Direct messages)
are saved.

## Send a message

- "Send to <channel>" sends to everyone on the primary channel. On the
  default channel that is every Meshtastic user in range.
- Select a node or a received message to send a direct message to that
  node. See Direct messages below.

Messages are limited to 200 characters. Nothing is transmitted until
you send a message: ezOS does not announce itself, does not repeat
other nodes' packets and does not report its position. Before your
first message, and every three hours after, it sends its name once so
others see who is writing.

## Direct messages

Meshtastic encrypts direct messages with the two nodes' public keys,
so a direct message needs each side to have heard the other's node
info first. ezOS has its own Meshtastic key, made the first time it is
needed, and includes it in the node info it sends.

- A node's key is learned from its node info. A node that has not sent
  one yet shows no key. Ask the other person to send a message on the
  channel, or wait for their next node info.
- Before the first direct message to a node, ezOS sends its node info
  to that node and asks for theirs.
- A direct message shows "Direct (PKI)" when it was encrypted with the
  keys, and "Direct (channel key)" when the node's key is unknown and
  the channel key was used instead. Meshtastic 2.5 and later refuses
  channel-key direct messages. Other ezOS devices and older
  Meshtastic firmware accept them.
- A sent direct message shows "delivered" when the node acknowledges
  it, or "refused" with the reason. "node lacked our key, try again"
  means ezOS sends its node info again before your next message.
- The first key heard for a node is kept. If a node later shows up
  with a different key, for example after a factory reset, select
  Clear on the Meshtastic screen. It forgets messages, saved nodes
  and keys.

## Channels

The primary channel is the preset's default channel with the default
key, which is public. "Add channel..." adds a secondary channel as
`name=key`, with the key in base64 as the Meshtastic app shows it.
`AQ==` is the default key. An empty key means no encryption.
Select a secondary channel to remove it.

## Limits

- Text, node names and positions are decoded. Telemetry, waypoints,
  traceroute and other message types are ignored.
- Channel messages have no delivery report.
- Characters outside plain ASCII, including emoji, show as "?".
- Only one frequency is monitored. A mesh that uses a custom frequency
  or a different primary channel name is on another slot.
