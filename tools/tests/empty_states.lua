-- Host test for empty and missing-data states (issues #489, #529, #530):
--  * screens opened without their argument show an empty state instead of
--    raising (Reader, Wiki, Battery graph) or drawing a blank frame
--  * placeholders ("?", "0 B / 0 B", "http://-/", "?%") are not printed
--  * screens with nothing to list use ui.empty_state
-- Run: lua tools/tests/empty_states.lua
package.path = 'lua/?.lua;' .. package.path

local any
local mt = {}
mt.__index = function() return any end
mt.__call = function() return any end
for _, op in ipairs({ '__add', '__sub', '__mul', '__div', '__mod', '__unm',
                      '__idiv', '__concat', '__lt', '__le' }) do
    mt[op] = function() return 0 end
end
any = setmetatable({}, mt)

local prefs = {}
ez = setmetatable({
    system = {
        set_timer = function() return 1 end,
        cancel_timer = function() end,
        millis = function() return 0 end,
        get_time_unix = function() return 0 end,
    },
    storage = {
        get_pref = function(k, d) if prefs[k] ~= nil then return prefs[k] end return d end,
        set_pref = function(k, v) prefs[k] = v; return true end,
        file_size = function() return nil end,
        read_bytes = function() return nil end,
        json_decode = function() return {} end,
        exists = function() return false end,
        list_dir = function() return {} end,
    },
    wifi = { is_ap_active = function() return false end },
    log = function() end,
}, { __index = function() return any end })

-- ezui stub: every constructor returns a node table recording its kind
-- and arguments, so the test can walk the built tree.
local function ctor(kind)
    return function(a, b, c)
        local n = { type = kind, args = { a, b, c } }
        if type(a) == 'table' then for k, v in pairs(a) do if n[k] == nil then n[k] = v end end end
        if type(a) == 'string' then n.value = a end
        if type(b) == 'table' then n.children = b end
        if type(b) == 'table' and b.type then n.children = { b } end
        return n
    end
end
local ui = setmetatable({}, { __index = function(t, k) local f = ctor(k); rawset(t, k, f); return f end })
package.loaded['ezui'] = ui
for _, m in ipairs({ 'ezui.theme', 'ezui.screen', 'ezui.dl', 'ezui.node', 'ezui.focus',
                     'ezui.touch_input', 'ezui.dialog', 'screens.dialog.sheet' }) do
    package.loaded[m] = any
end
package.loaded['screens.dialog.sheet'] = { wrap = function(n) return n end }

local logs = {}
package.loaded['services.battery_log'] = {
    list = function() return logs end,
    read = function() return nil end,
    unplug_index = function() return 1 end,
}
package.loaded['engine.highscores'] = {
    get = function() return {} end,
    format = function() return {} end,
}
local wx
package.loaded['services.home_feeds'] = {
    get_wx = function() return wx end,
    wmo_label = function() return 'Cloudy' end,
    refresh_wx = function() end,
}

local real_require = require
require = function(name)
    if package.loaded[name] then return package.loaded[name] end
    if name:match('^screens%.') or name:match('^util%.') then return real_require(name) end
    local ok, mod = pcall(real_require, name)
    if ok and type(mod) == 'table' then return mod end
    return any
end

local fails = 0
local function check(cond, msg)
    if not cond then fails = fails + 1; print('FAIL: ' .. msg) else print('ok   ' .. msg) end
end

local function inst_of(def, state)
    local inst = setmetatable({ _state = state or {} }, { __index = def })
    function inst:set_state(t) for k, v in pairs(t) do self._state[k] = v end end
    return inst
end

-- Walk a built tree; return true if visit() returns true for any node.
local function find(n, visit, seen)
    seen = seen or {}
    if type(n) ~= 'table' or seen[n] then return false end
    seen[n] = true
    if visit(n) then return true end
    for _, c in pairs(n) do
        if type(c) == 'table' and find(c, visit, seen) then return true end
    end
    return false
end
local function has_empty(tree)
    return find(tree, function(n) return n.type == 'empty_state' end)
end
local function texts(tree)
    local out = {}
    find(tree, function(n)
        for _, v in pairs(n) do if type(v) == 'string' then out[#out + 1] = v end end
    end)
    return table.concat(out, '\n')
end

-- Reader without a path
local Reader = require('screens.tools.reader')
local r = inst_of(Reader, {})
local ok, err = pcall(r.on_enter, r)
check(ok, 'reader on_enter without path does not raise (' .. tostring(err) .. ')')
ok, err = pcall(r.build, r, r._state)
check(ok and has_empty(err), 'reader without path shows an empty state')

-- Wiki without a path
local Wiki = require('screens.tools.wiki')
local w = inst_of(Wiki, {})
ok, err = pcall(w.on_enter, w)
check(ok and w._state.error ~= nil, 'wiki without path sets an error instead of raising')

-- Battery graph without a path and no logs
local Graph = require('screens.settings.battery_graph')
local g = inst_of(Graph, Graph.initial_state(nil))
ok, err = pcall(g.on_enter, g)
check(ok, 'battery graph on_enter without path does not raise (' .. tostring(err) .. ')')
check(has_empty(g:build(g._state)), 'battery graph with no logs shows an empty state')

-- File transfer receiver before an offer, then with an offer
local FT = require('screens.tools.file_transfer')
local f = inst_of(FT, FT.initial_state('rx', nil, nil))
local tree = f:build(f._state)
check(has_empty(tree), 'waiting receiver shows an empty state')
check(not texts(tree):find('0 B / 0 B', 1, true), 'waiting receiver does not print 0 B / 0 B')
f:set_state({ file_name = 'a.txt', size = 2048, chunks_total = 4, peer_name = 'Bob' })
tree = f:build(f._state)
check(not has_empty(tree) and texts(tree):find('from Bob', 1, true), 'offer replaces the empty state')

-- Power countdown with an unknown percentage
local PC = require('screens.dialog.power_countdown')
local p = inst_of(PC, { left = 20 })
local s = texts(p:build(p._state))
check(not s:find('?', 1, true), 'power countdown omits an unknown percentage')
p = inst_of(PC, { left = 20, pct = 3 })
check(texts(p:build(p._state)):find('Battery at 3%', 1, true), 'power countdown shows a known percentage')

-- HTTP test before the access point is up
local HT = require('screens.tools.http_test')
local h = inst_of(HT, HT.initial_state())
s = texts(h:build(h._state))
check(not s:find('http://-/', 1, true), 'http test hides the URL while the AP is down')

-- Tetris leaderboard with no scores
local TL = require('screens.games.tetris_leaderboard')
check(has_empty(TL.build(inst_of(TL, {}), {})), 'empty leaderboard shows an empty state')

-- Weather: missing wind/rain/temp values are left out, not printed as "?"
local Weather = require('screens.tools.weather')
wx = { lat = 52, lon = 5, fetched = 0, hours = { { time = 0, code = 3 } } }
s = texts(Weather.build(inst_of(Weather, { msg = '' }), { msg = '' }))
check(not s:find('?', 1, true), 'weather leaves out unknown values')

if fails > 0 then print(fails .. ' failure(s)'); os.exit(1) end
print('all passed')
