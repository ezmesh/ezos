# Radio monitor

Open Diagnostics > Radio monitor (shown with Settings > Developer mode on)
for passive LoRa diagnostics. It sends nothing
and does not change radio preferences. Backspace exits.

The airtime graph covers 60 minute buckets, oldest on the left, with the
current partial minute on the right. TX and successful RX packet airtime
is estimated from packet length and the active modulation. The current
TX/RX percentages use the elapsed part of this minute. Missing, corrupt,
colliding or foreign-modulation packets are not counted: this is a lower
bound on channel activity, not a duty-cycle compliance meter.

The RSSI graph shows mean instantaneous listening RSSI per minute, on a
fixed -140 to -40 dBm scale. Sampling happens about once per second while
listening, never during our TX or with a received packet awaiting reading.
An in-progress packet or interference can raise it: it estimates background
noise, not a calibrated noise-floor measurement. Missing samples leave gaps.

RX type and hop counts are cumulative since boot, for structurally valid
MeshCore headers before authentication and deduplication (repeats count).
Non-MeshCore profiles still contribute airtime and RSSI but not these counts.
History stays in RAM, resets at reboot, and continues while the screen is
closed. Changing radio settings mixes measurements from those settings.
Use alongside Signal Test or Coverage Walk to investigate poor range.
