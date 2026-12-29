# Weather

Menu > Tools > Weather shows an hourly forecast for the next 24
hours. It needs a paired home node (Menu > Settings > Home node). The
home node fetches the forecast from Open-Meteo over its Wi-Fi, and the
T-Deck asks the node for it: over Wi-Fi at home, over the mesh when
you are out.

## Set the place

The home node fetches a forecast only after it has a location.

On the T-Deck that owns the node, get a GPS fix and select "Set
location from GPS". The position is rounded to 0.1 degree, about
11 km, before it leaves the T-Deck. The node stores only the rounded
value.

On the node's USB console you can type `wx loc <lat> <lon>` to set a
place and `wx off` to forget it.

"No forecast yet" means the node has no Wi-Fi or no location.

## Read the forecast

The top line is the current hour: temperature, conditions, wind and
rain. Below it are the area and the age of the forecast. Then comes
one line per hour in local time, with rain in mm when there is any.

The status line ends in "(via LAN)" or "(via mesh)" to show how the
answer arrived.

## When the forecast is fetched

The node refreshes its copy every hour. The T-Deck asks the node when
you open Weather and its own copy is more than an hour old, and when
you select Refresh. Over the mesh it asks by itself at most once
every 30 minutes. Refresh always asks.

A forecast over the mesh is one small packet. The last forecast is
saved, so it still shows when the node cannot be reached.
