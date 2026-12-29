# Home node command reference

Every command of the ezOS home-node firmware (Heltec WiFi LoRa 32 V3),
and the HTTP API it serves on the LAN. For what a home node is and how
to pair one, see [What a home node does](overview.md) and
[Set up and pair a home node](setup.md).

## Ways to send a command

**Serial terminal.** Connect the board over USB and open its serial
port at 115200 baud. Type a command and press Enter. The node answers
with a line that starts with `ok` or `err`. The serial port has no
login: whoever holds the board acts as an owner. With `power sleep on`
the node loses the first characters typed while it sleeps, so press
Enter once before the command.

**Admin command.** A paired device sends the same command line
encrypted, over the LAN (UDP port 5002) or over the mesh. The T-Deck
does this for the controls in Menu > Settings > Home node. From a
computer, use the host tool in the ezOS repository:

```
pip install cryptography
python tools/home/ezhome.py keygen
python tools/home/ezhome.py pair --host 192.168.1.50
python tools/home/ezhome.py cmd --host 192.168.1.50 status
```

`keygen` creates the tool's own key in `~/.config/ezhome/key.json`.
`pair` shows a 6-digit code. Compare it with the code on the node's
screen and press PRG on the node, as when you pair a T-Deck. The host
tool works over the LAN only. `discover` finds nodes on the LAN,
`status` prints a node's status, and `collect [--ack]` lists the stored
mailbox packets and optionally deletes them.

## How to read the entries

Each entry gives the syntax, what the command does, and one line with:

- **From**: `serial`, `admin` or both.
- **Who**: for admin commands, the role that may run it. `any` is any
  paired key. Where reading is open and changing needs an owner, the
  entry says so. On the serial port every command is allowed.
- **Saved**: whether the setting survives a restart.

`<x>` is a value you fill in, `[x]` is optional, `a|b` is a choice.

## Basics

### `help`

```
help
```

Lists the serial commands with a one-line description each.

From: serial.

### `status`

```
status
```

Prints the state of the node: packets received and sent, known nodes,
last signal, uptime, firmware version, Wi-Fi, the companion server, the
LAN link, repeating, TX power, radio settings, relay settings, regions,
paired keys, the spam filter, the mailbox, the update state, the
weather feed, the LAN log, the send API and the extra identities. The
node also prints a one-line `status` every 10 seconds on the serial
port.

From: serial, admin. Who: any.

### `version`

```
version
```

Prints the firmware version, for example `0.1.2+c060838`. The node also
shows it on its screen for 15 seconds after a restart.

From: serial, admin. Who: any.

### `name`

```
name <name>
```

Sets the node's name, 1 to 16 ASCII characters. Other nodes see the new
name with the next advert.

From: serial, admin. Who: owner. Saved: yes.

```
name Attic
```

### `wifi`

```
wifi <ssid> <password>
wifi clear
```

Saves a Wi-Fi network and connects to it. Put double quotes around a
network name that contains spaces. The network name is at most 32
characters and the password at most 63. `wifi clear` forgets the
network. The node never prints the password.

From: serial. Saved: yes.

```
wifi "My network" mypassword
```

### `oled`

```
oled [<seconds>]
```

Sets how long the screen stays on without activity, 0 to 86400 seconds.
0 keeps it on. The default is 60. Without a value it prints the
setting.

From: serial. Saved: yes.

### `reboot`

```
reboot
```

Restarts the node after half a second.

From: admin. Who: owner.

## Pairing and roles

### `pair`

```
pair
pair ok
pair no
```

`pair` opens the pairing window for 120 seconds, the same as one press
of the PRG button. `pair ok` accepts the pairing request that is
waiting, the same as PRG while a code is on the screen. `pair no`
rejects it.

From: serial.

### `admins`

```
admins
```

Lists the paired keys as `primary:<id>`, `owner:<id>` or `admin:<id>`.
The id is the first 16 hex digits of the key.

From: serial, admin. Who: any.

### `admin`

