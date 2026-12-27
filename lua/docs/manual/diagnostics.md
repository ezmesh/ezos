# Diagnostics

The Diagnostics tab of the menu (DIAG) holds tools for checking the
radio, Wi-Fi and the touchscreen. Most of them only listen. The tab
is hidden until you switch on Settings > Developer mode.
Backspace leaves each tool.

Radio monitor has its own page. Coverage walk is in the Maps page.

## Signal test

Signal test sends a ping to one contact at a fixed interval and draws
the signal strength (RSSI) of each reply over the last 4 minutes. The
other device must run ezOS.

Open Signal test on both devices and pick each other as the peer. Only
one of the two sends pings (the device whose key sorts first, shown as
`initiator` under the chart); the other answers and shows `responder`.
If your device shows `responder`, it waits for the other one.

1. Select Peer and pick a contact.
2. Select Mode to choose how the pings travel:
   - Direct (no relay) -- a ping every 15 seconds that repeaters do
     not forward. The chart shows the direct radio link between the
     two devices.
   - DM (may relay) -- a ping every 60 seconds as a direct message,
     which repeaters can forward. The chart then shows the last hop
     only.
   - Flood (path shown) -- an encrypted ping flooded through every
     repeater in the contact's region scope (the same scope as your
     DMs to them), never along a stored route. The answer floods back.
     Under the chart you see how many hops each way and the repeater
     path, with the likely repeater names (a name ending in `?` is a
     guess: several nodes share that short ID). Flooding uses a lot of
     airtime, so there is one ping every 30 seconds at most; Alt+M,
     Flood interval, sets 30, 60, 120 or 300 seconds. A flood test
     stops itself after 2 hours, and when you leave the screen. Your
     routes for normal DMs to that contact are not changed.
3. Select Start. Select it again to stop.

In Flood mode the device that pressed Start sends the pings; the
other side only answers. Your home node answers too, so you can test
against it without a second T-Deck: it answers flood pings from its
owner and admins (at most one every 10 seconds), and direct and DM
pings also from your synced contacts.

The line under the chart shows the role, the number of replies, the
last and average RSSI and, on the initiator, the lost pings. In DM mode the pings land in the DM
conversation with that contact; press P (or Alt+M, Purge test DMs) to
remove them.

### Coverage log

With **Log coverage (GPS)** on (the default), the device that sends
the pings writes every ping to a file on the SD card, with the
position, the time, the contact, whether a reply came back, the signal
and hops both ways, and the path. The GPS stays on while the test runs,
and the screen stays on as well, so keep the T-Deck charged.

The status lines under the buttons show the GPS state live: the age of
the fix and the number of satellites, or "searching" when there is no
fix. A ping is only placed on the map when the fix is at most 10
seconds old. Pings sent without a fresh fix are still logged, without a
position, and counted in "N pings without a fresh fix". A T-Deck in a
jacket pocket often loses the fix: carry it in an outer pocket or on a
strap, with the top facing up.

Turn on **Also record track** to record a GPS track at the same time
(see Maps). Both stop when you stop the test.

The file is `/sd/coverage/<start time>-<contact>.csv`. On the Map,
Alt+M -> "Coverage log..." shows a saved log as dots; while a test
runs, its dots appear live. See the Maps page for the colours.

## Wi-Fi test

Wi-Fi test checks that two T-Decks can reach each other over Wi-Fi.
It needs two devices.

1. On the first device, set Mode to Host (start AP) and select Start
   Host. It creates the network `tdeck-test` (password `tdeckpass`).
2. On the second device, set Mode to Join (connect to AP) and select
   Start Join.

The joining device sends a packet every second and charts the round
trip time. Lost packets show as red marks at the top of the chart.
While the test runs, the device is not on your own Wi-Fi network.

## HTTP test

HTTP test creates the Wi-Fi network `tdeck-http` (password
`tdeckhttp`) and a small web server. Select Start, join that network
from a phone or computer, and open the URL on the screen (normally
`http://192.168.4.1/`). The page shows the uptime, free memory and
node ID. Select Stop to end it.

## Channel sniffer

Channel sniffer lists every channel the radio hears traffic on, by its
one-byte channel code, newest first. Each row shows the number of
packets, the last signal strength, how long ago it was heard, and the
channel name if you have joined it. You cannot read a channel's
messages without its password; the sniffer shows which channels are
active nearby. The list starts empty each time you open it.

## Packet sniffer

Packet sniffer shows every packet the radio receives: the time since
the previous one, the type (advert, direct message, acknowledgement and
others), the route, signal strength, size and the first bytes. The
newest is at the top, and the last 60 are kept. Press C to clear the
list. The sniffer never sends anything.

## System log

System log shows the end of the log that the device keeps on flash
across restarts.

| Key              | Action                                   |
|------------------|------------------------------------------|
| Up / Down        | Scroll one line                          |
| Alt+Up / Alt+Down | Scroll one page                         |
| F                | Follow on or off (stay at the newest line) |
| R                | Reload now                               |
| C                | Clear the log (asks first)               |
| D                | Clear a crash report, when there is one  |

You can also drag a finger up or down to scroll.

## Touch test

Touch test draws a ring under each finger on the touchscreen, in a
different colour per finger, and shows the coordinates and the touch
controller's ID. Use it to check that the touchscreen works and that
taps land where your finger is.

## Pixel fix

Pixel fix is in the Tools tab, so it is there without Developer mode.

Warning: Pixel fix fills the screen with fast-changing colours and
patterns. Do not use it if flashing images affect you.

Pixel fix cycles through 9 patterns, about 2 seconds each, to clear
ghost images from the display. Right or Space skips to the next
pattern, Left goes back. Backspace or Q leaves.
