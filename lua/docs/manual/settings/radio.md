# Radio

Menu > Settings > Radio sets the LoRa channel and how this device
takes part in the mesh. You only hear nodes that use the same
frequency, bandwidth, spreading factor and coding rate as you, so
change these only to match the mesh around you.

## Pick a preset

A preset sets frequency, bandwidth, spreading factor (SF) and coding
rate (CR) in one step. Some presets also set the path hash size.

1. Ask your local MeshCore community which settings they use. The
   legal band depends on your country.
2. Select the dropdown under Preset and pick that entry. The radio
   retunes at once and the choice is kept across restarts.
3. Check Region below. Only the Netherlands preset sets it. Every
   other preset leaves Region as it was.

The default is Netherlands: 869.618 MHz, 62.5 kHz, SF7, CR 4/5,
2-byte path hashes, region nl.

The dropdown shows Custom when the saved values match no preset.
Picking Custom changes nothing.

The presets are the suggested settings of the MeshCore configuration
tool. The values of all 25 are in [Radio presets](radio-presets.md).
That page is too wide for the device and is on the website only
(ezme.sh, Manual, Settings).

## Change single values

Under MeshCore settings you can change Bandwidth, Spreading factor
and Coding rate one by one. The frequency can only be set by a
preset.

- Path hash: the number of bytes (1, 2 or 3) per hop in the path of
  packets this device starts. Packets you pass on keep the size
  their sender chose.
- Region: the scope your flood packets are tagged with. Repeaters
  forward only the regions they carry, so use the region of your
  local repeaters. Leave it empty to send untagged floods. A channel
  or contact can override it with Alt+M > Reach.

## Moving mode

Turn Moving mode on when you travel. A direct message (DM) normally
follows the route the other device last sent back. That route starts
at the repeater that was near you then. A few kilometres on, that
repeater may not hear you, and the DM only arrives on the last
retry.

While Moving mode is active, a stored route is used only if it was
learned within 500 m of where you are and less than 10 minutes ago.
Otherwise the first try floods, and the reply teaches a route from
your new place.

- Moving: Auto (GPS), the default, turns it on when the GPS sees you
  move faster than walking pace for a minute, or more than 300 m in
  2 minutes. It turns off after 3 minutes without movement. Auto
  never turns the GPS on. Without a fix it counts as not moving.
- Moving: Always on keeps it on. Without a GPS fix every first try
  then floods, which uses more airtime.
- Moving: Off never uses it.

The status bar shows MV while Moving mode is active.

## Protocol

Protocol switches the radio between MeshCore (the default) and
Meshtastic. The radio can be on one mesh at a time. While Meshtastic
is selected, no MeshCore messages are received or sent and nothing
is repeated. The status bar shows MT. Your MeshCore values come back
when you switch back. See [Meshtastic](../meshtastic.md).

## TX queue spacing

The minimum gap between two transmissions from this device. Default
(200 ms) suits most meshes. Polite (400 ms) and Sparse (800 ms)
leave more airtime for others on a busy channel.

## Auto-advert

An advert announces your node name and key to the mesh so others can
find you. Auto-advert is off by default, because every repeater
passes an advert on. To send one regularly, turn on Enabled and pick
an interval: 5 minutes, 30 minutes, 1 hour, 6 hours or 24 hours. On
a low battery the interval is stretched, see [Power](power.md).

Send advert now, at the bottom of the screen, sends one advert.

## Mesh time

The timestamp sent with your adverts and messages. Other MeshCore
apps ignore an advert that is not newer than the last one they saw
from you, so the timestamp always goes up, also after a restart.

- Mesh time: Clock, the default, uses the real time once the clock is
  set, and an estimate before that.
- Mesh time: Counter only never uses the clock. Pick it if this
  device's time is often wrong. Other apps then show your messages
  with dates in 1970.

## Spam filter

Spam filter... opens the rules for unwanted channel senders and for
what this device repeats. See [Spam filter](../spam-filter.md).
