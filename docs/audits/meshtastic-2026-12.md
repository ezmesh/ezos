# Meshtastic support audit, December 2026

Audited: `origin/test` at `085b1f8`. Upstream reference: meshtastic/firmware
at `eaaaa1b` and meshtastic/protobufs at `7369328` (both the `master` heads
on 2026-12-22). Upstream paths below are relative to those repositories.

## Summary

ezOS does not support Meshtastic. It has a radio profile: one setting that
retunes the SX1262 to the LongFast modulation and the Meshtastic sync word.
There is no packet parser, no decryption, no channel or node handling, no
protobuf code and no screen. Received frames are posted on a bus topic that
nothing listens to.

The profile was added in PR #38 (May 2026) from a session without hardware,
and no later commit touches the Meshtastic side. The modulation values match
upstream. The frequency does not: the profile keeps the MeshCore frequency
(869.618 MHz by default), 93 kHz away from the EU_868 LongFast slot, so out
of the box it cannot hear a stock node. No Meshtastic frame has been
received on hardware, in this audit or (as far as the history shows) before
it; see [Hardware](#hardware).

One real bug is fixed in this PR: while the profile was active, ezOS kept
transmitting MeshCore frames with Meshtastic modulation (F1).

This PR makes the profile receive-only. The missing receive side is built
in a follow-up PR; see [Recommendation](#recommendation).

## What exists

| Piece | Where | State |
|---|---|---|
| Profile table (LongFast BW / SF / CR, sync word, preamble) | `src/hardware/radio_profile.h` (was in `radio.h` / `radio.cpp`) | works, host tested |
| Hardware switch with rollback | `Radio::setProfile()`, `src/hardware/radio.cpp` | works on hardware (registers read back, MeshCore reception resumes after switching back) |
| Lua bindings `ez.radio.set_profile` / `get_profile` | `src/lua/bindings/radio_bindings.cpp` | work |
| Raw frame hand-off, bus topic `radio/raw_rx` | `MeshCore::update()`, `src/mesh/meshcore.cpp` | posts frames; **no subscriber anywhere in `lua/`** |
| Auto-advert suppression on a foreign profile | `MeshCore::update()` | works |
| Pref `radio_profile`, applied at boot | `lua/services/radio_params.lua` `apply()` | works; not in `prefs_registry.lua` or the console schema |
| Settings > Radio > Protocol dropdown | `lua/screens/settings/radio_settings.lua` | reachable by users |
| "Radio" value on the settings menu shows the profile | `lua/screens/menu.lua` | works |
| Manual paragraph | `lua/docs/manual/settings.md` | updated in this PR |
| Console flasher | - | no Meshtastic option |
| Header parsing, channel hash, key expansion, AES-CTR, PKI, protobuf, node info, text, position, rebroadcast, duplicate suppression, sending, any Meshtastic screen | - | **do not exist** |

History: `8464974` (profile, bindings, raw_rx, dropdown), `6da5ddb` and
`8e42da2` (rollback fix, docs) are the whole Meshtastic history, all on
2026-05-05. `ac276e7` and `3285de0` later touched the MeshCore side of the
same code. `git log --all -i --grep=meshtastic` finds only the first.

Reachable from the UI: the Protocol dropdown, and nothing else. Selecting
Meshtastic makes the device stop receiving MeshCore and shows no Meshtastic
traffic. Dead: the `radio/raw_rx` topic and its `@bus` documentation, whose
example says "subscribe to radio/raw_rx and decode Meshtastic frames"; no
such decoder was written.

## Correctness against upstream

| Item | Upstream | ezOS | Verdict |
|---|---|---|---|
| LongFast BW / SF / CR | 250 kHz / 11 / 4/5, `src/mesh/MeshRadio.h` `modemPresetToParams()` default branch | 250 / 11 / 5, `radio_profile.h` | ok, host test |
| Sync word | `0x2b`, `src/mesh/RadioLibInterface.h:141`, set with `lora.setSyncWord(syncWord)` | `0x2B`, same one-argument RadioLib call (`Radio::setSyncWord`) | ok; register read back as 43 on hardware |
| Preamble | 16 symbols, `preambleLengthDefault` in `src/mesh/RadioInterface.h` | 16, not re-derived on SF change (the 32/16 rule only applies to the MeshCore profile, `Radio::setSpreadingFactor`) | ok |
| CRC | on, `lora.setCRC(RADIOLIB_SX126X_LORA_CRC_ON)`, `src/mesh/SX126xInterface.cpp:254` | on, `_radio->setCRC(true)` at init, unchanged by the profile | ok |
| Header mode, IQ | explicit header, normal IQ (RadioLib defaults) | same RadioLib defaults | ok |
| Other modem presets (MediumFast, ShortFast, LongSlow, ...) | 15 presets in `modemPresetToParams()` | LongFast only, no selection | missing (#409) |
| Frequency slot | `slots = round((freqEnd - freqStart) / bw)`, `slot = djb2(channel name or preset name) % slots`, `freq = freqStart + bw/2 + slot * bw`; `applyModemConfig()` / `resolveFrequencySlot()` in `src/mesh/RadioInterface.cpp`. EU_868 (869.4-869.65) has one LongFast slot: 869.525 MHz | frequency is left on the MeshCore pref, default 869.618 MHz | **wrong** (F2, #409) |
| Maximum frame | 255 bytes (`MAX_LORA_PAYLOAD_LEN`) | receive buffer is `MeshPacket::MAX_SIZE` = 254, the 255th byte is cut off | wrong, minor (F8, #410) |
| Radio header: to, from, id, flags, channel, next_hop, relay_node, 16 bytes LE | `PacketHeader`, `src/mesh/RadioInterface.h:36` | not parsed | missing (#410) |
| Flags: hop_limit 0x07, want_ack 0x08, via_mqtt 0x10, hop_start 0xE0 | `PACKET_FLAGS_*`, `src/mesh/RadioInterface.h:26` | not parsed | missing (#410) |
| Channel hash = XOR(name) ^ XOR(key) | `Channels::hashFor()`, `src/mesh/Channels.cpp:44` | none | missing (#410) |
| Default key, 1-byte PSK index ("AQ==") | `defaultpsk` in `src/mesh/Channels.h:174`, expansion in `Channels::getKey()` | none | missing (#410) |
| AES-CTR, nonce = id, 0, from, counter | `CryptoEngine::initNonce()` / `encryptAESCtr()`, `src/mesh/CryptoEngine.cpp:655-707` | none | missing (#410) |
| AEAD channels (`use_aead`, AES-CCM, hash ^ 0xAE) | `Channels::hashFor()`, `Router.cpp` | none | missing, not planned |
| PKI direct messages (Curve25519 + AES-CCM) | `CryptoEngine::encryptCurve25519()` | none | missing, not planned |
| `Data` protobuf, portnums (TEXT_MESSAGE_APP 1, POSITION_APP 3, NODEINFO_APP 4) | `meshtastic/mesh.proto`, `meshtastic/portnums.proto` | none | missing (#410) |
| Rebroadcast, hop handling, duplicate suppression | `FloodingRouter`, `NextHopRouter`, `PacketHistory` | none. ezOS never repeats a Meshtastic frame | missing, and should stay that way |
| Sending | - | none. Before this PR, MeshCore frames were sent instead | **wrong, fixed** (F1) |

The reference implementation added in this PR (`tools/meshtastic/mt_wire.py`)
covers every "missing (#410)" row on the host and is checked against known
answers, so the decoder issue starts from tested vectors.

### Switching between MeshCore and Meshtastic

- `radio_profile` pref (`"meshcore"` / `"meshtastic"`), written by the
  Protocol dropdown, applied at boot by `radio_params.apply()` after the
  frequency.
- `Radio::setProfile()` applies BW, SF, CR, sync word and preamble one by
  one with the RX re-arm suppressed, then restarts receive once. A failed
  step re-issues the old values. Since this PR it also empties the TX queue.
- Back to MeshCore: the profile resets BW / SF / CR to `LORA_*_DEFAULT`, and
  the settings screen then calls `radio_params.apply_modulation()` to put
  the user's saved values back. The preamble is re-derived from SF by
  `Radio::setSpreadingFactor()` (32 at SF <= 8, 16 above). Checked on
  hardware: after a round trip the config read back as 869.618 MHz / BW 62.5
  / SF7 / CR5 / sync 0x12 / preamble 32, and MeshCore packets were received
  again.
- MeshCore services are not told about the switch. They keep running, hear
  nothing, and (since this PR) every send fails. Nothing in the chat UI
  explains why (#411).
- The radio monitor's packet classifier is skipped on a foreign profile
  (`Radio::receive`), so its counters are not polluted.

## Findings

| # | Severity | Finding | Where | Status |
|---|---|---|---|---|
| F1 | high | With the Meshtastic profile active, only the periodic advert was suppressed. DMs, channel messages, manual adverts, repeats already scheduled and `ez.mesh.queue_send` / `send_raw` still transmitted: MeshCore bytes with SF11 / BW250 / sync 0x2B. No MeshCore node can hear those. A Meshtastic node on the same frequency receives them as a packet with a garbage header, and stock routers repeat packets they cannot decrypt. At BW 250 on 869.618 MHz the signal also reaches 869.743 MHz, past the 869.65 MHz edge of the 500 mW sub-band. Packets queued before the switch went out after the retune. | `src/mesh/meshcore.cpp` `sendPacket` / `sendLocal` / `processRebroadcasts`, `src/lua/bindings/mesh_bindings.cpp` `l_mesh_send_raw` / `l_mesh_queue_send`, `src/hardware/radio.cpp` `setProfile` | **fixed in this PR**, host test + hardware check |
| F2 | high | The profile never tunes to a Meshtastic frequency. Default 869.618 MHz is 93 kHz (37 % of BW) off the EU_868 LongFast slot at 869.525 MHz; the SX1262 tolerates about 25 %. | `src/hardware/radio_profile.h` `applyRadioProfile`, `lua/screens/settings/radio_settings.lua:273` | #409 |
| F3 | high | Nothing decodes or displays Meshtastic traffic. `radio/raw_rx` has no subscriber. | `src/mesh/meshcore.cpp:86-108` | #410 |
| F4 | medium | The option is offered to users as "Protocol" although its only effect is to take the device off the MeshCore mesh, persistently, with no indicator outside the settings menu. | `lua/screens/settings/radio_settings.lua:254-294` | #411; help text and manual corrected in this PR |
| F5 | low | The dropdown ignores the result of `set_profile()` and saves the pref regardless; after a failed switch the pref and the radio disagree and the user's BW / SF / CR are no longer applied. Same at boot. | `lua/screens/settings/radio_settings.lua:273-279`, `lua/services/radio_params.lua:79-83` | #412 |
| F6 | low | `ez.radio.set_profile("meshcore")` leaves the firmware-default modulation, not the saved prefs, unless the caller also runs `radio_params.apply_modulation()`. | `src/hardware/radio_profile.h`, `lua/services/radio_params.lua:66` | #412 |
| F7 | low | `ez.radio.send()` (raw, unqueued) is outside the receive-only gate. Nothing in `lua/` calls it. | `src/lua/bindings/radio_bindings.cpp:255` | #412 |
| F8 | low | A 255-byte frame is truncated to 254 bytes before it reaches `radio/raw_rx`. | `src/mesh/meshcore.cpp:72` (`buffer[MeshPacket::MAX_SIZE]`) | #410 |
| F9 | low | `radio_profile` is missing from `lua/services/prefs_registry.lua`, which is meant to list every pref the firmware reads, and from `console/src/nvs/schema.ts`. | - | #411 |

## Changes in this PR

- `src/hardware/radio_profile.h`: the profile enum, `RadioConfig`, the
  profile table and the name mapping moved out of `radio.h` / `radio.cpp`
  into a header without RadioLib or Arduino includes. Behaviour unchanged.
- F1: `radioProfileAllowsMeshTx()` and `MeshCore::canTransmit()`. Every
  MeshCore send path refuses on a foreign profile, pending repeats are
  dropped, `Radio::setProfile()` clears the TX queue.
- Settings help text and manual now say what the option does.
- `tools/meshtastic/mt_wire.py`: host reference for the wire format.
  `tools/meshtastic/sniff.py`: switches a device to the profile on a given
  frequency and preset, decodes `radio/raw_rx` on the host, restores the
  radio on exit.
- Tests, wired into `pr-build.yml` as "Test Meshtastic radio profile and
  wire-format reference".

## Tests

`sh tools/tests/meshtastic/run.sh`, both parts pass:

`test_radio_profile.cpp` (profile table against upstream, name mapping,
receive-only rule). Written before `radio_profile.h` existed, so it failed
to compile on `origin/test`; `radioProfileAllowsMeshTx` is the new rule.

`test_mt_wire.py`, known answers:

| Vector | Expected | Source |
|---|---|---|
| `djb2("LongFast")` | `0x07C63403` | `hash()` in `RadioInterface.cpp`, checked through the slots below |
| LongFast slot / frequency | US 20 of 104, 906.875 MHz; EU_868 1 of 1, 869.525; EU_433 4 of 4, 433.875; ANZ 20 of 52, 919.875 | Meshtastic's documented regional defaults |
| Default key | `d4f1bb3a20290759f0bcffabcf4e6901` = base64 `1PG7OiApB1nwvP+rz05pAQ==` | `defaultpsk`, `Channels.h` |
| PSK index 1 / 2 / 10 / 0 | default key / last byte 0x02 / 0x0a / no encryption | `Channels::getKey()` |
| Channel hash, LongFast + default key | `0x08` (name XOR 0x0A, key XOR 0x02) | `Channels::hashFor()`; the value stock nodes send |
| Nonce for id `0x11223344`, from `0xAABBCCDD` | `44332211 00000000 ddccbbaa 00000000` | `CryptoEngine::initNonce()` |
| AES-128-CTR | NIST SP 800-38A F.5.1 block 1 | standard |
| Header `ffffffff 78563412 efcdab89 6b 08 00 12` | to broadcast, from `0x12345678`, id `0x89ABCDEF`, hop_limit 3, want_ack, hop_start 3, channel 8, relay 0x12; encode gives the same bytes | `PacketHeader`, `PACKET_FLAGS_*` |
| Text `Data` | `08 01 12 02 68 69` = portnum 1, payload "hi"; with bitfield `48 01` | `mesh.proto` |
| Whole frame | header above + `d416e529c602` decrypts to "hi" on LongFast | ciphertext produced with `openssl enc -aes-128-ctr`, independent of the Python AES used by the reference |
| Negative cases | short header, malformed protobuf, hash mismatch, same hash with a different key | - |

Existing host tests still pass (`mesh_relay`, `relay_cancel.py`).

## Hardware

Device: T-Deck Plus on a spare port, flashed with this branch. No prefs
were changed; the radio was put back on MeshCore (869.618 MHz, BW 62.5, SF7,
CR 4/5, sync 0x12, preamble 32, 22 dBm) afterwards.

Receive-only gate (F1), TX power lowered to -9 dBm for the test, one Lua
call so no loop pass ran in between:

| Step | Result |
|---|---|
| `ez.mesh.queue_send(pkt)` under MeshCore | `true`, queue size 1 |
| `ez.radio.set_profile("meshtastic")` | `"ok"`, queue size 0 |
| `ez.radio.get_config()` | BW 250, SF 11, CR 5, sync 43 (0x2B), preamble 16, frequency unchanged |
| `ez.mesh.queue_send(pkt)` | `false` |
| `ez.mesh.send_raw(pkt)` | `false` |
| `ez.mesh.send_announce()` | `false` |
| 3 s later | queue 0, not transmitting, TX count 0 |

Round trip: after `set_profile("meshcore")` plus `radio_params.apply()` the
config read back as the MeshCore values above and the RX counter went up
again (44 to 49 within a minute), so MeshCore reception survives a switch.

Reception of Meshtastic traffic, with `tools/meshtastic/sniff.py`:

| Frequency, preset | Listened | Frames on `radio/raw_rx` |
|---|---|---|
| 869.525 MHz, LongFast | 9 min + 20 min | 0 |
| 869.525 MHz, MediumFast | 2.5 min | 0 |

**Not confirmed.** No frame arrived, and no CRC errors were logged. The
radio monitor's noise floor during the capture was -91 to -96 dBm with no
bursts, which fits "no Meshtastic node in range of an indoor antenna" but
does not prove the receive path. The modulation registers are right and the
same code path receives MeshCore, so there is no known defect; there is also
no positive evidence. Someone with a Meshtastic node nearby can settle it in
a minute:

```
python3 tools/meshtastic/sniff.py /dev/ttyACM0 --freq 869.525 --seconds 300
```

A capture on 869.618 MHz (the frequency the profile actually uses, F2) was
skipped: with nothing heard on the correct frequency it would show nothing
either way. Nothing was transmitted in any test.

## Flash cost

From the linker map of this build: `Radio::setProfile` and its rollback
lambda 367 bytes, the two bindings and the `raw_rx` hand-off a few hundred
bytes, the dropdown and help text about 0.5 KB of embedded Lua. Roughly
1 KB of the 2,969 KB image (72 % of the 4,096 KB app slot, 1,127 KB free).
`docs/size/flash-usage.md` has no row for it; the code sits inside
`radio.cpp`, `radio_bindings.cpp`, `meshcore.cpp` and
`settings/radio_settings.lua` (9.1 KB source, 4.5 KB embedded). This PR
moved the image by less than 1 KB. Removing the profile would free nothing
worth counting; a Lua decoder with a sniffer screen (#410) would add an
estimated 5-8 KB of embedded Lua.

## Recommendation

As audited, the choice was between hiding the option (#411) and building
the missing receive side. Sending as a full Meshtastic node (PKI direct
messages, routing and rebroadcast as a router) is a separate, larger piece
and cannot be tested without Meshtastic hardware.

Decision taken after the audit: fix it. The follow-up PR builds on this one
and covers #409 (frequency slot, presets), #410 (header, channel hash, key
expansion, AES-CTR, protobuf decoding of text / node info / position,
duplicate and hop handling, a screen) and #412 (clean profile switching),
each with host tests from the vectors here. It stays open until a real
Meshtastic frame has been received and a text has been exchanged with a
Meshtastic node on a private channel, because neither can be proven from
this desk. #411 then becomes "show the mode in the status bar" rather than
"hide it".

## Issues

- #409 Meshtastic profile stays on the MeshCore frequency
- #410 Meshtastic: receive-only decoder and sniffer screen for radio/raw_rx
- #411 Hide the Meshtastic protocol option until ezOS can decode Meshtastic
- #412 Radio profile switch: unchecked results and state mismatches

## Follow-up: receive and text (added with the second PR)

What the follow-up PR adds, and how each part was checked.

| Part | Where | Check |
|---|---|---|
| Presets, regions, frequency slot | `src/mesh/meshtastic_wire.cpp` | Host vectors: LongFast slot 20/104 906.875 MHz (US), 1/1 869.525 (EU_868), 4/4 433.875 (EU_433), 20/52 919.875 (ANZ); a preset wider than the region is refused |
| Header, hop count | same | Byte-exact header, `hop_start` rules of upstream `getHopsAway` |
| Keys, channel hash, nonce | same | Default key and its 1-byte indexes, zero padding, hash 0x08 (LongFast) and 0x1F (MediumFast) |
| AES-CTR | `ezcrypto::aesCtr` on the device, libcrypto in the host test | NIST SP 800-38A F.5.1; known frame `...6b080012 d416e529c602` decoded on the device |
| Data / User / Position / Routing | `meshtastic_wire.cpp` | Byte-exact encodings, strict wire types, fuzz target `meshtastic` |
| Duplicates | `mt::Dedup` | Host test; flag surfaced as `duplicate` |
| Policy (ACKs, node info, caps, sanitising) | `lua/services/meshtastic.lua` | `tools/tests/meshtastic_service.lua` |
| Profile switch | `radio_params.set_profile()` | On hardware, see below |

Hardware (Node-F7A575), nothing transmitted:

| Step | Result |
|---|---|
| Start (EU_868, LongFast) | 869.525 MHz, BW 250, SF 11, CR 4/5, sync 0x2B, preamble 16, pref saved |
| Preset to MediumFast while active | SF 9, BW 250 on the same slot; LongTurbo refused for EU_868 |
| Known frame through `services.meshtastic.on_frame` | Shown on the screen as `!12345678: hi`, LongFast, direct |
| `ez.meshtastic.send` under MeshCore | false |
| Stop | 869.618 MHz, BW 62.5, SF 7, CR 4/5, sync 0x12, preamble 32 |
| Listening, about 10 minutes on LongFast | No frames; none were heard during the audit either |

Still unproven, and the reason the PR stays open:

1. Reception of a frame from a real Meshtastic node. The decoder is checked
   against upstream source and vectors, not against a live node.
2. Transmission. `send_text`, the ACK for a direct message and the node
   info broadcast have never been on air. They need a Meshtastic device
   and a private channel with a random name and key.
3. Whether stock nodes accept a direct message under the channel key from
   a node that advertises no public key, and send theirs the same way.

Out of scope, separate work: PKI direct messages (X25519 + AES-CCM), AEAD
channels, rebroadcasting as a Meshtastic router, delivery reports,
telemetry and waypoints.

Flash: the image grew from 2,970 KB to 2,988 KB (embedded Lua +9 KB, C++
+7 KB), 73% of the app slot.
