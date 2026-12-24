-- Host test: the dev prefs editor must never draw the value of a secret
-- pref (registry `secret = true` or a secret-looking unregistered key),
-- in the list, the detail screen or the edit prompt.
-- Run: lua tools/tests/prefs_secret.lua
package.path = 'lua/?.lua;' .. package.path
local SECRET = 'dummySecret42'
local store = { wifi_password = SECRET, lock_secret = SECRET, my_api_token = SECRET,
    joined_channels = 'grp|' .. SECRET .. '|0', theme = 'dark' }
local list = {}
for k in pairs(store) do list[#list + 1] = { key = k, type = 'string' } end
ez = { storage = {
    get_pref = function(k, d) local v = store[k]; if v == nil then return d end; return v end,
    set_pref = function(k, v) store[k] = v end,
    remove_pref = function(k) store[k] = nil end,
    list_prefs = function() return list end,
}, log = function() end }

local reg = require('services.prefs_registry')
assert(reg.is_secret('wifi_password') and reg.get('wifi_password').secret)
assert(reg.is_secret('joined_channels') and reg.is_secret('mt_channels'))
assert(reg.is_secret('lock_secret') and reg.is_secret('my_api_token'))
assert(reg.is_secret('x_psk') and reg.is_secret('pin_code'))
assert(not reg.is_secret('theme'))

-- Capture every string the editor puts into widgets and prompts.
local seen, prompts, pushed = {}, {}, {}
local function grab(v) if type(v) == 'string' then seen[#seen + 1] = v end end
local function scan(t, depth)
    if type(t) ~= 'table' or depth > 30 then return end
    for _, v in pairs(t) do grab(v); scan(v, depth + 1) end
end
local W = setmetatable({}, { __index = function(_, name)
    return function(...) local t = { name, ... }; return t end end })
package.preload['ezui'] = function() return W end
package.preload['ezui.theme'] = function() return {} end
package.preload['ezui.screen'] = function() return {
    push = function(inst) local t = inst.def.build(inst, inst._state); scan(t, 0); pushed[#pushed + 1] = t end,
    create = function(def, st) return { def = def, _state = st } end,
    pop = function() end, invalidate = function() end } end
package.preload['ezui.dialog'] = function() return {
    prompt = function(opts) prompts[#prompts + 1] = opts end } end

local Editor = require('screens.dev.prefs_editor')
local inst = { _state = {}, set_state = function() end }
local tree = Editor.build(inst, inst._state)
scan(tree, 0)

-- Open every row's detail and press every on_press in it.
local function presses(t, out, depth)
    if type(t) ~= 'table' or depth > 30 then return out end
    for k, v in pairs(t) do
        if k == 'on_press' and type(v) == 'function' then out[#out + 1] = v end
        presses(v, out, depth + 1)
    end
    return out
end
for _, f in ipairs(presses(tree, {}, 0)) do pcall(f) end
for _, t in ipairs(pushed) do
    for _, f in ipairs(presses(t, {}, 0)) do pcall(f) end
end

for _, s in ipairs(seen) do
    assert(not s:find(SECRET, 1, true), 'secret leaked in widget text: ' .. s)
end
local masked = 0
for _, p in ipairs(prompts) do
    if p.value and p.value:find(SECRET, 1, true) then
        assert(p.password == true, 'secret in unmasked prompt: ' .. tostring(p.title))
        masked = masked + 1
    end
end
assert(masked >= 4, 'expected masked edit prompts, got ' .. masked)
print(('prefs secret tests passed (%d strings, %d masked prompts)'):format(#seen, masked))
