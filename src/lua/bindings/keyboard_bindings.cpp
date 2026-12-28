// ez.keyboard module bindings
// Provides keyboard input functions

#include "../lua_bindings.h"
#include "../../hardware/keyboard.h"
#include <strings.h>

// @module ez.keyboard
// @brief Physical keyboard and trackball input handling
// @description
// Reads input from the T-Deck's QWERTY keyboard and trackball. Supports
// key events with modifiers (shift, ctrl, alt, fn), special keys (arrows,
// enter, escape), and trackball movement/click. The keyboard is polled
// during the main loop; use read() to get pending key events.
// @end

// External reference to the global keyboard instance
extern Keyboard* keyboard;

#include "keyboard_bindings.h"

// Events read by poll() ahead of Lua. A full queue stops poll() from
// reading more, so the driver's own queue holds the rest.
static constexpr size_t kPrefetchSize = 16;
static KeyEvent s_prefetch[kPrefetchSize];
static size_t s_head = 0, s_tail = 0;
// True when poll() has read the driver since the last ez.keyboard.read()
// found the queue empty. read() then returns nil instead of scanning the
// matrix over I2C a second time in the same pass.
static bool s_polled = false;

static bool prefetchPop(KeyEvent& out) {
    if (s_tail == s_head) return false;
    out = s_prefetch[s_tail];
    s_tail = (s_tail + 1) % kPrefetchSize;
    return true;
}

namespace keyboard_bindings {

void poll() {
    if (!keyboard) return;
    s_polled = true;
    // Drain the driver: one scan can produce several edges (chords).
    for (;;) {
        size_t next = (s_head + 1) % kPrefetchSize;
        if (next == s_tail) return;
        KeyEvent key = keyboard->read();
        if (!key.valid) return;
        s_prefetch[s_head] = key;
        s_head = next;
    }
}

bool pending() { return s_tail != s_head; }

}  // namespace keyboard_bindings

// Helper to push a KeyEvent as a Lua table
static void pushKeyEvent(lua_State* L, KeyEvent key) {
    lua_newtable(L);

    // Character (as string)
    if (key.character != 0) {
        char str[2] = {key.character, '\0'};
        lua_pushstring(L, str);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, -2, "character");

    // Special key name
    const char* specialName = nullptr;
    switch (key.special) {
        case SpecialKey::NONE:      break;
        case SpecialKey::UP:        specialName = "UP"; break;
        case SpecialKey::DOWN:      specialName = "DOWN"; break;
        case SpecialKey::LEFT:      specialName = "LEFT"; break;
        case SpecialKey::RIGHT:     specialName = "RIGHT"; break;
        case SpecialKey::ENTER:     specialName = "ENTER"; break;
        case SpecialKey::ESCAPE:    specialName = "ESCAPE"; break;
        case SpecialKey::TAB:       specialName = "TAB"; break;
        case SpecialKey::BACKSPACE: specialName = "BACKSPACE"; break;
        case SpecialKey::DELETE:    specialName = "DELETE"; break;
        case SpecialKey::HOME:      specialName = "HOME"; break;
        case SpecialKey::END:       specialName = "END"; break;
        case SpecialKey::SHIFT:     specialName = "SHIFT"; break;
        case SpecialKey::CTRL:      specialName = "CTRL"; break;
        case SpecialKey::ALT:       specialName = "ALT"; break;
        case SpecialKey::FN:        specialName = "FN"; break;
        case SpecialKey::SPEAKER:   specialName = "SPEAKER"; break;
        case SpecialKey::MIC:       specialName = "MIC"; break;
    }
    if (specialName) {
        lua_pushstring(L, specialName);
    } else {
        lua_pushnil(L);
    }
    lua_setfield(L, -2, "special");

    // Modifier flags
    lua_pushboolean(L, key.shift);
    lua_setfield(L, -2, "shift");

    lua_pushboolean(L, key.ctrl);
    lua_setfield(L, -2, "ctrl");

    lua_pushboolean(L, key.alt);
    lua_setfield(L, -2, "alt");

    lua_pushboolean(L, key.fn);
    lua_setfield(L, -2, "fn");

    // Only present (true) on events synthesised by key repeat, so
    // handlers can tell a held key from separate taps.
    if (key.repeat) {
        lua_pushboolean(L, true);
        lua_setfield(L, -2, "repeat");
    }

    lua_pushboolean(L, key.valid);
    lua_setfield(L, -2, "valid");
}

