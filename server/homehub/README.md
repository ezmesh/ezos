# Home hub

A small LAN server for ezOS home nodes. It receives the channel messages
and DMs that home nodes push with `log url` / `log on`, stores them in
SQLite, and shows them in a web UI. From the UI you can send messages
back through a node's send API (`api on`, port 5003).

It is one Python file using only the standard library (`sqlite3`,
`http.server`), so it runs on a Raspberry Pi 3 with no extra packages.
Memory use is about 30 MB.

![Channel view](docs/channel.png)

## What it does

- `POST /log` takes the batches the node sends (`src/home/lan_log.cpp`,
  format in `src/home/lan_api_proto.h`): a JSON array of events with
  `Authorization: Bearer <token>`. Each node has its own token, which is
  how the hub knows which node sent a batch.
- Events are stored once per id. The id is the same on every home node
  that heard the packet, so a message heard by two nodes, or a batch the
  node retried, is not stored twice. The UI shows which nodes heard it,
  with RSSI, SNR and hops.
- The node drops a batch from its queue on any 2xx answer and retries on
  anything else. The hub answers 200 only after the batch is committed.
  Items that are not valid events are counted as rejected but still get
  200, so one bad item cannot block the node's queue. A body that is not
  a JSON array gets 400, a wrong token 401.
- The web UI lists channels, DMs per identity and peer, heard nodes,
  home node status (each node's `GET /status`, polled every minute) and
  a search over all stored text. The compose box sends through a node's `POST /send` as
  one of the identities listed for that node. When the node refuses, the
  UI shows its answer, for example `403: channel not in api channels` or
  `429: rate limited`.
- Mentions in the MeshCore format, `@[Name]`, show as `@Name` in the
  accent colour; mentions of your own names have an accent background.
  Clicking one scrolls to that sender's previous message in the same
  channel or DM and outlines it briefly (or says none is loaded). The
  search view has a "Mentions of me" checkbox
  (`GET /api/messages?mentions=1`, combinable with `q`): it lists
  messages that mention any name in `my_names` (comma-separated, in
  `[server]`), any node's `identities`, or a node section name.
  Names are matched without regard to case; an `@[` with no `]` is
  plain text.
- Re-sends: some clients repeat a channel message with one more trailing
  space on the sender name each time. Copies with the same channel,
  sender and text (trailing whitespace ignored) within 30 minutes of the
  first copy are shown as one message with a "sent Nx" badge; clicking
  it lists every transmission with its time and per-home signal.
  `GET /api/messages` returns the first copy with `copies` (`id`, `eid`,
  `ts`, `received`, `seen` of each, oldest first) and the sender name
  stripped. Nothing is deleted. Mention alerts fire once per group, and
  the talkers chart counts sender names with trailing spaces stripped.
- Hidden messages: channel messages that match a sender-name rule or a
  text rule are hidden from the message views and search (they stay in
  the database). Both kinds follow the same rules as the T-Deck.
  - Sender rules: an exact name (`Example75`) or a name ending in `#`,
    which matches that name followed by one or more digits
    (`ExampleSpam#` matches `ExampleSpam984` but not `ExampleSpam` or
    `ExampleSpam9x`). Sender names are trimmed. 1-24 printable ASCII
    characters.
  - Text rules: matched against the message body (the part after
    `name: `). Anywhere in the body by default; `*` stands for any run
    of characters (at most two); `"word"` (quotes around the whole rule)
    matches whole words only. Before matching, the body is lowercased,
    accented Latin-1 letters become their base letter (`é` -> `e`) and
    other non-ASCII characters such as emoji are removed. 1-32 printable
    ASCII characters, at least two besides `*` and spaces.
  - Case-insensitive, at most 32 rules of each kind. DMs and messages
    sent from the hub are never hidden.

  Rules come from `spam_names` / `spam_text` in `[server]` plus rules
  added in the UI (a channel message's "hide" link, or Chan > Hidden
  messages, where UI rules can be removed again). The UI shows how many
  stored messages a rule would hide before saving it. A "Show hidden
  (N)" button shows hidden messages dimmed and tagged. API (`kind` is
  `name` or `text`, default `name`):
  - `GET /api/spam_names` -> `{rules: [{rule, kind, source: "config"|"ui", added}], max}`
  - `POST /api/spam_names/add`, `/remove` and `/preview` with
    `{"kind": "text", "rule": "free*coins"}` (session + `X-CSRF` like
    `/api/send`). Preview saves nothing and returns `{count, senders}`
    (up to 5 sender names). 400 on an invalid rule or when removing a
    `homehub.ini` rule, 404 when removing a rule that does not exist.
  - `GET /api/messages` leaves matching channel messages out; `hidden=1`
    includes them with `hidden: true`. `meta=1` returns
    `{messages, hidden}` instead of a bare list, where `hidden` counts
    the matching messages in the view.

  Text matches are computed in the hub (SQLite cannot fold accents) and
  cached in memory; the first message request after a start or rule
  change scans the stored channel messages once. The hourly sender and
  message counts on the Stats pages still include hidden messages.
