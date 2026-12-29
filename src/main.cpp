/**
 * T-Deck Plus MeshCore Firmware
 *
 * Main entry point - initializes hardware and starts Lua shell.
 * UI is now fully controlled by Lua.
 */

#include "hardware/ble_link.h"
#include "power_off.h"
#include "util/ez_crypto.h"
#include <Arduino.h>
#include <LittleFS.h>
#include "esp_heap_caps.h"
#include "esp_system.h"
#include "config.h"
#include "util/log.h"
#include "hardware/display.h"
#include "hardware/keyboard.h"
#include "hardware/radio.h"
#include "hardware/gps.h"
#include "hardware/touch.h"
#include "lua/bindings/touch_bindings.h"
#include "lua/bindings/keyboard_bindings.h"
#include "lua/bindings/mesh_bindings.h"
#include "mesh/meshcore.h"
#include "lua/async.h"
#include "settings.h"
#include "lua/lua_runtime.h"
#include "remote/remote_control.h"
#include "boot_splash.h"
#include "boot_profile.h"
#include "loop_pacer.h"
#include "lua/bindings/bus_bindings.h"
#include "esp_timer.h"
#include <sys/time.h>


// Track initialization status
bool displayOk = false;
bool keyboardOk = false;
bool radioOk = false;
bool meshOk = false;
bool luaOk = false;
bool littlefsOk = false;
bool gpsOk = false;

// Hardware instances - as pointers to control initialization order
// Declared extern in headers for Lua binding access
Display* display = nullptr;
Keyboard* keyboard = nullptr;
Radio* radio = nullptr;
MeshCore* mesh = nullptr;

// Settings instance
static Settings* settings = nullptr;

