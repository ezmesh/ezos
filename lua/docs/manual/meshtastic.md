# Meshtastic

Tools -> Meshtastic lets the device listen to a Meshtastic mesh and
exchange text messages with it. ezOS is a MeshCore device: this is a
guest mode, not a full Meshtastic node.

The radio can only be on one mesh at a time. While Meshtastic is on,
MeshCore messages are neither received nor sent, and the top bar shows
MT. Stop it to return to MeshCore; your MeshCore frequency and
modulation are restored.

## Start listening

1. Open Tools -> Meshtastic.
2. Under "Region and preset", pick the region you are in and the preset
   the local mesh uses. The defaults are EU_868 and LongFast.
3. Press Start. The first line shows the frequency in use.

The frequency is worked out the way Meshtastic does it, from the
region, the preset and the name of the primary channel. Received
messages appear under Messages, heard nodes under Nodes with their
name, hop count and signal strength. Everything is kept in memory only
and is gone after a restart.

## Send a message

- "Send to <channel>" sends to everyone on the primary channel. On the
  default channel that is every Meshtastic user in range.
- Select a node or a received message to send a direct message to that
  node.

Messages are limited to 200 characters. Nothing is transmitted until
you send a message: ezOS does not announce itself, does not repeat
other nodes' packets and does not report its position. Before your
first message, and every three hours after, it sends its name once so
others see who is writing.

## Channels

The primary channel is the preset's default channel with the default
key, which is public. "Add channel..." adds a secondary channel as
`name=key`, with the key in base64 exactly as the Meshtastic app shows
it. `AQ==` is the default key; an empty key means no encryption.
Select a secondary channel to remove it.

## Limits

- Direct messages from nodes that use public-key encryption (most
  current Meshtastic firmware does this for known nodes) cannot be
  read. They are counted as "not readable". Direct messages you send
  are encrypted with the channel key, so anyone with that key can read
  them.
- Text, node names and positions are decoded. Telemetry, waypoints,
  traceroute and other message types are ignored.
- No delivery report is shown for messages you send.
- Characters outside plain ASCII, including emoji, show as "?".
- Only one frequency is monitored. A mesh that uses a custom frequency
  or a different primary channel name is on another slot.
