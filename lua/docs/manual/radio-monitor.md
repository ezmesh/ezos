# Radio monitor

Radio monitor shows how busy the LoRa channel is and how much noise the
radio hears. It only listens: it sends nothing and changes no radio
setting. Use it when range is poor and you want to know whether the
channel is crowded or noisy.

It is on the Diagnostics tab of the menu, which is hidden until you
turn on Developer mode, see [Diagnostics](diagnostics.md). Back (the
back-arrow key) leaves it.

## Estimated airtime

The first graph has one bar per minute for the last hour, oldest on the
left and the current minute on the right. A bar shows how much of that
minute the radio spent sending (TX) or receiving packets it could
decode (RX). The line below gives both as a percentage for the current
minute.

Packets the radio could not decode are not counted: collisions,
corrupt packets and traffic with other radio settings. The real channel
is therefore at least as busy as the graph shows. It is not a
duty-cycle meter.

## Listening RSSI

The second graph shows the average signal level the radio measures
while it waits, per minute, on a fixed scale from -140 to -40 dBm. It
samples about once a second, never while sending.

A packet that is arriving, or interference, raises the level. Read it
as an estimate of the background noise, not as a calibrated
measurement. A minute without samples leaves a gap.

## Packet counts

Below the graphs are two lists, counted since the device started:

- Received packets per type (advert, DM, channel message and others).
- Received packets per number of hops.

Repeated copies of a packet count each time. Packets from a
non-MeshCore radio profile add to airtime and RSSI but not to these
counts.

## Limits

- The history is kept in memory only. A restart clears it.
- It keeps collecting while the screen is closed.
- After you change the radio settings, the graphs mix measurements
  from the old and the new settings for up to an hour.

For range between two devices, use Signal test, see
[Diagnostics](diagnostics.md).
