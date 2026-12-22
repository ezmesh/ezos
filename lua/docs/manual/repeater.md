# Charging repeater

Settings -> Power -> Repeater cycles Off (default), Charging, Always.
Charging repeats mesh traffic only while the shared charging estimate is true.
Always also repeats on battery and increases battery drain. Off disables flood
and direct forwarding. Your own messages still work in every mode.

The status bar shows R followed by the number of relays queued since boot while
repeating. This is a queue count, not a delivery confirmation. ADVERTs use the
repeater role only while repeating; peers learn changes on the next ADVERT.

Charging is estimated from battery voltage, not a USB power sensor. Every
30 seconds, 16 ADC readings are averaged. Seven samples span three minutes:
all must be at least 4.1 V and the newest must not be more than 15 mV below
the oldest. A fall exceeding 15 mV from the previous sample immediately resets
confirmation. A value below 4.1 V also resets it. Charging takes at least three
minutes to confirm after boot or a reset. Small voltage changes within this
noise tolerance count as flat. A full unplugged battery can still be mistaken
for charging; unplug detection is best effort, with up to 30 seconds to sample.

The battery icon, power policy and repeater use this same estimate. Disabling
repeating cancels pending relays but cannot recall a packet already on air.

The status count is capped at R999+ to leave room for other indicators.

Settings -> Radio -> Relay spam filter limits what the repeater passes on
(block or allow lists, advert rate limit). See the Relay spam filter page.
