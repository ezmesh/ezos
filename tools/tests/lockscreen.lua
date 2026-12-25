-- Run: lua tools/tests/lockscreen.lua
-- Host test for services/lockscreen: the retry wait survives a reboot,
-- the session starts locked at boot, and the remote-control lock flag
-- follows the lock state.
package.path = 'lua/?.lua;' .. package.path

local prefs, millis, remote_locked = {}, 0, nil
ez = {
    log = function() end,
    bus = { post = function() end },
    system = { millis = function() return millis end },
    storage = {
        get_pref = function(k, d) local v = prefs[k]; if v == nil then return d end; return v end,
        set_pref = function(k, v) prefs[k] = v; return true end,
    },
    crypto = {
        random_bytes = function(n) return string.rep('s', n) end,
        -- Deterministic stand-in; the test only needs equal inputs to match.
        hmac_sha256 = function(key, msg)
            local h = 0
            for _, s in ipairs({ key, msg }) do
                for i = 1, #s do h = (h * 31 + s:byte(i)) % 65521 end
            end
            return string.rep(string.char(h % 256, (h >> 8) % 256), 16)
        end,
    },
    remote = { set_session_locked = function(v) remote_locked = v end },
}

local function load()
    package.loaded['services.lockscreen'] = nil
    return require('services.lockscreen')
end

local failures = 0
local function check(cond, msg)
    if not cond then failures = failures + 1; print('FAIL ' .. msg) end
end

local lock = load()
-- Keep the KDF cheap on the host.
assert(lock.setup('pin', '1234'))
check(not lock.is_locked(), 'setup leaves session unlocked')

-- Boot arms the lock and the remote gate.
lock = load()
check(lock.arm_at_boot() == true, 'arm_at_boot reports armed')
check(lock.is_locked(), 'locked after boot')
check(remote_locked == true, 'remote gate closed after boot')
check(lock.cooldown_remaining() == 0, 'no wait without failures')

-- Wrong attempts build up a wait.
for _ = 1, 5 do
    millis = millis + 100000
    local ok = lock.try_unlock('0000')
    check(not ok, 'wrong pin refused')
end
check(lock.fail_count() == 5, 'fail count persisted')
check(lock.cooldown_remaining() > 0, 'cooldown after failures')

-- Reboot: millis() restarts at 0; the wait must start over, not vanish.
millis = 0
lock = load()
lock.arm_at_boot()
check(lock.cooldown_remaining() == 16000, 'cooldown restarted after reboot: ' .. lock.cooldown_remaining())
check(select(2, lock.try_unlock('1234')) == 'cooldown', 'right pin refused during cooldown')

millis = 16000
check(lock.try_unlock('1234') == true, 'right pin accepted after wait')
check(not lock.is_locked(), 'unlocked')
check(remote_locked == false, 'remote gate open after unlock')
check(lock.fail_count() == 0, 'fail count reset')

lock.lock()
check(remote_locked == true, 'lock() closes remote gate')
lock.clear()
check(remote_locked == false, 'clear() opens remote gate')
lock = load()
check(lock.arm_at_boot() == false, 'not armed when off')
check(not lock.is_locked(), 'off stays unlocked')

-- With ez.crypto.pbkdf2_sha256 present the KDF runs in C++ (issue #449):
-- a secret stored by the Lua loop still verifies when the binding returns
-- the same standard PBKDF2 value. The stand-in binding reproduces the
-- Lua loop over the mock HMAC, so equality here checks argument order,
-- dkLen and the iteration count read back from the stored blob.
assert(lock.setup('pin', '5678'))
local calls = {}
ez.crypto.pbkdf2_sha256 = function(pw, salt, iters, len)
    calls[#calls + 1] = { pw = pw, salt = salt, iters = iters, len = len }
    local u = ez.crypto.hmac_sha256(pw, salt .. '\0\0\0\1')
    local t = u
    for _ = 2, iters do
        u = ez.crypto.hmac_sha256(pw, u)
        local x = {}
        for i = 1, #t do x[i] = string.char(t:byte(i) ~ u:byte(i)) end
        t = table.concat(x)
    end
    return t:sub(1, len)
end
lock = load()
lock.arm_at_boot()
check(lock.try_unlock('5678') == true, 'legacy secret verifies via binding')
check(#calls == 1 and calls[1].pw == '5678' and calls[1].iters == 50000
      and calls[1].len == 32 and calls[1].salt == string.rep('s', 16),
      'binding called with pin, salt, 50000, 32')
lock.lock()
check(lock.try_unlock('9999') ~= true, 'wrong pin refused via binding')
ez.crypto.pbkdf2_sha256 = function() error('boom') end
millis = millis + 1000000
local ok, why = lock.try_unlock('5678')
check(not ok and why == 'kdf failure', 'binding error is a kdf failure, not a match')
lock.clear()

if failures > 0 then os.exit(1) end
print('lockscreen: ok')