```
admin add <64 hex public key> [owner|admin]
admin role <16 hex id> owner|admin
admin primary <16 hex id>
admin del <16 hex id>
```

Changes the list of paired keys. `add` lists a key without the pairing
steps, as an admin unless you write `owner`. `role` promotes or demotes
a key. `primary` chooses the owner whose DMs the mailbox keeps, and
empties the mailbox. `del` removes a key. The node refuses to remove or
demote its last owner. The list holds 8 keys.

From: admin. Who: owner. Saved: yes.

```
python tools/home/ezhome.py cmd --host 192.168.1.50 admin role 0123456789abcdef owner
```

### `unpair`

```
unpair
```

Forgets every paired key, the contact list of the mailbox and the
stored messages. The node then accepts the next pairing request as its
owner.

From: serial, admin. Who: owner.

## Radio and relaying

### `repeat`

```
repeat on|off
```

Switches repeating of mesh traffic on or off. The default is on.

From: serial, admin. Who: any. Saved: yes.

### `txpower`

```
txpower <dBm>
```

Sets the transmit power, -9 to 22 dBm.

From: serial, admin. Who: owner. Saved: yes.

### `rfmute`

```
rfmute on|off
```

With `on`, the node ignores everything it receives over the radio. It
is meant for tests on a desk with several nodes close together.

From: serial, admin. Who: owner. Saved: yes.

### `pathhash`

```
pathhash [1|2|3]
```

Sets how many bytes of its key the node writes into the path of packets
it originates. The default is 2. Without a value it prints the setting.

From: serial. Saved: yes.

### `txdelay` and `dtxdelay`

```
txdelay [<factor>]
dtxdelay [<factor>]
```

Set how long the node waits before it repeats a flood packet (`txdelay`,
default 0.5) or forwards a direct packet (`dtxdelay`, default 0.3). The
factor is 0 to 2. A higher factor gives other repeaters more time to go
first.

From: serial. Saved: yes.

### `floodmax`

```
floodmax [<all> <unscoped> <advert>]
```

Sets the largest number of hops a flood packet may have travelled for
the node to still repeat it: for all floods, for floods without a
region, and for adverts. Each is 0 to 64. The defaults are 64, 64 and
8.

From: serial. Saved: yes.

### `af`

```
af [<factor>]
```

Sets the airtime factor, 0 to 100. The node limits its own transmit
time to 1/(1+factor) of the time. The default 9 gives 10 %.

From: serial. Saved: yes.

### `loopdetect`

```
loopdetect [off|minimal|moderate|strict]
```

Sets the level of loop detection for flood packets the node would
repeat. The default is `minimal`.

From: serial. Saved: yes.

### `region`

```
region
region put <name>
region remove <name>
region allowf <name|*>
region denyf <name|*>
region default <name|<null>>
region watch [<name>|clear]
region unwatch <name>
```

The node forwards flood packets by region. `region` lists the table:
`*` (floods without a region), each region with flood allowed or
denied, and the default region for packets the node sends itself.
`put` and `remove` add and delete a region. `allowf` and `denyf` allow
or deny forwarding for a region, or for `*`. `default` sets the region
of the node's own floods; type the literal text `<null>` for none.

`region watch <name>` adds a region the node only names in its log,
without forwarding it. The watch list holds 16 names. `region watch`
lists them, `region unwatch <name>` removes one, `region watch clear`
removes all.

From: serial, admin. Who: any to list, owner to change. Saved: yes.

```
region put be
region allowf be
```

### `loc`

```
loc
loc <lat> <lon>
loc clear
```

Sets the position the node puts in its adverts, so other nodes show it
on their map. The default is none. Coordinates are decimal degrees with
up to 6 decimals. The node advertises the digits you type, so two
decimals share a position to about 1 km. `loc` prints the position
rounded to two decimals, or `loc none`. After a change the node sends
one advert to its direct neighbours. Nodes further away see the change
with the next regular advert.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

```
loc 52.34 4.97
```

## Spam filter

The node has the same relay filter as the T-Deck, see
[Spam filter](../spam-filter.md).

### `spam`

