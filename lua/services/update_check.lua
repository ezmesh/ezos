-- update_check: background "is a firmware update available?" check.
--
-- Fetches only manifest.json + manifest.json.sig for the release channel
-- the user picked in Settings > Firmware update (pref ota_channel),
-- verifies the Ed25519 signature exactly like the updater does, and
-- compares the signed build with the running firmware. The result is
-- cached in RAM (never persisted) and posted on the bus as
-- `update/status` so the Desktop notice stack can show it without doing
-- any network work itself.
--
-- Cost: a 10-minute timer that only compares numbers. A network check
-- runs when WiFi is already connected and the last check is older than
-- CHECK_MS (x2 in the frugal power tier, never in survival), or
-- RETRY_MS after a failed attempt. Pref `upd_check` = "0" turns it off.
--
-- The pure helpers (semver parsing, newer-than decision, changelog
-- summary) take plain tables so tools/tests/update_check.lua can run
-- them on the host.

local M = {}

M.CHANNELS = {
    { label = "main", tag = "rolling-main" },
    { label = "test", tag = "rolling-test" },
}

local OWNER, REPO = "ezmesh", "ezos"
local TICK_MS   = 10 * 60 * 1000
local CHECK_MS  = 4 * 60 * 60 * 1000
local RETRY_MS  = 30 * 60 * 1000
local FIRST_MS  = 45 * 1000

-- ---------------------------------------------------------------------------
-- Pure helpers
-- ---------------------------------------------------------------------------

--- Parse "X.Y.Z" (anything after the patch, such as "+test.abc1234", is
--- ignored). Returns { major, minor, patch } or nil.
--- @function parse_semver(s)
function M.parse_semver(s)
    if type(s) ~= "string" then return nil end
    local a, b, c = s:match("^v?(%d+)%.(%d+)%.(%d+)")
    if not a then return nil end
    return { tonumber(a), tonumber(b), tonumber(c) }
end

--- Compare two version strings by X.Y.Z only. Returns -1, 0 or 1, or nil
--- when either does not parse.
--- @function compare_versions(a, b)
function M.compare_versions(a, b)
    local va, vb = M.parse_semver(a), M.parse_semver(b)
    if not va or not vb then return nil end
    for i = 1, 3 do
        if va[i] ~= vb[i] then return va[i] < vb[i] and -1 or 1 end
    end
    return 0
end

--- Decide whether a verified manifest is newer than the running build.
--- `cur` is { sha, version, built_at } from ez.system.get_firmware_info().
--- Local builds ("0.1.2+dev.<sha7>") share the base version with CI
--- releases and carry their commit time as built_at
--- (scripts/build_version.py), so they order like any other build. A
--- build without an embedded SHA never reports an update, and neither
--- does a dirty build against a release of its own commit.
--- @function is_newer(manifest, cur)
function M.is_newer(manifest, cur)
    if type(manifest) ~= "table" or type(manifest.sha) ~= "string" then
        return false
    end
    cur = cur or {}
    local sha = cur.sha
    if type(sha) ~= "string" or sha == "" then return false end
    -- Same commit: up to date, or (dirty) local edits the release lacks.
    if manifest.sha:sub(1, 7) == sha:sub(1, 7) then return false end
    local cmp = M.compare_versions(manifest.version, cur.version)
    if cmp == 1 then return true end
    if cmp == -1 then return false end
    -- Same X.Y.Z (every test build of one main release) or unparsable:
    -- fall back to the build timestamp. ISO-8601 strings sort as text.
    local m_at, c_at = manifest.built_at, cur.built_at
    if type(m_at) == "string" and m_at ~= "" and type(c_at) == "string"
            and c_at ~= "" then
        return m_at > c_at
    end
    -- Same version and nothing to order the builds by (a local build
    -- carries no timestamp): do not nag.
    return false
end

local SUMMARY_TYPES = { feat = "New", fix = "Fix", perf = "Faster" }

