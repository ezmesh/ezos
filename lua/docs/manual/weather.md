# Weather

Tools > Weather shows an hourly forecast for the next 24 hours. Your
paired home node (Settings > Home node) fetches it from Open-Meteo
over its own Wi-Fi, so the T-Deck gets it anywhere the node is reachable:
over the LAN at home, or over the mesh when you are out.

## Setting the place

The home node only fetches once it has a location. With a GPS fix,
choose Set location from GPS (the owner device only). The position is
rounded to 0.1 degree, about 11 km, before it leaves the T-Deck, and the
node stores only that rounded value. On the node's USB console you can
also type `wx loc <lat> <lon>`; `wx off` forgets the place.

## Reading it

The top line is the current hour: temperature, conditions, wind and
rain. Below it are the area and how old the forecast is, then one line
per hour in local time with rain in mm when there is any. The node
refreshes its copy hourly.

## Airtime

The T-Deck asks only when you open Weather and its copy is over an hour
old, or when you choose Refresh. Over the mesh it asks at most every 30
minutes on its own; Refresh always asks. If the node has nothing newer,
the reply is empty. A full forecast is one 110-byte reply. The last
forecast is kept on flash, so it still shows without a connection.
The status line says whether the answer came "(via LAN)" or "(via
mesh)". On Wi-Fi the T-Deck tries the LAN first and falls back to the
mesh when the node does not answer there.
