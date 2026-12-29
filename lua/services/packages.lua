-- Installed Lua packages (.ezpkg): registry, installer, loader.
--
-- A package is a set of Lua (and data) files plus a manifest.json,
-- shipped as one .ezpkg archive (format: lua/util/ezpkg.lua). This
-- service installs archives into /fs/pkg/<id>/ (LittleFS) or
-- /sd/pkg/<id>/, keeps a registry in /fs/pkg/index.json, removes
-- packages, and makes `require("pkg.<id>.<module>")` resolve to the
-- installed files so the launcher can open them like built-in apps.
--
-- Trust model (v1, see issue #206):
--   * An archive may carry manifest.sig, an Ed25519 signature over the
--     exact manifest.json bytes. It is checked against STORE_PUBKEY_HEX.
--     A present-but-invalid signature is always refused.
--   * Everything else is a sideload. Sideloads need the `pkg_sideload`
--     pref turned on (Settings -> Apps) and an explicit confirmation
--     from the caller (opts.allow_unsigned).
--   * Every file is checked against the manifest's size + sha256
--     before the new version replaces the old one.
--
-- Packages run with the same ez.* access as built-in Lua: there is no
-- sandbox. The manifest's `permissions` list is informational only.

local ezpkg = require("util.ezpkg")

local M = {}

-- Package API level offered by this firmware. Bump when a module that
-- packages may use (ez.*, ezui.*, engine.*) is removed or changes
-- incompatibly; additive changes do not bump it. Packages built for
-- an api older than PKG_API - SUPPORT_WINDOW are marked "needs update".
M.PKG_API        = 1
M.SUPPORT_WINDOW = 1

-- Ed25519 public key (hex) of the package store (issue #206 phase 2).
-- The firmware copy (ez.crypto.store_pubkey, src/store_pubkey.cpp) is
-- used when present; this constant is the fallback for firmware that
-- predates the binding and must stay identical to it. Packages whose
-- manifest.sig verifies against it install without the sideload gate.
M.STORE_PUBKEY_HEX = "36b05e452ce80ce8bea5f61c4e3ed0e495fe04ea2e91d6cf4f685a2b6a0ef61b"

-- Development builds (-DEZ_STORE_DEV=1, see ez.crypto.store_pubkey)
-- read a replacement store key from this pref. Release builds ignore it.
M.DEV_KEY_PREF   = "pkg_dev_key"
-- Signed store indexes cached by services.package_store, one per
-- channel; consulted here for revocations.
M.STORE_CACHE_DIR = "/fs/pkg/store"

M.REGISTRY_PATH  = "/fs/pkg/index.json"
M.INBOX_DIR      = "/sd/pkg/inbox"
M.SIDELOAD_PREF  = "pkg_sideload"
-- Packages declaring more than this install_size go to SD by default.
M.SD_THRESHOLD   = 512 * 1024

local ROOTS = { fs = "/fs/pkg", sd = "/sd/pkg" }

local registry      -- cached { [id] = record }, loaded on first use
local searcher_installed = false
local file_hashes  -- defined below; used by install_file

-- ---------------------------------------------------------------------
-- Filesystem helpers
-- ---------------------------------------------------------------------

local function dirname(p) return p:match("^(.*)/[^/]*$") or "" end

-- mkdir every missing level of `path` (ez.storage.mkdir does not
-- create parents).
local function mkdir_p(path)
    local cur = ""
    for seg in path:gmatch("[^/]+") do
        cur = cur .. "/" .. seg
        if cur ~= "/fs" and cur ~= "/sd" and not ez.storage.exists(cur) then
            ez.storage.mkdir(cur)
        end
    end
    return ez.storage.exists(path)
end

-- Recursively delete a directory. Refuses anything outside a package
-- root so a bad id or path can never wipe unrelated files.
local function rm_rf(path)
    if not (path:find("^/fs/pkg/.") or path:find("^/sd/pkg/.")) then
        error("rm_rf outside package roots: " .. path)
    end
    if not ez.storage.exists(path) then return true end
    local entries = ez.storage.list_dir(path)
    if entries then
        for _, e in ipairs(entries) do
            local name = (e.name or ""):match("[^/]+$")
            if name then
                local child = path .. "/" .. name
                if e.is_dir then rm_rf(child) else ez.storage.remove(child) end
            end
        end
    end
    return ez.storage.rmdir(path) or not ez.storage.exists(path)
end

local function location_available(loc)
    if loc == "sd" then
        return ez.storage.is_sd_available and ez.storage.is_sd_available() or false
    end
    return true
end

-- ---------------------------------------------------------------------
-- Registry
-- ---------------------------------------------------------------------

-- A registry record is used without further checks by install_dir(),
-- launch_problem() and list_launchable(), so a hand-edited or corrupt
-- index.json is filtered here: a record that fails is dropped (and the
-- package can be reinstalled) instead of breaking every later caller.
local function valid_record(rec)
    if type(rec) ~= "table" then return false end
    local ezpkg = require("util.ezpkg")
    if type(rec.id) ~= "string" or not rec.id:match("^[a-z0-9_]+$") or #rec.id > 12
            or ezpkg.RESERVED_IDS[rec.id] then
        return false
    end
    if rec.location ~= nil and not ROOTS[rec.location] then return false end
    if type(rec.api) ~= "number" then return false end
    if type(rec.entry) ~= "string" then return false end
    for _, k in ipairs({ "name", "summary", "icon", "category", "version" }) do
        if rec[k] ~= nil and type(rec[k]) ~= "string" then return false end
    end
    if rec.files ~= nil and type(rec.files) ~= "table" then return false end
    return true
end

local function load_registry()
    if registry then return registry end
    registry = {}
    local raw = require("util.atomic_file").read(M.REGISTRY_PATH)
    if raw then
        local ok, doc = pcall(ez.storage.json_decode, raw or "")
        if ok and type(doc) == "table" and type(doc.packages) == "table" then
            for _, rec in pairs(doc.packages) do
                if valid_record(rec) then
                    registry[rec.id] = rec
                else
                    ez.log("[packages] dropping malformed registry record")
                end
            end
        else
            ez.log("[packages] registry unreadable, starting empty")
        end
    end
    return registry
end

-- Write the registry via a temp file + rename so a power cut leaves
-- either the old or the new index, never a truncated one.
local function save_registry()
    local list = {}
    for _, rec in pairs(registry) do list[#list + 1] = rec end
    table.sort(list, function(a, b) return a.id < b.id end)
    local text = ez.storage.json_encode({ format = 1, packages = list })
    if not text or not mkdir_p(ROOTS.fs) then return false end
    return require("util.atomic_file").write(M.REGISTRY_PATH, text)
end

--- Drop cached state; the next call reloads index.json. Used by tests
--- and after an external tool rewrote the registry.
--- @function reset_cache()
function M.reset_cache() registry = nil end

--- Return the installed registry record for package id or nil.
--- @function get(id)
function M.get(id) return load_registry()[id] end

--- Installed packages sorted by name.
--- @function list()
function M.list()
    local out = {}
    for _, rec in pairs(load_registry()) do out[#out + 1] = rec end
    table.sort(out, function(a, b) return (a.name or a.id) < (b.name or b.id) end)
    return out
end

--- Return the filesystem installation root for registry record rec.
--- @function install_dir(rec)
function M.install_dir(rec) return ROOTS[rec.location or "fs"] .. "/" .. rec.id end

-- ---------------------------------------------------------------------
-- Prefs / environment
-- ---------------------------------------------------------------------

--- Return whether unsigned package sideloading is enabled.
--- @function sideload_enabled()
function M.sideload_enabled()
    return ez.storage.get_pref(M.SIDELOAD_PREF, "0") == "1"
end

--- Persist boolean on as the unsigned-sideload preference.
--- @function set_sideload(on)
function M.set_sideload(on)
    ez.storage.set_pref(M.SIDELOAD_PREF, on and "1" or "0")
end

--- Running firmware version ("0.0.113"), or nil on builds without one.
--- @function firmware_version()
function M.firmware_version()
    local ok, info = pcall(ez.system.get_firmware_info)
    if ok and type(info) == "table" then return info.version end
    return nil
end

--- True on development builds that accept a replacement store key and
--- index URL from prefs (ez.crypto.store_pubkey's second value).
--- @function dev_build()
function M.dev_build()
    if not (ez.crypto and ez.crypto.store_pubkey) then return false end
    local _, dev = ez.crypto.store_pubkey()
    return dev == true
end

--- 32-byte store public key this device trusts, or nil.
--- @function store_pubkey()
function M.store_pubkey()
    if M.dev_build() then
        local hex = ez.storage.get_pref(M.DEV_KEY_PREF, "")
        if type(hex) == "string" and #hex == 64 and not hex:find("[^0-9a-fA-F]") then
            return ez.crypto.hex_to_bytes(hex)
        end
    end
    if ez.crypto and ez.crypto.store_pubkey then
        local pub = ez.crypto.store_pubkey()
        if pub then return pub end
    end
    if not M.STORE_PUBKEY_HEX then return nil end
    return ez.crypto.hex_to_bytes(M.STORE_PUBKEY_HEX)
end
local store_pubkey = M.store_pubkey

--- Revocation entry for (id, version, manifest_sha256) from any cached
--- signed store index, or nil. Each cached index is re-verified against
--- the store key before it is trusted, so editing the cache can not
--- un-revoke anything (and an unverifiable cache is ignored).
--- @function revoked(id, version, manifest_sha256)
function M.revoked(id, version, manifest_sha256)
    local pub = store_pubkey()
    if not pub or not ez.storage.exists(M.STORE_CACHE_DIR) then return nil end
    local si = require("util.store_index")
    for _, e in ipairs(ez.storage.list_dir(M.STORE_CACHE_DIR) or {}) do
        local name = (e.name or ""):match("[^/]+$") or ""
        local ch = name:match("^([a-z]+)%.json$")
        if ch then
            local base = M.STORE_CACHE_DIR .. "/" .. name
            local raw, sig = ez.storage.read_file(base), ez.storage.read_file(base .. ".sig")
            local doc = raw and sig and si.verify(raw, sig, pub, ch, {
                verify = ez.crypto.ed25519_verify, decode = ez.storage.json_decode })
            local r = doc and si.revoked(doc, id, version, manifest_sha256)
            if r then return r end
        end
    end
    return nil
end

local function sha256_hex(data)
    return ez.crypto.bytes_to_hex(ez.crypto.sha256(data)):lower()
end

-- Reasons a manifest cannot run on this firmware, or nil.
local function compat_problem(m)
    if m.api > M.PKG_API then
        return "needs package API " .. m.api .. ", firmware has " .. M.PKG_API
    end
    if m.min_firmware then
        local fw = M.firmware_version()
        if fw and ezpkg.compare_versions(fw, m.min_firmware) == -1 then
            return "needs firmware " .. m.min_firmware .. " or newer"
        end
    end
    return nil
end

-- ---------------------------------------------------------------------
-- Inspect / install / uninstall
-- ---------------------------------------------------------------------

--- Read an archive and report what installing it would mean, without
--- writing anything. Returns info or nil, reason:
---   { path, manifest, trust = "signed"|"unsigned", existing = record|nil,
---     problem = string|nil, downgrade = bool, replaces_signed = bool }
--- `problem` is a hard blocker (incompatible); the other flags need an
--- explicit confirmation from the user.
--- @function inspect_file(path)
function M.inspect_file(path)
    local pkg, manifest, mbytes, sig = ezpkg.inspect(path)
    if not pkg then return nil, manifest end
    local trust = ezpkg.signature_state(mbytes, sig, store_pubkey())
    if trust == "invalid" then
        return nil, "signature does not match -- package was modified"
    end
    local existing = load_registry()[manifest.id]
    local info = {
        path = path, pkg = pkg, manifest = manifest,
        manifest_bytes = mbytes, sig = sig, trust = trust,
        existing = existing, problem = compat_problem(manifest),
    }
    info.manifest_sha256 = sha256_hex(mbytes)
    local rv = M.revoked(manifest.id, manifest.version, info.manifest_sha256)
    if rv then
        info.problem = "version " .. manifest.version .. " was withdrawn from the store"
            .. (type(rv.reason) == "string" and (": " .. rv.reason) or "")
    end
    if existing then
        info.downgrade = ezpkg.compare_versions(manifest.version, existing.version) == -1
        info.replaces_signed = existing.signed and trust ~= "signed" or false
    end
    return info
end

local function unload_modules(id)
    local prefix = "pkg." .. id
    for name in pairs(package.loaded) do
        if name == prefix or name:sub(1, #prefix + 1) == prefix .. "." then
            package.loaded[name] = nil
        end
    end
end

--- Install an .ezpkg. opts:
---   source         "sideload" | "store" | "console" | "peer" (registry tag)
---   allow_unsigned true once the user confirmed an unsigned install
---   allow_replace  true once the user confirmed a downgrade or replacing
---                  a signed package with an unsigned one
---   location       "fs" | "sd" (default: fs unless install_size is large)
---   manifest_sha256 expected manifest digest (store index); mismatch refuses
---   require_signed true to refuse anything without a valid store signature
--- Returns the registry record, or nil, reason. On any failure the
--- previously installed version (if any) is left in place.
--- @function install_file(path, opts)
function M.install_file(path, opts)
    opts = opts or {}
    local info, err = M.inspect_file(path)
    if not info then return nil, err end
    local m = info.manifest

    if info.problem then return nil, info.problem end
    if opts.manifest_sha256 and opts.manifest_sha256:lower() ~= info.manifest_sha256 then
        return nil, "package does not match the store index"
    end
    if opts.require_signed and info.trust ~= "signed" then
        return nil, "store package is not signed"
    end
    if info.trust ~= "signed" then
        if not M.sideload_enabled() then
            return nil, "unsigned package: enable sideloading in Settings -> Apps"
        end
        if not opts.allow_unsigned then return nil, "unsigned package not confirmed" end
    end
    if (info.downgrade or info.replaces_signed) and not opts.allow_replace then
        return nil, info.downgrade and "older than the installed version"
            or "would replace a signed package with an unsigned one"
    end

    local loc = opts.location
    if not loc then
        loc = ((m.install_size or 0) > M.SD_THRESHOLD and location_available("sd")) and "sd" or "fs"
    end
    if not ROOTS[loc] then return nil, "bad location " .. tostring(loc) end
    if not location_available(loc) then return nil, "SD card not available" end

    local root    = ROOTS[loc]
    local staging = root .. "/.staging/" .. m.id
    local final   = root .. "/" .. m.id
    local old     = root .. "/.old/" .. m.id

    rm_rf(staging)
    if not mkdir_p(staging) then return nil, "cannot create " .. staging end

    local function fail(reason)
        pcall(rm_rf, staging)
        return nil, reason
    end

    -- Extract + verify every listed file into staging.
    for _, f in ipairs(m.files) do
        local data, rerr = ezpkg.read_entry(info.pkg, info.pkg.by_name[f.path])
        if not data then return fail(rerr) end
        if #data ~= f.size then return fail("size mismatch for " .. f.path) end
        local digest = ez.crypto.bytes_to_hex(ez.crypto.sha256(data)):lower()
        if digest ~= f.sha256:lower() then return fail("checksum mismatch for " .. f.path) end
        local dest = staging .. "/" .. f.path
        if not mkdir_p(dirname(dest)) then return fail("cannot create dir for " .. f.path) end
        if not ez.storage.write_file(dest, data) then return fail("write failed: " .. f.path) end
        data = nil
        collectgarbage("step", 200)
    end
    -- Keep the manifest and signature byte for byte so the package can
    -- later be re-exported (peer sharing) and re-verified.
    if not ez.storage.write_file(staging .. "/" .. ezpkg.MANIFEST, info.manifest_bytes) then
        return fail("write failed: manifest.json")
    end
    if info.sig and not ez.storage.write_file(staging .. "/" .. ezpkg.SIGNATURE, info.sig) then
        return fail("write failed: manifest.sig")
    end

    -- Swap: move the current install aside, move staging into place,
    -- and only delete the old copy once the registry is saved.
    unload_modules(m.id)
    rm_rf(old)
    local had_old = ez.storage.exists(final)
    if had_old then
        mkdir_p(dirname(old))
        if not ez.storage.rename(final, old) then return fail("cannot move old version aside") end
    end
    if not ez.storage.rename(staging, final) then
        if had_old then ez.storage.rename(old, final) end
        return fail("cannot move new version into place")
    end

    local reg = load_registry()
    local prev = reg[m.id]
    local rec = {
        id = m.id, name = m.name, summary = m.summary, version = m.version,
        api = m.api, min_firmware = m.min_firmware, category = m.category,
        icon = m.icon, entry = m.entry, permissions = m.permissions,
        location = loc, signed = info.trust == "signed",
        manifest_sha256 = info.manifest_sha256,
        files = file_hashes(m),
        source = opts.source or (info.trust == "signed" and "store" or "sideload"),
        installed_at = ez.system.get_time_unix and ez.system.get_time_unix() or 0,
    }
    reg[m.id] = rec
    if not save_registry() then
        reg[m.id] = prev
        rm_rf(final)
        if had_old then ez.storage.rename(old, final) end
        return nil, "cannot save package registry"
    end
    if had_old then rm_rf(old) end
    -- A reinstall to the other medium leaves the previous copy behind.
    if prev and prev.location ~= loc and location_available(prev.location) then
        pcall(rm_rf, M.install_dir(prev))
    end
    if ez.bus and ez.bus.post then ez.bus.post("packages/changed", { id = m.id }) end
    ez.log("[packages] installed " .. m.id .. " " .. m.version .. " (" .. rec.source .. ")")
    return rec
end

--- Remove an installed package and its registry entry. Prefs are left
--- alone (packages namespace theirs as pk_<id>... and highscores are
--- keyed by game id, so a reinstall picks them up again).
--- @function uninstall(id)
function M.uninstall(id)
    local reg = load_registry()
    local rec = reg[id]
    if not rec then return nil, "not installed" end
    unload_modules(id)
    if location_available(rec.location) then
        if not rm_rf(M.install_dir(rec)) then return nil, "could not delete files" end
    end
    reg[id] = nil
    if not save_registry() then
        reg[id] = rec
        return nil, "cannot save package registry"
    end
    if ez.bus and ez.bus.post then ez.bus.post("packages/changed", { id = id }) end
    ez.log("[packages] uninstalled " .. id)
    return true
end

--- .ezpkg files waiting in the SD inbox: { {name, path, size}... }.
--- @function list_inbox()
function M.list_inbox()
    local out = {}
    if not location_available("sd") or not ez.storage.exists(M.INBOX_DIR) then return out end
    for _, e in ipairs(ez.storage.list_dir(M.INBOX_DIR) or {}) do
        local name = (e.name or ""):match("[^/]+$")
        if name and not e.is_dir and name:lower():match("%.ezpkg$") then
            out[#out + 1] = { name = name, path = M.INBOX_DIR .. "/" .. name, size = e.size }
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

-- ---------------------------------------------------------------------
-- Loader
-- ---------------------------------------------------------------------

-- path -> lowercase sha256 hex for every file in a manifest.
file_hashes = function(m)
    local out = {}
    for _, f in ipairs(m.files or {}) do out[f.path] = f.sha256:lower() end
    return out
end

-- Expected sha256 of a file in an installed package. The registry lives
-- on internal flash, so a copy made at install time is what an SD-side
-- file is checked against; records from before that fall back to the
-- installed manifest.json.
local function expected_hash(rec, rel)
    if rec.files then return rec.files[rel] end
    local raw = ez.storage.read_file(M.install_dir(rec) .. "/" .. ezpkg.MANIFEST)
    if not raw then return nil end
    local ok, m = pcall(ez.storage.json_decode, raw)
    if not ok or type(m) ~= "table" then return nil end
    return file_hashes(m)[rel]
end

--- Why a package cannot be launched right now, or nil.
--- @function launch_problem(rec)
function M.launch_problem(rec)
    if not location_available(rec.location) then return "unavailable (SD missing)" end
    if rec.api > M.PKG_API then return "needs newer firmware" end
    if rec.api < M.PKG_API - M.SUPPORT_WINDOW then return "needs update" end
    return compat_problem(rec)
end

-- package.searchers entry: "pkg.<id>" loads the entry module,
-- "pkg.<id>.<a>.<b>" loads <install dir>/a/b.lua.
local function searcher(modname)
    local id, rest = modname:match("^pkg%.([a-z0-9_]+)%.?(.*)$")
    if not id then return nil end
    local rec = load_registry()[id]
    if not rec then return "\n\tno installed package '" .. id .. "'" end
    local rel
    if rest == "" then
        rel = rec.entry
    else
        rel = rest:gsub("%.", "/") .. ".lua"
    end
    if not ezpkg.valid_path(rel) then return "\n\tbad package module name" end
    local path = M.install_dir(rec) .. "/" .. rel
    if not location_available(rec.location) or not ez.storage.exists(path) then
        return "\n\tno file '" .. path .. "'"
    end
    local src = ez.storage.read_file(path)
    if not src then return "\n\tcannot read '" .. path .. "'" end
    -- Re-check the file against its install-time hash on every load: an
    -- SD card can be edited elsewhere after the package was installed.
    local want = expected_hash(rec, rel)
    local got = ez.crypto.bytes_to_hex(ez.crypto.sha256(src)):lower()
    if not want or got ~= want then
        error("package '" .. id .. "' file " .. rel .. " was modified since install; reinstall it")
    end
    local chunk, err = load(src, "@" .. path, "t")
    if not chunk then error("error loading module '" .. modname .. "':\n\t" .. err) end
    return chunk, path
end
M._searcher = searcher

--- Register the pkg.* searcher (idempotent). Runs at boot.
--- @function init()
function M.init()
    if not searcher_installed then
        table.insert(package.searchers, 2, searcher)
        searcher_installed = true
    end
    -- Finish an interrupted swap: if a package dir is missing but its
    -- moved-aside copy exists, put the old version back.
    for id, rec in pairs(load_registry()) do
        if location_available(rec.location) then
            local final = M.install_dir(rec)
            local old = ROOTS[rec.location] .. "/.old/" .. id
            if not ez.storage.exists(final) and ez.storage.exists(old) then
                ez.storage.rename(old, final)
            end
        end
    end
end

--- Menu entries for installed packages:
---   { id, title, subtitle, icon, category, mod = "pkg:<id>", problem }
--- @function list_launchable()
function M.list_launchable()
    local out = {}
    for _, rec in ipairs(M.list()) do
        local problem = M.launch_problem(rec)
        local subtitle = rec.summary or ""
        if problem then
            subtitle = problem
        elseif not rec.signed then
            subtitle = "[sideload] " .. subtitle
        end
        out[#out + 1] = {
            id = rec.id, title = rec.name or rec.id, subtitle = subtitle,
            icon = rec.icon, category = rec.category or "apps",
            mod = "pkg:" .. rec.id, problem = problem,
        }
    end
    return out
end

--- Require a package's entry module and push it as a screen.
--- Returns true, or nil, reason (the caller shows the reason).
--- @function launch(id)
function M.launch(id)
    local rec = load_registry()[id]
    if not rec then return nil, "not installed" end
    local problem = M.launch_problem(rec)
    if problem then return nil, problem end
    local ok, def = pcall(require, "pkg." .. id)
    if not ok then return nil, tostring(def) end
    if type(def) ~= "table" then return nil, "entry module did not return a screen" end
    local screen_mod = require("ezui.screen")
    local ok2, err = pcall(function()
        local init = def.initial_state and def.initial_state() or {}
        screen_mod.push(screen_mod.create(def, init))
    end)
    if not ok2 then return nil, tostring(err) end
    return true
end


--- @pref pkg_sideload
--- String 0/1, default 0; permit unsigned sideloads.

--- @pref pkg_dev_key
--- 64 hex digits; replacement store key, read only by -DEZ_STORE_DEV=1 builds.

--- @bus packages/changed
--- Package installed or uninstalled.
--- @payload {id}

return M
