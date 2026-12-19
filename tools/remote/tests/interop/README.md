# Interop tests: ezOS <-> stock MeshCore

Four-node bench: two ezOS T-Decks over USB (ez_remote) and two stock
MeshCore companion radios (meshcore-cli over TCP or serial), all on the
same LoRa settings.

| Scenario | What it proves |
|----------|----------------|
| `test_discovery` | Adverts from both firmwares are parsed by both |
| `test_dm_matrix` | DM + ACK across all 12 ordered pairs |
| `test_flood_then_direct` | FLOOD DM -> PATH_RETURN -> DIRECT DM, both directions across firmwares |
| `test_multibyte_path_hash` | 2- and 3-byte path hashes decoded by MeshCore and ezOS |
| `test_private_channel` | GRP_TXT on a random private channel, every sender |

Nothing is sent on #Public.

## Running

```bash
cd tools/remote/tests/interop
EZ_TEST_MESH_TX=1 \
EZ_TEST_MC_A=tcp:192.168.1.195 EZ_TEST_MC_B=tcp:192.168.1.36 \
pytest -v
```

Optional: `EZ_TEST_DEVICE_A` / `EZ_TEST_DEVICE_B` (T-Deck ports, default
`/dev/ttyACM0` / `/dev/ttyACM1`). Companion targets may also be
`serial:/dev/ttyUSB0`.

The companions run the upstream `Heltec_v3_companion_radio_wifi` (or
`_usb`) build; set radio params to match the T-Decks
(`meshcli -t <host> set radio 869.618,62.5,8,5`). Coding rate may differ: it is carried in the LoRa header.
