# Sharing

Chat bubbles can carry "share cards" that wrap small pieces of
structured data: a contact's pubkey, a channel invite, a clock reading,
or an event/meetup announcement. They all use a fragment-only
`https://ezme.sh/#...` URL so a peer who doesn't run ezOS sees a normal
clickable link, while ezOS receivers parse the fragment locally.

## Cards you can send

Open Alt+M in a chat (DM or channel) to see the Attach options:

- **Share a contact** -- pick one of your contacts. The receiver gets
  an "Add to contacts" card. Plaintext, since pubkeys are public.
- **Invite to a channel** -- pick one of your password-protected
  channels. The receiver gets a "Join channel" card. The invite is
  encrypted to the recipient's identity, so only they can open it.
- **Share time** -- one tap. Receiver gets a "Sync clock" card with
  the round-trip delay applied for accuracy.
- **Attach event** -- fill in title, date (UTC), time (UTC), duration
  in minutes, and optionally tick "Attach my GPS location". Receiver
  gets an EVENT card with options to add a reminder or jump to the
  spot on the map.
- **Voice memo** -- DM only. Records up to 20 seconds and sends it as
  a VOICE card. See "Voice memos" below.

## Voice memos

In a DM, Alt+M -> **Voice memo...** starts recording straight away.
Press Enter to stop and send, or Back to throw the take away. Both
devices need an SD card, and the two of you must be within WiFi range:
the audio (about 4 KB per second, compressed with IMA ADPCM at 8 kHz)
travels over the same short-lived device-to-device WiFi link as file
transfer, while LoRa only carries the offer. The VOICE bubble is sent
after the audio arrived, so the other side never gets a bubble it
cannot play.

Open the bubble's menu to **Play** the memo (the screen is busy until
it ends), **Save to recordings** as a WAV, or **Delete audio**. Memos
are stored in `/sd/voice/`. Contacts' memos are accepted
automatically; set the `vm_accept` pref to `0` to refuse them.

## Receiving an event

When an event card arrives, tap (or focus + Enter) the bubble to open
the actions menu:

- **Add to reminders** -- the device will pop a notification 10
  minutes before the start time and another one when it starts.
  Reminders persist across reboots and survive flashing.
- **Show on map** -- only shown when the sender attached coordinates.
  Opens the default map archive centred on the event location.

Past events are read-only; the card grays out and "Add to reminders"
becomes "Event has started/ended".

## URL formats

Receivers parse any of these out of bubble text:

```text
https://ezme.sh/#add/v1?k=<64-hex pubkey>&n=<name>
https://ezme.sh/#join/v1?t=<base64url token>
https://ezme.sh/#time/v1?t=<unix>
https://ezme.sh/#cal/v1?ts=<unix>&dur=<secs>&n=<title>[&lat=<e6>&lon=<e6>]
https://ezme.sh/#vm/v1?i=<8-hex memo id>&d=<secs>
```

For `cal/v1`, durations are capped at 24 hours and timestamps must be
within a year of "now"; out-of-range values are silently dropped on
parse to keep stale or malformed cards from polluting the reminder
queue. Titles are restricted to printable ASCII (the on-device bitmap
fonts only cover that range).
