// ezOS simulator entry point. Brings the firmware up in the same order as
// src/main.cpp's setup() and runs the same loop() body, with the SDL
// window standing in for the panel, keyboard, trackball and touch screen.
//
// Native: the loop runs until the window closes or --exit-after expires.
// WebAssembly: emscripten_set_main_loop drives one pass per browser frame,
// after IDBFS (persistent NVS and /fs) has been loaded.
#include <Arduino.h>
#include <LittleFS.h>
#include <SDL.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <sys/stat.h>
#include <vector>

#include "boot_profile.h"
#include "boot_splash.h"
#include "hardware/display.h"
#include "hardware/gps.h"
#include "hardware/keyboard.h"
#include "hardware/radio.h"
#include "hardware/touch.h"
#include "loop_pacer.h"
#include "lua/async.h"
#include "lua/bindings/bus_bindings.h"
#include "lua/bindings/keyboard_bindings.h"
#include "lua/bindings/mesh_bindings.h"
#include "lua/bindings/touch_bindings.h"
#include "lua/lua_runtime.h"
#include "mesh/meshcore.h"
#include "remote/remote_control.h"
#include "settings.h"
#include "util/ez_crypto.h"

#include "sim_config.h"
#include "sim_demo.h"
#include "sim_input.h"
#include "sim_nvs.h"
#include "sim_radio_link.h"
#include "sim_serial.h"

#ifdef __EMSCRIPTEN__
#include <emscripten.h>
#endif

// Globals the bindings reach through `extern` (src/main.cpp defines them
// on the device).
Display* display = nullptr;
Keyboard* keyboard = nullptr;
Radio* radio = nullptr;
MeshCore* mesh = nullptr;
Touch* touch = nullptr;
static Settings* settings = nullptr;
static bool luaOk = false;
static bool gpsOk = false;

extern uint32_t g_loopDelayMs;
extern uint32_t luaTimersMsUntilDue();

// Firmware hooks with nothing behind them in the simulator.
void wifiUdpPump() {}
namespace ble_link {
void pump() {}
}

// ---- BMP screenshot of the display sprite -----------------------------------

static bool writeScreenshot(const std::string& path) {
    if (!display) return false;
    LGFX_Sprite& s = display->getBuffer();
    int w = s.width(), h = s.height();
    FILE* f = fopen(path.c_str(), "wb");
    if (!f) return false;
    int rowBytes = (w * 3 + 3) & ~3;
    uint32_t dataSize = rowBytes * h, fileSize = 54 + dataSize;
    uint8_t hdr[54] = {'B', 'M'};
    auto put32 = [&](int off, uint32_t v) { for (int i = 0; i < 4; i++) hdr[off + i] = v >> (8 * i); };
    put32(2, fileSize);
    put32(10, 54);
    put32(14, 40);
    put32(18, w);
    put32(22, h);
    hdr[26] = 1;
    hdr[28] = 24;
    put32(34, dataSize);
    fwrite(hdr, 1, 54, f);
    std::vector<uint8_t> row(rowBytes, 0);
    for (int y = h - 1; y >= 0; y--) {
        for (int x = 0; x < w; x++) {
            uint16_t c = s.readPixel(x, y);
            uint8_t r = (c >> 11) & 0x1F, g = (c >> 5) & 0x3F, b = c & 0x1F;
            row[x * 3 + 0] = (b << 3) | (b >> 2);
            row[x * 3 + 1] = (g << 2) | (g >> 4);
            row[x * 3 + 2] = (r << 3) | (r >> 2);
        }
        fwrite(row.data(), 1, rowBytes, f);
    }
    fclose(f);
    return true;
}

// ---- SDL input -> T-Deck key model -----------------------------------------
//
// The T-Deck has alt and shift but no Ctrl/Esc/Tab; the PC keyboard maps:
//   letters, digits, punctuation  -> characters (SDL text input)
//   Left Alt + key                -> alt+char (shortcuts, "Alt+M" menus)
//   Backspace                     -> BACKSPACE (the device's back key)
//   Enter                         -> ENTER (also the trackball click)
//   arrow keys                    -> trackball UP/DOWN/LEFT/RIGHT
//   Esc, Tab, Delete, Home, End   -> the specials the remote tool can send
// Ctrl+key is passed through with ctrl set, like the remote tool's --ctrl.

