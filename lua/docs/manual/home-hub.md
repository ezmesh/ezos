# Home hub

A home hub is a small web server that you run on a computer or a
Raspberry Pi on your home network. Your home nodes send it what they
hear, and it keeps that in a database and shows it in a web page. It is
optional: the T-Deck and the home nodes work without it.

The hub is part of the ezOS source code, not of the T-Deck firmware.
To install one, see [Set up a home hub](home-hub-setup.md), which is on
the website only.

## What it shows

- Channel messages and direct messages (DMs) the home nodes logged,
  with a search over all stored text. You can also send messages from
  the page, through a home node.
- The mesh nodes your home nodes hear: signal, hops, when they were
  last heard, and a map of the ones that share a position.
- The health of each home node: online or offline, firmware, battery
  with an estimate of when it runs out, radio noise, airtime and duty
  cycle.
- Statistics about the mesh around you: active nodes, messages per
  channel, busy hours, which nodes send most.
- Coverage logs you upload from the T-Deck, drawn on a map.

It can also post alerts to a Discord channel, for example when a home
node goes offline or its battery runs low.

## How the parts talk

- A home node pushes messages, heard nodes and statistics to the hub
  over your Wi-Fi. You switch this on per node with the `log` commands.
- The hub asks each node for its status every minute and sends your
  messages through the node's send API. You switch that on per node
  with the `api` commands.
- The T-Deck talks to the hub for one thing: uploading a coverage log
  over Wi-Fi.

What a node can log depends on what it can read. It logs the channels
you added to it and the DMs sent to the node itself or to its extra
identities. It cannot read your own DMs, also not the ones in its
mailbox.

## Upload a coverage log from the T-Deck

A coverage walk writes a log file to the SD card. To put one on the
hub:

1. Connect the T-Deck to the Wi-Fi network the hub is on.
2. Open the Map, press Alt+M and select **Upload coverage log...**.
3. The first time, type the hub's address, for example
   `http://192.168.1.20:8080`, and then the upload token. The token is
   in the file `coverage.token` on the hub.
4. Pick a log. A notification shows "Coverage log uploaded" with the
   number of rows, or "Upload failed" with the reason.

The hub stores rows close to a home node without their position, so
the map on the hub does not show where your home nodes are. The
default distance is 200 m.

## Limits

- The hub is for your home network only. It has no encryption of its
  own, so anyone who can read traffic on your network can read the
  messages. Do not make it reachable from the internet.
- It needs a machine that stays on. A Raspberry Pi 3 is enough.
- Messages are kept for a year by default, then deleted.
