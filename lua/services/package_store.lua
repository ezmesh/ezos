-- Package store client (issue #206 phase 3): fetch the signed index for
-- the device's release channel, download packages and install them.
--
-- Index:   <base>/<channel>/index.json + index.json.sig, base
--          https://ezme.sh/packages (GitHub Pages, published by
--          .github/workflows/docs.yml). Format: lua/util/store_index.lua.
-- Channel: the firmware update channel (pref ota_channel: main / test).
-- Trust:   the index signature (store key, services.packages.store_pubkey)
--          plus the archive sha256 it lists; install_file then checks the
--          package's own manifest.sig and every file hash again.
--
-- A verified index is cached under /fs/pkg/store/<channel>.json (+ .sig)
-- so revocations still apply offline (services.packages.revoked) and an
-- older index can not be replayed later (store_index.is_rollback).
--
-- Downloads use HTTP Range requests of CHUNK bytes each so progress can
-- be shown and no single response nears ez.http's 128 KB cap; a server
-- that ignores Range (200 with the whole body) is accepted as well.
-- Everything that touches the network must run inside a coroutine.

local packages = require("services.packages")
local si       = require("util.store_index")

local M = {}

M.BASE_URL     = "https://ezme.sh/packages"
M.DEV_URL_PREF = "pkg_dev_url"
M.INCOMING_DIR = "/fs/pkg/incoming"
M.CHUNK        = 48 * 1024
M.MAX_SIZE     = 4 * 1024 * 1024

local last = nil   -- { channel, doc } of the last verified index, RAM only

local function deps()
    return { verify = ez.crypto.ed25519_verify, decode = ez.storage.json_decode }
end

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

--- Store channel name ("main" / "test") from the firmware update pref.
--- @function channel()
function M.channel()
    local uc = require("services.update_check")
    local idx = tonumber(ez.storage.get_pref("ota_channel", 1)) or 1
    local ch = uc.CHANNELS[idx] or uc.CHANNELS[1]
    return ch.label
end

--- Index base URL. Development builds may override it with pref
--- pkg_dev_url (for a locally served, test-key-signed index).
--- @function base_url()
function M.base_url()
    if packages.dev_build() then
        local u = ez.storage.get_pref(M.DEV_URL_PREF, "")
        if type(u) == "string" and u:match("^https?://") then return (u:gsub("/+$", "")) end
    end
    return M.BASE_URL
end

--- URL of `file` in the store directory for `channel`.
--- @function url_for(channel, file)
function M.url_for(channel, file)
    return M.base_url() .. "/" .. channel .. "/" .. file
end

local function cache_path(channel) return packages.STORE_CACHE_DIR .. "/" .. channel .. ".json" end

local function cached_doc(channel, pub)
    local raw = ez.storage.read_file(cache_path(channel))
    local sig = ez.storage.read_file(cache_path(channel) .. ".sig")
    if not raw or not sig then return nil end
    return si.verify(raw, sig, pub, channel, deps())
end

--- Last verified index of this session ({channel, doc}) or nil.
--- @function last_index()
function M.last_index() return last end

--- Fetch and verify the index for `channel` (default: M.channel()).
--- Returns the index table or nil, reason. Coroutine only.
--- @function fetch_index(channel)
function M.fetch_index(channel)
    channel = channel or M.channel()
    if not (ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected()) then
        return nil, "Wi-Fi not connected."
    end
    local pub = packages.store_pubkey()
    if not pub then return nil, "Store key not configured in this firmware." end
    local url = M.url_for(channel, "index.json")
    local r = ez.http.fetch(url, { timeout = 15000 })
    if not r or not r.ok or r.status ~= 200 or not r.body then
        return nil, "Index download failed (" ..
            ((r and r.error) or ("HTTP " .. tostring(r and r.status))) .. ")"
    end
    local s = ez.http.fetch(url .. ".sig", { timeout = 15000 })
    if not s or not s.ok or s.status ~= 200 or not s.body then
        return nil, "Index signature download failed (" ..
            ((s and s.error) or ("HTTP " .. tostring(s and s.status))) .. ")"
    end
    local sig = s.body
    -- CI publishes the raw 64-byte signature; base64 text is accepted too.
    if #sig ~= 64 then
        local trimmed = sig:gsub("%s", "")
        sig = ez.crypto.base64_decode(trimmed) or sig
    end
    local doc, err = si.verify(r.body, sig, pub, channel, deps())
    if not doc then return nil, err end
    local old = cached_doc(channel, pub)
    if si.is_rollback(doc, old) then
        return nil, "Store index is older than one seen before (" .. doc.generated .. ")."
    end
    if mkdir_p(packages.STORE_CACHE_DIR) then
        local atomic = require("util.atomic_file")
        atomic.write(cache_path(channel) .. ".sig", sig)
        atomic.write(cache_path(channel), r.body)
    end
    last = { channel = channel, doc = doc }
    return doc
