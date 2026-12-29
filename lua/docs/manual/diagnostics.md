# Diagnostics

The Diagnostics tab of the menu is hidden until you turn on Developer
mode: open Menu > Settings and select **Developer mode**. The tab
(DIAG) then appears after Settings, with tools to check the radio,
Wi-Fi and the touchscreen. Most of them only listen.

Back (the back-arrow key) leaves each tool.
[Radio monitor](radio-monitor.md) has its own page.

## Signal test

Signal test pings one contact at a fixed interval and charts the
signal strength (RSSI) of each reply over the last 4 minutes. The other
side must be an ezOS device with Signal test open, or your paired home
node.

1. Select **Peer** and pick a contact or your home node.
2. Select **Mode**, see below.
3. Select **Start**. Select **Stop** to end the test.

With two T-Decks, open Signal test on both and pick each other. One of
them sends the pings and shows `initiator` under the chart. The other
answers and shows `responder`.

The line under the chart shows the role, the number of replies, the
last and average RSSI and, on the initiator, the lost pings.

## Signal test modes

- **Direct (no relay)**: a ping every 15 seconds that repeaters do not
  forward. The chart shows the radio link between the two devices.
- **DM (may relay)**: a ping every 60 seconds as a direct message,
  which repeaters can forward. The chart shows the last hop only. The
  pings land in the conversation with that contact. Press P, or Alt+M
  and **Purge test DMs**, to remove them.
- **Flood (path shown)**: a ping that every repeater in the contact's
  region passes on, and an answer that floods back. Under the chart you
  see the hops each way and the repeaters on the path. A name that ends
  in `?` is a guess. Flooding uses much airtime, so there is one ping
  every 30 seconds at most (Alt+M, **Flood interval**, sets 30 to 300
  seconds) and the test stops after 2 hours.

A home node answers flood pings from its owners and admins, and direct
and DM pings also from your contacts.

## Signal test and the coverage log

With **Log coverage (GPS)** on, which is the default, the device that
sends the pings writes each ping with its position to a file in
`/sd/coverage/`. GPS and the screen stay on during the test, so keep
the T-Deck charged. **Also record track** records a GPS track too.

The lines under the buttons show the GPS state. A ping without a fresh
fix is logged without a position. How to read and upload the log is on
the coverage page of the manual.

## Wi-Fi test

Wi-Fi test checks that two T-Decks reach each other over Wi-Fi.

1. On the first device, set **Mode** to Host (start AP) and select
   **Start Host**. It creates the network `tdeck-test`.
2. On the second device, set **Mode** to Join (connect to AP) and
   select **Start Join**.

The joining device sends a packet every second and charts the round
trip time. Lost packets show as red marks at the top. During the test
the device is not on your own Wi-Fi network.

## HTTP test

HTTP test creates the Wi-Fi network `tdeck-http` (password
`tdeckhttp`) and a small web server. Select **Start**, join the
network from a phone or computer, and open the address on the screen.
The page shows uptime, free memory and the node ID.

## Channel sniffer and Packet sniffer

Channel sniffer lists the channels the radio hears traffic on, newest
first: a one-byte channel code, the number of packets, the last signal,
and the channel name if you joined it. You cannot read a channel
without its key.

Packet sniffer lists every packet the radio receives, newest first:
time since the previous one, type, route, signal, size and the first
bytes. It keeps the last 60. Press C to clear the list.

Both start empty each time you open them, and neither sends anything.

## System log

System log shows the end of the log that the device keeps across
restarts. You can also drag a finger to scroll.

| Key | Action |
|-----|--------|
| Up, Down | Scroll one line |
| Alt+Up, Alt+Down | Scroll 12 lines |
| F | Follow the newest line, on or off |
| R | Reload |
| C | Clear the log (asks first) |
| D | Erase a crash report, if there is one |

## Touch test

Touch test draws a ring under each finger, one colour per finger, with
the coordinates. Use it to check that taps land where your finger is.

## Pixel fix (Tools tab)

Pixel fix is on the Tools tab, so it is there without Developer mode.
It cycles through 9 patterns, about 2 seconds each, to clear ghost
images from the display. Right or Space skips to the next pattern,
Left goes back, Back or Q leaves.

Warning: Pixel fix fills the screen with fast-changing colours. Do not
use it if flashing images affect you.
