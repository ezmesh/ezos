// ez.system timers and defer()
// One-shot and repeating Lua callbacks driven by millis(), plus the queue
// of coroutines that defer() resumes on the next loop pass. No hardware
// headers: tools/tests/bindings builds this file on the host.

#include "timer_bindings.h"
#include "../lua_bindings.h"
#include "../lua_runtime.h"
#include "../../loop_pacer.h"
#include "../../util/log.h"
#include <Arduino.h>

// Timer entry for scheduled callbacks
struct TimerEntry {
    int callbackRef;     // Registry reference to Lua callback
    uint32_t interval;   // Interval in ms (0 for one-shot)
    uint32_t nextTrigger;
    uint32_t id;         // Handle returned to Lua; unique, never 0
    bool active;
};

// Simple timer pool (limited number of active timers)
// Boot services plus foreground screens need more than 16 concurrent timers.
static constexpr int MAX_TIMERS = 32;

// Repeating timers with an interval of at least kAlignMinMs fire on a
// common kAlignGridMs grid of millis() (see firstIntervalTrigger()).
static constexpr uint32_t kAlignMinMs = 1000;
static constexpr uint32_t kAlignGridMs = 1000;
static TimerEntry timers[MAX_TIMERS];
static uint32_t nextTimerId = 1;

// Handles are not slot indices: a freed slot is reused by the next timer,
// so a stale handle held by Lua (a timer that already fired, or one that
// was cancelled) must not reach whatever timer took the slot since.
static uint32_t allocTimerId() {
    uint32_t id = nextTimerId++;
    if (nextTimerId == 0) nextTimerId = 1;
    return id;
}

static int findTimerSlot(lua_Integer id) {
    if (id <= 0) return -1;
    for (int i = 0; i < MAX_TIMERS; i++) {
        if (timers[i].active && timers[i].id == uint32_t(id)) return i;
    }
    return -1;
}
// timerLuaState uses LUA_STATE macro (main state) to avoid dangling pointers
// when timers are registered from coroutines that later get garbage collected.
// Previously this stored the registering coroutine's lua_State* which would
// become invalid after the coroutine was collected.

// Deferred coroutine queue - coroutines yielded via defer() are resumed next frame
static constexpr int MAX_DEFERRED = 16;
static int deferredCoroutines[MAX_DEFERRED];
static int deferredCount = 0;

// Trigger time `ms` from now, moved up to the next whole second of
// millis(). Slow service timers (log flush, clock, SOS tick, mesh request
// sweep, battery poll...) then come due in the same loop pass. Each firing
// is a wake from light sleep; unaligned, five 1 Hz timers cost five wakes
// a second, aligned they cost one. The call comes up to 999 ms later than
// `ms`; a repeating timer keeps its exact period after that.
static uint32_t alignedTrigger(uint32_t now, uint32_t ms) {
    uint32_t due = now + ms;
    uint32_t rem = due % kAlignGridMs;
    return rem == 0 ? due : due + (kAlignGridMs - rem);
}

// First trigger time of a repeating timer: aligned for intervals of
// kAlignMinMs or more, exactly `ms` from now for faster ones.
static uint32_t firstIntervalTrigger(uint32_t now, uint32_t ms) {
    return ms >= kAlignMinMs ? alignedTrigger(now, ms) : now + ms;
}


// @lua ez.system.set_timer(ms, callback, aligned) -> integer
// @brief Schedule a one-shot callback
// @description Shares a pool of 32 active timers with set_interval; raises an error when full.
// With `aligned` true the callback fires on the next whole second of
// ez.system.millis() at or after `ms` from now (up to 999 ms later), the
// same grid slow set_interval timers use. For periodic housekeeping that
// re-arms itself with set_timer and does not care about the exact moment:
// timers on the grid fire together and wake the processor once.
// @param ms Delay before callback fires
// @param callback Function to call
// @param aligned Optional; true to fire on the whole-second grid
// @return Timer ID for cancellation
// @example
// ez.system.set_timer(1000, function() print("Done!") end)
// ez.system.set_timer(30000, poll, true)  -- housekeeping, phase does not matter
// @end
LUA_FUNCTION(l_system_set_timer) {
    LUA_CHECK_ARGC(L, 2);
    int ms = luaL_checkinteger(L, 1);
    luaL_checktype(L, 2, LUA_TFUNCTION);

    // Find free timer slot
    int slot = -1;
    for (int i = 0; i < MAX_TIMERS; i++) {
        if (!timers[i].active) {
            slot = i;
            break;
        }
    }

    if (slot < 0) {
        return luaL_error(L, "No free timer slots");
    }

    // Store callback in registry
    lua_pushvalue(L, 2);
    int ref = luaL_ref(L, LUA_REGISTRYINDEX);

    // Set up timer
    timers[slot].callbackRef = ref;
    timers[slot].interval = 0;  // One-shot
    timers[slot].nextTrigger = lua_toboolean(L, 3)
        ? alignedTrigger(millis(), uint32_t(ms < 0 ? 0 : ms))
        : millis() + ms;
    timers[slot].id = allocTimerId();
    timers[slot].active = true;

    lua_pushinteger(L, timers[slot].id);
    return 1;
}