// @lua ez.keyboard.available() -> boolean
// @brief Check if a key is waiting
// @description Non-blocking check if a key event is ready to be read. Use in
// your main loop to poll for input before calling read(). Returns true if at
// least one key event is queued.
// @return true if a key is available to read
// @example
// if ez.keyboard.available() then
//     local key = ez.keyboard.read()
//     if key.character then
//         print("Pressed:", key.character)
//     elseif key.special then
//         print("Special key:", key.special)
//     end
// end
// @end
LUA_FUNCTION(l_keyboard_available) {
    bool avail = keyboard && keyboard->available();
    lua_pushboolean(L, avail);
    return 1;
}

// @lua ez.keyboard.read() -> table
// @brief Read next key event (non-blocking)
// @description Returns the next key event from the queue. The returned table
// contains: character (string or nil), special (special key name or nil),
// modifier flags (shift, ctrl, alt, fn, valid), and `repeat = true` on
// events generated by key repeat while a key is held (absent for real
// presses). The matrix is scanned every 10 ms by a background task, so
// quick taps are queued even while a frame is being drawn. Returns nil if
// no key is waiting.
// @return Key event table with character, special, shift, ctrl, alt, fn, valid, repeat fields, or nil
// @example
// local key = ez.keyboard.read()
// if key then
//     if key.special == "ENTER" then
//         submit_form()
//     elseif key.character and key.ctrl then
//         -- Ctrl+key shortcut
//         handle_shortcut(key.character)
//     end
// end
// @end
LUA_FUNCTION(l_keyboard_read) {
    if (!keyboard) {
        lua_pushnil(L);
        return 1;
    }

    KeyEvent key;
    if (!prefetchPop(key)) {
        if (s_polled) {
            s_polled = false;
            lua_pushnil(L);
            return 1;
        }
        key = keyboard->read();
    }
    if (!key.valid) {
        lua_pushnil(L);
        return 1;
    }

    pushKeyEvent(L, key);
    return 1;
}

// @lua ez.keyboard.read_blocking(timeout_ms) -> table
// @brief Read key with optional timeout (blocking)
// @description Waits for a key press, blocking until a key is pressed or the
// timeout expires. Use for simple input prompts or games that need to wait
// for user input. A timeout of 0 means wait forever.
// @param timeout_ms Timeout in milliseconds (0 = wait forever)
// @return Key event table, or nil on timeout
// @example
// print("Press any key to continue...")
// local key = ez.keyboard.read_blocking(5000)  -- Wait up to 5 seconds
// if key then
//     print("You pressed a key!")
// else
//     print("Timeout - no key pressed")
// end
// @end
LUA_FUNCTION(l_keyboard_read_blocking) {
    uint32_t timeout = luaL_optintegerdefault(L, 1, 0);

    if (!keyboard) {
        lua_pushnil(L);
        return 1;
    }

    KeyEvent key;
    if (!prefetchPop(key)) key = keyboard->readBlocking(timeout);
    if (!key.valid) {
        lua_pushnil(L);
        return 1;
    }

    pushKeyEvent(L, key);
    return 1;
}

// @lua ez.keyboard.is_shift_held() -> boolean
// @brief Check if Shift is currently held
// @description Returns the current state of the Shift key. Use for modifier
// combinations or to check if text should be uppercase.
// @return true if Shift is currently held down
// @example
// if ez.keyboard.is_shift_held() then
//     print("Shift is held")
// end
// @end
LUA_FUNCTION(l_keyboard_is_shift_held) {
    bool held = keyboard && keyboard->isShiftHeld();
    lua_pushboolean(L, held);
    return 1;
}

// @lua ez.keyboard.is_ctrl_held() -> boolean
// @brief Check if Ctrl is currently held
// @description Returns the current state of the Control key. Use for keyboard
// shortcuts like Ctrl+C, Ctrl+V.
// @return true if Ctrl is currently held down
// @example
// if ez.keyboard.is_ctrl_held() then
//     print("Ctrl is held")
// end
// @end
LUA_FUNCTION(l_keyboard_is_ctrl_held) {
    bool held = keyboard && keyboard->isCtrlHeld();
    lua_pushboolean(L, held);
    return 1;
}

// @lua ez.keyboard.is_alt_held() -> boolean
// @brief Check if Alt is currently held
// @description Returns the current state of the Alt key. Use for alternate
// character input or keyboard shortcuts.
// @return true if Alt is currently held down
// @example
// if ez.keyboard.is_alt_held() then
//     print("Alt is held")
// end
// @end
LUA_FUNCTION(l_keyboard_is_alt_held) {
    bool held = keyboard && keyboard->isAltHeld();
    lua_pushboolean(L, held);
    return 1;
}

// @lua ez.keyboard.is_fn_held() -> boolean
// @brief Check if Fn is currently held
// @description Returns the current state of the Function key. The Fn key provides
// access to special characters and function key combinations.
// @return true if Fn is currently held down
// @example
// if ez.keyboard.is_fn_held() then
//     print("Fn is held - function layer active")
// end
// @end
LUA_FUNCTION(l_keyboard_is_fn_held) {
    bool held = keyboard && keyboard->isFnHeld();
    lua_pushboolean(L, held);
    return 1;
}

