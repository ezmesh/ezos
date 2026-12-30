# ezOS Project Guidelines

ezOS is a complete embedded operating system for the LilyGo T-Deck Plus
(ESP32-S3 with LoRa). C++ firmware handles hardware drivers and mesh
networking; Lua scripts (embedded into firmware at build time) handle the
UI and all application logic; MeshCore is the on-air protocol.

## Building, flashing, and serial access

```bash
pio run            # build only
pio run -t upload  # build + flash
```

Lua scripts under `lua/` are embedded into the firmware at build time, and
`require()` resolves embedded scripts before LittleFS -- so both Lua and
C++ changes require a full rebuild and flash.

`scripts/embed_lua_scripts.py` strips each script, compiles it to Lua 5.4
bytecode (`tools/bin/luac32`) and stores it raw-deflated (level 9), one
stream per module, coded against a shared 32 KB dictionary (issue #390):
`train_dictionary()` picks the byte segments most modules share
(simplified zstd COVER, deterministic), the dictionary is embedded once
(deflated, ~15 KB), and each module is compressed with `zdict=`. Saves
~100 KB over plain streams. Each table entry has a `dict` flag;
`EZ_LUA_DICT=0 pio run` embeds plain streams for bisecting. At runtime
`ez_inflate::inflate_alloc_dict()` inflates the dictionary once into a
persistent PSRAM workspace (dictionary + 64 KB), inflates each module
right after it so back-references reach it, and copies the module out
(mutex; busy or > 64 KB falls back to a private dictionary copy). Host check after a build:
`python3 tools/tests/embedded_lua_dict.py`. Markdown under `lua/docs/`
is deflated without a dictionary.
`embedded_lua::load_script()` / `embedded_docs::load_doc()` inflate one
entry into a new PSRAM buffer with the ROM tinfl (`src/util/ez_inflate`),
and the caller `free()`s it (`embedded_lua::EmbeddedScript` does that
for you); `has_script()` checks existence without inflating. The
embedder's budget covers Lua and docs together, deflated: warn at 700 KB,
fail at 768 KB. It is a growth guard, not a hardware limit; the 4 MB app
slot is the real bound (see the flash usage report under "Memory and
storage budget").

The platform is pinned (`espressif32@9.0.0` = Arduino-ESP32 4.0 on
ESP-IDF 6 / mbedtls 4). Don't float it. mbedtls 4 only exposes PSA
Crypto, so firmware code must not call `mbedtls_aes_*`, `mbedtls_md_*`,
`mbedtls_sha256_*`, `mbedtls_gcm_*` or `mbedtls_pkcs5_*`: use the
wrappers in `src/util/ez_crypto.h` (PSA-backed, still hardware AES/SHA).
They also build on 8.0.0 (IDF 5), which helps when bisecting a core
regression.

The T-Deck envs (`t-deck-plus`, `t-deck-plus-sdcard`) build with
`framework = arduino, espidf` (issue #309): ESP-IDF v6.1.1 is compiled
from source with Arduino as a component, so sdkconfig options the
prebuilt Arduino libs lack (power management, tickless idle) can be
set. `heltec_v3_home` builds the same way since automatic light sleep
(see "Home node", Power): `board_build.cmake_extra_args` passes
`-DSDKCONFIG_DEFAULTS=sdkconfig.defaults;sdkconfig.home` and
`-DEZ_HOME_NODE=1`. `sdkconfig.home` only lists what differs from the
T-Deck (8 MB flash, `partitions_home_8MB.csv` = Arduino's
`default_8MB.csv` layout, which must never change because OTA replaces
the app only; no PSRAM, so allocations stay internal). `EZ_HOME_NODE`
makes `src/CMakeLists.txt` pick the home sources instead of everything
but `src/home/`; `build_src_filter` is ignored by ESP-IDF builds, so add
new home-node files outside `src/home/` and `src/mesh/` to the regex
there too.
- `sdkconfig.defaults` is the source of truth: the prebuilt libs'
  sdkconfig plus the `qio_opi` overlay (octal PSRAM, WiFi dynamic TX
  buffers), with ezOS changes appended at the end. PlatformIO generates
  `sdkconfig.<env>` from it (git-ignored); delete that file after
  editing the defaults, or the old values stick.
- `dependencies.lock` pins the IDF component-manager deps of the Arduino
  component; they are fetched into `managed_components/` (git-ignored,
  ~650 MB, cached in CI with the lock and defaults in the cache key).
- `CMakeLists.txt` + `src/CMakeLists.txt` replace `build_src_filter`
  for these envs: `src/home/` is excluded there. IDF compiles
  components with `-Werror=all`; `src/CMakeLists.txt` turns that back
  into warnings for our sources.
- `CONFIG_APP_REPRODUCIBLE_BUILD=y` keeps the build date out of the
  bootloader, so the OTA bootloader compare only fires when the
  bootloader really changed. The first OTA from a pre-#309 build does
  report `bootloader_differs` (same layout, new IDF build); "keep" is
  fine. The partition table is unchanged.
- `CONFIG_PM_ENABLE` is on (step 2): `loop_pacer::begin()` calls
  `esp_pm_configure()` with min 80 MHz, so APB stays 80 MHz and no
  driver needs an APB lock; the pacer moves the max between 240 and 80
  instead of calling `setCpuFrequencyMhz()` (don't call that: it
  bypasses esp_pm). `ez.bench.pm_dump()` returns `esp_pm_dump_locks()`
  with time-in-mode (`CONFIG_PM_PROFILING`). Known lock holder: the I2S
  driver keeps an APB_FREQ_MAX lock while its channel is enabled.
- A clean build takes ~5 minutes on 12 cores (IDF + Arduino from
  source); incremental builds only recompile what changed.

LovyanGFX must stay >= 1.3.1: older versions fill
`spi_bus_config_t` with 0xFF, which IDF 6 reads as an invalid
`dma_burst_size` and boot-loops in display init.

Serial is shared by the remote-control protocol and logging. Anything
that writes to `Serial` from a task other than `loop()` must go through
`LOG()` (which takes `serial_lock()`), or its text can land inside a
remote-control frame and desync the host tool.

**Never use `stty`, `pio device monitor`, `minicom`, or any other
interactive serial monitor.** The user usually has one open already, and
the second consumer steals the port. Use the remote-control tool instead
(see "Remote control" below).

**Port assignments** (the dev bench): two T-Decks on `/dev/ttyACM0` and
`/dev/ttyACM1` (USB JTAG serial), and two Heltec V3 home nodes on CP2102
UARTs at 115200, `/dev/ttyUSB0` and `/dev/ttyUSB1`. ttyUSB numbers follow
plug order, so tell the home nodes apart by `status` (node name) rather
than by number. Flash a home node only with
`pio run -e heltec_v3_home -t upload --upload-port <port>` (no erase: NVS
holds its WiFi, pairing and link secret), and keep both on the same LAN
link frame version -- flash them together when the link format changes.
If a port isn't present, ask the user to plug the device in.

**Don't send to public mesh channels** (e.g. `public <msg>` via
meshcore-cli) -- the public channel is shared with real users. Only DM
the user's own devices for testing.

## Commit messages

All commits **must** use [Conventional Commits](https://www.conventionalcommits.org/):
`type(scope): description`. Allowed types: `feat`, `fix`, `build`,
`chore`, `ci`, `docs`, `refactor`, `perf`, `test`, `style`. A `commit-msg`
hook rejects non-conforming messages, and `@xtr-dev/changelog` parses
these prefixes -- skipping a prefix means the change won't appear under
the right changelog heading.

## Keyboard layout (T-Deck Plus)

The on-device QWERTY keyboard is **not** a PC keyboard: **no Ctrl, no
Esc**, no Shift-lock, no function keys, no Tab. See `tdeck keyboard.png`
in the repo root for the photographed layout.

Physical layout:
- Row 1: `Q W E R T Y U I O P` + Backspace
- Row 2: `A S D F G H J K L` + Enter
- Row 3: `alt Z X C V B N M $`
- Row 4: `0` (mic / 0), `space` (LILYGO logo'd), `sym`, plus two small
  black side keys (microphone / speaker).

Modifiers: **`alt`** and **`shift`** (two physical shift keys, both at
matrix positions `SHIFT1`/`SHIFT2` in `src/hardware/keyboard_matrix.h`,
either sets `key.shift`). `sym` is a third modifier for the punctuation
layer. Numbers and most punctuation are `alt+letter`, **not** a number
row.

Shortcut rules:
- **Never use `key.ctrl` for an on-device shortcut.** The remote tool can
  send it; a user in the field cannot. Use `key.alt` for primary
  shortcuts (Save, Open, New) or expose actions via the M-key (Alt+M)
  context menu.
- **Never rely on `ESCAPE` as the only exit.** The dedicated back-arrow
  icon sends `BACKSPACE`; screens must always treat
  `key.special == "BACKSPACE"` as back/cancel. `ESCAPE` is fine as a
  remote-tool synonym, never as the sole binding.
- Hint text should say "Back" or use the back-arrow glyph, never "ESC".
- The device is held two-handed and thumbed. Single-tap and Alt+letter
  combos are fine. Alt+Shift combos are reachable but reserved for
  system-level global chords (e.g. the input-lock toggle), not per-screen
  actions.
- Don't steal keys the user might want to type as text (e.g. editor
  must not bind bare `s` for Save).
- The trackball acts like arrow keys; design shortcuts to also work
  without taking a hand off the keys.

When porting code/docs that mention Ctrl, replace with Alt and re-test
the chord on the device, not the remote tool.

## On-device font character set

**Scope:** this section applies ONLY to strings rendered by the on-device
bitmap fonts -- any Lua `draw_text` call, the on-device markdown viewer
(`lua/ezui/markdown.lua`), and the firmware-embedded markdown under
`lua/docs/manual/`. It does NOT apply to PR bodies / titles, issue text,
GitHub comments, code comments, host-side tools, or anything that only
renders on github.com or in a normal terminal. Those surfaces are
Unicode-capable; substituting `--` for em-dashes or `->` for arrows there
just makes the text harder to read.

**Commit descriptions are a partial exception.** They appear on-device in
the What's New screen (`lua/screens/settings/whats_new.lua`), which runs
them through `util.charset.display()`. That helper maps the common
typographic characters (em-dash, en-dash, ellipsis, curly quotes, bullet,
middle dot, arrows) to ASCII and keeps emoji that have a glyph (see
"Emoji" below) -- but any other non-ASCII character (e.g. accented
letters) becomes `?`. Prefer ASCII in commit subjects so on-device
changelog entries don't lose characters.

`util.charset` is the one display sanitiser: `display(s)` (keeps drawable
emoji) and `ascii(s)` (pure ASCII). `util.chat_ascii.text` and the screen
helpers call it rather than keeping their own mapping tables.

Every on-device font is a 1-bit bitmap (no antialiasing). Word fonts are
Ark Pixel 10/12/16 proportional (`ark10`/`ark12`/`ark16`; the legacy
`tiny_aa`/`small_aa`/`medium_aa`/`large_aa` and `next11/13/17` names alias
onto them), generated with `python tools/gen_bdf_font.py --prop
ark-pixel-12px-proportional-latin.bdf --name ArkPixel12`. They cover
printable ASCII plus the Latin-1, punctuation and arrow glyphs that fit the
ASCII cell (accented capitals do not). Bold is synthesised by drawing twice
1 px apart. `mono` is Cozette 6x13 (`--cell 6x13 --ascent 10`), which also
has `· × — ’ … ‹ › − ↵ ▶ ◀ ✓` (`EXTRA_CODEPOINTS`). Spleen
(`tiny`/`small`/`medium`/`large`) covers printable ASCII only. Large text
(`ez.display.set_text_step`, pref `text_size`) moves word fonts one step
up and `mono` to Spleen 8x16; step 2 (`xlarge`) goes up to Spleen 12x24. Sources go in the git-ignored `tools/fonts/`;
licenses are in `src/fonts/LICENSES/`. Treat anything outside printable
ASCII as unsafe unless you know which font draws it.

Common offenders: em-dash (`U+2014`), en-dash (`U+2013`), middle dot
(`U+00B7`), bullet (`U+2022`), ellipsis (`U+2026`), curly quotes, arrows
(`U+2192`/`U+2190`). External-API strings (GPS names, channel names,
contact names) are a frequent source -- sanitize before display.

Safe substitutes: `--` or ` - ` (dashes), `|` (separator), `...`
(ellipsis), `-`/`*` (bullet), `->`/`<-` (arrows), straight `"`/`'`
(quotes).

**Applies equally to docs.** Markdown under `lua/docs/manual/` is
embedded and rendered by `lua/ezui/markdown.lua` with the same fonts --
non-ASCII renders as `[]` there too. The auto-generated `docs/manual/`
and `docs/api/` trees served on GitHub Pages are tolerant either way,
but the source the renderer reads must not be.

If a glyph is genuinely needed, extend the bitmap font (font generator
with wider range); otherwise stay ASCII in any string reaching
`draw_text`.

### Emoji

`draw_text` / `text_width` draw emoji inline as 1-bit square glyphs, in
the text colour. Table: `src/fonts/emoji_glyphs.cpp`, generated by
`python tools/gen_emoji.py` (`--download` fetches the pinned sources into
git-ignored `tools/fonts/emoji/`, `--preview 1F600` prints glyphs). It
holds every fully-qualified single-codepoint emoji of Unicode 17.0 at or
above U+2000 (1389, about 75 KB of flash): 16 px from GNU Unifont 18.0.02,
12 px from Noto Emoji rasterised at 11 px, both OFL-1.1 (licenses in
`src/fonts/LICENSES/`). About 100 of the most used emoji (faces, hearts,
hands, common symbols) plus the `placeholder` and `flag` glyphs are hand
drawn in `tools/icons/emoji_overrides.txt` (12 px, 1 px strokes, 1 px
margin); edit that file and regenerate.

Size class follows the font height: 12 px next to 10-13 px fonts, 16 px
next to 16 px fonts, 12 px at 2x next to 24 px fonts. The glyph is
centred on the text line, so a 12 px emoji next to `ark10` overhangs the
cell by 1 px. `ez.display.set_emoji_scale(1..3)` scales emoji only (chat
bubbles use 3x for one emoji, 2x for two or three); reset it to 1.

Segmentation lives in pure `src/util/emoji_text.{h,cpp}` (host test
`tools/tests/emoji_text.cpp`, fuzz target `emoji_text`). A font glyph
always wins, so Ark's arrows and Cozette's `✓ ▶ ◀` are unchanged. A
cluster is a base emoji plus U+FE0E/FE0F, skin tones U+1F3FB-1F3FF,
keycap U+20E3, tags U+E0020-E007F and ZWJ joins: ZWJ sequences and
skin-tone variants draw as the base emoji; a regional-indicator pair
draws as a generic flag; a stray modifier has zero width. A codepoint in
the emoji blocks (U+1F000-1FAFF, 2600-27BF, 2300-23FF, 2B00-2BFF,
25A0-25FF and a few singles, `emoji_text::isEmojiRange`) without a glyph
draws a dotted placeholder, never `[]`.

Sanitizers keep emoji the renderer draws (a glyph, or the placeholder
for the emoji blocks above): `util.charset.display()` (ASCII policy plus
emoji, used by `dl.ascii`, notifications, Desktop, chat bubbles) and
`charset.map_non_emoji(s, fn)` (keeps emoji clusters, applies `fn` to the
rest; used by `util.chat_ascii`, What's New and the name sanitizers in
Map / Nodes / Search). Both need `ez.display.has_emoji`, so without the
binding (host tests, older firmware) they reduce to ASCII; keep the Lua
range list in `charset.lua` in step with `emoji_text::isEmojiRange`. Cursor movement, Backspace,
wrapping and truncation step by `charset.next_boundary` /
`prev_boundary` so a cluster is never split. Firmware-embedded markdown
under `lua/docs/manual/` should still stay ASCII.

## Project structure

```
ezos/
├── src/                    # C++ firmware
│   ├── main.cpp           # Boot sequence, main loop
│   ├── hardware/          # Display, keyboard, radio, GPS drivers
│   ├── mesh/              # MeshCore (identity, routing, crypto)
│   ├── lua/bindings/      # C++ wrappers for Lua APIs (@lua-annotated)
│   └── remote/            # USB remote-control protocol
├── lua/                    # Lua, embedded into firmware
│   ├── boot.lua           # Entry point (service init, apply settings)
│   ├── core/              # Module infrastructure
│   ├── engine/            # Long-lived helpers (audio_engine, highscores)
│   ├── ezui/              # Declarative UI framework (see below)
│   ├── screens/           # Screen definitions
│   ├── services/          # Background services
│   └── util/              # Shared helpers
├── scripts/                # Build-time generators (Lua embedder)
├── tools/                  # Host utilities (maps, remote, doc gen, ...)
├── console/                # Browser-based flasher + first-boot
│                          #   pref pre-seed (hosted at
│                          #   ezme.sh/console/).
│                          #   src/{nvs,flash,github,protocol,ui};
│                          #   vite base=/console/, outDir=../docs/console
└── docs/                   # User manual + Lua API reference
```

## UI system (ezui)

### Declarative screen model

Screens define `build(state)` returning a node tree. `set_state()`
triggers automatic rebuild + redraw.

```lua
local MyScreen = { title = "My Screen" }

function MyScreen:build(state)
    return ui.vbox({ gap = 4 }, {
        ui.title_bar("My Screen", { back = true }),
        ui.text_widget({ text = state.message or "Hello" }),
    })
end

function MyScreen:on_enter(resumed) -- pushed (false) or uncovered (true)
function MyScreen:on_leave()      -- screen paused (another pushed on top)
function MyScreen:on_exit()       -- screen popped off the stack
function MyScreen:handle_key(key) -- input not handled by focused nodes
```

Lifecycle contract (issue #439): `screen.push` calls `on_enter(false)`
once; `screen.pop` calls `on_enter(true)` on the screen underneath every
time something on top of it closes (dialog, Alt+M sheet, lockscreen,
power countdown, child screen). Refresh the view on resume, but start
timers and bus subscriptions only when `resumed` is false (or guard them
on the handle), and free them in `on_exit`. A timer stopped in
`on_leave` (games, Logs polling) is restarted on resume. Games keep the
round in progress on resume. `tools/tests/screen_lifecycle.lua` checks
timer and subscription counts across overlay push/pop for the screens
that own them; add new ones there.

### Actions menu (Alt+M) and letter shortcuts

A screen def's `menu(self)` returns the items of its actions sheet
(`screens/dialog/menu`; item fields `title`, `subtitle`, `on_press`,
`disabled`, `key`). `screen.handle_input` opens it on Alt+M *before*
the screen's `handle_key`, so a screen that answers "handled" to every
key cannot swallow the chord (skipped while a text field is editing).
Touch doors, all injecting Alt+M: the "more" icon (pixel icon `more`)
at the right end of the top bar, drawn whenever the def has `menu`
(`screen.has_menu`, hit target `screen.more_hit_x`); on `fullscreen`
screens a 1 s hold in the top-right corner. `dl.draw_hint_bar` picks its hints through
`lua/ezui/hints.lua` (#500/#501): the focused widget's hints (node field
`hints`, a list or `function(node)`, `false` to opt out; defaults for
toggle, slider, dropdown, button and editing text_input) go first and
replace the screen's `enter`/`lr` hints, so screen-level hints should
only list keys that hold for every row (`ud`, letters, `back`); pass
`context = false` on the hint bar node to skip the merge. It adds
"Alt+M more" (before Back) when the screen has a menu and drops an
Alt+M hint when there is nothing to open. When the bar is too narrow it
shortens labels (`{ key, label, short }`, else the first word up to 6
chars), then drops hints in reverse priority (Back, Alt+M, the first
hint, then the rest) into `dl._hint_overflow`, which `screen.open_menu`
lists after the def's menu items (Alt+M works even without a `menu`).
Back is never dropped. A vbox whose last child is a `dl_hint_bar`
draws it anchored to its bottom edge and clips the children above it
(#510), so content taller than the screen cannot push it off. It records
each keycap's rect in `dl._hint_hits` so `touch_input` turns a tap on a
hint into that key. Host test: `tools/tests/hint_bar.lua`.
Every user-facing screen ends its vbox with `ui.hint_bar` (#502).
Custom-drawn screens call `dl.draw_bottom_hints(d, x, y, w, h, hints)`
(returns the bar's top y) instead of their own text lines (#503);
games whose board fills the panel use `ezui.game_hints`: `arm()` on a
new game shows a glass bar for 3 s, `draw(..., force)` keeps it up
while the game is over. A def with `no_back = true` (or
`function(inst)`) swallows Back: the top bar drops the chevron and its
tap target (`screen.back_allowed`, #488). **Every bare-letter shortcut must also be a menu
item with `key = "<letter>"`** (shown on the right of the row);
`tools/tests/screen_shortcuts.py` enforces it, with an allowlist for
non-actions (q as Back, WASD as arrows, text entry).

### Main loop

C++ `loop()` calls `_G.main_loop()` (set by `ui.start()`):
1. Update mesh network via `ez.mesh.update()`: once a second while the
   mesh is idle (any idle stage, panel on or off), which only serves the
   periodic advert and the node-store save. The LoRa DIO1 interrupt
   ends the loop wait (`loop_pacer::wakeFromIsr`), and while
   `ez.mesh.has_pending()` is true (RX waiting, TX queued/on air,
   rebroadcast scheduled) the mesh is polled every pass at the fast
   cadence (50 ms), so ACKs and relays keep their timing.
   `services.repeater.poll(now)` applies the repeater policy at most once
   a second from the same place.
2. Screen manager update (input + render at ~30 FPS).
3. Incremental GC (every 2s).

Timers and bus messages are processed by C++ `LuaRuntime::update()`
before the Lua main loop runs.
Timer handles from `ez.system.set_timer` / `set_interval` are unique ids, not
pool slots; `cancel_timer` with a handle that already fired is a no-op.
Every timer firing is a wake from light sleep, so slow timers share one:
`set_interval` with 1000 ms or more is phase-aligned to whole seconds of
`millis()` (first call up to 999 ms late, exact period after that), and
`set_timer(ms, fn, true)` does the same for a one-shot. Pass `true` for
housekeeping that re-arms itself (`services/clock`, `services/power`, the
battery/SD poll in `boot.lua`); leave it out where the delay matters.

Pacing and events (issue #308, `src/loop_pacer.{h,cpp}`): `main_loop()`
returns how many ms it can wait before it next needs to run
(`screen.update()`: 0 when the pass read a key, flushed a frame or the
top screen is `continuous`; otherwise the time until a pending frame,
the next `update()` poll (`update_ms`, default 33) or the next
screensaver frame; `ui.start()` caps it at the next mesh update, 50 ms).
C++ `loop()` runs every pass: remote control, GPS, touch,
`LuaRuntime::update()` and `keyboard_bindings::poll()` (reads keys into
a prefetch queue that `ez.keyboard.read()` drains first). It calls
`main_loop()` only when that deadline has passed or something Lua must
see happened: a queued key, a queued bus message, or Lua-side work this
pass (`loop_pacer::noteWork()` from timers, deferred coroutines, async
I/O results, HTTP, bus delivery and USB serial RX). It then blocks on a
task notification for `min(Lua deadline, next Lua timer,
loop_pacer::kMaxWaitMs = 10)`; serial RX ends the wait early. The
keyboard scan task and the touch INT interrupt end it too. Inside a
light-sleep window the cap is longer (see "Auto light sleep"): anything
new that needs the loop promptly must wake it (`loop_pacer::wake()` /
`wakeFromIsr()`), polling once per pass is only good for 100 ms there.
Rules that follow from this:
- Anything that changes what is on screen must run in a Lua callback
  that calls `screen.invalidate()` / `set_state()` (timers, bus
  handlers, touch handlers) or be polled from the screen's `update()`.
  Don't count on `update()` running every pass.
- Screens whose `update()` advances one fixed step per call (Breakout,
  Wasteland, Pixel Fix) set `continuous = true`.
- Don't sleep with `while millis() < t do defer() end`: a deferred
  coroutine counts as a due timer and keeps the loop busy. Use
  `wait_ms(ms)`, which parks the coroutine on a one-shot timer.
- Per-pass code must not `pcall(require, ...)` or read NVS prefs: one
  `get_pref` takes about 3 ms at the 80 MHz idle clock. `screen.lua`
  caches modules (`mod()`) and re-reads the idle-ladder prefs only when
  `ez.storage.pref_writes()` (a counter of set/remove/clear calls) has
  moved. Use the same pattern for any setting needed on every pass.
Test-only counters: `ez.bench.loop_stats(reset)` (passes/s, Lua
passes, loop busy %, per-core CPU busy % from the idle-task run time,
skips, and `sections`: busy ms per part of the pass -- remote, gps,
touch, runtime, net, keys, lua -- plus `arm` (wake-pin arming around a
light-sleep wait) and `kb_scan` (the scan task)) and `ez.bench.loop_pacing(on)` (off = old spin loop that runs
`main_loop()` every pass, to compare).

### Fault containment

`ezui.screen` runs every screen callback under `pcall`: `build`,
`update`, node drawing, `handle_key` / focused-widget keys, `menu` and
`on_enter`. The first error calls `screen.fault(inst, phase, err)`:
the error is logged (`[Screen] <phase> error in '<title>'`), the
screen's tree is dropped, it is no longer built, updated or drawn, and
an error card with a Back hint replaces it. BACKSPACE / ESCAPE / ENTER
pop it (on the root screen they rebuild it instead). `on_leave` /
`on_exit` errors are only logged, so a broken screen can always be
popped. Host test: `tools/tests/screen_faults.lua`.

On the C++ side, anything that pushes values into Lua from outside a
Lua call (async results, `ez.http` responses and serve requests, bus
delivery, mesh callbacks) builds them through `lua_protect::call()`
(`src/lua/lua_protect.h`), so an allocation failure is an error status
instead of a panic. A coroutine waiting on a result that cannot be
handed over is resumed with `nil, "out of memory"`.

### Module loading

```lua
load_module(path)        -- async load from LittleFS (yields in coroutine)
require("module.name")   -- standard require; embedded first, then LittleFS
spawn(fn)                -- run function in coroutine
```

### Settings persistence

`ez.storage.set_pref(key, value)` / `ez.storage.get_pref(key, default)`.

### Developer mode

Pref `dev_mode` (`"0"` default / `"1"`), toggled by the Developer mode
row in the menu's Settings tab (SYSTEM section). While off,
`lua/screens/menu.lua` hides the DIAG and DEV tabs (`DEV_TABS`); they
sit after SETTINGS so hiding them never shifts a visible tab's index.
Anything a normal user needs must not live only in those tabs (Pixel
fix is under Tools, Rollback firmware under Settings).
Restored in `lua/boot.lua` at startup. NVS keys have a **15-char limit**.

### Async loads (`ezui.load_state`)

Every async load must end in content, an error or an empty state, never
an endless "Loading...". Arm `load_state.watchdog(ms, on_timeout)` when
the load starts and only apply the result if the returned `settle()`
returns true. Render with `load_state.view{ kind = "loading"|"error"|
"empty", title, body, icon, actions }` or the one-line
`load_state.status(text)` (spinner + muted text; an ACCENT text line
would render as a section label). Screens that already show
notifications set `no_toast = true` in their def so the toast does not
cover them.

### Chat bubble actions

**All actions on chat bubble content (share cards, time shares, invites)
must be behind a context menu.** Tap opens the menu; destructive or
state-changing actions (sync clock, add contact, join channel) are menu
items inside it. Never fire from `on_press` on a chat bubble -- the
touch target is large and accidental taps are common on the small
screen.

### Services

Services init in order in `lua/boot.lua`:

1. **log_persist** -- runs first so subsequent init lines are captured
2. **contacts** -- CRUD + persistence
3. **channels** -- channel management, GRP_TXT decryption
4. **direct_messages** -- encrypted DMs via TXT_MSG packets
5. **sharing** -- share-card construction and dispatch
6. **reminders** -- 30-second sweep that fires "10 min before" /
   "starting now" toast notifications for `cal/v1` share-card events the
   user accepted. State persisted to NVS under `reminders_v1`.
7. **mesh_req** / **peer_caps** / **custom_packets** -- ezOS peer data
   over MeshCore REQ / RESPONSE, the capability handshake, and the
   per-subtype custom-packet layer on top (see "ezOS REQ transport")
8. **reactions** -- tiny-emoji reactions (`EMOJI_PALETTE`, drawn as emoji; the wire carries only the 1-based index, so older peers still show their ASCII tokens). Inbound `rxn/v1` share URLs
   arrive as ezOS META requests handled by `direct_messages`, never as chat
   bubbles; outbound reactions go through `dm.send(..., {meta=true})`,
   which sends an ezOS META request (skipped for peers whose capability
   probe found no ezOS). Must come after `sharing` and
   `direct_messages`.
9. **file_transfer** -- mesh-based file send/receive
10. **ui_sounds** -- UI SFX via the audio engine
11. **notifications** -- toast queue + bus subscribers (OTA, DMs, file
    transfer, low battery, SD connect/disconnect, panic/brownout recovery)
12. **apps** -- file-type → screen handler registry (used by file manager)
13. **gps** -- `init_power()` creates the power-on-demand state machine
    (see "GPS power on demand"), then `start_sync_loop()`; the loop
    respects the "never / at boot / hourly" pref, holds the receiver
    only for each attempt (5 min at boot, 2 min hourly) and no-ops when
    GPS is disabled
14. **gps_track** -- boot-time `reap_unfinalised()` that flips the
    `FLAG_CLOSED` bit on any `.eztrack` session left open by a power
    loss / hard reset, so the viewer doesn't keep showing
    `(in progress)` forever. The recorder itself is started/stopped
    from the Map screen on demand; only the reaper is wired here.
    See the GPS track recordings section below for the on-disk
    format.
15. **link_quality** -- subscribes once to `mesh/node_discovered` and
    keeps a 16-sample RSSI ring buffer per `pub_key_hex`. The Map
    screen's "Observed coverage" overlay (issue #121, toggled via
    Alt+M) reads this via `link_quality.get_quality(pub_key_hex)`
    to size the rings drawn around each peer. In-memory only --
    RSSI describes a packet, not a node, so persisting across reboots
    would leak stale numbers (same reasoning as the Node Store's
    refusal to persist `lastRssi`).
16. **power** -- 30 s battery poll that transitions between Normal /
    Frugal / Survival tiers with hysteresis. Other services (`gps`,
    `ntp`, `custom_packets`) consult `power.gps_sync_allowed()` /
    `power.ntp_allowed()` / `power.allow_non_dm()` predicates rather
    than subscribing to `power/mode_changed`, so a missed bus event
    only delays gating by 30 s. DM traffic is never gated. See
    "Power policy" below.

17. **home_node** -- client for one or more paired ezOS home nodes (Heltec V3):
    sealed admin requests over UDP 5002 or an ezOS REQ, contact-bitmap
    sync on `contacts/changed`, 5-minute `back` check-ins on WiFi,
    `away` when WiFi drops, and mailbox collection. See the Home node
    section.

18. **update_check** -- background firmware-update check
    (`lua/services/update_check.lua`). A 10-minute timer that only
    compares numbers; when WiFi is already connected and the last
    good check is older than 4 h (8 h frugal, never survival; 30 min
    retry after a failure) it fetches `manifest.json` + `.sig` for the
    `ota_channel` channel through `fetch_verified()` (the same
    signature + signed-tag checks the Firmware update screen uses; the
    screen calls it too and `record()`s its result). Result cached in
    RAM only (`status()`), bus `update/status { available, label }`.
    `is_newer()` compares X.Y.Z, then `built_at` for equal versions
    (test builds), and never offers to a local build. Pref `upd_check`
    ("0" = off, default "1"). `summarize()` turns the release's
    `versions.json` (already published next to the manifest) into the
    "What's new" lines on the Firmware update page; the manifest is
    unchanged. Host test `tools/tests/update_check.lua`.

Desktop notice stack (`lua/screens/desktop.lua`, ordering in pure
`lua/util/notices.lua`): up to 3 `desk_notice` cards top right, built
from RAM-cached signals inside the existing 3 s Desktop poll (boot
service failures from `_G._BOOT_SVC_ERRORS` -> Logs, frugal/survival
tier while not charging -> Power settings, `update_check` -> Firmware
update; also bare `u`). Cards come last in the tree so the dock keeps
focus indexes 1..4; Up from the dock enters them, Down from the last
returns to the dock. Unread DMs are left to the Messages tile badge.

Each service is started through `start_service(name, fn)` in `boot.lua`,
which pcalls the require and the init and logs failures (also kept in
`_G._BOOT_SVC_ERRORS`), so one broken service never leaves the device on
the boot splash. Add new services the same way.

Clock range: `lua_Integer` is 32-bit, so `os.time()` throws for any clock
past 2038-01-19. Every clock-set path (GPS sync, `ez.system.set_time`)
rejects years outside 2024/2020..2037, and `setup()` clears an
out-of-range RTC clock to unset at boot.

`migrations.run()` runs right after `log_persist`, before every other
service, so a migration may only use `ez.*` bindings. A failing
migration stops the run and is not stamped (stamp = newest version below
it), so it retries next boot; boot posts a `system` notification once
`notifications` is up (issue #471). After services start,
`ntp` starts its WiFi watcher (`ntp_on` defaults to on when unset; SNTP starts on every WiFi connect and is gated by `power.ntp_allowed()`; it subscribes to the `wifi/connected` bus event, which C++ posts from the loop task; `wifi/disconnected` is the counterpart). `packages.init()` (see "Packages" below) runs
alongside the `services.apps` file-handler registrations. Other modules under `lua/services/` (`input_lock`,
`map_archive`, `prefs_registry`, `signal_test`, `coverage_walk`) load
on demand. `coverage_walk` pings one peer every 20 s, alternating the
signal-test direct (zero-hop REQ) and DM transports, and appends one
`services/coverage_log` CSV row per ping (see "Coverage logs"). Pinging
starts at the first GPS fix. `signal_test` has a third transport, flood:
the SIGT frame sent FLOOD with no stored path (`custom_packets.send`
`{flood=true, scope=}` -> `mesh_req.request` `flood`), scoped by the
contact's DM flood scope; the responder answers FLOOD (never a PATH
return, so no route is learned or changed) with `;<path>` appended, at
most once per sender per 10 s. The Signal test screen caps flood pings at
1 per 30 s (pref `sigt_flood_s`, 30..300), stops a flood test after 2 h
or on exit, holds wakelock `signal_test` while running, and with pref
`sigt_log` (default on) holds GPS tag `sigt` and logs every ping via
`coverage_log` (no position when the fix is older than 10 s, counted in
`stats.no_fix` and shown live with `coverage_log.gps_line()`); `sigt_track` also starts a `gps_track` recording.
`services.gps.start_db_backup()` (boot) writes `/sd/gps/nav.dbd` back
into the u-blox M10 (`ez.gps.restore_database`) and re-saves it every
10 min while there is a fix (`dump_database` / `database_state` /
`take_database`, raw UBX-MGA-DBD frames). The receiver has no backup
battery, so without it every boot is a cold start.

### Notifications service

In-memory toast queue. Bus topic `notifications/changed` fires on every
change; `ezui/screen.lua` subscribes once and renders the most recent as
a toast. Alt+Enter or a tap on the toast runs its action (`screen.activate_toast`,
refused while the lockscreen is up); a tap on a toast without one
dismisses it. Other keys dismiss it, except letters, Backspace and Enter
while a text field is in edit mode or the screen sets `text_entry`, so a
toast arriving mid-typing stays up until it expires.

Public API:
- `notifications.post(opts)` -- `{ title, body?, source?, sticky?,
  action? = { label, on_press }, read?, dnd_fav?, dnd_mention?, sound? }`.
  `sound` (`"dm"` / `"mention"` / `"channel"`) plays the matching SND01
  sample (`util.notify_sound`: notification / caution / select) via
  `ui_sounds.play_notification()` when the post is not DND-silent and
  pref `notif_snd` (Settings > Sound > Notification sounds, independent
  of `ui_sounds_on`) is on. Muted sources, filtered channels and
  `post_unless_focused` suppressions never reach the sound.
  Returns id, or nil if suppressed (muted source / missing title).
  `title`/`body` are sanitized to printable ASCII before storage
  (peer-originated, and the fonts can't render anything else).
- `notifications.post_unless_focused(opts, predicate)` -- posts only
  when `predicate(top_screen_inst)` is false. Use for events that lead
  to a screen the user may already be on (DM → DM conversation).
- `notifications.dismiss(id)` / `dismiss_source(s)` / `list()` /
  `unread_count()` / `mark_all_read()`.
- `notifications.dnd_active()` -- returns `true` when DND is currently
  active (manual override or scheduled quiet window). Safe to poll;
  fails open (returns `false`) when the clock is unset.

Per-source mute pref: every `post()` consults `notify_<source>` in NVS
(default `"1"` = on). Setting `notify_dm = "0"` silences every DM toast
without touching wiring. Source tags must stay short to fit NVS's
15-char limit (`dm`, `file`, `battery`, `sd`, `ota`, `channel`, `rxn`,
`gps`, `system`). Note that `notify_words` lives in the same `notify_*`
keyspace but is NOT a mute pref -- it holds the comma-separated
trigger-word list for "Mentions only" channels (see
`matches_trigger_words()` / `get_trigger_words()` /
`set_trigger_words()` on the service). The `channel/message`
subscriber in `boot.lua` ORs a trigger-word match against the
`@[<node name>]` mention check (`util.mentions.mentions_name`, the
MeshCore mention format; the same parser highlights mentions in chat
bubbles and drives the bubble menu's "Go to last message from" /
"Open DM with" items via `chat_common.mention_actions`), so a trigger hit behaves identically to a name
mention (gates the DND `dnd_mention` exemption too).

Do Not Disturb (issue #116): `notifications.post()` also evaluates a
time-window DND mode after the source-mute check. When the manual
override `dnd_manual` is `"1"`, OR `dnd_enabled` is `"1"` and the wall
clock falls inside `[dnd_start, dnd_end)` (minutes since midnight;
window wraps midnight if end <= start), the notification still lands in
the list (so `unread_count` advances) but is flagged `silent = true`.
The toast subscriber in `ezui/screen.lua` skips silent items, and the
panel-wake on incoming notification is also suppressed. Two opt-in
exemptions can pass an event through anyway: `opts.dnd_fav` (DM from a
starred contact -- not wired yet pending a favourites field on
`services.contacts`) and `opts.dnd_mention` (channel message containing
the user's node name -- wired in `boot.lua`'s `channel/message`
subscriber). User-facing toggles live under Settings -> Notifications.
DND is treated as off when the clock is unset (year < 2020) so a cold
boot before NTP/GPS sync doesn't accidentally swallow notifications.

### UI restore (issue #384)

`services/ui_restore` saves the screen stack above the Desktop in two
places. Flash, `/fs/ui_state.txt` via `util.atomic_file`: per screen
the module name (or `ui.push_screen` path), the start state copied in
`screen.create` (plain data, <= 768 bytes), the optional
`save_state(inst)` result (non-sensitive only), focus index, title,
plus `ez.system.firmware_id()`. RTC no-init memory
(`ez.system.rtc_stash_set/get/clear`, 1536 bytes, magic + length +
CRC32 + firmware ELF hash checked in C++): `save_draft(inst)` results
(typed text, never in flash) and the crash-loop flag. A def with
`no_restore = true` (dialogs, onboarding, passphrase, lockscreen,
firmware update), an unknown module or a start state with functions
ends the list. Writes: 0.5 s after a push/pop, 3 s after `set_state`
on a hooked def or a key; each store only when its bytes changed.

Boot: `panic`, `*wdt`, `cpu_lockup`, `brownout`, `power_glitch` restore
at once with drafts. `power_on` / `external` / `usb` (switch, reset
button, esptool/RTS reset, power loss) show a Desktop "Resume: A > B" notice card
(`util.notices`, id `resume`); opening it restores without drafts;
opening another screen or 10 min drops it and clears the file.
`software` (menu restart, OTA), `deepsleep` (Power off), a firmware
change, pref `ui_restore` = "0" or unfinished onboarding clear
everything. With a locked identity a crash restore waits for the
passphrase. Crash-loop guard: RTC `r = 1` from restore until 10 s
after the first frame; set at a crash boot means skip. Test hook:
`ez.debug.crash("panic"|"wdt")`.

### Input lock service

`services/input_lock` is a tiny in-memory gate consulted by the keyboard
and touch chokepoints. While locked, `screen.handle_input` swallows
every key except the unlock chord, the touch bridge swallows every
`touch/*`, and a bottom banner is drawn on top of every screen. Boot
always starts unlocked -- in-memory only by design, so a chord-path
regression can't soft-brick the device across reboots.

API: `input_lock.is_locked()`, `set(new_locked)` (coerces to bool,
deduplicates no-ops), `toggle()`.

Bus: `input_lock/changed`, payload `{ locked = bool }`. Fires on every
real transition so other services can react (dim backlight, suppress
sounds) without polling.

Chord: **Shift+Alt+L** locks, **Shift+Alt+U** unlocks. Recognised inside
`screen.handle_input` before everything else (including `notify_input` /
screensaver dismissal), so unlock works even when the screensaver is up.
The matrix path uppercases letters when shift is held; the remote-inject
path forwards as-is -- the handler accepts both cases.

Touch subscribers: the lock gate is **opt-in** for direct `touch/*`
subscribers via `touch_input.is_locked()`, same as `is_wake_event`. See
next section.

### Accessibility service (input fallbacks)

`services/accessibility` (issue #215) owns the hardware-defect and
input-accessibility prefs: `touch_off`, `tb_off`, `nav_keys`
(`auto`/`off`/`wasd`/`ijkl`), `key_map`, `sticky_mods`, `input_guard`, `osk_on`, `toast_secs`.
`hi_contrast` and `focus_strong` are read by `ezui.theme.init()`
directly. All are registered in `prefs_registry.lua` and mirrored in
`console/src/nvs/schema.ts` (the flasher's "Accessibility & input
hardware" section seeds them; `validateKeyMap()` mirrors the Lua
`parse_key_map()` grammar -- change both together).

`apply()` runs in `boot.lua` before `touch_input.init()` and before
any screen, and pushes the hardware switches into C++:
`ez.touch.set_enabled()` (drops samples in `touch_bindings::update()`
and `read()`), `ez.keyboard.set_trackball_enabled()` (movement, click
and `has_key_activity` wake), `ez.keyboard.set_sticky_modifiers()`
(one-shot latch in `Keyboard::scanMatrix`).

The keyboard is supported in raw-matrix mode only (`ez.keyboard.engage_raw()`
from `boot.lua`, retried; there is no legacy/normal keyboard mode, and a
C3 that refuses raw mode leaves only the trackball working until it is
reflashed). Physical key remapping therefore lives in the C++ scan:
`apply()` sends `key_map` entries whose target is a character, `ENTER`,
`BACK`, `SHIFT`, `ALT` or `SYM` to `ez.keyboard.set_key_map()`, which
resolves the source key to a matrix position (`KeyRemap`) and applies it
before layer translation; modifier targets latch one-shot in `_latched`
(shown in the status tag via `get_latched_modifiers()`). Remote-injected
keys bypass the remap.

`input_guard` runs in the same scan (`Keyboard::guardRejectsEdge`): a key
with more than 8 presses/s is ignored for 30 s, a key held 10 s stops
repeating; `ez.keyboard.get_input_guard()` reports trips and the affected
keys and `accessibility.poll_guard()` (called each frame by
`screen.update`) posts one notification per trip. Only matrix keys are
guarded (the trackball has `tb_off`), so the last usable input is never
disabled silently.

`osk_on` enables the action palette (`screens/dialog/action_palette.lua`,
character grid in `osk_chars.lua`), opened by Shift+Alt+O, the `PALETTE`
`key_map` target, or Settings -> Accessibility. Palette actions close the
sheet and queue a synthetic key with `screen.inject_key(key, after)`;
`handle_input` drains that queue before the keyboard. Back (exit edit or
Backspace-as-back) and Delete are separate rows. `focus_detail` draws a
large label/value/action readout of `focus.current()` via
`focus.describe()` in `screen._draw_focus_detail`. Custom screens must
expose every touch-only or punctuation-only action in their `menu()`
(Alt+M); Paint and Map were brought to parity in #215.

Key translation happens in `screen.handle_input` in two stages:
`translate_raw()` right after `ez.keyboard.read()` (the Lua-side
`key_map` targets `UP/DOWN/LEFT/RIGHT/SPACE/MENU/NEXT/PREV`), and `translate_nav()` just before
`focus.handle_key` (letter-key navigation, skipped while
`focus.editing` or when the screen def sets `text_entry = true`).
NEXT/PREV become pseudo specials `FOCUS_NEXT`/`FOCUS_PREV`, handled in
`handle_input`. Screens that read raw letters as text (editor,
terminal, prompt) must set `text_entry = true`. Shift+Alt+A opens
Settings -> Accessibility from anywhere; Shift+Alt+Q opens the quick
settings sheet (`screens/dialog/quick_settings.lua`, also `q` on the
Desktop), refused while the lockscreen is locked. Remote-injected keys pass
the trackball/touch gates, which is the documented USB recovery path
(on a locked device, `ez_remote.py --unlock` first).

### Top-bar Wi-Fi indicator

`screen.update_status()` (the once-per-second status tick, never the draw
path) sets `screen.status.wifi_bars`: `nil` hides the glyph (radio off or
idle), `0` means a connection attempt is running (`ez.wifi.get_status() ==
"connecting"`), `1..3` means connected, from RSSI (> -60 dBm = 3, > -70 = 2,
else 1). `dl.wifi(d, x, y, level)` draws the 14 x 10 px glyph (dot + two
stepped arcs): lit parts in `TEXT`, unlit in `LINE`; level 0 draws all in
`MUTED`. It sits left of the power tag / GPS / LIVE labels and right of the
mesh count in `dl.draw_top_bar`.

### Power policy

`services/power` polls `ez.system.get_battery_percent()` every 30 s and
moves between three tiers with hysteresis:

| Tier      | Enter        | Exit         |
|-----------|--------------|--------------|
| normal    | (default)    | --           |
| frugal    | pct <= 30    | pct >= 35    |
| survival  | pct <= 10    | pct >= 15    |

Charging snaps the tier toward normal (survival -> frugal, frugal ->
normal) so a USB plug is treated as "full" without flapping. When
`ez.system.get_battery_percent()` returns nil the policy stays in the
current tier.

On a tier transition the service:
- `ez.mesh.set_announce_interval(...)` -- the user's Settings > Radio
  interval (`adv_interval_ms`) x1 (normal), x2 (frugal), x4 (survival).
  Unset or 0 means auto-advert off in every tier: these are FLOOD
  adverts every repeater re-broadcasts, so they are opt-in. Also applied
  once at `power.start()` (`power.apply_announce()`), since boot starts
  in normal without a transition.
- `ez.radio.set_tx_power(dbm)` -- 22 dBm (normal/frugal), 17 dBm
  (survival).
- `services.ntp.stop()` on entry to survival; `start_if_enabled()` on
  exit. Frugal leaves NTP alone -- lwIP's SNTP cadence is not
  reachable from Lua, so we can stop NTP cleanly but cannot slow it
  down without a new binding.
- Lowers the Desktop contour wallpaper frame rate (half in frugal, at most
  2 fps in survival; `lua/screens/desktop.lua` `anim_ms()`).
- Clamps display brightness to <= 80 / 255 in survival (caches the
  pre-clamp value so it's restored when leaving the tier; the user's
  saved `screen_bright` pref is not touched).
- Posts a notification (source `"power"`) with `dismiss_source` first
  so re-entering doesn't pile up duplicates.
- Emits `power/mode_changed = { mode = "normal" | "frugal" | "survival" }`
  for any UI that wants to react. Consumers in critical paths
  (gps/ntp/custom_packets) poll predicates rather than subscribing, so
  the missed-event case just delays gating by 30 s.

Idle CPU clock (issue #309, independent of the tiers): pref
`cpu_idle_low` (default on, Settings > Power > Slow CPU when idle,
`power.set_cpu_idle_low()` -> `ez.system.set_cpu_scaling()`). esp_pm DFS
(min 80 MHz, so APB stays 80 MHz and SPI, I2C, UART, USB serial, WiFi
and esp_timer are unaffected); `loop_pacer` moves the esp_pm max to 240
MHz for 500 ms after a Lua pass that did work (key, frame, continuous
screen) and back to 80 MHz before blocking. `ez.bench.loop_stats()`
reports `low_clock_pct` and `clock_switches`, `ez.bench.pm_dump()` the
esp_pm locks and time per mode.
Work on another task gets no boost by itself: the `async_io` worker
wraps every job in `loop_pacer::holdFast(true/false)`, which asks the
loop task to keep the max at 240 MHz while held (applied on the loop's
next pass, so it is for speed only). A TLS handshake there computes for
about 2 s at 240 MHz and over 6 s at 80 MHz without blocking, longer
than the 5 s the task watchdog allows the idle task of core 0 to be
starved, so the worker also takes that idle task off the watchdog for
the length of each job (`JobScope` in `src/lua/async.cpp`). Any new long
computation on a task above idle priority needs the same care.

Auto light sleep (issue #309 step 3, pref `light_sleep`, default **on**,
Settings > Power > Light sleep when idle): tickless idle + esp_pm
`light_sleep_enable`, gated by `loop_pacer`'s NO_LIGHT_SLEEP lock, which
is released only while the loop task blocks in `wait()` inside a window
`screen.update()` opens with `ez.system.set_light_sleep(true, cap)`
(pref on, GPS receiver powered down (`gps.is_powered()` false; its UART data would be lost) -- and no wakelock;
cap 100 ms with the panel on, 1000 ms off). The cap is the longest the
loop sleeps without a Lua deadline or timer; the loop has no cadence of
its own in a window. Key latency comes from the `kb_scan` period instead
(20 ms panel on, 50 ms off, `loop_pacer::kbScanPeriodMs()`). While the
chip cannot sleep in a window (USB host, WiFi on, Bluetooth on, audio
playing or recording, or two sleep waits in a row without one sleep) the
wait is 20 ms / 100 ms as before, so polled things stay responsive. C++
also requires: no USB host (`HWCDC::isPlugged()` SOF monitor or serial RX within the last 3 s), WiFi off, radio
not transmitting. Then the chip sleeps whenever both cores idle and no
driver lock is held: the speaker I2S channel is enabled only while
writing and disabled after 1 s idle (`i2sWrite()` / `i2sIdleOff()` in
`audio_bindings.cpp`). The backlight is `BacklightLight`
(`src/hardware/backlight_light.h`): the panel's AW9364 LED driver
counts pulses on GPIO42 (16 steps, >2.5 ms low = off), so EN is held at
a static level and brightness is set with a short pulse train. No PWM:
a PWM on EN steps the chip every period (flicker, dark below ~50 %
duty). A static pin needs no clock in light sleep.
Wake: timer, SX1262 DIO1, GT911 INT, trackball (pins armed for GPIO
wakeup per wait; `Radio::recheckIrqPin()` after); a GPIO wake ends the
wait at once via the esp_pm exit callback. The trackball interrupts are
parked while armed: a level interrupt left enabled fires continuously and
trips the interrupt watchdog. DIO1 and GT911 INT stay enabled, because
their handlers (`loop_pacer::radioIrqFromIsr()`, `touchIsr()`) switch the
level interrupt off after the first hit; that way a packet or touch is
also noticed while the chip happens to be awake inside a long wait. The
keyboard has no interrupt line (KB_INT reads low); `kb_scan` polls it.
`ez.bench.light_sleep_ignore_usb(ms)` lets the path run with the remote
tool attached; `ez.bench.loop_stats()` reports `sleeps`, `light_sleeps`,
`slept_pct`, wake causes and why waits did not sleep
(`ls_block_lock` = wait kept short because a driver blocks sleep).

Light sleep and the USB link: light sleep stops the USB-Serial-JTAG
peripheral. If the chip sleeps with a host attached (the bench override,
or a host plugged in while asleep whose enumeration fails), the host
gives up on the port: it stops sending SOFs and waits for a disconnect,
which a software restart never produces, so `/dev/ttyACM*` stays gone
while the device runs normally. `loop_pacer` recovers by pulling D+ low
for 100 ms (`usbReattachStart()`), which the host sees as a replug: when
the override ends after a sleep, once 4 s after boot if no host was seen,
and up to 3 times (2 minutes apart) while the battery charges with no
host in sight. `loop_stats().usb_reattach` counts the pulses. The pulse
ends by writing the pull bits back to their reset values (D+ pull-up)
before the override is switched off; without that the host never sees
the device return. `ez.bench.usb_reattach()` forces a pulse for tests:
on Linux the port is gone for about 0.7 s and comes back without a
reset.

Touch controller: the GT911 is read only when its INT line fired (edge
interrupt on `TOUCH_INT`, which also ends the loop's wait), while a
contact is tracked, and otherwise every 100 ms as a safety poll (an
unread sample stays latched in the controller, so a missed interrupt
delays a touch and never drops it). `ez.touch.stats()` shows interrupts,
polls and `safety_samples`, which should stay near 0. At idle stage 3
`ezui.screen` calls `ez.touch.set_sleep(true)`: the controller stops
scanning (about 3 mA), `TOUCH_INT` becomes an output held low and a touch
no longer wakes the device; keys and the trackball do.
`_restore_brightness()` wakes it (3 ms pulse on INT, 50 ms settle,
retried up to 3 times; the reset line is not on a GPIO). A touchscreen
switched off with the `touch_off` pref sleeps all the time. The
controller stays asleep across an ESP32 reset, and asleep it does not
answer on I2C: `Touch::init()` therefore sends the wake pulse and probes
again when nothing answers, and a shutdown handler wakes it before every
`esp_restart()` so older firmware (downgrade) still finds it. Flashing
an older build over USB while the panel is off skips that handler;
touch then stays dead until the next power cycle or newer build.

Screensaver frames: 2 fps idle, 5 fps while a packet animates, 15 fps
for the burn-in sweep, drawn without the 240 MHz boost (`screen.render`
leaves `_pass_busy` unset for them). No packet animation in the frugal
and survival tiers.

Battery log (`services/battery_log`, Settings > Power > Battery log,
graph `screens/settings/battery_graph.lua`): pref `bat_log` = "1" logs
every 60 s (plain `set_interval`, no wakelock) to
`/sd/batlog/<start unix | n<N>>-<sha7>.csv`; pref `bat_label` names the
run. Format v1: `# ezos-batlog v1`, `# key=value` header lines (label,
version, sha, brightness, ss_timeout, cpu_idle_low, light_sleep), then
`unix,uptime_s,pct,mv,charging,stage,cpu_mhz,usb` rows (`usb` =
`ez.system.usb_connected()`, a USB host, not a charger), one
`ez.storage.append_file` (open/write/close) each so a flat battery loses
at most one row. `mv` comes from `ez.system.get_battery_mv()`
(`analogReadMilliVolts` x2, eFuse-calibrated). Graph and host tool start each run at
`unplug_index()` (row after the last usb=1 row, else charging=1). Host plot/compare tool:
`tools/battery/plot_batlog.py` (`--pull PORT` copies logs through Lua
`ez.storage.read_bytes` in 4 KiB chunks; READ_FILE is LittleFS only).

Power profiles (`services/power_profiles`, host test
`tools/tests/power_profiles.lua` in pr-build): Performance / Balanced
(default) / Battery saver bundles of existing prefs (`screen_bright`,
`ss_timeout`, `ss_autodim`, `ss_bright`, `disp_off_delay`, `wall_anim`,
`wall_fps`, `cpu_idle_low`, `light_sleep`, `kb_bl_secs`, `gps_mode`;
values in the module and `lua/docs/manual/settings/power.md`).
`apply(id)` writes them through the live setters (brightness via
`power.set_user_brightness()`, which keeps a survival clamp) and stores
`pwr_profile`; the shown profile is always `detect()`ed from the prefs,
so a changed single setting reads "Custom". Picked in Settings > Power
and the onboarding step `screens/onboarding/power.lua`. Profiles never
touch `gps_enabled`, radio, adverts or DM paths; the tiers apply on
top. Bus `power/profile_changed` `{profile}`. The bundle also holds
`wifi_idle_off` (Performance 0, Balanced 15, Saver 5), applied through
`wifi_power.set_minutes()`.

WiFi idle power-off (`services/wifi_power`, started after
`update_check` in `boot.lua`): WiFi on blocks light sleep
(`loop_pacer.cpp`, `ls_wifi`). Pref `wifi_idle_off` (int minutes, 0 =
never, Settings > Wi-Fi and Settings > Power) makes a 30 s check call
`ez.wifi.set_power(false)` (saved SSID / password kept) once no claim
has been held for that long. Network users call `need(tag)` /
`release(tag)` (a tag set; both restart the countdown);
`when_connected(tag, cb, timeout_ms)` claims and calls `cb(ok)` once
connected. `need()` reconnects to the saved network only when this
service turned WiFi off (`is_idle_off()`), never when the user did.
Claim holders: Wi-Fi, Firmware update, Home node, Remote control and
Dev OTA settings screens (enter/exit), `update_check` (only when a
check is due), file-transfer receive. The check also skips while the
soft AP, WiFi remote control or dev OTA server is active. `home_node`
sends no `away` when WiFi drops because of the idle timeout; check-ins
stop, so the node's own 15 min timeout marks the owner away and starts
mailboxing (collected later, dropped as duplicates by the replay
guard). NTP is not woken: lwIP SNTP resyncs whenever WiFi is on. Bus
`wifi/idle_off`, `wifi/idle_resumed`.

WiFi modem sleep (same service, pref `wifi_modem_slp`, default "0",
Settings > Wi-Fi > Wi-Fi power saving, host test
`tools/tests/wifi_power.lua`): with the pref on,
`ez.wifi.set_modem_sleep(true)` (WIFI_PS_MIN_MODEM) is applied while
nothing uses the network, and WIFI_PS_NONE while a claim is held or a
busy condition applies, for 15 s after a claim change, for the time
given to `wifi_power.hold(ms)` (`dual_req` calls it on every LAN send, so
home node requests are not delayed by a beacon period) and for 10 s after
user input (`screen.notify_input()` -> `on_input()`). New code that talks
to the network without a claim should call `need()`/`release()` or
`hold()`. Modem sleep used to be off entirely: in May 2026 it left
devices "connected" to an access point that had dropped them (missed
deauth on a weak link), and requests then ran into their timeouts ("chat
hangs"). The service therefore checks the link while dozing: once a
minute `ez.wifi.gateway_probe_start()` flushes the ARP table and asks
for the gateway again, 3 s later `gateway_reachable()` must be true; two
misses in a row call `ez.wifi.reconnect()` and hold the modem awake for
a minute (bus `wifi/link_stale`, counters in `wifi_power.ps_stats()`).
The default is off: in two 30-minute soaks on two devices there was no
hang and no reconnect, but one device restarted once. A dozing modem
re-enables the PHY for every beacon, `phy_track_pll_init()` creates an
esp_timer there under `ESP_ERROR_CHECK`, and with the roughly 16 KB of
internal heap this firmware has free a failed allocation aborts (seen
in the `wifi` task from `pm_dream`). Freeing internal heap comes before
turning the default on.
The GPS boot clock sync (`services/gps`) releases its claim as soon as
NTP has set the clock (`ez.ntp.is_synced()`, at most 2 h old).

Two prefs gate the policy from settings:
- `pwr_always_norm` -- pin to normal regardless of battery.
- `pwr_force_surv` -- pin to survival regardless of battery.

The two are mutually exclusive; `power.set_always_normal(true)` clears
`pwr_force_surv` and vice versa, so the pref state cannot end up
confused. Both keys are <= 15 chars to dodge the silent-NVS-truncation
trap.

DM traffic (TXT_MSG) is NEVER gated by power -- someone in trouble
might be on 4 % battery and we won't drop their DMs to save airtime.
Only custom-packet senders (`custom_packets.send()`) get suppressed in
survival. Channel GRP_TXT sends are also not gated;
they're rare and user-initiated.

Status bar surfacing: `power.short_indicator()` returns `""` / `"lp"` /
`"LP"` and `lua/ezui/screen.lua`'s status updater copies it into
`screen.status.power_tag`. The `status_bar` widget renders the tag in
`AMBER` left of the battery glyph.

### Screensaver (mesh radar)

`lua/ezui/screensaver.lua` is the stage-2 screen of the idle ladder (prefs
`ss_timeout`, `ss_autodim`, `ss_bright` unchanged). It is opaque and
replaces the screen content in `screen.render()`; it is not an overlay.
It draws a radar with the neighbours from `ez.mesh.get_nodes()` (12 most
recent, hop clamped to 3, angle from the pubkey), a packet animation from
the `mesh/packet` bus (display only, subscribed while active), clock/date,
node count and `direct_messages` unread, and a full-screen beam sweep every
10 min for burn-in. Colours are theme tokens. Redraw is paced by
`wants_frame()` (2 fps idle, 15 fps while animating); `screen.update()` only
sets `dirty` when it is due. Test: `require("ezui.screensaver").start()` /
`.begin_sweep()` from the remote tool; any input stops it.

### Idle power: panel sleep, keyboard light, codec

- Idle stage 3 sleeps the ST7789 (`ez.display.set_sleep`, see Display
  flush). The power service never sets the backlight while the ladder
  is past stage 0; it only updates `screen._normal_brightness`, the
  level the next wake restores.
- Every Lua timer firing wakes the main loop and runs a Lua pass. The
  Desktop's wallpaper timer cancels itself once the idle ladder leaves
  stage 0 and is restarted by the wallpaper's next draw (every wake
  requests a frame). Periodic service timers
  back off when idle: `services.clock` ticks at 250 ms only while a
  countdown runs (else 1 s), `services.home_node` polls at 100 ms only
  with a UDP socket open or a request pending (else 1 s). New periodic
  timers should do the same.
- At stage 3 the light-sleep wait cap is 100 ms (keyboard poll latency;
  20 ms with the panel on).
- Keyboard light: pref `kb_backlight` (0..255, default 0 = never lit) is
  applied on input by `screen.kb_light_wake()` (called from
  `notify_input`) and switched off `kb_bl_secs` seconds (default 10,
  0 = stay lit) after the last input. The screensaver turns it off and
  the input that dismisses it relights it.
- The ES7210 mic codec is powered down at boot and after every recording
  (`mic::codec_power_down`, from `i2s_rx_uninstall`). The speaker I2S
  channel is disabled 1 s after the last write (#329).
- GPS: GLL and VTG NMEA output is switched off on every receiver
  power-up (`gps.trim_nmea()`); GGA/RMC/GSA/GSV stay. The MIA-M10Q
  cannot track GLONASS at all, so there is nothing to disable there.

### Power off (issue #335)

`lua/services/power_off.lua` `run()` stops an active GPS track,
flushes pending DM/channel history (`flush_pending()` on both
services) and the log buffer, draws "Powering off..." and calls
`ez.system.power_off(wake_seconds)` (`src/power_off.cpp`). C++ saves
the node store (`MeshCore::flushNodes()`), sleeps the SX1262, puts the
GPS in UBX backup, turns off both backlights, sends SLPIN, unmounts SD
and LittleFS, sets every rail-side pin high-Z, drives `BOARD_POWERON`
low with `gpio_hold_en` (+ `TFT_BL` low) and deep-sleeps with ext0 on
the trackball click (GPIO0, RTC pull-up). An `RTC_DATA_ATTR` magic
marks the power off; `powerOffCheckWake()` runs first in `setup()` and
sends the chip back to sleep unless the click is still held 700 ms
after boot (pocket-press filter). `ez.system.was_powered_off()` reports
a wake from power off; `wake_seconds > 0` adds a timer wake for tests.
USB CDC disappears while off. Entry points: Settings > Power >
"Power off...", the menu's Settings tab, and auto power off (issue
#375): pref `pwr_off_pct` (0 = off, default; legacy `pwr_auto_off` = "1"
reads as 3). Without a charger, `services/power` toasts "Battery
critical" at level + 2, and after two 30 s polls at or below the level
pushes `screens/dialog/power_countdown.lua` (20 s, panel woken via
`notify_input`). Any key / Cancel or plugging in cancels and snoozes
5 min; zero calls `services.power_off.run()`. Test hook:
`power._check_auto_off(pct, charging)`.

### Touch input and the screensaver wake gate

`lua/ezui/touch_input.lua` is the global touch-to-widget bridge. It
subscribes once at boot to `touch/down|move|up` and turns single-finger
taps into focus-chain activations on the widget under the finger -- most
screens get touch for free.

Several developer-facing APIs gate raw `touch/*` events and participate
in the screensaver wake-event flow:

- **`screen.notify_input()`** (`lua/ezui/screen.lua`) -- bumps
  `last_input_time` and, if the idle ladder is anywhere past stage 0
  (pre-dim, screensaver-active, or panel-off), unwinds it: restores the
  LCD backlight, stops the screensaver if running, and resets
  the stage to 0. Returns `true` when the call cleared a non-zero stage
  (dim, screensaver, OR panel-off) so the caller can swallow the
  originating event -- a tap that wakes the device should not also click
  whatever sat under the finger. The keyboard read loop calls this; you
  usually don't, but it's the single chokepoint if you ever need to
  synthesise a wake.

- **`screen.acquire_wakelock(tag)`** / **`screen.release_wakelock(tag)`**
  (`lua/ezui/screen.lua`) -- tag-keyed counter that pins the idle ladder
  at stage 0 regardless of `ss_timeout`. Pass the same string tag to
  both calls; releasing a tag that was never acquired is a no-op.
  Multiple distinct tags can be held concurrently and the ladder only
  resumes once the last one is released. `release_wakelock` also resets
  `last_input_time` so a long-held wakelock (e.g. a multi-minute file
  transfer) doesn't make the next idle tick jump straight to panel-off.
  There is one implicit wakelock built in: `_wakelocks_held()` polls
  `ez.audio.is_recording()`, so an `ez.audio.record` capture
  stays lit without their screens having to acquire anything.
  Prefer wakelocks over per-frame `notify_input()` pings when a
  background activity needs the display alive for an unbounded duration
  -- they don't fight the user's chosen `ss_timeout` for the *next* idle
  period after release.

- **`touch_input.is_wake_event()`** -- true for ~250ms after a touch
  dismissed the screensaver (or any non-zero idle stage). The bridge
  sets the timestamp inside its own `screensaver_swallow()` guard
  whenever `notify_input()` reports the wake cleared a non-zero stage.

- **`touch_input.is_locked()`** -- true while the global input lock is
  engaged (Shift+Alt+L).

- **`touch_input.is_top(inst)`** -- true when `inst` is the top screen.
  The bus also delivers touch events to screens covered by a dialog or
  menu sheet (issue #456).

- **`touch_input.blocked(inst)`** -- `is_locked() or is_wake_event() or
  not is_top(inst)`.

**Call `blocked(self)` at the top of every direct `touch/*` subscriber
on a screen, including `touch/tap` and `touch/long_press`:**

```lua
local me = self
ez.bus.subscribe("touch/down", function(_, data)
    local ti = require("ezui.touch_input")
    if ti.blocked(me) then return end
    -- ... real handler
end)
```

Without these guards: a wake-tap on the desktop would launch an icon,
a wake-tap in Paint would seed a stroke, a pocket touch with the device
"locked" would still drive the screen's handler, and a tap on an Alt+M
sheet over Paint would also paint underneath. The bus broadcasts to
every subscriber, so the bridge can't suppress them on its own -- each
direct subscriber has to opt in.

Top-bar Back tap: on a pushed, non-fullscreen screen, a tap on the
global top bar's back chevron + title (full `STATUS_H` height, width
from `screen.back_hit_w`, set by `dl.draw_top_bar`, at least 64 px)
injects a `BACKSPACE` key on release via `screen.inject_key`, so the
screen's own back handling still decides. A drag off the target
cancels it; it never starts a scroll or a fling.

Momentum scrolling: when a drag-to-scroll in a bridge-handled scroll
container ends, `touch_input` takes the release velocity from the drag
samples of the last 90 ms (`util/kinetic.lua`, host test
`tools/tests/kinetic.lua`) and keeps scrolling with time-based friction
(`v * exp(-dt / 300 ms)`), hard-stopping at the content bounds.
`screen.update()` calls `touch_input.tick_fling(now)` each pass and caps
its wait at one frame while it returns true; nothing is polled after the
fling ends. Any `touch/down`, key or trackball event
(`touch_input.stop_fling()` in `screen.handle_input`) or a screen change
stops it. Pref `scroll_fling` (`"0"` = off; Settings > Display > Touch).
Screens with their own drag code (Logs, Paint, the map) are unaffected.

Multi-touch: the bridge tracks contacts by GT911 track id. When a
second finger lands during a gesture, the pending tap / long-press /
scroll is cancelled and, if the widget that owns the touch defines
`on_touch_multi(node, points)`, every later down/move/up of that
gesture goes there instead (points = `{ id, x, y }` sorted by id;
empty on the final lift; no `on_touch_up`). `map_view` uses it for
two-finger pan and pinch zoom; the gesture math is the pure
`lua/util/pinch.lua` (host test `tools/tests/pinch.lua`).

Fullscreen screens have no back chevron: holding the top-left 32 px
corner for `FS_BACK_HOLD_MS` acts as Backspace. The first touch on a
pushed fullscreen screen also shows a hint-only back tab there for
`FS_HINT_MS` (2 s; `touch_input.render_back_hint`, drawn by
`ezui.screen`); the touch still reaches the screen. Opt out with
`back_hint = false` in the screen def (bottom-sheet dialogs do).

Unfocused buttons, text fields and dropdown headers draw through
`dl.control()`, whose `CONTROL` token reaches 3:1 on INK/S1/S2 in both
themes (issue #511, `tools/tests/theme_contrast.lua`). `LINE` stays the
quieter row divider.

**Top-bar back tap.** A tap on the back chevron / title of the top bar
(at least 96 px wide) injects BACKSPACE into the top screen; on normal
screens the target also covers 14 px below the bar when no widget sits
there. Fullscreen screens that draw their own `dl_top_bar` with
`back = true` (the Menu) get the same target inside their bar: the bar
calls `screen.note_tree_back()` while the top screen's tree is drawn,
which sets `screen.back_hit_w` / `back_hit_h`. Dialog sheets set
`screen._drawing_inst` to the screen below while drawing their backdrop
so its bar does not register. A screen-local `touch/down` subscriber
must not `claim()` touches inside the top bar, or it cancels that tap.
Sim check: `sh tools/tests/sim_smoke/back_tap.sh`.

`touch/tap` and `touch/long_press` are synthesised inside the bridge's
`on_up`, which already returns early on wake events and while locked,
but they still reach covered screens, so their subscribers (games,
custom views) need the `is_top` part of `blocked()`.

## Theming

`lua/ezui/theme.lua` is the single source of truth for colors and fonts.

- Built-in palettes: `dark` (default) and `light`. Switch via
  `theme.set("dark"|"light")`, persisted under the `theme` pref,
  restored at boot.
- Tokens (design language "accent on ink", dark-first): `INK`, `S1`,
  `S2`, `LINE`, `TEXT`, `MUTED`, `AMBER`, `RED`, `ACCENT`,
  `ACCENT_DEEP`, `ACCENT_INK` (text drawn on the accent). Legacy names
  (`BG`, `SURFACE`, `BORDER`, `ACCENT_DIM`, `SELECTION`, `MINT`, ...)
  alias onto them so old screens follow along. Light is not on the
  design boards; it maps the same tokens to light surfaces and uses each
  preset's `light` shade (custom colours: deep shade darkened to 4.5:1
  on S2) as the accent. Light also defines `EDGE`, a 1 px outline that
  `dl.surface()` draws around bubbles and similar surfaces (dark has no
  EDGE). Screens drawn over a dark wallpaper set `dark_surface = true`
  (Desktop) and render through `theme.with_palette("dark", ...)` in
  every theme. `tools/tests/theme_contrast.lua` asserts 4.5:1 for text
  tokens on INK/S1/S2 and 3:1 for edges, both themes, all presets.
- Accent: six presets in `theme.ACCENT_PRESETS` (Mint default, Sky,
  Iris, Orchid, Lime, Frost) with exact accent/deep/ink values; the
  pref `accent_color` stores RGB565 (0 = Mint) and is also read by the
  C++ boot splash. `theme.save_accent(rgb565)` /
  `theme.set_accent_hex(0xRRGGBB)` persist, repaint and call
  `ez.display.contour_accent()`. Custom colours get derived deep/ink
  shades, nudged until both pairs reach 7:1.
- Text size: pref `text_size` (`normal`/`large`/`xlarge`; Settings >
  Accessibility > Text size or Display > Text size). `theme.apply_text_size()`
  switches the C++ font step (`ez.display.set_text_step` 0..2), `theme.M`
  (the metrics table: `TOP_H` 20/26/32, `HINT_H` 16/20/26, `ROW_H`
  28/34/42, `ROW2_H` 34/46/62, `BTN_H`, `FIELD_H`, `COUNTER_H`, `TILE`,
  `KEYCAP_H`) and `theme.SP` (spacing tokens `s`/`m`/`l`: 4/8/12,
  5/10/14, 6/12/16). Layout code reads `theme.M` / `theme.SP` and
  `theme.font_height()` instead of constants; `theme.STATUS_H` follows
  `TOP_H`. `theme.force_text_size("xlarge")` applies a size for the session
  only (pref untouched) so every screen can be checked with `tools/remote`.
  Screens that set `fixed_text = true` in their def (games, the
  terminal) run at Normal: `screen.push`/`pop` call
  `theme.sync_text_size()`, which swaps to `normal` while one is on top
  and back to `theme.user_text_size` after. The map follows Large text
  for its chrome (hint bar, status strip, sheets, empty/loading states),
  but `map_view` place names and the Map screen's peer names draw at
  text step 0 (`theme.with_fixed_text(fn, ...)`). Diagnostics charts and
  the paint canvas also keep fixed geometry.
- Panel size and size classes: `theme.SCREEN_W` / `theme.SCREEN_H` are
  the panel size from the display driver (320x240 on the T-Deck; the
  simulator's `--size` changes it). Never write 320 / 240 in layout code.
  `theme.size_class()` returns `"compact"` (width < 300, e.g. Cardputer
  240x135), `"normal"` (T-Deck) or `"wide"` (width >= 400, e.g. T-LoRa
  Pager 480x222). `theme.M` merges the text-size metrics with the
  class's `theme.SIZE_METRICS` entry (`MARGIN`, `DOCK_SLOT`, `KEY_GAP`)
  and adds `CLASS`, `COMPACT`, `WIDE`, so `theme.M.ROW_H` (text size)
  and `theme.M.COMPACT` (panel) come from one table. The `normal` class
  holds the T-Deck values, so 320x240 layouts must not change when
  adding a branch. Examples: Desktop dock slots use `M.DOCK_SLOT`, the
  calculator rewraps its keypad into 5 or 10 columns on short panels,
  `empty_state` drops its icon tile on compact, games size their grid
  from `SCREEN_W/H` and centre it. Draws that may run past the panel
  (long log lines, scrolled tab strips) clip with `set_clip_rect`.
  `tools/tests/sim_smoke/screens.sh` opens the main screens in the
  simulator at 320x240, 480x222 and 240x135 and fails on Lua errors or
  unclipped draws outside the panel (`bounds_probe.lua`); add new main
  screens to its list. `tools/sim/survey.sh` takes screenshots of more.
- Font roles (issue #513): numbers, values, tables, coordinates,
  scores and other machine data use `mono` (or the Spleen faces for big
  digits) so digits line up; labels, headings and sentences use the word
  font (`ark12`, `dl.font("body")`). Don't mix the two inside one line of
  data, and don't put status sentences in mono.
- Drawing kit `lua/ezui/dl.lua`: stepped-corner boxes (`dl.box`,
  `dl.ring`, `dl.focus_box` = S2 fill + 2 px accent ring), `dl.dim` backdrop,
  pixel icons, battery/bars/hops/node tile/badge/counter/keycap, and the
  top bar / hint bar. Nothing is antialiased. Alpha (`ez.display.fill_rect_alpha`) is used only for things drawn once per change: `dl.dim` backdrops, `dl.shadow`, translucent `dl.box(..., alpha)` toasts and Desktop cards, and the Desktop's see-through top and hint bars (`glass = true`, `dl.vfade`). A scroll with more content below fades its bottom 10 px into the background (unless the focused row sits there) and draws a 3 px scrollbar. `dl.vgrad` draws the primary button's accent gradient. Every
  ezui widget draws through it; the global status bar is the design top
  bar (node name on the root screen, back chevron + title elsewhere), so
  `ui.title_bar` only renders when given `right` text. A single-line
  `text` node coloured `ACCENT` renders as a section label.
- Body text and empty lists: `ui.paragraph(text, {color, font, wrap})`
  is wrapped text inset `theme.SP.m` like list rows; a bare
  `ui.text_widget` in a row list draws at x = 0 against the bezel.
  Screens with nothing to list, or opened without the argument they
  need, show `ui.empty_state{icon, title, body}` (pin `h` inside a
  scroll, or `grow = 1` as a direct child), never "?" placeholders or a
  blank frame. A def without `build()` renders "Nothing to show".
- Text and `list_item` rows run their strings through
  `util.charset.ascii` (cached per value), so peer names and map labels
  reach the bitmap fonts as printable ASCII. Screens drawing with
  `d.draw_text` directly must still sanitise themselves.
- One-of-N choices: a dropdown whose option labels name the setting
  ("Send every 5 min") for short lists, or `ui.list_item{radio = bool}`
  rows when each option needs a description. Multi-select uses toggles.
  No "Select to cycle" rows or `[x]` text checkboxes.
- `screen.push` / `pop` call `touch_input.reset_gesture()`: a finger that
  went down on one screen never completes as a tap on the next.
- Pixel icons: 16x16 1-bit (plus a 24x24 set for the Desktop dock tiles:
  `lua/ezui/pixel_icons24.lua` from `tools/icons/pixel_icons24.json`, same
  generator; draw with `dl.icon24(d, name, x, y, color)` or
  `dl.icon(..., {size = 24})`; names without a 24 px glyph fall back to the
  16 px icon centred), `lua/ezui/pixel_icons.lua`, generated by
  `python tools/gen_pixel_icons.py` from `tools/icons/pixel_icons.json`
  (SVG run paths copied from the design board) plus
  `tools/icons/pixel_icons_drawn.txt` (ASCII-art icons drawn to the
  board's rules: 2 px strokes and gaps, 1 px margin). `dl.icon(d, name,
  x, y, color)` resolves older names through `ICON_ALIAS` in `dl.lua`.
  The PNG icon table (`ezui.icons`) is gone; add new icons to the
  drawn file and regenerate.
- Dialogs (`ezui.dialog.confirm` / `prompt`, `screens/dialog/menu`) are
  bottom sheets drawn by `screens/dialog/sheet.lua`: the screen below is
  redrawn and dimmed with `dl.dim` (black at alpha 150). Confirm's OK is red when its
  label starts with a destructive verb (Delete, Forget, Discard...),
  otherwise the accent button; pass `ok_variant` to override.
- **Map palette**: `theme.map_palette()` returns the 8-color tile
  palette + label inks/halo for the active theme. The map renderer reads
  this every frame, so a theme switch repaints tiles without invalidating
  the cache. See `lua/ezui/widgets/map_view.lua`.
- User entry: Settings → Display → Theme → Dark mode toggle. The Map
  screen also accepts `T` as a legacy shortcut.

Use `theme.color("NAME")` rather than raw RGB565 literals so values flow
through both palettes.

### Contour wallpaper and animated boot splash

`src/hardware/contours.{h,cpp}` renders the design's animated contour
field. The height + inverse-slope field (uint32 per pixel: low 16 =
height 0..65535, high 16 = 65536/|grad|) is generated on first render
into PSRAM by `src/hardware/contour_field.cpp` ("noise topo": random seed,
value-noise octaves 220/110/55 px with Catmull-Rom interpolation, domain
warp 30 px, two box blurs ~ Gaussian sigma 4, 16 levels). Steps up to the
slope run at half resolution on a grid padded 32 screen px per side (so
the warp never clamps inside the screen), then height and slope are
upsampled bilinearly in fixed point. About 95 ms at boot (the file builds
with `-O2`; the rest of the firmware is `-Os`). The seed is picked once per boot
(`pickSeed()` in `contours.cpp`): pref `wall_seed` (number, not shown in
any menu; unset or 0 = random) or `esp_random()` with the SAR ADC entropy
source on (`bootloader_random_enable`), since WiFi/BT are not up yet; for
a given seed the field is deterministic (hashed lattice). The boards were
drawn from seed 21 (`kDefaultSeed`). `contour_stats()` reports `seed`,
`generate_us`, `generate_steps_us` and `field_ready` (false = PSRAM
allocation failed, the wallpaper is then plain ink). Bench scenario
`display.contour_field` reruns it. Host check:
`tools/tests/contour_field/` (`dump.cpp` + `compare.py`, run in
`pr-build.yml`) renders the C++ field and compares it with the numpy
prototype. `tools/contours/gen_contours.py` (pre-build script) only bakes
the 4-bit boot logo (`kLogo4`) into `src/generated/contour_tables.*`. The
phase comes from `millis()` so splash and Desktop line up; both are
tinted from the accent. The boot
splash (`src/boot_splash.cpp`, pref `boot_anim`) renders on the loop
task between init steps and on every `ez.bench.mark` in `boot.lua`; it
stops at the first Lua `ez.display.flush()`. Never render from another
core: LoRa and SD share the display's SPI bus. The Desktop
calls `ez.display.draw_contours("desk")` when `wall_anim` is on and
requests redraws at pref `wall_fps` (1..12, default 8) while it is the
top screen and the idle ladder is at stage 0. After 25 s without input
the redraw timer stops (a moving field costs about 30 mA of processor
time) and `screen.once_on_input()` restarts it on the next key, trackball
step or touch. The drift speed is fixed
(`millis() / 12`, shared with the splash via `contours::wallpaperTimeMs`);
`wall_fps` only changes smoothness. Frugal halves it and survival caps it
at 2 fps (re-timed on `power/mode_changed`). Timing: `ez.display.contour_stats()`.
## Memory and storage budget

Internal RAM is the scarce pool: ~315 KB heap total, ~20-30 KB free
with WiFi up. Where things live:

- Lua allocates from PSRAM (`LuaRuntime::luaAlloc`), and `malloc()`
  above 128 B prefers PSRAM (`heap_caps_malloc_extmem_enable(128)` in
  `main.cpp`). mbedTLS, WiFi/lwIP dynamic buffers, the NVS entry cache,
  LittleFS caches and mDNS are put in PSRAM by `sdkconfig.defaults`
  (T-Deck envs build IDF from source: delete `sdkconfig.t-deck-plus`
  after editing the defaults).
- Keep big static buffers out of `.bss`: allocate them on first use
  with `heap_caps_malloc(..., MALLOC_CAP_SPIRAM)` (see the 16 KB log
  ring in `src/util/log.cpp`). Exceptions: DMA buffers, ISR data, and
  task stacks of tasks that write flash (async_io, OTA) -- flash writes
  disable the cache, so those must stay internal.
- `ez.system.get_memory_info()` reports internal/DMA/PSRAM heap (free,
  total, largest block, low-water), the running app slot and image
  size, and NVS entry usage (`nvs_get_stats`). Settings > Storage
  (`services/storage_usage`) shows it with percentages next to the
  LittleFS / SD walk and per-directory totals.
- The Desktop wallpaper is decoded once per load into a PSRAM sprite
  and blitted raw; there is no on-flash cache (reading a 150 KB raw
  blob was no faster than decoding the JPEG). `/fs/cache` is legacy:
  `storage_usage.clear_cache()` removes it when the Desktop is first entered
  of each boot and from Settings > Storage > Clear cache.
- Flash string budget: IDF log levels are already at ERROR
  (`CONFIG_LOG_DEFAULT_LEVEL` = `CONFIG_LOG_MAXIMUM_LEVEL` = 1, bootloader
  ERROR), so IDF/WiFi log format strings are not compiled in.
  `CONFIG_MBEDTLS_ERROR_STRINGS` is off (saves ~9.4 KB of firmware.bin;
  `mbedtls_strerror` returns only the numeric code). Keep
  `ESP_ERR_TO_NAME_LOOKUP` (OTA errors shown to the user use
  `esp_err_to_name`) and assertion level 2 (panic output keeps file/line).
- Flash usage report: `python tools/size/size_report.py --env t-deck-plus`
  (after `pio run`) writes `docs/size/flash-usage.md` (git-ignored; never
  commit it -- the baseline lives as `flash-usage.md` on the `rolling-test`
  release, uploaded by `test-artifacts.yml`, and PRs get the report in
  the pr-build job summary): partitions, the app
  image split into parts (embedded Lua, WiFi, BT, fonts, ...) with % of
  image / slot and a delta against the previous report, free slot space
  and static RAM. Parts come from the linker map's input sections, plus
  `SYMBOL_RULES` (nm) for things like fonts that sit inside a C++ object.
  The `size-report` skill (`.claude/skills/size-report/`) regenerates and
  commits it on PRs that touch firmware. CI: pr-build fails above 90% of
  the 4 MB app slot and warns on > 50 KB growth (job summary has the
  report); every test build appends a row to `size-history.csv` on the
  `rolling-test` release.
- Object-file sizes are misleading: `mic.cpp.o` is ~330 KB on disk
  but almost all DWARF debug info; use `xtensa-esp32s3-elf-nm -S
  --size-sort` on `firmware.elf` for real flash/RAM footprints.

Styles (pref `wall_style`: `lines` default, `terraces`, `ripple`,
`dither`; Settings > Display > Wallpaper style) all read the same field.
`contours::render()` takes a `Style` and picks one row function per frame
through `kRowFns`, so the per-pixel loop has no style branch. Terraces
use `s_terrace[floor][band & 3]` (17x4 shades) plus `s_major` edges;
Ripple is the Lines loop with `majorK` = 3 * (t >> 11); Dither compares
half-slope alpha with a 4x4 Bayer matrix. The Desktop pushes the pref
with `ez.display.contour_style(name)` in `start_anim()`; Settings calls
it live. The boot splash always passes `Lines`. `contour_stats().styles`
reports frames / avg_us / max_us per style.

## Display flush

`Display::flush()` (`src/hardware/display.cpp`) sends the 320x240 PSRAM
sprite to the ST7789. Three independent switches, read at display init
(build-flag default, then NVS pref in `lua_storage`):

| Pref | Build flag | Default | Effect |
|------|-----------|---------|--------|
| `disp_spi_mhz` | `EZ_DISP_SPI_MHZ` | 80 | SPI write clock. The S3 clock is APB(80 MHz)/n, so only 80, 40, 26.67... are reachable; 60 runs at 40. 80 was verified on hardware: clean image, LoRa and SD unaffected, full push 15.6 ms vs 31 ms at 40. Set 40 if a panel shows noise. |
| `disp_dirty` | `EZ_DISP_DIRTY` | 0 | Compare against a PSRAM shadow of the last pushed frame, push only changed row bands (min/max x per band, max 16, merged across gaps <= 8 rows). Full push when > 60% changed, when the shadow is invalid, and every 10 s. |
| `disp_dma` | `EZ_DISP_DMA` | 0 | Push through two 3840-byte internal DMA bounce buffers, copying chunk N+1 while chunk N is sent. |

`ez.display.set_flush_mode{dirty=, dma=}` switches the last two at
runtime (not persisted); `ez.display.flush_stats(reset)` reports
avg/max flush time, bytes and rects per flush, full pushes, fallbacks
and the active settings.

Idle stage 3 (panel off) also calls `ez.display.set_sleep(true)`
(DISPOFF + SLPIN); `flush()` is a no-op while asleep and
`screen.notify_input()` wakes the controller before restoring the
backlight.

The LGFX panel class lives in `src/hardware/display_panel.h`, included
through `EZ_DISPLAY_PANEL_HEADER` so the simulator can swap in an SDL panel.
Rules: everything drawn must go through the sprite (`getBuffer()`);
anything that writes to the panel directly must call
`Display::invalidateFlush()`. The SPI bus is shared with the SX1262 and
SD card via the Arduino SPI bus lock, which LovyanGFX takes in
`startWrite()`. Each flush is one `startWrite()/endWrite()` pair, and
`endWrite()` waits for DMA to finish before releasing the lock, so a
flush never overlaps with radio or SD traffic and never returns with a
transfer in flight. Don't hold the lock across frames: radio code on the
same task would deadlock on the non-recursive mutex.

## Keyboard scanning

The keyboard matrix (raw mode on the C3 at I2C 0x55) is sampled by a
FreeRTOS task (`kb_scan`, core 1, priority 2) started from
`Keyboard::engageRaw()`, every 10 ms, or every light-sleep wait cap
(max 50 ms) inside a light-sleep window. Edges go into a 32-entry
queue that `read()` drains, and the task wakes the loop with
`loop_pacer::wake()`. Sampling once per `loop()` pass lost taps shorter
than a long frame and merged quick double taps of one key (issue #669).
`Keyboard::_stateMtx` guards the scan state; anything that does a
multi-call transaction on `Wire` (keyboard, GT911 touch, ES7210 mic)
must hold `i2c_bus::Guard` (`src/hardware/i2c_bus.h`) from the first
call to the last `read()`. Key-repeat events carry `repeat = true` in
Lua; Back pops and Desktop hotkeys throttle only those, never separate
taps.

Trackball: interrupt mode is the default (`kb_tb_intr`, default "1",
applied in `boot.lua`). Polling mode, the fallback, samples the four
direction pins from a 1 ms `esp_timer` (`tb_poll`) into the same edge
counters the ISRs use; that timer only runs in polling mode. A 1 ms
timer leaves no time for light sleep (measured: 0 % asleep), so with the
panel off `loop_pacer` stops it for the length of each light-sleep wait
(`Keyboard::pauseTrackballPoll()` / `resumeTrackballPoll()`); the
direction pins are GPIO wake sources during the wait. With the panel on
the sampler keeps running and `loop_pacer` does not attempt light sleep
at all (`ls_block_tbpoll`). The click
is sampled by `kb_scan` (`Keyboard::sampleClick()`, 30 ms hold) in both
modes, or once per `read()` if the task is not running.

Opening the main menu from the Desktop goes through
`ui.push_cached(path)`: a synchronous `require()` of the embedded
screen, compiled once per boot, instead of `ui.push_screen()`, which
recompiles and runs two full GCs on every open. Only use it for screens
that keep no per-open state at file level.

## Remote control (`tools/remote/`)

Primary tool for automated testing and debugging.

```bash
cd tools/remote && pip install pyserial pillow
```

| Flag | Use |
|------|-----|
| (none) | Test connection |
| `-s out.png` | Screenshot (24-bit BMP, BGR bottom-up) |
| `-k <key>` | Send key (e.g. `enter`, `a`, `up`); add `--ctrl`, `--shift`, `--alt` |
| `--info` | Current screen title and dimensions |
| `--text` | Text rendered in next frame (positions + colors) |
| `--primitives` | Draw calls in next frame (rects, lines, bitmaps) |
| `--logs` | Buffered log entries |
| `--monitor` | Real-time log stream |
| `-e "<lua>"` | Execute Lua, returns JSON |
| `-f script.lua` | Execute Lua file |
| `--lock-status` | Print `unlocked` / `locked:session` / `locked:identity` |
| `--unlock` | Unlock over USB; PIN/passphrase from `$EZ_UNLOCK` or a prompt |

**Locked devices.** While the session lockscreen or the identity lock is
up, the device answers only PING, SCREEN_INFO and UNLOCK (USB and WiFi);
everything else returns `Locked: unlock first`. The gate starts closed
at boot whenever `lock_mode` is set, before Lua runs. Unlock with
`EZ_UNLOCK=... python ez_remote.py /dev/ttyACM0 --unlock`: it takes the
same path and retry backoff as typing on the device (session lock first,
then the identity passphrase screen, which replies `pending` and unlocks
a second later). UNLOCK is refused over WiFi. Devices without a lock
configured behave as before. The session PIN / passphrase check
(`services/lockscreen`, 50,000 PBKDF2-HMAC-SHA256 iterations, secret in
`lock_secret`) runs through `ez.crypto.pbkdf2_sha256` on the SHA
peripheral, about half a second; the tool waits up to 15 s.
| `--ip <addr>` | Use the paired WiFi remote instead of a serial port (see below) |

### Picking a capture mode

**Prefer `--text` over screenshots when verifying UI content** -- faster,
smaller, programmatically searchable. Use `--primitives` for rendering
issues (e.g. map tiles); reserve screenshots for visual layout, colors,
graphics, or doc/bug-report material.

**Wallpaper convention for Desktop screenshots** included in
`docs/screenshots/`: set `wallpaper` to `green-coastline` first so
re-shoots stay visually consistent.

```bash
python tools/remote/ez_remote.py /dev/ttyACM0 \
    -e "ez.storage.set_pref('wallpaper', 'green-coastline')"
# then navigate back to Desktop and take the shot
```

Non-Desktop shots (Map, Chat, Settings sub-pages, ...) don't care.

### Lua execution examples

```bash
python ez_remote.py /dev/ttyACM0 -e "return collectgarbage('count')"
python ez_remote.py /dev/ttyACM0 -e "ez.storage.get_pref('brightness', 200)"
python ez_remote.py /dev/ttyACM0 -e \
    "local ch = require('services.channels'); return #ch.get_history('#Public')"
```

### Navigating screens

```bash
# Push from LittleFS path
-e "local ui = require('ezui'); ui.push_screen('\$screens/chat/messages.lua')"

# Push from require()'d module
-e "local ui = require('ezui'); local s = require('ezui.screen'); \
    local def = require('screens.chat.contacts'); s.push(s.create(def, {}))"

# Pop
-e "require('ezui.screen').pop()"
```

### Protocol

- Baudrate: 921600.
- Request: `[CMD:1][LEN:2][PAYLOAD:LEN]`.
- Response: `[STATUS:1][LEN:4 LE][DATA:LEN]` -- 4-byte length to fit
  screenshot BMPs (~225 KiB at 320x240); file reads capped at
  `PAYLOAD_CAP = 16 KiB`.
- Framed responses: a USB request whose command byte has bit 7 set
  (`RemoteFrame::FRAMED_BIT`) is answered as `[0xEB 0x90][STATUS][LEN:4
  LE][DATA][CRC16:2 LE]`, CRC-16/CCITT-FALSE over STATUS..DATA.
  `ez_remote.py` uses this on serial and falls back to the legacy form
  when older firmware answers "Unknown command". The console and WiFi
  transport keep the legacy form.
- Requests larger than `PAYLOAD_CAP` get one error and their body is
  skipped. `ez_remote.py` splits large file writes into WRITE_FILE +
  WRITE_AT requests.

| Cmd | Name | Payload |
|-----|------|---------|
| `0x01` | PING | -- |
| `0x02` | SCREENSHOT | -- |
| `0x03` | KEY_CHAR | char + modifiers |
| `0x04` | KEY_SPECIAL | special key id |
| `0x05` | SCREEN_INFO | -- |
| `0x06` | WAIT_FRAME_TEXT | -- |
| `0x07` | LUA_EXEC | lua source |
| `0x08` | WAIT_FRAME_PRIMITIVES | -- |
| `0x09` | WRITE_FILE | `[path_len:2][path][data]` |
| `0x0A` | READ_FILE | `[path_len:2][path][offset:4][length:4]` |
| `0x0B` | WRITE_AT | `[path_len:2][path][offset:4][data]` |
| `0x0C` | UNLOCK | secret (empty = status only); USB only |

### Remote control over WiFi (issue #320)

The same command set runs over TCP port 5003 once the user turns it on
in Settings > Remote control (`lua/screens/settings/remote_wifi.lua`,
`services/remote_wifi`, bindings `ez.remote.*` in
`src/lua/bindings/remote_bindings.cpp`). Host side: `ez_remote.py --ip
<addr>` (or `EZ_REMOTE_PORT=<addr>` / `tcp:host[:port]` for the pytest
harness), pairing with `--pair`, host key `~/.config/ezremote/key.json`
(`--keygen`, `--key-file`); transport in `tools/remote/ez_remote_wifi.py`.

- Wire format: `src/remote/wifi_proto.{h,cpp}` (pure, fuzzed by
  `tools/fuzz/fuzz_remote_wifi.cpp`, host tests
  `sh tools/tests/remote_wifi/run.sh` incl. Python known-answer vectors).
  Records `[len:2][body]`; cleartext HELLOs carry the host / device
  Ed25519 pubkeys and 16-byte nonces; keys = SHA-256("ezremote-v1" ||
  MeshCore ECDH || pubs || nonces), split c2s / s2c; then AES-128-GCM
  records, nonce = direction || per-direction counter, AAD = length.
  The decrypted stream is the USB byte stream. Pairing is
  commit-then-reveal: in pair mode the HELLO client nonce is
  `pairCommit(reveal)`, the first sealed record is "PAIR" || reveal, and
  the 6-digit `confirmCode()` covers both pubs, the server nonce and the
  reveal; accepted on the device, reply "OK" / "NO".
- Device: `src/remote/wifi_remote.{h,cpp}`, all on the loop task,
  serviced from `RemoteControl::update()`. WiFi requests have their own
  parser and payload buffer; `sendResponse()` goes to the session while
  `_toWifi` is set; responses are queued in PSRAM and sealed 4 KiB at a
  time into non-blocking `send()`, so screenshots don't block the loop.
- Policy: off at boot (not persisted), pref `rc_idle_min` (default 30)
  auto-off, off on WiFi disconnect / SSID or IP change, IPv4 private and
  link-local peers only, one client, unknown keys / bad records / slow
  handshakes closed silently, 5 failures = 60 s lockout. Paired hosts
  (<= 4) in NVS namespace `ezremote`, blob `hosts`. Needs an unlocked
  identity (ECDH). `ez.remote` calls that change security state error
  inside a WiFi-originated command (`RemoteControl::inWifiCommand()`).
  Status bar shows `RC` while listening. No mDNS.

### Fuzzing (`tools/fuzz/`)

libFuzzer + ASan/UBSan harnesses build the pure parsing code on the host:
`mesh/packet.cpp`, `mesh/advert_data.cpp`, `mesh/node_store_codec.cpp`,
`mesh/datagram.cpp`, `mesh/meshtastic_wire.cpp`, `remote/request_parser.h`,
`remote/wifi_proto.*`, `util/rle.cpp`, `util/emoji_text.cpp`, and the
`ez.crypto`, `ez.compression` and JSON bindings inside the real Lua VM
(one `tools/fuzz/fuzz_<target>.cpp` each; seeds come from
`tools/fuzz/generate_seeds.py`). Code that a
harness covers must stay free of hardware headers; when adding a parser,
put it in its own file like those. `make -C tools/fuzz && tools/fuzz/run.sh 60`
runs everything; CI (`.github/workflows/fuzz.yml`) does the same on PRs that
touch those directories. `tools/remote/tests/test_lua_api_fuzz.py`
(`EZ_TEST_LUA_FUZZ=1`) fuzzes the on-device Lua API from an allowlist. New
`ez.*` functions are skipped there until added to `ALLOW`. See
`tools/fuzz/README.md`.

### Host binding tests (`tools/tests/bindings/`)

Runs the real C++ Lua bindings inside the real Lua VM on a PC (gcc or
clang, OpenSSL, zlib; no device, no PlatformIO build) and asserts on
behaviour. Tests are Lua scripts under `tools/tests/bindings/tests/` that
call `ez.*`; `lib/t.lua` has the asserts and the `host` table plays the
hardware (`host.advance(ms)` moves `millis()` and runs the update pass,
`host.logs()`, `host.nvs_seed()`, ...). Each case runs in its own forked
process. `tools/tests/bindings/README.md` has the full reference.

```bash
make -C tools/tests/bindings                 # ASan + UBSan build, all tests
make -C tools/tests/bindings FILTER=cancel   # cases whose name matches
make -C tools/tests/bindings coverage        # gcov table + gate
```

`LIBDEPS` defaults to `.pio/libdeps/t-deck-plus` (any `pio run` fills
it). The VM build rules live in `tools/host/lua_vm.mk` and the Arduino
shim in `tools/fuzz/shims/`; both are shared with the fuzzers.

**A fix to a binding comes with a host test that fails without it.**
Write the test first, see it fail, then fix. If the binding sits in a
file that needs hardware headers, move the pure part into its own
`*_bindings.cpp` with a `register...Functions(L)` and add it to
`FIRMWARE_SRCS` in the Makefile and to `createVm()` in `host/main.cpp`.
Built today: `timer_bindings.cpp` (`ez.system.set_timer` / `set_interval`
/ `cancel_timer`, `defer()`, `processLuaTimers`), `bus_bindings.cpp`,
`prefs_bindings.cpp` (`ez.storage.*_pref*`), `mesh_codec_bindings.cpp`
(`ez.mesh.req_*` / `resp_*` / `caps_*`), `companion_bindings.cpp`,
`crypto_bindings.cpp`, `compression_bindings.cpp`, `json_codec.cpp`,
`spam_bindings.cpp`, plus `lua_protect.cpp`, `mesh/datagram.cpp`,
`mesh/companion_proto.cpp` and `remote/lua_result_json.cpp`. The
rest of `system`, `storage` and `mesh`, and every binding that needs a
display, radio or filesystem, is only reachable from
`tools/remote/tests/` on a device.

Coverage gate: the "Binding tests" job in `pr-build.yml` (required check)
runs the tests and `make coverage` on every PR and writes the per-file
table to the job summary. `coverage-baseline.json` holds a `baseline` and
a `floor` per file plus a `total`. The job fails when a file is more than
1 point under its baseline or under its floor, when the total drops, or
when a built file has no entry. After adding tests run
`make -C tools/tests/bindings coverage-update` and commit the JSON; it
only raises numbers. Lowering one is a hand edit with the reason in the
commit message.

Pref type rules (`tests/prefs.lua`): `get_pref` returns the Lua type
`set_pref` stored, decided by the NVS entry type. uint8 is a boolean
(`putBool`; nothing else writes uint8 into `lua_storage`, the flasher
seeds int8 0/1, which stays an integer), a 4-byte blob is a float
(`putFloat`, single precision), other integer widths are integers.
Entries from older firmware use the same types, so they read the same
way; before this, booleans read back as `1`/`0` and floats as `""`.
`set_pref(key, "")` returns true. Bus: `ez.bus.unsubscribe` erases the
entry and releases the callback ref, and a subscriber removed during
delivery does not get the message being delivered. Timers compare
deadlines with signed differences, so they survive the millis() wrap.

### Host tests (`tools/tests/`)

`sh tools/tests/run_all.sh` discovers and runs every host test:
`*.lua` on `tools/bin/lua32` (the firmware's `LUA_32BITS` build) and
`lua5.4`, `*/run.sh`, `*.py` and `*.cpp`. CI runs it in pr-build.yml's
"Host tests" step, so a new test needs no workflow edit. Anything that
can't run there goes in the runner's `SKIP` list with a reason; an
unrecognised file or directory fails the run. `remote_lua_stack.py`
needs `LUA_SRC` (the Esp32Lua sources); `ALLOW_MISSING=1` skips it locally.

### Simulator (`tools/sim/`)

Native (SDL2) and WebAssembly builds of the real firmware sources and
embedded Lua against a host HAL in `tools/sim/hal/` (shadow Arduino /
ESP-IDF / FreeRTOS / RadioLib headers, host-directory `/fs` and `/sd`,
file-backed NVS, cooperative FreeRTOS). `make -C tools/sim` builds
`build/native/ezos-sim`; `make -C tools/sim web` builds `web/dist/`
(needs emsdk). `--size WxH` changes the panel size Lua sees through
`ez.display.get_width/height`; `--remote-pty LINK` serves
`tools/remote/ez_remote.py` on a PTY. Radio is a null link behind
`sim::RadioLink`; WiFi, BLE, ESP-NOW, HTTP, OTA and audio are stubs that
return `nil, "... not available in the simulator"`.
`tools/tests/sim_smoke/run.sh` boots it headless to the Desktop.
Keep shared code buildable there: hardware access belongs behind the
headers the HAL shadows, not behind `#ifdef EZ_SIM`. Layouts should read
`theme.SCREEN_W/H` (from the display) rather than 320/240. Details and
known gaps: `tools/sim/README.md`.

### Test-only Lua surfaces (ez.debug / ez.bench)

`ez.debug.*` (AsyncIO queue stats, SD remount, heap snapshots, last
panic) and `ez.bench.*` (micro-benchmark scenarios + boot profile
timeline) are test-only scaffolding for the pytest harness under
`tools/remote/tests/`. They live alongside the public bindings but are
**not** part of the public Lua API -- same trust model: don't depend on
them from app Lua, and don't add UI surfaces that expose them. The bench
scenarios are registered in a static array in
`src/lua/bindings/bench_bindings.cpp` -- adding more is a one-line
Scenario struct plus a `run()` function. Boot profile markers are
recorded by `bootProfileMark()` in C++ (early `main.cpp` checkpoints)
and `ez.bench.mark()` in Lua (`lua/boot.lua` service-init marks); the
ring buffer is fixed at 64 entries and dumped via
`ez.bench.boot_profile()`.

## Map tools (`tools/maps/`)

One-command builder that turns a regional PMTiles into the device's
`.tdmap` raster format.

| File | Purpose |
|------|---------|
| `make_map.py`  | CLI entry point. `make_map.py <region>` builds a preset; `make_map.py custom <pmtiles> --bounds W,S,E,N --zoom MIN,MAX` rolls a custom region; `make_map.py inspect <tdmap>` dumps an archive. |
| `tdmap.py`     | Format module: writer, reader, inspect/verify CLI, MVT renderer, label extractor, land-mask helpers, 3-bit packing. |
| `regions.py`   | Region preset catalogue. Add a `Region(...)` here and `make_map.py <name>` Just Works. |
| `planetiler.sh` | One-time source-prep step: Docker wrapper that produces a regional `.pmtiles` from Geofabrik OSM data. |
| `viewer.html`  | Browser-based TDMAP viewer. |

```bash
cd tools/maps
pip install -r requirements.txt
./planetiler.sh netherlands 14         # one-time, ~10 min, needs Docker
python make_map.py netherlands         # converts to netherlands.tdmap
python make_map.py custom local.pmtiles \
    --bounds 4.7,52.3,5.05,52.45 --zoom 11,14 -o ams.tdmap
python make_map.py inspect netherlands.tdmap
```

`tdmap.py` also reads the Protomaps basemap schema (`adapt_protomaps`
maps its layer/`kind` names onto OpenMapTiles), so a small extract from
`pmtiles extract https://build.protomaps.com/<date>.pmtiles` works
without Docker. The simulator's demo map
(`tools/sim/data/sd/maps/greenwich.tdmap`, OSM/ODbL) was built that way;
the commands are in the README next to it.

Copy `.tdmap` files to `/sd/maps/`. The Map app's loader
(`screens/tools/map_loader.lua`) lists every archive there; "Set as
default" via the M-key actions menu skips the picker on subsequent
opens.

Failure surfaces (loud):
  * source `.pmtiles` missing  → prints the exact `planetiler.sh` invocation
  * zoom outside source range  → `requested zoom A..B is outside source's M..N`
  * bounds produce zero tiles  → `bounds produce zero tiles at the requested zoom range`

Checkpoints (`.checkpoint` next to the output) appear mid-build, are
re-used automatically on rerun if the config + source still match, and
are removed on success — no user-facing checkpoint files left behind.

### TDMAP format (v6)

Writer emits v6 only; reader rejects pre-v6 with a "regenerate" message.

- **Header** (33 bytes): magic, version, compression type, tile/label
  counts, offsets, zoom range. `palette_count` is always 0; the byte is
  kept for header-shape stability.
- **Metadata block**: 4-byte length + TLV tags (region name, bounds,
  build timestamp, tool version, source hash). Always present (length
  may be 0) so readers don't need a version-conditional branch to
  locate the index.
- **Tile index**: sorted by `(zoom, x, y)` for binary search.
- **Tile data**: zlib-compressed 3-bit indexed pixels.
- **Labels**: geographic coords (`lat_e6`, `lon_e6`), zoom ranges,
  label types.

Semantic feature indices (0-7): Land, Water, Park, Building, RoadMinor,
RoadMajor, Highway, Railway. Tile colors are **not** stored in the
archive -- the on-device renderer maps indices to RGB565 via
`ezui.theme.map_palette()`, so a single archive serves both themes.

## Rolling OTA updates

Pushes to `main` / `test` trigger `.github/workflows/main-artifacts.yml`
/ `test-artifacts.yml`. Each has two jobs:

- **build** (no secrets, `contents: read`): installs npm/pip/PlatformIO
  deps, builds firmware, and writes an unsigned `manifest.json` (SHA,
  version, sha256, size, asset URL, `home_*` fields for the Heltec
  home-node app image `home-firmware.bin` (built in the same job with
  `EZOS_VERSION` passed to `build_version.py`), plus `full_*` variants for the
  bootloader+partitions+app blob). On `main` it also runs `xtr-changelog
  release --execute --commit --tag` locally and hands the release commit
  + `vX.Y.Z` tag to the next job as a git bundle. On `test` the changelog
  is regenerated in the workspace only; nothing is committed.
- **publish** (`contents: write`, `environment: release`, the only job
  with `OTA_SIGNING_PRIVKEY` and, on main, `RELEASE_PUSH_KEY`; both live
  in the `release` environment, which only `main` and `test` may deploy
  to): fails if the signing secret is
  missing, signs the manifest, validates the full asset set with
  `tools/ota/verify_release.py` (sizes, hashes, URLs, signature against
  `kOtaSigningPubkey`), then on main checks the release commit with
  `tools/ota/check_release_commit.sh` (single parent = the triggering
  commit; only `CHANGELOG.md`, `changelog/*.json` and the version field
  of `package.json` / `package-lock.json` may change) and pushes it + the
  tag with `git push --atomic` over the deploy key. Its Python deps come
  from the hash-pinned `tools/ota/requirements-publish.txt`. Finally it moves the
  `rolling-*` tag and updates the existing GitHub Release in place with
  `gh release upload --clobber` (binaries first, manifest + signature
  last) instead of deleting and recreating it.

Each channel has a `concurrency` group (`rolling-main` / `rolling-test`,
`cancel-in-progress: false`) so publishers never overlap. If `main`
advanced during the build, the atomic push is rejected and the existing
release is left alone; `test` skips publishing if `rolling-test` already
points at a newer commit. Signed builds are kept as `firmware-main-*` /
`firmware-test-*` run artefacts (prune caps at 3 per channel).

`paths-ignore` excludes generated files (`changelog/versions.json`,
`changelog/archive.json`, `lua/docs/changelog.json`, `CHANGELOG.md`).
`platformio.ini` is deliberately not excluded: a dependency, flag or
platform change there must produce a build. The release commit also
changes `package.json` and `platformio.ini` (version stamp), neither
excluded, so its `[skip ci]` prefix is what actually breaks the loop.

CI tooling is pinned: actions by commit SHA, `platformio==6.2.0` and
`esptool==5.7.0` via pip. `.github/dependabot.yml` opens weekly PRs
against `test` for action SHAs and the npm lockfiles. Claude review
cancels superseded runs and skips draft PRs; the Pages deploy job alone
holds `pages: write` / `id-token: write`.

On-device update (`lua/screens/settings/firmware_update.lua`): user
picks `main` / `test`, screen fetches `manifest.json` and
`manifest.json.sig`, calls `ez.crypto.ed25519_verify` against the
embedded `kOtaSigningPubkey` (`src/ota_pubkey.cpp`), and only on valid
signature passes the raw manifest + signature into
`ez.ota.apply_full_url`, which verifies them again in C++ and reads
`full_z_url` / sizes / hashes from the signed bytes. It refuses a
manifest whose `built_at` is older than `ez.ota.version_floor()` (newest
build marked valid on this device, NVS `ota/floor`) unless
`allow_downgrade` is passed after the user confirms. The manifest also
carries `versions_sha256` (the What's new screen only renders a
`versions.json` that matches) and `packages` (`id -> sha256` of each
release `.ezpkg`).
Devices download `firmware-full.bin.zz`, a zlib stream (level 9, 32 KB
window) of `firmware-full.bin` made by `tools/ota/compress_image.py`;
`full_z_*` describe the download, `full_size` / `full_sha256` the inflated
image, and both hashes must match. The streamer inflates with the ROM
tinfl (state and 32 KB window in PSRAM) and writes the firmware straight
into the inactive OTA partition. Resume: every 128 KB of compressed input
it snapshots the tinfl state, window, both SHA-256 contexts
(`ezcrypto::Sha256::copyFrom`) and offsets; a retry restores the snapshot
and asks for `Range: bytes=<snapshot>-`, rewriting the image bytes after
it with identical data. Without a snapshot (or if the server answers 200)
it starts again from byte 0. `firmware-full.bin` and `firmware.bin` stay
published for the web console and manual flashing. After verifying, it
compares the
image's bootloader (0x0) and partition table (0x8000) with flash. After
the stream hashes match it re-reads the app from flash and hashes the
whole image again (a resumed download rewrites part of it without an
erase). If both system regions match it switches the boot slot via direct
otadata write, with the entry state `ESP_OTA_IMG_NEW` so the bootloader's
rollback (`CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE`) applies: the new image
boots as PENDING_VERIFY, `boot.lua` calls `ez.ota.mark_valid()` 5 s after
boot, and an image that resets before that is marked ABORTED and the
previous slot boots. If
either differs it stops with an `ota/progress` `phase = "confirm"`
event (`bootloader_differs`, `partitions_differ`) and keeps those
regions in PSRAM; the screen then calls
`ez.ota.confirm_system_write("keep" | "write" | "cancel")` to finish
without downloading again. "keep" is refused when the partition table
differs. "write" is refused (`write_allowed = false`, reason in
`write_refusal`) when the new table moves, resizes, adds or drops an
app slot or otadata, or overlaps them or 0x0-0x9000 with another
partition: the app and otadata were written at the old table's offsets,
so the next boot would find nothing (issue #442; rules in the pure
`src/util/ota_ptable.h`, host test `tools/tests/ota_ptable`). Each
system region is backed up, written, read back and restored on a
mismatch before otadata moves. ESP-IDF 5 aborts the app on `esp_flash_*` writes to those
regions (`CONFIG_SPI_FLASH_DANGEROUS_WRITE_ABORTS`, baked into the
prebuilt core), so "write" goes through a private copy of the default
chip descriptor with the `region_protected` OS hook cleared
(`writeProtectedRegion` in `ota_bindings.cpp`). Don't use the ROM
`esp_rom_spiflash_*` routines for this: they erase with interrupts off
on both cores and trip the interrupt watchdog.
Trust flows from the signature: SHA-256 is re-checked against the
manifest while writing. TLS adds transport authenticity on top: every
HTTPS client (`ez.http`, pull OTA, package downloads, home node OTA and
feeds) calls `tls_trust::verify_server()` (`src/util/tls_trust.h`),
which attaches ESP-IDF's full x509 bundle (Mozilla roots) and checks
chain + hostname. Validity dates are not checked (`MBEDTLS_HAVE_TIME_DATE`
is off) because the clock is often unset at boot. Self-signed / LAN
HTTPS is refused; LAN endpoints use plain http.

Rollback confirm: `verifyRollbackLater()` returns true, so a new image
stays `pending_verify` until `services/ota_confirm` calls
`ez.ota.mark_valid()` -- once `boot.lua` has started services AND
`screen.lua` has flushed a frame with the Desktop at the stack root.
A reset before that rolls back. `ez.ota.image_state()` reads the
otadata state.

Download robustness (`pullFullTask` in `ota_bindings.cpp`):
- The body read uses `Request.idle_timeout_ms` (30 s without a byte),
  not a total deadline. The old 120 s total timeout cut every download
  slower than ~30 KB/s at 2.3-2.5 MB with "body read failed" and a TCP
  RST from the device.
- Up to 6 attempts with 2/4/8/16/30 s backoff, waiting up to 30 s for
  WiFi. A retry starts again at the original URL (GitHub's signed
  redirect targets expire) with `Range: bytes=<stream_offset>-`; a 206
  is accepted only if its `Content-Range` starts at that offset with the
  same total, so the running SHA-256 and the flash writes stay
  contiguous. A 200 to a resume restarts from byte 0. Flash errors,
  4xx and range mismatches are not retried. Progress phases: `connect`,
  `start`, `write`, `retry` (with `error` = reason and attempt), then
  `end` / `confirm` / `error`.
- The task holds esp_pm `CPU_FREQ_MAX` and `NO_LIGHT_SLEEP` locks.
- mbedTLS allocates from PSRAM (`CONFIG_MBEDTLS_EXTERNAL_MEM_ALLOC` in
  `sdkconfig.defaults`): internal RAM is ~35 KB free after boot, too
  little for the 2 x 16 KB TLS record buffers next to WiFi and lwIP.
- `services/update_mode` (called by the firmware screen before
  `apply_full_url`): closes every screen between the root and the
  update screen, stops the audio engine, turns off display DMA flushing
  (internal bounce buffers), pauses Bluetooth
  (`ble_companion.pause()`, issue #382), holds the `ota` wakelock and
  runs a full GC. `leave()` restores DMA, resumes Bluetooth and drops
  the wakelock; update_mode calls it itself on `ota/progress` `end` /
  `error` (not `confirm`), so it never outlives the download. The
  firmware screen refuses Back while the download runs (it cannot be
  cancelled), cancels at `confirm`, and defers its own WiFi/BLE cleanup
  via `update_mode.after_leave(fn)` if closed mid-download (issue #443).
  Closed screens stay closed. LoRa RX keeps running (its buffers are static).

**Setup ceremony** (once per project):

1. `pip install pynacl && python tools/ota/gen_signing_key.py`
2. Paste private key into the `release` environment secret
   `OTA_SIGNING_PRIVKEY`.
3. Paste C-array form into `kOtaSigningPubkey` in
   `src/ota_pubkey.cpp` (replacing the all-zero placeholder).
4. Build + flash. Devices flashed before this won't accept rolling-main
   updates -- `ez.ota.signing_pubkey()` returns nil and the screen shows
   "OTA signing not configured on this device".

Key rotation: burn a new firmware containing the new pubkey, then
rotate the secret, then update every consumer of the pubkey. Concretely:
(a) regenerate the keypair with `tools/ota/gen_signing_key.py`,
(b) replace the C array in `src/ota_pubkey.cpp`'s `kOtaSigningPubkey`,
(c) replace the hex constant `OTA_PUBKEY_HEX` in
`console/src/flash/manifest.ts` -- the web flasher verifies the same
manifest signature, and missing this step makes every new release look
"unsigned" to the console even though the on-device updater still
accepts it, (d) rotate the `OTA_SIGNING_PRIVKEY` GitHub secret, (e)
reflash every device in the field. **Don't lose the private key** --
recovery means reflashing every device manually.

### Branch ruleset push gate

The workflow's `xtr-changelog --push` step pushes `[skip ci]` release
commits + tags back to `main` / `test`. Both branches are protected by
repo rulesets (`scripts/branch-protection.sh`); the `pull_request` rule
blocks direct pushes from any actor not on the bypass list, including
the workflow's `GITHUB_TOKEN`. The "GitHub Actions" identity does not
appear in the bypass picker on the free org plan.

**Workaround**: a write-enabled deploy key `auto-release-push` (private
half in repo secret `RELEASE_PUSH_KEY`) **plus a `DeployKey` bypass
actor on each ruleset**. Only the `publish` job of
`main-artifacts.yml` uses the key: it checks out over SSH with it so the
release push flows through the same key. **Deploy keys do NOT bypass rulesets
implicitly** -- the `DeployKey` bypass actor must be present (it
covers any deploy key on the repo; the API stores it with
`actor_id: null`).

If OTA releases stop publishing, check the publish job's "Push release
commit and tag" step. `GH013 / Changes must be made through a
pull request` means the push reached GitHub but the `pull_request` rule
fired. Two common causes:

1. The `DeployKey` bypass entry is missing from the ruleset's
   `bypass_actors`. Re-run `scripts/branch-protection.sh`, or add it
   manually:
   ```sh
   gh api repos/ezmesh/ezos/rulesets        # find the ruleset id
   gh api -X PUT repos/ezmesh/ezos/rulesets/<id> -f \
       'bypass_actors[][actor_type]=DeployKey' \
       -f 'bypass_actors[][bypass_mode]=always' ...
   ```
   (The PUT replaces the full payload.)
2. SSH push failed because the deploy key
   is missing or the secret was rotated. Regenerate with
   `ssh-keygen -t ed25519`, register the public half via
   `POST /repos/ezmesh/ezos/keys` with `read_only: false`, re-upload
   the private half to `RELEASE_PUSH_KEY`. The publish job's checkout
   step log shows whether the SSH key was set up.

## C++ binding safety

### Dangling `lua_State*`

**CRITICAL:** Never store a `lua_State* L` parameter in a
static/global variable when the function may be called from a Lua
coroutine. The coroutine's state becomes invalid after it is GC'd,
crashing later use of the stored pointer.

Has bitten this codebase twice:
- Packet callbacks in `mesh_bindings.cpp` -- captured the registering
  coroutine's state, crashed once GC'd. Fixed by switching to
  `LUA_STATE` at call sites (`mesh_bindings.cpp:166`).
- `timerLuaState` in `system_bindings.cpp` -- stored boot coroutine's
  state, crashed on 30-second timer. The timers (now in
  `timer_bindings.cpp`) use `LUA_STATE`; `tools/tests/bindings/tests/timers.lua`
  has a case for it.

**Fix pattern**: use the `LUA_STATE` macro
(`LuaRuntime::instance().getState()`), which always returns the main
Lua state. Include `lua_runtime.h`.

```cpp
// BAD: L may be a coroutine state that gets GC'd
static lua_State* savedState = nullptr;
LUA_FUNCTION(my_func) { savedState = L; }

// GOOD: always use main state
void myCallback() {
    lua_State* L = LUA_STATE;
    if (L) { lua_pcall(L, ...); }
}
```

When writing bindings that register callbacks, audit every `lua_State*`
that outlives the current function call. If stored, it must come from
`LUA_STATE`, not the `L` parameter.

### RNG choice for crypto-adjacent values

`math.random` in Lua 5.x is a non-cryptographic PRNG with weak seeding
(we call `math.randomseed(ez.system.millis())` at most points; an
observer who watches a peer come online can narrow the seed to a
millisecond). It is fine for games (board shuffles, spawn positions,
snake apple placement) but **must not** be used for anything that
another node could try to predict or replay:

- invite-token nonces
- packet sequence / id values
- file-transfer ids
- any value passed to a hash that another peer will see
- random delays that gate retransmit / dedup logic

For those, use:

- `ez.crypto.random_bytes(n)` -- n raw hardware-seeded bytes (1..256).
  Backed by `esp_fill_random()` -> ESP32-S3 hardware RNG.
- `ez.crypto.random_int(lo, hi)` -- uniformly distributed integer in
  the inclusive range `[lo, hi]`, rejection-sampled on top of
  `esp_fill_random`. Use this when the call site wants a bounded
  integer (transfer ids, sequence numbers, etc.).

C++ code already does the right thing in most places: `esp_random()` is
used directly in `wifi_bindings.cpp`, `ota_bindings.cpp`, and
`Identity::generateKeyPair` via RadioLib's `RNGClass::rand()`. Anything
new on the C++ side should follow the same pattern -- never call
`rand()` or `random()` from `<stdlib.h>` for security-sensitive output.

Caveat: `esp_fill_random` returns deterministic values **before WiFi or
BT is initialized**. We init the radio early enough that this isn't a
problem for steady-state use; for boot-time crypto (identity key
generation in `Identity::generateKeyPair`) we already seed via RadioLib
which mixes in hardware noise from the LoRa modem. New code that runs
before the first `WiFi.begin()` should be aware of the constraint.

### 32-bit Lua integers

The firmware builds Lua with `LUA_32BITS`: integers are 32-bit and
floats single precision (`tools/bin/lua32` mirrors it; run host tests
with it). Hazards:

- Hex literals wrap: `0x100000000` is 0 and `0x80000000` is the most
  negative integer, so `v + 0x100000000` / `v - 0x100000000` sign fixes
  do nothing on the device. Encode 32-bit fields with
  `string.pack("<I4", v & 0xFFFFFFFF)` and decode signed ones with
  `string.unpack("<i4", s, o)`; both behave the same on 64-bit Lua.
- 64-bit values (e.g. the home-node admin counter, 8 bytes on the
  wire) go through `lua/util/u64.lua`, never `"<I8"` on a Lua integer.
- Large decimal literals (`4294967296`) are single-precision floats;
  use integer masks for unsigned wrap, e.g. `(now - prev) & 0xFFFFFFFF`.
- `ez.system.millis()` goes negative after ~24.8 days of uptime and
  `get_time_unix()` after 2038. Compare deadlines as `now - deadline >= 0`
  and read unix time with `math.ult` where it matters. Most UI timing
  code still uses plain `>=` on millis; fix it when touched.
- File sizes and offsets above 2 GiB do not fit; SD files that large
  are not supported.

## Documentation

The docs site (https://ezme.sh) is generated in CI by
`.github/workflows/docs.yml` and deployed from `main`; the generated
`docs/api/`, `docs/manual/` and site HTML are git-ignored, not committed.

- `docs/manual/` -- user manual. Generated references (menu, settings)
  as Markdown + HTML; the hand-written guides from `lua/docs/manual/`
  are rendered to HTML only, since they already ship in firmware.
  `/manual/` itself is `lua/docs/manual/index.md` with the list of all
  pages appended.
- `docs/api/` -- Lua API reference, **generated from C++ binding
  annotations and Lua doc comments** by `tools/generate_lua_docs.py`.
- `docs/console/` -- the web flasher, built from `console/`.
- `docs/sim/` -- the browser simulator (https://ezme.sh/sim/): `make -C
  tools/sim web` with emsdk (version pinned as `EMSDK_VERSION` in
  `docs.yml`, same as `sim.yml`), page from `tools/sim/web/shell.html`,
  plus a `build.json` (`sha`, `channel`, `version`) the page shows. The
  page passes `--demo`: the simulator-only demo world in
  `tools/sim/hal/src/demo_world.cpp` (12 fictional nodes around Greenwich
  Park with keys from a fixed seed, a `#demo` channel, a demo contact
  "Juniper" that ACKs and answers DMs, overheard traffic of every packet
  type, a GPS walk over Serial1 NMEA, a battery cycle, a fake Wi-Fi
  network). None of it is in the firmware. Fresh visitors skip
  onboarding (NVS seeded with `onboarded` only) and get a fresh identity.
  `?screen=<name>` opens a whitelisted screen (`SCREENS` in shell.html);
  `SIM_LINKS` in `tools/docs_site.py` adds "Try it in the simulator"
  buttons to manual pages. Built on PRs as a check, deployed only from
  `main`, so it goes live with the next main release.

### Annotation conventions

Every binding under `src/lua/bindings/` is documented inline. The
generator's docstring has the full grammar; common cases:

```cpp
// @module ez.display
// @brief Display drawing and rendering functions
// @description ...
// @end

// @lua ez.display.draw_text(x, y, text, color) -> nil
// @brief Draw a string at (x, y)
// @param x  X coordinate (pixels)
// @param y  Y coordinate (pixels)
// @param text  UTF-8 string (ASCII-only on default fonts)
// @param color  RGB565 color
// @example
// ez.display.draw_text(8, 8, "hello", 0xFFFF)
// @end

// @bus key/down
// @brief Posted on every keypress (before per-screen handling)
// @payload { key: string, special: bool, ctrl: bool, shift: bool }
```

`@bus`, `@param`, `@return`, and `@example` all flow into the published
API page.

### Lua module comments

Public functions in `lua/ezui/`, `lua/services/`, `lua/engine/` and
`lua/util/` use contiguous `---` doc comments with one explicit declaration
per block: `@function name(args)`, `@bus topic`, `@pref key` or `@field name`.
Prose, `@param name description`, `@return description`, `@payload` and
`@example` ... `@end` (Lua code) are rendered by `tools/lua_module_docs.py`.
Document exported aliases and returned object methods too; omit private/local
helpers and underscore-prefixed test seams. Keep comments alongside API changes.
The site groups these modules separately from C++ bindings. Guides live in
`docs/manual-web/ezui.md` and `docs/manual-web/lua-modules.md` (web only);
the tutorial is `docs/manual-web/first-app.md`. CI verifies
public-function and emitted-event annotation coverage.

Fenced code is highlighted at build time with Markdown codehilite/Pygments
(`tools/requirements-docs.txt`), without client JavaScript. Tag examples with
`lua`, `cpp`, `bash`/`sh`, `python`, `json` or `ini`; use `text` for diagrams
and command output. Untagged blocks are not guessed. Token colors follow the
site's dark/light system preference in `tools/docs_site/site.css`. Device
Markdown behavior is unchanged.

### Regenerating

```bash
python -m pip install -r tools/requirements-docs.txt
python tools/generate_lua_docs.py
```

Writes the Markdown references to `docs/api/` and `docs/manual/`. With
`markdown` installed (`tools/requirements-docs.txt`) it also builds the
HTML site: page HTML, landing page, technical-note HTML, `docs/CNAME` and
`docs/assets/`; without it, it writes Markdown only and says so.
Templates, CSS and JavaScript live under `tools/docs_site/`. Output is
git-ignored; CI rebuilds on pushes to `main` and again after the
"Main Branch Artifacts" release workflow, so the header shows the version
just released. The header date is the latest dated changelog release.
The site uses root-relative web links.

Verify with `python tools/check_docs_links.py` after building the console
(`cd console && npm ci && npm run build`) and copying the web simulator
into `docs/sim/` (the manual links to `/sim/`; CI also passes
`--require sim/index.wasm` etc., since only scripts fetch those). Serve `docs/` at the local root
with `python -m http.server --directory docs 8765`; opening files directly
will not resolve root-relative assets. No watch mode; regenerate after
changing annotations, manual sources, settings/menu inputs or site assets.

Web-only device screenshots are placed by `tools/docs_site/screenshots.json`;
optimized PNG captures live in `tools/docs_site/screenshots/`. Keep neutral
demonstration data in RAM, restore capture preferences, and never add image
markup to embedded manuals. See `tools/docs_site/README.md` for capture notes.

### Maintenance contract

- **Adding/modifying a Lua binding**: update the C++ annotation in the
  same diff. `@brief` minimum -- don't ship undocumented surface.
- **Adding/removing a Lua-only API** (service or ezui module, no C++
  binding): document under `lua/docs/manual/` if user-visible, in CLAUDE.md
  if developer-only.
- **New screen / app / settings panel**: add or update the matching
  source under `lua/docs/manual/`, then regenerate.
- **New manual page**: add it to `lua/docs/manual/toc.json` in the
  group and position where a reader should meet it. The docs build and
  `tools/tests/manual_toc.py` fail when a page is missing from the TOC
  or listed twice.
- **On-disk format changes** (TDMAP, prefs, transfer protocol): keep
  the Key Components / TDMAP / MeshCore sections honest. Bump version
  constants *and* prose in the same commit.
- **CLAUDE.md itself is a living doc**: when a section becomes wrong
  (renamed module, deleted screen, format bump), fix it in the same
  change set rather than letting drift accumulate.

The on-device docs reader (`lua/screens/tools/help.lua`) browses two
stores: firmware-embedded markdown under `lua/docs/` (hand-authored,
exposed via `ez.docs.list` / `ez.docs.read`) and SD-side markdown under
`/sd/docs/manual/` and `/sd/docs/api/` (bulkier auto-generated
reference). Both render through `lua/ezui/markdown.lua`.

The reading order of the manual is `lua/docs/manual/toc.json`: groups
with a title and an ordered list of page ids (the path under the manual
without `.md`). It is embedded as `@manual/toc.json`; Help groups and
orders its list with it (`lua/util/manual_toc.lua`), and
`tools/docs_site.py` builds the web sidebar groups from the same file
(`tools/manual_toc.py`). A group with `"section": "Developers"` is
listed under that sidebar heading, next to the API reference. The ids
`menu/index` and `settings/index` are the generated reference pages,
which exist on the web and SD card only; Help skips entries that are not
embedded. `markdown.lua` underlines `[label](page.md)` links but does not
follow them, so write the label as the target page's title. Fenced code
must start in column 0; an ordered list may be interrupted by a code
block and continue with its own number.

Source-of-truth split:
- `lua/docs/manual/` -- hand-authored, embedded in firmware. Edit
  directly; the embedder picks up on next `pio run`.
- `docs/manual-web/` -- hand-authored guides that are published on the
  site only (too long or too host-bound for firmware). Same page-id
  namespace and TOC as the embedded pages.
- Manual conventions: one kind of page per file (tutorial, how-to,
  reference or explanation); the H1 is the name used in the menu or
  the goal; a link label is the exact H1 of its target, because the
  device reader underlines links but cannot follow them; "Back (the
  back-arrow key)", "Wi-Fi", "advert", "direct message (DM)", "Key
  lock", "battery tier"; menu paths as `Menu > Settings > Radio`.
  Developer detail (wire formats, Lua APIs, host commands) goes in
  `docs/manual-web/`, not in the embedded user pages.
  `tools/tests/manual_toc.py` enforces the TOC, ASCII, the link
  labels, H2-only headings and a 125-line limit for embedded pages.
- `docs/manual/` and `docs/api/` -- auto-generated, git-ignored. The
  Markdown there is meant to be copied to SD for on-device reference
  reading; it holds only generated references, not the embedded guides.

## Key components

### Identity (Ed25519)
- Keypairs in NVS (`privkey`, `pubkey`).
- Node ID = first 6 bytes of SHA-256(pubkey).
- Sign/verify for message authentication.
- **Encrypted at rest (optional, issue #118):** if NVS key `id_wrap`
  exists, the plaintext `privkey` is absent and `Identity::init()`
  enters the `_locked` state. C++ loads the public key + node name
  but `_hasKeypair=false` so any sign / send_announce / shared-secret
  call refuses cleanly. Lua boot detects the state via
  `ez.identity.is_locked()` and pushes
  `screens/onboarding/passphrase.lua` over the desktop; on a correct
  passphrase, `services/identity_lock.unlock()` calls
  `ez.identity.unlock_with_passphrase(pass[, name])`, which decrypts
  the wrapped blob in C++ (PBKDF2-SHA256 KEK + AES-256-GCM AEAD, pubkey
  in AAD) and loads the keys. After unlock, mesh signing works again
  with no service restart.
- **Ceremony in C++:** `src/mesh/identity_wrap.{h,cpp}` (blob codec +
  `Identity::wrapWithPassphrase` / `unlockWithPassphrase` /
  `unwrapWithPassphrase` / `changePassphrase`), bound as
  `ez.identity.wrap` / `unlock_with_passphrase` / `unwrap` /
  `change_passphrase` / `wrap_info`. They take passphrases only; no
  binding returns or accepts the MeshCore or Meshtastic private key.
  The Meshtastic key reaches the ceremony through `IdWrapKeyHooks`
  (`meshtasticWrapHooks()` in `meshtastic_bindings.cpp`).
  `services/identity_lock` checks arguments, posts `identity/unlocked`
  and nothing else; the attempt counter is in
  `screens/onboarding/passphrase.lua`. Host test:
  `sh tools/tests/identity/run.sh` (`test_identity_wrap.cpp`, with
  fixture blobs sealed by the earlier Lua implementation via
  `gen_fixtures.lua`).
- **KDF cost:** 100k PBKDF2 iterations (stored per blob) take ~0.85 s.
  `ezcrypto::pbkdf2Sha256` runs `src/util/pbkdf2_sha256.cpp` (HMAC
  midstates cached, two compressions per iteration on the SHA
  peripheral), not `PSA_ALG_PBKDF2_HMAC`, which costs ~590 us per
  iteration (~60 s). Host test: `sh tools/tests/pbkdf2/run.sh`.
- **Wrap format** (`id_wrap` blob, `src/mesh/identity_wrap.h`): `[magic:4 "EZL1"]
  [version:1][kdf:1][iters:4 LE][salt_len:1][salt][nonce_len:1]
  [nonce][ct_len:2 LE][ct]`. Ciphertext is ct || 16-byte GCM tag.
  Version 2 (written now) encrypts `[ed25519 priv:64][meshtastic
  x25519 priv:32]` (the second key may be absent: 64-byte payload).
  Version 1 holds the Ed25519 key only and is still read; unlock
  re-wraps it as v2 under the same passphrase, taking the plaintext
  `mt_x25519` (or a new RAM-only key if there is none), then deletes
  the plaintext copy. A failed migration keeps the v1 blob and the
  plaintext key, and the next unlock retries.
- **Meshtastic key in the wrap:** while the identity is wrapped,
  `ensureKeys()` in `meshtastic_bindings.cpp` never generates a key
  (that would land in plaintext): locked -> PKI, `public_key()` and
  the `user()` key refuse; unlocked -> only a key already in RAM or a
  leftover plaintext `mt_x25519` is used. Unlock feeds the blob's
  key in through the `loadFromWrap` hook. Wrap deletes plain `privkey`
  first (the commit point) and `mt_x25519` second; remove writes
  `mt_x25519` back first, then `privkey`, then deletes `id_wrap`, so
  the boot rollback never drops the only copy.
- **Two-phase wrap commit:** wrap writes `id_wrap` first, reads it
  back and decrypts it, then deletes plain `privkey`. Power loss between the two leaves both
  present; `Identity::init()` detects the inconsistent state and
  rolls back by deleting `id_wrap`, so the next boot is unwrapped
  on the original key.
- **No key export:** the private keys stay in C++. `Identity` has no
  getter for `_privateKey`; the wrap ceremony is an `Identity` member.
  Plaintext is written back only by `unwrapWithPassphrase` (via
  `Identity::writePlainPrivateKey`, which accepts only this identity's
  key while unlocked and wrapped). The Meshtastic `keyForWrap` hook
  refuses while locked and for a key loaded from `id_wrap` (or whose
  plaintext copy was deleted), so a blob cannot be re-sealed to leak it.

### Contacts
- Up to 64 contacts. Escaped v2 records are stored in 3000-byte NVS
  string chunks (`ct2_a1`, `ct2_b1`, etc.). `contacts_v2` selects the
  committed bank and chunk count; the other bank stages the next save.
- Percent, pipe, semicolon and NUL bytes in names/notes use `%XX` escapes.
  The snapshot starts with `2;` so an empty list is a nonempty NVS value.
- Without a v2 pointer, read legacy `contacts_v1` four/five-field records.
  The first successful mutation migrates the list, then deletes the legacy
  `contacts_v1` key (NVS is only 20 KiB), so downgrading to older firmware
  shows no contacts.
- Failed persistence returns false, restores service state, emits no change
  event and posts a notification. A save needs room for a second snapshot
  while it runs; the previous bank is deleted once the pointer moves.

### Channels
- Channel history and inbound DM history sanitize decoded sender names and
  text with `util.chat_ascii`: one `?` per byte outside 0x20..0x7E.
  Run after relay parsing; never alter binary headers or ACK/replay inputs.
- Default `#Public`, joined automatically at startup.
- Encrypted channels: AES-128-ECB. Key = SHA-256(password)[0..16], or a
  raw 16-byte key (issue #362). Raw keys use the stock MeshCore share
  format: 32 hex digits (meshcore_py `channel_secret.hex()`). Hashtag
  channels in stock MeshCore use SHA-256("#name")[0..16], which ezOS
  matches when the password is left empty (password = name).
  `util/channel_key.lua` parses/formats; the join screen treats a
  32-hex-digit password field as a key. `channels.join_with_key()`,
  `get_key_hex()`, `is_private()`. Pref `joined_channels` entries are
  `name|password|hidden`, or `name||hidden|<hex key>` for raw-key
  channels (older firmware drops those entries). Channel invites put
  0x00 + key in the password slot for raw-key channels.
- GRP_TXT plaintext: `[timestamp:4 LE][type:1][sendername: text]`.
- Flood scope ("Reach"): pref `ch_s_<name>` per channel and
  `dm_s_<first 8 pubkey hex>` per contact (DM TXT_MSG floods plus the
  PATH_RETURN / ACK floods back to that contact; DIRECT carries none).
  Format and parsing in `lua/util/flood_scope.lua`: `""`/unset = the
  Settings > Radio region, `"*"` = unscoped, otherwise a comma-separated
  region list of which only the first entry goes on air as
  `transport_codes[0]`. The list form lets a second region be added
  without migration; `transport_codes[1]` stays 0 on send and is ignored
  on receive (upstream reserves it). UI: `screens/chat/scope_picker.lua`
  from channel/DM Alt+M and channel settings.
- Room server relays wrap an additional
  `[timestamp:4][type:1][sender: text]` inside the text.
- The 1-byte channel hash can collide: the receive path tries the MAC of
  every joined channel with that hash and takes the first that verifies.
- GRP_TXT has no sender field outside the plaintext. `pkt.sender_hash`
  from `ez.mesh.on_group_packet` is `path[0]`, the first repeater (nil at
  zero hops), so it is not used to name the sender or detect our own
  messages; a plaintext without `name: ` shows as "Unknown".

### ESP-NOW local link (issue #336)

Fast authenticated exchange between nearby ezOS devices; #260
(push-to-talk) is meant to sit on it as app 3.
- C++ `ez.espnow` (`src/lua/bindings/espnow_bindings.{h,cpp}`): start
  (powers the radio up in STA mode if off, remembers that), stop (radio
  back off only if it turned it on and no STA link / attempt / soft AP
  uses it), send(mac|nil, data) (v2 frames <= 1470 B, LRU table of 16
  unicast peers, "busy" when the driver queue is full), recv(), status().
  RX callback copies into a 32-slot PSRAM ring; `espnow_link::pump()`
  (from `wifiUdpPump()` in the loop) posts `espnow/rx` once until Lua
  drains to nil. `ez.wifi.set_power(false)` shuts ESP-NOW down first.
  Frames are unauthenticated at this layer.
- Wire + keys: `lua/util/local_link_wire.lua` (pure, host test
  `tools/tests/local_link.lua`). HELLO (beacon, display only), OPEN /
  ACCEPT / REVEAL (commit-then-reveal: OPEN carries a commit to
  nonce_a, ACCEPT nonce_b, REVEAL nonce_a plus a GCM key-confirm tag
  under k_ab; B answers with a DATA ping), DATA
  `[EN\2][4][sid:4][seq:4][ct][tag]`. Keys = SHA-256 over the MeshCore
  X25519 secret + both nonces + both pubkeys, per direction; 64-frame
  replay window; 6-digit code for first contact.
- `services/local_link`: `hold(tag, {discoverable})` / `release(tag)`,
  `connect(pub, cb)` (hops channels 1..13 when not STA-connected),
  `send(pub, app, bytes)`, `register_app(id, fn)`, `nearby()`. Radio on
  only while a hold, pending OPEN, half-open handshake or session exists
  (sessions idle out after 60 s; 5 s sweep timer only then). OPENs
  answered for contacts, or anyone while a discoverable hold exists; an
  OPEN costs no crypto, REVEALs from non-contacts are capped at 4/s and
  X25519 results are cached for 8 peers. A new session becomes the
  peer's primary only after it authenticated. `wifi_power` treats
  an active ESP-NOW as busy. Apps: 1 Nearby cards, 2 files, 3 PTT.
- `services/local_files`: app 2, streams from storage in 1432-byte
  chunks, window 24, cumulative ACK every 8, go-back on 800 ms stall,
  receiver writes `<target>.part` in 16 KB appends then renames. Cap
  64 MB. `file_transfer.send()` tries it first and falls back to the
  LoRa offer + SoftAP path; `arm_receive()` holds the link (`file_rx`).
- `screens/tools/nearby.lua` (Tools -> Nearby): discoverable hold,
  contact swap with code confirmation; contact is added only via the
  confirm dialog, pubkey from the session, never from the payload.

### Bluetooth LE companion (issue #258, phase 1)

The official MeshCore phone apps connect over BLE as to a stock companion.
- Transport `src/hardware/ble_link.{h,cpp}` (NimBLE, IDF component; host
  allocations in PSRAM via `CONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL`, 1
  connection, 4 bonds, NimBLE logs off so the host task never prints
  without the serial lock). Upstream service and UUIDs
  6E400001/2/3-B5A3-F393-E0A9-E50E24DCCA9E: one write = one companion
  frame in, one notification = one frame out (<= 172 B, sent >= 60 ms
  apart from `pump()` on the loop task, as upstream). Both
  characteristics need an encrypted MITM link: we are DisplayOnly with a
  random 6-digit passkey per pairing attempt, and new pairings only while
  `ez.ble.pair_window(s)` is open (Settings > Bluetooth "Pair a new
  phone", 120 s; 3 failures close it); SC + bonding, bonds in NVS
  namespace `nimble_bond`; repeat pairing deletes our old bond only
  while the window is open. Advertises
  the service UUID, name `MeshCore-<node name>` in the scan response,
  400-500 ms interval. Host-task callbacks only fill PSRAM rings / flags;
  `ble_link::pump()` (main loop, after `wifiUdpPump()`) posts `ble/state`,
  `ble/passkey`, `ble/pair_failed` and `ble/rx` (once until drained).
- Off = no stack: `enable()` runs `nimble_port_init()` (controller +
  host), `disable()` stops and deinits it. The controller's static RAM is
  released by Arduino at boot unless `bleInUse()` returns true; our strong
  `bleInUse()` (in `ble_link.cpp`) reads pref `ble_on` from NVS, so with
  Bluetooth off no internal RAM is spent, and the first switch-on needs a
  restart (`ez.ble.available()` false -> enable() returns "restart"). While
  on, the controller holds a no-light-sleep lock.
- Runtime off/on works once the memory was kept at boot:
  `nimble_port_deinit()` also disables + deinits the controller and gives
  its RAM back, and a later `enable()` starts it again without a reboot.
  `disable()` first terminates the connection (waits <= 500 ms for the
  DISCONNECT event, no re-advertising while stopping) so the phone sees a
  clean disconnect. `services/ble_companion.pause()` / `resume()` use this
  without touching `ble_on`; `services/update_mode` pauses Bluetooth for
  the firmware download, and the Firmware update screen pauses it from
  `on_enter` to `on_exit` because even the manifest TLS connect fails
  with ~5 KB free (issue #382). The background `update_check` does not
  pause (it would drop the phone every check); its fetch can fail while
  BLE is on. Measured on Node-F7A575 with WiFi
  up: ~5.5 KB internal free with BLE on, ~35.5 KB paused. If `resume()` can not start the
  stack (resume passes `min_free` 32 KB to `ez.ble.enable`; a user
  switch-on keeps the 40 KB guard), it posts a "restart"
  notification.
- RAM: with Bluetooth off the build costs ~4.8 KB of internal RAM (BT
  static data plus what stays in IRAM; `CONFIG_BT_CTRL_RUN_IN_FLASH_ONLY`
  moves ~20 KB of controller code to flash, at the price of possible
  stalls during flash erase). On, `nimble_port_init()` takes ~25 KB and
  the host task ~5 KB internal (measured with WiFi up: 44.8 KB free ->
  14.8 KB), even with host pools in PSRAM, legacy advertising only
  (`CONFIG_BT_NIMBLE_EXT_ADV` off; the extended API would replace
  `ble_gap_adv_start`) and small pools. `enable()` refuses ("memory")
  below 40 KB free internal.
- Protocol: frame codes and encoders are shared with the home node in the
  pure `src/mesh/companion_proto.{h,cpp}` (host test in
  `tools/tests/home_link/run.sh`); Lua reaches them as `ez.companion.*`
  (`src/lua/bindings/companion_bindings.cpp`, `ez.companion.code` names).
  `lua/services/ble_companion.lua` handles the commands on top of the ezOS
  services: contacts (`services.contacts` + node store), channels (index =
  `channels.get_list()` order, max 8, SET_CHANNEL -> `join_with_key` /
  `leave`), DMs via `dm.send` (same conversation as on-device sends; the
  SENT ack id is ours and PUSH_SEND_CONFIRMED follows `dm/status`
  delivered), and a 32-frame queue of received DMs / channel messages for
  SYNC_NEXT_MESSAGE. Pref `ble_on` ("0"/"1", default "0"). Settings >
  Bluetooth (`screens/settings/bluetooth.lua`); status tag `BT` / `BT+`.
- Not yet: BLE HID keyboards (phase 2), stopping advertising in survival,
  room/repeater logins, telemetry, signed messages.

### Push-to-talk (issue #260)

Voice over the ESP-NOW local link, app 3. Tools -> Push to talk
(`lua/screens/tools/ptt.lua`) picks a contact; `services/ptt.lua` owns
the session (link hold `ptt` + display wakelock `ptt` while open).
- Codec: 16 kHz IMA ADPCM, 640 samples (40 ms) per frame, 323 bytes
  `[predictor:2 LE][index:1][nibbles, low first]`; each frame carries its
  state, so a loss does not corrupt the next. Pure code in
  `src/audio/adpcm.h`, host test `sh tools/tests/adpcm/run.sh`.
- Capture: `mic::stream_start()` powers the ES7210 up only while talking
  and fills a 1 s PSRAM ring (task `mic_strm`); `stream_stop()` powers it
  down. `test_tone_hz` replaces mic samples with a sine (test hook).
- Playback: `src/audio/voice.{h,cpp}` decodes into a 1 s PSRAM ring;
  `AudioMode::Voice` in the speaker task resamples 16 -> 44.1 kHz.
  Starts at 160 ms buffered (the Lua loops on both ends deliver frames
  in bursts up to ~200 ms apart), re-prebuffers on underrun, caps at 500 ms,
  fills gaps up to 4 frames with silence, drops late frames.
- Bindings `ez.voice.*` (in `audio_bindings.cpp`): tx_start/tx_read/
  tx_stop, rx_push/rx_end/rx_reset, stats, decode.
- App 3 payloads: AUDIO `[1][seq:2 LE][frame]`, END `[2][seq:2]`, PING
  `[3][t:4]`, PONG `[4][t:4]` (keepalive every 20 s while open, RTT in
  `ptt.stats().rtt_ms`). Half duplex: incoming audio holds the floor
  until END or 600 ms silence; audio received while talking is counted
  as a collision and dropped. The 600 ms is one `set_timer` re-armed
  (cancel + set) on every frame, so it relies on `cancel_timer` taking
  the handle `set_timer` returned. Audio whose seq is not newer than the
  last END (within 2 s of it) is dropped as stale, so frames reordered
  behind the END don't re-take the floor. The 20 ms pump timer runs
  only while talking.
- Keys: hold the mic key (`is_held("0")`, matrix 0,6) or Space; Enter
  latches. A released key ends the transmission only after 400 ms
  (`RELEASE_GRACE_MS` in the screen); pressing again within that window
  continues it. Test hooks: `ptt.talk_start({test_tone_hz=})`,
  `ptt.capture(true/false)`.

### Channel invites (`join/v2`)
- `services/sharing` sends only `join/v2`. Token = `nonce(8, random_bytes)
  || expiry(4 LE, sender clock + 7 d) || AES-128-ECB(k_enc, body) || tag(8)`
  with `k_enc = HMAC(secret, "ezinv2-enc" || nonce)[0..16]`, `k_mac =
  HMAC(secret, "ezinv2-mac")`, `tag = HMAC(k_mac, "ezinv2" || issuer_pub
  || target_pub || nonce || expiry || ct)[0..8]` (secret = DM ECDH).
  A MAC, not Ed25519: a 64-byte signature does not fit one 120-byte DM.
- Single-use: accepting calls `mark_invite_used()`, which records the
  nonce in `/fs/inv_used.txt` (atomic_file, <= 64 unexpired entries).
- `join/v1` parses to `kind = "channel_invite_v1"` and is only shown as
  "Invite from older ezOS, ask for a new one". Host test:
  `tools/tests/invite_v2.lua`.

### SOS persistence
- An active SOS is stored in pref `sos_state` = `"<start_unix>,<elapsed_s>"`
  (start 0 when the clock was unset; elapsed refreshed on every send).
  `sos.restore()` (from `init()`) resumes it after boot with a sticky
  `sos_self` notification and a send 30 s later (the status bar shows an `SOS` tag while active); it expires 24 h after
  start by wall clock or by accumulated active time. `stop()` removes
  the pref and the notification. Host test: `tools/tests/sos.lua`.

- Re-send folding (`store_message` in `services/channels.lua`): a
  received message with the same sender (names are stripped of trailing
  whitespace on receive) and text (trailing whitespace ignored) whose
  timestamp is within 30 min of one of the last 32 messages joins it:
  `sent` = transmissions, `copies` = up to 8 `{ts, rx, rssi, snr, hops}`
  (first + newest), saved with the history. Same timestamp = relay copy
  (`count`). The copy is posted on `channel/message` with
  `is_repeat = true`, so it is not unread and does not notify. The home
  hub folds the same way in `GET /api/messages` (`fold_messages`).

### Untrusted packet data (`mesh/packet`)
- `mesh/packet` (and `ez.mesh.on_packet`) is a raw copy of every received
  packet, posted **before** any signature or MAC check. Its payload table
  carries `authenticated = false`. Subscribers may only display/count
  packets (packet sniffer) or run their own crypto check before acting
  (`direct_messages`, `custom_packets` MAC-verify with the shared secret).
- Never act on ADVERT fields from `mesh/packet`. Use
  `mesh/node_discovered` / `ez.mesh.get_nodes()` and require
  `sig_valid == true` before changing persistent state (contact renames,
  DM retroactive decrypt). The node table (`src/mesh/node_table.h`) is
  keyed on the full pubkey, never the 1-byte path hash. Unsigned ADVERTs
  still create nodes (`sig_valid = false`) but cannot change a signed
  entry and, when the table is full, displace only unsigned entries. A
  signed ADVERT for a known signed key is accepted only with a newer
  timestamp, so recorded ADVERTs cannot roll a node back. Forged ADVERTs
  are not repeated, and only the 32 signed app-data bytes are parsed.
  `sigValid` is persisted by the Node Store (flags bit 2).
- Subscriber inventory: `mesh/packet` -> `services.direct_messages`,
  `services.mesh_req`, `screens/tools/packet_sniffer`.
  `mesh/node_discovered` -> `services.contacts` (gated on `sig_valid`),
  `services.direct_messages` (gated), `services.link_quality` (RSSI only).
  `mesh/group_packet` -> `screens/tools/channel_sniffer` (display only).

### Message history (encrypted, `EZH1`)
- `services/history_store` keeps one JSON document per store
  (`{ v = 1, gen, lists = { [key] = {msg...} }, extra }`): store `dm`
  (lists keyed by peer pubkey hex, `extra.unread`) and `ch/<name>` per
  saved channel (list `msgs`). DMs are saved by default; channels only
  with pref `ch_p_<name>` = "1" (asked after joining via
  `screens/chat/ask_save_history`, toggle in channel settings). Note
  `ch_s_<name>` is the channel scope, not history.
- Tiers: flash `/fs/hist/<file>.ezh` always (lists cut to 50, or the
  channel limit if lower); SD `/sd/ezos/hist/<file>.ezh` while mounted
  (DM 500 per conversation, channels up to `ch_h_<name>`). File names:
  `dm.ezh`, `ch_<name sanitized, 12>_<sha256(store name) hex 8>.ezh`.
  Writes go to `<file>.tmp`, then remove + rename; reads fall back to
  `.tmp`. `gen` rises on every save. `util/history_merge.combine()`:
  SD wins when its gen >= flash gen, otherwise each flash list is
  joined onto the SD messages before its first message, and lists
  missing from the newer flash file stay deleted. The first save after
  a card appears (`storage/sd_changed`, posted by the boot SD poll)
  merges the card's archive in before overwriting it.
- Seal format: `[magic:4 "EZH1"][version:1 = 1][nonce:12][ct][tag:16]`,
  AES-256-GCM, AAD = magic || version || store name (binds a file to
  its store). Nonce from `esp_fill_random` per write. Key =
  HKDF-SHA256(ikm = identity private key, empty salt, info
  `ezos-history-v1`) via `Identity::deriveKey` (`src/util/hkdf.h`); it
  never reaches Lua. Bindings `ez.identity.history_seal/open/available`
  (`src/util/history_seal.{h,cpp}`, pure). While the identity is
  passphrase-locked nothing loads or saves (`save()` refuses until
  `load()` ran); `identity_lock.unlock()` posts `identity/unlocked` and
  DM / channel services load then, keeping messages received meanwhile.
- Migration: plaintext `/fs/dm_history.json` from older firmware is
  loaded, saved sealed, read back, and deleted only when the message
  count matches.
- Settings > Storage (`screens/settings/storage.lua`,
  `services/storage_usage`): coroutine walk of `/fs` and `/sd` with a
  `defer()` every 8 entries, cached until Rescan.
- Host tests: `sh tools/tests/history/run.sh` (HKDF RFC 5869 vectors,
  seal round trip, tamper / wrong key / wrong store name, merge rules).

### Direct messages (TXT_MSG)
- ECDH shared secret (X25519); first 16 bytes = AES key, full 32 = HMAC
  key.
- OTA payload: `[dest_hash:1][src_hash:1][MAC:2][ciphertext:N]`.
- MAC: HMAC-SHA256 truncated to 2 bytes, keyed with full 32-byte shared
  secret.
- Ciphertext: AES-128-ECB, zero-padded to 16-byte boundary.
- Inner plaintext: `[timestamp:4 LE][flags:1][text:N]`. Pure parsing is
  in `lua/services/dm_wire.lua` (host test `tools/tests/dm_wire.lua`).
  `flags >> 2` is the txt_type: 0 PLAIN (shown, ACKed), 1 CLI_DATA (not
  shown, no ACK), 2 SIGNED_PLAIN (4-byte signer prefix, text at offset 9,
  ACK keyed with OUR pubkey), others ignored. Text ends at the first NUL;
  stock retries with attempt >= 4 append `\0<attempt>`.
- ACK hash = SHA-256(header + text up to NUL + key pubkey)[0..4]. ACK
  payloads are accepted at >= 4 bytes (stock v1.19 sends 6: hash,
  extended attempt, random) and MULTIPART (0x0A) payloads of type ACK
  (`[remaining:4|type:4][ack]`) are matched too.
- ACK wait per attempt follows upstream companion_radio: flood
  500 + 16 x airtime, direct 500 + (6 x airtime + 250) x (hops + 1),
  clamped to 3..60 s; airtime from `ez.radio.get_config()`. A burst
  adds the wait for our own queued TXT_MSGs (estimated airtime + 250 ms
  each) and, per earlier unacknowledged message to the same peer, one
  reply slot (airtime of 40 bytes + 600 ms): `dm_wire.burst_timeout_ms`. The retry
  sweep is a 1 s one-shot timer armed only while sends are in flight.
- Receiver filters by `dest_hash`, then tries contacts/nodes matching
  `src_hash`.
- Undecryptable TXT_MSGs (no candidate sender) are stashed in
  `services/dm_pending`: 32 total, 8 per `src_hash`, 48 h TTL. They are
  retried only on a contact add or a signature-verified ADVERT, each
  (entry, pubkey) pair at most once, and promoted only if the MAC
  verifies and the plaintext is txt_type 0 with clean UTF-8 text.
- Return paths (`return_paths`, in memory, 24 h TTL) come from
  PATH_RETURN and store `learned_at_ms` plus the GPS position at the time
  (`lat`/`lon`, nil without a fix). Moving mode (`services/motion`, pref
  `move_mode` = auto|on|off, bus `motion/changed {moving}`, status tag
  `MV`) samples the GPS every 10 s only while it is already on: moving
  when speed > 1.5 m/s for 60 s or > 300 m from the fix 2 min ago,
  stationary after 3 min below both (or without a fix). While moving,
  `util/motion_policy.route()` allows a cached path only if learned
  <= 10 min ago and <= 500 m from the current fix; otherwise every send
  floods with the contact's scope. Applies to TXT_MSG, ACKs and
  `dm.get_return_path_bytes()` (so `mesh_req`: custom packets, home node,
  signal tester); pass `raw = true` for display (BLE companion).
  Stationary behaviour is unchanged. Host test:
  `tools/tests/motion_policy.lua`.
- Replay guard (`lua/services/dm_replay.lua`, issue #188): message id =
  4 bytes of SHA-256 over `timestamp || (flags >> 2) || text up to NUL`
  (attempt bits and the extended attempt byte are excluded, so stock
  MeshCore retries match). Per peer: a `floor` timestamp plus a ring of
  the 8 most recent `(ts, id)`. In ring -> `dup` (ACK, not shown);
  `ts <= floor` -> `stale` (dropped, no ACK); otherwise `new`. Ring
  overflow evicts the lowest ts and raises `floor` to it. If the peer's
  newest ADVERT timestamp is below `floor` and the message is within 1 h
  of it, the peer's clock went back: `floor` is rebased.
- Persisted to `/fs/dm_replay.txt` 2 s after an accepted message
  (`replay.check(..., true)` records, a timer calls `replay.flush()`), so
  the write no longer sits between receiving a DM and ACKing it. One line
  per peer, newest first, max 64 peers:
  `<pubkey prefix:16 hex> <floor:8 hex> [<ts:8 hex><id:8 hex> ...]`.

### ezOS REQ transport (MeshCore REQ / RESPONSE)
- Peer-to-peer ezOS data rides MeshCore `REQ` (0x00) / `RESPONSE`
  (0x01) datagrams, same envelope and crypto as a DM. Stock repeaters
  relay them (FLOOD and DIRECT); stock companions only answer request
  types they know (upstream 0x00..0x09: login, status, keep-alive,
  telemetry, avg/min/max, ACL, neighbours, owner info, (un)subscribe)
  and display nothing, so ezOS uses request types 0xE0..0xEF.
- Codec: `src/mesh/datagram.{h,cpp}` (pure, fuzzed by
  `tools/fuzz/fuzz_datagram.cpp`), Lua `ez.mesh.req_pack/req_unpack/
  resp_pack/resp_unpack/caps_pack/caps_unpack`, constants
  `ez.mesh.EZ_REQ` / `ez.mesh.EZ_FEAT`. REQ plaintext
  `[tag:4 LE][type:1][len:1][data <= 170]`, RESPONSE
  `[tag:4 LE][len:1][data <= 171]`; the tag sits where upstream puts the
  request timestamp and is reflected in the answer.
- Types: `0xE0` CUSTOM (custom_packets `[flags:1][subtype:4][data]`,
  flag 0x01 = wants a RESPONSE ack), `0xE1` CAPS, `0xE2` ADMIN
  (home-node admin frame), `0xE3` META (hidden DM carrier text:
  reactions, read receipts, live location).
- `services/mesh_req`: `register(type, fn)` (fn returns a reply string
  or nil), `request(pub, type, data, {on_response, on_timeout,
  timeout_ms, zero_hop})` (coroutine). Replies follow upstream: a FLOOD
  request is answered with a PATH return carrying the RESPONSE as its
  extra (so the sender learns a route; `direct_messages` hands PATH
  extras of type 0x01 to `mesh_req.on_path_response`), a DIRECT one with
  a RESPONSE. `zero_hop` = DIRECT with an empty path, which no repeater
  forwards. MAC verify before any handler; (peer, tag) dedupe in RAM
  only, so handlers that change persistent state need their own replay
  protection.
- Multi-part replies (`opts.multipart`): optional trailers after `len`,
  read as padding by older parsers. REQ `[ext:1][mask:2 LE if ext&2]`
  (ext 1 = requester reassembles, 2 = re-request of the masked parts);
  RESPONSE `[0x01][idx:1][total:1]`, at most 16 parts of 168 bytes,
  sent only to requesters that set ext 1 (then always, even one part).
  The requester asks again for missing parts after 4 s (new tag, same
  data, mask), twice at most. Responders: the T-Deck caches multi-part
  replies 60 s by (peer, type, data); the home node resends its cached
  sealed admin reply. Codec: `datagram::buildEzReqExt / parseReqExt /
  buildEzRespPart / parseRespPart`; Lua `mesh_req._req_plain /
  _part_plain / _parse_resp`.

### Dual request transport (`services/dual_req`)

LAN-first request/response with mesh fallback, for any ezOS peer pair.
`dual_req.register(name, { port, mesh_type, lan_key(data, ip) -> key,
on_datagram(data, ip) })` once; `dual_req.request(name, { id, ip,
alt_ip, mesh = pub_hex }, payload, { key, on_reply(data, via, ip),
on_fail(reason), lan_timeout_ms, mesh_timeout_ms, lan_tries, multipart,
no_lan, no_mesh })`. With WiFi up and a LAN address (target.ip or
`set_lan_address(id, ip)`), the payload goes over UDP and waits
`LAN_TIMEOUT_MS` (1.5 s); then the **same bytes** go over
`mesh_req` (multi-part on). The socket keeps listening; the first answer
wins (`on_reply` may return false to reject data that does not
authenticate), the other path is cancelled / dropped. A LAN miss
answered over the mesh makes that target skip the LAN for
`MESH_STICKY_MS` (5 min); a WiFi reconnect clears the memory.
`predict(target)` / `last_path(id)` for UI hints. Peers must answer a
repeated payload without running it twice (the home node's admin
`ReplyCache`). The poll timer runs every 100 ms while a request waits or
something was sent in the last 5 s, and once a second (on the aligned
timer grid) while only the socket is open: the socket stays open after
the first request, and a 100 ms timer that never stopped kept the loop
at 12 passes a second with the panel off. Users: `services.home_node` (service `home_admin`,
port 5002, type 0xE2; callbacks get `via` as third argument,
`node.last_via`, `home_node.last_via`) and through it
`services.home_feeds` (`last_via`). Host tests: `tools/tests/dual_req.lua`,
`tools/tests/mesh_req_multipart.lua`.
- `services/peer_caps`: `probe(pub, cb)`, `get(pub)`, `supports(pub,
  "META"|"CUSTOM"|"ADMIN"|"HOME_NODE")` (nil = unknown), `ensure(pub)`.
  Answer: `[proto:1][features:4 LE][len:1][version]`. Silence after 25 s
  is cached as "not ezOS" for 24 h. Cache `/fs/peer_caps.txt` (64 peers).
  Bus `peer_caps/changed`.
- No backward compatibility: custom packets, META carriers and home-node
  admin frames are sent and accepted only as REQ. ezOS no longer sends or
  handles RAW_CUSTOM, and TXT_MSGs that look like reaction / receipt /
  live-location carriers are shown as ordinary text.

- ACK timing: the receive path queues the ACK before anything is written
  to flash, 200 ms after the message (`ACK_DELAY_MS`, upstream
  `TXT_ACK_DELAY`): the sender needs that long to get back into receive.
  HMAC and AES for DMs run in place (`ez.crypto.*`), not on the AsyncIO
  worker, which HTTP requests can occupy for seconds. Decrypt candidates come in two tiers (`candidates_for`):
  contacts and known conversations first, the node list
  (`ez.mesh.get_nodes()`, 50-150 ms for 128 nodes) only when none of those
  verifies. The retry sweep gives an expired wait one 250 ms grace period
  (`dm_wire.sweep_action`) so a loop that was blocked reads the ACK out of
  the radio before a retry goes out, and the history save is put off
  while a send still waits for its ACK.

### Radio
- `!RF` indicator = LoRa init failed. Check module wiring.
- `ez.radio.monitor()` carries totals since boot: `crc_errors`,
  `rx_errors`, `tx_dropped`, `tx_timeouts`, `irq_lag_max_ms`.
  `ez.radio.trace(clear)` returns the last 64 radio events (`rx`,
  `rx_crc`, `tx_start`, `tx_done`, `tx_defer`, ...) with `millis()`
  timestamps. Use it to tell a lost packet from a late one before
  blaming the link.

### LittleFS writes block the loop
- The loop task services the radio. Anything that blocks it (a file
  write, a filesystem walk) delays reading a received frame, and the
  SX1262 keeps only the last one.
- `LittleFS.usedBytes()` walks the whole filesystem: 0.8 s at 240 MHz and
  1.5 s at 80 MHz with 1.3 MB in use. Do not call it (or
  `ez.storage.get_flash_info()` / `get_free_space("/fs")`) from a timer
  or a receive path.
- The full-filesystem guard (`src/util/fs_reserve.h`, issue #604) used to
  measure on every write-mode open. It now measures once and counts a
  budget down (`src/util/fs_budget.h`: half the space above the reserve,
  charged per open and per byte written). C++ that writes to LittleFS
  after a checked open must call `fs_reserve::noteWrite(fs, bytes)`.
  `get_flash_info().reserve_checks` counts the measurements.
- MeshCore profile preamble follows upstream: 32 symbols at SF <= 8, 16
  above (`meshcorePreambleForSF()` in `hardware/radio_profile.h`),
  re-derived on every SF change. Meshtastic keeps 16.
- Meshtastic (guest mode, Tools -> Meshtastic): the radio is on one mesh
  at a time. `radio_params.set_profile("meshtastic")` (pref
  `radio_profile`, kept only if the radio accepted the switch) tunes to
  the frequency slot and modulation of prefs `mt_region` / `mt_preset` /
  primary channel of `mt_channels` (sync 0x2B, preamble 16) and puts the
  MeshCore frequency and modulation back on return. While active,
  MeshCore is silent: `MeshCore::canTransmit()` (from
  `radioProfileAllowsMeshTx()`) refuses `sendPacket`, `sendLocal`,
  repeats and `ez.mesh.queue_send` / `send_raw`, and
  `Radio::setProfile()` empties the TX queue. Received frames (up to 255
  bytes) are posted raw on `radio/raw_rx`.
  - Wire format: pure `src/mesh/meshtastic_wire.{h,cpp}` (presets,
    regions, djb2 frequency slot, 16-byte header, PSK expansion, channel
    hash, AES-CTR nonce, Data / User / Position / Routing protobuf,
    `openFrame` / `sealFrame`, 64-entry `Dedup`), checked against
    upstream firmware `eaaaa1b` / protobufs `7369328`. Bindings
    `ez.meshtastic.*` (`meshtastic_bindings.cpp`; node numbers and packet
    ids are 8-digit hex strings because `lua_Integer` is 32-bit;
    `send` only queues under the Meshtastic profile). AES-CTR is
    `ezcrypto::aesCtr` (ECB keystream, 16 or 32-byte keys).
  - `services/meshtastic`: subscribes `radio/raw_rx`; node list (64,
    named/keyed nodes saved to `/fs/mt_nodes.txt` as
    `id|short|long|key hex`) and RAM message ring (100), all peer
    strings through `util.chat_ascii`; `send_text(text, {channel, to})`.
    End-node policy: never rebroadcasts, no MQTT (`ok_to_mqtt` clear), no
    position, no periodic node info (one NODEINFO before the first text
    and every 3 h), ACKs only packets addressed to us with `want_ack`
    (on the primary channel for PKI packets, as upstream), answers node
    info requests at most every 5 min per peer.
  - PKI DMs (stock 2.5+ refuses channel-key text DMs, "Rejecting legacy
    DM"): our Curve25519 pair is generated on first use in C++ and kept
    in NVS `meshcore`/`mt_x25519` (wiped with the identity on factory
    reset; moved into the identity passphrase wrap `id_wrap` v2 when one
    is set, see Identity). The private key never reaches Lua; the
    wrap ceremony moves it through `IdWrapKeyHooks` in C++. `ez.meshtastic.user()` advertises the public key,
    `decode(frame, channels, peer_keys)` opens channel-0 DMs to one node,
    `encode{pki_key=}` seals them: key = SHA-256(X25519), AES-256-CCM,
    13-byte nonce `[id LE][extra nonce LE][from LE][0]`, body
    `ct || tag:8 || extra nonce:4` (`mt::sealPkiFrame` /
    `openPkiFrame`, `ezcrypto::aesCcm8`). Peer keys: first key wins, a
    differing later key only sets `key_mismatch`. A DM uses PKI when the
    peer key is known (our NODEINFO goes to the peer first, with
    `want_response`), else the channel key (ezOS peers, old firmware).
    Routing NAKs 34/35 re-arm that NODEINFO.
  - Not done: AEAD channels, rebroadcast / router roles, telemetry.
  - Tests: `sh tools/tests/meshtastic/run.sh` (profile gate, C++
    known-answer vectors with libcrypto, Python reference
    `tools/meshtastic/mt_wire.py`), `tools/tests/meshtastic_service.lua`,
    fuzz target `meshtastic`. `tools/meshtastic/sniff.py` decodes live
    traffic on the host through the remote tool. Audit:
    `docs/audits/meshtastic-2026-12.md`. Never test-transmit on the
    default channel (default key): it is shared with real users.
- Listen before talk (`Radio::processQueue`): a queued TX waits while
  `isReceivingPacket()` sees PREAMBLE_DETECTED / HEADER_VALID, retrying
  every 200 ms and sending anyway after 4 s, as upstream
  `Dispatcher::checkSend()`.
- Duty cycle (`src/mesh/airtime_budget.h`, upstream Dispatcher airtime
  budget): duty = 1 / (1 + factor), default factor 9 (10 %, ETSI limit
  of the 869.4-869.65 MHz sub-band; upstream's repeater default is 1).
  Budget = 1 h x duty, starts full, refills at duty ms per ms, charged
  with each send's measured airtime; a queued TX waits until it covers
  half a 255-byte packet. Applies to every TX on both boards. Home node
  UART `af [f]` (NVS `af`); the T-Deck uses the default.
- TX queue priority (`QueuedTxPacket::priority`, lowest first, FIFO
  within a priority): own packets and DIRECT forwards 0, LAN-link and raw
  repeats 1, FLOOD repeats their hop count, TRACE 5. Upstream's optional RSSI threshold and CAD
  (both off by default) are not ported.

### Node Store (persisted ADVERT cache)
- Storage path: native SD `/nodes.bin` (Lua `/sd/nodes.bin`) when mounted,
  otherwise NVS blob
  `nodes` in the existing `meshcore` namespace (factory reset wipes the
  blob alongside the identity keys).
- Header: `[magic:4 'EZNS' / 0x534E5A45][version:2 LE][count:2 LE]`.
  `kVersion = 1` -- bump in lockstep with any layout change so older
  firmware loading a newer blob fails fast.
- Per-node record: `[pathHash:1][role:1][flags:1][nameLen:1]
  [advertTimestamp:4 LE][lastSeenUnix:4 LE]
  [pubKey:32 if flags&0x01]
  [lat:f32 LE][lon:f32 LE if flags&0x02]
  [name:nameLen]`. Flags: bit 0 = `hasPublicKey`, bit 1 = `hasLocation`,
  bit 2 = `sigValid` (ignored by older firmware, so no version bump).
  Signed entries are kept ahead of unsigned ones when truncating.
- Caps: 128 entries on SD, 64 on NVS. On overflow at save time,
  oldest-by-`lastSeen` (local millis() observation time) entries are
  evicted from the *written* set (the in-memory vector is left
  untouched). Live insertion also caps RAM at 128, replacing the oldest
  record in full. Deliberately not `advertTimestamp` -- that field is
  peer-chosen and a node with a future-dated or wrap-around ADVERT
  would always survive truncation over genuinely-fresh observations.
- Aging: entries with a `lastSeenUnix` more than 7 days behind the
  current wall clock are dropped at load time. Skipped when the
  system clock is unset (year < 2020), so a cold boot before NTP/GPS
  sync doesn't wipe the list.
- Save policy (issue #376): `updateNode()` marks changes urgent or
  routine. Urgent = new node with a pubkey, pubkey change or rename,
  and only from a signed ADVERT; `MeshCore::update()` saves those on
  its next pass, at most once per 10 s (`kNodesUrgentGapMs`). Routine
  (advert timestamp, role, location, unsigned nodes) saves 10 min
  after the first unsaved change (`kNodesSaveDebounceMs`); that stamp
  is not re-armed, so a steady ADVERT stream still gets saved. No
  timer: a save waits for the next loop pass.
- Location: a newer signed ADVERT without a position clears the stored
  one (`nodetable::apply`), so a node that stops sharing its position
  drops off maps after its next ADVERT.
- What is NOT persisted: `lastRssi`, `lastSnr`, `hopCount` describe
  the last *packet*, not the node, and would be stale and misleading
  after a reboot. They are zeroed on restore and refilled by the next
  ADVERT.
- Native SD writes use `/nodes.bin.tmp`, then remove `/nodes.bin` and
  rename the temporary file into place. Power loss during the write keeps
  the previous cache; the remove/rename gap can lose it.
- If the root cache is absent, load the legacy native `/sd/nodes.bin`
  cache and rename it to `/nodes.bin` after validation. A failed rename
  leaves the legacy file available for another boot. The format is unchanged.
- Names are sanitized at the deserialise boundary to printable ASCII
  plus well-formed UTF-8 in the emoji blocks (`?` substituted for every
  other byte) so hand-edited blobs or older-firmware saves can't poison
  `draw_text` callers.
  Live ADVERT names still flow unsanitized through `updateNode()`;
  fixing that seam is out of scope.

### Power-cut loss windows (issue #376)

The hardware power switch cuts the battery with no warning. Menu
Power off (`services/power_off`) flushes everything first. On a cut:

| Store | Write policy | Loss window |
|-------|--------------|-------------|
| Node store | urgent changes next loop pass (>= 10 s apart), routine 10 min | 10 s new nodes / renames, 10 min timestamps / location |
| DM history + unread | one-shot 2 s timer (`SAVE_DELAY`) | 2 s |
| Channel history (opt-in) | one-shot 5 s timer per channel | 5 s |
| Contacts, `dm_replay`, `home_node`, prefs | written on change | none |
| GPS track | `append_file` opens/writes/closes per record | none; flag fixed by boot reaper |
| `log_persist` | 1 s drain | 1 s |
| `dm_pending` | RAM only by design | all |

Whole-file rewrites go through `lua/util/atomic_file.lua`:
`write(path, data)` writes `<path>.tmp` and renames it over `<path>`
(on FAT, which refuses to overwrite, it removes `<path>` first), and
`read(path)` falls back to a lone `<path>.tmp` left by a cut between
remove and rename. A cut mid-write therefore keeps the previous file
instead of truncating it. `write()` also refuses to rename a `.tmp`
whose `file_size` differs from the data. The storage bindings
(`write_file`, `append_file`, `write_at`, `copy_file`) flush, close,
then reopen and check the size (`write_at` also reads the patched bytes
back), so a full LittleFS or pulled card returns false instead of
leaving a silent empty file (issue #446). Users: `dm_replay`, `peer_caps`,
`spam_filter`, `history_store`, the packages registry and the GPS
navigation backup. Host test: `lua tools/tests/atomic_file.lua`.
Append-only files (`gps_track`, `log_persist`, `battery_log`,
`coverage_walk`) don't need it: a cut loses at most the record being
appended. NVS prefs and contacts are atomic per entry / per bank.

### Packages (`.ezpkg` v1, issue #206)

Optional apps ship as packages instead of being embedded. Phases 1
(runtime + SD sideload), 2 (store key, signed index on Pages) and 3
(on-device App Store) are in; console install (4) and peer sharing (5)
are later phases of #206.

- Files: `lua/util/ezpkg.lua` (archive reader + manifest validator,
  pure), `lua/services/packages.lua` (registry, installer, `pkg.*`
  require searcher, launcher), `lua/screens/settings/apps.lua`
  (Settings -> Apps), `tools/pkg/build_pkg.py` (host packer),
  `packages/<id>/manifest.json` (package sources), host test
  `tools/tests/packages.lua`.
- Archive: `["EZPKG1"][flags:1 =0][reserved:1][count:2 LE]`, then per
  entry `[name_len:1][name][method:1 0=stored 1=zlib][size:4 LE]
  [stored_len:4 LE][data]`. Entry 1 is `manifest.json` (stored);
  optional entry 2 `manifest.sig` (stored, 64-byte Ed25519 over the
  exact manifest bytes). Every other entry must be listed in the
  manifest `files` (path, size, sha256) and vice versa. Max 1 MiB per
  file (`ez.compression.inflate` cap), 256 entries, paths
  `[A-Za-z0-9_.-]` segments, max 4 deep, no `..`/hidden segments.
- Manifest: `id` (`[a-z0-9_]`, <= 12 chars so `pk_<id>` NVS keys fit
  15; `inbox` and `store` are reserved, they name service directories), `name` / `summary` (printable ASCII, rejected otherwise),
  `version` (semver), `api`, optional `min_firmware`, `category`
  (menu tab id; unknown -> Apps), `entry` (listed `.lua` returning a
  screen def), `icon` (pixel icon name, see `ICON_ALIAS`), `permissions`
  (informational only, no sandbox), `install_size`.
- Install: `packages.install_file(path, opts)` extracts into
  `<root>/.staging/<id>/`, checks every sha256, moves the current
  install to `<root>/.old/<id>/`, renames staging into place, saves
  the registry, then deletes `.old`. `init()` restores `.old` if a
  power cut hit mid-swap. Root is `/fs/pkg` unless `install_size` >
  512 KB (or `opts.location = "sd"`). The stored `manifest.json` /
  `manifest.sig` are kept byte for byte for later re-export.
- Registry: `/fs/pkg/index.json` (file, not NVS), written via
  `.tmp` + rename. Records failing a shape check on load are dropped. Bus `packages/changed` on install/uninstall.
- Trust: store key `kStoreSigningPubkey` (`src/store_pubkey.cpp`,
  Lua `ez.crypto.store_pubkey()`, fallback copy
  `M.STORE_PUBKEY_HEX` in `services/packages.lua`; a separate keypair
  from the OTA key). `manifest.sig` valid under it = signed; signed
  packages install without the sideload gate. Unsigned installs need pref
  `pkg_sideload = "1"` AND `opts.allow_unsigned`; a present-but-invalid
  signature is always refused; replacing a signed install with an
  unsigned one, or a downgrade, needs `opts.allow_replace`. A version
  revoked in any cached signed index (`packages.revoked()`, which
  re-verifies `/fs/pkg/store/<channel>.json` + `.sig`) is refused by
  `inspect_file` / `install_file`. Registry records keep
  `manifest_sha256`.
- Store index (`lua/util/store_index.lua`, pure; host tests
  `tools/tests/store_index.lua`, `tools/tests/pkg_store.py`):
  `https://ezme.sh/packages/<channel>/index.json` + `index.json.sig`
  (raw 64-byte Ed25519 over the exact bytes), channel `main` / `test`
  from pref `ota_channel`. `{format:1, channel, generated (ISO UTC),
  packages:[{id,name,summary,version,api,min_firmware?,category,url,
  size,sha256 (archive), manifest_sha256}], revoked:[{id, version |
  manifest_sha256, reason?}]}`. The device rejects a wrong `channel`
  and an index whose `generated` is older than the cached one.
  Archives are served as `<id>-<sha256[:12]>.ezpkg` so a CDN never pairs
  a new index with an old file. Withdraw a version by adding it to
  `packages/revoked.json`.
- Store client `services/package_store` (`fetch_index`, `rows`,
  `download` in 48 KB `Range` chunks to `/fs/pkg/incoming/<id>.ezpkg`
  (a 200 full body is accepted), sha256 check, `install` with
  `install_file(path, {source="store", manifest_sha256,
  require_signed=true})` under wakelock `pkg_store`). Screen
  `screens/apps/store.lua` (Menu -> Apps -> Get more apps, Settings ->
  Apps, the moved-game pages); claims WiFi (`wifi_power` tag
  `pkg_store`) and pauses BLE while open.
- Dev testing: builds with `-DEZ_STORE_DEV=1` (e.g.
  `PLATFORMIO_BUILD_FLAGS=-DEZ_STORE_DEV=1 pio run`) return true as the
  second value of `ez.crypto.store_pubkey()`; only then prefs
  `pkg_dev_key` (64 hex) and `pkg_dev_url` (base URL, e.g.
  `http://<host>:8765/packages`) replace the key and index base. Sign a
  local index with a throwaway key via `tools/pkg/store.py publish`.
  Release builds ignore both prefs.
- CI: the `build` jobs of `main-artifacts.yml` / `test-artifacts.yml`
  (no secrets) build unsigned `<id>.ezpkg`. The `publish` jobs run
  `tools/pkg/store.py publish` with `STORE_SIGNING_PRIVKEY` (signs each
  manifest, writes the index + sig, replaces the `<id>.ezpkg` sideload
  assets with the signed copies and rewrites the OTA manifest's
  `packages` digests before it is signed), then
  `tools/pkg/verify_store.py`, and attach `store-index.json(.sig)` and
  `<id>-<hash>.ezpkg` to `rolling-<channel>`. `docs.yml` (no secrets;
  also runs after either artifacts workflow, deploys from main) downloads
  both channels' store assets, verifies them against the key in
  `src/store_pubkey.cpp` and stages them in `docs/packages/<channel>/`
  (git-ignored). A channel that is missing or fails verification is
  skipped with an error annotation, so the test channel can not block a
  docs deploy; Pages is the only host, the releases are the hand-off.
- Store key rotation (same shape as the OTA key): (a) new keypair with
  `tools/ota/gen_signing_key.py`, (b) `kStoreSigningPubkey` in
  `src/store_pubkey.cpp`, (c) `M.STORE_PUBKEY_HEX` in
  `services/packages.lua`, (d) `STORE_PUBKEY_HEX` in
  `console/src/flash/manifest.ts`, (e) ship that firmware, (f) rotate the
  `STORE_SIGNING_PRIVKEY` secret (`tools/tests/pkg_store.py` checks that
  b-d agree). Devices on the old key see the new index as "signature
  does not match" until updated, and installed packages signed with the
  old key then read as invalid on reinstall, so rotate only for a
  compromise.
- API: `packages.PKG_API = 1`. Bump it when an `ez.*` / `ezui.*` /
  `engine.*` surface packages may use is removed or changes
  incompatibly. Install refuses `api > PKG_API`; launch marks
  `api < PKG_API - SUPPORT_WINDOW` as "needs update".
- Integrity at load: the registry record keeps each file's sha256
  (`files`), and the `pkg.*` searcher re-hashes every file it loads
  against it, so an SD install edited after install is refused.
- Loading: `require("pkg.<id>")` loads the manifest entry,
  `require("pkg.<id>.a.b")` loads `<install dir>/a/b.lua` (source,
  mode `"t"`). Menu entries use `mod = "pkg:<id>"` and go through
  `packages.launch(id)`, which reports errors instead of crashing.
- Games moved out of firmware (issue #389): Wasteland
  (`packages/wasteland/`) and Starshot (`packages/shooter/`) live only
  as packages; their sources are `packages/<id>/main.lua` and the
  embedder no longer sees them. Highscores are NVS prefs
  (`hs_wasteland`, `hs_starshot`) via `engine.highscores`, so they
  survive the move. The Games tab keeps a stub row per game
  (`moved_pkg = "<id>"` in `screens/menu.lua`) that is hidden once the
  package is installed and otherwise opens
  `screens.settings.apps.show_moved(id, name)`: install instructions,
  plus a one-press Install when `/sd/pkg/inbox/<id>*.ezpkg` exists.
  The main/test artifact workflows build every `packages/*/` into
  `<id>.ezpkg` and attach it to the rolling release.

### GPS power on demand (issue #327)

The T-Deck Plus has no GPS power-enable GPIO, so the receiver is switched
over its UART: `ez.gps.set_power(false)` sends UBX-RXM-PMREQ (indefinite
software backup, wake on UART RX), `set_power(true)` writes 16 x 0xFF and
waits 100 ms. In backup the M10 keeps its battery-backed RAM (ephemeris,
last position, BBR config) while the board is powered, so a power-up is a
hot start; RAM-layer config is lost, so the service re-sends
CFG-ANA-USE_ANA 600 ms after each wake. Any UBX command wakes the receiver,
so only talk to it while holding it. `ez.gps.get_power()` ->
`{on, since_ms, last_byte_ms}`; `time_to_first_fix()` restarts at each
power-up. The L76K variant ignores PMREQ and stays on.

- Pure state machine `lua/util/gps_demand.lua` (host test
  `tools/tests/gps_demand.lua`, CI pr-build): tag-keyed holds with kind
  `user` / `background` / `sos` and optional expiry, mode
  `demand` / `always` / `off`, tier grace 30 s / 10 s / 0 (normal / frugal
  / survival). SOS overrides mode, master switch and tier; survival
  ignores background holds and demotes `always`; `off` powers down without
  grace. Comparisons are wrap-safe differences.
- `services/gps`: `acquire(tag, opts)`, `release(tag)`,
  `request_fix(tag, ms)` (timed user hold, default 120 s), `holding(tag)`,
  `is_powered()`, `power_state()` (`off` / `searching` / `fix`),
  `demand_info()`, `get_mode()` / `set_mode()`. Ticks only on
  acquire/release, `power/mode_changed` and, while a grace period or
  timed hold runs, a 1 s one-shot timer. Bus `gps/power` `{on}`.
  `get_location()` marks a fix older than the current power-up (or any
  fix while off) `valid = false, stale = true`.
- Prefs: `gps_enabled` stays the master switch (Off); `gps_mode`
  (`demand` default / `always`) applies while it is on. Settings > GPS
  shows "On demand (recommended) / Always on / Off".
- Holders: Map, Navigation and GPS settings screens (enter/exit),
  `gps_track` (`track`), `live_location` (`live`), `coverage_walk`
  (`walk`), `sos` (`sos`, kind sos), clock sync (`clock`, background,
  timed), boot database restore (`dbrestore`, 20 s), chat / event
  "Share my location" (`share`, `request_fix`). Advert location is the
  manually set broadcast home, not GPS, so it needs no duty cycle.
- Before an on-demand power-down after >= 5 min of fix, the DBD backup is
  saved first if the last save is older than 10 min.
- Status bar: `screen.status.gps_state` -> "GPS" in AMBER (searching) or
  ACCENT (fix), hidden while off. Light sleep is allowed whenever the
  receiver is off (`gps.is_powered()`), not only with GPS disabled.
- Not done: u-blox power save mode (UBX-CFG-PM PSMOO/PSMCT). Backup plus
  a hot start covers the long-interval consumers (live location every
  5-15 min) with less config state to restore after each wake.

### GPS track recordings (`.eztrack` v1)

The GPS recorder (`lua/services/gps_track.lua`) writes one
`.eztrack` file per session under `/sd/tracks/`. Header is
13 bytes + variable-length label; payload is a stream of 13-byte
fixed records. All multi-byte integers are little-endian.

- Path: `/sd/tracks/<start_unix>-<ascii_slug>.eztrack`. The slug
  comes from the user-supplied label, sanitized to `[A-Za-z0-9_-]`
  and capped at 24 chars.
- Header: `[magic:6 "EZTRK1"][flags:1][reserved:1][start_unix:4 LE]
  [label_len:1][label:label_len]`. `flags` is currently a single
  bit: `FLAG_CLOSED = 0x01`, flipped from 0 to 1 by `stop()` /
  `finalise_on_disk()` once the session ends. Files with the bit
  still clear are surfaced as `(in progress)` in the viewer.
- Record: `[ts_delta_u16 LE][lat_e6 i32 LE][lon_e6 i32 LE]
  [alt_m i16 LE][hdop_t u8]` = 13 bytes each. `ts_delta` is seconds
  since the header's `start_unix`, clamped to `[0, 0xFFFF]` (~18 h
  per session; longer recordings would saturate but no overflow).
  `lat_e6` / `lon_e6` are decimal degrees * 1e6, same encoding the
  MeshCore ADVERT uses. `hdop_t` is HDOP * 10, clamped to
  `[0, 255]`.
- In-memory ring: `state.points` keeps the last 1024 points for the
  live overlay only. The on-disk file is the source of truth across
  reboots and is always appended to, never rewritten.
- Stop result: `stop()` returns `(info, error)` with the capped preview
  in `info.points`, a separate `saved_points` count of confirmed writes,
  and `write_error`, `finalise_error`, and `closed` fields. On the first
  append failure, disk appends cease to preserve record alignment; the
  live preview continues. Map reports partial recordings and failed
  finalisation instead of claiming success. No file-format change.
- Sampling: gated by user-tunable `trk_interval` (min seconds
  between records) and `trk_distance` (min meters from the previous
  point); defaults 5 s / 5 m. Set via the GPS settings panel.
- Sentinel close: `stop()` patches the flags byte at offset 6 to
  `FLAG_CLOSED` via the `ez.storage.write_at` binding, which seeks
  + writes without reading the file, so the close path is not
  bound by `read_file`'s 1 MB cap. A read-rewrite fallback is kept
  for firmware predating the binding. Reaper on boot retries
  failed closes either way.
- ASCII boundary: header label is sanitized at read time (`?` for
  any byte outside `0x20..0x7E`), same policy as the Node Store.

`MAGIC` / `FLAG_CLOSED` / the in-memory cap are defined at the top
of `lua/services/gps_track.lua`. Bump the magic suffix (e.g.
`EZTRK2`) in lockstep with any wire-format change so older firmware
loading a newer file fails fast on the magic check.

### Coverage logs (`/sd/coverage/*.csv`)

Written by `lua/services/coverage_log.lua` for the Signal test screen
(Log coverage) and the Coverage walk; drawn by the Map (Alt+M ->
"Coverage log...", live dots from `coverage_log.live_points()`). Host
test: `tools/tests/coverage_log.lua`.

- Path: `/sd/coverage/<start_unix>-<slug>.csv`, slug = target name
  reduced to `[A-Za-z0-9_-]`, max 24 chars; `boot<millis>-<slug>.csv`
  when the clock is unset.
- ASCII, append-only, `\n` line ends, one header row:
  `time,target,target_name,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,path,up_rssi,up_snr,up_hops,up_path,rtt_ms`.
- `time` unix s at send (0 = clock unset); `target` first 8 hex of the
  pubkey; `target_name` printable ASCII, commas replaced; `mode`
  `direct|dm|flood`; `ok` 1 reply / 0 lost (timeout 10 s direct, 45 s
  dm, 60 s flood); `lat,lon` degrees (`%.6f`); `fix_age` ms; `rssi,snr,
  hops,path` how the reply arrived; `up_*` how the target heard the
  probe (empty when not reported); `rtt_ms`. Paths are hop hashes as
  upper-case hex per hop joined with `.` (`util/hop_path.lua`). Empty
  field = unknown.
- Rows are written when a probe resolves, so they are not strictly in
  send order. The signal test logs every probe (empty `lat,lon` without
  a fix at most 10 s old); the walk logs every probe after its first fix.
- Readers map columns by header name; the first walk header
  (`time,mode,ok,lat,lon,fix_age,sats,rssi,snr,hops,up_rssi,up_snr,up_hops,rtt_ms`,
  files named `<YYYYmmdd-HHMMSS>.csv`) still loads. Add columns at the
  end and keep names stable.

## Home node (Heltec V3, issue #185)

`pio run -e heltec_v3_home` builds a headless repeater for the Heltec
WiFi LoRa 32 V3 from `src/home/main_home.cpp` plus `src/mesh/`,
`src/hardware/radio.cpp` and `src/util/ez_crypto.cpp` (selected by
`build_src_filter`; the T-Deck env excludes `src/home/`). No Lua, ezui
or T-Deck drivers. Build-flag seams: `EZ_BOARD_HELTEC_V3` (LoRa pins +
1.8 V TCXO in `config.h`), `EZ_NO_LUA` (drops the `radio/raw_rx` bus
post in `meshcore.cpp`), `EZ_NO_SD` (node store uses NVS only).
`MeshCore::setRepeaterMode(true)` enables a 128-entry seen-table
(SHA-256 of payload type + payload; TRACE and DIRECT packets also mix in
the hop count, so each hop of a DIRECT route is a separate entry), DIRECT
relaying and the repeater role (0x02) in ADVERTs; it is off on the
T-Deck unless its charging repeater is active.

Forwarding policy (`src/mesh/relay_policy.h`, pure, host test
`sh tools/tests/mesh_relay/run.sh` in pr-build), ported from upstream
simple_repeater (file:line references in the header): FLOOD repeats wait
a random 0..5 x airtime x `txDelayFactor` (0.5), DIRECT forwards 0..5 x
airtime x `directTxDelayFactor` (0.3), airtime from
`Radio::getEstAirtimeFor()`, RNG `esp_random()`. A FLOOD is not repeated
past the hop limits (all 64, unscoped / transport code 0 64, ADVERT 8)
or when loop detection (default minimal: our hash already 4x / 2x / 1x
in a 1 / 2 / 3-byte path) fires; in repeater mode the older "our hash is
in the path" drop is skipped. DIRECT: only the named next hop forwards,
once (`_fwdSeen`, upstream key); ACKs are re-sent as plain DIRECT ACKs, a
multipart ACK is unwrapped and delayed (remaining+1) x 300 ms, other
multiparts are dropped. TRACE: the route sits in the payload
(`[tag:4][auth:4][flags:1][hashes]`, hash size 1 << (flags & 3)); the
relay named at offset hops << size appends SNR x 4 to the path and
forwards; a TRACE at its end is handled locally. Home-node UART:
`txdelay`, `dtxdelay`, `floodmax <all> <unscoped> <advert>`,
`loopdetect off|minimal|moderate|strict`, `af [f]` (duty cycle, see
Radio) (NVS `txdelay`, `dtxdelay`, `floodmax`, `loopdet`, `af`);
`status` prints the `relay` line with the remaining airtime budget. The SSD1306 OLED (U8g2) shows name, last RSSI/SNR, rx/tx,
node count and uptime. Serial is the CP2102 UART at 115200.
The CP2102's DTR/RTS drive EN/IO0, so a plain `serial.Serial(port)`
reboots the node. Talk to it with `tools/home/home_uart.py <port> <cmd>`
(or its `open_no_reset()`): it opens with DTR asserted and RTS released,
then releases DTR, which never passes through the RTS-only state that
pulls EN low. Setting `dtr=False, rts=False` before `open()` does not
help: Linux asserts both on open and pyserial clears DTR first, which is
exactly that state. The tool redacts SSID/token/secret values.

Relay spam filter (`src/mesh/spam_filter.{h,cpp}`, pure, host test
`sh tools/tests/spam_filter/run.sh` in pr-build): `MeshCore::spamAllows()`
asks `spam::instance()` before every FLOOD repeat (after hop limits and
loop detection) and every DIRECT forward, on both boards. It never sees
our own packets and never stops local handling, so traffic to us is
unaffected. Rules, first match drops: malformed (payload shorter than
its type's header, default on), list, ADVERT rate (token bucket per
pubkey, default 4 then 1 per 600 s), source rate (per `src_hash`, else
first path hop; default off). Modes: off (default) / block / allow.
Block: ADVERT pubkey (exact, or prefix for a 1-3 byte entry), `src_hash`
of REQ/RESPONSE/TXT_MSG/PATH, or a FLOOD's first path hop. Allow: ADVERT
pubkey, `src_hash` or `dest_hash`, ANON_REQ dest / pubkey; GRP_TXT and
GRP_DATA follow `chan` (all default / none / first_hop: path[0] allowed);
ACK, TRACE, CONTROL, MULTIPART always pass. The trusted set (256-bit
bitmap of first pubkey bytes) is always allowed and never blocked by a
1-byte hash; a full-pubkey block still drops that key's ADVERTs. Home
node: owner, admins and the mailbox contact bitmap, rebuilt every 10 s
(`src/home/spam_admin.cpp`). T-Deck: contacts minus blocked ones
(`services/spam_filter`, on `contacts/changed`). 32 list entries,
`hours` expiry in unix seconds (needs a set clock; with the clock lost
entries stay in force). Persisted blob `["SF" 1|2][mode][chan][flags]
[advBurst][advRefillS:2][srcBurst][srcPerMin][n]` + n x
`[keyLen|0x80 allow][expires:4][key]`: home node NVS `ezhome`/`spam`,
T-Deck `/fs/spam.bin`. Home UART + admin (changes owner-only): `spam
[status|list|mode|chan|advert|src|malformed|reset]`, `block|allow <hex>
[hours]`, `unblock|disallow <hex>`. Lua `ez.mesh.spam_*`
(`spam_bindings.cpp`, binding harness `tests/spam.lua`). T-Deck UI:
Settings > Radio > Spam filter (`screens/settings/spam_settings`),
Contacts Enter -> Relay filter, Alt+M on a contact / heard node.
Channel rules (`spam::RuleList`, any mode incl. off): sender-name rules
(`Name` exact, `Prefix#` = prefix + 1+ digits; trimmed, ASCII case
folded; 32 x 24 chars) and text rules (substring of the folded body:
ASCII lowercase, UTF-8 Latin-1 letters -> base letter, other non-ASCII
dropped; `*` any run, max 2; `"word"` whole word; 32 x 32 chars). The
filter decrypts GRP_TXT with keys from `setChanKeys()` (home: companion
ch0..ch7 via `syncSpamKeys()`; T-Deck: joined channels via
`ez.mesh.spam_set_chan_keys`, on `channel/list_changed`) through an
injected decryptor (MeshCore ctor) and drops matches as `Verdict::Name`.
Home node also skips matches in `companion::onGroupText` (no app queue,
no hub log, `hidden=` in `spam` status) and in the LAN link's RF->peer
forward. T-Deck: `services.channels` calls `spam_filter.check_channel()`
and drops (or, with pref `spam_show_blk`, stores with `blocked = true`,
no unread/notification); bubble menu Block sender / Block messages
containing. Blob ver 2 (written only when rules exist) appends
`[nNames]{[len][rule]}[nTexts]{[len][rule]}`. Commands `spam name|text
list|add|del <rule>`. Lua `ez.mesh.spam_rules/spam_rule_add/
spam_rule_remove/spam_chan_match`. The hub mirrors the same semantics
(`spam_names` / `spam_text` in homehub.ini, plus UI rules).
Not done: repeat-text detection (new timestamps give new ciphertext).

Battery (`src/home/battery.{h,cpp}`, pure logic in `battery_proto.h`,
host test `tools/tests/home_battery/`): VBAT on GPIO1 through the
390k/100k divider (x4.9), switched by GPIO37 only during a reading (once
a minute, 16 calibrated `analogReadMilliVolts` samples at 2.5 dB). The
active ADC_CTRL level differs per board revision: auto mode takes the
opposite of the pin's pull level, keeps it if the reading is within
2.8-4.5 V, else tries the other level; `batt ctrl high|low|auto` (NVS
`batt_ctrl`) overrides. Percent uses a LiPo curve; charge state
(charging / discharging / full / unknown) comes from the voltage slope,
there is no VBUS pin. Reported as `batt=<mV>mV bpct=<n> bchg=<state>` in
`status`, by the `batt` command (UART and admin, any admin), in
GET_BATT_AND_STORAGE, on the OLED bottom line and in stats events
(`batt_mv`, `batt_pct`, `batt_chg`). The hub stores them in `home_stats`
(schema 6) and warns at `batt_low_pct`.

Gateway (phase 2): the UART takes line commands (`wifi <ssid> <pass>`,
`wifi clear`, `name <name>`, `status`, `help`; `src/home/home_config.cpp`).
WiFi credentials live in NVS namespace `ezhome` and are never echoed.
Once WiFi is up the node syncs NTP and, when enabled (`companion on`,
NVS `companion`, default off: the protocol is unauthenticated), serves
the upstream MeshCore companion protocol on TCP 5000 to private LAN
addresses (`src/home/companion.cpp`, `meshcli -t <ip>`); once the clock
is valid a client's SET_DEVICE_TIME may move it by at most 5 minutes.
The file header lists the supported command subset. Frame codes
and encoders come from `src/mesh/companion_proto.h`, shared with the
T-Deck BLE companion. Contacts are
the heard nodes with a public key; channels (`ch0`..`ch7`, ch0 = Public)
persist in NVS. Locally built packets go out via `MeshCore::sendLocal()`,
which, unlike `sendPacket()`, leaves the path as given (upstream
originator behaviour). A `status rx= tx= nodes= rssi= snr= up= link= fw=`
line is printed every 10 s; it carries `cpu=<MHz> busy=<core0>/<core1>%
sleep=on|off wifips=min|max [slept=<n>%]` (`homepower::statusFragment()`,
idle-task run time over the last 10 s window).

Power (issue #312, `src/home/power.{h,cpp}`, namespace `homepower`): the
CPU runs at a fixed 80 MHz through `esp_pm_configure()` (max = min = 80;
max 160 only while `homeota` downloads, `setBoost()`). Don't call
`setCpuFrequencyMhz()`: it bypasses esp_pm. `loop()` ends each pass in
`homepower::wait(mesh->hasPendingWork())`, a task-notification wait of
10 ms; `Radio::setIrqHook()` (called from the DIO1 ISR) and UART RX
(`Serial.onReceive`) end it early.
Automatic light sleep is opt-in: `power sleep on|off` (UART and admin,
owner; NVS `ezhome` key `pm_sleep`, default off). The module holds a
`NO_LIGHT_SLEEP` pm lock at all times except inside its wait, and only
when sleep is on and nothing is pending: no mesh work or TX in flight,
no OTA check / download, no keep-alive burst
(`keepalive::holdingAwake()`), PRG up, no UART input in the last 30 s,
past the first minute after boot, and WiFi either unconfigured or
connected (a node that lost its AP stays awake until it is back). The idle wait is then 100 ms instead of 10 ms. Wake pins are armed
per wait with `gpio_wakeup_enable()` (level-triggered): DIO1 high, PRG
low, UART RX (GPIO44) low. That call turns the pin's interrupt type into
the level, so the DIO1 and PRG handlers switch their own interrupt off
on the first hit (`wakeFromIsr()`, `onPrgIrq()`) and the wait restores
the edge type and calls `Radio::recheckIrqPin()`; a packet therefore
ends the wait at once whether the chip sleeps or not. WiFi stays
associated (modem sleep wakes the chip for beacons). The UART clock
stops while asleep: the RX line wakes the chip but the first bytes of
that line are lost. A wake by the RX line alone holds the node awake for
0.5 s; bytes that then arrive start the 30 s hold (so a glitch on an
undriven RX line costs little; `power stats` counts both as
`uart=wakes:n,rx:n`); `Serial.flush()` runs before
each sleep. An RX line that stays low for 2 s (unpowered CP2102) is
dropped from the wake pins. `power wifips min|max` (NVS `wifi_ps`,
default min) selects WiFi modem sleep; max wakes every 3rd beacon and
can miss broadcasts. `homepower::applyWifiPs()` is the one place that
sets the mode: after a WiFi join and when a keep-alive burst ends.
`power stats` reports the measured duty cycles (busy % per core, slept
%, loop passes and light sleeps per second, wake causes, and counters of
what blocked sleep); LAN API `GET /status` has `"sleep"` and `"slept"`.
Planned WiFi-off: `power wifi on|off|auto <pct>|night <HH-HH>` (owner;
NVS `wifi_pol` = `on` | `off` | `auto:30` | `night:01-07`, default on;
parsing and the decision in `wifi_policy_proto.h`, host test
`tools/tests/home_wifipol`). `auto` switches WiFi off while the battery
is below pct and on again at pct + 5 (on without a reading); `night` in
that window of local time, read in the POSIX TZ of `power tz` (NVS `tz`,
default CET/CEST; `pollWifi()` uses `configTzTime()` so NTP setup keeps
it) and only once the clock is set. `wifiPolicyTick()` in `power.cpp`
evaluates every 5 s, never in the first 3 minutes after boot (a restart
always opens a LAN window, NTP syncs, an OTA image gets confirmed) and
at most one change per 60 s. Going off: `lanlog::logWifi()` queues a
`{"type":"wifi","state":"off","reason":"manual|auto|night","max_s":n}`
event (`EventType::kWifi`; `max_s` = rest of the night window, 0 = no
end known), the node waits 2-10 s for the push, then
`homecfg::setWifiHold(reason)` disconnects, sets `WIFI_OFF` and stops
the rejoin timer; `setWifiHold(nullptr)` joins again and a
`state":"on"` event follows. `wifi=off(auto)` shows in `status` and on
the OLED. Code that waits for WiFi must accept `homecfg::wifiHeld()`
(the OTA confirm check and the light-sleep gate do). While off, the
mesh side is unchanged (admin over RAW_CUSTOM, `mesh_link` takes over
mailbox sync after 5 quiet LAN minutes), LAN services pause, and log
events wait in lan_log's 32-entry ring (about 2.5 h of 5-minute stats;
older ones are dropped). The hub stores the last wifi event per node
(`kv:wifi:<node>`), shows "WiFi off (reason)" instead of offline and
holds the offline alert until `max_s` (24 h when 0) + 30 min has passed
(`planned_silence()` in `homehub.py`).
Currents are datasheet estimates, nothing on the node meters them (the
battery reading is the LiPo pin, which floats near 4.05 V without a
cell): ~20-25 mA for the idle CPU at 80 MHz, which light sleep removes
for the slept share, ~5 mA for the SX1262 in boosted RX, a few mA for
WiFi beacons. With sleep on the node draws far less than a powerbank's
cut-off, so pair it with `power keepalive <period_s> <burst_ms>`.
The OLED turns off (`setPowerSave`) after `oled_to` seconds without
activity (NVS string, UART `oled <secs>`, default 60, 0 = always on).
UART commands and the PRG button count as activity (PRG also opens the
pairing window, as before); it stays on while a pairing code is pending
or the radio / mesh failed.

Version (issue #589): one scheme for local and CI builds. The base
`major.minor.patch` always comes from `scripts/ezos_version.py` (newest
release tag whose code HEAD contains -- release tags sit on a main-only
release commit, so it checks the merged branch instead -- else
`package.json`). `scripts/build_version.py` (pre-script of every env)
defines `EZOS_VERSION`, `EZOS_BUILD_SHA` and `EZOS_BUILD_AT`:
rolling-main `0.1.3`, rolling-test `0.1.3+test.<sha7>` (the test
workflow calls `ezos_version.py`; `changelog/versions.json` on test lags
main and must not be used), local `0.1.3+dev.<sha7>` with the sha plus
`-dirty` and HEAD's **commit time** as `EZOS_BUILD_AT`. Both OTA
comparisons (`homeota::decide()`, `services/update_check.is_newer()`)
order by version core, then built_at, so a signed release built after
the local commit is offered without force; a dirty build of the release
commit is `unknown` (force only). Commit time, not build time, so a
local build of an old commit can't raise the downgrade floor past
releases with newer code. Builds from before #589 (`0.1.2+<sha7>`, no
built_at) still need one `update now force` (or a USB flash) to reach a
fixed build. Firmware shows `EZOS_VERSION`, plus `+<sha7>` only when it
has no `+` metadata, plus `-dirty`: the home node on the OLED for 15 s
after boot, in `status`, the UART and admin `version` command; the
T-Deck Home node screen compares it with its own.

Signal-test responder (`companion.cpp`, policy and body in
`src/home/sigt_proto.h`, host test `test_sigt_proto.cpp`): the node
answers `services/signal_test` pings (DM `sigt/v1` link and REQ CUSTOM
`SIGT` frame) adding how it heard the ping: `&r=<rssi>&s=<snr x10>&h=<hops>`
on the DM link, `;<rssi>;<snr x10>;<hops>` after the nonce in the frame.
DM and zero-hop pings: admins and contacts in the mailbox bitmap, once per
3 s per peer, frame reply zero-hop. A frame ping that arrives FLOOD (flood
mode): admin keys only, once per 10 s per peer, reply sent FLOOD (node
default scope, never along a learned route, no PATH return) after 2.5 s,
with `;<path>` appended (hop hashes the ping took, `util/hop_path` text
form, cut to whole hops).

LAN link (phase 5, `src/home/lan_link.cpp`): home nodes sharing a secret
(`link <secret>` on the UART) bridge packets over UDP 5001, found via
mDNS `_ezhome._tcp`. Frame format and HMAC-SHA256 auth with replay
window live in `src/home/link_proto.h`. Frame v2 (`EZHL`, version 2,
44-byte header: type, sender id, receiver id, sender session, receiver
session, seq, length; 16-byte HMAC tag over all of it, key label
`ezhome-link-v2`): each boot draws an 8-byte random session (in
`start()`, after WiFi is up) and bumps NVS `link_boot`; HELLO payload is
`[pubkey:32][boot:4 LE][name]`. A node that doesn't know a peer's session
sends a bootstrap HELLO (receiver fields zero), which is only answered,
never adopted. A peer session is adopted from an addressed HELLO with a
higher boot counter than the one adopted before (`ezlink::PeerSession`);
data frames must name this node and its current session, and sequence
numbers restart at 1 per session with a 64-entry window. Frames for an
old session get an addressed HELLO back (2/s cap). All of this is RAM
only; v1 frames are refused, so update both nodes together. New RF packets that would be
repeated, DIRECT packets whose next hop is a peer's hash or whose path
is empty (last hop), and our own sends go to peers; LAN packets enter `MeshCore::injectLanPacket()`,
share the seen-table, never go back to the LAN, and their FLOOD repeat
waits 0.8-1.6 s in a `relay::DelayedTxQueue` that drops it if the packet
is heard over RF first (`src/mesh/relay_logic.h`). Per-peer token-bucket
rate caps both ways. Only a HELLO moves a peer to a new address; each
v1 NVS keys `link_seq` / `link_rp` are deleted at boot. Link frame types 3/4 (`MBOX_PUT` / `MBOX_DEL`)
share mailbox entries; type 7 (`MBOX_IDS`) carries id lists, exchanged
whenever a peer comes back so entries stored or deleted meanwhile are
reconciled. Not yet: owner-signed peer keys (trust is still the shared
secret).

Mesh fallback for the mailbox (`src/home/mesh_link.{h,cpp}`, wire format
in `src/home/mesh_link_proto.h`): when a LAN peer has been quiet for 5 min
and the LAN looks down (WiFi down, `link lanoff on`, or the peer missing
from mDNS), or quiet for 10 min regardless, mailbox puts and deletes for it
go over the mesh as RAW_CUSTOM frames with magic `EM` (admin is `EA`):
`[EM][ver 1][type][sender id:8][receiver id:8][boot:4][seq:4][payload <=140]
[HMAC tag:16]`, key `HMAC(secret, "ezhome-mesh-v1")`. Types 3 PUT, 4 DEL
(<= 33 ids), 5 SUM (count + 8-byte digest of the sorted ids), 6 PART (a PUT
split in 2 for packets over 128 raw bytes, 120 s reassembly), 7 IDS
(`[owner:8][flags][lo:4][hi:4][id:4]...`, flag 1 = answer with yours).
Replay: per peer the highest `link_boot` accepted (NVS `lm_peers`, which
also holds up to 4 peer pubkeys learned from LAN HELLOs) plus a 64-entry
window. DIRECT along the reversed path of the peer's signed ADVERT or last
frame, else FLOOD (not re-flooded by repeaters, so neighbours only). Rate:
6 frames/min, burst 3, all peers; deletes first; SUM every 30 min in
fallback. Deleted ids are kept in a 128-entry RAM tombstone ring so a
stale copy is not put back. UART/admin: `link` (status, counters),
`link mesh on|off` (NVS `lm_mesh`, default on), `link lanoff on|off`
(test switch, RAM only). Packets are never bridged over the mesh.

Admin (phase 3, `src/home/admin.{h,cpp}`, wire format and
`AdminList` in `src/home/admin_proto.h`): frames on UDP 5002 and over
the mesh as the data of an ezOS REQ type 0xE2, routed in by
`companion.cpp`, with the reply frame in the RESPONSE (`kMeshMaxFrame` =
171; larger replies get "use the LAN" unless the REQ asked for
multi-part replies, then up to `kMaxPlain` split by `adminReply` into
168-byte parts; later parts of a flooded REQ go DIRECT along the
reversed request path). Requests are limited to 170 bytes. The T-Deck
(`services/dual_req`) sends the same sealed frame over the LAN and then
the mesh, so the node keeps the sealed replies of its last 3 accepted
requests for 120 s (`ezadmin::ReplyCache`) and answers a repeat of the
same (admin id, counter) with those bytes instead of `kStReplay`, and
without running the command again; only the selected parts for a
re-request mask. The node must have heard the client's ADVERT to decrypt the REQ.
Mesh discovery sends INFO_REQ to the 8 most recently heard repeaters.
The home node answers CAPS probes with `CUSTOM|ADMIN|HOME_NODE`.
Requests are AES-128-GCM sealed with `SHA-256("ezhome-admin-v1" ||
X25519(admin, node))[0..16]` -- the MeshCore DM ECDH, so a valid tag
proves the admin key; no Ed25519 signatures on the wire. Over the mesh the REQ
sender is looked up among heard nodes and the admin keys
(`src/home/req_sender.h`), so a T-Deck that never advertised still gets
an answer. Random 12-byte
nonces; replay protection is a per-admin counter persisted in the NVS
blob `admins` (`[n][pub:32][role:1][ctr:8]` x <= 8). The T-Deck keeps its
counter per node in pref `hc_<8 hex>` as 16 hex digits (`util.u64`;
older builds wrote a wrapped decimal, read as its low 32 bits) and
floors it at unix ms. A stale counter
gets `kStReplay` with the node's last counter so clients resync.
Pairing: a `PAIR_REQ` (full pubkey) is considered when unpaired or while
the pairing window is open (UART `pair` or PRG button GPIO0, 120 s). It
is commit-then-reveal (`admin_proto.h`): "pair c <commit>" makes it
pending and returns a fresh node nonce, "pair r <nonce>" opens the
commit, and only then is the 6-digit code (`confirmCode()` over both
pubs and both nonces) shown on the OLED and accepted on the node (PRG /
`pair ok`). A bare "pair" from a listed key still answers its role.
Unauthenticated requests share a token bucket before any X25519, and
admin session keys are cached. First key = owner
(unpair, `admin ...`, mailbox, `name`, `link`, `rfmute`, `txpower`,
`reboot`, `companion`), later keys = admins. A request runs only after
its counter is saved. Settings shared
with the UART live in `homecfg::set*()` (NVS `txpower`, `repeat`,
`rfmute`). Host CLI: `tools/home/ezhome.py` (own key file
`~/.config/ezhome/key.json`, pair / status / cmd / collect / discover).
Several owners (blob `admins` cap 8; a cap-4 blob loads unchanged, but
older firmware rejects a blob with more than 4 keys and comes up
unpaired): owner-only `admin add <64 hex> [owner|admin]`,
`admin role <16 hex id> owner|admin`, `admin del <id>`,
`admin primary <id>`. The last owner can't be removed or demoted. The
first owner in list order is the primary owner: `ownerPub()`, the
mailbox filter, presence (`noteOwnerSeen`, owner ADVERTs) and
`contacts`/`away`/`back`/`ack` are the primary's only (other owners get
`kStDenied` "primary owner only"); any owner may `collect`. A change of
primary calls `mailbox::ownerChanged()`. `admins` replies
`primary:<id> owner:<id> admin:<id>`; the re-confirm `pair` replies
"paired owner" (primary), "paired owner (not primary)" or "paired admin".
T-Deck client: `lua/services/home_node.lua` and
`lua/screens/settings/home_node.lua`. A T-Deck can pair with several
nodes (max 8): pref `hn_nodes` holds `;`-separated
`<pub hex>|<ip>|<name>|<role o/s/a>` records (o primary owner, s other owner), and each node gets its own
request counter in `hc_<first 8 pub hex>` (nodes track counters per
admin). The single-node prefs `hn_node` / `hn_ctr` of older builds are
migrated on first load and removed. Check-ins, contact sync and collect
run per node and only where this T-Deck is (or may be) the primary
owner (a `kStDenied` reply marks the node "s" when it says "primary owner
only", else "a"). The screen's Admins section reads `admins` and lets an
owner promote, demote, make primary or remove keys. Collected mailbox ids are remembered (128) so a packet
shared by linked nodes is injected once but acked on each. Bus
`home_node/changed`; `get_nodes()`, `get_node(pub_hex?)` and the
`target` argument (record, pub hex or nil = first / all) select nodes.
`loc` (UART and admin; owner for changes, `src/home/loc_proto.h`)
shows the advertised position rounded to 2 decimals, `loc clear`
removes NVS `lua_storage` `adv_home_lat` / `adv_home_lon` (the keys
`readBroadcastHome()` reads), `loc <lat> <lon>` sets them (max 6
decimals, range-checked); each change sends one zero-hop ADVERT.
Companion SELF_INFO now reports adv_type 2 while repeating; radio_sf /
radio_cr are the configured values (defaults SF7, CR 5 = 4/5, the
MeshCore NL preset). `status` also prints the radio settings, path hash
size and region table.

Mailbox (phase 4, `src/home/mailbox.{h,cpp}`, store in
`src/home/mailbox_store.h`): `MeshCore::setFirstSeenHook()` taps every
first-seen packet (RF or LAN, before DIRECT relaying). While the owner
is away it keeps TXT_MSG packets with `dest_hash == owner[0]` and
`src_hash` in the 256-bit contact bitmap (NVS `mb_contacts`, set by
`contacts <64 hex>`). LittleFS `/mbox.dat`: 512 fixed 272-byte slots,
oldest overwritten, at most 64 per `src_hash` (byte 269 of a slot; a
sender at its quota recycles its own oldest), one flush per operation, 7-day max age, id = first 4 bytes of SHA-256 over
the payload (same on every node, used for dedup and peer deletes).
Away = explicit `away`, not heard since boot, or 15 min without an
owner admin command / signed, newer owner ADVERT (checked in the hook,
which runs before the mesh's own signature check). `collect [n]` body: `[remaining:2 LE]
[n:1]` then `[id:4 BE][age_s:4 LE][len:1][raw]`; `ack <id hex>...`
deletes and tells LAN peers. The T-Deck posts collected packets on
`mesh/packet` (`from_mailbox = true`), so `direct_messages` decrypts
them and sends the late ACK / PATH_RETURN.
OTA (`src/home/home_ota.{h,cpp}`, manifest parsing and version
ordering in the pure `src/home/ota_manifest.{h,cpp}`): the node reads
the same signed `manifest.json` as the T-Deck from `rolling-<ch>` (NVS
`ota_ch`, default `test`), verifies `manifest.json.sig` with
`kOtaSigningPubkey` (`src/ota_pubkey.cpp` is in the env's
`build_src_filter`), and installs `home_bin_url` only when it is newer:
same SHA = up to date, else version core, else `built_at`; anything
else (local builds) needs `force`. Downgrade floor: NVS `ota_floor`
holds the newest `built_at` of a home build confirmed valid (raised at
boot when the image is not pending verification, and on confirmation);
a manifest whose `built_at` is older than max(floor, running build), or
missing while a floor is set, is refused even with `force` unless
`allow-downgrade` is given (UART, or owner admin command). Decision in
`homeota::gate()`. A core-0 task streams the image with
`esp_ota_write` (HTTPS with `setInsecure`, trust from the signature;
2 KiB buffer, no PSRAM on the Heltec), resumes stalls (20 s idle) with
HTTP Range up to 6 attempts, checks `home_sha256`, sets the boot slot
and reboots; the loop task keeps repeating meanwhile. CPU goes to
160 MHz for the download. Rollback: the prebuilt bootloader has
`CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE`; `verifyRollbackLater()` returns
true so Arduino does not confirm the image, and `homeota::loop()` marks
it valid after 60 s with the mesh up and WiFi connected (if configured),
or rolls back after 10 min. A crash before that returns to the old slot
via the bootloader. Triggers: UART `update [check|now [force]|channel
main|test|auto on|off] [main|test]` (`now` also takes
`allow-downgrade`), admin `update ...` (status for any
admin, the rest owner-only; reply `fw= ch= st= pct= new= rb= auto= err=`,
kept short for a mesh RESP), T-Deck Settings > Home node > Firmware
update. `ota_auto = "1"` checks daily (never installs on its own). A
USB upload rewrites otadata (boot_app0), so the node boots ota_0 again.
Feeds (issue #267, `src/home/feeds.{h,cpp}`, record codec in
`src/home/feed_wx.{h,cpp}`): with a location set (`wx loc <lat> <lon>`,
UART or owner admin command, stored rounded to 0.1 deg in NVS `wx_lat` /
`wx_lon`), the node fetches a 24-hour Open-Meteo forecast hourly in a
worker task (10 min retry, skipped during an OTA download), RAM only.
`feed wx [since]` returns the 110-byte record (`[fmt][fetched][start]
[hours][lat10][lon10]` + 4 bytes/hour), or an empty body when not newer
than `since`; `feeds` / `wx` give status text. The node never pushes.
T-Deck: `lua/services/home_feeds.lua` (cache `/fs/feed_wx.bin`, asks
only when Tools -> Weather opens with a copy older than 1 h or on
Refresh; at most every 5 min over LAN / 30 min over mesh unless forced;
bus `home_feeds/changed`) and `lua/screens/tools/weather.lua`.
LAN log and send API (issue #576; pure logic in
`src/home/lan_api_proto.{h,cpp}`: UTF-8 sanitising, JSON event encoder,
`EventRing`, URL / HTTP request / send-body parsing, bearer check,
`TokenBucket`, channel allow-list, identity hash routing, `ReplayRing`;
host test `sh tools/tests/home_api/run.sh`). Extra identities
(`src/home/idents.{h,cpp}`): up to 4 keypairs generated on the node
(`esp_fill_random` seed), NVS blob `idents` (`[n]` + n x
`[name:17][seed:32][pub:32][advert_min:2 LE]`), never printed; each
advertises as a chat node (`ident advert <name> now|<min>`, auto off by
default), decrypts TXT_MSG / PATH addressed to it (tried after the main
identity in `companion.cpp`'s packet hook), ACKs (PATH return for a
flood, else DIRECT ACK), keeps its own 16-entry replay ring and learns
DIRECT paths in RAM. Datagram crypto moved to `src/home/dm_crypto.h`.
Channels: `chan [list] | add <name> [hex32] | del <name>` (no key = the
`#name` hashtag key SHA-256(name)[0..16]; keys never printed). Logging
(`src/home/lan_log.{h,cpp}`, NVS `log_url`, `log_token`, `log_on`,
`log_chans`, `log_dms`, all default off/empty): allow-listed channel
messages (`*` = all but Public, which must be named) and, with `log dms
on`, DMs to the main and extra identities go into a 32-event RAM ring
(drop oldest); a core-0 worker task POSTs up to 8 per batch as JSON with
`Authorization: Bearer`, 5 s..5 min backoff, skipped during an OTA
download. The target must be or resolve to a private IPv4 (checked in the
worker); https uses `setInsecure`. Event `id` = mailbox id, so two nodes'
copies dedup. Send API (`src/home/lan_api.{h,cpp}`, HTTP on TCP 5003,
private LAN clients, one request per connection, 2 KiB cap, served from
`loop()` with a 3 s client timeout; NVS `api_on`, `api_token` (16..128),
`api_chans`, `api_public`): `POST /send` (`identity` + `to` pubkey
prefix or `channel`, `text`) -> `{id, queued}`, `GET /status`. Only
extra identities send; channels need `api channels`, Public also `api
public on`; 3 then 1 per 10 s per token, wrong tokens their own bucket;
text sanitised and capped at 160 bytes. `log`, `ident`, `api`, `chan`
work on the UART and as admin commands (owner only, status included);
tokens are never echoed.
Heard nodes: `log nodes on` (NVS `log_nodes`, default off) queues a
`"type":"node"` event for every ADVERT the node table accepts
(`MeshCore::setAdvertHook`, fired from `handleAdvertPacket` with the
packet and a `fromLan` flag): full pubkey, name, role, ADVERT ts, RSSI /
SNR (none for a LAN copy), hops, path bytes, location, `sig_valid`,
`via_lan`. `lanapi::NodeRate<64>` passes the first sighting, then one
per 5 min per node unless `nodeSig()` (name, role, location to ~10 m)
changes. Node events are not queued while 24 of 32 slots are pending, but
their seq is used up (`EventRing::skip`). Every pushed event carries
`seq` (per boot) and `boot` (NVS `log_boot`, bumped in `lanlog::begin`).
The ring keeps delivered events (`pending()` vs `size()`, `markSent`)
so `GET /events?since=<seq>` (8 per page, `more`, `first_seq`) can serve
them again; `GET /nodes?offset=&limit=` (16 per page) dumps the node
table (`NodeSnap`, `age_s`). Both are on the send API port with the api
token. `GET /status` adds `boot`, `nodes`, `heap`, and (pure code in
`src/home/status_proto.*`) `fw`, `ota` (last install attempt: `idle`,
`downloading`, `ok`, `failed`, `rolled_back`), `ota_at` (uptime s, 0 for
a result found after an update reboot, else null), `reset` (`ota`,
`poweron`, `panic`, `brownout`, `wdt`, `sw`, `other`; `ota` comes from
NVS `ota_tgt`, the written slot saved just before the restart and
cleared once the image is confirmed) and `mbox {n, away}`. A DM stored
in the mailbox while away pushes `{"type":"mbox","n":<held>}` (no
sender or content).
The receiving side is `server/homehub/` (stdlib Python + SQLite, web UI,
systemd unit; README there): per-node bearer tokens, dedupe by event id,
sends through `POST /send`. Schema 2 adds `mesh_nodes`, `node_seen`
(per node and observing home node: first/last seen, count, last/best
RSSI/SNR, hops, path), `node_obs` (history, unique per observer, key and
ADVERT ts; `node_history_days`) and `feed_state` (boot, last seq, gaps).
A seq jump marks a catch-up: the poller fetches `/events` and `/nodes`
right away, when a node answers `/status` again after failing, and every
`pull_minutes`. UI tab Nodes (merged list, per-node detail per observer,
Compare homes diff, plotted map); home nodes moved to the Homes tab.
Test: `tools/tests/homehub_server.py`.
Statistics: `log stats on` (NVS `log_stats`, default off; UART or owner
admin command via `lanlog::handleCommand`) queues one `"type":"stats"`
event per 5 minutes (`src/home/stats_proto.h`, `homestats::StatsAgg`:
keeps one snapshot of the since-boot totals and emits deltas, so no
counter is ever reset; `lanlog::statsTick()` runs from `lanlog::loop()`
whether or not stats are pushed). Members: `dur`, `up`, `rx`, `tx`,
`relay`, `lan_rx`, `lan_tx` (`lanlink::packetsSent()`), `dup`
(`MeshCore::getDupCount`, repeater seen-table hits), `lan_supp`,
`malformed` (`getMalformedCount`, deserialize / isValid failures), `crc`
(`RadioMonitor::crc_errors`, readData CRC mismatch), `rx_air_ms` /
`tx_air_ms` (`RadioMonitor::{rx,tx}_us_total`), `duty` (% tx), `types`
(16 rx payload-type counts, `RadioMonitor::types` deltas), `heap`,
`heap_min`, and `noise_n` / `noise_min` / `noise_avg` / `noise_max`
(dBm, from `RadioMonitor::takeNoise()`, the once-a-second empty-channel
RSSI in `Radio::update`; left out without samples). `ts` = unix end
(0 while the clock is unset). The fields live in `lanapi::StatsObs`, in a
union with `NodeObs` inside `Event`, so the 32-slot ring did not grow;
stats events are queued like messages (not deferred) and come back
through `GET /events?since=`. Host test `sh tools/tests/home_stats/run.sh`.
Traffic attribution (also `log stats on`, `src/home/traffic_proto.h`):
`lanlog::noteFirstSeen` counts every RF first-seen packet into a
192-row table keyed (kind << 4 | payload type, hash byte): kinds src
(REQ/RESPONSE/TXT_MSG/PATH payload[1]), chan (GRP_TXT/GRP_DATA
payload[0]), entry (first path hash, floods), relay (any path hash),
last (last path hash), zero (0-hop sender), adv (ADVERT pubkey[0]).
When the stats interval closes, `pushTraffic` sends it as
`"type":"traffic"` events (`lanapi::TrafficObs` in the same union, 24
rows per part, max 8 parts, deferred like node events; `Event::text`
carries `hh=name` for configured channel hashes via
`companion::channelNameForHash`). Hub schema 5: `traffic_parts` (dedup
node+boot+up+part), `traffic_hourly`, `chan_hashes`, kept
`traffic_days` = 14; `/api/stats/traffic?hours=24|72|168|336`
(`traffic_stats`, names via `resolve_hash` on the pubkey first byte,
repeaters preferred in repeater views); UI tabs under Stats > Chattiness.
ANON_REQ is also counted per (8-byte sender key prefix, dest hash) in
`hometraffic::AnonTable` (32 rows) and sent as `"type":"anon"` events
(`lanapi::AnonObs`, 8 rows per part); hub table `anon_hourly`, shown in
the Requests tab (per sender, per target, "likely retrying" flag).
Hub schema 3 (`server/homehub/homehub.py`): `home_stats` (raw intervals,
unique node+boot+up, kept `stats_raw_days` = 30), rollups written in the
ingest transaction and kept `stats_days` = 365: `home_hourly`,
`mesh_hourly` (ADVERTs and RSSI/SNR sums per node, observer, hour),
`msg_hourly`, `sender_hourly`, `node_day`. Upgrading an older database
backs it up first (`<db>.v<old>-<time>.bak`, sqlite online backup, 0600)
and backfills the rollups from `events` / `node_obs`. APIs
`/api/stats?days=`, `/api/stats/home?node=&hours=` (raw <= 72 h, hourly
beyond), `/api/stats/node?key=&days=`; `/api/mesh/node` history rows get
`noise` and `margin` (RSSI minus the observer's noise floor then).
`radio_mhz` (default 869.618 = EU g3 869.40-869.65 MHz, 10 % duty) picks
the duty-cycle limit shown; `chatty_per_hour` (default 2) flags nodes.
UI: Stats tab (Alt+5; search moved to Alt+6), SVG charts in `app.js`
(no libraries), noise panel on a selected home node, signal panel on a
mesh node.
Network graph (Nodes > Graph): `/api/graph?days=1|7|30` (`graph_data` /
`build_graph` in `homehub.py`, a warmed rollup) derives links from the
`node_obs` ADVERT paths (push source, not `via_lan`; hash size = path
bytes / hops). A hop is resolved to every known repeater / room server
whose key starts with the hash; n candidates give n links with share
1/n (1/(n1*n2) between two uncertain hops, at most `GRAPH_MAX_COMBOS`
= 16 pairs per link), no candidate gives a `?<hash>` placeholder node.
A packet heard by several homes counts once per link. Client side:
`static/graph_logic.js` (pure: `prepare` folds chat nodes into counts,
leaves out weak nodes and sets `link.show` (busiest links plus each
node's `link.tree` towards a home; hidden links stay in `adj` for
bridges, hops, hover and focus), bridges = articulation points towards
the homes, `focusSet`, `labelSet`, seeded force layout, radial-tree
ring layout, link style; host test `tools/tests/homehub_graph.cjs`) and
`graphWidget` in `app.js` (canvas; positions in localStorage
`homehub.graphpos`, settings in `homehub.graph`). `lat` / `lon` of homehub.ini are not part of the
answer.
Region tagging (`src/home/scope_tag.h`): logged node / channel / DM
events carry `route`, `tcode` (transport code) and `scope` (matching
region from the forwarding table or the log-only watch list, NVS
`rg_watch`, else `none` / `unknown`); stats events add `fl_none`,
`fl_known`, `fl_unknown` flood counts. The `region` command family
(list / put / remove / allowf / denyf / default / watch / unwatch) is
`homecfg::regionCommand`, shared by the UART and the admin channel
(listing open to admins, changes owner-only). The watch list never
reaches `MeshCore::regions()`, so it cannot change forwarding.
Powerbank keep-alive (`src/home/keepalive.{h,cpp}`, parsing and pulse
schedule in `keepalive_proto.h`, host test `tools/tests/home_keepalive`):
`power [keepalive off|on|<period_s> [<burst_ms>]]` on the UART and admin
channel (reading open, changes owner), NVS `ezhome` key `keepalive`
(`off` | `on` | `10/1500`, default off). Other `power` subcommands
(`stats`, `sleep`, `wifips`) are tried first, in `homepower`. `on`
disables WiFi power save, which also keeps the node out of light sleep;
pulse mode disables it for `burst_ms` every `period_s` and wakes a
busy-loop task on core 0 (priority 1, yields every iteration; burst capped
at 3000 ms below the task watchdog). The busy loop pauses while
`homeota::busy()` (the OTA worker shares core 0 at the same priority:
together with a TLS handshake it starved the idle task past the 5 s
task watchdog and reset the node during `update check`); the manifest
fetch also runs at 160 MHz (`homepower::setBoost`). Driven by millis() from `loop()`,
never blocking; nothing goes on air. Estimated draw ~100 mA per burst,
~+10-12 mA average at 10 s / 1500 ms (unmetered). `battery.cpp` counts
charging/full -> discharging transitions (`homebatt::PowerLoss`) as
`pwrloss`. Both appear as `ka=... pwrloss=n` in `status` and the periodic
status line, and as `"ka"` / `"pwrloss"` in LAN API `GET /status`, which
the hub shows in the Homes status table.
Host tests: `sh tools/tests/home_link/run.sh` (needs libcrypto; covers
link frames and sessions, admin frames, `AdminList`, mailbox store and
filter, OTA manifest parsing, version ordering and the downgrade floor).
`sh tools/tests/home_api/run.sh` covers the LAN log / send API logic.

## MeshCore protocol reference

Reference: https://github.com/ripplebiz/MeshCore

ezOS re-implements the wire format (it does not link MeshCore). The
upstream release it was last audited against is pinned in
`src/mesh/upstream.h` (`MESHCORE_UPSTREAM_TAG` / `_COMMIT` / `_CHECKED`).
To recheck: `python tools/meshcore/check_upstream.py [--diff]` lists the
protocol-relevant upstream files changed since the pin (exit 1 if any).
Review those diffs, port what matters, then bump all three defines in the
same commit.

### Sizes
- Identity: `PUB_KEY_SIZE`=32, `PRV_KEY_SIZE`=64, `SIGNATURE_SIZE`=64,
  `SEED_SIZE`=32.
- Cipher: `CIPHER_KEY_SIZE`=16, `CIPHER_BLOCK_SIZE`=16,
  `CIPHER_MAC_SIZE`=2.
- Packet: `MAX_PACKET_PAYLOAD`=184, `MAX_PATH_SIZE`=64,
  `MAX_TRANS_UNIT`=255, `MAX_ADVERT_DATA_SIZE`=32, `PATH_HASH_SIZE`=1
  (fallback only; originated floods use `MeshCore::getOriginHashSize()`).

### Packet header (1 byte)
- Bits 0-1: route type (mask `0x03`).
- Bits 2-5: payload type (shift 2, mask `0x0F`).
- Bits 6-7: payload version (shift 6, mask `0x03`).

Path length byte (follows the header / transport codes): bits 0-5 =
hop count, bits 6-7 = per-hop hash size minus 1 (1..3 bytes; size 4 is
reserved and rejected). Path bytes on air = hops * hash size.
`MeshPacket` keeps `pathLen` as the decoded byte length plus
`pathHashSize`; use `hopCount()` for hops. Lua packet tables expose
`path_hash_size` and `hop_count`, and `ez.mesh.build_packet` takes an
optional 5th `path_hash_size` arg. Floods we originate use the origin
size (`MeshCore::setOriginHashSize`, upstream `path_hash_mode + 1`,
default 2; T-Deck pref `path_hash`, home node NVS `pathhash`) and we
append the matching prefix of our pubkey when forwarding. A packet we
originate goes out with an empty path, as upstream: receivers turn the
path into their DIRECT route back, so our own hash in it names a hop that
does not exist and stock nodes drop the reply. `MeshCore::markOwnPacket()`
records our own packets in the seen-table, which outside repeater mode
holds only those, so a neighbour's repeat is dropped. An empty cached
return path means a direct neighbour: DMs and requests go out as a
zero-hop DIRECT. Auto-adverts from `direct_messages` (first-contact DMs
and their retries) are limited to one per 60 s.

### Radio defaults and prefs

Firmware defaults (`src/config.h`) are the Dutch MeshCore set: 869.618
MHz, BW 62.5, SF7, CR 4/5. On the T-Deck `services/radio_params.lua`
owns the string prefs `radio_freq_mhz`, `radio_bw`, `radio_sf`,
`radio_cr`, `path_hash` and `region` (`*` = unscoped), applies them at
boot (frequency and BW/SF/CR only under the MeshCore profile) and offers the preset
list used by Settings > Radio, the onboarding region step and the
console flasher. See "Radio presets" below.

### Radio presets

`lua/services/radio_presets.lua` is the preset list (id, label, freq,
bw, sf, cr, optional path_hash / region). It is the official MeshCore
tool's "suggested radio settings" (https://config.meshcore.io/, loaded
from https://api.meshcore.nz/api/v1/config), minus entries it marks
Deprecated; the file header records the source and the one deviation
(`nl` also sets path hash 2 and region nl). Never add a preset without
a primary source URL, and never invent fields: omit what the source does
not set. `radio_params.apply_preset(id)` writes the prefs (and
`radio_preset`, the last applied id, which disambiguates presets with
equal values), `preset_for(values)` / `current_preset()` return the
matching id or nil ("Custom"). `console/src/nvs/radio_presets.ts`
mirrors the list; `npm test` in `console/` parses the Lua file and fails
on drift, so change both together. Docs list:
`docs/manual-web/settings/radio-presets.md` (web only; the device page
`lua/docs/manual/settings/radio.md` points to it).

### Region scopes (transport codes)

Pure code in `src/mesh/region_scope.h`, ported from upstream
`helpers/TransportKeyStore.cpp`, `helpers/RegionMap.cpp` and
`examples/simple_repeater/MyMesh.cpp`. Region key = SHA-256("#" +
name)[0..16]; `transport_codes[0]` = first 2 bytes (LE) of
HMAC-SHA256(key, payload_type || payload), 0x0000/0xFFFF nudged to
0x0001/0xFFFE; `transport_codes[1]` = 0. Code 0 = unscoped.
`MeshCore::prepareOrigin()` turns every FLOOD we originate with an empty
path (adverts, `sendLocal`, `sendGroupPacket`, Lua `build_packet`) into
TRANSPORT_FLOOD in the default scope (`setDefaultScope`, pref `region`,
default "nl") or a caller-given scope (`build_packet` 6th arg,
`send_group_packet` 3rd arg; channels store theirs in `ch_s_<name>`).
Repeater forwarding (`RegionTable::floodAllowed`): FLOOD and code-0
TRANSPORT_FLOOD follow the wildcard; other codes must match a region
with flood allowed. The default scope is added to the table. Home node
UART: `region [put|remove|allowf|denyf|default]`, NVS `regions` /
`scope`. Not ported: private `$` regions (upstream keystore is a stub),
region hierarchy/home region,
TRANSPORT_DIRECT origination and the companion `CMD_SET_FLOOD_SCOPE`
override. Host test: `sh tools/tests/region_scope/run.sh`.

Route types: `TRANSPORT_FLOOD`=0x00, `FLOOD`=0x01, `DIRECT`=0x02,
`TRANSPORT_DIRECT`=0x03.

### ADVERT payload

```
[pub_key:32][timestamp:4][signature:64][app_data:variable]
```

- 0: pubkey (32).
- 32: timestamp (4 LE).
- 36: Ed25519 signature (64).
- 100: app data (up to 32) -- name, location, metadata.

### On-air timestamps (`src/mesh/wire_clock.h`)

Every timestamp we put on air -- ADVERT timestamp, DM / GRP_TXT
plaintext timestamp, ezOS REQ tags -- comes from one source:
`MeshCore::nextWireTime()`, exposed to Lua as `ez.mesh.wire_time()`.
Never send `ez.system.get_time_unix()` directly: it is 0 until the clock
is set, and stock MeshCore (`BaseChatMesh::onAdvertRecv`) drops an
ADVERT whose timestamp is <= the last one stored for that key, while
our DM replay floor drops repeats. Values are strictly increasing and
unique per call, also across reboots. "clock" mode (default) uses
`max(last + 1, estimate)`: the wall clock if 2024..2037, else the
persisted mark + uptime, or the newest signature-verified peer ADVERT
timestamp + time since heard (peers more than a day ahead of our own
estimate are ignored). "counter" mode is `last + 1` only. Pref
`mesh_time` = `clock`|`counter` (Settings > Radio), applied by
`ez.mesh.set_time_mode`. The high-water mark is NVS `wire_ts_hw` in
namespace `meshcore`, reserved 900 ahead, so it is written about once
per boot and once per 900 values/seconds; a reboot can jump forward by
up to 900. A fresh device starts at 1000000 to clear the uptime-based
ADVERT timestamps older firmware sent. Host test:
`sh tools/tests/wire_clock/run.sh` (PR CI).

**Signature is computed over**: `[pub_key:32][timestamp:4][app_data:variable]`.

App data (all multi-byte ints LE):

| Field | Offset | Size | Type | Notes |
|-------|--------|------|------|-------|
| flags | 0 | 1 | uint8 | presence/type bits |
| latitude | 1 | 4 | int32_le | optional: lat × 1e6 |
| longitude | 5 | 4 | int32_le | optional: lon × 1e6 |
| feature1 | 9 | 2 | uint16_le | optional, reserved |
| feature2 | 11 | 2 | uint16_le | optional, reserved |
| name | var | var | string | UTF-8 |

Flags byte:

| Bit/value | Meaning |
|-----------|---------|
| 0-1 = 0x01 | chat node |
| 0-1 = 0x02 | repeater |
| 0-1 = 0x03 | room server |
| 2 (0x04) | sensor |
| 4 (0x10) | has location |
| 5 (0x20) | has feature1 |
| 6 (0x40) | has feature2 |
| 7 (0x80) | has name |

Lat/lon encoded as `int32_le = decimal_degrees * 1_000_000`
(e.g. 47.543968° → 47543968). Only present when bit 4 (`0x10`) is set.

Device roles (bits 0-1): `0x01` chat client, `0x02` repeater (often
GPS-equipped), `0x03` room server.

### Key MeshCore source files
- [`src/Packet.h`](https://github.com/ripplebiz/MeshCore/blob/main/src/Packet.h) -- packet structure + header format
- [`src/Mesh.cpp`](https://github.com/ripplebiz/MeshCore/blob/main/src/Mesh.cpp) -- packet handling (ADVERT processing)
- [`src/Identity.h`](https://github.com/ripplebiz/MeshCore/blob/main/src/Identity.h) -- Ed25519 identity class
- [`src/MeshCore.h`](https://github.com/ripplebiz/MeshCore/blob/main/src/MeshCore.h) -- main constants
- [`src/helpers/AdvertDataHelpers.h`](https://github.com/ripplebiz/MeshCore/blob/main/src/helpers/AdvertDataHelpers.h) -- ADVERT appdata parsing

### Calculator (issue #259)

Apps -> Calculator (`lua/screens/apps/calculator.lua`) uses the bounded,
non-executable recursive-descent parser in `lua/util/calculator.lua`.
`evaluate(source, ans)` returns a number or `nil, error`; `format(number)`
uses 12 significant digits. Limits: 256 input bytes, 32 recursive levels.
The screen is `text_entry = true`; its button-derived keypad is a
6-column grid: arrows move between keys, and Alt+Up/Down (or Up from the
top row, Down from the bottom row) walk session history. Typing
selects equals so Enter evaluates. History and `ans` die on screen exit.
Host tests: `lua tools/tests/calculator.lua`. No new bindings or prefs.

### Contact QR (issue #262)

Contacts, About and onboarding Identity expose Show my QR via Alt+M.
`screens.chat.contact_qr` renders a fullscreen ECC-M byte-mode QR with
integer modules and a four-module quiet zone. `ez.display.qr_encode`
uses the MIT-licensed Nayuki QR-Code-generator v1.8.0 vendored under
`src/util/qrcode/`; it returns row strings and caps input at 512 bytes.
The URL follows MeshCore's documented contact/add format (type 1).

### Clock (issue #268)

`services.clock` starts at boot with one 250 ms interval. It owns up to
8 elapsed-time timers (1-86400 seconds), a stopwatch with 32 cumulative
laps, and 8 daily local-time alarms. The Tools -> Clock screen reads
snapshots and refreshes once per second; leaving it does not stop timing.
Timers/stopwatch are RAM-only. A wrap-aware millis accumulator keeps them
independent of wall-clock changes.

NVS `clock_alarms`: `1;minute,enabled,last_date;...`, where last_date is
YYYYMMDD (0 before first delivery). Writes roll back on failure. Alarm
delivery saves its date before posting, once per date during the matching
minute; missed minutes are not caught up. `clock_dnd` (string 0/1,
default 0) opts into quiet hours. Notifications accept `bypass_dnd` for
these explicitly user-controlled clock alerts; normal posts retain the
existing DND behavior. Alerts use source `clock`, sticky notifications
and a nonblocking 1.5 s tone at the current volume. No new C++ bindings.
Host coverage: `lua tools/tests/clock.lua`.

### Live location (issue #264)

`services.live_location.update()` is called by the existing UI loop and
ticks once per second without allocating a firmware timer. Sharing sessions and
up to 32 received pins are RAM-only. Tools -> Live location and Map's
Alt+M menu select up to 8 contacts OR one joined private channel, interval,
duration and movement threshold. NVS `live_in` (string 0/1, default 0)
gates incoming pins; incoming messages never enable outbound sharing.
The global status bar shows LIVE throughout an enabled session.

Carrier: `[EZLIVE1]<session:16 lower hex>,<unix>,<expires>,<lat>,<lon>`
with six decimal coordinates, inside the existing encrypted DM or channel
transport. Session IDs use `ez.crypto.random_bytes`. DM carriers travel as
ezOS META requests (`dm.send{meta=true}`, handled by the META handler in
`direct_messages`); the channel decrypt path consumes channel carriers
before chat storage. `channels.send` accepts
`{live=true}` to skip local history. No extra encryption or C++ bindings.
Channel pins represent a group member, not an authenticated individual.

Elapsed-time session deadlines are wrap-aware and independent of clock
changes. Frugal doubles intervals; survival blocks sends unless
`services.sos.active()` is true. SOS never starts a live session or changes
its selected recipients.
Only valid GPS fixes <=5 s old are sent. Received expiry is capped at two
intervals / 1 h and the remaining session duration, with a monotonic
fallback against clock rollback. Stop sends a zero-coordinate expiry
marker best-effort outside survival (or during active SOS). Already queued
sends cannot be recalled.
Host coverage: `lua tools/tests/live_location.lua`. User guide:
`lua/docs/manual/live-location.md`.

### Point navigation (issue #263)

Entry points: Map Alt+M, Contacts -> contact menu -> Navigate to (node
store position from the contact's ADVERT), and the location share-card
context menu (Navigate here). All open `screens.tools.navigation`;
`services.navigation` owns a RAM target and `solution()`, which returns a
fix state (`none` / `stale`) instead of guidance when GPS age > 5 s. Pure
math and ASCII formatting (haversine, initial bearing, relative angle,
course over ground from fixes >= 15 m apart within 30 s, distance /
bearing / ETA strings) live in `util.geo`, host test `tools/tests/geo.lua`.
Heading: GPS course at >= 3 km/h, else course over ground; with neither
the screen explains "not moving" and draws no arrow. ETA needs >= 3 km/h. SD waypoints are capped at
100, in `/sd/waypoints-v1.txt`: `EZWP1` newline then tab-separated decimal
lat, lon, ASCII name rows. Saves stage `.tmp`, move the old file to `.bak`, then rename the new
file into place. Reads fall back to `.bak` after an interrupted swap. No NVS keys.
`gps_track.current().start_point` retains the first sample independently
of the rolling preview. `ez.gps.get_movement().valid` reports whether both
speed and course samples are valid and no more than five seconds old.

### Passive radio monitor (issue #265)

`Radio::monitor` keeps 60 minute buckets in fixed RAM via
`hardware/radio_monitor.h`. `processQueue()` advances history and samples
instantaneous RSSI once per second while listening. Successful RX and
completed TX add RadioLib estimated airtime, split across minute boundaries.
`ez.radio.monitor()` returns oldest-first snapshots and cumulative RX
MeshCore type/hop counts before authentication/deduplication. Tools ->
Radio monitor renders graphs and counts. No prefs, traffic or persisted data.
RSSI can include in-progress packets; airtime excludes undecoded traffic.

The fixed Lua system timer pool has 32 slots; boot services can exceed the
old 16-slot capacity before UI startup. The radio monitor uses screen update
callbacks and allocates no timers.

### Reader (issue #269)

Files opens TXT/MD in `screens.tools.reader`; Text Editor (`screens.apps.editor`, the only editor) remains in Open in.
Pure logic in `util.reader_text`: sections of at most 4096 bytes
(`read_bytes`), cut after the last line break (else space, else before a
partial UTF-8 character); the previous section starts after the first line
break in the 4 KiB before the current offset and is read up to that offset only. Text goes through
`util.charset` per line (typographic -> ASCII, other non-ASCII -> `?`).
Up/Down scroll a line, Left/Right/Enter/Space a page, crossing sections at
the edges; Z cycles pref `reader_size` (normal ark12 / large ark16 / xlarge
Spleen `large`). `reader_pos` keeps eight recent paths with byte offsets and
pixel scroll in NVS JSON. Sanitising first folds UTF-8 Latin-1 letters
(U+00C0..U+00FF, plus OE/oe) to ASCII base letters. `Reader.open(path,
{start, stop, md, name})` shows only a byte range; its position key is
`path#start`.

Offline wiki: `tools/wiki/build_wiki.py <dir|jsonl> -o name` writes
`name.ezwiki` (fixed 128-byte records: header `EZWIKI1 <count> <body>`,
then `[title:96 ASCII, space padded][" "][offset:15][" "][length:14]["\n"]`
sorted by lowercased title) and `name.wiki.md` (articles, each starting
`# Title`). `util.wiki_index.search()` binary-searches title prefixes with
one 96-byte read per probe; `screens.tools.wiki` (Files handler for
`.ezwiki`) debounces typing and opens hits in the Reader's range mode.
Prefix search only; no full-text search. EPUB is deferred.
Host tests: `lua tools/tests/reader.lua`, `lua tools/tests/wiki.lua` (CI, pr-build).

### SOS (issue #261)

`services.sos` starts at boot, polls once per second, and sends ordinary
DMs to up to four saved contacts. Tools -> SOS and Alt+Shift+S open its
screen; a separate confirmation starts transmission. Activation is RAM-only;
Back leaves the screen, Stop SOS cancels, reboot stops. NVS `sos_contacts`,
`sos_interval` (1-60 minutes), `sos_message` (40 ASCII bytes) store settings.
The GPS service enable gate is overridden only while active, and SOS holds
the receiver (`gps.acquire("sos", {kind="sos"})`), which powers it even with
GPS off and in survival; survival does not gate position reads or DMs. No prefs are changed for this override. Wire text is `SOS/v1 ` followed
by coordinates with `age=<seconds>s`, or `no position`, then the message.
Saved-contact DMs with this prefix get sticky DND-exempt notifications.
No new C++ bindings. Host coverage: `lua tools/tests/sos.lua`.

### Multi-archive maps (issue #176)

`map_archive.open_all(initial_path)` composes `/sd/maps/*.tdmap` with one
16-tile cache. Header bounds reject unrelated tiles before index search.
Priority is ascending bounds area, descending max zoom, then path. Picker
selection supplies initial bounds and saved-view key; zoom limits span all
archives. Indexes and labels remain resident per archive (RAM-limited).
No format, binding or preference changes.

### Charging repeater (issue #266)

`ChargingTrend` in `src/util/charging_trend.h` is the shared charging estimator.
`processLuaTimers` samples 16 ADC reads every 30 s; seven samples span 3 min,
requiring >=4.1 V and no >15 mV window decline. A >15 mV adjacent fall resets
confirmation. `ez.system.is_charging()` returns this cached state for the
battery indicator, power service and `services.repeater`. This remains a
heuristic, including possible false positives on a full unplugged battery.
NVS `repeat_mode` is off/charging/always (default off). The mesh loop applies
the policy before each radio update; `ez.mesh.repeater([enabled])` returns active and relayed queue count.
Off gates flood/raw forwarding and cancels pending tagged radio relays without
canceling user messages. In-flight transmissions cannot be recalled. ADVERT
role follows active mode on the next ordinary announcement. Host test:
`c++ -std=c++11 tools/tests/charging_trend.cpp -o /tmp/trend && /tmp/trend`.