void setup() {
    // Boot profile starts as the first thing in setup() so every later
    // marker is measured relative to the same baseline.
    bootProfileMark("setup_start");

    // The RTC keeps its time across a soft reset, so a bogus clock (a
    // corrupted GPS sentence once set year 50916) survives reboots. Lua's
    // integers are 32-bit, so os.time() throws for anything past
    // 2038-01-19 and every caller, boot included, would fail. Clear such a
    // clock back to "unset"; the next GPS/NTP sync sets it again.
    {
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        if ((int64_t)tv.tv_sec > (int64_t)INT32_MAX || tv.tv_sec < 0) {
            struct timeval zero = { 0, 0 };
            settimeofday(&zero, nullptr);
        }
    }

    // A trackball wake from power off must be a held click; a short
    // press goes back to deep sleep here, before the rail comes up.
    powerOffCheckWake();

    // Enable power - MUST be first on T-Deck Plus
    pinMode(BOARD_POWERON, OUTPUT);
    digitalWrite(BOARD_POWERON, HIGH);

    // Backlight on for visual feedback
    pinMode(TFT_BL, OUTPUT);
    digitalWrite(TFT_BL, HIGH);

    // Initialize PSRAM (8MB OPI on T-Deck Plus)
    if (psramInit()) {
        // PSRAM initialized successfully

        // Route non-DMA/non-internal allocations above the threshold to
        // PSRAM so WiFi / LWIP / mesh state stops starving internal RAM.
        // The ESP32-S3 WiFi driver asks for MALLOC_CAP_DMA or
        // MALLOC_CAP_INTERNAL explicitly when it needs DMA-reachable
        // memory, so those still come from internal as required.
        //
        // Threshold is deliberately low (128 B) because the WiFi + LWIP
        // stacks issue huge numbers of small generic mallocs for LWIP
        // pbufs, mbox entries, per-station state, scan results, and so
        // on. At 256 B a fair chunk of LWIP's per-TCP-PCB / DHCP /
        // per-station-state allocations (all sub-256 B) stayed in
        // internal RAM, which capped us at 2 SoftAP clients before the
        // per-station overhead ran internal heap dry. Dropping to 128 B
        // catches those and frees ~8 kB of additional internal heap at
        // steady state; the cost is that PSRAM's ~4× slower access now
        // covers more of the LWIP hot path, but the user-visible effect
        // (TCP blob throughput) is well within spec for our use case.
        //
        // Sub-128 B hot-path allocations (task stack frames, small
        // esp-idf bookkeeping) stay on internal where latency matters,
        // and DMA/internal-caps paths are untouched — those go through
        // heap_caps_malloc() with explicit caps.
        heap_caps_malloc_extmem_enable(128);
    }

    // Bring up the PSA crypto core before any task can use it, so the
    // AsyncIO worker's first AES/HMAC call doesn't race the main task.
    ezcrypto::init();

    // Brief delay for power stabilization
    delay(100);

    // Initialize serial for debugging. The remote-control protocol sends
    // requests up to 16 KiB (paced by the host in 128-byte chunks every
    // 15 ms). Arduino-ESP32 3.x's HWCDC drops RX bytes once its queue is
    // full instead of back-pressuring the host, and the 256-byte default
    // overflows whenever a loop() frame runs long, truncating the request.
    // 2 KiB covers ~230 ms of paced input. Must be set before begin().
    Serial.setRxBufferSize(2048);
    Serial.begin(921600);

    // Wait for USB CDC (up to 3 seconds)
    uint32_t start = millis();
    while (!Serial && (millis() - start) < 3000) {
        delay(10);
    }

    Serial.println();
    Serial.println("=====================================");
    Serial.println("  T-Deck Plus MeshCore");
    Serial.println("  Version " EZOS_VERSION " (Lua Shell)");
    Serial.println("=====================================");
    Serial.printf("PSRAM: %d KB free / %d KB total\n", ESP.getFreePsram() / 1024, ESP.getPsramSize() / 1024);
    Serial.printf("Heap:  %d KB free / %d KB total\n", ESP.getFreeHeap() / 1024, ESP.getHeapSize() / 1024);
    Serial.println();

    // Initialize display
    Serial.println("Initializing display...");
    display = new Display();
    if (display->init()) {
        displayOk = true;
        Serial.println("Display OK");
    } else {
        Serial.println("WARNING: Display init failed");
    }
    bootProfileMark("display_init");

    // Show boot splash as soon as the display is up, so the user sees
    // the logo within ~150 ms of power-on instead of staring at a black
    // screen for 1-3 s while the rest of init runs. Each init block
    // below calls boot_splash::step() to advance the progress bar.
    boot_splash::show(display);

    // Initialize keyboard
    Serial.println("Initializing keyboard...");
    keyboard = new Keyboard();
    if (keyboard->init()) {
        keyboardOk = true;
        Serial.println("Keyboard OK");
    } else {
        Serial.println("WARNING: Keyboard init failed");
    }
    boot_splash::step(display);

    // Initialize touchscreen. The GT911 lives on the same Wire bus
    // the keyboard just brought up, so this MUST run after the
    // keyboard. Touch is optional: a failure here only logs a warning
    // and leaves `touch->ready()` false; the rest of the OS stays
    // fully usable via keyboard / trackball.
    Serial.println("Initializing touchscreen...");
    touch = new Touch();
    if (touch->init()) {
        Serial.println("Touch OK");
    } else {
        Serial.println("WARNING: Touch init failed");
    }
    boot_splash::step(display);

    // Load and apply saved settings
    Serial.println("Loading settings...");
    settings = new Settings();
    if (displayOk) {
        settings->applyToDisplay(*display);
        Serial.printf("Font size: %s\n", Display::getFontSizeName(display->getFontSize()));
    }
    if (keyboardOk) {
        settings->applyToKeyboard(*keyboard);
    }
    boot_splash::step(display);

    // Initialize radio
    Serial.println("Initializing radio...");
    radio = new Radio();
    if (radio->init()) {
        radioOk = true;
        Serial.println("Radio OK");
    } else {
        Serial.println("WARNING: Radio init failed");
    }
    bootProfileMark("radio_init");
    boot_splash::step(display);

    // Initialize GPS (T-Deck Plus with u-blox module)
    Serial.println("Initializing GPS...");
    if (GPS::instance().init()) {
        gpsOk = true;
        Serial.println("GPS OK");
    } else {
        Serial.println("WARNING: GPS init failed");
    }
    boot_splash::step(display);

    // Initialize mesh networking (only if radio is OK)
    if (radioOk) {
        Serial.println("Initializing mesh...");
        mesh = new MeshCore(*radio);
        if (mesh->init()) {
            meshOk = true;
            char nodeIdStr[17];
            mesh->getIdentity().getFullId(nodeIdStr);
            Serial.printf("Node ID: %s\n", nodeIdStr);

            // Set up mesh callbacks
            mesh->setMessageCallback([](const Message& msg) {
                Serial.printf("MSG from %02X: %s\n", msg.fromHash, msg.text);
            });

            mesh->setNodeCallback([](const NodeInfo& node) {
                Serial.printf("Node discovered: %02X (%s)\n", node.pathHash, node.name);
                // Post to MessageBus so Lua subscribers (link_quality,
                // contacts, ...) receive every ADVERT. Without this the
                // "mesh/node_discovered" topic only fired when Lua had
                // installed the deprecated on_node_discovered callback,
                // which nothing does in practice -- so bus subscribers
                // silently never saw a single event.
                postNodeDiscoveredBus(node);
            });

            // Offload X25519 ECDH to the AsyncIO worker (Core 0). The
            // curve op has no HW accel on ESP32-S3, so running it on
            // Core 1 would block the UI for ~20-50 ms per first-contact
            // DM. Identity outlives both the worker and the Lua VM, so
            // capturing by pointer is safe.
            // getIdentity returns const Identity& — we only need read
            // access to the immutable private key inside calcSharedSecret,
            // so capture the const pointer explicitly.
            const Identity* id = &mesh->getIdentity();
            AsyncIO::setX25519Handler([id](const uint8_t* peer, uint8_t* out) {
                return id->calcSharedSecret(peer, out);
            });
        } else {
            Serial.println("WARNING: Mesh init failed");
        }
    }
    boot_splash::step(display);

    // Initialize LittleFS for script storage
    Serial.println("Initializing LittleFS...");
    if (LittleFS.begin(true)) {
        littlefsOk = true;
        Serial.println("LittleFS OK");
    } else {
        Serial.println("WARNING: LittleFS init failed");
    }
    bootProfileMark("littlefs_init");
    boot_splash::step(display);

    // Register a shutdown handler that drains the in-memory log
    // ring to /logs/system.log before reboot. Covers every code
    // path that calls esp_restart() -- the OTA-apply flow, the
    // shell `reboot` command, the brownout-recovery path. Genuine
    // panics (null deref, stack smash, watchdog) skip the
    // shutdown handlers entirely; those are caught by the
    // coredump partition + the next-boot reset-reason marker.
    if (littlefsOk) {
        esp_register_shutdown_handler([]() {
            log_panic_flush("shutdown");
        });
    }
    // A sleeping touch controller stays asleep across the restart; wake
    // it so the firmware that boots next (possibly an older one) finds it.
    esp_register_shutdown_handler([]() {
        if (touch) touch->prepareForRestart();
    });

    // Initialize Lua runtime
    Serial.println("Initializing Lua runtime...");
    if (LuaRuntime::instance().init()) {
        luaOk = true;
        Serial.printf("Lua OK, memory: %lu bytes\n", (unsigned long)LuaRuntime::instance().getMemoryUsed());
    } else {
        Serial.println("WARNING: Lua init failed");
    }
    bootProfileMark("lua_runtime");
    boot_splash::step(display);

    // Run boot script (requires display and keyboard). Fill the
    // progress bar before handing off so the user sees it complete;
    // Lua's first frame will repaint the screen on top of the splash.
    if (displayOk && keyboardOk && luaOk) {
        Serial.println("Running boot script...");
        boot_splash::step(display);
        if (LuaRuntime::instance().executeFile("$boot.lua")) {
            Serial.println("Boot script executed - Lua shell active");
        } else {
            Serial.println("ERROR: Boot script failed!");
            // Show error on display with error message
            if (display) {
                display->fillRect(0, 0, display->getWidth(), display->getHeight(), 0x0000);
                display->drawText(10, 20, "Boot script failed!", 0xF800);

                // Get and display the error message
                const char* error = LuaRuntime::instance().getLastError();
                if (error && error[0] != '\0') {
                    // Word-wrap the error message across multiple lines
                    const int maxCharsPerLine = 38;  // Approximate chars that fit
                    const int lineHeight = 16;
                    int y = 45;
                    int len = strlen(error);
                    int pos = 0;

                    while (pos < len && y < display->getHeight() - 40) {
                        // Find line break point
                        int lineLen = maxCharsPerLine;
                        if (pos + lineLen > len) {
                            lineLen = len - pos;
                        } else {
                            // Try to break at newline or space
                            for (int i = pos; i < pos + lineLen && i < len; i++) {
                                if (error[i] == '\n') {
                                    lineLen = i - pos;
                                    break;
                                }
                            }
                            if (lineLen == maxCharsPerLine) {
                                // No newline found, break at last space
                                for (int i = pos + lineLen - 1; i > pos; i--) {
                                    if (error[i] == ' ') {
                                        lineLen = i - pos;
                                        break;
                                    }
                                }
                            }
                        }

                        // Copy line to buffer
                        char lineBuf[64];
                        int copyLen = (lineLen < 63) ? lineLen : 63;
                        strncpy(lineBuf, error + pos, copyLen);
                        lineBuf[copyLen] = '\0';

                        // Skip newline character if present
                        if (pos + lineLen < len && error[pos + lineLen] == '\n') {
                            pos += lineLen + 1;
                        } else {
                            pos += lineLen;
                            // Skip leading space on next line
                            while (pos < len && error[pos] == ' ') pos++;
                        }

                        display->drawText(10, y, lineBuf, 0xFFFF);
                        y += lineHeight;
                    }
                } else {
                    display->drawText(10, 50, "Check $boot.lua", 0xFFFF);
                }

                display->flush();
            }
        }
    } else {
        Serial.println("Cannot start Lua shell - hardware not ready");
        if (display) {
            display->fillRect(0, 0, display->getWidth(), display->getHeight(), 0x0000);
            display->drawText(10, 50, "Hardware init failed", 0xF800);
            display->drawText(10, 70, displayOk ? "Display: OK" : "Display: FAIL", 0xFFFF);
            display->drawText(10, 90, keyboardOk ? "Keyboard: OK" : "Keyboard: FAIL", 0xFFFF);
            display->drawText(10, 110, luaOk ? "Lua: OK" : "Lua: FAIL", 0xFFFF);
            display->flush();
        }
    }

    Serial.println();
    Serial.printf("Status: Display=%s Keyboard=%s Radio=%s GPS=%s Mesh=%s Lua=%s\n",
                  displayOk ? "OK" : "FAIL",
                  keyboardOk ? "OK" : "FAIL",
                  radioOk ? "OK" : "FAIL",
                  gpsOk ? "OK" : "FAIL",
                  meshOk ? "OK" : "FAIL",
                  luaOk ? "OK" : "FAIL");
    Serial.println("Initialization complete!");
    Serial.println();
}

