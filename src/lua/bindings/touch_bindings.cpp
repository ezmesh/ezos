// ez.touch module bindings
//
// Wraps the GT911 capacitive driver. Two ways to consume input:
//
//   1) Pull model -- ez.touch.read() returns the array of points
//      currently down. Useful for a per-frame redraw loop that wants
//      a snapshot.
//
//   2) Push model -- subscribe to the bus topics:
//        touch/down { id, x, y, size }
//        touch/move { id, x, y, size }
//        touch/up   { id, x, y }
//      ez.touch.update() (called by the main loop) tracks the prior
//      frame's points and synthesises down/move/up so consumers don't
//      have to diff snapshots themselves.
//
// All coordinates are in raw panel pixels (0..319 X, 0..239 Y) before
// any rotation is applied. Display rotation is a Lua-side concern.

#include "touch_bindings.h"
#include "../lua_bindings.h"
#include "../../hardware/touch.h"
#include "bus_bindings.h"

#include <Arduino.h>
#include <string.h>

// @module ez.touch
// @brief Capacitive touchscreen access (GT911 on T-Deck Plus)
// @description
// Reports active contact points and dispatches touch/down, touch/move,
// and touch/up events on the global message bus. Up to 5 simultaneous
// points are supported. The hardware is the Goodix GT911 sitting on
// the same I2C bus as the keyboard at address 0x5D.
// @end

// External global, defined in main.cpp
extern Touch* touch;

namespace {
    // Per-track state from the previous update() poll. The GT911
    // assigns a stable track id (0..15) to a contact for the duration
    // of the touch, so we use that as the dictionary key. -1 means
    // "no contact tracked in this slot".
    struct TrackState {
        int      id   = -1;
        uint16_t x    = 0;
        uint16_t y    = 0;
        uint16_t size = 0;
    };
    constexpr size_t MAX_TRACKED = 8;   // a few more than the panel's 5
    TrackState g_prev[MAX_TRACKED];

    // Hardware-defect fallback for a dead or ghost-touching digitizer.
    // While false, update() and read() discard every sample.
    bool g_enabled = true;

    // Set by ez.touch.set_sleep(): the UI wants the controller asleep
    // (panel off). A disabled touchscreen (g_enabled false) sleeps too.
    bool g_sleepWanted = false;

    // Poll gating. The GT911 raises INT for every new sample, so the I2C
    // status read (0.6 ms) is only made when INT fired, while a contact
    // is tracked or shortly after one, and otherwise at a slow safety
    // rate. An unread sample stays latched in the controller, so a missed
    // INT delays a touch by at most kSafetyPollMs and never drops it.
    constexpr uint32_t kSafetyPollMs = 100;
    constexpr uint32_t kActiveHoldMs = 250;
    uint32_t g_lastPollMs = 0;
    uint32_t g_lastSampleMs = 0;
    bool g_everSampled = false;
    // Diagnostics for ez.touch.stats().
    uint32_t g_polls = 0;         // I2C status reads made by update()
    uint32_t g_samples = 0;       // polls that returned a fresh sample
    uint32_t g_safetySamples = 0; // samples found without INT having fired

    // Apply the wanted sleep state to the controller.
    void applySleep() {
        if (touch == nullptr || !touch->ready()) return;
        bool want = g_sleepWanted || !g_enabled;
        if (want && !touch->asleep()) {
            for (size_t s = 0; s < MAX_TRACKED; ++s) g_prev[s].id = -1;
            touch->sleep();
        } else if (!want && touch->asleep()) {
            touch->wake();
        }
    }

    void postPoint(const char* topic, const Touch::Point& p) {
        MessageBus::instance().postTable(topic, [p](lua_State* L) {
            lua_createtable(L, 0, 4);
            lua_pushinteger(L, p.id);
            lua_setfield(L, -2, "id");
            lua_pushinteger(L, p.x);
            lua_setfield(L, -2, "x");
            lua_pushinteger(L, p.y);
            lua_setfield(L, -2, "y");
            lua_pushinteger(L, p.size);
            lua_setfield(L, -2, "size");
        });
    }

