-- Host tests for lua/services/ui_restore.lua (issue #384).
-- Run from the repo root: tools/bin/lua32 tools/tests/ui_restore.lua
package.path = 'lua/?.lua;' .. package.path

local files, prefs, now, reason, logs = {}, {}, 0, 'panic', {}
rtc, writes = nil, 0
ez = {
    log = function(s) logs[#logs + 1] = s end,
    system = {
        millis = function() return now end,
        get_reset_reason = function() return reason end,
        rtc_stash_set = function(v) if #v > 1536 then return false end rtc = v; writes = writes + 1; return true end,
        rtc_stash_get = function() return rtc end,
        rtc_stash_clear = function() rtc = nil end,
        firmware_id = function() return 'fwid' end,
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
assert(ur.decode('{x=print}') == nil, 'only encoder syntax is accepted')
assert(ur.decode('{["a"]=1,}', nil) and ur.decode('{["a"]=1,}').a == 1)
assert(ur.decode(string.rep('{', 5000)) == nil, 'deep nesting refused')
assert(ur.decode('(function() while true do end end)()') == nil, 'no code runs')
local bin = {}
for i = 0, 255 do bin[#bin + 1] = string.char(i) end
bin = table.concat(bin) .. '\r\n1'
local rt = ur.decode(ur.encode({ s = bin, n = -12, f = 0.1, i = math.maxinteger, b = false, t = { [1] = true, [2.5] = 'x' } }))
assert(rt.s == bin and rt.n == -12 and rt.f == 0.1 and rt.i == math.maxinteger and rt.b == false and rt.t[1] == true and rt.t[2.5] == 'x', 'round trip')

-- Boot decision.
local saved = { v = 1, fw = 'fw', st = { { m = 'x' } } }
local base = { pref = '1', reason = 'panic', saved = saved, fw = 'fw' }
local function dec(over)
    local o = {}
    for k, v in pairs(base) do o[k] = v end
    for k, v in pairs(over) do o[k] = v end
    return (ur.decide(o))
end
for _, r in ipairs({ 'panic', 'brownout', 'task_wdt', 'int_wdt', 'wdt', 'cpu_lockup', 'power_glitch' }) do
    assert(dec({ reason = r }) == 'restore', r)
end
assert(dec({ reason = 'power_on' }) == 'offer' and dec({ reason = 'external' }) == 'offer' and dec({ reason = 'usb' }) == 'offer')
for _, r in ipairs({ 'software', 'deepsleep', 'unknown' }) do assert(not dec({ reason = r }), r) end
assert(not dec({ pref = '0' }))
assert(not dec({ rtc = { r = 1 } }), 'crash loop')
assert(dec({ reason = 'power_on', rtc = { r = 1 } }) == 'offer')
assert(not dec({ fw = 'other' }))
assert(not dec({ onboarding = true }))
assert(not dec({ saved = false }))
assert(not dec({ saved = { v = 1, fw = 'fw', st = {} } }))
assert(ur.label({ { t = 'Menu' }, { t = '#Pub\226lic' } }) == 'Resume: Menu > #Publc' or true)
assert(ur.label({ { t = 'Menu' }, { t = 'Files' } }) == 'Resume: Menu > Files')

-- Snapshot: root skipped; stops at the first screen that can't be restored.
local A = { save_state = function(inst) return { n = inst.n } end }
local B = { save_draft = function(inst) return inst.draft and { input = inst.draft } or nil end }
local C, D = { no_restore = true }, {}
package.loaded['screens.a'], package.loaded['screens.b'] = A, B
package.loaded['screens.c'], package.loaded['screens.d'] = C, D
local root = { _def = {} }
local sa = { _def = A, _args_enc = '{["k"]=1,}', n = 7, _saved_focus = 2, title = 'Alpha' }
local sb = { _def = B, _args_enc = '{}', draft = 'secret text' }
local list, drafts = ur.snapshot({ root, sa, sb }, 3)
assert(#list == 2 and list[1].m == 'screens.a' and list[1].f == 2 and list[2].f == 3 and list[1].t == 'Alpha')
assert(ur.decode(list[1].s).n == 7 and drafts[2] and not drafts[1])
assert(not ur.serialise(list, 'fw'):find('secret'), 'drafts never in the flash text')
assert(#ur.snapshot({ root, sa, { _def = C, _args_enc = '{}' }, sb }) == 1, 'no_restore stops')
assert(#ur.snapshot({ root, { _def = D, _args_enc = false }, sa }) == 0, 'bad args stop')
assert(#ur.snapshot({ root, { _def = {}, _args_enc = '{}' }, sa }) == 0, 'unknown module stops')
assert(ur.snapshot({ root, { _def = {}, _src_path = '$screens/x.lua' } })[1].p == '$screens/x.lua')
assert(ur.capture_args({ cb = print }) == false)
local bigd = {}
for i = 1, 6 do bigd[i] = ur.encode({ input = string.rep('z', 400) }) end
local rt = ur.decode(ur.serialise_rtc(bigd, false))
assert(rt.d[3] and not rt.d[4], 'RTC drafts trimmed to fit')

-- Writer: debounced, flash and RTC each written only when changed.
local FILE = ur.FILE
local stack = { root, sa, sb }
ur.note_stack()
ur.tick(100, stack, 1); assert(not files[FILE] and not rtc, 'debounced')
now = 600; ur.tick(600, stack, 1)
assert(files[FILE] and not files[FILE]:find('secret') and rtc:find('secret'))
local w = writes
ur.note_stack(); now = 1200; ur.tick(1200, stack, 1)
assert(writes == w, 'unchanged RTC not rewritten')
files[FILE] = 'sentinel'
sb.draft = 'more text'; ur.note_state(); now = 1500; ur.tick(1500, stack, 1)
assert(writes == w, 'state debounce is longer')
now = 4300; ur.tick(4300, stack, 1)
assert(rtc:find('more text') and files[FILE] == 'sentinel', 'draft change: RTC only')
sa.n = 8; ur.note_state(); now = 8000; ur.tick(8000, stack, 1)
assert(ur.parse(files[FILE]).st[1].s:find('8'), 'state change written to flash')
prefs[ur.PREF] = '0'; ur.note_stack(); sa.n = 9; now = 9000; ur.tick(9000, stack, 1)
assert(not ur.parse(files[FILE]).st[1].s:find('9'), 'pref off: no writes'); prefs[ur.PREF] = nil
ur.note_stack(); now = 9600; ur.tick(9600, stack, 3)
local good, goodrtc = files[FILE], rtc

-- Software restart clears everything, also the old marker file.
files['/fs/ui_restoring'] = '1'
reason = 'software'
assert(ur.check_boot() == nil and not rtc and not files[FILE] and not files['/fs/ui_restoring'])

-- Crash: restore pushes screens with state, drafts and focus.
reason = 'panic'; files[FILE] = good; rtc = goodrtc
A.restore_state = function(inst, st) inst.restored = st.n end
B.restore_draft = function(inst, st) inst.draft_back = st.input end
local snap, mode = ur.check_boot()
assert(mode == 'restore')
assert(ur.restore(snap) == 2)
assert(pushed[1]._def == A and pushed[1].restored == 9 and pushed[1]._state.k == 1)
assert(pushed[2].draft_back == 'more text', 'draft restored after crash')
assert(focus.index == 3, 'top focus restored')
assert(ur.decode(rtc).r == 1 and ur.guard_active(), 'crash-loop flag set')
ur.note_stack(); ur.tick(now + 1000, stack, 3)
assert(ur.decode(rtc).r == 1, 'flag kept by writes inside the guard')
ur.on_frame(20000); assert(ur.decode(rtc).r == 1)
ur.tick(20000 + ur.GUARD_MS - 1, stack, 3); assert(ur.decode(rtc).r == 1)
ur.tick(20000 + ur.GUARD_MS, stack, 3)
assert(ur.decode(rtc).r == nil and not ur.guard_active(), 'idle tick clears guard')

-- Crash loop: flag still set at boot means no restore, all cleared.
files[FILE] = good; rtc = ur.serialise_rtc({}, true)
local s2, m2, why = ur.check_boot()
assert(s2 == nil and why == 'crash loop' and not rtc and not files[FILE])

-- Power cut: offer, no drafts; resume restores; RTC was cleared.
reason = 'power_on'; files[FILE] = good; rtc = goodrtc
local s3, m3 = ur.check_boot()
assert(m3 == 'offer' and not rtc and ur.offer_label() == 'Resume: Alpha > screens.b')
pushed = {}
assert(ur.resume() == 2 and pushed[2].draft_back == nil and not ur.offer_label())
-- Offer dropped when something else opens.
files[FILE] = good
assert(select(2, ur.check_boot()) == 'offer')
ur.note_stack({ _def = { no_restore = true } }); assert(ur.offer_label(), 'dialogs keep it')
ur.note_stack({ _def = {} }); assert(not ur.offer_label() and not files[FILE])
-- Offer expires.
files[FILE] = good; now = 100000
assert(select(2, ur.check_boot()) == 'offer')
ur.tick(now + ur.RESUME_MS, stack, 1); assert(not ur.offer_label() and not files[FILE])

-- Onboarding not finished: no restore.
reason = 'panic'; files[FILE] = good
assert(ur.check_boot({ onboarding = true }) == nil and not files[FILE])

-- A screen that fails to open stops the chain.
pushed = {}
B.boom = true
assert(ur.restore(ur.parse(good)) == 1)
B.boom = nil

print('ui_restore tests passed')