// @lua ez.keyboard.has_trackball() -> boolean
// @brief Check if device has trackball
// @description Checks if the T-Deck has a working trackball. The T-Deck Plus
// includes a trackball for navigation. Returns false if trackball is not
// detected or not available on this hardware variant.
// @return true if trackball is available
// @example
// if ez.keyboard.has_trackball() then
//     print("Use trackball to navigate")
// else
//     print("Use arrow keys to navigate")
// end
// @end
LUA_FUNCTION(l_keyboard_has_trackball) {
    bool has = keyboard && keyboard->hasTrackball();
    lua_pushboolean(L, has);
    return 1;
}

// @lua ez.keyboard.get_trackball_sensitivity() -> integer
// @brief Get trackball sensitivity level
// @description Returns the current trackball sensitivity. Higher values mean
// more movement events per physical rotation. Default is 2.
// @return Sensitivity value (1-10, higher = more sensitive)
// @example
// local sens = ez.keyboard.get_trackball_sensitivity()
// print("Trackball sensitivity:", sens)
// @end
LUA_FUNCTION(l_keyboard_get_trackball_sensitivity) {
    int sens = keyboard ? keyboard->getTrackballSensitivity() : 2;
    lua_pushinteger(L, sens);
    return 1;
}

// @lua ez.keyboard.set_trackball_sensitivity(value)
// @brief Set trackball sensitivity level
// @description Adjusts how responsive the trackball is. Higher values generate
// more movement events for the same physical rotation. Use lower values for
// precision, higher for faster cursor movement.
// @param value Sensitivity value (1-10, higher = more sensitive)
// @example
// ez.keyboard.set_trackball_sensitivity(3)  -- Slightly faster
// @end
LUA_FUNCTION(l_keyboard_set_trackball_sensitivity) {
    LUA_CHECK_ARGC(L, 1);
    int value = luaL_checkinteger(L, 1);
    if (keyboard) {
        keyboard->setTrackballSensitivity(value);
    }
    return 0;
}

// @lua ez.keyboard.get_trackball_mode() -> string
// @brief Get current trackball input mode
// @description Returns how the trackball is read. "polling" reads on-demand
// in the main loop. "interrupt" uses hardware interrupts for lower latency.
// @return "polling" or "interrupt"
// @example
// print("Trackball mode:", ez.keyboard.get_trackball_mode())
// @end
LUA_FUNCTION(l_keyboard_get_trackball_mode) {
    const char* mode = "polling";
    if (keyboard && keyboard->getTrackballMode() == TrackballMode::INTERRUPT_DRIVEN) {
        mode = "interrupt";
    }
    lua_pushstring(L, mode);
    return 1;
}

// @lua ez.keyboard.set_trackball_mode(mode)
// @brief Set trackball input mode
// @description Sets how the trackball is read. "interrupt" (the default)
// counts steps from GPIO interrupts and lets the processor light-sleep
// between them. "polling" samples the pins from a 1 ms timer instead; it
// is the fallback for boards whose trackball misbehaves with interrupts
// and costs more power: with the screen on the processor cannot
// light-sleep at all in this mode (measured: 0 % asleep, against about
// 70 % in interrupt mode), with the panel off the sampler rests.
// @param mode "polling" or "interrupt"
// @example
// ez.keyboard.set_trackball_mode("interrupt")  -- default, lowest power
// @end
LUA_FUNCTION(l_keyboard_set_trackball_mode) {
    LUA_CHECK_ARGC(L, 1);
    const char* modeStr = luaL_checkstring(L, 1);

    TrackballMode mode = TrackballMode::POLLING;
    if (strcmp(modeStr, "interrupt") == 0) {
        mode = TrackballMode::INTERRUPT_DRIVEN;
    } else if (strcmp(modeStr, "polling") != 0) {
        return luaL_error(L, "Invalid mode: %s (expected 'polling' or 'interrupt')", modeStr);
    }

    if (keyboard) {
        keyboard->setTrackballMode(mode);
    }
    return 0;
}

// @lua ez.keyboard.get_last_trackball_ms() -> integer
// @brief Get millis() of the most recent trackball event
// @description Returns the C++ millis() timestamp of the last UP / DOWN /
// LEFT / RIGHT or click event produced by the trackball. 0 if the
// trackball has not fired since boot. The touch bridge uses this to
// apply a brief deadzone at the bottom of the screen while the
// trackball is in active use -- the ball sits right under the
// touchscreen, and a finger sliding off the ball lands on the panel
// as a spurious touch/down.
// @return millis() of the last trackball event, or 0 if none yet
// @example
// local since = ez.system.millis() - ez.keyboard.get_last_trackball_ms()
// if since < 1500 then -- trackball was just active
// end
// @end
LUA_FUNCTION(l_keyboard_get_last_trackball_ms) {
    uint32_t ms = keyboard ? keyboard->getLastTrackballMs() : 0;
    lua_pushinteger(L, (lua_Integer)ms);
    return 1;
}