static bool modShift() { return SDL_GetModState() & KMOD_SHIFT; }
static bool modAlt() { return SDL_GetModState() & KMOD_LALT; }
static bool modCtrl() { return SDL_GetModState() & KMOD_CTRL; }

static SpecialKey specialFor(SDL_Keycode k) {
    switch (k) {
        case SDLK_UP: return SpecialKey::UP;
        case SDLK_DOWN: return SpecialKey::DOWN;
        case SDLK_LEFT: return SpecialKey::LEFT;
        case SDLK_RIGHT: return SpecialKey::RIGHT;
        case SDLK_RETURN: case SDLK_KP_ENTER: return SpecialKey::ENTER;
        case SDLK_BACKSPACE: return SpecialKey::BACKSPACE;
        case SDLK_ESCAPE: return SpecialKey::ESCAPE;
        case SDLK_TAB: return SpecialKey::TAB;
        case SDLK_DELETE: return SpecialKey::DELETE;
        case SDLK_HOME: return SpecialKey::HOME;
        case SDLK_END: return SpecialKey::END;
        default: return SpecialKey::NONE;
    }
}

static void zoomToPanel(int wx, int wy, int& px, int& py) {
    SDL_Window* win = SDL_GetMouseFocus();
    int ww = sim::config().width * sim::config().zoom, wh = sim::config().height * sim::config().zoom;
    if (win) SDL_GetWindowSize(win, &ww, &wh);
    px = ww > 0 ? wx * sim::config().width / ww : wx;
    py = wh > 0 ? wy * sim::config().height / wh : wy;
}

// Runs inside SDL_PumpEvents (Panel_sdl's event loop), before Panel_sdl
// consumes the event.
static int onSdlEvent(void*, SDL_Event* e) {
    switch (e->type) {
        case SDL_KEYDOWN: {
            SDL_Keycode k = e->key.keysym.sym;
            SpecialKey sp = specialFor(k);
            if (sp != SpecialKey::NONE) {
                sim::pushKey(KeyEvent::fromSpecial(sp, modShift(), modCtrl(), modAlt()));
            } else if ((modAlt() || modCtrl()) && k >= 32 && k < 127) {
                // Text input is not produced (or is unreliable) while Alt or
                // Ctrl is held, so modified characters come from the key code.
                char c = (char)k;
                if (modShift() && c >= 'a' && c <= 'z') c = c - 'a' + 'A';
                sim::pushKey(KeyEvent::fromChar(c, modShift(), modCtrl(), modAlt()));
            }
            break;
        }
        case SDL_TEXTINPUT:
            if (!modAlt() && !modCtrl()) {
                for (const char* p = e->text.text; *p; p++) {
                    unsigned char c = (unsigned char)*p;
                    if (c >= 32 && c < 127) sim::pushKey(KeyEvent::fromChar((char)c, modShift()));
                }
            }
            break;
        case SDL_MOUSEBUTTONDOWN:
        case SDL_MOUSEBUTTONUP:
            if (e->button.button == SDL_BUTTON_LEFT) {
                int x, y;
                zoomToPanel(e->button.x, e->button.y, x, y);
                sim::setTouch(e->type == SDL_MOUSEBUTTONDOWN, x, y);
            } else if (e->type == SDL_MOUSEBUTTONDOWN && e->button.button == SDL_BUTTON_MIDDLE) {
                sim::pushKey(KeyEvent::fromSpecial(SpecialKey::ENTER));
            }
            break;
        case SDL_MOUSEMOTION:
            if (e->motion.state & SDL_BUTTON_LMASK) {
                int x, y;
                zoomToPanel(e->motion.x, e->motion.y, x, y);
                sim::setTouch(true, x, y);
            }
            break;
        case SDL_MOUSEWHEEL:
            // The wheel scrolls like the trackball.
            if (e->wheel.y != 0)
                sim::pushKey(KeyEvent::fromSpecial(e->wheel.y > 0 ? SpecialKey::UP : SpecialKey::DOWN));
            break;
    }
    return 1;
}

// ---- scripted keys (--keys) ---------------------------------------------------
//
// Comma-separated steps, run in order once the boot script has started:
//   <ms>          wait that many milliseconds (e.g. 1500)
//   enter, back, up, down, left, right, esc, tab, delete, home, end
//   a .. z, digits, any single printable character, "space"
//   alt+x, shift+x, ctrl+x   modifiers, combinable (shift+alt+l)
//   touch:X:Y     tap at panel pixel (X, Y)

