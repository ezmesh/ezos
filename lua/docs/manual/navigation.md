# Navigate to a point

The Navigate screen shows a big arrow, the straight-line distance, the
bearing and the name of your destination.

## Choosing a destination

- Map: press Alt+M. Pan the crosshair and choose Navigate to this point,
  or pick Navigate to waypoint..., Navigate to contact... or Back to start
  (the first fix of the current track).
- Contacts: press Enter on a contact and choose Navigate to. It appears
  only when the contact has advertised a position; the subtitle says how
  old that position is.
- Chat: open the menu of a location share and choose Navigate here.

Save this point (Map) saves the crosshair; Save GPS position saves a fresh
fix. Up to 100 waypoints live on SD in /sd/waypoints-v1.txt.

## Reading the screen

- Distance: metres below 1 km, then km.
- Bearing: degrees from true north plus a compass point, e.g. 045 NE.
- Arrow: where to go relative to your direction of travel. Ahead means
  keep going; Turn left 40 deg means bear left. At 3 km/h or faster an
  ETA at your current speed is added.

The T-Deck has no compass. The arrow uses the GPS course while you move,
or the course between fixes at least 15 m apart when walking slowly. Hold
the device facing your direction of travel.

## When there is no arrow

- No GPS fix: GPS is off or has no fix yet. Go outside with a clear view
  of the sky.
- Stale GPS fix: the last fix is older than 5 seconds. Guidance comes
  back when GPS recovers.
- Not moving: you are standing still, so the heading is unknown. Use the
  bearing (e.g. face NE), or walk a few steps.
- Within 10 m the screen says you have arrived.

Back leaves the screen without stopping navigation; on the Map an amber
line connects you to the destination. Alt+M -> Stop navigation clears it.
Destinations are held only until restart. Contact positions are
snapshots and may be old. This is not road routing: check terrain and
obstacles yourself.
