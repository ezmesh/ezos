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
  node. Current Meshtastic firmware (2.5 and later) refuses these: see
  Limits.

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

- Direct messages only work with old Meshtastic firmware. Since 2.5,
  Meshtastic sends direct messages with public-key encryption, which
  ezOS does not support yet. A current node will not send a direct
  message to ezOS at all (its app reports a missing public key), and it
  refuses the direct messages ezOS sends, which are encrypted with the
  channel key. The message then shows "refused (needs public key)".
  Use the channel instead.
- Text, node names and positions are decoded. Telemetry, waypoints,
  traceroute and other message types are ignored.
- Direct messages you send show "delivered" when the node acknowledges
  them. Channel messages have no delivery report.
- Characters outside plain ASCII, including emoji, show as "?".
- Only one frequency is monitored. A mesh that uses a custom frequency
  or a different primary channel name is on another slot.