struct ScriptStep {
    uint32_t waitMs = 0;
    bool isTouch = false;
    int tx = 0, ty = 0;
    KeyEvent key;
};
static std::vector<ScriptStep> g_script;
static size_t g_scriptPos = 0;
static uint32_t g_scriptAt = 0;
static int g_touchReleaseIn = 0;

static bool parseStep(std::string tok, ScriptStep& out) {
    if (tok.empty()) return false;
    if (tok.find_first_not_of("0123456789") == std::string::npos) {
        out.waitMs = (uint32_t)atoi(tok.c_str());
        return true;
    }
    if (tok.rfind("touch:", 0) == 0) {
        out.isTouch = true;
        return sscanf(tok.c_str() + 6, "%d:%d", &out.tx, &out.ty) == 2;
    }
    bool alt = false, shift = false, ctrl = false;
    for (;;) {
        if (tok.size() > 4 && tok.rfind("alt+", 0) == 0) { alt = true; tok = tok.substr(4); }
        else if (tok.size() > 6 && tok.rfind("shift+", 0) == 0) { shift = true; tok = tok.substr(6); }
        else if (tok.size() > 5 && tok.rfind("ctrl+", 0) == 0) { ctrl = true; tok = tok.substr(5); }
        else break;
    }
    static const struct { const char* name; SpecialKey key; } specials[] = {
        {"enter", SpecialKey::ENTER}, {"back", SpecialKey::BACKSPACE}, {"backspace", SpecialKey::BACKSPACE},
        {"up", SpecialKey::UP}, {"down", SpecialKey::DOWN}, {"left", SpecialKey::LEFT},
        {"right", SpecialKey::RIGHT}, {"esc", SpecialKey::ESCAPE}, {"tab", SpecialKey::TAB},
        {"delete", SpecialKey::DELETE}, {"home", SpecialKey::HOME}, {"end", SpecialKey::END}};
    for (auto& s : specials) {
        if (tok == s.name) {
            out.key = KeyEvent::fromSpecial(s.key, shift, ctrl, alt);
            return true;
        }
    }
    if (tok == "space") tok = " ";
    if (tok == "comma") tok = ",";
    if (tok.size() != 1) return false;
    char c = tok[0];
    if (shift && c >= 'a' && c <= 'z') c = c - 'a' + 'A';
    out.key = KeyEvent::fromChar(c, shift, ctrl, alt);
    return true;
}

static void loadScript(const std::string& spec) {
    size_t start = 0;
    while (start <= spec.size()) {
        size_t comma = spec.find(',', start);
        std::string tok = spec.substr(start, comma == std::string::npos ? std::string::npos : comma - start);
        ScriptStep step;
        if (parseStep(tok, step)) g_script.push_back(step);
        else if (!tok.empty()) fprintf(stderr, "[sim] --keys: ignoring '%s'\n", tok.c_str());
        if (comma == std::string::npos) break;
        start = comma + 1;
    }
}

static void runScript() {
    if (g_touchReleaseIn > 0 && --g_touchReleaseIn == 0) {
        sim::setTouch(false, 0, 0);
    }
    while (g_scriptPos < g_script.size()) {
        if (int32_t(millis() - g_scriptAt) < 0) return;
        const ScriptStep& s = g_script[g_scriptPos++];
        if (s.waitMs) {
            g_scriptAt = millis() + s.waitMs;
        } else if (s.isTouch) {
            sim::setTouch(true, s.tx, s.ty);
            g_touchReleaseIn = 3;  // release a few passes later, as a tap
            g_scriptAt = millis() + 150;
            return;
        } else {
            sim::pushKey(s.key);
            g_scriptAt = millis() + 120;
            return;
        }
    }
}

// ---- setup / loop, mirroring src/main.cpp ---------------------------------

