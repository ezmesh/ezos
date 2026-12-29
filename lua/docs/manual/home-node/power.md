# Run a home node on battery or a powerbank

A home node on USB power needs no power settings. This page is for a
node on a powerbank, a LiPo battery or a solar panel. It explains what
each power setting does and what it costs.

You change these settings with the `power` command, in the node's
serial terminal or from a computer. Changes need an owner and are
saved on the node. The exact syntax is in the
[Home node command reference](commands.md) on the website.

## A powerbank that switches off

Many USB powerbanks switch off when the load stays below about 50 to
100 mA. A home node with a full battery and idle Wi-Fi draws less than
that. The bank turns off and the node runs down its own battery.

The keep-alive setting makes the node draw more on purpose:

- `power keepalive on` keeps Wi-Fi fully awake. The node draws roughly
  90 to 110 mA all the time, about 60 to 70 mA more than idle.
- `power keepalive 10 1500` raises the draw to roughly 100 mA for 1.5
  seconds every 10 seconds. That adds about 10 to 12 mA on average.
  Use the shortest burst that keeps your bank on.
- `power keepalive off` is the default.

To see whether the bank switched off, type `power`. `pwrloss=` counts
how often since the last restart the battery went from charging or full
to discharging.

The currents are approximate and differ per board. With the node's
Wi-Fi off, a burst draws much less and may not keep a powerbank on.

## Sleep between packets

`power sleep on` lets the processor sleep while nothing happens. The
LoRa radio keeps listening and wakes the node when a packet arrives, so
the node misses nothing and repeats as fast as before. Wi-Fi stays
connected. Requests over Wi-Fi are answered up to 0.1 second later.

With sleep on, the serial terminal loses the first characters you type
while the node sleeps. Press Enter first, then type the command. The
node stays awake for 30 seconds after serial input.

The node does not sleep while it transmits, downloads firmware or runs
a keep-alive burst. `power keepalive on` therefore cancels the saving.
On a powerbank, combine sleep with the burst form of keep-alive.

`power stats` shows the share of time the node slept and what kept it
awake.

## Slower Wi-Fi

`power wifips max` lets the Wi-Fi radio sleep longer between contacts
with the access point. It saves a little more. The node answers the
network more slowly and can miss broadcasts, so finding it from the
T-Deck may take a few tries. `power wifips min` is the default.

## Wi-Fi off at low battery or at night

- `power wifi auto 30` switches Wi-Fi off while the battery is below
  30 % and on again at 35 %.
- `power wifi night 01-07` switches it off between 01:00 and 07:00
  local time. The node needs the time from the network first. `power
  tz` sets the time zone, which is central European time by default.
- `power wifi off` keeps it off until `power wifi on`.

While Wi-Fi is off the node keeps repeating, answers your T-Deck over
the mesh, and keeps and hands over stored DMs over the mesh. Weather,
firmware updates, the link between home nodes and the home hub wait
until Wi-Fi is back. The node tells the home hub before it switches
Wi-Fi off, so the hub shows "WiFi off" and not "offline".

After a restart Wi-Fi stays on for 3 minutes whatever the setting is.
If you switched Wi-Fi off by mistake, restart the node and change the
setting within that time.

## The node's screen

The screen turns itself off after 60 seconds without activity. `oled
30` sets that time to 30 seconds, `oled 0` keeps the screen on.

## Battery level on the T-Deck

The node measures its battery once a minute. Menu > Settings > Home
node shows the level in the list and, for one node, the voltage and
whether it charges. At 20 % or lower, without charging, the T-Deck
posts "Home node battery low" once.

The charge state is derived from the voltage trend. It is an estimate:
on a charger that holds a full cell it can flip between states.

If the level is plainly wrong, the board revision may switch its
battery measurement the other way. `batt ctrl high` or `batt ctrl low`
overrides the automatic choice.