```
spam [status|list]
spam mode off|block|allow
spam chan all|none|firsthop
spam name list|add|del <name|prefix#>
spam text list|add|del <phrase>
spam advert <burst> <seconds>
spam src <burst> <per minute>
spam malformed on|off
spam reset
```

`spam` prints the filter state and its counters, `spam list` the block
and allow list. `mode` picks the filter mode. `chan` picks what happens
to channel messages in allow mode. `name` and `text` manage the channel
rules: a sender name (1 to 24 characters, `#` at the end for a name
followed by digits) or a phrase (2 to 32 characters, `*` for any run of
characters, double quotes for whole words). `advert` limits adverts per
node: `burst` adverts, then one per `seconds`. `src` limits packets per
sender. `malformed` drops packets too short to be valid. `reset` zeroes
the counters.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

### `block`, `allow`, `unblock`, `disallow`

```
block <hex> [<hours>]
allow <hex> [<hours>]
unblock <hex>
disallow <hex>
```

Add a node to the block list or the allow list, or remove it. `<hex>`
is a full public key (64 hex digits) or a path hash (2 to 6 hex
digits). With `<hours>` the entry expires; this needs the clock, so
Wi-Fi. The list holds 32 entries.

From: serial, admin. Who: owner. Saved: yes.

## Mailbox

See [Mailbox and weather](mailbox.md). A T-Deck sends these commands by
itself.

### `mbox`

```
mbox
```

Prints the number of stored messages, the capacity, whether the owner
counts as away and the number of contact codes.

From: serial, admin. Who: any.

### `contacts`

```
contacts <64 hex digits>
```

Sets the contact filter of the mailbox: 256 bits, one per possible
first byte of a contact's public key.

From: admin. Who: primary owner. Saved: yes.

### `away` and `back`

```
away
back
```

Tell the node that the owner left or returned. While away, the node
keeps DMs for the owner. Without these commands the node treats the
owner as away after 15 minutes of silence.

From: admin. Who: primary owner.

### `collect`

```
collect [<count>]
```

Returns stored messages, oldest first, 32 at most unless you give a
count. The answer is binary. The host tool's `collect` subcommand
prints it.

From: admin. Who: owner.

### `ack`

```
ack <id> [<id> ...]
```

Deletes stored messages by their 8-digit hex id and tells linked home
nodes to delete them too.

From: admin. Who: primary owner.

## Link between home nodes

### `link`

```
link
link <secret>
link off
link mesh on|off
link lanoff on|off
```

Home nodes with the same secret on the same network find each other and
pass packets over the LAN (UDP port 5001). `link <secret>` sets the
secret, 8 characters or more. `link off` removes it. `link` prints the
state of the link.

When the LAN between linked nodes is down for 5 minutes, they share
stored mailbox messages over the mesh. `link mesh off` turns that off.
`link lanoff on` makes the node act as if the LAN were down, for
testing. It is not saved.

From: serial, admin. Who: owner. Saved: yes, except `lanoff`.

### `companion`

```
companion [on|off]
```

Switches the MeshCore companion server on TCP port 5000 on or off.
MeshCore apps and `meshcli -t <address>` connect to it. That protocol
has no password, so the server is off by default and accepts clients
from private LAN addresses only.

From: serial, admin. Who: owner. Saved: yes.

## Power

See [Run a home node on battery or a powerbank](power.md) for when to
use these.

### `power`

```
power
power stats
```

`power` prints the keep-alive mode (`ka=`), the power-loss counter
(`pwrloss=`) and the battery. `power stats` prints the processor load,
the share of time asleep and the Wi-Fi power-save mode.

From: serial, admin. Who: any.

### `power keepalive`

```
power keepalive off|on
power keepalive <period_s> [<burst_ms>]
```

Extra load to keep a powerbank from switching off. `on` keeps Wi-Fi out
of power save all the time. With a period (2 to 600 seconds) the node
raises its draw for `burst_ms` (100 to 3000, default 1500, shorter than
the period) once per period. The default is `off`.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

```
power keepalive 10 1500
```

