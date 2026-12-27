# Settings -- Home node

A home node is a small LoRa board (Heltec Wi-Fi LoRa 32 V3) running the
ezOS home-node firmware. It repeats mesh traffic, serves MeshCore apps
over Wi-Fi, and keeps your DMs while you are away. This screen pairs
your T-Deck with one or more home nodes and manages them.

The screen opens on the list of paired nodes. Each line shows the
node's address, your role on it (owner or admin), stored messages and
LAN link peers. Select a node to manage it; Back returns to the list.
**Refresh all** asks every node for its status, **Collect from all**
fetches stored DMs from every node you own.

Open it from Menu > Settings > Home node.

MeshCore apps and `meshcli -t <ip>` reach the node over TCP port 5000.
That protocol has no password, so the server is off until you turn it
on: type `companion on` on the node's serial console (or send the owner
command `companion on`). It then accepts connections from private LAN
addresses only. `companion off` turns it off again.

## Pairing

1. Put the home node on your Wi-Fi (serial: `wifi <ssid> <pass>`), or
   keep the T-Deck within radio range of it.
2. Choose **Add a home node**, then **Find home nodes**. The T-Deck asks over the LAN and the
   mesh. If the LAN search finds nothing, choose **Enter LAN address**
   and type the node's IP (shown on its screen).
3. Select the node. Both the T-Deck and the node's screen show a
   6-digit code. The code is new for every pairing attempt: the T-Deck
   and the node each add a random number, and neither can pick the
   code. If the two codes differ, do not accept.
4. If the codes match, press the **PRG** button on the node (or type
   `pair ok` on its serial console). The T-Deck shows "Paired".

A new node accepts a pairing request at any time, but only you can
accept it, at the node. Once paired, more devices can pair only after
someone opens the pairing window on the node: press PRG once (or type
`pair`), then pair within 2 minutes. The first device paired is the
owner; later devices and PC keys are admins. A node holds at most 8
keys. An owner can make other keys owners too (see Admins below). Nodes you are already paired with show "yours" in the search
results.

## What you can do once paired

- **Status**: packets heard and sent, known nodes, last signal, LAN
  link peers and Wi-Fi address.
- **Battery**: charge of the node's LiPo in percent and millivolts,
  and whether it is charging, discharging or full (held up by USB).
  The list shows the percentage too. When a node drops to 20 % or
  below and is not charging, the T-Deck posts a notification once
  (pref `hn_batt_low` changes the threshold). The node reads the
  battery once a minute; on its serial console `batt` prints the
  reading, and `batt ctrl high|low|auto` sets the divider switch level
  if the automatic detection picks the wrong one for your board
  revision.
- **Firmware**: the node's build, for example `0.1.2+c060838`, next to
  this T-Deck's when they differ. "older build without a version" means
  the node runs firmware from before version reporting: update it. The
  node also shows its build on the OLED for 15 seconds after boot and in
  the `status` and `version` UART commands.
- **Repeat**: turn mesh repeating on or off.
- **Mute RF receive** (owner only): bench aid; the node ignores
  everything it hears over the radio.
- **TX power** (owner only): -9 to 22 dBm. Saved on the node.
- **Collect now** / **Sync contacts**: see Mailbox below.
- **Admins**: "Show admin list" lists every key on the node with its
  role: owner (primary), owner or admin. An owner can select a key to
  make it an owner or an admin, make an owner the primary owner, or
  remove it. The node refuses to remove or demote its last owner.
- **Reboot node** (owner only), **Unpair** (owner only: the node forgets every admin
  key, including other devices, and every stored message), **Forget
  locally** (this T-Deck stops using the node; the node keeps its admin
  list).

The node also answers coverage-walk pings from you, your admins and
your synced contacts (see Maps -> Coverage walk).

Renaming the node and changing its LAN link secret are owner-only too.

Commands are encrypted and authenticated with your device's identity
key and cannot be replayed. On Wi-Fi the T-Deck tries the LAN first. If
the node does not answer within about 1.5 seconds (you are on another
network, such as a phone hotspot), the same command goes over the mesh,
which is slower. The node runs a command only once, even when both
copies arrive. After a LAN miss the T-Deck uses the mesh straight away
for 5 minutes, then tries the LAN again. Without Wi-Fi it uses the mesh.
Replies say which way they came: "(via LAN)" or "(via mesh)", and the
node's detail line shows "last via LAN" or "last via mesh".

