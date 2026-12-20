# Navigate to a point

Open Map and press Alt+M. Pan the crosshair to a destination and choose
Navigate to this point. You can also choose a saved waypoint or a contact's
last known position. Back to start uses the first fix of the current track,
even after the live track preview rolls over.

Save this point saves the crosshair; Save GPS position saves a fresh fix.
Enter a name. Up to 100 waypoints live on SD in /sd/waypoints-v1.txt.
An SD write failure is reported; navigation itself needs no SD storage.

The Navigate screen shows straight-line distance and bearing from north.
At 3 km/h or faster it shows an arrow relative to GPS course and an ETA
at current speed. Hold the device facing your direction of travel.
There is no magnetic compass: while stationary only bearing and distance
are useful. Fixes older than five seconds hide guidance until GPS recovers.

Back returns to Map without stopping navigation. An amber line connects
your fix to the destination. Alt+M -> Show navigation reopens guidance;
Stop navigation clears it. Destinations are held only until restart.
Contact locations are snapshots and may be old. This is not road routing:
check terrain and obstacles yourself.
