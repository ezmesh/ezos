-- Run: lua tools/tests/identity_lock.lua
-- Host test for services/identity_lock with the Meshtastic key: mocks of
-- ez.identity and ez.meshtastic follow the C++ rules in
-- src/lua/bindings/identity_bindings.cpp and meshtastic_bindings.cpp.
package.path = 'lua/?.lua;' .. package.path

local PUB = string.rep('P', 32)
local nvs, ram

local function reset_device(opts)
    opts = opts or {}
    nvs = { privkey = string.rep('K', 64), mt = opts.mt }
    ram = { locked = false, mt = nil, from_wrap = false }
end

-- Boot: same rollback as Identity::init (plain + wrapped -> drop wrap).
local function reboot()
    if nvs.privkey and nvs.id_wrap then nvs.id_wrap = nil end
    ram = { locked = nvs.id_wrap ~= nil, mt = nil, from_wrap = false }
end

local fresh = 0
ez = {
    log = function() end,
    bus = { post = function() end },
    mesh = { get_public_key_hex = function() return string.rep('50', 32) end },
    crypto = {
        hex_to_bytes = function() return PUB end,
        random_bytes = function(n) return string.rep('r', n) end,
        pbkdf2_sha256 = function(p) return 'kek:' .. p end,
        aes_gcm_encrypt = function(k, _, pt, aad) return k .. '\0' .. aad .. pt end,
        aes_gcm_decrypt = function(k, _, ct, aad)
            local h = k .. '\0' .. aad
            if ct:sub(1, #h) ~= h then return nil end
            return ct:sub(#h + 1)
        end,
    },
    identity = {
        is_wrapped = function() return nvs.id_wrap ~= nil end,
        is_locked = function() return ram.locked end,
        get_privkey_for_wrap = function()
            if ram.locked or nvs.id_wrap then return nil end
            return nvs.privkey
        end,
        read_wrapped_blob = function() return nvs.id_wrap end,
        write_wrapped_blob = function(b) nvs.id_wrap = b; return true end,
        delete_wrapped_blob = function() nvs.id_wrap = nil; return true end,
        delete_plain_privkey = function() nvs.privkey = nil; return true end,
        write_plain_privkey = function(p)
            if ram.locked then return false end
            nvs.privkey = p; return true
        end,
        unlock = function()
            if not ram.locked then return false end
            ram.locked = false; return true
        end,
    },
}
local function wrapped() return nvs.id_wrap ~= nil end
local function new_key() fresh = fresh + 1; return string.format('%-32s', 'M' .. fresh) end
local function ensure()
    if ram.mt then return true end
    if ram.locked then return false end
    if nvs.mt then ram.mt = nvs.mt; ram.from_wrap = false; return true end
    if wrapped() then return false end
    nvs.mt = new_key(); ram.mt = nvs.mt; return true
end
ez.meshtastic = {
    public_key = function() return ensure() and ('pub:' .. ram.mt) or nil end,
    get_privkey_for_wrap = function()
        if ram.locked then return nil end
        if not ram.mt then
            if nvs.mt then ram.mt = nvs.mt
            elseif wrapped() then ram.mt = new_key()
            elseif not ensure() then return nil end
            ram.from_wrap = false
        end
        if ram.from_wrap then return nil end
        return ram.mt
    end,
    load_key = function(k)
        if #k ~= 32 or ram.locked then return false end
        ram.mt = k; ram.from_wrap = true; return true
    end,
    delete_plain_key = function()
        if not (wrapped() and not ram.locked and ram.mt) then return false end
        nvs.mt = nil; ram.from_wrap = true; return true
    end,
    write_plain_key = function(k)
        if #k ~= 32 or not wrapped() or ram.locked then return false end
        nvs.mt = k; ram.mt = k; ram.from_wrap = false; return true
    end,
    has_plain_key = function() return nvs.mt ~= nil end,
}

local lock = require('services.identity_lock')

local function v1_blob(pass)
    local ct = ez.crypto.aes_gcm_encrypt('kek:' .. pass, '', string.rep('K', 64), PUB)
    return 'EZL1\1\1' .. string.char(0xA0, 0x86, 1, 0) .. '\1r\1r'
        .. string.char(#ct & 0xFF, #ct >> 8) .. ct
end

-- 1. Wrap with an existing key: plaintext gone, locked PKI refuses
--    without generating, unlock restores the same key, trapdoor holds.
reset_device({ mt = string.format('%-32s', 'orig') })
local pub0 = ez.meshtastic.public_key()
assert(lock.wrap('pw-test1'))
assert(nvs.mt == nil and nvs.privkey == nil and wrapped())
assert(nvs.id_wrap:byte(5) == 2)
reboot()
assert(ez.meshtastic.public_key() == nil and nvs.mt == nil and fresh == 0)
assert(not lock.unlock('bad'))
assert(lock.unlock('pw-test1'))
assert(ez.meshtastic.public_key() == pub0 and nvs.mt == nil)
assert(ez.meshtastic.get_privkey_for_wrap() == nil)

-- 2. Change passphrase keeps the key; remove restores the plaintext.
assert(lock.change('pw-test1', 'pw-test2'))
reboot(); assert(lock.unlock('pw-test2')); assert(ez.meshtastic.public_key() == pub0)
assert(lock.remove('pw-test2'))
assert(not wrapped() and nvs.privkey and nvs.mt)
reboot(); assert(not ram.locked and ez.meshtastic.public_key() == pub0)

-- 3. Device without a Meshtastic key: wrap creates one inside the blob.
reset_device()
assert(lock.wrap('pw-test1') and nvs.mt == nil and fresh == 1)
reboot(); assert(lock.unlock('pw-test1')); assert(ez.meshtastic.public_key())

-- 4. Legacy v1 blob with plaintext key: unlock migrates to v2, same key.
reset_device({ mt = string.format('%-32s', 'legacy') })
local pub1 = ez.meshtastic.public_key()
local f = fresh
nvs.privkey = nil
nvs.id_wrap = v1_blob('pw-test1')
reboot()
assert(ez.meshtastic.public_key() == nil)
assert(lock.unlock('pw-test1'))
assert(nvs.id_wrap:byte(5) == 2 and nvs.mt == nil and fresh == f)
reboot(); assert(lock.unlock('pw-test1')); assert(ez.meshtastic.public_key() == pub1)

-- 5. Legacy v1 blob without any key: unlock adds a fresh one.
reset_device()
nvs.privkey = nil
nvs.id_wrap = v1_blob('pw-test1')
reboot(); assert(lock.unlock('pw-test1'))
local pub2 = assert(ez.meshtastic.public_key())
assert(nvs.mt == nil and nvs.id_wrap:byte(5) == 2)
reboot(); assert(lock.unlock('pw-test1')); assert(ez.meshtastic.public_key() == pub2)

-- 6. Power cut between the Ed25519 and Meshtastic deletes during wrap:
--    the leftover plaintext is removed on unlock.
reset_device({ mt = string.format('%-32s', 'cut') })
local real = ez.meshtastic.delete_plain_key
ez.meshtastic.delete_plain_key = function() return false end
assert(not lock.wrap('pw-test1'))
ez.meshtastic.delete_plain_key = real
assert(nvs.mt and nvs.privkey == nil)
reboot(); assert(lock.unlock('pw-test1')); assert(nvs.mt == nil)

-- 7. Failure before the Ed25519 delete: boot rolls the wrap back.
reset_device({ mt = string.format('%-32s', 'rb') })
local dp = ez.identity.delete_plain_privkey
ez.identity.delete_plain_privkey = function() return false end
assert(not lock.wrap('pw-test1'))
ez.identity.delete_plain_privkey = dp
reboot(); assert(not wrapped() and nvs.mt and not ram.locked)

-- New and changed passphrases have a minimum length.
local short_ok, short_err = lock.wrap('abc')
assert(not short_ok and short_err == 'passphrase too short')

print('identity_lock: ok')