// @lua ez.keyboard.set_trackball_enabled(enabled) -> nil
// @brief Enable or disable the trackball (movement and click)
// @description Hardware-defect fallback for a broken or noisy trackball.
// While disabled the trackball produces no key events and does not count
// as wake activity; keyboard scanning and remote-injected keys keep
// working. Pending movement is discarded on every call. Persisted by the
// Lua accessibility service under the `tb_off` pref.
// @param enabled  false to ignore the trackball, true to use it
// @example
// ez.keyboard.set_trackball_enabled(false)
// @end
LUA_FUNCTION(l_keyboard_set_trackball_enabled) {
    LUA_CHECK_ARGC(L, 1);
    bool enabled = lua_toboolean(L, 1);
    if (keyboard) keyboard->setTrackballEnabled(enabled);
    return 0;
}

// @lua ez.keyboard.get_trackball_enabled() -> boolean
// @brief Whether trackball input is currently accepted
// @return false when set_trackball_enabled(false) is in effect
// @example
// if not ez.keyboard.get_trackball_enabled() then ez.log("tb off") end
// @end
LUA_FUNCTION(l_keyboard_get_trackball_enabled) {
    lua_pushboolean(L, keyboard ? keyboard->getTrackballEnabled() : false);
    return 1;
}

// @lua ez.keyboard.set_sticky_modifiers(enabled) -> nil
// @brief Enable one-shot (sticky) Shift / Alt / Sym
// @description When enabled, tapping a modifier on its own latches it for
// the next key press, so chords can be typed one key at a time. Tapping
// the same modifier again before another key clears the latch. Holding
// a modifier still chords normally. Raw matrix mode only. Persisted by
// the Lua accessibility service under the `sticky_mods` pref.
// @param enabled  true to latch modifiers, false for hold-only chords
// @example
// ez.keyboard.set_sticky_modifiers(true)
// @end
LUA_FUNCTION(l_keyboard_set_sticky_modifiers) {
    LUA_CHECK_ARGC(L, 1);
    bool enabled = lua_toboolean(L, 1);
    if (keyboard) keyboard->setStickyModifiers(enabled);
    return 0;
}

// @lua ez.keyboard.get_latched_modifiers() -> table
// @brief Modifiers currently latched by sticky-modifier mode
// @description Returns { shift = bool, alt = bool, sym = bool }. All false
// when sticky modifiers are off or nothing is latched. The status bar
// uses this to show which modifier the next key will carry.
// @return Table of latched modifier flags
// @example
// local m = ez.keyboard.get_latched_modifiers()
// if m.alt then ez.log("Alt latched") end
// @end
LUA_FUNCTION(l_keyboard_get_latched_modifiers) {
    uint8_t m = keyboard ? keyboard->getLatchedModifiers() : 0;
    lua_createtable(L, 0, 3);
    lua_pushboolean(L, (m & 1) != 0);
    lua_setfield(L, -2, "shift");
    lua_pushboolean(L, (m & 2) != 0);
    lua_setfield(L, -2, "alt");
    lua_pushboolean(L, (m & 4) != 0);
    lua_setfield(L, -2, "sym");
    return 1;
}

// @lua ez.keyboard.get_backlight() -> integer
// @brief Get current keyboard backlight level
// @description Returns the current keyboard backlight brightness. The T-Deck has
// illuminated keys for use in low-light conditions.
// @return Backlight level (0-255, 0 = off, 255 = maximum brightness)
// @example
// local level = ez.keyboard.get_backlight()
// print("Backlight:", level)
// @end
LUA_FUNCTION(l_keyboard_get_backlight) {
    int level = keyboard ? keyboard->getBacklight() : 0;
    lua_pushinteger(L, level);
    return 1;
}

// @lua ez.keyboard.set_backlight(level)
// @brief Set keyboard backlight brightness
// @description Sets the keyboard backlight brightness. Higher values use more
// power. Set to 0 to turn off completely for battery saving.
// @param level Brightness level (0-255, 0 = off, 255 = max)
// @example
// ez.keyboard.set_backlight(128)  -- Half brightness
// ez.keyboard.set_backlight(0)    -- Turn off to save battery
// @end
LUA_FUNCTION(l_keyboard_set_backlight) {
    LUA_CHECK_ARGC(L, 1);
    int level = luaL_checkinteger(L, 1);
    if (level < 0) level = 0;
    if (level > 255) level = 255;
    if (keyboard) {
        keyboard->setBacklight(level);
    }
    return 0;
}