### `power sleep`

```
power sleep on|off
```

Lets the processor sleep between packets. The default is `off`.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

### `power wifips`

```
power wifips min|max
```

Sets Wi-Fi modem sleep. `max` saves more and makes the node slower to
reach over Wi-Fi. The default is `min`.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

### `power wifi`

```
power wifi
power wifi on|off
power wifi auto <percent>
power wifi night <HH-HH>
```

Planned Wi-Fi off. `auto` switches Wi-Fi off below a battery level (5
to 90 %) and on again 5 points higher. `night` switches it off between
two hours of local time. `off` keeps it off. `power wifi` prints the
setting. After a restart Wi-Fi stays on for 3 minutes whatever the
setting is. The default is `on`.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

```
power wifi night 01-07
```

### `power tz`

```
power tz [<POSIX TZ string>]
```

Sets the time zone for the night window. The default is
`CET-1CEST,M3.5.0,M10.5.0/3`, central European time. `UTC0` is UTC.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

### `batt`

```
batt
batt ctrl auto|high|low
```

`batt` prints the battery reading. `batt ctrl` sets the level of the
pin that switches the measurement on, for board revisions where the
automatic choice is wrong.

From: serial, admin. Who: any to read, owner to change. Saved: yes.

## Firmware update

### `update`

```
update
update check [main|test]
update now [main|test] [force] [allow-downgrade]
update channel main|test
update auto on|off
```

`update` prints the update state. `check` fetches the signed release
manifest of a channel. `now` installs the release build and restarts.
`force` also installs a build that is not newer or cannot be compared,
such as over a local build. The node remembers the build time of the
newest firmware it ran and refuses anything older, also with `force`,
unless you add `allow-downgrade`. `channel` sets the default channel
(`test` by default). `auto on` checks once a day; it never installs by
itself.

The node installs only images whose manifest carries the ezOS release
signature. If the new build does not start, or radio and Wi-Fi are not
back within 10 minutes, the node returns to the previous build.

From: serial, admin. Who: any to read, owner to change. Saved: channel
and auto.

## Weather

### `wx`

```
wx
wx loc <lat> <lon>
wx off
wx now
```

`wx` prints the state of the weather feed. `wx loc` sets the place for
the forecast, rounded to 0.1 degree (about 11 km). `wx off` forgets the
place and stops fetching. `wx now` fetches at once, at most once a
minute. The node otherwise fetches once an hour from Open-Meteo.

From: serial, admin. Who: any for `wx` and `wx now`, owner for `loc`
and `off`. Saved: yes.

### `feeds` and `feed`

```
feeds
feed wx [<since>]
```

`feeds` prints the feed state. `feed wx` returns the forecast in the
binary form the T-Deck reads, or nothing when it is not newer than
`<since>`.

From: admin. Who: any.

## Channels, identities, log and send API

These commands connect the node to a server on your network, such as a
[Home hub](../home-hub.md). Everything here is off until an owner turns
it on, and the node talks only to private LAN addresses.

### `chan`

```
chan [list]
chan add <name> [<32 hex key>]
chan del <name>
```

Manages the channels the node can read and send on, in slots `ch0` to
`ch7`. Slot 0 is Public and stays. `chan add #name` without a key uses
the MeshCore hashtag key for that name. Any other channel needs the
key your T-Deck uses for it. Keys are never printed.

From: serial, admin. Who: any to list, owner to change. Saved: yes.

```
chan add #hiking
```

### `ident`

```
ident [list]
ident add <name>
ident del <name>
ident advert <name> now
ident advert <name> <minutes>
```

Manages up to 4 extra identities: contacts of their own, hosted on the
node, for example a bot. A name is 1 to 16 characters from `A-Z a-z 0-9
_ . -`. The node keeps their keys and never shows them. `advert <name>
now` announces an identity once, so others can add it as a contact.
With a number of minutes (30 to 10080) the node repeats that; 0 turns
it off, which is the default. DMs to an identity are confirmed like
any contact's.

From: serial, admin. Who: owner. Saved: yes.