// @lua ez.system.set_interval(ms, callback) -> integer
// @brief Schedule a repeating callback
// @description Shares a pool of 32 active timers with set_timer; raises an error when full.
// Intervals of 1000 ms or more are phase-aligned to whole seconds of
// ez.system.millis(), so slow timers fire together and wake the processor
// once: the first call comes up to 999 ms later than `ms`, later calls
// keep the exact period. Shorter intervals start exactly `ms` from now.
// @param ms Interval between calls (minimum 10ms)
// @param callback Function to call repeatedly
// @return Timer ID for cancellation
// @example
// local id = ez.system.set_interval(1000, function() print("tick") end)
// @end
LUA_FUNCTION(l_system_set_interval) {
    LUA_CHECK_ARGC(L, 2);
    int ms = luaL_checkinteger(L, 1);
    luaL_checktype(L, 2, LUA_TFUNCTION);

    if (ms < 10) {
        return luaL_error(L, "Interval must be >= 10ms");
    }

    // Find free timer slot
    int slot = -1;
    for (int i = 0; i < MAX_TIMERS; i++) {
        if (!timers[i].active) {
            slot = i;
            break;
        }
    }

    if (slot < 0) {
        return luaL_error(L, "No free timer slots");
    }

    // Store callback in registry
    lua_pushvalue(L, 2);
    int ref = luaL_ref(L, LUA_REGISTRYINDEX);

    // Set up repeating timer
    timers[slot].callbackRef = ref;
    timers[slot].interval = ms;
    timers[slot].nextTrigger = firstIntervalTrigger(millis(), uint32_t(ms));
    timers[slot].id = allocTimerId();
    timers[slot].active = true;

    lua_pushinteger(L, timers[slot].id);
    return 1;
}

// @lua ez.system.cancel_timer(timer_id)
// @brief Cancel a scheduled timer
// @description Stops a one-shot or repeating timer before it fires. Use the ID
// returned by set_timer() or set_interval(). Safe to call with an already-expired
// timer ID.
// @param timer_id ID returned by set_timer or set_interval
// @example
// local id = ez.system.set_interval(1000, tick)
// -- Later...
// ez.system.cancel_timer(id)  -- Stop the interval
// @end
LUA_FUNCTION(l_system_cancel_timer) {
    LUA_CHECK_ARGC(L, 1);
    int slot = findTimerSlot(luaL_checkinteger(L, 1));

    if (slot >= 0) {
        luaL_unref(L, LUA_REGISTRYINDEX, timers[slot].callbackRef);
        timers[slot].active = false;
    }

    return 0;
}

// @lua defer()
// @brief Yield the current coroutine and resume it on the next frame
// @description Cooperative yield for coroutines. The coroutine is suspended and
// automatically resumed on the next main loop iteration, after async I/O
// completions are processed. Enables polling patterns and parallel async work.
// Must be called from within a coroutine (spawn/async context).
// @example
// -- Wait for a condition without blocking
// while not ready do defer() end
// @end
LUA_FUNCTION(l_defer) {
    if (!lua_isyieldable(L)) {
        return luaL_error(L, "defer() must be called from a coroutine");
    }

    if (deferredCount >= MAX_DEFERRED) {
        return luaL_error(L, "defer queue full");
    }

    // Store coroutine reference for resumption on next frame
    lua_pushthread(L);
    int coroRef = luaL_ref(L, LUA_REGISTRYINDEX);
    deferredCoroutines[deferredCount++] = coroRef;

    return lua_yield(L, 0);
}

