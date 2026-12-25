-- .ezpkg archive reader and manifest validator.
--
-- An .ezpkg is a flat, uncompressed container (no central directory),
-- read front to back. All integers are little-endian.
--
--   Header (10 bytes):
--     magic        6   "EZPKG1"
--     flags        1   0 (reserved, must be 0)
--     reserved     1   0
--     entry_count  2   u16
--   Entry, repeated entry_count times:
--     name_len     1   u8, 1..96
--     name         name_len  relative path, "/"-separated
--     method       1   0 = stored, 1 = zlib (RFC 1950)
--     size         4   u32, uncompressed length (<= 1 MiB)
--     stored_len   4   u32, bytes that follow
--     data         stored_len
--
-- Entry 1 is always "manifest.json" (stored). An optional
-- "manifest.sig" (stored, 64 bytes: Ed25519 over the exact manifest
-- bytes) may follow as entry 2. Every other entry must be listed in
-- the manifest's `files` array with a matching size and sha256.
--
-- This module is pure parsing + validation: it reads through
-- ez.storage.read_bytes and never writes. The installer lives in
-- services/packages.lua.

local M = {}

M.MAGIC        = "EZPKG1"
M.HEADER_SIZE  = 10
M.MAX_ENTRIES  = 256
M.MAX_FILE     = 1024 * 1024   -- ez.compression.inflate's output cap
M.MAX_NAME     = 96
M.MANIFEST     = "manifest.json"
M.SIGNATURE    = "manifest.sig"

-- Printable ASCII only: the on-device bitmap fonts cover 0x20..0x7E.
local function is_printable_ascii(s)
    return type(s) == "string" and not s:find("[^\32-\126]")
end
--- Return whether s contains only printable ASCII bytes.
--- @function is_printable_ascii(s)
M.is_printable_ascii = is_printable_ascii

--- Relative file paths inside a package: segments of [A-Za-z0-9_.-],
--- no empty, "." or ".." segments, no leading dot (hidden files), at
--- most 4 levels deep. Keeps extraction from escaping the install dir.
--- @function valid_path(p)
function M.valid_path(p)
    if type(p) ~= "string" or #p == 0 or #p > M.MAX_NAME then return false end
    local depth = 0
    for seg in (p .. "/"):gmatch("([^/]*)/") do
        depth = depth + 1
        if seg == "" or seg:sub(1, 1) == "." then return false end
        if seg:find("[^%w_%.%-]") then return false end
    end
    return depth <= 4
end

--- Parse "MAJOR.MINOR.PATCH" (trailing text such as "-dirty" ignored).
--- Returns a comparable triple or nil.
--- @function parse_version(v)
function M.parse_version(v)
    if type(v) ~= "string" then return nil end
    local a, b, c = v:match("^v?(%d+)%.(%d+)%.(%d+)")
    if not a then return nil end
    return { tonumber(a), tonumber(b), tonumber(c) }
end

--- -1 / 0 / 1 like strcmp. Unparseable versions compare as nil.
--- @function compare_versions(x, y)
function M.compare_versions(x, y)
    local a, b = M.parse_version(x), M.parse_version(y)
    if not a or not b then return nil end
    for i = 1, 3 do
        if a[i] < b[i] then return -1 end
        if a[i] > b[i] then return 1 end
    end
    return 0
end

local function is_int(n)
    return type(n) == "number" and n == math.floor(n)
end

-- Ids that name directories the package service itself keeps under an
-- install root (/fs/pkg/store, /sd/pkg/inbox). Installing or
-- uninstalling a package with one of these ids would replace or delete
-- that directory.
M.RESERVED_IDS = { inbox = true, store = true }

