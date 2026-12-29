# Maps

Menu > Apps > Map shows maps stored on the SD card, with your GPS
position and the mesh nodes that broadcast a location. ezOS does not
download maps. To make a map file, see
[Get maps onto the SD card](offline-maps.md).

## Open a map

With one `.tdmap` file in the `maps` folder of the card, Map opens it
directly. With several files, Map lists them. Select a file to start
at the view you last had in it.

Press M on a file (or Alt+M) for:

- Open.
- Set as default: open this file next time without showing the list.
- Clear default: show the list again.

If Map shows "No .tdmap archives found" or "Cannot open /sd/maps/",
the card has no map files or cannot be read. [Files](files.md) can
format a card the T-Deck cannot read.

## Keys

| Key           | Action                               |
|---------------|--------------------------------------|
| Arrow keys    | Move the map (the trackball too)     |
| I             | Zoom in                              |
| O             | Zoom out                             |
| L             | Show or hide place names             |
| G             | Follow your GPS position, or stop    |
| H             | Centre once on your GPS position     |
| T             | Switch between dark and light theme  |
| Alt+M         | Actions menu                         |
| Back          | Leave Map (the back-arrow key)       |

`+` and `-` also zoom. G and H need a GPS fix. With no fix, H does
nothing and G only shows the GPS badge until a fix arrives. T
changes the theme of the whole system, like Settings > Display >
Dark mode.

Alt+M has the same actions for touch and trackball use, shows the
coordinates of the map centre, and opens
[Map settings](settings/map.md).

## Touch

- Drag one finger to move the map.
- Tap to centre the map on that point.
- Spread two fingers to zoom in one level. Pinch to zoom out. The
  point between your fingers stays in place.

A map file holds whole zoom levels, so the map jumps a level at a time
and does not scale smoothly.

## What the map shows

The cross in the middle marks the map centre. Actions such as
"Navigate to this point" and "Share this point" use it.

Mesh nodes are pins: contacts in the accent colour, other nodes in a
darker shade. Pins on top of each other merge into one box with a
count. Up to 8 names are shown: contacts and people sharing a live
location first, then the five other nodes nearest the centre. Choose
which nodes appear in [Map settings](settings/map.md).

A view shows about 10 place names at most: cities first, then towns,
villages and suburbs. Move or zoom and the names are chosen again.

The strip under the map shows a scale bar and the zoom level. A GPS
badge means the map follows your position. A REC badge means a route
is being recorded.

Map keeps the GPS receiver on while it is open. GPS power is set in
Settings > GPS.

## Dark and light

A map file stores what each pixel is (land, water, park, building,
road, railway), not its colour. The theme decides the colours, so one
file works in dark and in light.

With Text size set to Large in Settings > Display, the bars and menus
grow. Place names and node names stay small so they do not cover the
map.

## Several map files

Map draws from every `.tdmap` file in the `maps` folder at once. The
file you pick decides only where you start. Where files overlap, the
file with the smaller area wins, then the one with the deeper zoom.
Reopen Map after you add files.

A file that cannot be read is skipped. The index and place names of
every file are held in memory, so very large collections may not
open. Place names from overlapping files can appear twice.

To leave something out of the map, such as buildings, build another
file on the computer. The device cannot hide parts of a map.

## More with the map

- [Navigate to a point](navigation.md)
- [Record a route](record-route.md)
- [Coverage](coverage.md)
- [Share your position](position.md)