end

--- Rows for the store screen: util.store_index.classify against the
--- installed registry and this firmware.
--- @function rows(doc)
function M.rows(doc)
    local installed = {}
    for _, rec in ipairs(packages.list()) do installed[rec.id] = rec end
    return si.classify(doc, installed, packages.PKG_API, packages.firmware_version())
end

--- Download an index entry to /fs/pkg/incoming/<id>.ezpkg and check its
--- size and sha256. on_progress(done, total) is called after each chunk.
--- Returns the path or nil, reason. Coroutine only.
--- @function download(entry, on_progress)
function M.download(entry, on_progress)
    if entry.size > M.MAX_SIZE then return nil, "package too large" end
    if not mkdir_p(M.INCOMING_DIR) then return nil, "cannot create " .. M.INCOMING_DIR end
    local path = M.INCOMING_DIR .. "/" .. entry.id .. ".ezpkg"
    ez.storage.remove(path)
    local done = 0
    while done < entry.size do
        local last_byte = math.min(done + M.CHUNK, entry.size) - 1
        local r
        for attempt = 1, 3 do
            r = ez.http.fetch(entry.url, {
                timeout = 30000,
                headers = { Range = "bytes=" .. done .. "-" .. last_byte },
            })
            if r and r.ok and (r.status == 206 or r.status == 200) and r.body then break end
            if attempt < 3 then wait_ms(1000 * attempt) end
        end
        if not (r and r.ok and r.body) then
            ez.storage.remove(path)
            return nil, "download failed (" .. ((r and r.error) or ("HTTP " .. tostring(r and r.status))) .. ")"
        end
        local body = r.body
        if r.status == 200 then
            -- Range ignored: the body is the whole file.
            if #body ~= entry.size then
                ez.storage.remove(path)
                return nil, "download has the wrong size"
            end
            ez.storage.remove(path)
            if not ez.storage.write_file(path, body) then return nil, "write failed" end
            done = entry.size
        elseif r.status == 206 then
            if #body ~= last_byte - done + 1 then
                ez.storage.remove(path)
                return nil, "server sent the wrong range"
            end
            if not ez.storage.append_file(path, body) then
                ez.storage.remove(path)
                return nil, "write failed"
            end
            done = done + #body
        else
            ez.storage.remove(path)
            return nil, "HTTP " .. tostring(r.status)
        end
        body, r = nil, nil
        collectgarbage("step", 200)
        if on_progress then on_progress(done, entry.size) end
    end
    local data = ez.storage.read_file(path)
    if not data or #data ~= entry.size then
        ez.storage.remove(path)
        return nil, "download has the wrong size"
    end
    local digest = ez.crypto.bytes_to_hex(ez.crypto.sha256(data)):lower()
    data = nil
    if digest ~= entry.sha256:lower() then
        ez.storage.remove(path)
        return nil, "checksum mismatch: the download does not match the store index"
    end
    return path
end

--- Download and install an index entry. Revoked or incompatible
--- entries are refused before anything is downloaded. The display is
--- kept on (wakelock "pkg_store") for the duration. Returns the
--- registry record or nil, reason. Coroutine only.
--- @function install(entry, on_progress, doc)
function M.install(entry, on_progress, doc)
    doc = doc or (last and last.doc)
    local rv = si.revoked(doc, entry.id, entry.version, entry.manifest_sha256)
            or packages.revoked(entry.id, entry.version, entry.manifest_sha256)
    if rv then return nil, "this version was withdrawn from the store" end
    local problem = si.compat_problem(entry, packages.PKG_API, packages.firmware_version())
    if problem then return nil, problem end
    local screen = require("ezui.screen")
    screen.acquire_wakelock("pkg_store")
    local ok, rec, err = pcall(function()
        local path, derr = M.download(entry, on_progress)
        if not path then return nil, derr end
        local r, ierr = packages.install_file(path, {
            source          = "store",
            manifest_sha256 = entry.manifest_sha256,
            require_signed  = true,
            allow_replace   = true,
        })
        ez.storage.remove(path)
        return r, ierr
    end)
    screen.release_wakelock("pkg_store")
    if not ok then return nil, tostring(rec) end
    return rec, err
end

--- @pref pkg_dev_url
--- Base URL replacing https://ezme.sh/packages; read only by -DEZ_STORE_DEV=1 builds.

return M
