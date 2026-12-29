# Remote control protocol

This note describes the bytes that `tools/remote/ez_remote.py` exchanges
with ezOS. To use the tool, read
[Remote control (USB and Wi-Fi)](manual/remote-control.md). The
implementation is in `src/remote/` (`remote_control.cpp`,
`request_parser.h`, `wifi_proto.h`); the web console has a second client
in `console/src/protocol/remote.ts`.

## Transports

| Transport | Framing |
|-----------|---------|
| USB serial | 921600 baud on the USB CDC port. The same port carries the firmware log. |
| Simulator | A pseudo-terminal (`--remote-pty`), same bytes as USB. |
| Wi-Fi | One TCP connection on port 5003, encrypted records that carry the USB byte stream. |

## Request

```text
[CMD:1][LEN:2 LE][PAYLOAD:LEN]
```

`LEN` is at most 16384 (`RequestParser::PAYLOAD_CAP`). The parser drops a
partial request when more than 100 ms pass between two bytes.

## Response

```text
[STATUS:1][LEN:4 LE][DATA:LEN]
```

`STATUS` is `0x00` for OK and `0x01` for an error, in which case `DATA` is
a short ASCII message. The length is 4 bytes because a screenshot is about
225 KiB.

On USB, log lines can appear between responses. A client that sets bit 7
of the command byte (`CMD | 0x80`) gets a framed response that it can pick
out of that noise:

```text
[0xEB][0x90][STATUS:1][LEN:4 LE][DATA:LEN][CRC16:2 LE]
```

The CRC is CRC-16/CCITT-FALSE (polynomial 0x1021, initial value 0xFFFF)
over `STATUS` through `DATA`. Firmware that predates framing answers
`Unknown command` in the plain format; `ez_remote.py` then resends without
the bit. The Wi-Fi transport ignores the bit.

## Commands

| Code | Name | Payload | Response data |
|------|------|---------|---------------|
| `0x01` | PING | none | `PONG` |
| `0x02` | SCREENSHOT | none | 24-bit BMP, bottom-up, BGR |
| `0x03` | KEY_CHAR | `[char:1][modifiers:1]` | empty |
| `0x04` | KEY_SPECIAL | `[key:1][modifiers:1]` | empty |
| `0x05` | SCREEN_INFO | none | JSON `{"width","height","cols","rows"}` |
| `0x06` | WAIT_FRAME_TEXT | none | JSON array of `{x, y, color, text}` |
| `0x07` | LUA_EXEC | Lua source | The chunk's return values as JSON |
| `0x08` | WAIT_FRAME_PRIMITIVES | none | JSON array of draw calls |
| `0x09` | WRITE_FILE | `[path_len:2 LE][path][data]` | bytes written |
| `0x0A` | READ_FILE | `[path_len:2 LE][path][offset:4 LE][length:4 LE]` | file bytes, at most 16384 per request |
| `0x0B` | WRITE_AT | `[path_len:2 LE][path][offset:4 LE][data]` | bytes written |
| `0x0C` | UNLOCK | PIN or passphrase; empty asks for the state | state text |

Modifier bits: `0x01` shift, `0x02` ctrl, `0x04` alt, `0x08` fn.

Special key codes: `0x01` up, `0x02` down, `0x03` left, `0x04` right,
`0x05` enter, `0x06` escape, `0x07` tab, `0x08` backspace, `0x09` delete,
`0x0A` home, `0x0B` end.

The two WAIT_FRAME commands answer when the next frame is flushed to the
display. When no frame is drawn within 2 seconds the response is the error
`Timeout`.

LUA_EXEC runs in the main Lua state from the firmware's `loop()`. One
return value is encoded as a JSON value, several as a JSON array, none as
`null`.

The file commands work on internal storage only. A path starts with
`/fs/`; WRITE_FILE creates missing parent folders and refuses with
`Filesystem full` when internal storage has no room. The byte counts in
the responses are ASCII decimal. A file larger than one request is written
with WRITE_FILE for the first part and WRITE_AT for the rest.

## Lock state

While the lock screen or the identity lock is active, every command except
PING, SCREEN_INFO and UNLOCK is answered with the error
`Locked: unlock first`.

UNLOCK with a secret runs the same check, with the same retry delays, as
typing it on the device. Its reply is one of `unlocked`, `pending` (ask
again), `locked:session`, `locked:identity`, `cooldown`, `busy` or
`wrong`. UNLOCK is accepted on USB only.

## Wi-Fi transport

Everything on the socket is a record, `[len:2 LE][body:len]`.

The handshake is two cleartext records:

```text
host   -> device   "ER" 0x01 0x01 [mode:1][host pub:32][client nonce:16]
device -> host     "ER" 0x01 0x02 [device pub:32][server nonce:16]
```

`mode` is 0 for a session and 1 for pairing. The device answers only when
the host key is paired (mode 0) or its pairing window is open (mode 1).
Otherwise it closes the connection without sending a byte. It also refuses
peers outside 10/8, 172.16/12, 192.168/16 and 169.254/16, and a second
connection while one is open.

Both sides derive the session keys from the X25519 shared secret of the
two Ed25519 keys:

```text
okm = SHA-256("ezremote-v1" || shared || host pub || device pub ||
              client nonce || server nonce)
host-to-device key = okm[0..16]
device-to-host key = okm[16..32]
```

After the handshake each record body is AES-128-GCM ciphertext followed by
the 16-byte tag. The additional data is the 2-byte length prefix. The
nonce is 4 direction bytes (`C2S\0` or `S2C\0`) followed by an 8-byte
little-endian record counter that starts at 0 in each direction. A record
that was replayed, dropped, reordered or changed fails the tag check, and
the device closes the connection. The server nonce is new for every
connection, so records from an earlier session do not decrypt in a later
one.

In a session, the plaintext of all records put together is the USB byte
stream described above. Record boundaries have no meaning.

In pairing mode the client nonce is a commitment to 16 random bytes that
the host reveals in its first encrypted record (`"PAIR"` followed by the
bytes). Both sides compute a 6-digit code from the two public keys, the
server nonce and the revealed bytes. The user compares the codes and
accepts on the device, which answers `OK` and stores the host key, or `NO`.
Because the host commits before it sees the server nonce, and the device
picks the server nonce before it sees the reveal, neither side nor a relay
between them can choose the code.

The device stores up to 4 host keys. `tools/remote/ez_remote_wifi.py` is
the host implementation; `tools/tests/remote_wifi/` has host tests for the
record layer.