// @lua ez.keyboard.get_repeat_enabled() -> boolean
// @brief Check if key repeat is enabled
// @description Returns whether holding a key generates repeated key events.
// When enabled, holding a key generates events after an initial delay.
// @return true if key repeat is enabled
// @example
// if ez.keyboard.get_repeat_enabled() then
//     print("Key repeat is on")
// end
// @end
LUA_FUNCTION(l_keyboard_get_repeat_enabled) {
    bool enabled = keyboard && keyboard->getKeyRepeatEnabled();
    lua_pushboolean(L, enabled);
    return 1;
}

// @lua ez.keyboard.set_repeat_enabled(enabled)
// @brief Enable or disable key repeat
// @description Controls whether holding a key generates repeated key events.
// Useful for text editing and games. Disable for applications where only
// single presses should register.
// @param enabled true to enable, false to disable
// @example
// ez.keyboard.set_repeat_enabled(false)  -- Single press only
// @end
LUA_FUNCTION(l_keyboard_set_repeat_enabled) {
    LUA_CHECK_ARGC(L, 1);
    bool enabled = lua_toboolean(L, 1);
    if (keyboard) {
        keyboard->setKeyRepeatEnabled(enabled);
    }
    return 0;
}

// @lua ez.keyboard.get_repeat_delay() -> integer
// @brief Get initial delay before key repeat starts
// @description Returns how long a key must be held before repeat begins.
// Default is 400ms. Shorter delays make repeat start faster.
// @return Delay in milliseconds
// @example
// print("Repeat delay:", ez.keyboard.get_repeat_delay(), "ms")
// @end
LUA_FUNCTION(l_keyboard_get_repeat_delay) {
    int delay = keyboard ? keyboard->getKeyRepeatDelay() : 400;
    lua_pushinteger(L, delay);
    return 1;
}

// @lua ez.keyboard.set_repeat_delay(delay_ms)
// @brief Set initial delay before key repeat starts
// @description Sets how long a key must be held before repeat begins. Clamped
// to 50-2000ms range.
// @param delay_ms Delay in milliseconds (50-2000, default 400)
// @example
// ez.keyboard.set_repeat_delay(300)  -- Faster repeat start
// @end
LUA_FUNCTION(l_keyboard_set_repeat_delay) {
    LUA_CHECK_ARGC(L, 1);
    int delay = luaL_checkinteger(L, 1);
    if (delay < 50) delay = 50;
    if (delay > 2000) delay = 2000;
    if (keyboard) {
        keyboard->setKeyRepeatDelay(delay);
    }
    return 0;
}

// @lua ez.keyboard.get_repeat_rate() -> integer
// @brief Get key repeat rate (interval between repeats)
// @description Returns the interval between repeated key events while holding
// a key. Default is 50ms (20 repeats/second).
// @return Interval in milliseconds between repeat events
// @example
// print("Repeat rate:", ez.keyboard.get_repeat_rate(), "ms")
// @end
LUA_FUNCTION(l_keyboard_get_repeat_rate) {
    int rate = keyboard ? keyboard->getKeyRepeatRate() : 50;
    lua_pushinteger(L, rate);
    return 1;
}

// @lua ez.keyboard.set_repeat_rate(rate_ms)
// @brief Set key repeat rate (interval between repeats)
// @description Sets how fast keys repeat while held. Lower values = faster repeat.
// Clamped to 10-500ms range.
// @param rate_ms Interval in milliseconds (10-500, default 50)
// @example
// ez.keyboard.set_repeat_rate(30)  -- Faster repeat
// @end
LUA_FUNCTION(l_keyboard_set_repeat_rate) {
    LUA_CHECK_ARGC(L, 1);
    int rate = luaL_checkinteger(L, 1);
    if (rate < 10) rate = 10;
    if (rate > 500) rate = 500;
    if (keyboard) {
        keyboard->setKeyRepeatRate(rate);
    }
    return 0;
}


// @lua ez.keyboard.engage_raw() -> boolean
// @brief Switch the keyboard controller into raw-matrix mode
// @description The T-Deck keyboard is only supported in raw mode: the host
// derives key events from the key matrix. boot.lua calls this (with retries,
// since the controller can NAK it shortly after cold boot). Until it succeeds
// ez.keyboard.read() returns trackball events only.
// @return true if the controller accepted the command
// @example
// ez.keyboard.engage_raw()
// local matrix = ez.keyboard.read_raw_matrix()
// @end
LUA_FUNCTION(l_keyboard_engage_raw) {
    lua_pushboolean(L, keyboard && keyboard->engageRaw());
    return 1;
}