--- Build short "what's new" lines from a parsed versions.json list
--- (newest first). Takes every feat/fix/perf entry from versions newer
--- than `cur_version` (X.Y.Z compare; a test build "0.1.2+test.x" counts
--- as 0.1.2). `clean` sanitises text for the bitmap fonts. Returns
--- (lines, total) where lines has at most `max` entries and total is the
--- number of matching entries.
--- @function summarize(versions, cur_version, max, clean)
function M.summarize(versions, cur_version, max, clean)
    max = max or 5
    clean = clean or function(s) return s end
    local lines, total = {}, 0
    if type(versions) ~= "table" then return lines, 0 end
    for _, v in ipairs(versions) do
        if type(v) ~= "table" then break end
        local cmp = M.compare_versions(v.version, cur_version)
        if cmp ~= nil and cmp <= 0 then break end
        local groups = type(v.groups) == "table" and v.groups or {}
        for _, gkey in ipairs({ "features", "fixes", "other" }) do
            local g = groups[gkey]
            if type(g) == "table" then
                for _, e in ipairs(g) do
                    local label = type(e) == "table" and SUMMARY_TYPES[e.type]
                    if label and type(e.description) == "string" then
                        total = total + 1
                        if #lines < max then
                            local d = clean(e.description) or ""
                            if #d > 0 then
                                d = d:sub(1, 1):upper() .. d:sub(2)
                            end
                            lines[#lines + 1] = label .. ": " .. d
                        end
                    end
                end
            end
        end
    end
    return lines, total
end

--- Short version label for compact UI: "0.1.3", or the short SHA for a
--- test build ("0.1.2+test.abc1234" -> "abc1234").
--- @function short_label(manifest)
function M.short_label(manifest)
    if type(manifest) ~= "table" then return "?" end
    local v = manifest.version
    if type(v) == "string" then
        local sha = v:match("%+test%.(%w+)$")
        if sha then return sha:sub(1, 7) end
        if #v <= 12 then return v end
    end
    return manifest.short_sha or (manifest.sha or "?"):sub(1, 7)
end

-- ---------------------------------------------------------------------------
-- Device side
-- ---------------------------------------------------------------------------

--- Release asset URL for a channel tag.
--- @function url_for(tag, file)
function M.url_for(tag, file)
    return "https://github.com/" .. OWNER .. "/" .. REPO ..
           "/releases/download/" .. tag .. "/" .. file
end

--- Tag of the channel picked in Settings > Firmware update.
--- @function channel_tag()
function M.channel_tag()
    local idx = tonumber(ez.storage.get_pref("ota_channel", 1)) or 1
    local ch = M.CHANNELS[idx] or M.CHANNELS[1]
    return ch.tag
end

-- ez.system.get_firmware_info() takes about 2 s (it walks the app
-- image); the running build never changes, so read it once.
local fw_info = nil

--- ez.system.get_firmware_info(), cached for the session.
--- @function firmware_info()
function M.firmware_info()
    if not fw_info then fw_info = ez.system.get_firmware_info() or {} end
    return fw_info
end

--- Running build as { sha, version, built_at }.
--- @function current()
function M.current()
    local info = M.firmware_info()
    return { sha = info.build_sha, version = info.version,
             built_at = info.build_at }
end

--- Fetch manifest.json + .sig for `tag` and verify the signature and the
--- signed channel tag. Must run inside a coroutine (ez.http.fetch
--- yields). Returns manifest or (nil, error message).
--- @function fetch_verified(tag)
function M.fetch_verified(tag)
    if not (ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected()) then
        return nil, "Wi-Fi not connected."
    end
    local pub = ez.ota.signing_pubkey()
    if not pub then
        return nil, "OTA signing not configured on this device.\n" ..
            "Burn a firmware whose kOtaSigningPubkey matches the CI signing key."
    end
    local murl = M.url_for(tag, "manifest.json")
    local mres = ez.http.fetch(murl, { timeout = 15000 })
    if not mres.ok or mres.status ~= 200 or not mres.body then
        return nil, "Manifest fetch failed (" ..
            (mres.error or ("HTTP " .. tostring(mres.status))) .. ")"
    end
    local sres = ez.http.fetch(murl .. ".sig", { timeout = 15000 })
    if not sres.ok or sres.status ~= 200 or not sres.body
            or #sres.body ~= 64 then
        return nil, "Signature fetch failed -- update refused."
    end
    if not ez.crypto.ed25519_verify(pub, mres.body, sres.body) then
        return nil, "Signature mismatch -- update refused."
    end
    local ok, m = pcall(ez.storage.json_decode, mres.body)
    if not ok or type(m) ~= "table" or type(m.sha) ~= "string"
            or type(m.bin_url) ~= "string" or type(m.sha256) ~= "string" then
        return nil, "Manifest malformed."
    end
    -- The tag is signed, so this stops a rolling-test manifest from being
    -- served for a rolling-main request (both carry valid signatures).
    if m.tag ~= tag then
        return nil, "Manifest channel mismatch (got '" .. tostring(m.tag) ..
            "', expected '" .. tag .. "') -- update refused."
    end
    -- Raw bytes for ez.ota.apply_full_url, which re-verifies the
    -- signature itself rather than trusting values decoded here.
    m._raw, m._sig = mres.body, sres.body
    return m
end

-- Cached result. `available` is only true for a verified, newer build.
local status = { available = false }
local last_ok_at, last_try_at = nil, nil
local running = false

--- True unless pref upd_check is "0".
--- @function enabled()
function M.enabled()
    return ez.storage.get_pref("upd_check", "1") ~= "0"
end

--- Turn the background check on or off (clears the cached result when off).
--- @function set_enabled(on)
function M.set_enabled(on)
    ez.storage.set_pref("upd_check", on and "1" or "0")
    if not on then M.record(nil) end
end

--- Cached status: { available, manifest?, tag?, label?, checked_at? }.
--- @function status()
function M.status() return status end

--- Store a verified manifest (or nil to clear) and post update/status.
--- The firmware update screen calls this too, so a manual check updates
--- the Desktop notice.
--- @function record(manifest, tag)
function M.record(manifest, tag)
    local avail = manifest ~= nil and M.is_newer(manifest, M.current())
    status = {
        available  = avail,
        manifest   = manifest,
        tag        = tag,
        label      = manifest and M.short_label(manifest) or nil,
        checked_at = ez.system.millis(),
    }
    last_ok_at = ez.system.millis()
    if ez.bus and ez.bus.post then
        ez.bus.post("update/status", { available = avail, label = status.label })
    end
end

--- @bus update/status
--- Posted after every successful check (background or from the firmware
--- update screen).
--- @payload { available: bool, label: string|nil }

--- @pref upd_check
--- "1" (default) checks the chosen release channel in the background
--- while WiFi is connected; "0" turns it off.

local function interval_ms()
    local ok, power = pcall(require, "services.power")
    local mode = ok and power.current_mode and power.current_mode() or "normal"
    if mode == "survival" then return nil end
    if mode == "frugal" then return CHECK_MS * 2 end
    return CHECK_MS
end

--- Run a check now if one is due (or `force`). Never blocks the caller.
--- @function tick(force)
function M.tick(force)
    if running or not M.enabled() then return end
    -- Never compete with an install for RAM and the TLS stack.
    local okm, umode = pcall(require, "services.update_mode")
    if okm and umode.is_active and umode.is_active() then return end
    local every = interval_ms()
    if not every and not force then return end
    local now = ez.system.millis()
    if not force then
        if last_ok_at and now - last_ok_at < every then return end
        if last_try_at and now - last_try_at < RETRY_MS then return end
    end
    -- WiFi switched off by the idle timeout (services.wifi_power) is
    -- brought back for a due check; any other disconnected state skips.
    local okw, wp = pcall(require, "services.wifi_power")
    local connected = ez.wifi and ez.wifi.is_connected and ez.wifi.is_connected()
    if not connected and not (okw and wp.is_idle_off()) then return end
    last_try_at = now
    running = true
    local function run()
        local tag = M.channel_tag()
        local ok, m, err = pcall(M.fetch_verified, tag)
        running = false
        if okw then wp.release("update_check") end
        if ok and m then
            M.record(m, tag)
            ez.log("[update_check] " .. tag .. " " .. tostring(m.version) ..
                (status.available and " (newer)" or " (current)"))
        else
            ez.log("[update_check] failed: " .. tostring(ok and err or m))
        end
    end
    if not okw then spawn(run); return end
    wp.when_connected("update_check", function(up)
        if up then spawn(run); return end
        running = false
        wp.release("update_check")
        ez.log("[update_check] WiFi did not come back")
    end)
end

--- Arm the first check and the 10-minute tick.
--- @function init()
function M.init()
    if M._timer or not ez.system.set_interval then return end
    ez.system.set_timer(FIRST_MS, function() M.tick() end)
    M._timer = ez.system.set_interval(TICK_MS, function() M.tick() end)
end

return M
