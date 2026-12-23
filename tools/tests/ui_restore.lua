-- Host tests for lua/services/ui_restore.lua (issue #384).
-- Run from the repo root: tools/bin/lua32 tools/tests/ui_restore.lua
package.path = 'lua/?.lua;' .. package.path

local files, prefs, now, reason, logs = {}, {}, 0, 'panic', {}
ez = {
    log = function(s) logs[#logs + 1] = s end,
    system = {
        millis = function() return now end,
        get_reset_reason = function() return reason end,
        firmware_id = function() return 'abcd1234abcd1234' end,
    },
    storage = {
        exists = function(p) return files[p] ~= nil end,
        read_file = function(p) return files[p] end,
        write_file = function(p, v) files[p] = v; return true end,
        remove = function(p) files[p] = nil; return true end,
        rename = function(a, b) if files[b] then return false end files[b] = files[a]; files[a] = nil; return true end,
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end return v end,
    },
}

-- Minimal ezui.screen / ezui.focus stand-ins for restore().
local pushed = {}
local focus = { chain = {}, index = 0, _update_marks = function() end }
package.loaded['ezui.focus'] = focus
package.loaded['ezui.screen'] = {
    create = function(def, st) return { _def = def, _state = st,
        set_state = function(self, p) for k, v in pairs(p) do self._state[k] = v end end } end,
    push = function(inst)
        if inst._def.boom then error('boom') end
        pushed[#pushed + 1] = inst; focus.chain = { 1, 2, 3, 4 }; focus.index = 1
    end,
}

local ur = require('services.ui_restore')

-- Encoder: plain data round-trips, anything else is refused.
local t = { a = 1, b = 'x"\n', c = { 1, 2.5, true }, [3] = false }
local s = assert(ur.encode(t))
local back = ur.decode(s)
assert(back.a == 1 and back.b == 'x"\n' and back.c[2] == 2.5 and back.c[3] == true and back[3] == false)
assert(ur.encode({ f = function() end }) == nil)
assert(ur.encode({ 0 / 0 }) == nil)
assert(ur.encode({ x = string.rep('y', 100) }, 50) == nil)
assert(ur.encode({ b = 1, a = 2 }) == ur.encode({ a = 2, b = 1 }), 'stable key order')
assert(ur.decode('os.exit()') == nil, 'decode runs without globals')
assert(ur.decode('{x=print}').x == nil)

-- Boot decision.
local saved = { v = 1, fw = 'fw', st = { { m = 'x' } } }
local base = { pref = '1', marker = false, reason = 'panic', saved = saved, fw = 'fw' }
local function dec(over)
    local o = {}
    for k, v in pairs(base) do o[k] = v end
    for k, v in pairs(over) do o[k] = v end
    return (ur.should_restore(o))
end
assert(dec({}))
for _, r in ipairs({ 'power_on', 'external', 'brownout', 'task_wdt', 'int_wdt' }) do assert(dec({ reason = r }), r) end
for _, r in ipairs({ 'software', 'deepsleep', 'usb', 'unknown' }) do assert(not dec({ reason = r }), r) end
assert(not dec({ pref = '0' }))
assert(not dec({ marker = true }))
assert(not dec({ fw = 'other' }))
assert(not dec({ locked_onboarding = true }))
assert(not dec({ saved = false }))
assert(not dec({ saved = { v = 1, fw = 'fw', st = {} } }))

-- Snapshot: root skipped; stops at the first screen that can't be restored.
local A = { save_state = function(inst) return { n = inst.n } end }
local B, C, D = {}, { no_restore = true }, {}
package.loaded['screens.a'], package.loaded['screens.b'] = A, B
package.loaded['screens.c'], package.loaded['screens.d'] = C, D
local root = { _def = {} }
local sa = { _def = A, _args_enc = '{["k"]=1,}', n = 7, _saved_focus = 2 }
local sb = { _def = B, _args_enc = '{}' }
local list = ur.snapshot({ root, sa, sb }, 3)
assert(#list == 2 and list[1].m == 'screens.a' and list[1].f == 2 and list[2].f == 3)
assert(ur.decode(list[1].s).n == 7)
assert(#ur.snapshot({ root, sa, { _def = C, _args_enc = '{}' }, sb }) == 1, 'no_restore stops')
assert(#ur.snapshot({ root, { _def = D, _args_enc = false }, sa }) == 0, 'bad args stop')
assert(#ur.snapshot({ root, { _def = {}, _args_enc = '{}' }, sa }) == 0, 'unknown module stops')
assert(ur.snapshot({ root, { _def = {}, _src_path = '$screens/x.lua' } })[1].p == '$screens/x.lua')
assert(ur.capture_args({ cb = print }) == false)

-- Writer: debounced, and only when the bytes changed.
local stack = { root, sa, sb }
ur.note_stack()
ur.tick(100, stack, 1); assert(not files[ur.FILE], 'debounced')
now = 600; ur.tick(600, stack, 1); assert(files[ur.FILE], 'written')
files[ur.FILE] = 'sentinel'
ur.note_stack(); now = 1200; ur.tick(1200, stack, 1)
assert(files[ur.FILE] == 'sentinel', 'unchanged snapshot not rewritten')
sa.n = 8; ur.note_state(); now = 1500; ur.tick(1500, stack, 1)
assert(files[ur.FILE] == 'sentinel', 'state debounce is longer')
now = 4300; ur.tick(4300, stack, 1)
assert(files[ur.FILE] ~= 'sentinel' and ur.parse(files[ur.FILE]).st[1].s:find('8'), 'state change written')
prefs[ur.PREF] = '0'; ur.note_stack(); sa.n = 9; now = 5000; ur.tick(5000, stack, 1)
assert(not ur.parse(files[ur.FILE]).st[1].s:find('9'), 'pref off: no writes'); prefs[ur.PREF] = nil

-- check_boot after a clean reset deletes the snapshot.
ur.note_stack(); now = 6000; ur.tick(6000, stack, 3)
local good = files[ur.FILE]
reason = 'software'
assert(ur.check_boot() == nil and not files[ur.FILE])

-- After a crash: restore pushes the screens, applies state and focus.
reason = 'panic'; files[ur.FILE] = good
A.restore_state = function(inst, st) inst.restored = st.n end
local snap = assert(ur.check_boot())
assert(ur.restore(snap) == 2)
assert(pushed[1]._def == A and pushed[1].restored == 9 and pushed[1]._state.k == 1)
assert(focus.index == 3, 'top focus restored')
assert(files[ur.MARK_FILE] and ur.guard_active())
-- Marker clears once a frame was drawn and the guard window passed.
ur.on_frame(10000); assert(files[ur.MARK_FILE])
ur.tick(10000 + ur.GUARD_MS - 1, stack, 1); assert(files[ur.MARK_FILE])
ur.tick(10000 + ur.GUARD_MS, stack, 1); assert(not files[ur.MARK_FILE] and not ur.guard_active(), 'idle tick clears guard')

-- Crash loop: marker still present at boot means no restore, both files gone.
files[ur.FILE] = good; files[ur.MARK_FILE] = '1'
local s2, why = ur.check_boot()
assert(s2 == nil and why == 'crash loop' and not files[ur.FILE] and not files[ur.MARK_FILE])

-- Onboarding not finished: no restore.
files[ur.FILE] = good
assert(ur.check_boot({ onboarding = true }) == nil and not files[ur.FILE])

-- A screen that fails to open stops the chain.
pushed = {}
B.boom = true
assert(ur.restore(ur.parse(good)) == 1)
B.boom = nil

print('ui_restore tests passed')
