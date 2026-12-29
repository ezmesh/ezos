# Host binding tests

Runs the firmware's C++ Lua bindings inside the firmware's Lua VM on a PC
and checks what they do. The tests are Lua scripts that call `ez.*` and
assert on the results; a fake clock, a fake NVS and captured log output
stand in for the hardware. No device and no PlatformIO build are needed,
so the tests run on every pull request.

```
$ make LIBDEPS=/path/to/libdeps
# tests/timers.lua
ok   one-shot fires once, when its delay has passed
ok   handles are unique across one-shots and intervals
...
# 31 cases, 0 failed
```

The rule that goes with this folder: **a fix to a binding comes with a
host test that fails without it.** If the binding cannot be built here
yet, see "Bringing a binding into the harness".

## Requirements

- gcc or clang with C++17, `make`, Python 3 (coverage report only)
- OpenSSL and zlib headers: `libssl-dev zlib1g-dev`
- the Lua and ArduinoJson sources PlatformIO downloads. After any
  `pio run` they are in `.pio/libdeps/t-deck-plus`, which is the default
  `LIBDEPS`. Without a PlatformIO build:

  ```bash
  pip install platformio
  pio pkg install --storage-dir /tmp/libdeps \
      -l "fischer-simon/Esp32Lua@^5.4.7" -l "bblanchon/ArduinoJson@^7.0.0"
  make LIBDEPS=/tmp/libdeps
  ```

## Running

```bash
make                              # build with ASan + UBSan, run everything
make TESTS=tests/timers.lua       # one script
make FILTER="cancel"              # cases whose name contains the text
make coverage                     # gcov build, table, check against the baseline
make coverage-update              # raise the baseline to what was measured
make clean
```

`make` exits non-zero when a case fails. Every case runs in its own
forked process, so the timer pool, bus subscriptions and fake NVS are
empty at the start of each case, and a crash or sanitizer report fails
that case only. To step through one case in a debugger:

```bash
gdb --args build/asan/bindtest --no-fork --filter "re-armed" lib/t.lua tests/timers.lua
```

## What is tested

| Script | Firmware source | Lua surface |
|--------|-----------------|-------------|
| `tests/timers.lua` | `timer_bindings.cpp` | `ez.system.set_timer`, `set_interval`, `cancel_timer`, `defer()`, the `processLuaTimers` tick |
| `tests/bus.lua` | `bus_bindings.cpp`, `lua_protect.cpp` | `ez.bus.*`, `MessageBus` posting from C++, out-of-memory delivery (`host.mem_limit`, `host.deliver`) |
| `tests/prefs.lua` | `prefs_bindings.cpp` | `ez.storage.get_pref`, `set_pref`, `remove_pref`, `clear_prefs`, `list_prefs` |
| `tests/mesh_codec.lua` | `mesh_codec_bindings.cpp`, `mesh/datagram.cpp` | `ez.mesh.req_pack` / `req_unpack` / `resp_pack` / `resp_unpack` / `caps_pack` / `caps_unpack` |
| `tests/spam.lua` | `spam_bindings.cpp` (links `mesh/spam_filter.cpp`, not gated: its logic is tested by `tools/tests/spam_filter`) | `ez.mesh.spam_*` |
| `tests/companion.lua` | `companion_bindings.cpp`, `mesh/companion_proto.cpp` | `ez.companion.*` |
| `tests/crypto.lua` | `crypto_bindings.cpp` | `ez.crypto.*` |
| `tests/compression.lua` | `compression_bindings.cpp` | `ez.compression.inflate` |
| `tests/json.lua` | `json_codec.cpp` | `ez.storage.json_encode` / `json_decode` |

The binding files are compiled unmodified from `src/`. What is not the
firmware:

| Stand-in | Replaces | Notes |
|----------|----------|-------|
| `tools/fuzz/shims/Arduino.h` | Arduino core | `millis()` returns `host::clockMs`; `Serial` output goes to `host.logs()`. Shared with the fuzzers. |
| `shims/Preferences.h`, `shims/nvs.h`, `shims/host_nvs.h` | Arduino Preferences, NVS | In memory. Keeps typed entries, the 15-character key limit and the 3999-byte string limit, and the return values of the real library. |
| `../history/ez_crypto_openssl.cpp`, `host/ed25519_openssl.cpp` | `util/ez_crypto.cpp` (PSA), rweather Ed25519 | Real primitives from OpenSSL, so known-answer tests are meaningful. They test the binding, not the device's crypto. |
| `tools/fuzz/shims/miniz.h`, `mbedtls/base64.h`, `esp_random.h`, `esp_heap_caps.h` | ROM miniz, mbedTLS, hardware RNG, PSRAM | Shared with the fuzzers; the RNG is a fixed-seed generator. |
| `host/main.cpp` | `LuaRuntime`, `loop_pacer`, the log buffer | Only the symbols the bindings link against. |

The VM is built by `tools/host/lua_vm.mk`, which the fuzzers use too. It
has the firmware's `luaconf.h`: integers are 32-bit and floats are
single precision, so `4000000000` is a float in a test script just as it
is on the device.