### `log`

```
log
log url <url>|clear
log token <token>|clear
log channels <a,b|*|none>
log dms on|off
log nodes on|off
log stats on|off
log on|off
```

Pushes what the node can read to an HTTP server on the LAN.

- `url` is where the node posts, `http://host[:port]/path`. Only
  private LAN addresses are accepted.
- `token` is sent as `Authorization: Bearer <token>`. 1 to 128
  characters without spaces. The node stores it and never shows it.
- `channels` picks the channels to log. `*` means every channel except
  Public. Public is logged only when you name it.
- `dms on` also logs DMs to the node and to its identities.
- `nodes on` also logs the nodes the node hears: one entry the first
  time, then at most one every 5 minutes per node, or sooner when its
  name, role or position changes.
- `stats on` also sends statistics every 5 minutes: radio noise floor,
  packet counters, airtime, duty cycle, packet types, free memory and
  battery.
- `on` starts the log (set the URL first). `log` prints the state.

Each POST is a JSON array of events. Up to 32 events wait while the
server is down; the oldest are dropped first. Every event has a
sequence number (`seq`), so a server can tell that it missed some and
fetch them with `GET /events`. An event also has an id that is the same
on every home node that heard the packet, so a server fed by two nodes
can drop duplicates. The fields are described in
`src/home/lan_api_proto.h` in the repository.

From: serial, admin. Who: owner. Saved: yes.

```
log url http://192.168.1.20:8080/log
log token <token>
log channels #hiking
log on
```

### `api`

```
api
api token <token>|clear
api channels <a,b|*|none>
api public on|off
api on|off
```

Controls the send API, see below. `token` is 16 to 128 characters
without spaces. `channels` lists the channels the API may send to.
Sending to Public needs `api public on` as well as Public in that list.
`on` starts the server (set the token first). `api` prints the state
and the counters.

From: serial, admin. Who: owner. Saved: yes.

## Send API (HTTP, port 5003)

The node serves a small HTTP API on TCP port 5003 once `api on` is set.
It answers clients from private LAN addresses only. Every request needs
the header `Authorization: Bearer <token>`. There is no TLS: anyone who
can read traffic on your LAN can read the token.

### `POST /send`

Sends a message as one of the extra identities. The node itself never
sends through the API.

To a contact, by the first hex digits (4 or more) of its public key:

```
curl -X POST http://192.168.1.50:5003/send \
  -H "Authorization: Bearer <token>" \
  -d '{"identity": "logbot", "to": "a1b2c3d4", "text": "hello"}'
```

To a channel:

```
curl -X POST http://192.168.1.50:5003/send \
  -H "Authorization: Bearer <token>" \
  -d '{"identity": "logbot", "channel": "#hiking", "text": "hello"}'
```

The answer is `{"id":"<8 hex digits>","queued":true}`. Text is cut at
160 bytes. Three messages go out at once, then one every 10 seconds.

### `GET /status`

Returns the transmit queue depth, the log queue depth, the number of
identities, messages sent, the boot counter, the number of known nodes
and free memory, plus the firmware version, the last update result, the
reason of the last restart, the mailbox state, the keep-alive mode, the
power-loss counter and the sleep state.

### `GET /events?since=<seq>`

Returns the log events the node still holds with a sequence number
above `<seq>`, including events it already pushed.

### `GET /nodes?offset=<n>`

Returns the nodes the home node knows, 16 per request, with key, name,
role, signal, hops, age and position. `total` in the answer tells how
many there are.

### Errors

| Code | Meaning |
|------|---------|
| 400 | Bad JSON, empty text, wrong method, or `to` shorter than 4 hex digits |
| 401 | Bad or missing token |
| 403 | Unknown identity, channel not on the node, channel not in `api channels`, or Public not allowed |
| 404 | No heard node matches `to`, several nodes match it, or the path does not exist |
| 429 | Rate limited, or too many wrong tokens (5, then one every 10 seconds) |
| 503 | The node could not queue the message |

The body of an error is `{"error":"<reason>"}`.
