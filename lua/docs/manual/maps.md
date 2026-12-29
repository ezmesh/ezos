# Maps

The Map app shows offline tiles from `.tdmap` archives stored on the
SD card. There is no online tile fetch -- all data is on disk.

## Choosing the initial view

Open Map. With a single `.tdmap` file under `/sd/maps/` the map opens
on it directly. With more than one, the loader screen lists them.
Press Enter on a file to start at its saved view or bounds; press M or Alt+M for actions:

- Open: start here, with all archives available.
- Set as default: skip the picker on subsequent opens.
- Clear default: show the picker again next time.

If the loader shows "No .tdmap archives found", insert an SD card or
copy archives in via the Files app. A new card the device can't read
(blank or exFAT) can be prepared from the Files app: open /sd/, press
Alt+M and choose "Format SD card". This erases the card.

## Moving around

- Trackball or arrow keys: pan. I and O (or + and -, or Alt+M ->
  Zoom in / Zoom out): change zoom. L: show or hide place names.
  G: follow your GPS position.
- Drag one finger: pan. Tap: center the map on that point.
- Two fingers: drag both to pan. Spread them apart to zoom in one
  level, pinch them together to zoom out. The point between your
  fingers stays in place. Spread or pinch further to step more than
  one level. Archives only hold whole zoom levels, so the map jumps a
  level at a time instead of scaling smoothly.
- A second finger never counts as a tap, so a pinch does not
  re-center the map.

Place names are picked once per view: the most important names win
(cities, then towns, villages, suburbs), names closer than a few
pixels to one already placed are left out, and at most about 10 are
drawn. Pan a little further or change zoom and the selection is
worked out again.

The strip under the map shows a scale bar, the zoom level, and GPS /
REC badges while following GPS or recording a track. Alt+M shows the
coordinates of the map centre and links to Map settings.

Mesh peers are drawn as pins: contacts in the accent colour, other
nodes in its darker shade, stale ones grey. Pins that land on top of
each other merge into one box with a count. Names are shown for
contacts and live-location peers and for the five other peers nearest
the centre, and never over a place name.

## Generating archives

`tools/maps/make_map.py` on a host machine converts a regional
PMTiles into the on-device `.tdmap` format. The pipeline is one
command per region preset:

    cd tools/maps
    pip install -r requirements.txt
    ./planetiler.sh netherlands 14   # one-time, ~10 min, needs Docker
    python make_map.py netherlands   # converts to netherlands.tdmap

For a custom area, pass any PMTiles + bounds:

    python make_map.py custom local.pmtiles \
        --bounds 4.7,52.3,5.05,52.45 --zoom 11,14 -o ams.tdmap

See `tools/maps/regions.py` to add a new region preset. Each archive
is keyed by filename, so a per-region "last view" pref is saved per
archive -- switching does not strand you outside the new bounds.

## Themes and tile colors

Tiles store semantic indices (Land, Water, Park, Building, road
classes, Railway). The renderer maps those to colors via the active
ezui theme (Settings > Display > Dark mode). Switching themes
repaints tiles in the same frame -- no archive reload required.

Large text (Settings > Display) enlarges the map's bars, menus and
messages. Place names and node names on the map stay at their normal
size so they do not cover the map.

## Layers

A `.tdmap` archive bakes one rasterization. To show a different layer
mix (e.g. without buildings), generate a new archive with a different
config and keep only the desired variant in /sd/maps/. The picker does
not override overlap priority.

## Broadcast home location

Other nodes can see a coarse location for your device on their own
maps and in the Network screen, but only if you tell ezOS what point
to publish. There is no live GPS broadcast and no automatic update --
the value is a deliberate "approximately me" coordinate that you
author once.

To set it: open Map, pan with the trackball / arrow keys so the
centre of the screen sits on the point you want to publish, then
press Alt+M and pick "Set as broadcast home". Alt+M -> "Clear
broadcast home" removes it.

What gets broadcast:

- The exact coordinate you chose, every time your device sends an
  ADVERT. No randomization, no fuzz radius, no live updates from GPS.
- The location bit is added to the ADVERT app_data (MeshCore
  protocol). Anyone receiving your ADVERT sees this coordinate in
  cleartext.

Privacy guidance:

- Pick a point that is **deliberately approximate**. Your town
  centre, a nearby park, or any landmark a few hundred metres from
  where you actually are. Not your home, not your office.
- The broadcast home only controls what you **announce**. A
  determined adversary with multiple LoRa receivers can still
  triangulate your real transmitter position from signal strength
  regardless of what this field says.
- For sharing your precise current location with a specific contact,
  use a share-location card from the chat compose menu instead --
  that goes encrypted, point-to-point, and is opt-in per recipient.

The setting persists across reboots. There is no on-map indicator of
the current broadcast home (yet); re-set it the same way to change
it.

## Recording a route

The Map screen can record your movement to a track file on SD. Open
Map, press Alt+M, and pick "Start recording route" -- the status strip
at the bottom of the map adds a `REC` badge while a session is active,
and the live polyline appears in the accent colour as you move.

A point is captured only when both the time and distance thresholds
pass (defaults: 5 s and 5 m). Tune them in Settings > GPS > Track
recording. Losing the GPS fix pauses the session implicitly; the next
valid fix starts a new segment, with no interpolation across the gap.

Stop the session via Alt+M -> "Stop recording route". Tracks land in
`/sd/tracks/<unix>-<label>.eztrack`. Open one again from Alt+M ->
"Open saved track..." -- the viewer lists every track newest-first and
offers Open / Stats / Delete actions behind Alt+M.

