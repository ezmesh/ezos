# Push to talk

Talk to a contact whose ezOS device is within WiFi range (tens of
metres, more in the open). Voice goes directly between the two devices
over ESP-NOW, without a router and without LoRa. It is encrypted with
the same keys as the Nearby link, so only that contact can listen.

## Talk

1. Both people open Communication -> Push to talk and pick each other from the
   contact list. The other device must be a contact; use Communication -> Swap contacts (WiFi)
   to swap contacts first.
2. "Ready" means the link is up.
3. Hold the mic key (bottom left, marked 0) or Space while you speak.
   The screen shows TALKING. Release to listen. If your thumb slips
   off the key for less than half a second, the transmission continues.
4. Enter switches talking on and off without holding a key.
5. Back closes the session.

Only one person can talk at a time. While the other person talks, the
screen shows their name and your talk key does nothing until they let
go.

## Battery

The microphone is only powered while you talk. While the Push to talk
screen is open the WiFi radio stays on and the screen does not dim,
which uses noticeably more battery than normal. Close the screen when
you are done.

## Sound quality

Voice is sent as 16 kHz 4-bit ADPCM (about 64 kbit/s), in 40 ms
frames. The receiver buffers 160 ms before it plays, so speech arrives
roughly a quarter of a second after it is spoken. Lost frames are played
as short silences.