    void postUp(int id, uint16_t x, uint16_t y) {
        MessageBus::instance().postTable("touch/up", [id, x, y](lua_State* L) {
            lua_createtable(L, 0, 3);
            lua_pushinteger(L, id);
            lua_setfield(L, -2, "id");
            lua_pushinteger(L, x);
            lua_setfield(L, -2, "x");
            lua_pushinteger(L, y);
            lua_setfield(L, -2, "y");
        });
    }
}

namespace touch_bindings {

void update() {
    if (touch == nullptr || !touch->ready()) return;

    // Only act on frames where the GT911 says "fresh sample
    // available" -- read() returns -1 in any other case. Without
    // this, polls between the controller's sample commits would
    // process zero points and emit phantom touch/up events while a
    // finger was still pressed, chopping a single drag into a long
    // sequence of rapid down/up pairs.
    if (touch->asleep()) {
        // Completes a wake once the controller has settled; no I2C
        // traffic while it sleeps.
        touch->service();
        // A sleep request that arrived while the wake was still settling
        // could not be carried out then; do it now that the wake is done.
        if (!touch->asleep()) applySleep();
        return;
    }
    const uint32_t now = millis();
    const bool irq = touch->takeIrq();
    bool tracking = false;
    for (size_t s = 0; s < MAX_TRACKED; ++s) {
        if (g_prev[s].id >= 0) { tracking = true; break; }
    }
    const bool recent = g_everSampled && now - g_lastSampleMs < kActiveHoldMs;
    if (!irq && !tracking && !recent && now - g_lastPollMs < kSafetyPollMs) return;
    g_lastPollMs = now;
    g_polls++;

    Touch::Point pts[Touch::MAX_POINTS];
    int n = touch->read(pts);
    if (n < 0) return;
    g_samples++;
    if (!irq && !tracking && !recent) g_safetySamples++;
    g_lastSampleMs = now;
    g_everSampled = true;

    if (!g_enabled) {
        // Keep reading so the controller's sample-ready flag is cleared,
        // but publish nothing. Tracks are dropped without a touch/up so a
        // contact in progress can't complete as a tap.
        for (size_t s = 0; s < MAX_TRACKED; ++s) g_prev[s].id = -1;
        return;
    }

    // Build a mask of which previous tracks are still alive.
    bool seen[MAX_TRACKED] = {false};

    for (int i = 0; i < n; ++i) {
        const Touch::Point& p = pts[i];

        // Find the slot for this id (existing or new).
        size_t slot = MAX_TRACKED;
        for (size_t s = 0; s < MAX_TRACKED; ++s) {
            if (g_prev[s].id == p.id) { slot = s; break; }
        }
        if (slot == MAX_TRACKED) {
            for (size_t s = 0; s < MAX_TRACKED; ++s) {
                if (g_prev[s].id < 0) { slot = s; break; }
            }
        }
        if (slot == MAX_TRACKED) continue;   // no room; drop the event

        if (g_prev[slot].id != p.id) {
            // New contact -- emit down.
            postPoint("touch/down", p);
        } else if (g_prev[slot].x != p.x || g_prev[slot].y != p.y) {
            // Same finger, moved.
            postPoint("touch/move", p);
        }
        g_prev[slot].id   = p.id;
        g_prev[slot].x    = p.x;
        g_prev[slot].y    = p.y;
        g_prev[slot].size = p.size;
        seen[slot]        = true;
    }

    // Fire touch/up for any track that was active last frame but
    // didn't reappear this frame.
    for (size_t s = 0; s < MAX_TRACKED; ++s) {
        if (g_prev[s].id >= 0 && !seen[s]) {
            postUp(g_prev[s].id, g_prev[s].x, g_prev[s].y);
            g_prev[s].id = -1;
        }
    }
}

}  // namespace touch_bindings

// @lua ez.touch.is_initialized() -> boolean
// @brief True if the GT911 came up at boot
// @description Returns false if the touch controller failed to ACK on
// I2C at startup. The OS still works without touch -- keyboard and
// trackball remain primary inputs -- but ez.touch.read() will always
// return an empty list.
// @return true if touch hardware is ready
// @example
// if not ez.touch.is_initialized() then ez.log("no touch") end
// @end
LUA_FUNCTION(l_touch_is_initialized) {
    lua_pushboolean(L, touch != nullptr && touch->ready());
    return 1;
}