static void setup() {
    bootProfileMark("setup_start");
    ezcrypto::init();
    Serial.begin(921600);

    display = new Display();
    bool displayOk = display->init();
    bootProfileMark("display_init");
    boot_splash::show(display);

    keyboard = new Keyboard();
    bool keyboardOk = keyboard->init();
    touch = new Touch();
    touch->init();

    settings = new Settings();
    if (displayOk) settings->applyToDisplay(*display);
    if (keyboardOk) settings->applyToKeyboard(*keyboard);
    boot_splash::step(display);

    radio = new Radio();
    bool radioOk = radio->init();
    bootProfileMark("radio_init");
    gpsOk = GPS::instance().init();
    boot_splash::step(display);

    if (radioOk) {
        mesh = new MeshCore(*radio);
        if (mesh->init()) {
            char nodeIdStr[17];
            mesh->getIdentity().getFullId(nodeIdStr);
            Serial.printf("Node ID: %s (radio link: %s)\n", nodeIdStr, sim::radioLink().name());
            mesh->setNodeCallback([](const NodeInfo& node) { postNodeDiscoveredBus(node); });
            const Identity* id = &mesh->getIdentity();
            AsyncIO::setX25519Handler([id](const uint8_t* peer, uint8_t* out) {
                return id->calcSharedSecret(peer, out);
            });
        }
    }
    boot_splash::step(display);

    LittleFS.begin(true);
    bootProfileMark("littlefs_init");

    if (LuaRuntime::instance().init()) luaOk = true;
    bootProfileMark("lua_runtime");
    boot_splash::step(display);

    if (displayOk && keyboardOk && luaOk) {
        if (!LuaRuntime::instance().executeFile("$boot.lua")) {
            fprintf(stderr, "[sim] boot script failed\n");
        }
    } else {
        fprintf(stderr, "[sim] init failed: display=%d keyboard=%d lua=%d\n", displayOk, keyboardOk, luaOk);
    }
    g_scriptAt = millis();
}

// One pass of src/main.cpp's loop(). Returns how long the loop may wait
// before the next pass (ms).
static uint32_t loopPass() {
    static bool firstLoop = true;
    if (firstLoop) {
        firstLoop = false;
        bootProfileMark("main_loop");
        loop_pacer::begin();
        Radio::setIrqHook(loop_pacer::wakeFromIsr);
    }
    sim::serialPump();
    runScript();
    if (!sim::serialRx().empty()) loop_pacer::noteWork();
    RemoteControl::instance().update();
    if (gpsOk) GPS::instance().update();
    touch_bindings::update();
    sim::freertos_pump();
    sim::demo::tick();
    sim::radioPump();
    if (luaOk) LuaRuntime::instance().update();
    keyboard_bindings::poll();

    static uint32_t luaDueAt = 0;
    uint32_t wait = 16;
    if (luaOk) {
        bool work = loop_pacer::takeWork() || keyboard_bindings::pending() ||
                    MessageBus::instance().getPendingCount() > 0;
        if (work || int32_t(millis() - luaDueAt) >= 0) {
            uint32_t idleMs = LuaRuntime::instance().callGlobalFunctionIdleMs("main_loop");
            luaDueAt = millis() + idleMs;
        }
        int32_t untilLua = int32_t(luaDueAt - millis());
        uint32_t t = luaTimersMsUntilDue();
        if (MessageBus::instance().getPendingCount() > 0 || keyboard_bindings::pending() ||
            !sim::serialRx().empty()) {
            wait = 0;
        } else {
            if (untilLua < 0) untilLua = 0;
            wait = t < uint32_t(untilLua) ? t : uint32_t(untilLua);
        }
    } else if (mesh) {
        mesh->update();
    }
    if (g_loopDelayMs > wait) wait = g_loopDelayMs;

    // Write NVS back at most once a second while it changes.
    static uint32_t nvsAt = 0;
    if (sim_nvs::dirty() && millis() - nvsAt >= 1000) {
        nvsAt = millis();
        sim_nvs::save();
#ifdef __EMSCRIPTEN__
        EM_ASM(if (Module.simSync) Module.simSync(););
#endif
    }
    // Repaint the window and collect input (also runs onSdlEvent).
    if (lgfx::Panel_sdl::loop()) return UINT32_MAX;
    return wait > 16 ? 16 : wait;
}