--- Validate a decoded manifest table. Returns true or (false, reason).
--- The reason strings are ASCII so they can be shown on-device as is.
--- @function validate_manifest(m)
function M.validate_manifest(m)
    if type(m) ~= "table" then return false, "manifest is not an object" end
    if type(m.id) ~= "string" or not m.id:match("^[a-z0-9_]+$") or #m.id > 12 then
        return false, "id must be 1-12 chars of a-z 0-9 _"
    end
    if M.RESERVED_IDS[m.id] then
        return false, "id '" .. m.id .. "' is reserved"
    end
    if not is_printable_ascii(m.name) or #m.name == 0 or #m.name > 32 then
        return false, "name must be 1-32 printable ASCII chars"
    end
    if m.summary ~= nil and (not is_printable_ascii(m.summary) or #m.summary > 80) then
        return false, "summary must be printable ASCII, max 80 chars"
    end
    if not M.parse_version(m.version) then
        return false, "version must be MAJOR.MINOR.PATCH"
    end
    if not is_int(m.api) or m.api < 1 then
        return false, "api must be a positive integer"
    end
    if m.min_firmware ~= nil and not M.parse_version(m.min_firmware) then
        return false, "min_firmware must be MAJOR.MINOR.PATCH"
    end
    if m.category ~= nil and (type(m.category) ~= "string"
            or not m.category:match("^[a-z_]+$")) then
        return false, "category must be lowercase letters"
    end
    if m.icon ~= nil and not is_printable_ascii(m.icon) then
        return false, "icon must be ASCII"
    end
    if m.install_size ~= nil and (not is_int(m.install_size) or m.install_size < 0) then
        return false, "install_size must be a non-negative integer"
    end
    if m.permissions ~= nil then
        if type(m.permissions) ~= "table" then return false, "permissions must be a list" end
        for _, p in ipairs(m.permissions) do
            if type(p) ~= "string" or not p:match("^[a-z_]+$") then
                return false, "bad permission name"
            end
        end
    end
    if type(m.files) ~= "table" or #m.files == 0 then
        return false, "files list is empty"
    end
    if #m.files > M.MAX_ENTRIES - 2 then return false, "too many files" end
    local seen = {}
    for _, f in ipairs(m.files) do
        if type(f) ~= "table" or not M.valid_path(f.path) then
            return false, "bad file path " .. tostring(type(f) == "table" and f.path)
        end
        if f.path == M.MANIFEST or f.path == M.SIGNATURE then
            return false, "reserved file name " .. f.path
        end
        if seen[f.path] then return false, "duplicate file " .. f.path end
        seen[f.path] = true
        if not is_int(f.size) or f.size < 0 or f.size > M.MAX_FILE then
            return false, "bad size for " .. f.path
        end
        if type(f.sha256) ~= "string" or not f.sha256:match("^" .. ("%x"):rep(64) .. "$") then
            return false, "bad sha256 for " .. f.path
        end
    end
    if type(m.entry) ~= "string" or not m.entry:match("%.lua$") or not seen[m.entry] then
        return false, "entry must be a listed .lua file"
    end
    return true
end

--- Read the archive's directory. Returns a table
---   { path, entries = { {name, method, size, stored_len, offset}... },
---     by_name = { [name] = entry } }
--- or nil, reason. Data bytes are not read here.
--- @function open(path)
function M.open(path)
    local total = ez.storage.file_size(path)
    if not total then return nil, "cannot open " .. tostring(path) end
    local head = ez.storage.read_bytes(path, 0, M.HEADER_SIZE)
    if not head or #head < M.HEADER_SIZE then return nil, "file too short" end
    if head:sub(1, 6) ~= M.MAGIC then return nil, "not an .ezpkg file" end
    local flags, _, count = string.unpack("<BBI2", head, 7)
    if flags ~= 0 then return nil, "unsupported .ezpkg flags" end
    if count < 1 or count > M.MAX_ENTRIES then return nil, "bad entry count" end

    local pkg = { path = path, entries = {}, by_name = {} }
    local pos = M.HEADER_SIZE
    for i = 1, count do
        local nl_raw = ez.storage.read_bytes(path, pos, 1)
        if not nl_raw or #nl_raw ~= 1 then return nil, "truncated entry header" end
        local name_len = nl_raw:byte()
        if name_len < 1 or name_len > M.MAX_NAME then return nil, "bad entry name length" end
        local hdr = ez.storage.read_bytes(path, pos + 1, name_len + 9)
        if not hdr or #hdr ~= name_len + 9 then return nil, "truncated entry header" end
        local name = hdr:sub(1, name_len)
        local method, size, stored_len = string.unpack("<BI4I4", hdr, name_len + 1)
        if name ~= M.MANIFEST and name ~= M.SIGNATURE and not M.valid_path(name) then
            return nil, "bad entry name"
        end
        if pkg.by_name[name] then return nil, "duplicate entry " .. name end
        if method ~= 0 and method ~= 1 then return nil, "unknown compression in " .. name end
        if size > M.MAX_FILE or stored_len > M.MAX_FILE + 1024 then
            return nil, "entry too large: " .. name
        end
        if method == 0 and stored_len ~= size then return nil, "size mismatch in " .. name end
        local data_off = pos + 1 + name_len + 9
        if data_off + stored_len > total then return nil, "truncated data in " .. name end
        local e = { name = name, method = method, size = size,
                    stored_len = stored_len, offset = data_off, index = i }
        pkg.entries[i] = e
        pkg.by_name[name] = e
        pos = data_off + stored_len
    end
    if pos ~= total then return nil, "trailing bytes after last entry" end
    local first = pkg.entries[1]
    if first.name ~= M.MANIFEST or first.method ~= 0 then
        return nil, "first entry must be a stored manifest.json"
    end
    local sig = pkg.by_name[M.SIGNATURE]
    if sig and (sig.index ~= 2 or sig.method ~= 0 or sig.size ~= 64) then
        return nil, "manifest.sig must be entry 2, stored, 64 bytes"
    end
    return pkg
end

--- Read and (if needed) inflate one entry. Returns bytes or nil, reason.
--- @function read_entry(pkg, e)
function M.read_entry(pkg, e)
    local raw = e.stored_len == 0 and "" or ez.storage.read_bytes(pkg.path, e.offset, e.stored_len)
    if not raw or #raw ~= e.stored_len then return nil, "read failed: " .. e.name end
    if e.method == 0 then return raw end
    if e.size == 0 then return "" end
    local out, err = ez.compression.inflate(raw, e.size)
    if not out then return nil, "inflate failed for " .. e.name .. ": " .. tostring(err) end
    if #out ~= e.size then return nil, "inflated size mismatch: " .. e.name end
    return out
end

--- Open the archive and decode + validate its manifest. Returns
---   pkg, manifest, manifest_bytes, sig_bytes_or_nil
--- or nil, reason. Also checks that the archive's entry list matches
--- the manifest's file list exactly (no extra, no missing files).
--- @function inspect(path)
function M.inspect(path)
    local pkg, err = M.open(path)
    if not pkg then return nil, err end
    local mbytes, rerr = M.read_entry(pkg, pkg.entries[1])
    if not mbytes then return nil, rerr end
    local ok, manifest = pcall(ez.storage.json_decode, mbytes)
    if not ok or type(manifest) ~= "table" then return nil, "manifest.json is not valid JSON" end
    local valid, verr = M.validate_manifest(manifest)
    if not valid then return nil, "manifest: " .. verr end

    local listed = {}
    for _, f in ipairs(manifest.files) do
        listed[f.path] = f
        local e = pkg.by_name[f.path]
        if not e then return nil, "missing file " .. f.path end
        if e.size ~= f.size then return nil, "size mismatch for " .. f.path end
    end
    for _, e in ipairs(pkg.entries) do
        if e.name ~= M.MANIFEST and e.name ~= M.SIGNATURE and not listed[e.name] then
            return nil, "unlisted file " .. e.name
        end
    end

    local sig
    if pkg.by_name[M.SIGNATURE] then
        sig, rerr = M.read_entry(pkg, pkg.by_name[M.SIGNATURE])
        if not sig then return nil, rerr end
    end
    return pkg, manifest, mbytes, sig
end

--- Signature state for a manifest:
---   "signed"   -- sig present and valid under pubkey
---   "unsigned" -- no sig, or no store key configured to check it with
---   "invalid"  -- sig present, key configured, verification failed
--- A broken signature is never downgraded to "unsigned": that would
--- let a tampered store package pass as an ordinary sideload.
--- @function signature_state(mbytes, sig, pubkey)
function M.signature_state(mbytes, sig, pubkey)
    if not sig then return "unsigned" end
    if not pubkey or #pubkey ~= 32 then return "unsigned" end
    if ez.crypto.ed25519_verify(pubkey, mbytes, sig) then return "signed" end
    return "invalid"
end


--- @field MAGIC
--- EZPKG1 archive identifier.

--- @field HEADER_SIZE
--- 10-byte archive header.

--- @field MAX_ENTRIES
--- Maximum 256 archive entries.

--- @field MAX_FILE
--- Maximum inflated entry size: 1 MiB.

--- @field MAX_NAME
--- Maximum entry name length: 96 bytes.

--- @field MANIFEST
--- manifest.json required first entry.

--- @field SIGNATURE
--- manifest.sig optional signature entry.

return M
