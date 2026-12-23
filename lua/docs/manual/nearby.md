# Swap contacts (ESP-NOW)

Two ezOS devices within WiFi range (tens of metres, more in the open)
can talk directly over ESP-NOW, without a router and without using
LoRa airtime. It is about a thousand times faster than LoRa.

The WiFi radio is only switched on while you use it: while the Swap contacts
screen is open, while a file receive is armed, and during a transfer.
It turns off again afterwards.

## Swap contacts

1. Open Communication -> Swap contacts (WiFi) on both devices.
2. The other device appears in the list after a few seconds.
3. Select it and press Enter to send your contact.
4. The other device asks "Add <name>?" and shows a 6-digit code. Your
   screen shows the same code. Only add the contact if the codes match.
5. Adding it sends their contact back to you the same way.

The code proves that the device you are talking to holds the key it
claims. A device that shows a different code is not the one in front
of you.

## Send files

Arm the receiver as before: Files -> Alt+M -> Receive file here. Then
send from the other device: select the file -> Transfer -> contact.

If the receiver is in range, the file goes over ESP-NOW: there is no
size limit beyond the free space (cap 64 MB), and it is written
straight to the SD card or flash. Otherwise ezOS falls back to the
LoRa offer and a WiFi hotspot (512 KB limit). Only contacts can send
you files, and only while you armed a receive.

## Security

Every frame is encrypted and authenticated with keys from your mesh
identity (the same key exchange as direct messages) plus fresh random
values per session, so recorded traffic cannot be replayed.

## WiFi channel

When connected to a WiFi network, ESP-NOW has to use that network's
channel. Otherwise it listens on channel 1, and the device that starts
a connection tries every channel. Two devices connected to different
WiFi networks on different channels cannot reach each other; file
transfers then use the LoRa fallback.