// @lua ez.keyboard.is_raw() -> boolean
// @brief Whether raw-matrix scanning is active
// @return true once engage_raw() has succeeded
// @example
// print(ez.keyboard.is_raw())
// @end
LUA_FUNCTION(l_keyboard_is_raw) {
    lua_pushboolean(L, keyboard && keyboard->isRawEngaged());
    return 1;
}

// @lua ez.keyboard.set_key_map(entries) -> integer
// @brief Remap surviving physical keys to stand in for dead ones
// @description Replaces the physical-key remap table. Each entry names the
// surviving key by a character printed on it (either layer, case-insensitive)
// and what it should produce: "ENTER", "BACK", "SHIFT", "ALT", "SYM" or a
// single printable character. The remap is applied inside the matrix scan,
// before layer and character translation, so a dead Shift, Alt or Sym is
// recovered properly. A modifier entry latches that modifier one-shot for the
// next key press (press again to clear). An empty table clears the remap.
// @param entries Array of { src = "x", dst = "ENTER" } tables (at most 32)
// @return Number of entries accepted
// @example
// ez.keyboard.set_key_map({ { src = "$", dst = "ENTER" }, { src = "z", dst = "ALT" } })
// @end
LUA_FUNCTION(l_keyboard_set_key_map) {
    luaL_checktype(L, 1, LUA_TTABLE);
    if (!keyboard) { lua_pushinteger(L, 0); return 1; }
    keyboard->clearKeyMap();
    int accepted = 0;
    int n = (int)lua_rawlen(L, 1);
    for (int i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        if (lua_istable(L, -1)) {
            lua_getfield(L, -1, "src");
            lua_getfield(L, -2, "dst");
            size_t sl = 0, dl = 0;
            const char* src = lua_isstring(L, -2) ? lua_tolstring(L, -2, &sl) : nullptr;
            const char* dst = lua_isstring(L, -1) ? lua_tolstring(L, -1, &dl) : nullptr;
            if (src && dst && sl == 1 && dl > 0) {
                KeyRemap::Kind kind = KeyRemap::CHAR;
                char ch = 0;
                bool ok = true;
                if (!strcasecmp(dst, "ENTER")) kind = KeyRemap::ENTER;
                else if (!strcasecmp(dst, "BACK")) kind = KeyRemap::BACK;
                else if (!strcasecmp(dst, "SHIFT")) kind = KeyRemap::SHIFT;
                else if (!strcasecmp(dst, "ALT")) kind = KeyRemap::ALT;
                else if (!strcasecmp(dst, "SYM")) kind = KeyRemap::SYM;
                else if (dl == 1 && dst[0] >= 0x20 && dst[0] < 0x7F) ch = dst[0];
                else ok = false;
                if (ok && keyboard->addKeyRemap(src[0], kind, ch)) accepted++;
            }
            lua_pop(L, 2);
        }
        lua_pop(L, 1);
    }
    lua_pushinteger(L, accepted);
    return 1;
}

// @lua ez.keyboard.set_input_guard(enabled)
// @brief Enable or disable the keyboard fault filter
// @description When enabled, a key that chatters (more than 8 presses in one
// second) is ignored for 30 seconds and a key held longer than 10 seconds
// stops auto-repeating. Enabling or disabling also clears the fault state.
// The trackball is not guarded; it has its own enable switch.
// @param enabled true to filter faulty keys
// @example
// ez.keyboard.set_input_guard(true)
// @end
LUA_FUNCTION(l_keyboard_set_input_guard) {
    LUA_CHECK_ARGC(L, 1);
    if (keyboard) keyboard->setInputGuard(lua_toboolean(L, 1));
    return 0;
}

// @lua ez.keyboard.get_input_guard() -> table
// @brief Input guard status
// @description Returns { enabled = bool, trips = integer, keys = string }.
// `trips` counts faults since boot or the last reset; `keys` lists the
// base-layer characters of the keys currently ignored or stuck.
// @return Status table
// @example
// local g = ez.keyboard.get_input_guard()
// print(g.enabled, g.trips, g.keys)
// @end
LUA_FUNCTION(l_keyboard_get_input_guard) {
    lua_newtable(L);
    lua_pushboolean(L, keyboard && keyboard->getInputGuard());
    lua_setfield(L, -2, "enabled");
    lua_pushinteger(L, keyboard ? keyboard->getGuardTrips() : 0);
    lua_setfield(L, -2, "trips");
    char buf[16];
    uint8_t n = keyboard ? keyboard->getGuardedKeys(buf, sizeof(buf)) : 0;
    lua_pushlstring(L, buf, n);
    lua_setfield(L, -2, "keys");
    return 1;
}