static void finish() {
    const auto& cfg = sim::config();
    if (!cfg.luaAtExit.empty() && luaOk) {
        LuaRuntime::instance().executeString(cfg.luaAtExit.c_str(), "--lua");
        // Let the chunk's effects (screen pushes, deferred timers, redraws)
        // reach the frame: keep the loop running for a second of real time
        // (or --lua-wait MS).
        uint32_t until = millis() + cfg.luaWaitMs;
        while (int32_t(millis() - until) < 0) {
            uint32_t wait = loopPass();
            if (wait == UINT32_MAX) break;
            SDL_Delay(wait > 10 ? 10 : wait);
        }
    }
    if (!cfg.screenshot.empty()) {
        if (writeScreenshot(cfg.screenshot)) fprintf(stderr, "[sim] screenshot: %s\n", cfg.screenshot.c_str());
        else fprintf(stderr, "[sim] could not write %s\n", cfg.screenshot.c_str());
    }
    sim_nvs::save();
    sim::serialFlush();
}

// ---- arguments ----------------------------------------------------------------

static void usage() {
    fprintf(stderr,
            "usage: ezos-sim [options]\n"
            "  --size WxH        panel size in pixels (default 320x240)\n"
            "  --zoom N          integer window scale (default 2)\n"
            "  --data DIR        state directory: DIR/fs, DIR/sd, DIR/nvs.txt (default ./sim-data)\n"
            "  --fs-dir DIR      host directory for /fs (LittleFS)\n"
            "  --sd-dir DIR      host directory for /sd (SD card)\n"
            "  --nvs FILE        file backing NVS (prefs, identity)\n"
            "  --no-sd           boot without an SD card\n"
            "  --headless        no window (SDL dummy video driver)\n"
            "  --exit-after MS   quit after MS milliseconds\n"
            "  --screenshot F    write a BMP of the screen to F on exit\n"
            "  --lua CODE        run CODE just before the screenshot / exit\n"
            "  --lua-wait MS     keep running MS after --lua (default 1000)\n"
            "  --keys STEPS      scripted input, e.g. \"3000,down,enter,1000,back\"\n"
            "  --remote-pty LINK serve tools/remote on a PTY symlinked at LINK\n"
            "  --demo            fictional neighbours, #demo channel, GPS walk, battery cycle\n"
            "  --demo-speed N    run the demo world N times faster (1..20)\n");
}

static void parseArgs(int argc, char** argv) {
    auto& cfg = sim::config();
    std::string data = "sim-data";
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        auto next = [&]() -> std::string {
            if (i + 1 >= argc) { usage(); exit(2); }
            return argv[++i];
        };
        if (a == "--size") {
            std::string v = next();
            if (sscanf(v.c_str(), "%dx%d", &cfg.width, &cfg.height) != 2 || cfg.width < 64 || cfg.height < 64 ||
                cfg.width > 1024 || cfg.height > 1024) {
                fprintf(stderr, "--size: expected WxH between 64 and 1024, got %s\n", v.c_str());
                exit(2);
            }
        } else if (a == "--zoom") cfg.zoom = atoi(next().c_str());
        else if (a == "--data") data = next();
        else if (a == "--fs-dir") cfg.fsDir = next();
        else if (a == "--sd-dir") cfg.sdDir = next();
        else if (a == "--nvs") cfg.nvsPath = next();
        else if (a == "--no-sd") cfg.sdPresent = false;
        else if (a == "--headless") cfg.headless = true;
        else if (a == "--exit-after") cfg.exitAfterMs = (uint32_t)atol(next().c_str());
        else if (a == "--screenshot") cfg.screenshot = next();
        else if (a == "--lua") cfg.luaAtExit = next();
        else if (a == "--lua-wait") cfg.luaWaitMs = (uint32_t)atol(next().c_str());
        else if (a == "--keys") cfg.keys = next();
        else if (a == "--remote-pty") cfg.remotePty = next();
        else if (a == "--demo") sim::demo::enable();
        else if (a == "--demo-speed") sim::demo::setSpeed(atoi(next().c_str()));
        else if (a == "-h" || a == "--help") { usage(); exit(0); }
        else { fprintf(stderr, "unknown option %s\n", a.c_str()); usage(); exit(2); }
    }
    if (cfg.zoom < 1) cfg.zoom = 1;
    if (cfg.zoom > 6) cfg.zoom = 6;
    ::mkdir(data.c_str(), 0755);
    if (cfg.fsDir.empty()) cfg.fsDir = data + "/fs";
    if (cfg.sdDir.empty()) cfg.sdDir = data + "/sd";
    if (cfg.nvsPath.empty()) cfg.nvsPath = data + "/nvs.txt";
}