- Messages older than `retention_days` are deleted every hour.
- With `log nodes on`, home nodes also push the nodes they hear (see
  [Heard nodes](#heard-nodes)).
- With `log stats on`, home nodes push their radio noise floor and
  traffic counters every 5 minutes (see [Statistics](#statistics)).

## Home node filter and the Homes tab

With two or more home nodes the header shows a filter: **All** plus one
chip per home node, in that node's colour (the same colour on the map
and in every chart). Click a chip to leave that home node out or bring
it back. The choice is kept in the browser (localStorage) and applies to
every page: messages, channels and DMs (only what the selected home nodes
heard), heard nodes, the map, overlap, all Stats pages and the alert
log. The UI sends it as `?homes=a,b` on every API call and the hub
filters by observer; with all selected, counts heard by several home
nodes are merged as before (per hour the highest count). With a filter,
Stats message and active-node counts come from the stored messages and
per-home rollups, so they reach back as far as `retention_days`.

The Homes tab (Alt+4) is one page for the home nodes picked in the
filter: All shows every home node, one chip shows just that one. At the
top a status table has one row per home node: online, offline or "WiFi
off" when the node switched it off on purpose (online = heard
from in the last 15 minutes), firmware version and last OTA result, why
it last started (OTA update, power on, crash, brownout, watchdog; needs
firmware that reports `fw`, `ota` and `reset` in `GET /status`), battery,
an "Est. empty" column (the local time the battery should run out, and
how long until then), LAN link traffic in the last hour, mailbox and open
alerts. Below it, graphs over the chosen window (24 hours to a year)
draw one line per home node, in its colour, on the same chart: noise
floor, duty cycle against the EU limit, receive airtime, packets
received (with the sum) and sent, unique packets heard by the selection
(a packet heard by several home nodes counts once), packets per type,
relayed packets, duplicates, LAN link traffic, battery percent and
voltage, alerts fired and mailbox events. The sidebar links jump to the
sections. Clicking a legend item (or Enter on it) hides or shows that
series; the choice is remembered per chart. Charts zoom and pan on the
time axis inside the loaded window: wheel or pinch zooms, drag pans
(a sideways drag on touch), double-click or "Reset zoom" resets, and on
a focused chart + / - zoom, the arrow keys pan and 0 resets. All charts
of the page share one window. Hovering a chart shows the value of every
series at that time, and the note of a change marker under the pointer;
on a touch screen a tap shows it for a few seconds. Windows up to 3 days use the 5-minute entries, up to 30 days
hourly sums, longer ones daily sums.

The Radio section also has charts of the signal each home node
receives, built from the packets it heard directly (0 hops, not bridged
over the LAN): ADVERT observations and message sightings. Buckets are 5
minutes for a 24-hour window (hourly when that is too sparse), hourly
up to 30 days and daily beyond.

**Reception vs normal** (SNR and RSSI) answers "is this home hearing
better or worse than usual?". A plain median of everything heard moves
whenever the mix of nodes changes: a weak node that shows up for an
afternoon pulls it down, and one chatty node outvotes ten quiet ones.
So the hub compares each packet with what the same home normally hears
from the same node: the median of that node's packets at that home over
the 7 days before the bucket. A node needs at least 5 packets there to
count. Within a bucket each node gets one number (the median of its
packets minus its normal), and the bucket value is the average over the
nodes, weighted by the square root of their packet count but at most 3,
so busy nodes count a little more without taking over. 0 dB means
"normal"; +2 means the nodes heard in that bucket came in 2 dB stronger
than they usually do.

The shaded band is a 90 % interval: the hub redraws the bucket 200
times from its own nodes, picked at random with repeats (a bootstrap),
and the band spans the middle 90 % of those results. Few or disagreeing
nodes give a wide band. With fewer than 3 nodes the bucket has no band
and the line is dotted. The line is smoothed with a Kalman filter: a
bucket with a narrow band moves it, a sparse one is pulled toward its
neighbours (process noise 0.25 dB squared per hour; a bucket without a
band is treated as having a spread of 4 dB per node). The raw bucket
values are the faint dots. Because "normal" is the last 7 days, a
lasting change such as a new antenna shows at full size at first and
fades over a week; the home-vs-home chart keeps showing it. Hover shows
the value, the band and the number of nodes.

**Nodes heard directly** counts the nodes per bucket. Weak packets that
were not received at all cannot be compared, so on a bad day the
reception line looks better than reality: read it together with this
count.

**home-a vs home-b** appears when two or more homes are selected (the
first selected home against each other one). It uses only packets both
homes heard directly, matched by packet id (an ADVERT's key and
timestamp, or the message), and shows the median SNR and RSSI
difference per bucket with a 90 % bootstrap band over the packets.
Above zero means the first home heard the same packets stronger. The
footer gives the median over the whole window. Since both homes heard
the very same transmissions, the sender, its power and the node mix
cancel out.

The pooled per-bucket median with its 10th to 90th percentile band,
and the margin over noise (RSSI minus the noise floor the same home
reported for the same bucket) are under **Raw received signal**, closed
by default. All these charts use a linear axis only and follow the
home filter, the window, legend toggles, zoom and change markers.

### Homes or Stats

- **Homes**: the health of your own home nodes: are they up, what
  firmware, battery, their radio (noise, duty cycle, airtime), what they
  received, sent and relayed, alerts.
- **Stats**: the mesh around them: active and new nodes, messages per
  channel, busy hours, chattiness (who sends what), region scope.

Both follow the header filter.

![Homes tab](docs/homes-overview.png)

![Homes tab, one home node selected](docs/homes-noise.png)

### Antenna and placement changes

The **Changes** section of the Homes tab is for judging an antenna or
placement change on one home node. Record what changed ("home-b: new
868 MHz dipole, moved out of corner"), for which home node and when
(now, or a time you pick); edit or delete it later. Each change shows
as a dashed vertical line in that home node's colour on the noise
floor, packets received and battery charts, and on the signal charts of
a heard node (Heard nodes, pick a node).

Pick a change to see its report: a window before the change against the
same span after it (6 hours, 24 hours, 3 days or 7 days; 24 hours by
default). Until the after window is full the report says "collecting: X
h of 24 h" and compares what there is. It lists, for the changed home
node:

- the noise floor, median of the 5-minute averages before and after;
- signal: for every mesh node it heard directly (0 hops, not over the
  LAN link) in both windows, the median RSSI and SNR before and after.
  The summary is the median of these per-node changes, so a different
  mix of traffic in the two windows does not skew it. The per-node rows
  are under "Per node";
- a control: the same per-node comparison at the other home nodes over
  the same windows. If the whole mesh got louder or quieter (weather,
  a repeater changed), the control moves too; "Relative" is the change
  minus the control;
- nodes heard directly before and after, with the ones gained and lost;
- packets received per hour and unique packets per hour (from traffic
  events).

It says "low confidence" with fewer than 5 nodes heard directly in both
windows or fewer than 20 direct observations in a window. The data it
reads is pruned: heard-node observations after `node_history_days` (30),
5-minute stats after `stats_raw_days` (30, then hourly noise figures are
used) and traffic after `traffic_days` (14), so a report for an older
change loses its signal and unique-packet lines. Changes are stored in the
`changes` table (schema 8).

![Changes report](docs/homes-changes.png)

## Heard nodes

![Heard nodes](docs/mesh-nodes.png)

A home node with `log nodes on` pushes an entry for every ADVERT it
accepts: on the first sighting of a node, then at most once every
5 minutes per node unless its name, role or location changed. The hub
keeps, for every node and every home node that heard it:

- first and last time heard, how often, last and best RSSI / SNR, hops
  and the path (repeater hashes) of the last ADVERT, and whether it came
  over the LAN link instead of the radio,
- a history of observations, kept for `node_history_days` (30).

The Nodes tab (Alt+3) shows:

- **All nodes**: one row per node with each home node's best signal side
  by side. The filter box narrows the table by name, key prefix or role.
  The table only builds the rows on screen, so the browser's find-in-page
  does not search it; use the filter. Arrow up / down move between rows.
- **A node**: each home node's view of it side by side, then the history.
- **Overlap**: for each home node, how many nodes it hears and how many
  only it hears; how many nodes are heard by 1, 2, ... of the N home
  nodes; and the node list, filtered by clicking a bucket or an "only
  heard here" count. Works for any number of home nodes.
- **Map**: nodes that sent a location, on an OpenStreetMap basemap
  (dimmed to match the dark theme). Drag to pan; zoom with the wheel,
  pinch or the +/- buttons; Fit goes back to all shown nodes. The first
  view fits the cluster around your home nodes: positions at 0,0 are
  ignored, and nodes far from the rest are listed below the map with a
  button to include them. Close markers merge into a count bubble below
  zoom 12, and names are only drawn where they don't overlap (home nodes
  first, then recently heard ones); hover a marker for its name, click
  it for details. Tiles are loaded by your browser straight from the
  tile server, only for the area in view, and cached by the browser.
  `map_tiles` in homehub.ini picks the source: `osm` (default), `none`
  (plain grid, nothing loaded from the internet) or your own
  `https://.../{z}/{x}/{y}.png` template. If tiles fail to load, the
  grid is shown instead.
- **Graph**: which repeaters carry the traffic you hear, see
  [Network graph](#network-graph).

![Overlap](docs/mesh-overlap.png)

Message views show which home nodes heard each message, each with its
RSSI, SNR and hops.

### Network graph

![Network graph](docs/mesh-graph.png)

Nodes > Graph draws the mesh as the home nodes see it: who relays for
whom, how often, and which repeaters the rest depends on.

The links come from the paths of heard ADVERTs. A flood packet collects
the hash of every repeater that forwards it, so an ADVERT of node X
heard with path `h1 h2 h3` gives the links X - h1, h1 - h2, h2 - h3 and
h3 - home node; an ADVERT heard directly gives X - home node. The SNR
the home node measured belongs to the last link, so only links into a
home node have a colour for it. Channel messages and DMs are not used:
the hub stores their hop count but not their path. ADVERT copies that
reached a home node over the LAN link are left out as well, since their
path ends at the other home node (which logs it itself).

**Uncertain hops.** A path hash is the first 1 to 3 bytes of a public
key, and with 1-byte hashes several repeaters often share one. The hub
looks up every known repeater or room server whose key starts with the
hash (clients do not forward, so they are never candidates; neither is
the packet's own sender). Repeaters heard inside the window win over
ones that went silent before it. Then:

- one candidate: a solid link;
- n candidates: a dashed link to each of them, each carrying 1/n of the
  packet. A link between two uncertain hops with n1 and n2 candidates
  is drawn for every pair, each with 1/(n1 * n2). At most 16 pairs are
  drawn per link of a path; when there are more, the least recently
  heard candidates are left out and the line above the graph says how
  many paths that happened to;
- no candidate: a small hollow "unknown <hash>" node stands in for the
  repeater. It usually is one whose own ADVERTs the home nodes never
  heard.

A link's packet count is the number of distinct ADVERTs that used it
(an ADVERT heard by two home nodes over the same link counts once), its
weight the sum of their shares.

Uncertain links are not drawn unless you ask for them: they are guesses
and there are many. They appear for the node under the pointer and for
the node in focus, or all at once with **Uncertain links** ticked. Then
**opacity | thickness** picks how the share is shown. With opacity (the
default) an uncertain link is drawn at the opacity of its share, 1/n,
never below 10 % so it stays visible. With thickness it is fully opaque
and only its width, which follows packets / n in both modes, tells it
from a certain link. It stays dashed either way.

**What is drawn.** With every node and link the graph of a busy mesh is
a hairball, so the view starts with the backbone:

- *Chat nodes* (clients and sensors) are not drawn. Each is counted on
  the node it was last heard through: a repeater, or the home node if
  it was heard directly. The count is a small, muted `x3` on the corner
  of that node's marker (not for a single one), and it follows the name
  when the node is under the pointer or in focus; the tooltip lists
  the names. It is written `x3`, not `+3`, so it does not read as a
  hop count.
  Tick **Chat nodes** to draw them as nodes again.
- *Links: busiest 30* draws the 30 links with the most packets, and for
  every node its link towards the nearest home node (the one with the
  most packets, a certain one if there is one), so no node floats
  loose. When that still leaves more than about 150 nodes, the nodes
  without a link of 2, 3, 5 or 10 packets are left out, with the lowest
  of those thresholds that fits; nodes that others need on their way
  to a home node always stay. The line above the graph says how many
  nodes were left out. The other choices are fixed: *all*, or *n+
  packets* (links seen in at least n ADVERTs, and the nodes that have
  one).
- Names are drawn for the home nodes, the bridges and the 8 busiest
  nodes, and only where they do not cover a marker or another name;
  a name moves to another side of its marker before it is skipped.
  Every other name shows on hover or in focus. Unknown hops are never
  named.

Hop counts, bridges and the links of a hovered or focused node always
use all links of the nodes on screen, drawn or not. All settings are
remembered in the browser.

**Reading it.** Marker colour is the role (the legend below the graph
lists them), home nodes have their own colours, size grows with
activity (ADVERTs heard plus packets relayed). Link width grows with
the packet count, link colour runs from red (-10 dB SNR) over amber to
green (+10 dB), grey where no SNR is known. A red ring marks a
**bridge**: a node whose loss would cut other nodes off from every home
node, judged by all links between the nodes on screen. The ring is thin when one node
depends on it and heavy for more; the tooltip gives the number.

Hover a node or link for the details. **Click a node to focus on it**
(tap on a phone): the node, its direct neighbours and one shortest path
to each home node stay bright with their names, everything else fades.
A bar in the corner names the node, **Open** goes to its page and **x**
leaves the focus, as do Esc and a click on empty space. The node's
details (role, hops to each home node, packets, chat nodes behind it)
are listed below the graph. A double click
(on a phone: a second tap on the focused node) opens the node's page
directly. The focus is for the Force and Hops layouts; on the map a
click opens the node.

**Layouts.**

- *Force*: linked nodes pull together, all nodes push each other apart.
  The home nodes are fixed anchors. The layout is computed in the
  browser in slices of a few milliseconds, settles and stops. Positions
  are remembered per node in the browser, so the picture is the same
  after a refresh or a reload and new nodes are placed next to their
  neighbours without moving the rest. Drag a node to pin it where you
  drop it (a dot marks pinned nodes); **Reset layout** forgets all
  positions and pins. The same graph always settles into the same
  picture: starting positions come from the node ids, not from chance.
- *Map*: the nodes that advertise a location, on the same basemap as
  Nodes > Map, with the links between them. Nodes without a location
  and their links are not shown. A home node is on the map only if its
  own ADVERT carries a position; the `lat` / `lon` from homehub.ini are
  never sent to the browser.
- *Hops*: one home node in the middle and a ring per hop count around
  it; nodes that do not reach that home node sit on an outer ring.
  Each node hangs under the neighbour on the ring inside that it
  shares the most packets with (a certain link before an uncertain
  one), and a branch keeps its own slice of the circle. The links of
  that tree are drawn as usual, all other links faintly; uncertain
  links follow the rule above. A ring's distance from the one inside
  grows with the square root of the nodes on it, so a sparse 1-hop
  ring stays small and the crowded outer rings get the room.
  When three or more nodes hang off one relay and have no other drawn
  link, they are drawn as one box with their count (`+14`) and a thin
  line to the relay; hover it for the relay's name, click it to lay
  those nodes out one by one. Opened clusters stay open until you
  switch layout or home node.

- *Hashes*: the paths as heard, without guessing which repeater a
  hash stands for. The home nodes sit in the centre; ring 1 is the last
  hop before a home node (the last hash of the path, since MeshCore
  lists hashes from the origin outward), ring 2 the hop before that,
  and so on. Every ring has 256 slots, one per first byte of the hop
  hash (`00` at the top, clockwise, a label every 16th); for 2- and
  3-byte hashes only the first byte counts. Each distinct path is one
  line from the centre through its slots; its width and opacity grow
  with the log of the adverts that took it, so the main routes stand
  out. A dot marks an occupied slot, sized by the adverts through it.
  Hover or tap a slot (or move between slots with the arrow keys once
  the canvas has focus: left / right along a ring, up / down a ring out
  or in) for the hash, the adverts and paths through it at that ring,
  and every known node whose key starts with that byte, repeaters
  first. The paths through it are drawn in amber. The window and the
  home node filter apply; the other filters do not.

Drag the background to pan; zoom with the wheel, pinch or +/-; Fit
shows everything again.

**Filters.** The window is 1, 7 or 30 days. *Unknown hops* shows or
hides the placeholders; *Chat nodes*, *Links* and *Uncertain links* are
described above. The home node filter in the header applies as on every
page: with one home node selected the graph is built from what that
node heard.

`GET /api/graph?days=1|7|30` returns the nodes, links and counters,
and for the Hashes layout `hpaths` (distinct first-byte paths per home
node with their count, nearest hop first) and `hnames` (the known nodes
per first byte that occurs in them); it
is cached and kept warm like the other rollups.

### Missed events

Pushing is the normal path; the hub only pulls to catch up. Every
pushed entry carries a sequence number and the node's boot counter. When
the number jumps, entries were lost (the node's 32-entry queue overflowed
while the hub was down) or skipped (the node holds back node entries
while its queue is mostly full). The hub then asks the node, on its send
API, for:

- `GET /events?since=<last seq>`: the entries the node still has,
  including ones already sent,
- `GET /nodes`: the node's current node table, which fills in nodes
  whose entries were skipped.

It does the same when a node answers `GET /status` again after being
unreachable, and every `pull_minutes` (15). Pulling needs `api_url` and
the API token, like sending. The Homes tab shows per home node how many
gaps were seen, how many entries were recovered and how many were gone.

## Install

On the Pi (Debian / Raspberry Pi OS with Python 3.9 or newer):

```sh
git clone https://github.com/ezmesh/ezos.git
cd ezos/server/homehub
sudo sh install.sh
```

The first run copies `homehub.example.ini` to
`/etc/homehub/homehub.ini`. Edit it: add one `[node:<name>]` section per
home node, then run `sudo sh install.sh` again. The script:

- creates the `homehub` system user,
- copies the app to `/opt/homehub`,
- creates `/var/lib/homehub` (database and secrets, mode 0700),
- runs `homehub.py init`, which writes a UI password and, for every
  node, a log token and an API token into `/var/lib/homehub/secrets/`
  (one file each, mode 0600). It prints file names, never the values,
- installs and starts `homehub.service`, enabled at boot.

Read the UI password on the Pi with:

```sh
sudo cat /var/lib/homehub/secrets/ui_password
```

Then open `http://<pi address>:8080/` from a device on the LAN.

To replace the UI password, run
`sudo runuser -u homehub -- python3 /opt/homehub/homehub.py -c /etc/homehub/homehub.ini init --rotate-ui`
and restart the service.

## Upgrade

```sh
cd ezos && git pull
cd server/homehub && sudo sh install.sh
```

The config, database and secrets are kept. A newer version adds its
tables to the existing database when it starts; nothing is deleted.
Before it changes the schema, the hub copies the database next to
itself (`homehub.db.v<old schema>-<date>-<time>.bak`, mode 0600) and
logs the name. To keep your own copy as well, stop the service and copy
`/var/lib/homehub/homehub.db` first. Version 3 (statistics) also fills
the new hourly tables from the messages and node history already
stored.

## Statistics

![Stats overview](docs/stats-overview.png)

A home node with `log stats on` pushes one entry every 5 minutes with:

- the **noise floor**: lowest, average and highest RSSI of the empty
  channel, sampled once a second while the radio listens,
- packets received, sent and relayed, packets to and from the LAN link,
  duplicates, packets with a bad CRC and packets that did not parse,
- receive and transmit airtime and the duty cycle (transmit airtime as a
  share of the 5 minutes),
- how many received packets were of each MeshCore type, and free heap,
- the **battery** of the node's LiPo (millivolts, percent and charge
  state), from firmware with battery support.

The Homes tab (Alt+4) shows each node's battery with the time of the
reading and, while it discharges, when it should be empty: in the
status table, as a line per home in the Battery section, and as a dashed
line from the current level to 0 % on the battery chart. The estimate
fits a line to the voltage readings of the last 12 hours since the last
charge, drops readings that sag more than 20 mV below it (taken while
the radio transmits) and fits again. The fitted voltage is the level
shown ("about 28 %"); both ends of the line are turned into percent with
the firmware's LiPo table, and the drain in percent per hour gives the
time left, assuming the load stays the same. No estimate is shown while
charging, when the voltage falls less than 1 mV an hour, or when it
would be more than 30 days out. The fitted level, not a single
reading, decides whether the battery counts as low. A node at or below `batt_low_pct` (default
20 %) is shown in red in the status table and marks the Homes tab. The
battery graphs there plot percent and voltage per home node.

These entries have sequence numbers like the others, so intervals the
hub missed come back with the catch-up described under
[Missed events](#missed-events), as long as the node still has them in
its 32-entry queue (about 2.5 hours of stats alone).

The Stats tab (Alt+5) shows:

- **Overview**: active and new mesh nodes per day. Duty cycle, noise
  floor and packet mix per home node moved to the Homes tab.
- **Traffic**: messages per day per channel (DMs as one series), and
  the busiest hours of the week for messages and for received packets.
- **Chattiness**: ADVERTs per hour per mesh node, with the nodes at or
  above `chatty_per_hour` flagged, and the senders with the most
  messages. A home node reports a node at most once per 5 minutes, so
  12 an hour is the most this can show. An ADVERT heard by two home
  nodes counts once. The rate is taken over the part of the window the
  observing home nodes were sending stats (`log stats on`; a node
  without stats counts from its first report in the window), shown as
  "Over"; under 1 h observed shows "not enough data".
A heard node's page (Nodes tab) also plots its RSSI per home node with
that home node's noise floor, and its SNR with the **margin**: the
RSSI minus the noise floor in the same hour. The history table has the
noise floor and margin of each observation.

![Signal of a mesh node](docs/node-signal.png)

Duty-cycle limit: `radio_mhz` (default 869.618, the MeshCore EU narrow
preset) falls in the EU g3 sub-band, 869.40-869.65 MHz, where the limit
is 10 %. Other sub-bands are 1 % (g1 868.0-868.6, g4 869.7-870.0) or
0.1 % (g2 868.7-869.2); set `radio_mhz` if your nodes use another
frequency.

Storage: the 5-minute entries are kept for `stats_raw_days` (30).
Everything the views need is also summed per hour as it arrives
(per home node, per mesh node and home node, per channel and per
sender) and kept for `stats_days` (365), so the views never scan raw
rows. Views longer than 3 days read the hourly tables.

![Stats on a phone](docs/stats-phone.png)

### Chattiness: who sends what

Stats > Chattiness has one tab per packet kind. Besides ADVERTs per
node, it shows what the home nodes counted from every packet they
first heard over RF (sent with `log stats on`, one batch per 5-minute
interval, header fields only):

- **DMs**, **Requests**, **Responses**: packets per 1-byte source hash.
  The likely node is named when exactly one known node's public key
  starts with that byte; otherwise "one of N" lists the candidates.
- **Requests** also lists anonymous requests (ANON_REQ, logins to
  repeaters and room servers) per sender (exact, the packet carries the
  sender's public key) and per target hash, and flags a sender with 10
  or more per hour to one target as "likely retrying".
- **Channels**: messages per channel, no senders. Channels none of the
  home nodes has are listed by their channel hash.
- **Other types**: PATH, ACK, TRACE, CONTROL and the rest, per home node.
- **Entry repeaters**: the first hop of each flood packet's path (the
  repeater that relayed it first), by packet type.
- **Chatty repeaters**: how often each repeater appears anywhere in a
  path, and what each one transmits itself (own ADVERTs, packets we
  heard from it as the last hop, 0-hop packets).

Every row has a per-hour sparkline for the selected window (24 h to 14
days); the busiest hour is amber when it is at least twice the row's
average. A packet heard by two home nodes counts once (the higher of
their counts per hour), and rates divide by the time the home nodes
were reporting stats, like the ADVERT rates. Kept `traffic_days` (14).

## Discord alerts

The hub can post short alerts to a Discord channel through a webhook.
Open Settings (the bell tab, Alt+7) > Discord alerts to switch alert
types on or off, set thresholds, cooldown and quiet hours, send a test
alert and see the recent alert log.

Set the webhook (Discord: channel settings > Integrations > Webhooks >
Copy webhook URL). On the Pi:

```sh
sudo install -m 0600 -o homehub -g homehub /dev/null /var/lib/homehub/secrets/discord_webhook
sudo nano /var/lib/homehub/secrets/discord_webhook   # paste the URL, save
```

The hub reads the file on every send, so no restart is needed. The URL
is never written to homehub.ini, logged or shown in the UI (only
"Webhook configured"). To send one alert type somewhere else, put
another URL in `discord_webhook.<type>` (for example
`discord_webhook.summary`).

| Type | Default | Fires when |
|------|---------|------------|
| `offline` | on, 15 min | no log push, stats or GET /status from a home node for N minutes; "back online" follow-up. Not raised while the node is inside a WiFi-off period it announced (see below) |
| `reboot` | on | the node's boot counter went up and its firmware version did not change |
| `batt_low` / `batt_crit` | on, 20 % / 10 % | battery at or below the threshold (3 points of hysteresis) |
| `on_batt` | on, 3 reports / 120 min / 4000 mV | the node reports discharging after it was seen charging/full in the past week (external power lost). See below for the three settings |
| `firmware` | on | firmware version changed with a reboot, or the node reports an OTA failed / rolled back |
| `mailbox` | off | the node stored a new DM for the owner while away |
| `mention` | off | a DM to a home node identity, or a channel message with `@[name]` for a my_names / identity / node name (hidden spam excluded) |
| `spam` | off, 30 | more than N hidden channel messages in 10 minutes, with the top matching rule; at most one a day, 6 h cooldown, no "resolved" message |
| `busy` | on, 25 % | a home node's channel busy (rx + tx airtime) averaged over 15 minutes at or above X % |
| `noise` | on, 10 dB | the noise floor of the last 15 minutes is more than N dB above the 24 h median |
| `rpt_new` | on, 1 hop | first ADVERT of a repeater heard at <= N hops |
| `rpt_lost` | off, 24 h | a repeater known for at least 7 days has not been heard for N hours |
| `anon` | off, 10/h | one sender sent N or more anonymous requests (logins) to one target in an hour |
| `lan_link` | on, 15 min | a home node that received LAN link traffic in the past day received none for N minutes, or reports the mailbox mesh fallback |
| `disk` | on, 15 % | free space on the database disk below X % (message includes database size) |
| `summary` | off, 08:00 | daily summary: messages, nodes heard, alerts sent, home node state |

Firmware version, OTA result and mailbox state come from optional
fields in GET /status (`fw`, `ota` = `failed` / `rolled_back`, `mbox` =
`{"n": stored, "away": bool, "fallback": bool}`). Current home node
firmware does not report them yet, so `firmware`, `mailbox` and the
fallback half of `lan_link` stay silent until it does; `reboot` then
cannot tell an OTA restart from a crash.

The home node derives the charge state from the battery voltage trend.
When a charger holds a full cell (a powerbank or solar panel) that trend
is noise, and a node can switch between "discharging" and "unknown"
every few minutes. `on_batt` has three settings against that:

- **reports** (default 3): the node must report discharging in this
  many consecutive stats reports (5 minutes apart, so 15 minutes)
  before the alert fires, and report something else in as many before
  it resolves.
- **re-arm** (default 120 min): after a resolve, the alert cannot fire
  again for this long. A condition still true afterwards is then sent.
- **hold** (default 4000 mV, 0 = off): a cell at or above this voltage
  in all those reports whose voltage fell by less than 10 mV over them
  is treated as still on a charger, and the alert does not fire.

Changes in Settings > Discord alerts are saved as soon as a box is
ticked or a field is left; a notice in the corner says whether the save
worked. Save stores everything again.

A home node can switch its WiFi off on purpose (`power wifi auto <pct>`,
`power wifi night <HH-HH>` or `power wifi off` on the node). Just before
it does, it pushes `{"type":"wifi","state":"off","reason":"night",
"max_s":21600}`; when WiFi is back it pushes `"state":"on"`. The hub
keeps the last one per node. While a node is inside an announced
period the Homes table shows "WiFi off (night)" instead of "offline"
and the offline alert stays quiet. The period ends after `max_s` (the
rest of the night window; 24 hours when the node gave no end, as for
the battery and manual settings) plus 30 minutes, or as soon as the
node is heard again. After that a silent node is offline as usual.

Conditions (offline, battery, busy, ...) post once when they start and a
"Resolved" message when they end. One that returns within the cooldown
(default 30 minutes) is held back until the cooldown ends. In quiet
hours nothing is posted: a condition still true afterwards is posted
then, one-shot alerts are dropped and logged. The hub posts at most
`max_posts` messages per `window_minutes` and waits as long as Discord's
429 `retry_after` asks.

Alerts carry names, short key prefixes (8 hex digits) and numbers. They
never carry message text, coordinates, tokens or full keys; message text
is added to `mention` alerts only with `discord_include_text = yes`.
Discord mentions in names (`@everyone`) are disabled.

## Connect a home node

For a node named `home-a` in `homehub.ini`, on the node's USB console
(115200 baud) or as owner admin commands:

```
log url http://<pi address>:8080/log
log token <contents of /var/lib/homehub/secrets/home-a.log_token>
log channels #mychan
log dms on
log on
```

`log dms on` logs DMs to the node itself and to all its extra
identities. `log nodes on` logs the nodes it hears, `log stats on` the
noise floor and traffic counters. To send from the UI,
and for the hub to catch up after missing entries:

```
ident add hubbot
api token <contents of /var/lib/homehub/secrets/home-a.api_token>
api channels #mychan
api on
```

and set `api_url = http://<node address>:5003` and
`identities = hubbot` in the node's section, then restart the service
(`sudo systemctl restart homehub`). The node's address is on its OLED
and in its `status` output. Give the Pi and the nodes fixed DHCP leases,
or the URLs stop working when an address changes.

Typing the token on the console means it appears in that terminal. The
node never echoes it back in `log` or `api` output.

## Coverage logs

A T-Deck coverage walk writes one CSV per walk to
`/sd/coverage/`. On the T-Deck's coverage list, "Upload to hub" sends a
log to the hub. It needs two prefs on the T-Deck: `hub_url` (for example
`http://pi3.local:8080`) and `hub_cov_tok`, the contents of
`secrets_dir/coverage.token`. `homehub.py init` creates that file (mode
0600) when it is missing and prints its path, never the value.

The upload is

```
POST /api/coverage/upload?name=<file name>
Authorization: Bearer <coverage token>
Content-Type: text/csv

<CSV text, at most 1 MiB>
```

The name must match `[A-Za-z0-9_-]{1,64}.csv`. Uploading the same name
again replaces that log. The answer is
`{"ok": true, "rows": <rows stored>, "stripped": <rows without position>}`;
401 means a bad or missing token, 413 a body over 1 MiB, 400 a bad name
or a file that is not a coverage CSV. Like `/log`, the endpoint needs no
session but only answers clients in `allow`.

Columns are matched by header name. Both the current header
(`time,target,target_name,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,path,up_rssi,up_snr,up_hops,up_path,rtt_ms`)
and the older one without target and path columns are accepted.

Privacy: a row within `coverage_home_radius_m` (default 200 m) of a home
node is stored without its position. Home positions are the `lat` / `lon`
of the `[node:...]` sections, else the position in the node's own
ADVERT, the same ones Stats uses for far nodes. Such rows still count as
ok or lost, they are just not drawn. This happens at upload, so precise
home coordinates never reach the database. Logs uploaded before a home
position was configured are not stripped again: upload them once more.

The Coverage tab lists the logs (target, rows, ok and lost) and draws one
log, or all of them, on the map: green for a reply without repeaters,
amber for a reply through repeaters, red for lost, with better results on
top. Hover a dot for time, mode, signal both ways, hops and path. Home
nodes are not drawn there. Logs are kept until deleted from that page.

## Configuration

See `homehub.example.ini`. The `[server]` keys:

| Key | Default | Meaning |
|-----|---------|---------|
| `bind` | `0.0.0.0` | Listen address |
| `port` | `8080` | Listen port |
| `db` | `homehub.db` | SQLite file |
| `secrets_dir` | `secrets` | Token and password files |
| `retention_days` | `365` | Delete messages, and nodes not heard, older than this |
| `node_history_days` | `30` | Delete node observations older than this |
| `pull_minutes` | `15` | Ask each node for missed entries this often |
| `stats_days` | `365` | Keep hourly statistics this long |
| `stats_raw_days` | `30` | Keep 5-minute statistics this long |
| `traffic_days` | `14` | Keep per-packet attribution (Stats > Chattiness tabs) this long |
| `radio_mhz` | `869.618` | Frequency used to pick the EU duty-cycle limit |
| `chatty_per_hour` | `2` | Flag mesh nodes with this many ADVERTs per hour or more |
| `spam_names` | (none) | Comma-separated sender-name rules whose channel messages are hidden |
| `spam_text` | (none) | Comma-separated message-text rules (no commas inside a rule) |
| `coverage_home_radius_m` | `200` | Coverage-log rows this close to a home node are stored without a position (0 = off) |
| `allow` | private ranges | Client networks; others get 403 |

Relative paths are relative to the config file.

## Security

- LAN only: clients outside `allow` get 403, and the node only pushes to
  private addresses anyway. There is no TLS; anyone on the LAN who can
  read traffic can read messages and the tokens. Do not forward the port.
- The UI needs the password. Sessions are HttpOnly, SameSite=Strict
  cookies; POSTs also need a CSRF token. Ten wrong passwords from one
  address lock it out for 10 minutes.
- Secrets are files in `secrets_dir`, mode 0600, never in the config or
  the repository.
- Message text from the mesh is only ever inserted as text, never as
  HTML, and the page has a strict Content Security Policy.

## Design

The UI uses the ezOS design language: the dark palette and Mint accent
from `lua/ezui/theme.lua`, stepped corners from `lua/ezui/dl.lua` (drawn
by `/box.svg` as 9-slice images, no rounded corners or shadows), the 2 px
accent focus ring and the pixel icons from `tools/icons/pixel_icons.json`
(drawn at their native 16 px). Text uses the system UI font for prose
and the system monospace font for numbers, ids, times and keys, like the
device's word and mono fonts; no web font is downloaded. Charts are
drawn by `app.js` on a canvas at the screen's real pixel size (redrawn on
resize), with axes, bars and bands snapped to device pixels and smooth
data lines; a chart is only painted once it scrolls into view. Each chart has a lin / log switch
above it (or press `l` on a focused chart); counts that span decades
(packets, relays, duplicates, LAN traffic, nodes and messages per day)
start on log, percentages, voltages and dBm on linear. The log axis is
log10(1 + n), so zero stays on the axis. The choice is remembered per
chart, like hidden legend series; nothing
is loaded from the internet. Keys: Alt+1 to Alt+8 switch views, `/` search, `j`/`k` move in
the list, `c` compose, Enter send.

## Performance

The hub is meant to feel quick on a phone while running on a Raspberry
Pi, so the slow paths are kept off the user's wait:

- API answers carry an ETag and the UI's 15 s refresh asks with
  `If-None-Match`. It first asks only whether the answers the open view
  was built from changed; when none did, nothing is rebuilt. The rollup
  answers hold no "computed at" time, so they change only with the data.
- The Homes page takes a new status answer (`/api/homes`, which moves
  with every poll of the home nodes) by replacing the status rows; the
  charts are rebuilt only when the statistics change, every 5 minutes.
- The rollup endpoints (`/api/homes/stats`, `/api/stats`,
  `/api/stats/traffic`, ...) are cached for 30 s. After that the hub
  still answers from the old entry for up to 15 minutes, marks the
  response `X-Stale: 1` and recomputes it on a background thread; the UI
  asks again a few seconds later.
- A warmer thread recomputes what the Homes, Stats and Nodes tabs and
  the network graph open with (3 days, 30 days, 24 hours, 7 days, no
  home filter) at start-up
  and every 5 minutes, plus up to 8 other such paths a browser asked for
  in the last hour. A request for one of those never waits for the
  computation; only the first request for another window or filter
  does. A round costs one to two seconds of CPU on a Raspberry Pi.
- The heard-node list (`/api/mesh`) is exact while nothing was logged;
  after that the old answer is sent at once, marked `X-Stale: 1`, and
  recomputed in the background like the rollups.
- Background recomputations start a quarter of a second after the
  request and run one at a time, so they do not slow down the answers a
  page is waiting for.
- Unique-packet sums are kept per closed hour, so a request reads only
  the hours it has not seen.
- Charts, heatmaps and sparklines are canvases drawn at device pixels.
  A chart is painted when it is on screen; the ones further down are
  painted while the browser is idle (up to 32 MB of canvas), so
  scrolling finds them ready, and charts off screen are left out of
  painting (`content-visibility`).
- The Nodes table and a node's history build only the rows on screen.
- The network graph is one canvas. Its layout runs in slices of a few
  milliseconds per frame and stops when it has settled; with stored
  positions it does not run at all. The picture without the hover
  highlight is kept in an offscreen canvas: hovering copies it and
  redraws only the highlighted links, and a pan or zoom moves and
  scales the copy, then redraws once the view is still.
- Every API response has a `Server-Timing` header with the handler time
  and the cache state (`hit`, `stale`, `miss`), visible in the browser's
  network panel.

`bench/perf_bench.cjs` measures all of this against a running hub in
headless Chromium: per view the time until it is painted, main thread
time, long tasks, heap and DOM size, the cost of a refresh (also one
where only the Homes status changed, which must not rebuild the page),
frame times while hovering, zooming, panning and scrolling charts,
scrolling through the windowed Nodes table, the hover read-out of the
heatmaps and sparklines, the network graph (opening the 30-day graph,
a first layout until it settles, hover, zoom and pan), and the API
endpoints: the warmed rollups as
the first request of the session, then each endpoint cold and cached. It runs once unthrottled and once with 4x CPU
throttling (about a mid-range phone). It needs Playwright
(`npm i playwright` in any directory, then point `NODE_PATH` at it):

```sh
NODE_PATH=/path/to/node_modules HUB_URL=http://hub.lan:8080 \
HUB_PASSWORD="$(sudo cat /var/lib/homehub/secrets/ui_password)" \
node server/homehub/bench/perf_bench.cjs --check --out bench.json
```

`--check` compares the result with the budgets at the top of the script
and exits 1 when one is exceeded. `--profile homes-3d` adds the hottest
functions, `--trace` paint and raster time, `--only homes-3d,nodes`
limits the views. The numbers depend on the hub's data and hardware;
compare runs against the same hub.

## Tests

```sh
python3 tools/tests/homehub_server.py
node tools/tests/homehub_chart.cjs
node tools/tests/homehub_map.cjs
node tools/tests/homehub_graph.cjs
```

`tools/tests/run_all.sh` runs them with the other host tests.
