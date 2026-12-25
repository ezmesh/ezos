-- Package store index: verification and classification (issue #206).
--
-- CI publishes one index per release channel at
--   https://ezme.sh/packages/<channel>/index.json  (+ index.json.sig)
-- signed with the store key (ez.crypto.store_pubkey). Shape:
--
--   { "format": 1, "channel": "main", "generated": "2026-12-25T10:00:00Z",
--     "packages": [ { "id", "name", "summary", "version", "api",
--                     "min_firmware", "category", "url", "size",
--                     "sha256", "manifest_sha256" }, ... ],
--     "revoked": [ { "id", "version"?, "manifest_sha256"?, "reason"? } ] }
--
-- `sha256` is the digest of the whole .ezpkg, `manifest_sha256` that of
-- the manifest.json inside it. A valid index signature plus a matching
-- archive digest authenticates every byte of the package.
--
-- This module is pure: crypto and JSON come in through `deps` so the
-- host tests (tools/tests/store_index.lua) run it without firmware.
--   deps.verify(pubkey, message, signature) -> boolean
--   deps.decode(text) -> table (may raise)

local M = {}

M.FORMAT = 1

local function printable(s, max)
    return type(s) == "string" and #s <= max and not s:find("[^\32-\126]")
end

local function hex64(s)
    return type(s) == "string" and #s == 64 and not s:find("[^0-9a-fA-F]")
end

local function semver(s)
    return type(s) == "string" and s:match("^v?%d+%.%d+%.%d+") ~= nil
end

local function is_int(n)
    return type(n) == "number" and n == math.floor(n)
end

--- X.Y.Z comparison (-1, 0, 1); anything after the patch is ignored.
--- Returns nil when either side does not parse.
--- @function compare_versions(a, b)
function M.compare_versions(a, b)
    local function parse(v)
        if type(v) ~= "string" then return nil end
        local x, y, z = v:match("^v?(%d+)%.(%d+)%.(%d+)")
        if not x then return nil end
        return { tonumber(x), tonumber(y), tonumber(z) }
    end
    local va, vb = parse(a), parse(b)
    if not va or not vb then return nil end
    for i = 1, 3 do
        if va[i] ~= vb[i] then return va[i] < vb[i] and -1 or 1 end
    end
    return 0
end

--- Validate one package entry. Returns true or false, reason.
--- @function valid_entry(e)
function M.valid_entry(e)
    if type(e) ~= "table" then return false, "not an object" end
    if type(e.id) ~= "string" or not e.id:match("^[a-z0-9_]+$") or #e.id > 12 then
        return false, "bad id"
    end
    if not printable(e.name, 32) or #e.name == 0 then return false, "bad name" end
    if e.summary ~= nil and not printable(e.summary, 80) then return false, "bad summary" end
    if not semver(e.version) then return false, "bad version" end
    if not is_int(e.api) or e.api < 1 then return false, "bad api" end
    if e.min_firmware ~= nil and not semver(e.min_firmware) then
        return false, "bad min_firmware"
    end
    if e.category ~= nil and (type(e.category) ~= "string"
            or not e.category:match("^[a-z_]+$")) then
        return false, "bad category"
    end
    if type(e.url) ~= "string" or not e.url:match("^https?://[%w%.%-_:/]+$") then
        return false, "bad url"
    end
    if not is_int(e.size) or e.size <= 0 then return false, "bad size" end
    if not hex64(e.sha256) then return false, "bad sha256" end
    if not hex64(e.manifest_sha256) then return false, "bad manifest_sha256" end
    return true
end

--- Verify signed index bytes and decode them. Returns the index table
--- (with only valid entries kept; `dropped` counts the rest) or nil,
--- reason. `channel` must match the signed `channel` field, so an
--- index captured on one channel cannot be replayed on another.
--- @function verify(raw, sig, pubkey, channel, deps)
function M.verify(raw, sig, pubkey, channel, deps)
    if type(raw) ~= "string" or raw == "" then return nil, "empty index" end
    if type(pubkey) ~= "string" or #pubkey ~= 32 then
        return nil, "store key not configured"
    end
    if type(sig) ~= "string" or #sig ~= 64 then return nil, "bad index signature" end
    if not deps.verify(pubkey, raw, sig) then
        return nil, "index signature does not match"
    end
    local ok, doc = pcall(deps.decode, raw)
    if not ok or type(doc) ~= "table" then return nil, "index is not valid JSON" end
    if doc.format ~= M.FORMAT then return nil, "unsupported index format" end
    if doc.channel ~= channel then
        return nil, "index is for channel " .. tostring(doc.channel)
    end
    if type(doc.generated) ~= "string" then return nil, "index has no date" end
    if type(doc.packages) ~= "table" then return nil, "index has no packages" end
    local kept, seen, dropped = {}, {}, 0
    for _, e in ipairs(doc.packages) do
        if M.valid_entry(e) and not seen[e.id] then
            seen[e.id] = true
            kept[#kept + 1] = e
        else
            dropped = dropped + 1
        end
    end
    local revoked = {}
    for _, r in ipairs(type(doc.revoked) == "table" and doc.revoked or {}) do
        if type(r) == "table" and type(r.id) == "string"
                and (semver(r.version) or hex64(r.manifest_sha256)) then
            revoked[#revoked + 1] = r
        end
    end
    doc.packages, doc.revoked, doc.dropped = kept, revoked, dropped
    return doc
end

--- True when a newly fetched index is older than one already accepted
--- for the same channel (a replayed, stale index could hide updates or
--- revocations). `generated` is ISO-8601 UTC, which sorts as text.
--- @function is_rollback(doc, cached)
function M.is_rollback(doc, cached)
    if type(cached) ~= "table" or type(cached.generated) ~= "string" then return false end
    return doc.generated < cached.generated
end

--- Revocation entry matching (id, version, manifest_sha256), or nil.
--- An entry matches on version, on manifest hash, or on either when it
--- names both.
--- @function revoked(doc, id, version, manifest_sha256)
function M.revoked(doc, id, version, manifest_sha256)
    if type(doc) ~= "table" or type(doc.revoked) ~= "table" then return nil end
    for _, r in ipairs(doc.revoked) do
        if r.id == id then
            if r.version and r.version == version then
                return r
            end
            if r.manifest_sha256 and manifest_sha256
                    and r.manifest_sha256:lower() == manifest_sha256:lower() then
                return r
            end
        end
    end
    return nil
end

--- Why an index entry cannot be installed on this firmware, or nil.
--- @function compat_problem(e, pkg_api, fw_version)
function M.compat_problem(e, pkg_api, fw_version)
    if e.api > pkg_api then return "needs newer firmware" end
    if e.min_firmware and fw_version
            and M.compare_versions(fw_version, e.min_firmware) == -1 then
        return "needs firmware " .. e.min_firmware
    end
    return nil
end

--- Sort an index against the installed registry. Returns rows
---   { id, name, entry = index entry|nil, rec = registry record|nil,
---     state = "installed"|"update"|"available", problem = string|nil,
---     revoked = revocation|nil }
--- grouped Installed (incl. updates first), then Available, each by
--- name. Entries incompatible with this firmware are left out of
--- Available (and an update that is incompatible is not offered).
--- A revoked index entry is never offered. Same version with a
--- different manifest hash counts as an update: the channel rebuilt it.
--- @function classify(doc, installed, pkg_api, fw_version)
function M.classify(doc, installed, pkg_api, fw_version)
    local rows, by_id = {}, {}
    for _, e in ipairs(doc and doc.packages or {}) do by_id[e.id] = e end
    for id, rec in pairs(installed or {}) do
        local e = by_id[id]
        local row = { id = id, name = rec.name or id, rec = rec, state = "installed" }
        row.revoked = M.revoked(doc, id, rec.version, rec.manifest_sha256)
        if e and not M.revoked(doc, e.id, e.version, e.manifest_sha256)
                and not M.compat_problem(e, pkg_api, fw_version) then
            local cmp = M.compare_versions(e.version, rec.version)
            if cmp == 1 or (cmp == 0 and rec.manifest_sha256
                    and rec.manifest_sha256:lower() ~= e.manifest_sha256:lower()) then
                row.state, row.entry = "update", e
            end
        end
        row.entry = row.entry or e
        rows[#rows + 1] = row
    end
    for _, e in ipairs(doc and doc.packages or {}) do
        if not (installed or {})[e.id]
                and not M.revoked(doc, e.id, e.version, e.manifest_sha256)
                and not M.compat_problem(e, pkg_api, fw_version) then
            rows[#rows + 1] = { id = e.id, name = e.name, entry = e, state = "available" }
        end
    end
    local rank = { update = 1, installed = 2, available = 3 }
    table.sort(rows, function(a, b)
        if rank[a.state] ~= rank[b.state] then return rank[a.state] < rank[b.state] end
        return a.name:lower() < b.name:lower()
    end)
    return rows
end

--- Number of rows in state "update".
--- @function update_count(rows)
function M.update_count(rows)
    local n = 0
    for _, r in ipairs(rows or {}) do if r.state == "update" then n = n + 1 end end
    return n
end

return M