static void initSdl() {
    if (sim::config().headless) setenv("SDL_VIDEODRIVER", "dummy", 1);
#ifdef __EMSCRIPTEN__
    // Panel_sdl asks for an accelerated renderer, which in a browser means
    // WebGL. Browsers without WebGL (GPU blocklisted, no software GL
    // fallback) then get no renderer at all and the canvas stays black
    // while the firmware runs. SDL's software renderer draws through a 2D
    // canvas, which every browser has; at 320x240 it costs next to nothing.
    SDL_SetHint(SDL_HINT_RENDER_DRIVER, "software");
#endif
    lgfx::Panel_sdl::setup();
    // Panel_sdl rotates and rescales the window on bare r / l / 1..6 unless
    // a shortcut modifier is set; require a chord nobody types.
    lgfx::Panel_sdl::setShortcutKeymod((SDL_Keymod)(KMOD_LCTRL | KMOD_LALT | KMOD_LGUI | KMOD_LSHIFT));
    SDL_AddEventWatch(onSdlEvent, nullptr);
}

#ifdef __EMSCRIPTEN__

// Browser build. sim_web.js-side code (web/shell.html) mounts IDBFS at
// /sim/idb, loads it, then calls main() with the URL's options.
static void webFrame() {
    static uint32_t nextAt = 0;
    if (int32_t(millis() - nextAt) < 0) return;
    uint32_t wait = loopPass();
    // Run extra passes while there is work, within a frame budget, so
    // bursty input does not wait for the next animation frame.
    uint32_t start = millis();
    while (wait == 0 && millis() - start < 8) wait = loopPass();
    nextAt = millis() + (wait == UINT32_MAX ? 0 : (wait > 4 ? wait - 4 : 0));
}

// Lets the page inject a key without going through SDL (on-screen keys).
extern "C" EMSCRIPTEN_KEEPALIVE void sim_web_key(int ch, int special, int shift, int alt) {
    if (special) sim::pushKey(KeyEvent::fromSpecial((SpecialKey)special, shift, false, alt));
    else sim::pushKey(KeyEvent::fromChar((char)ch, shift, false, alt));
}

// Lets the page run a Lua chunk after boot (the docs site's ?screen= deep
// link). Returns 1 when the chunk ran without error.
extern "C" EMSCRIPTEN_KEEPALIVE int sim_web_lua(const char* code) {
    if (!luaOk || !code) return 0;
    return LuaRuntime::instance().executeString(code, "web") ? 1 : 0;
}

// Demo world controls for the page: 0 pause, 1 resume, 2 speed=arg,
// 3 busy=arg, 4 the demo contact sends a DM.
extern "C" EMSCRIPTEN_KEEPALIVE void sim_web_demo(int cmd, int arg) {
    switch (cmd) {
        case 0: sim::demo::setPaused(true); break;
        case 1: sim::demo::setPaused(false); break;
        case 2: sim::demo::setSpeed(arg); break;
        case 3: sim::demo::setBusy(arg != 0); break;
        case 4: sim::demo::pokeDm(); break;
    }
}

int main(int argc, char** argv) {
    parseArgs(argc, argv);
    sim_nvs::load(sim::config().nvsPath);
    initSdl();
    loadScript(sim::config().keys);
    setup();
    emscripten_set_main_loop(webFrame, 0, 1);
    return 0;
}

#else

int main(int argc, char** argv) {
    parseArgs(argc, argv);
    const auto& cfg = sim::config();
    sim_nvs::load(cfg.nvsPath);
    if (!cfg.remotePty.empty()) {
        std::string pty = sim::serialOpenPty(cfg.remotePty);
        if (pty.empty()) {
            fprintf(stderr, "[sim] could not open a PTY for --remote-pty\n");
            return 1;
        }
        fprintf(stderr, "[sim] remote control: python tools/remote/ez_remote.py %s\n", cfg.remotePty.c_str());
    }
    initSdl();
    loadScript(cfg.keys);
    setup();
    for (;;) {
        uint32_t wait = loopPass();
        if (wait == UINT32_MAX) break;  // window closed
        if (cfg.exitAfterMs && millis() >= cfg.exitAfterMs) break;
        if (wait) SDL_Delay(wait);
    }
    finish();
    lgfx::Panel_sdl::close();
    return 0;
}

#endif
