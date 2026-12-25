# SOS

Open Communication -> SOS or press Alt+Shift+S. Choose up to four contacts,
a repeat interval (1-60 minutes), and a message (40 ASCII characters).
Select Start SOS and confirm. A shortcut alone never transmits.

SOS immediately queues ordinary DMs, then repeats until Stop SOS is
selected. Back exits the screen without stopping it. An active SOS
survives a reboot: after restart it shows an "SOS still active"
notification and sends again about 30 seconds later. SOS stops on its
own 24 hours after it started. Stop SOS also clears the saved state.
The screen reports queued messages, not confirmed delivery. SOS is not
an emergency-services connection and depends on radio coverage.

Messages include GPS coordinates and the age in seconds of the last fix,
or "no position" if none is available. GPS remains available during SOS,
even when disabled in settings or in survival power mode. Your saved GPS
preference is unchanged. The GPS hardware continues parsing in every tier.

An SOS from a saved contact creates a sticky notification exempt from DND.
Show on map opens the coordinates when present; an offline map covering
the location is needed. The age in the message matters: old coordinates
are not a current position. Other MeshCore clients receive readable text.