static const luaL_Reg timer_funcs[] = {
    {"set_timer",          l_system_set_timer},
    {"set_interval",       l_system_set_interval},
    {"cancel_timer",       l_system_cancel_timer},
    {nullptr, nullptr}
};

void registerTimerFunctions(lua_State* L) {
    lua_getglobal(L, "ez");
    lua_getfield(L, -1, "system");
    luaL_setfuncs(L, timer_funcs, 0);
    lua_pop(L, 2);

    // Register defer() as a global function (coroutine next-tick yield/resume)
    lua_register(L, "defer", l_defer);

    // Initialize deferred coroutine queue
    deferredCount = 0;
}

// Milliseconds until the earliest active Lua timer fires (0 if one is
// already due, UINT32_MAX if none). Deferred coroutines count as due.
// Used by loop() to bound its idle wait.
uint32_t luaTimersMsUntilDue() {
    if (deferredCount > 0) return 0;
    uint32_t now = millis();
    uint32_t best = UINT32_MAX;
    for (int i = 0; i < MAX_TIMERS; i++) {
        if (!timers[i].active) continue;
        int32_t d = int32_t(timers[i].nextTrigger - now);
        if (d <= 0) return 0;
        if (uint32_t(d) < best) best = uint32_t(d);
    }
    return best;
}

// Process pending timers and deferred coroutines (called from LuaRuntime::update())
void processLuaTimers() {
    lua_State* L = LUA_STATE;
    if (L == nullptr) return;

    uint32_t now = millis();

    for (int i = 0; i < MAX_TIMERS; i++) {
        if (!timers[i].active) continue;

        // Signed difference so a deadline past the 49.7-day millis()
        // rollover is not treated as already due (or never due).
        if (int32_t(now - timers[i].nextTrigger) >= 0) {
            loop_pacer::noteWork();
            // The callback may cancel this timer and start another one,
            // which can land in this same slot; only finish the timer
            // that actually fired.
            const uint32_t firedId = timers[i].id;
            // Get callback from registry
            lua_rawgeti(L, LUA_REGISTRYINDEX, timers[i].callbackRef);

            // Call callback with no arguments
            if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
                LOG("Lua Timer", "Error: %s", lua_tostring(L, -1));
                lua_pop(L, 1);
            }

            if (!timers[i].active || timers[i].id != firedId) continue;

            // Handle one-shot vs interval
            if (timers[i].interval == 0) {
                // One-shot: deactivate
                luaL_unref(L, LUA_REGISTRYINDEX, timers[i].callbackRef);
                timers[i].active = false;
            } else {
                // Interval: reschedule. Aligned (slow) timers step from
                // their own deadline so they keep their phase; if the loop
                // fell more than a period behind they realign instead of
                // firing in a burst.
                const uint32_t iv = uint32_t(timers[i].interval);
                if (iv >= kAlignMinMs) {
                    uint32_t next = timers[i].nextTrigger + iv;
                    if (int32_t(next - now) <= 0) next = firstIntervalTrigger(now, iv);
                    timers[i].nextTrigger = next;
                } else {
                    timers[i].nextTrigger = now + iv;
                }
            }
        }
    }

    // Resume deferred coroutines (from defer() calls)
    if (deferredCount > 0) {
        loop_pacer::noteWork();
        int count = deferredCount;
        // Copy and reset before resuming (coroutines may defer again)
        int refs[MAX_DEFERRED];
        for (int i = 0; i < count; i++) {
            refs[i] = deferredCoroutines[i];
        }
        deferredCount = 0;

        for (int i = 0; i < count; i++) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, refs[i]);
            lua_State* co = lua_tothread(L, -1);
            lua_pop(L, 1);

            if (co) {
                int nresults = 0;
                int status = lua_resume(co, L, 0, &nresults);
                if (status != LUA_OK && status != LUA_YIELD) {
                    const char* err = lua_tostring(co, -1);
                    LOG("Defer", "Coroutine error: %s", err ? err : "unknown");
                    lua_pop(co, 1);
                }
            }

            luaL_unref(L, LUA_REGISTRYINDEX, refs[i]);
        }
    }
}