Long replies (the full status text, the admin list) come over the mesh
in several packets of up to 168 bytes, at most 16. Packets that do not
arrive are asked for again. A node with older firmware sends one packet
and answers longer replies with "reply too large for the mesh".

## Firmware update

The node can update itself over Wi-Fi from the same release channels as
the T-Deck (main or test, default test). The detail screen shows the
node's update state under **Firmware update**:

- **Check for update** makes the node fetch the signed release
  manifest. "Update available" names the newer build.
- **Update now** installs it. The node downloads the image while it
  keeps repeating, shows the progress on its OLED, checks the image
  against the signed manifest and reboots into it. A dropped download
  resumes where it stopped.
- If the new build does not start, or the node does not have its radio
  and Wi-Fi back within 10 minutes, the node returns to the previous
  build on its own. The detail screen then says "last update rolled
  back".

Only the owner can check and install updates; admins see the state.
On the node's serial console the same commands are:

- `update` -- show the state
- `update check [main|test]` -- check a channel
- `update now [main|test] [force]` -- install; `force` also installs a
  build that is not newer (or cannot be compared, like a local build)
- `update now [main|test] allow-downgrade` -- install a build older than
  the newest one this node has run. Without it the node refuses: it
  remembers the build time of the newest firmware it confirmed and
  refuses anything built earlier, even with `force`.
- `update channel main|test` -- set the default channel (saved)
- `update auto on|off` -- check once a day (saved, off by default;
  it never installs on its own)

The node only installs images whose manifest is signed with the ezOS
release key, so a network attacker cannot push their own firmware.

## Mailbox

While you are away, the node stores DMs addressed to its primary owner
from that owner's contacts. A node with several owners keeps the mail of
one of them, the primary owner: the first device paired, unless an owner
picks another one under Admins (doing so clears the stored mail).
Contact sync, check-ins and Collect run on the primary owner's T-Deck.
Other owners can collect to read the stored list, but can't delete it.
On nodes where you are an admin, mailbox actions are skipped. It only ever sees the encrypted message, never its text.

- The T-Deck sends the node a list of your contacts' 1-byte hashes when
  you pair and whenever your contacts change. Nothing secret is sent.
- While the T-Deck is on the home Wi-Fi it checks in every 5 minutes.
  Check-ins only use the LAN: on another Wi-Fi the node does not hear
  them, so it keeps treating you as away.
  When Wi-Fi drops it tells the node "away" over the mesh. If the node
  hears nothing from the T-Deck for 15 minutes it treats you as away.
- If Wi-Fi "Turn off when idle" switches Wi-Fi off, the T-Deck does not
  send "away" (you have not left), but the check-ins stop, so after 15
  minutes the node starts keeping your DMs anyway. You still get them
  over LoRa while you are in range; the node's copies are collected
  and dropped as duplicates the next time Wi-Fi is on.
- When you come back on Wi-Fi and the node holds messages, the T-Deck
  collects them, shows them as normal DMs and sends the delivery
  confirmation to each sender. Then the node deletes them.
- **Collect now** fetches them by hand, also over the mesh (one message
  per request over the mesh, three over the LAN).
- Up to 512 messages are kept for at most 7 days; the oldest are
  dropped first.
- Home nodes linked on the same LAN share stored messages. The T-Deck
  collects from every node it owns, shows each message once, and tells
  each node to delete it.
- If the LAN between two linked nodes is down for 5 minutes or more,
  they keep sharing stored messages and deletions over the mesh
  instead, a few packets a minute. When the LAN comes back they compare
  lists, so nothing is lost or stored twice. The node's `link mesh off`
  command turns this off.

Senders using stock MeshCore may show the message as failed, because
their app stopped waiting before you collected it.

## Weather

The node can fetch an hourly forecast over its Wi-Fi and pass it to
paired devices on request; see Tools > Weather. The owner sets the
place (rounded to about 11 km) from the Weather screen or with
`wx loc <lat> <lon>` on the node's USB console.