// @lua ez.touch.product_id() -> string
// @brief 4-byte ASCII product id reported by the GT911
// @description Reads the GT911's PRODUCT_ID register (0x8140). On a
// healthy panel this returns "911" -- a different string suggests a
// damaged controller or a non-GT911 part on the same I2C address.
// @return Product id string, or "" if uninitialised
// @example
// print(ez.touch.product_id())   -- "911"
// @end
LUA_FUNCTION(l_touch_product_id) {
    if (touch && touch->ready()) {
        lua_pushstring(L, touch->productId());
    } else {
        lua_pushstring(L, "");
    }
    return 1;
}

// @lua ez.touch.firmware_version() -> integer
// @brief GT911 firmware revision
// @description 16-bit value from register 0x8144. Useful for a
// diagnostics page; not interesting at runtime.
// @return Firmware version, or 0 if uninitialised
// @example
// print(string.format("%04X", ez.touch.firmware_version()))
// @end
LUA_FUNCTION(l_touch_firmware_version) {
    if (touch && touch->ready()) {
        lua_pushinteger(L, touch->firmwareVersion());
    } else {
        lua_pushinteger(L, 0);
    }
    return 1;
}

// @lua ez.touch.set_enabled(enabled) -> nil
// @brief Accept or ignore the touchscreen
// @description Hardware-defect fallback for a dead or ghost-touching
// digitizer. While disabled no touch/down, touch/move or touch/up events
// are published and ez.touch.read() returns an empty table. Contacts in
// progress are dropped without a touch/up. Persisted by the Lua
// accessibility service under the `touch_off` pref.
// @param enabled  false to ignore the touchscreen
// @example
// ez.touch.set_enabled(false)
// @end
LUA_FUNCTION(l_touch_set_enabled) {
    LUA_CHECK_ARGC(L, 1);
    g_enabled = lua_toboolean(L, 1);
    if (!g_enabled) {
        for (size_t s = 0; s < MAX_TRACKED; ++s) g_prev[s].id = -1;
    }
    // A disabled touchscreen has nothing to scan for: keep the controller
    // asleep (about 3 mA) until touch is enabled again.
    applySleep();
    return 0;
}

// @lua ez.touch.set_sleep(sleep) -> boolean
// @brief Put the touch controller to sleep or wake it
// @description Called by ezui.screen when the panel turns off and on.
// Asleep, the GT911 stops scanning (about 3 mA less) and a touch neither
// produces events nor wakes the device; keys and the trackball do. Waking
// takes about 50 ms, after which touch events resume. A touchscreen
// disabled with ez.touch.set_enabled(false) stays asleep regardless.
// @param sleep  true to sleep, false to wake
// @return true when the controller is now asleep (or waking was not needed)
// @example
// ez.touch.set_sleep(true)   -- panel off
// ez.touch.set_sleep(false)  -- panel back on
// @end
LUA_FUNCTION(l_touch_set_sleep) {
    LUA_CHECK_ARGC(L, 1);
    g_sleepWanted = lua_toboolean(L, 1);
    applySleep();
    lua_pushboolean(L, touch != nullptr && touch->ready() && touch->asleep());
    return 1;
}

