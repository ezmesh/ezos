# Set up and pair a home node

This page takes a new Heltec WiFi LoRa 32 V3 board to a home node that
is paired with your T-Deck. For what a home node is, see
[What a home node does](overview.md).

You need the board with its antenna attached, a USB data cable, and a
computer with [PlatformIO](https://platformio.org/) and a serial
terminal.

## Install the firmware

There is no web installer for the home node. The first installation is
a build from the ezOS source code:

```
git clone https://github.com/ezmesh/ezos.git
cd ezos
pio run -e heltec_v3_home -t upload
```

After this first time the node updates itself over Wi-Fi, see
[Manage a paired home node](manage.md).

## Name the node and connect Wi-Fi

1. Open the board's serial port in a terminal at 115200 baud.
2. Type `help` and press Enter. The node lists its commands.
3. Give the node a name:

```
name Attic
```

4. Optional: connect it to your Wi-Fi. Put quotes around a network
   name with spaces.

```
wifi "My network" mypassword
```

5. Type `status`. The line that starts with `wifi` shows the address
   the node got. The node's screen shows it too, after `IP`.

Without Wi-Fi, keep the T-Deck within radio range of the node for the
next part.

## Pair the T-Deck

1. On the T-Deck, open Menu > Settings > Home node.
2. Select **Find home nodes**. With a node already paired, select
   **Add a home node** first. The T-Deck searches the LAN and the mesh
   and lists what answers.
3. If the list stays empty and the node is on Wi-Fi, select **Enter
   LAN address...** and type the address from the node's screen.
4. Select the node. The T-Deck shows a 6-digit code, and the node's
   screen shows "Pair request" with a code.
5. Compare the codes. If they differ, do not accept: select **Cancel**.
6. If they match, press the **PRG** button on the node. The T-Deck
   shows "Paired with" and the node's name.

The code is new for every attempt. The T-Deck gives up with "Pairing
timed out" after 2 minutes.

You can also accept from the serial terminal with `pair ok`, or refuse
with `pair no`.

## Pair more devices

A node that is not paired yet takes a pairing request at any time. Once
it has an owner, open the pairing window first: press PRG once on the
node (or type `pair`). The node's screen shows `PAIR`, and you have 2
minutes to pair the next T-Deck the same way.

The first device is the owner. Later devices are admins until an owner
changes their role, see [Manage a paired home node](manage.md). In the
search results a node you already paired shows "yours".

## Unpair

In Menu > Settings > Home node, select the node, then:

- **Forget locally** removes the node from this T-Deck only. The node
  keeps its list of paired devices.
- **Unpair** (owners only) makes the node forget every paired device,
  also other people's, and delete the stored messages.

If you lost the T-Deck that owns the node, type `unpair` in the serial
terminal. It does the same as **Unpair**.

## If it does not work

- "No home node answered": check that the node is powered, and that
  the T-Deck is on the same Wi-Fi or in radio range.
- The node's screen shows "!RF radio FAILED": the LoRa radio did not
  start. This is a fault of the board or its radio module, not a
  setting.
- The T-Deck says "pairing closed: press PRG on the node or run
  `pair`": the node already has an owner. Open the pairing window.

Every serial command is in the
[Home node command reference](commands.md), which is on the website
only.