## LAN log and send API

The node can push the messages it can read to a server on your home
network (a small script, Home Assistant, n8n), and that server can send
messages back through the node. Both are off until the owner turns them
on, and both only talk to private LAN addresses (10.x, 172.16-31.x,
192.168.x). Set them up on the node's USB console or as owner admin
commands. Tokens are stored on the node and never shown again.

Channels on the node:

- `chan` lists them. `chan add <name> <32 hex key>` adds a private
  channel with the key your T-Deck uses; `chan add #name` uses the
  MeshCore hashtag key. `chan del <name>` removes one. Public stays.

Extra identities (up to 4): contacts of their own, for example a
"logbot", hosted on the node. The node keeps their keys and never shows
them.

- `ident add <name>`, `ident del <name>`, `ident list`.
- `ident advert <name> now` announces it once, so others can add it as
  a contact. `ident advert <name> <minutes>` repeats that (30 or more;
  0 turns it off, the default).
- DMs to an identity are confirmed like any contact's.

Logging:

- `log url http://192.168.1.10:8000/log` and `log token <secret>`.
- `log channels #mychan,#other` picks the channels to log. `*` means
  every channel except Public; Public is only logged when named.
- `log dms on` also logs DMs to the node and to its identities.
- `log nodes on` also logs the nodes the home node hears: one entry the
  first time a node is heard, then at most one every 5 minutes per node,
  or sooner when its name, role or location changes. Each has the key,
  name, role, signal, hops, path and location.
- `log stats on` also sends statistics every 5 minutes: the radio noise
  floor (lowest, average and highest signal level on the empty channel,
  measured once a second), packets received, sent and relayed, LAN
  traffic, duplicates, bad packets, airtime and duty cycle, the mix of
  packet types, and free memory. Off by default.
- `log on` starts it; `log` shows the state. Messages wait in a small
  queue (32) while the server is down; the oldest go first when it is
  full. While the queue is mostly full, node entries are skipped so
  they do not push out messages.

Each POST is a JSON list of messages with type, channel or identity,
sender, text, time, signal and an id that is the same on every home
node, so a server fed by two nodes can drop duplicates. Every entry has
a number (`seq`) that goes up by one, so the server can tell when it
missed some and ask the node for them (`GET /events` below).

Send API (HTTP port 5003):

- `api token <secret>` (16 or more characters), `api channels #mychan`,
  then `api on`. Public needs `api public on` as well as being listed.
- `POST /send` with `{"identity": "logbot", "to": "<key prefix>",
  "text": "..."}` or `{"identity": "logbot", "channel": "#mychan",
  "text": "..."}` and the header `Authorization: Bearer <secret>`.
- `GET /status` shows the queue depth.
- `GET /events?since=<number>` returns the recent log entries after that
  number, including ones already sent. `GET /nodes` returns the list of
  nodes the home node knows, 16 at a time (`?offset=16` for the next).
- Only the extra identities can send, never the node itself. Three
  messages go out at once, then one every 10 seconds; more get "rate
  limited". Text is cut at 160 bytes.

## Region scope

The home node forwards floods by region (`region` commands). The same
commands work on the serial port and as admin commands, for example
with `tools/home/ezhome.py cmd --host <ip> region`:

- `region` lists the table: `*` (unscoped floods), each region with
  flood allow or deny, and the default scope for packets the node
  sends. Any admin may list; changes need the owner.
- `region put <name>`, `region remove <name>`, `region allowf <name|*>`,
  `region denyf <name|*>`, `region default <name|<null>>` change it.
- `region watch <name>` adds a region the node only recognises in its
  logs (up to 16), without forwarding it. `region watch` lists them,
  `region unwatch <name>` and `region watch clear` remove them.

Logged messages and heard nodes carry the route, the transport code
and the region it matches: a name, `none` (unscoped) or `unknown`. The
statistics count floods as unscoped, known region or unknown code.

## Powerbank keep-alive

Many USB powerbanks switch off when the load stays below about
50-100 mA. A home node with a full battery and Wi-Fi idle draws less
than that, so the bank turns off and the node runs from its own
battery. The `power` command works on the serial port and as an admin
command, for example `tools/home/ezhome.py cmd --host <ip> power`:

- `power` shows the mode (`ka=off`, `ka=on` or `ka=pulse:10/1500`),
  `pwrloss=<n>` and the battery. `pwrloss` counts how often since boot
  the battery went from charging or full to discharging, which is what
  you see when the bank switches off. Any admin may read it.
- `power keepalive off` is the default: no extra load.
- `power keepalive on` keeps Wi-Fi out of power save all the time, a
  steady draw of roughly 90-110 mA (about 60-70 mA more than idle).
- `power keepalive <period_s> [<burst_ms>]`, for example
  `power keepalive 10 1500`, raises the draw to roughly 100 mA for
  `burst_ms` (100-3000, default 1500) every `period_s` seconds (2-600,
  default 10). With 10 s / 1500 ms that adds about 10-12 mA on average.
  Use the shortest burst that keeps your bank on.

Changes need the owner and are saved. The status line shows `ka=` and
`pwrloss=` too. Nothing extra is sent over LoRa or Wi-Fi, and the
radio's timing is not affected.

## Saving power

A node on a battery, a powerbank or a solar panel can sleep while it
waits. Both settings are off by default, are saved, and need the owner:

- `power sleep on` lets the processor sleep between packets. The LoRa
  radio keeps listening and wakes the node the moment a packet
  arrives, so nothing is missed and repeating is as fast as before.
  Wi-Fi stays connected. Requests over Wi-Fi (admin commands, apps,
  the LAN link) are answered up to 0.1 s later. `power sleep off`
  turns it off again.
- `power wifips max` lets the Wi-Fi radio skip beacons. It saves a
  little more, but the node answers the network more slowly and can
  miss broadcasts, so it may take a few tries to reach it. `power
  wifips min` is the default.
- `power stats` shows what the node does: processor load per core
  (`busy=`), the share of time asleep (`slept=`), and what kept it
  awake.

- `power wifi auto 30` switches Wi-Fi off while the battery is below
  30 % and on again at 35 %. `power wifi night 01-07` switches it off
  between 01:00 and 07:00 local time (the node needs the time from the
  network first). `power wifi off` keeps it off until `power wifi on`;
  `power wifi` shows the setting. `power tz <zone>` sets the time zone
  as a POSIX string; the default is central European time.

While Wi-Fi is off the node keeps repeating, answers your T-Deck over
the mesh and keeps and hands over stored DMs over the mesh. Apps over
Wi-Fi, the LAN link, the send API, weather and firmware updates wait
until Wi-Fi is back. Log entries wait too, but only the newest 32 are
kept. The node tells the hub before it switches Wi-Fi off, so the hub
shows "WiFi off" and does not raise an offline alert. After a restart
Wi-Fi always stays on for 3 minutes, so restarting the node is a way
back in if you switched Wi-Fi off by mistake. With Wi-Fi off a
keep-alive burst draws much less and may not keep a powerbank on.

With sleep on, the serial console loses the first characters of a line
typed while the node sleeps. Press Enter first, then type the command:
the node stays awake for 30 seconds after any serial input.

The node does not sleep while it transmits, downloads firmware, or
while a keep-alive burst runs. `power keepalive on` therefore cancels
the saving. A sleeping node draws much less than a powerbank needs to
stay on, so on a powerbank you will usually want sleep together with
`power keepalive <period_s> <burst_ms>`: the node sleeps between the
bursts. The screen turning off after a minute (`oled <seconds>`)
saves power too.

## Advertised position

A home node can put a position in its adverts, so other nodes show it
on their map. By default it sends none. The `loc` command works on the
serial port and as an admin command, for example
`tools/home/ezhome.py cmd --host <ip> loc`:

- `loc` shows `loc none`, or the advertised position rounded to two
  decimals. Any admin may read it.
- `loc clear` stops advertising a position.
- `loc <lat> <lon>` sets it in decimal degrees, up to 6 decimals. The
  node advertises exactly the digits you type, so `loc 52.34 4.97`
  shares a position to about 1 km.

Changes need the owner. After a change the node sends one advert to
its direct neighbours so they pick it up; nodes further away see it
with the next regular advert.
