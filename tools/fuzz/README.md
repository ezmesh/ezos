# Fuzzing

libFuzzer harnesses (AddressSanitizer + UndefinedBehaviorSanitizer) for the
parts of ezOS that parse untrusted bytes, plus an opt-in on-device fuzz test
for the Lua API. The host harnesses build the real firmware sources, with
small shims (`shims/`) standing in for Arduino and ESP-IDF headers.

## Targets

| Target | Source under test | Input |
|--------|-------------------|-------|
| `packet` | `src/mesh/packet.cpp`, `routing.cpp` | Raw MeshCore packet. Checks that serialize/deserialize round-trips and that rebroadcast and path handling accept anything `deserialize` accepts. |
| `advert` | `src/mesh/advert_data.cpp` | ADVERT `app_data` (flags, location, name). |
| `node_store` | `src/mesh/node_store_codec.cpp` | The persisted `EZNS` node blob. Checks name sanitising (printable ASCII plus well-formed UTF-8 emoji) and re-serialise/re-parse. |
| `remote` | `src/remote/request_parser.h` | The USB remote-control byte stream, including timeouts and allocation failure. |
| `remote_wifi` | `src/remote/wifi_proto.cpp` | WiFi remote control: record reassembly, HELLO parsing, sealed-record open (stand-in cipher) and the paired-host blob. |
| `rle` | `src/util/rle.cpp` | Map tile RLE data (`decodeRle`). |
| `emoji_text` | `src/util/emoji_text.cpp`, `src/fonts/emoji_glyphs.cpp` | Any byte string drawn as text. Checks that emoji segments tile the input, that `measure()` matches what the draw loop advances, and the emoji-only count. |
| `lua_bindings` | `ez.crypto`, `ez.compression`, `ez.storage.json_*` in the real Lua VM | Op stream, see below. |

The parsing code used to live inside `meshcore.cpp`, `node_store.cpp`,
`remote_control.cpp` and `async.cpp`, which cannot be built on a PC. It was
moved verbatim into the files above and the firmware calls it from the
original places, so the harness and the device run the same code.

### `lua_bindings`

The harness builds Lua 5.4 from the Esp32Lua library that PlatformIO already
downloads (`.pio/libdeps/t-deck-plus/Esp32Lua`), with the same `luaconf.h`
(so 32-bit integers and floats like the firmware). Each input byte stream is
read as a program: pick a registered `ez.*` function, build 0-4 arguments
(nil, boolean, integer, float, string, nested table, self-referencing table,
or a value returned by an earlier call), call it under `lua_pcall`, repeat up
to 48 times. Lua errors are expected; sanitizer reports, hangs and aborts are
the findings. The VM heap is capped at 32 MiB.

Compiled unmodified from `src/lua/bindings/`:

| Binding | Host shim | Why it can run on the host |
|---------|-----------|----------------------------|
| `ez.crypto.*` (`crypto_bindings.cpp`) | `shims/mbedtls/base64.h` (faithful re-implementation of mbedTLS base64 including its output-size checks), `shims/Ed25519.h` (reads all inputs, returns false), `lua_host/ez_crypto_host.cpp` (toy stand-ins for `ezcrypto::*` with the real signatures and size rules), `shims/esp_random.h` | The bindings are argument handling and buffer management around primitives. The harness checks the glue, not the cryptography. |
| `ez.compression.inflate` (`compression_bindings.cpp`) | `shims/miniz.h` (tinfl API on top of zlib), `shims/esp_heap_caps.h` | Same reasoning; inflate failures and size mismatches go through the real binding code. |
| `ez.storage.json_encode` / `json_decode` (`json_codec.cpp`) | none; real ArduinoJson | Moved out of `storage_bindings.cpp` so the conversion code has no filesystem dependency. |

Not covered, because they need hardware or services that cannot be shimmed
meaningfully: `display`, `keyboard`, `touch`, `radio`, `mesh`, `gps`, `wifi`,
`net`, `audio`, `synth`, `ota`, `system`, `identity`, `bus`, `debug`, `bench`,
`image` (JPEG/PNG encoders and display), `ntp`, and the rest of `storage`
(SD/LittleFS/NVS). Those are exercised by the on-device test below.

The fuzzers only look for crashes. What the bindings return is checked by
the host binding tests in `tools/tests/bindings/`, which build the same
VM (`tools/host/lua_vm.mk`) and share `shims/` with this folder: a change
to a shim here is a change there.

## Build and run

Needs `clang` (with libFuzzer), `zlib1g-dev`, and for `lua_bindings` the Lua
and ArduinoJson sources. A normal `pio run` creates them under
`.pio/libdeps/t-deck-plus`; without a PlatformIO build:

```bash
pip install platformio
mkdir /tmp/libdeps
pio pkg install --storage-dir /tmp/libdeps \
    -l "fischer-simon/Esp32Lua@^5.4.7" -l "bblanchon/ArduinoJson@^7.0.0"
make LIBDEPS=/tmp/libdeps
```

