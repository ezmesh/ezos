# Record a route

Map can record where you go and save it as a track file on the SD
card. Nothing is sent over the mesh.

## Before you start

- An SD card must be inserted.
- GPS must not be set to Off in Settings > GPS.
- The clock must be set. It sets itself from GPS or from Wi-Fi.

## Record

1. Open Menu > Apps > Map.
2. Press Alt+M and choose "Start recording route". A "Recording
   started" message appears, and the strip under the map shows a REC
   badge.
3. Walk or ride. The route is drawn on the map in the accent colour.
4. Press Alt+M and choose "Stop recording route". A "Track saved"
   message shows the number of points written.

Recording continues when you leave Map or the screen turns off. The
GPS receiver stays on for as long as you record, which uses more
battery.

If recording does not start, the message says why: "GPS is disabled
in Settings", "system clock not set" or "could not create file" (no
card, or the card is full or cannot be written).

## What is recorded

A point is saved when at least 5 seconds have passed and you are at
least 5 metres from the last point. Change both under Settings > GPS >
Track recording (Min interval, Min distance). Smaller values follow
bends better and make larger files.

Without a GPS fix no points are saved. When the fix comes back, the
route continues from the new position, so a gap shows as a straight
line.

A recording keeps correct times for about 18 hours. Stop and start
again on longer trips.

## Open a saved track

Press Alt+M in Map and choose "Open saved track...". The list shows
the newest track first. A track marked "(in progress)" is being
recorded.

- Enter opens the track on the map.
- Alt+M on a track: Open on map, Stats (points, distance, duration)
  and Delete.

Tracks are files named `/sd/tracks/<start time>-track.eztrack`. If the
T-Deck lost power while recording, the track is kept up to the last
saved point.

"Track incomplete" after you stop means the card refused a write
during the recording. The file holds the points saved before that.

## Go back to where you started

While you record, Alt+M in Map has "Back to start". It opens
[Navigate to a point](navigation.md) with the first point of the
recording as the destination.