// @lua ez.touch.stats() -> table
// @brief Touch controller state and poll counters (diagnostics)
// @description `asleep` is true while the controller sleeps or is still
// waking. `irqs` counts INT interrupts, `polls` the I2C status reads made
// by the main loop, `samples` the polls that returned touch data and
// `safety_samples` the samples found by the 100 ms safety poll without an
// interrupt (should stay near 0; a growing number means INT is not
// arriving). `wake_retries` / `wake_failures` count wakes that needed a
// second pulse or after which the controller did not answer.
// @return { asleep, enabled, irqs, polls, samples, safety_samples, wake_retries, wake_failures, int_idle }
// @example
// local s = ez.touch.stats()
// print(s.asleep, s.irqs, s.polls)
// @end
LUA_FUNCTION(l_touch_stats) {
    lua_createtable(L, 0, 9);
    const bool ok = touch != nullptr && touch->ready();
    lua_pushboolean(L, ok && touch->asleep());            lua_setfield(L, -2, "asleep");
    lua_pushboolean(L, g_enabled);                        lua_setfield(L, -2, "enabled");
    lua_pushinteger(L, ok ? touch->irqCount() : 0);       lua_setfield(L, -2, "irqs");
    lua_pushinteger(L, g_polls);                          lua_setfield(L, -2, "polls");
    lua_pushinteger(L, g_samples);                        lua_setfield(L, -2, "samples");
    lua_pushinteger(L, g_safetySamples);                  lua_setfield(L, -2, "safety_samples");
    lua_pushinteger(L, ok ? touch->wakeRetries() : 0);    lua_setfield(L, -2, "wake_retries");
    lua_pushinteger(L, ok ? touch->wakeFailures() : 0);   lua_setfield(L, -2, "wake_failures");
    lua_pushinteger(L, ok ? touch->intIdleLevel() : 0);   lua_setfield(L, -2, "int_idle");
    return 1;
}

// @lua ez.touch.is_enabled() -> boolean
// @brief Whether touch input is currently accepted
// @return false when ez.touch.set_enabled(false) is in effect
// @example
// if not ez.touch.is_enabled() then ez.log("touch off") end
// @end
LUA_FUNCTION(l_touch_is_enabled) {
    lua_pushboolean(L, g_enabled);
    return 1;
}

// @lua ez.touch.read() -> table
// @brief Snapshot of currently-pressed contact points
// @description Polls the GT911 once and returns an array of points,
// each `{ id, x, y, size }`. Returns an empty array when nothing is
// pressed or when touch is unavailable. Coordinates are panel-native
// pixels (0..319 X, 0..239 Y); apply your own rotation if needed.
//
// This is a "pull-style" API. For event-driven use, subscribe to the
// touch/down, touch/move, and touch/up topics on the global bus
// instead -- ez.touch.update() (called by the main loop) synthesises
// those from the same poll.
// @return Array of point tables; #points <= 5
// @example
// local pts = ez.touch.read()
// for _, p in ipairs(pts) do
//   print(p.id, p.x, p.y, p.size)
// end
// @end
LUA_FUNCTION(l_touch_read) {
    if (touch == nullptr || !touch->ready() || !g_enabled || touch->asleep()) {
        lua_createtable(L, 0, 0);
        return 1;
    }
    Touch::Point pts[Touch::MAX_POINTS];
    // read() returns -1 when no fresh sample is queued.
    int got = touch->read(pts);
    uint8_t n = got > 0 ? uint8_t(got) : 0;
    lua_createtable(L, n, 0);
    for (uint8_t i = 0; i < n; ++i) {
        lua_createtable(L, 0, 4);
        lua_pushinteger(L, pts[i].id);   lua_setfield(L, -2, "id");
        lua_pushinteger(L, pts[i].x);    lua_setfield(L, -2, "x");
        lua_pushinteger(L, pts[i].y);    lua_setfield(L, -2, "y");
        lua_pushinteger(L, pts[i].size); lua_setfield(L, -2, "size");
        lua_rawseti(L, -2, i + 1);
    }
    return 1;
}

// @bus touch/down
// @brief Posted when a finger first contacts the panel
// @payload { id: integer, x: integer, y: integer, size: integer }

// @bus touch/move
// @brief Posted when a tracked finger moves
// @payload { id: integer, x: integer, y: integer, size: integer }

// @bus touch/up
// @brief Posted when a finger lifts off the panel
// @payload { id: integer, x: integer, y: integer }

static const luaL_Reg touch_funcs[] = {
    {"is_initialized",   l_touch_is_initialized},
    {"product_id",       l_touch_product_id},
    {"firmware_version", l_touch_firmware_version},
    {"read",             l_touch_read},
    {"set_enabled",      l_touch_set_enabled},
    {"is_enabled",       l_touch_is_enabled},
    {"set_sleep",        l_touch_set_sleep},
    {"stats",            l_touch_stats},
    {nullptr, nullptr}
};

namespace touch_bindings {
void registerBindings(lua_State* L) {
    lua_register_module(L, "touch", touch_funcs);
    Serial.println("[LuaRuntime] Registered ez.touch");
}
}
