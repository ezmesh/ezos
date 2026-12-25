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

if failures > 0 then os.exit(1) end
print('lockscreen: ok')
