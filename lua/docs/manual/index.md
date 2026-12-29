# ezOS Manual

Welcome to ezOS, the operating system for the LilyGo T-Deck Plus.

This is the on-device manual. Pages here ship in firmware so they
work even with no SD card and no network.

## Finding a page

Every page of this manual is a row in the Help app's main list, under
"Manual (firmware)", in reading order: Getting started, Key bindings,
Messages, Contacts, Mesh basics, Maps, Sharing, Settings, Accessibility,
then the apps and tools (Files, Paint, Calculator, Clock, Weather,
Reader, Notifications, Network, Navigate to a point, Live location,
SOS, Contact QR, Meshtastic, Relay filter, Repeater, Diagnostics,
Radio monitor and more). Press Back
(the back-arrow key) to return to that list, then pick a row with Enter.

## More documentation

The full Lua API reference is too large to ship in firmware. Generate
it on a host with `python tools/generate_lua_docs.py` and copy the
output to `/sd/docs/api/` if you want it on the device.
