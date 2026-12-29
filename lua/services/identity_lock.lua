-- services/identity_lock: passphrase protection of the identity keys
-- (issue #118).
--
-- The crypto runs in C++ (src/mesh/identity_wrap.cpp, exposed as
-- ez.identity.wrap / unlock_with_passphrase / unwrap /
-- change_passphrase): PBKDF2-SHA256 derives a key from the passphrase,
-- AES-256-GCM seals the MeshCore Ed25519 and Meshtastic X25519 private
-- keys into the NVS blob `id_wrap`. The private keys never reach Lua;
-- this module only checks arguments for the UI and posts
-- `identity/unlocked`. The failed-attempt counter and back-off live in
-- screens/onboarding/passphrase.lua.

local lock = {}

-- Shortest passphrase accepted for a new wrap or a change (the C++ side
-- enforces the same limit). Unlocking an existing wrap accepts any length.
lock.MIN_LEN = 6

local function bindings()
    return ez.identity and ez.identity.wrap and ez.identity
end

local function str_arg(p) return type(p) == "string" and p ~= "" end

--- True when a wrapped private-key blob currently exists in NVS,
--- regardless of whether the in-memory identity is locked or unlocked.
--- @function is_wrapped()
function lock.is_wrapped()
    return ez.identity and ez.identity.is_wrapped() or false
end

--- True when the identity is locked (wrapped blob exists AND the
--- plaintext private key is not in RAM). Boot-time predicate.
--- @function is_locked()
function lock.is_locked()
    return ez.identity and ez.identity.is_locked() or false
end

--- Encrypt the identity keys under `passphrase`. Returns true, or
--- false + reason. A power cut part-way leaves the device unwrapped.
--- @function wrap(passphrase)
function lock.wrap(passphrase)
    if not str_arg(passphrase) then return false, "passphrase required" end
    if #passphrase < lock.MIN_LEN then return false, "passphrase too short" end
    local id = bindings()
    if not id then return false, "ez.identity bindings missing" end
    return id.wrap(passphrase)
end

--- Boot-time unlock: decrypts the keys into RAM and posts
--- `identity/unlocked`. Returns true, or false + reason ("auth failed"
--- for a wrong passphrase).
--- @function unlock(passphrase, node_name)
function lock.unlock(passphrase, node_name)
    if not str_arg(passphrase) then return false, "passphrase required" end
    local id = bindings()
    if not id then return false, "ez.identity bindings missing" end
    local ok, err = id.unlock_with_passphrase(passphrase, node_name)
    if not ok then return false, err end
    -- Encrypted message history (services/history_store) loads on this.
    -- ez.bus.post only takes a string or table payload.
    ez.bus.post("identity/unlocked", { unlocked = true })
    return true
end

--- "Remove passphrase": store the keys in plaintext again and delete the
--- wrapped blob. Only while unlocked.
--- @function remove(passphrase)
function lock.remove(passphrase)
    if not lock.is_wrapped() then return false, "not wrapped" end
    if lock.is_locked() then return false, "unlock first" end
    if not str_arg(passphrase) then return false, "passphrase required" end
    local id = bindings()
    if not id then return false, "ez.identity bindings missing" end
    return id.unwrap(passphrase)
end

--- "Change passphrase": re-seal the keys under `new_pass`. If the new
--- blob fails its read-back check the old one is restored.
--- @function change(old_pass, new_pass)
function lock.change(old_pass, new_pass)
    if not str_arg(new_pass) then return false, "new passphrase required" end
    if #new_pass < lock.MIN_LEN then return false, "passphrase too short" end
    if not str_arg(old_pass) then return false, "passphrase required" end
    local id = bindings()
    if not id then return false, "ez.identity bindings missing" end
    return id.change_passphrase(old_pass, new_pass)
end

--- @pref id_wrap
--- Wrapped identity blob; use wrap/remove/change rather than writing it directly.

--- @bus identity/unlocked
--- The passphrase-wrapped identity was unlocked; encrypted message
--- history loads on this.
--- @payload { unlocked = true }

return lock