// @lua ez.keyboard.reset_input_guard()
// @brief Clear every ignored key and the trip counter
// @example
// ez.keyboard.reset_input_guard()
// @end
LUA_FUNCTION(l_keyboard_reset_input_guard) {
    if (keyboard) keyboard->resetGuard();
    return 0;
}

// @lua ez.keyboard.read_raw_matrix() -> table|nil
// @brief Read raw key matrix state
// @description Reads the complete keyboard matrix state. Returns 7 bytes, one per
// column, with each bit representing a row (1 = pressed). Only works when keyboard
// is in "raw" mode. Use for detecting multiple simultaneous key presses (chording).
// @return Table of 7 bytes (one per column, 7 bits = rows), or nil on error
// @example
// local matrix = ez.keyboard.read_raw_matrix()
// if matrix then
//     for col, val in ipairs(matrix) do
//         print("Column", col, "=", string.format("0x%02X", val))
//     end
// end
// @end
LUA_FUNCTION(l_keyboard_read_raw_matrix) {
    if (!keyboard) {
        lua_pushnil(L);
        return 1;
    }

    uint8_t matrix[Keyboard::MATRIX_COLS];
    if (!keyboard->readRawMatrix(matrix)) {
        lua_pushnil(L);
        return 1;
    }

    lua_newtable(L);
    for (int col = 0; col < Keyboard::MATRIX_COLS; col++) {
        lua_pushinteger(L, matrix[col]);
        lua_rawseti(L, -2, col + 1);  // Lua arrays are 1-indexed
    }
    return 1;
}

// @lua ez.keyboard.is_key_pressed(col, row) -> boolean
// @brief Check if a specific matrix key is pressed (raw mode)
// @description Checks if a specific key at the given matrix position is pressed.
// Works in raw mode. The T-Deck keyboard is a 5x7 matrix (columns 0-4, rows 0-6).
// @param col Column index (0-4)
// @param row Row index (0-6)
// @return true if key at position is pressed
// @example
// -- Check if specific matrix position is pressed
// if ez.keyboard.is_key_pressed(2, 3) then
//     print("Key at col 2, row 3 is pressed")
// end
// @end
LUA_FUNCTION(l_keyboard_is_key_pressed) {
    LUA_CHECK_ARGC(L, 2);
    int col = luaL_checkinteger(L, 1);
    int row = luaL_checkinteger(L, 2);

    bool pressed = keyboard && keyboard->isKeyPressed(col, row);
    lua_pushboolean(L, pressed);
    return 1;
}

// @lua ez.keyboard.get_raw_matrix_bits() -> integer
// @brief Get full matrix state as 64-bit integer (raw mode)
// @description Returns the entire keyboard matrix state as a single 64-bit integer.
// Each column occupies 7 bits. Efficient for comparing entire keyboard state or
// implementing chord detection.
// @return 49-bit value (7 cols × 7 rows), bits 0-6 = col 0, bits 7-13 = col 1, etc.
// @example
// local bits = ez.keyboard.get_raw_matrix_bits()
// if bits ~= 0 then
//     print("Some keys are pressed")
// end
// @end
LUA_FUNCTION(l_keyboard_get_raw_matrix_bits) {
    uint64_t bits = keyboard ? keyboard->getRawMatrixBits() : 0;
    // Lua 5.4 supports 64-bit integers, but we need to be careful
    lua_pushinteger(L, (lua_Integer)bits);
    return 1;
}

// @lua ez.keyboard.has_key_activity() -> boolean
// @brief Check if keyboard interrupt pin indicates key activity
// @description Checks the hardware interrupt pin to detect if any key is pressed.
// More efficient than reading the full matrix - useful for wake detection or
// quick polling before more expensive operations.
// @return true if a key press is detected via hardware interrupt pin
// @example
// -- Quick check before reading keys
// if ez.keyboard.has_key_activity() then
//     local key = ez.keyboard.read()
// end
// @end
LUA_FUNCTION(l_keyboard_has_key_activity) {
    bool activity = keyboard && keyboard->hasKeyActivity();
    lua_pushboolean(L, activity);
    return 1;
}