Nothing is transmitted automatically. The recorder respects the GPS
power toggle, so disabling GPS mid-session simply stops sampling.

## Observed coverage overlay

The Map screen can draw coarse rings around each known peer (repeaters,
room servers, contacts) at the empirical distance from your current
GPS fix to the peer, styled by the radio signal you have actually
heard from that peer. Toggle it from Alt+M -> "Show observed coverage"
/ "Hide observed coverage".

This is an honest, observed heuristic -- not a prediction. The ring
sits at the user-to-peer distance, centred on the peer pin. The style
depends on the signal bucket:

- Solid ring (good link, RSSI better than -90 dBm). Two extra dashed /
  dotted rings extend outward as a "where you might reach" envelope.
- Dashed ring (marginal link, -90 to -110 dBm). No outer rings -- we
  cannot honestly project further.
- Dotted ring (poor link, below -110 dBm).

Peers with fewer than four RSSI samples in the last hour are hidden,
so a single stale ADVERT will not paint a misleading ring. The overlay
is off by default and requires a current GPS fix to anchor the rings.

## Coverage walk

Menu > Apps > Coverage walk maps where you can reach a fixed
node, normally your paired home node (pick another contact with the
Node row). Start the walk and carry the T-Deck around; the walk keeps
running when you leave the screen or the display turns off.

Every 20 seconds it sends one ping, alternating between two kinds:

- **Direct**: a packet repeaters never forward. A reply means the node
  is in radio range from where you stand.
- **Via mesh**: an encrypted DM, which repeaters do forward. A reply
  means messages get through, possibly over several hops.

Each ping is placed at your GPS fix when it was sent. The GPS updates
about once a second, so 20 seconds always has a fresh position when
there is a fix; pings without a fix still count but get no map point.
A home node also reports how strongly it heard your ping, so both
directions are logged.

On the Map, each ping is a square: accent for a reply with no repeater
in between (0 hops), amber for a reply through repeaters, red for no
reply. The strip under the map shows this legend (`0hop`, `relay`,
`lost`) while dots are shown. Where pings overlap, the best result is
drawn on top. The map shows the running or last walk or signal test;
Alt+M -> "Coverage log..." shows a saved one, and "Hide saved log"
goes back.

Walks and signal-test logs are saved on the SD card as
`/sd/coverage/<start time>-<node>.csv`, one row per ping: time, node,
mode, reply, position, fix age, satellites, signal, hops and repeater
path both ways, and round-trip time. Open them in a spreadsheet or map
tool for a closer look. Logs from older firmware
(`/sd/coverage/<date>-<time>.csv`) still open on the Map.

Back home on Wi-Fi, Alt+M -> "Upload coverage log..." sends a log to
your home hub, which draws it on its Coverage page. The first time it
asks for the hub address (for example `http://192.168.1.10:8080`) and
the upload token (the `coverage.token` file the hub creates with
`homehub.py init`). The hub removes the position of every ping within
200 m of your home nodes before it stores the log.

The pings are small and go only to the chosen node: about 3 packets a
minute, half of them flooded through repeaters.

The walk sends no pings until the GPS has a fix. Start it under open
sky (or at a window) and wait for the GPS line to show a fix before
you put the T-Deck in a pocket. Once it has had a fix it keeps
pinging, also when the fix drops out for a while.

The T-Deck saves the GPS receiver's satellite data to
`/sd/gps/nav.dbd` every 10 minutes while it has a fix, and loads it
back at boot. Within a few hours of the last save the next fix takes
seconds instead of minutes.

The GPS runs only while something needs it (see Settings > GPS). The
Map keeps it on while open; track recording, live location and the
coverage walk keep it on for as long as they run, also with the Map
closed. A last-known position from before the receiver woke is not
treated as a fix.

## Sharing a one-off location

Two share paths exist alongside the broadcast home. Both ride inside
chat as a normal-looking link bubble, so a non-ezOS receiver still
sees a clickable URL.

From the Map screen (Alt+M):

- **Share this point -> DM...** pans the map crosshair to wherever you
  want and sends that coordinate to a contact you pick. The URL is
  encrypted to that contact only -- anyone else who picks up the
  message sees opaque ciphertext.
- **Share this point -> Channel...** posts the crosshair to a channel
  you pick. Channel posts are cleartext to every member of that
  channel; choose this path knowing every member can see the point.

From a chat screen (Alt+M):

- **Share my location** uses your current GPS fix when available, or
  your broadcast-home point as a fallback. DM conversations get the
  encrypted variant; channel conversations get the plaintext variant.

On the receiving side, tapping the LOCATION card opens a context menu
with "Show on map" (opens the Map app centered on the point at zoom 14)
and "Copy coordinates" (shows the lat,lon in a confirmation dialog so
you can read them off). Encrypted shares from contacts you don't share
a secret with (e.g. unknown sender, or your identity was rotated)
render as "Location share (cannot open)" rather than failing silently.

The receive notification toast for an inbound location share is on by
default. Silence it by setting the `notify_gps` pref to `0` from the
terminal -- a Settings entry is planned but not built yet.

## Multiple archives

All `.tdmap` files in `/sd/maps/` contribute tiles automatically. The picker
chooses the initial view, not the available coverage. Pan between regions
and zoom through the combined zoom range. Reopen Map after adding files.
Smaller geographic bounds win overlaps, then higher maximum zoom, then
filename. If an archive lacks a tile, the next matching archive is tried.
Unreadable archives are skipped; if none can open, Map shows an error.
Indexes and labels are held in memory, so available RAM limits the total
archive size. Labels from overlapping archives may appear twice.
