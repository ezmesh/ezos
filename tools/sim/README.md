# ezOS simulator

Runs the real ezOS on a PC or in a browser: the firmware's C++ sources
(Lua runtime, `ez.*` bindings, display driver, MeshCore, storage, timers,
the message bus) and the same embedded Lua, built against a host HAL
instead of the ESP32. Nothing in `lua/` is mocked, so what you see is what
the device runs, minus the hardware listed under [Known gaps](#known-gaps).

Two targets come from one source tree:

- **native**: a Linux binary with an SDL2 window (`build/native/ezos-sim`)
- **web**: WebAssembly plus a page (`web/dist/`), built with Emscripten

## Prerequisites

- The PlatformIO libraries the firmware uses (Esp32Lua, ArduinoJson,
  LovyanGFX, Crypto, TinyGPSPlus, JPEGENC, PNGenc). After any `pio run` or
  `pio pkg install -e t-deck-plus` they are in
  `.pio/libdeps/t-deck-plus`, which is the default `LIBDEPS`.
- Python 3 (the same code generators `pio run` uses).
- Native: a C++17 compiler and SDL2 development files (`libsdl2-dev`).
  Without root you can unpack the package locally and point the build at
  it:

  ```sh
  apt-get download libsdl2-dev && dpkg-deb -x libsdl2-dev_*.deb ~/.local/sdl2dev
  R=~/.local/sdl2dev/usr
  export SDL2_CFLAGS="-I$R/include/SDL2 -I$R/include -I$R/include/x86_64-linux-gnu -D_REENTRANT"
  export SDL2_LIBS="-L$R/lib/x86_64-linux-gnu -l:libSDL2-2.0.so.0"
  ```

  This works as long as the SDL2 runtime library is installed.
- Web: [emsdk](https://emscripten.org/docs/getting_started/downloads.html)
  (`git clone https://github.com/emscripten-core/emsdk ~/emsdk && cd ~/emsdk
  && ./emsdk install latest && ./emsdk activate latest`). Emscripten builds
  its own SDL2 port the first time.

## Native

```sh
cd tools/sim
make            # build/native/ezos-sim
make run        # build, then run with state in tools/sim/sim-data/
make run ARGS="--size 480x222 --zoom 3"
```

| Option | Meaning |
|--------|---------|
| `--size WxH` | Panel size, default `320x240`. Lua sees it through `ez.display.get_width()/get_height()` exactly as it sees the T-Deck's panel. |
| `--zoom N` | Integer window scale (default 2). |
| `--data DIR` | State directory: `DIR/fs` is `/fs` (LittleFS), `DIR/sd` is `/sd`, `DIR/nvs.txt` is NVS. Default `./sim-data`. |
| `--fs-dir`, `--sd-dir`, `--nvs` | Override one of those paths. |
| `--no-sd` | Boot without an SD card. |
| `--headless` | No window (SDL dummy driver); for scripts and CI. |
| `--exit-after MS` | Quit after MS milliseconds. |
| `--screenshot FILE` | Write a 24-bit BMP of the screen on exit. |
| `--lua CODE` | Run a Lua chunk just before the screenshot / exit. |
| `--lua-wait MS` | Keep running MS milliseconds after `--lua` (default 1000). |
| `--keys STEPS` | Scripted input, see below. |
| `--demo` | Run the demo world (see below). |
| `--demo-speed N` | Demo world schedule N times faster (1..20). |
| `--remote-pty LINK` | Serve the remote-control protocol on a pseudo-terminal, symlinked at LINK. |

NVS is a text file (`namespace key type hex-value` per line), so prefs can
be read or edited by hand while the simulator is not running. A fresh
state directory boots into onboarding like a new device; to skip it:

```sh
./build/native/ezos-sim --data sim-data --exit-after 3000 --lua "ez.storage.set_pref('onboarded', '1')"
```

### Input

The T-Deck keyboard has alt and shift but no Ctrl, Esc or Tab (see
`CLAUDE.md`). On the PC:

| PC | T-Deck |
|----|--------|
| letters, digits, punctuation | the same characters |
| Left Alt + key | alt + key (shortcuts, Alt+M menus) |
| Backspace | Backspace, the back key |
| Enter, middle mouse button | Enter / trackball click |
| arrow keys, mouse wheel | trackball |
| left mouse button (drag) | touch screen |
| Esc, Tab, Delete, Home, End | specials the remote tool can also send |

Ctrl+key is passed through with ctrl set, like `ez_remote.py --ctrl`;
on-device shortcuts must not depend on it.

`--keys` takes comma-separated steps run after boot: a number waits that
many ms; `enter`, `back`, `up`, `down`, `left`, `right`, `esc`, `tab`,
`delete`, `home`, `end`, `space`, `comma` or a single character press a
key; prefix `alt+`, `shift+`, `ctrl+` add modifiers; `touch:X:Y` taps.

```sh
./build/native/ezos-sim --keys "3000,right,right,enter,1500" --exit-after 6000 --screenshot map.bmp
```

### Remote control

`tools/remote/ez_remote.py` talks to the simulator through a PTY, so the
same commands work on the simulator and the device:

```sh
./build/native/ezos-sim --remote-pty /tmp/ezsim &
python tools/remote/ez_remote.py /tmp/ezsim --info
python tools/remote/ez_remote.py /tmp/ezsim -e "return ez.display.get_width()"
python tools/remote/ez_remote.py /tmp/ezsim -s shot.png
```

Without `--remote-pty`, serial output (the firmware's `Serial` and
`LOG()`) goes to stdout.

### Screen survey

`survey.sh` screenshots a list of screens at several sizes, to see which
layouts assume 320x240:

```sh
sh tools/sim/survey.sh /tmp/survey "320x240 480x222 240x135"
```

## Web

```sh
source ~/emsdk/emsdk_env.sh
cd tools/sim
make web        # web/dist/index.html, .js, .wasm, .data
make serve      # http://127.0.0.1:8080/
```

Any static file server works (`python3 -m http.server -d web/dist`);
`web/serve.py` only adds no-cache headers. Opening `index.html` from disk
does not work, since the browser will not fetch the `.wasm` from `file://`.

Click the canvas to give it the keyboard. Options go in the URL:
`?size=480x222`, `?nosd=1`, `?reset=1` (wipe saved state), `?demo=0`
(no demo world), `?onboarding=1` (run the first-boot wizard on a fresh
state), `?screen=calculator` (open a screen after boot; the names are the
`SCREENS` whitelist in `web/shell.html`). The page scales the canvas by
whole numbers to fit, and has a key strip for phones. The docs site
publishes this build at https://ezme.sh/sim/ (`.github/workflows/docs.yml`).

## Demo world

`--demo` (always on in the web page unless `?demo=0`) fills the
simulator with a made-up neighbourhood, implemented in
`hal/src/demo_world.cpp` and never compiled into the firmware:

- 12 fictional nodes around Greenwich Park, London, with Ed25519 keys
  from `SHA-256("ezos-demo-node-<n>-<salt>")`. They send signed ADVERTs
  (fast first round, then every 6-12 s) with varying RSSI/SNR and paths.
- The `#demo` hashtag channel, joined automatically, with scripted lines.
- Juniper, the demo contact: ACKs DMs sent to it and answers with canned
  text; it also sends one DM unprompted after 45 s.
- Overheard traffic for the sniffer and radio monitor: ACK, PATH,
  ANON_REQ, REQ, RESPONSE, TXT_MSG, TRACE and GRP_DATA between demo
  nodes, and a noise floor around -117 dBm (-104 dBm when busy).
- GPS: NMEA on Serial1 walking a 20-minute loop. Battery: a 40-minute
  cycle between 95 % and 35 %. Wi-Fi reports a connection to `ezOS-Demo`.
- Map: `data/sd/maps/greenwich.tdmap` (zoom 12-15, about 300 KB) covers
  the nodes and the GPS loop. The demo sets it as the default map when
  none is set, so the Map opens on Greenwich with the nodes and the
  moving GPS position. Map data (c) OpenStreetMap contributors, under the
  ODbL; how it was built is in `data/sd/maps/README.md`.

`--demo-speed N` runs the schedule N times faster (the page's Speed x5).
The page's buttons call `sim_web_demo()` (pause, speed, busy radio, DM
now). `tools/tests/sim_smoke/demo.sh` checks that all of it arrives.

- `/sd` is MEMFS, filled from `data/sd/` at build time; it resets on reload.
- `/fs` and NVS live under an IndexedDB-backed directory and persist per
  browser. A fresh profile starts `/fs` from `data/fs/`.
- The loop runs from `emscripten_set_main_loop`, one pass per animation
  frame plus extra passes while input or bus messages are queued. Nothing
  blocks: FreeRTOS calls that would wait return to the loop instead (see
  below).
- Frames go to the canvas through SDL's software renderer (a 2D canvas),
  not WebGL, so the page also draws in browsers without WebGL.
  `tools/tests/sim_smoke/web.mjs URL` loads the page in headless Chromium,
  with and without WebGL, and fails if the canvas stays black; CI runs it
  after the web build.

## How it fits together

- `hal/include/` shadows the Arduino, ESP-IDF, FreeRTOS, LittleFS/SD,
  Preferences and RadioLib headers the firmware includes. `-Ihal/include`
  comes first, so firmware files compile unmodified.
- `hal/src/` implements them: host directories for the filesystems, a
  file-backed NVS, `esp_timer`/`millis` from the monotonic clock,
  `esp_fill_random` from the OS RNG, `ez_crypto` on rweather/Crypto
  instead of PSA.
- FreeRTOS is cooperative. A task function runs inside the main loop; when
  it would block (empty queue receive, `vTaskDelay`) the shim unwinds it
  with an exception and re-enters it from the top on a later pass. The
  firmware's tasks are loops around a blocking receive, which this fits.
  Blocking sends to a full queue grow it; mutexes never block.
- The display uses the firmware's own `Display` class. `display.h`
  includes its panel definition through `EZ_DISPLAY_PANEL_HEADER`: the
  device build uses `src/hardware/display_panel.h` (ST7789 on SPI), the
  simulator `hal/include/sim_display_panel.h` (LovyanGFX's `Panel_sdl`).
- `host/sim_main.cpp` does what `src/main.cpp` does: the same init order
  and the same `loop()` body, plus SDL input and the exit hooks above.
- The radio is the firmware's `Radio` driver on a simulated SX1262
  (`hal/include/RadioLib.h`). Transmissions take the computed LoRa time on
  air. Where frames go is a `sim::RadioLink`
  (`hal/include/sim_radio_link.h`); the default `NullRadioLink` drops
  them, like a node with nobody in range. A mesh between simulator
  instances is a `RadioLink` implementation and needs no other change.

## Known gaps

| Area | State |
|------|-------|
| LoRa radio | Null link: sends complete, nothing is received. With `--demo`, the demo world's nodes. |
| WiFi, raw sockets, ESP-NOW, Bluetooth | `ez.wifi/net/espnow/ble` report the hardware as off; other calls return `nil, "... not available in the simulator"` (logged once each). |
| HTTP | `ez.http.*` not available (same error). |
| OTA | `ez.ota.*` not available; status getters return "no update pending". |
| Audio and voice | `ez.audio.*` / `ez.voice.*` are silent no-ops. |
| GPS | The u-blox driver runs but never gets NMEA, so there is no fix. |
| USB mass storage, SD format | Refused. |
| Battery | Reads full, never charging. |
| Keyboard matrix | `readRawMatrix` reports nothing held; key remaps are accepted but not applied. |
| Map | Reads `.tdmap` archives from the SD directory (`maps/`), as on the device. `data/sd/maps/greenwich.tdmap` is bundled (map data (c) OpenStreetMap contributors, ODbL). |
| WiFi remote | Disabled; use `--remote-pty`. |

The sample SD card is deliberately small. Copy more into `data/sd/` (web,
rebuild) or the state directory's `sd/` (native).