// @lua ez.keyboard.get_pin_states() -> string
// @brief Debug function to get raw GPIO pin states for wake detection
// @description Returns a string showing the current state of all keyboard and
// trackball GPIO pins. Useful for debugging hardware issues or wake-from-sleep
// detection. Values are 1 (pressed/active low) or 0 (released).
// @return String: "KB_INT=X TB_UP=X TB_DOWN=X TB_LEFT=X TB_RIGHT=X TB_CLICK=X"
// @example
// print(ez.keyboard.get_pin_states())
// -- Output: "KB_INT=0 TB_UP=0 TB_DOWN=0 TB_LEFT=0 TB_RIGHT=0 TB_CLICK=0"
// @end
LUA_FUNCTION(l_keyboard_get_pin_states) {
    char buf[128];
    snprintf(buf, sizeof(buf), "KB_INT=%d TB_UP=%d TB_DOWN=%d TB_LEFT=%d TB_RIGHT=%d TB_CLICK=%d",
             (KB_INT >= 0 && digitalRead(KB_INT) == LOW) ? 1 : 0,
             digitalRead(TRACKBALL_UP) == LOW ? 1 : 0,
             digitalRead(TRACKBALL_DOWN) == LOW ? 1 : 0,
             digitalRead(TRACKBALL_LEFT) == LOW ? 1 : 0,
             digitalRead(TRACKBALL_RIGHT) == LOW ? 1 : 0,
             digitalRead(TRACKBALL_CLICK) == LOW ? 1 : 0);
    lua_pushstring(L, buf);
    return 1;
}

// @lua ez.keyboard.is_held(char) -> boolean
// @brief Check whether a character key is currently held down
// @description The T-Deck I2C keyboard does not emit release events for
// character keys, so hold state cannot be inferred from the event stream.
// is_held() bridges the gap by briefly switching to raw matrix mode. The
// key's (col,row) position is learned automatically on its first press in
// the session. Until then, is_held() returns false. Case-insensitive:
// is_held("w") and is_held("W") both query the same matrix bit.
// @param char Single-character string
// @return true if the character's key is currently held
// @example
// if ez.keyboard.is_held("w") then move_forward() end
// @end
LUA_FUNCTION(l_keyboard_is_held) {
    LUA_CHECK_ARGC(L, 1);
    size_t len;
    const char* s = luaL_checklstring(L, 1, &len);
    if (len != 1 || !keyboard) {
        lua_pushboolean(L, false);
        return 1;
    }
    lua_pushboolean(L, keyboard->isHeld(s[0]));
    return 1;
}

// Function table for ez.keyboard
static const luaL_Reg keyboard_funcs[] = {
    {"available",                l_keyboard_available},
    {"read",                     l_keyboard_read},
    {"read_blocking",            l_keyboard_read_blocking},
    {"is_shift_held",            l_keyboard_is_shift_held},
    {"is_ctrl_held",             l_keyboard_is_ctrl_held},
    {"is_alt_held",              l_keyboard_is_alt_held},
    {"is_fn_held",               l_keyboard_is_fn_held},
    {"has_trackball",            l_keyboard_has_trackball},
    {"get_trackball_sensitivity", l_keyboard_get_trackball_sensitivity},
    {"set_trackball_sensitivity", l_keyboard_set_trackball_sensitivity},
    {"get_trackball_mode",       l_keyboard_get_trackball_mode},
    {"set_trackball_mode",       l_keyboard_set_trackball_mode},
    {"get_last_trackball_ms",    l_keyboard_get_last_trackball_ms},
    {"set_trackball_enabled",    l_keyboard_set_trackball_enabled},
    {"get_trackball_enabled",    l_keyboard_get_trackball_enabled},
    {"set_sticky_modifiers",     l_keyboard_set_sticky_modifiers},
    {"get_latched_modifiers",    l_keyboard_get_latched_modifiers},
    {"get_backlight",            l_keyboard_get_backlight},
    {"set_backlight",            l_keyboard_set_backlight},
    {"get_repeat_enabled",       l_keyboard_get_repeat_enabled},
    {"set_repeat_enabled",       l_keyboard_set_repeat_enabled},
    {"get_repeat_delay",         l_keyboard_get_repeat_delay},
    {"set_repeat_delay",         l_keyboard_set_repeat_delay},
    {"get_repeat_rate",          l_keyboard_get_repeat_rate},
    {"set_repeat_rate",          l_keyboard_set_repeat_rate},
    // Raw mode functions
    {"engage_raw",               l_keyboard_engage_raw},
    {"is_raw",                   l_keyboard_is_raw},
    {"set_key_map",              l_keyboard_set_key_map},
    {"set_input_guard",          l_keyboard_set_input_guard},
    {"get_input_guard",          l_keyboard_get_input_guard},
    {"reset_input_guard",        l_keyboard_reset_input_guard},
    {"read_raw_matrix",          l_keyboard_read_raw_matrix},
    {"is_key_pressed",           l_keyboard_is_key_pressed},
    {"get_raw_matrix_bits",      l_keyboard_get_raw_matrix_bits},
    {"has_key_activity",         l_keyboard_has_key_activity},
    {"get_pin_states",           l_keyboard_get_pin_states},
    {"is_held",                  l_keyboard_is_held},
    {nullptr, nullptr}
};

// Register the keyboard module
void registerKeyboardModule(lua_State* L) {
    lua_register_module(L, "keyboard", keyboard_funcs);
    Serial.println("[LuaRuntime] Registered ez.keyboard");
}