// Declared in system_bindings.cpp
extern uint32_t g_loopDelayMs;

void loop() {
    // Record the first time the Arduino loop actually fires -- everything
    // up to setup() returning lives under one of the *_init marks, this
    // one captures the setup -> loop transition. Static guard so the
    // mark only lands once per boot.
    static bool firstLoop = true;
    if (firstLoop) {
        firstLoop = false;
        bootProfileMark("main_loop");
        loop_pacer::begin();
        // DIO1 (RX done / TX done) ends the loop wait and runs Lua, which
        // polls the mesh at once (ez.mesh.has_pending()).
        Radio::setIrqHook(loop_pacer::radioIrqFromIsr);
    }
    const int64_t passStartUs = esp_timer_get_time();

    uint32_t frameStart = millis();

    // Per-section busy time for ez.bench.loop_stats() (test-only profile).
    int64_t lapUs = passStartUs;
    auto lap = [&lapUs](loop_pacer::Section sec) {
        const int64_t t = esp_timer_get_time();
        loop_pacer::addSection(sec, uint32_t(t - lapUs));
        lapUs = t;
    };

    // Process remote control commands (non-blocking). A request can run
    // Lua or inject keys, so it counts as work for main_loop.
    if (Serial.available() > 0) loop_pacer::noteWork();
    RemoteControl::instance().update();
    lap(loop_pacer::kSecRemote);

    // Update GPS (reads serial data, auto-syncs time on first fix)
    if (gpsOk) {
        GPS::instance().update();
    }
    lap(loop_pacer::kSecGps);

    // Read the touch controller when its INT line fired (or at the slow
    // safety rate) and dispatch touch/down, touch/move, touch/up bus
    // events.
    touch_bindings::update();
    lap(loop_pacer::kSecTouch);

    // Process async I/O, timers, and GC
    if (luaOk) {
        LuaRuntime::instance().update();
    }
    lap(loop_pacer::kSecRuntime);

    // Pump the UDP echo server used by the WiFi test screen. No-op when
    // the echo server isn't running, so the cost while WiFi testing is
    // inactive is a single boolean check.
    extern void wifiUdpPump();
    wifiUdpPump();

    // Bluetooth LE companion link: bus events and paced notifications.
    // One boolean check while Bluetooth is off.
    ble_link::pump();
    lap(loop_pacer::kSecNet);

    // Read the keyboard and trackball into the prefetch queue so this
    // pass knows whether there is input without running Lua.
    keyboard_bindings::poll();
    lap(loop_pacer::kSecKeys);

    // Call the Lua main loop. It returns how many ms it can wait before
    // it next needs to run (0 = it did work, run again now). Between
    // deadlines it is skipped unless something happened that Lua must
    // see: queued keys, bus messages, or Lua callbacks that ran this
    // pass (timers, async results, HTTP, remote requests). Issue #308.
    static uint32_t luaDueAt = 0;
    bool ranLua = false;
    if (luaOk) {
        bool work = loop_pacer::takeWork()
            || keyboard_bindings::pending()
            || MessageBus::instance().getPendingCount() > 0;
        if (work || !loop_pacer::enabled()
                || int32_t(millis() - luaDueAt) >= 0) {
            // Input and frames run at full clock (issue #309).
            // Keys and bus messages (touch, received packets) are handled at
            // full clock; timer callbacks are not, so periodic service timers
            // don't pin the clock high.
            // The same goes for a mesh exchange in flight (packet waiting
            // in the radio, reply queued or on air): a direct message is
            // decrypted and acknowledged in several steps, and at the low
            // clock the reply came after the sender's first timeout.
            if (keyboard_bindings::pending()
                    || MessageBus::instance().getPendingCount() > 0
                    || (mesh && mesh->hasPendingWork())) {
                loop_pacer::boost();
            }
            uint32_t idleMs =
                LuaRuntime::instance().callGlobalFunctionIdleMs("main_loop");
            if (idleMs == 0) loop_pacer::boost();
            luaDueAt = millis() + idleMs;
            ranLua = true;
        }
    }
    lap(loop_pacer::kSecLua);

    // Keep mesh alive if Lua isn't doing it
    if (mesh && meshOk && !luaOk) {
        mesh->update();
    }

    // Configurable loop delay (default 0 for maximum FPS)
    if (g_loopDelayMs > 0) {
        uint32_t elapsed = millis() - frameStart;
        if (elapsed < g_loopDelayMs) {
            delay(g_loopDelayMs - elapsed);
        }
    }

    // Pacing (issue #308): block until the Lua deadline, the next Lua
    // timer or loop_pacer::kMaxWaitMs, whichever is first. Keyboard and
    // touch are polled once per pass, so kMaxWaitMs bounds their latency.
    // No wait when work is already queued for the next pass.
    const int64_t busyEndUs = esp_timer_get_time();
    if (luaOk) {
        extern uint32_t luaTimersMsUntilDue();
        int32_t untilLua = int32_t(luaDueAt - millis());
        uint32_t t = luaTimersMsUntilDue();
        if (MessageBus::instance().getPendingCount() > 0
                || keyboard_bindings::pending()) {
            loop_pacer::noteSkip(loop_pacer::Skip::Bus);
        } else if (t == 0 || untilLua <= 0) {
            loop_pacer::noteSkip(loop_pacer::Skip::Timer);
        } else {
            loop_pacer::wait(t < uint32_t(untilLua) ? t : uint32_t(untilLua));
        }
    }
    const int64_t endUs = esp_timer_get_time();
    loop_pacer::recordPass(uint32_t(busyEndUs - passStartUs),
                           uint32_t(endUs - busyEndUs), ranLua);
}