```bash
cd tools/fuzz
make                      # build every harness into build/
make build/fuzz_packet    # build one
./run.sh 60               # 60 s per target, seeded from corpus/
./run.sh 600 packet rle   # chosen targets, 10 min each
make clean
```

`run.sh` copies `corpus/<target>/` to `work/<target>/` (so fuzzing never
changes the committed seeds), writes crashes to `artifacts/<target>/` and
exits non-zero if any target crashed. `work/`, `artifacts/` and `build/` are
git-ignored.

`FUZZ_CXX` / `FUZZ_CC` select the compiler (default `clang++` / `clang`).

## Reproduce, minimise, keep as a regression

```bash
./build/fuzz_packet artifacts/packet/crash-<hash>            # reproduce
./build/fuzz_packet -minimize_crash=1 -runs=100000 \
    artifacts/packet/crash-<hash>                            # shrink it
```

After fixing the bug, copy the input to `corpus/<target>/regress-<what>`
and commit it. CI replays the whole corpus on every run, so the bug stays
fixed. Inputs named `regress-*` in `corpus/` are such cases.

`generate_seeds.py` regenerates the hand-written seeds (valid packets, blobs,
frames); it only writes files that start with the names it uses.

## Add a harness

1. Pull the parsing code out of the hardware-dependent file into its own
   `.cpp`/`.h` that includes only standard headers and, if needed,
   `<Arduino.h>` (the shim provides `millis`, `ps_malloc`, `Serial`). Keep the
   firmware calling it; move the code unchanged.
2. Add `fuzz_<name>.cpp` with `extern "C" int LLVMFuzzerTestOneInput(const
   uint8_t*, size_t)`. Use `assert` for invariants that must hold (round trips,
   length bounds); sanitizers cover memory errors.
3. Add `<name>` to `TARGETS` and a build rule in the `Makefile`, to the target
   list in `run.sh`, to the matrix in `.github/workflows/fuzz.yml`, and a seed
   in `generate_seeds.py`.
4. Add a row to the table above.

## CI

`.github/workflows/fuzz.yml` builds the harnesses and runs each target in its
own job: 60 s on pull requests that touch `src/mesh`, `src/remote`,
`src/util`, `src/lua` or `tools/fuzz`; 10 min each weekly (Monday 03:17 UTC)
and on manual dispatch (the `seconds` input overrides). Crashing inputs are
uploaded as the `fuzz-crashes-<target>` artifact.

## On-device Lua API fuzz test

`tools/remote/tests/test_lua_api_fuzz.py` calls `ez.*` functions on a real
device with random arguments under `pcall` and checks, after each batch of 20
calls, that the device answers ping and `ez.system.millis()` did not go
backwards (no reboot). It never runs by accident:

```bash
EZ_TEST_LUA_FUZZ=1 pytest tools/remote/tests/test_lua_api_fuzz.py
EZ_TEST_LUA_FUZZ=1 EZ_TEST_LUA_FUZZ_SEED=7 EZ_TEST_LUA_FUZZ_ITERS=500 \
    EZ_TEST_LUA_FUZZ_ONLY=crypto,storage pytest tools/remote/tests/test_lua_api_fuzz.py
```

The RNG is seeded per module (`EZ_TEST_LUA_FUZZ_SEED`, default 1), so a failure
can be repeated; the failure message prints the seed, batch number and the Lua
that was running. Arguments include wrong types, boundary integers, NaN and
infinity, binary and very long strings, nested and self-referencing tables,
functions and coroutines.

**Default deny.** Only functions listed in `ALLOW` in the test file are
called: reads of device state (battery, heap, versions, queue sizes, status
getters) and pure computation (`crypto`, `compression`, JSON, image size
probes, display text metrics and drawing primitives). `DENY_MODULES` and
`DENY_PATTERNS` are a second gate that wins over `ALLOW`, and covers:

- restart, deep/light sleep, delays, script reload, rollback
- OTA, firmware and flash writes
- storage writes, removes, renames, `set_pref`, `clear_prefs`, format, screenshot saves
- identity and key operations, wrapped blobs, signing, shared secrets
- mesh and radio transmit, announce, `build_packet`, packet queue draining, radio and mesh setters
- WiFi scan/connect/AP, sockets, HTTP, UDP/TCP servers
- USB mass storage
- audio record and playback, synth output, volume
- display brightness, backlight and font/clip state, 3D scenes
- keyboard reads (they would steal key presses), input injection
- bus `post`/`subscribe`, timers and intervals
- every other `set_*`

`test_allowlist_and_denylist_are_disjoint` fails if a name is in both lists
(the few deliberate exceptions are in `ALLOW_DESPITE_PATTERN`, each with a
reason). A function added to firmware stays untested until someone adds it to
`ALLOW`; `test_unclassified_functions` warns with the list of such functions.