## Writing a test

Add cases to the script for the binding, or add `tests/<name>.lua`; every
`tests/*.lua` is run.

```lua
t.test("a cancelled one-shot does not fire", function()
    local fired = 0
    local h = ez.system.set_timer(50, function() fired = fired + 1 end)
    ez.system.cancel_timer(h)
    host.advance(200)
    t.eq(fired, 0)
end)
```

Asserts (`lib/t.lua`); each raises on failure, which ends the case:

| Call | Passes when |
|------|-------------|
| `t.eq(got, want [, what])` | equal; tables are compared recursively, and `1` is not `1.0` |
| `t.ok(value [, what])` | `value` is truthy |
| `t.raises(fn [, text [, what]])` | `fn` raises an error containing `text` |
| `t.hex(s)`, `t.unhex(h)` | (helpers) bytes to lowercase hex and back |

The `host` table plays the hardware's part:

| Call | Effect |
|------|--------|
| `host.advance(ms [, step])` | Moves the clock forward `ms` in steps of `step` (default 1 ms) and runs one update pass after each step |
| `host.tick()` | One update pass without moving the clock: timers and deferred coroutines, then queued bus messages, the order `LuaRuntime::update()` uses |
| `host.now()`, `host.set_millis(n)` | Reads or sets `millis()` |
| `host.due_in()` | `luaTimersMsUntilDue()`, or nil when no timer is active |
| `host.take_work()` | Number of `loop_pacer::noteWork()` calls since the last call |
| `host.logs()` | Lines printed through `LOG()` / `Serial` since the last call |
| `host.nvs_seed(key, type, value)` | Writes an NVS entry of a given type (`int8` .. `uint64`, `string`, `blob`), as C++ code would |
| `host.nvs_type(key)` | Stored type of a key, or nil |
| `host.nvs_fail_writes(on)` | Makes every NVS write fail, as on a full partition |
| `host.bus_post(topic [, text])`, `host.bus_post_table(topic, n)` | `MessageBus::post` / `postTable` from C++; the table is `{ value = n }` |
| `host.mem_limit(extra)` | Caps the Lua heap at current use plus `extra` bytes (after a full GC); `nil` removes the cap |
| `host.deliver(co, n)` | Hands suspended coroutine `co` an `n`-byte string the way `AsyncIO` and `ez.http` deliver results (`nil, "out of memory"` when it does not fit), resumes it and returns its results; clears the cap |

Check behaviour a caller depends on: the bytes of an encoded frame
written out from the format description, the time a callback fires, what
is returned for bad input. For crypto and codecs use values from a
standard or computed by another tool, not by the function under test.

## Bringing a binding into the harness

1. If the file mixes pure logic with hardware calls, move the pure part
   into its own `*_bindings.cpp` without hardware headers, with a
   `register...Functions(L)` that adds it to the module table.
   `timer_bindings.cpp` (out of `system_bindings.cpp`) and
   `prefs_bindings.cpp` (out of `storage_bindings.cpp`) are examples.
   Move the code verbatim; `tools/generate_lua_docs.py` reads the
   `@lua` annotations from any `*_bindings.cpp`.
2. Add the file to `FIRMWARE_SRCS` in the `Makefile` and register it in
   `createVm()` in `host/main.cpp`.
3. Add a shim only for what the file includes, and keep its behaviour
   that of the real library; say in its header comment what it models.
4. Write the tests, then `make coverage-update` and commit
   `coverage-baseline.json` with the new file's entry.

## Coverage gate

`make coverage` rebuilds with `--coverage`, runs the tests and prints
line coverage for each file in `FIRMWARE_SRCS`. `coverage.py` compares it
with `coverage-baseline.json` and fails when

- a file is more than `tolerance_pp` (1.0) points below its `baseline`,
- a file is below its `floor`,
- the total is below the baseline `total`, or
- a measured file has no entry, or an entry has no measured file.

The "Binding tests" job in `.github/workflows/pr-build.yml` runs this on
every pull request and writes the table to the job summary.

When coverage goes up, run `make coverage-update` and commit the JSON:
baselines and the total only move up, floors stay. A new file gets a
floor 10 points under its coverage, rounded down to a multiple of 5. To
lower a number (code was removed, or a branch cannot be reached on the
host), edit the JSON by hand and give the reason in the commit message.
The same goes for the total when a newly added file has lower coverage
than the rest and pulls the total down.

The baseline is measured with the compiler CI uses (gcc 13 on Ubuntu
24.04). Another gcc can count a few lines differently. If your local
numbers disagree with CI, take them from the `binding-coverage` artifact
of the CI run, which holds `coverage.json` in the baseline's format.

## Not covered

Bindings that need a display, radio, filesystem, WiFi or audio are not
built here; `tools/remote/tests/` exercises them on a device. Within the
built files, the lines that stay unreached are allocation failures,
failures of the crypto primitives themselves, and `datagram::parseEnvelope` /
`companion_proto::encodePathLen`, which have no Lua binding in these
files.
