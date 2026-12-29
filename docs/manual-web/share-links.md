# Share links and live location

This page is for developers. It lists the text formats that ezOS
sends inside ordinary messages for share cards, reactions and live
location, and the Lua API of the live-location service. The user
side is in [Sharing](sharing.md) and
[Live location](live-location.md).

## Share links

A share card travels as a link in the message text. A device that
does not run ezOS shows the link as text. ezOS reads the part after
`#` on the device and never opens the address.

```text
https://ezme.sh/#add/v1?k=<64-hex pubkey>&n=<name>
https://ezme.sh/#join/v2?t=<base64url token>
https://ezme.sh/#time/v1?t=<unix>
https://ezme.sh/#rxn/v1?h=<8-hex message hash>&e=<emoji index>
https://ezme.sh/#gps/v1?lat=<e6>&lon=<e6>&n=<label>
https://ezme.sh/#gps/v1?t=<base64url token>
https://ezme.sh/#cal/v1?ts=<unix>&dur=<secs>&n=<title>[&lat=<e6>&lon=<e6>]
https://ezme.sh/#sigt/v1?k=<P|R>&n=<nonce hex>
https://ezme.sh/#ack/v1?t=<base64url token>
```

| Link | Card | Notes |
|------|------|-------|
| `add/v1` | Contact | Not encrypted. A public key is public. |
| `join/v2` | Channel invite | Encrypted for one recipient, valid 7 days, works once. |
| `time/v1` | Clock time | Unix time of the sender. |
| `rxn/v1` | Reaction | Direct messages only. Not shown as a message. |
| `gps/v1` | Location | The `lat`/`lon` form is used in channels, the token form in direct messages. |
| `cal/v1` | Event | See the limits below. |
| `sigt/v1` | Signal test ping (`P`) and reply (`R`) | Hidden only while the Signal test screen is open. |
| `ack/v1` | Delivered or read receipt | Direct messages only. Not shown as a message. |

`lat` and `lon` are decimal degrees times 1,000,000. Names, labels
and titles are URL-encoded.

For `cal/v1` the duration is at most 24 hours and the timestamp must
be within a year of the receiver's clock. A link outside those limits
is dropped when it is parsed. Titles are printable ASCII.

The formats are defined at the top of
[`lua/services/sharing.lua`](https://github.com/ezmesh/ezos/blob/main/lua/services/sharing.lua).

## Live location service

`require("services.live_location")` provides:

| Function | Purpose |
|----------|---------|
| `start(opts)` | Start sharing. `opts` has `contacts` (a list) or `channel` (a name), plus `interval`, `duration` and `distance`. |
| `stop()` | Stop sharing and send a removal. |
| `status()` | The current session, or nil. |
| `peers()` | Positions received from other people. |
| `accept_incoming()` | Whether received positions are kept. |
| `set_accept_incoming(on)` | Turn that on or off. Off clears received positions. |

Times are in seconds and distances in metres. `start` accepts an
`interval` of 60, 300 or 900, a `duration` of 60 to 14400 and a
`distance` of 0 to 10000.

Updates are sent as channel or direct messages that are not stored
in chat history: `channels.send(name, text, { live = true })` skips
local storage. The service runs from the UI loop and uses none of
the 32 firmware timers.

## Push to talk audio

Push to talk sends 16 kHz, 4-bit ADPCM audio (about 64 kbit/s) in
40 ms frames over a direct Wi-Fi link (ESP-NOW). The receiver buffers
160 ms before it plays.
