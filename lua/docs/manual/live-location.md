# Live location

Open Communication -> Live location, or Map -> Alt+M -> Live location.
Sharing starts OFF after every reboot. Choose up to eight saved contacts
for encrypted DMs, or one joined private channel. Public is never offered.
A private-channel position identifies a group member, not a verified person.

Select the interval (1, 5 or 15 minutes), duration (15, 60 or 240 minutes)
and minimum movement (0, 25, 100 or 500 metres). Select Start sharing and
confirm the recipients. A fresh GPS fix and a synced clock are required.
The first fix is sent immediately; later fixes need both elapsed interval
and sufficient movement. Zero metres allows periodic stationary updates.

The global LIVE indicator remains visible while sharing is enabled,
including when paused for GPS or power. Open Live location to see the
reason, time remaining, or Stop sharing. Back exits the screen without
stopping the session. Sharing stops automatically at the duration limit.
Frugal doubles the interval. Survival pauses live updates unless SOS is
active. This exception applies only to a live session you already confirmed.
Starting SOS never starts live sharing or changes its recipients.

Accept incoming pins is OFF by default. Enable it to see positions from
saved contacts and joined private channels on the Map. Incoming traffic
never starts sharing, replies with your position, or changes settings.
Disabling it immediately clears received positions. Live pins replace a
contact's older ADVERT pin and show age in minutes; channel pins say group.
These pins remain visible independently of the ADVERT visibility filters.

Updates and pins are kept in RAM, not chat history. Pins expire after two
send intervals (at most an hour), or at the advertised session end,
whichever is sooner. Stationary pins can therefore disappear. Stop sends
a best-effort removal, except in survival without SOS; a lost removal
expires normally.
Already queued packets may arrive after Stop. Delivery is best effort:
there are no background retries for each update. This is not an emergency
tracking guarantee. Old firmware may show the protocol text as a message.

Developer API: services.live_location provides start({contacts or channel,
interval, duration, distance}), stop(), status(), accept_incoming(),
set_accept_incoming(bool) and peers(). Times are seconds, distance metres.
start accepts 60/300/900-second intervals, 60-14400-second durations and
0-10000 metres. The channel service's send(name, text, {live=true}) skips
local chat storage for these carriers. No new C++ bindings are introduced. The shared firmware timer pool has
32 slots so background services and the desktop can finish booting together;
live sharing uses the existing UI loop instead of taking another slot.
