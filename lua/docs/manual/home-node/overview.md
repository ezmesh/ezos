# What a home node does

A home node is a small LoRa board that stays at home, plugged in, and
works for your T-Deck while you carry it around. It runs the ezOS
home-node firmware, not the firmware of the T-Deck, and has no keyboard:
you manage it from the T-Deck or from a computer.

## What it gives you

- A repeater. The node passes on mesh traffic, so your T-Deck and your
  neighbours reach further. A board on a windowsill or in the attic
  usually hears more than a handheld in a pocket.
- A mailbox. While you are away, the node keeps the direct messages
  (DMs) your contacts send you. Your T-Deck collects them when you are
  back. The node stores them encrypted and cannot read them.
- Weather. The node fetches an hourly forecast over its Wi-Fi and hands
  it to your T-Deck, also over the mesh.
- A bridge between home nodes. Two home nodes on the same network pass
  packets to each other over the LAN, so two places with no radio path
  between them still share one mesh.
- A feed for a home hub. The node can send what it hears to a
  [Home hub](../home-hub.md), a small web server on your network.

## When you want one

A home node helps when messages often arrive while your T-Deck is off,
out of range or in a bag, or when your home has poor radio coverage
and a fixed antenna would fix that. If you only use the T-Deck next to
other people with T-Decks, you do not need one.

## What you need

- A Heltec WiFi LoRa 32 V3 board with an antenna for your region. This
  is the only board the home-node firmware supports.
- USB power. A battery or a powerbank works too, see
  [Run a home node on battery or a powerbank](power.md).
- Optional: Wi-Fi. Without Wi-Fi the node still repeats, keeps your
  DMs and answers your T-Deck over the mesh. Weather, firmware updates,
  the bridge between home nodes and the home hub need Wi-Fi.
- A computer for the first installation. There is no web installer for
  the home node yet. See [Set up and pair a home node](setup.md).

## How the T-Deck talks to it

Your T-Deck pairs with the node once. After that, every request is
encrypted and signed with your T-Deck's identity key, so only paired
devices can manage the node.

When the T-Deck is on the same Wi-Fi as the node, requests go over the
LAN, which is fast. Anywhere else they go over the mesh, which is
slower and carries less per request.
The T-Deck chooses by itself and shows which way an answer came.

## Owners and admins

The first device you pair is the owner. Devices paired later are
admins: they can see the node's status and switch repeating on or off,
but they cannot rename, reboot, update or unpair it. A node holds up to
8 keys, and an owner can make other keys owners too.

The mailbox works for one owner only, the primary owner. That is the
first device paired, unless an owner chooses another one.

## Limits

- One T-Deck pairs with at most 8 home nodes.
- The mailbox holds 512 messages for at most 7 days.
- Over the mesh, the node answers slowly and long answers arrive in
  parts. A few functions (firmware update, weather fetch) need the
  node's Wi-Fi.
- Senders who use other MeshCore apps may see a message as failed when
  the node kept it for you, because their app stopped waiting before
  you collected it.

## Next

- [Set up and pair a home node](setup.md)
- [Manage a paired home node](manage.md)
- [Mailbox and weather](mailbox.md)
