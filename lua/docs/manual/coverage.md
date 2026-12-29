# Coverage

ezOS has two ways to see where the mesh reaches. The observed coverage
overlay draws rings on the map from signals you have already heard. A
coverage walk tests one node on purpose while you carry the T-Deck
around, and saves the results.

## Observed coverage overlay

In Map, press Alt+M and choose "Show observed coverage". It needs a
GPS fix. Each node with a known location gets a ring whose radius is
the distance between you and that node:

- A solid ring: a good signal (stronger than -90 dBm). Two fainter
  rings further out suggest how far you might still reach.
- A dashed ring: a marginal signal (-90 to -110 dBm).
- A dotted ring: a poor signal (weaker than -110 dBm).

The rings show what the T-Deck measured. They do not predict coverage.
A node is shown only after 4 or more packets from it in the last hour,
and the measurements are forgotten at restart. "Hide observed
coverage" turns the overlay off.

## Coverage walk

Menu > Apps > Coverage walk pings one node every 20 seconds and
records whether a reply came back and where you stood.

1. Check the Node row. It is your paired home node if you have one.
   Select the row to choose another contact.
2. Go outside or to a window and select "Start walk". The walk sends
   nothing until the GPS line shows a fix.
3. Carry the T-Deck around. The walk continues when you leave the
   screen or the display turns off.
4. Select "Stop walk" when you are done.

The pings alternate between two kinds:

- Direct: a packet that repeaters do not forward. A reply means the
  node is in radio range of where you stand.
- Via mesh: an encrypted direct message, which repeaters do forward.
  A reply means messages get through, possibly over several hops.

After the first fix the walk keeps pinging when the fix drops out.
Those pings are counted but get no point on the map. A home node also
reports how well it heard you, so both directions are saved.

A walk sends about 3 packets a minute to the chosen node. Half of
them travel through repeaters, so do not leave a walk running for
days.

## Read the results on the map

Select "Open map" on the Coverage walk screen. Each ping is a square:

- Accent colour (`0hop`): a reply with no repeater in between.
- Amber (`relay`): a reply through repeaters.
- Red (`lost`): no reply.

The strip under the map shows this legend. Where pings overlap, the
best result is on top. The map shows the running walk or the last
one. A Signal test with "Log coverage (GPS)" on is shown the same way.

To see an older log, press Alt+M in Map and choose "Coverage
log...". "Hide saved log" returns to the last walk.

## Coverage logs

Each walk or logged signal test is one file on the SD card:
`/sd/coverage/<start time>-<node>.csv`. It has one row per ping with
the time, node, kind of ping, reply or not, position, signal strength,
hops and repeaters in both directions, and the round-trip time. You
can open it in a spreadsheet or a map tool on a computer.

## Upload a log to your home hub

A home hub draws uploaded logs on its Coverage page. On Wi-Fi, press
Alt+M in Map and choose "Upload coverage log...", then pick a log.

The first time, the T-Deck asks for the hub address, for example
`http://192.168.1.10:8080`, and for the hub upload token. The token is
in the file `coverage.token` that the hub creates when you set it up.
See [Home hub](home-hub.md) for both.

The message "Coverage log uploaded" shows the number of rows and how
many were hidden near home. The hub removes the position of every
ping within 200 m of your home nodes before it stores the log.
"Upload failed" shows the reason, for example "hub answered 401" for
a wrong token.
