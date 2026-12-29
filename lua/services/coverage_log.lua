-- Coverage log: one CSV row per signal-test probe, with the GPS position
-- it was sent from. Written by the Signal test screen (when "Log coverage"
-- is on) and by the Coverage walk; drawn by the Map screen.
--
-- File: /sd/coverage/<start_unix>-<slug>.csv, ASCII, append-only, one
-- header row. <slug> is the target's name reduced to [A-Za-z0-9_-] (max
-- 24 chars). Without a set clock the prefix is "boot<millis>". The format
-- is documented in CLAUDE.md ("Coverage logs") next to .eztrack.
--
-- Columns (empty = unknown / not applicable):
--   time        unix seconds when the probe was sent (0 = clock unset)
--   target      first 8 hex digits of the target's public key
--   target_name target name, reduced to printable ASCII without commas
--   mode        direct | dm | flood
--   ok          1 = reply received, 0 = lost (no reply before the timeout)
--   lat,lon     decimal degrees at send time
--   fix_age     ms since that GPS fix
--   sats        satellites in use
--   rssi,snr    how this device heard the reply (dBm, dB)
--   hops        hops the reply took
--   path        hop hashes the reply took, hex per hop joined with "."
--   up_rssi,up_snr,up_hops,up_path   how the target heard the probe, when
--               it reports it (home nodes always; T-Decks in direct and
--               flood mode)
--   rtt_ms      send to reply
--
-- A row is written when the probe is resolved (reply or timeout), so rows
-- are not strictly in send order. Older files with the first walk header
-- (time,mode,ok,lat,lon,...) load too: load() maps columns by header name.
--
-- Pure apart from ez.* (storage, gps, system); host tests stub those.

local hop_path = require("util.hop_path")

local M = {}

M.DIR = "/sd/coverage"
M.COLUMNS = {
    "time", "target", "target_name", "mode", "ok", "lat", "lon", "fix_age", "sats",
    "rssi", "snr", "hops", "path", "up_rssi", "up_snr", "up_hops", "up_path", "rtt_ms",
}
M.HEADER = table.concat(M.COLUMNS, ",") .. "\n"
M.TIMEOUT_MS = { direct = 10000, dm = 45000, flood = 60000 }
M.MAX_POINTS = 1000
local FIX_MAX_AGE_MS = 10000

local live = nil   -- the most recently opened session, for the map

local function now_unix()
    local t = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    if not t or t < 1577836800 then return 0 end  -- clock unset (before 2020)
    return t
end

-- services/gps when boot has loaded it (host tests run without it).
local function gps_svc()
    local g = package.loaded["services.gps"]
    return type(g) == "table" and g or nil
end

-- Location through services/gps when loaded: that copy marks a fix from
-- before the receiver's last power-up as stale and returns nil while GPS
-- is switched off in Settings.
local function location()
    local g = gps_svc()
    if g and g.get_location then return g.get_location() end
    return ez.gps and ez.gps.get_location and ez.gps.get_location()
end

local function satellites()
    local s = ez.gps and ez.gps.get_satellites and ez.gps.get_satellites()
    return s and s.count or nil
end

--- Current GPS fix, or nil when there is none or it is older than 10 s.
--- The receiver keeps reporting the last position as valid after it
--- loses the sky, so the age decides. Returns { lat, lon, age, sats }.
--- @function fix()
function M.fix()
    local loc = location()
    if not (loc and loc.valid) or (loc.age or -1) < 0 or loc.age > FIX_MAX_AGE_MS then return nil end
    return { lat = loc.lat, lon = loc.lon, age = loc.age, sats = satellites() }
end

--- GPS state for the status line, without coordinates:
--- { state = "fix" | "stale" | "searching" | "off" | "disabled",
---   age = ms since the last fix (nil if none since power-up), sats }.
--- "stale" is a last-known position older than 10 s.
--- @function gps_status()
function M.gps_status()
    local svc = gps_svc()
    if svc and svc.is_enabled and not svc.is_enabled() then return { state = "disabled" } end
    if svc and svc.is_powered and not svc.is_powered() then return { state = "off" } end
    local loc = location()
    local sats = satellites()
    if not loc then return { state = "searching", sats = sats } end
    local age = (loc.age and loc.age >= 0) and loc.age or nil
    if loc.valid and age and age <= FIX_MAX_AGE_MS then
        return { state = "fix", age = age, sats = sats }
    end
    if loc.valid and age then return { state = "stale", age = age, sats = sats } end
    return { state = "searching", sats = sats }
end

--- One status line for gps_status(), e.g. "GPS fix 1 s old, 7 sats".
--- @function gps_line(st)
function M.gps_line(st)
    st = st or M.gps_status()
    local sats = st.sats and string.format(", %d sats", st.sats) or ""
    local function ago(ms)
        local s = math.floor(ms / 1000)
        if s < 120 then return s .. " s" end
        return math.floor(s / 60) .. " min"
    end
    if st.state == "fix" then return "GPS fix " .. ago(st.age) .. " old" .. sats end
    if st.state == "stale" then return "GPS no fresh fix (last " .. ago(st.age) .. " ago" .. sats .. ")" end
    if st.state == "searching" then return "GPS searching" .. sats end
    if st.state == "off" then return "GPS receiver off" end
    return "GPS is off in Settings"
end

--- File-name slug of a target name: [A-Za-z0-9_-], max 24 chars.
--- @function slug(name)
function M.slug(name)
    local s = tostring(name or ""):gsub("[^A-Za-z0-9_-]+", "-"):gsub("^-+", ""):gsub("-+$", "")
    s = s:sub(1, 24)
    return s ~= "" and s or "peer"
end

--- File name for a log started at `start_unix` (0 = clock unset).
--- @function file_name(start_unix, name)
function M.file_name(start_unix, name)
    local prefix = (start_unix and start_unix > 0) and tostring(start_unix)
        or ("boot" .. tostring(ez.system.millis()))
    return prefix .. "-" .. M.slug(name) .. ".csv"
end

local function fmt(v, f)
    if v == nil then return "" end
    return f and string.format(f, v) or tostring(v)
end

local function clean_name(s)
    return (tostring(s or ""):gsub("[^\32-\126]", "?"):gsub(",", " "))
end

--- One CSV line (with "\n") for a finished row.
--- @function format_row(row)
function M.format_row(row)
    return table.concat({
        fmt(row.t), row.target or "", clean_name(row.target_name), row.mode or "",
        row.ok and "1" or "0",
        fmt(row.lat, "%.6f"), fmt(row.lon, "%.6f"), fmt(row.fix_age), fmt(row.sats),
        fmt(row.rssi, "%.0f"), fmt(row.snr, "%.1f"), fmt(row.hops), hop_path.join(row.path),
        fmt(row.up_rssi, "%.0f"), fmt(row.up_snr, "%.1f"), fmt(row.up_hops),
        hop_path.join(row.up_path), fmt(row.rtt_ms),
    }, ",") .. "\n"
end

local Session = {}
Session.__index = Session

--- Open a new log for target `key` / `name`. Creates the CSV right away
--- unless opts.lazy, which defers it to the first probe. opts.on_row(row) is
--- called for every finished row (reply or lost). Returns the session or
--- nil and a reason.
--- @function open(key, name, opts)
function M.open(key, name, opts)
    opts = opts or {}
    local s = setmetatable({
        key = key, name = name, path = nil, pending = {}, points = {},
        stats = { sent = 0, ok = 0, lost = 0, no_fix = 0 }, last = nil, write_error = nil,
        closed = false, on_row = opts.on_row,
    }, Session)
    if not opts.lazy then
        local ok, err = s:_create()
        if not ok then return nil, err end
    end
    live = s
    return s
end

function Session:_create()
    if self.path then return true end
    ez.storage.mkdir(M.DIR)
    local path = M.DIR .. "/" .. M.file_name(now_unix(), self.name)
    if not ez.storage.write_file(path, M.HEADER) then
        self.write_error = "could not create " .. path .. " (SD card in?)"
        return nil, self.write_error
    end
    self.path = path
    return true
end

--- Record a sent probe. `fix` is M.fix()-shaped or nil: the row is then
--- written without a position (the reply data is still worth having) and
--- counted in stats.no_fix. Returns false when the CSV could not be
--- created.
--- @function Session:probe(nonce, mode, fix)
function Session:probe(nonce, mode, fix)
    if self.closed then return false end
    if not self.path and not self:_create() then return false end
    self.pending[nonce] = {
        mode = mode, sent_ms = ez.system.millis(), t = now_unix(),
        lat = fix and fix.lat, lon = fix and fix.lon, fix_age = fix and fix.age,
        sats = fix and fix.sats,
    }
    self.stats.sent = self.stats.sent + 1
    if not fix then self.stats.no_fix = self.stats.no_fix + 1 end
    return true
end

function Session:_finish(nonce, reply)
    local p = self.pending[nonce]
    if not p then return nil end
    self.pending[nonce] = nil
    local row = {
        t = p.t, target = self.key and self.key:sub(1, 8):upper() or "", target_name = self.name,
        mode = p.mode, ok = reply ~= nil,
        lat = p.lat, lon = p.lon, fix_age = p.fix_age, sats = p.sats,
    }
    if reply then
        row.rssi, row.snr, row.hops, row.path = reply.rssi, reply.snr, reply.hops, reply.path
        row.up_rssi, row.up_snr = reply.up_rssi, reply.up_snr
        row.up_hops, row.up_path = reply.up_hops, reply.up_path
        row.rtt_ms = ez.system.millis() - p.sent_ms
        self.stats.ok = self.stats.ok + 1
    else
        self.stats.lost = self.stats.lost + 1
    end
    if self.path and not ez.storage.append_file(self.path, M.format_row(row)) then
        self.write_error = "could not write " .. self.path
    end
    self.last = row
    if row.lat then
        self.points[#self.points + 1] = row
        if #self.points > M.MAX_POINTS then table.remove(self.points, 1) end
    end
    if self.on_row then pcall(self.on_row, row) end
    return row
end

--- Match a signal_test/sample reply. Returns the finished row, or nil
--- when the sample is not a reply to one of this session's probes.
--- @function Session:on_sample(s)
function Session:on_sample(s)
    if self.closed or not s or s.kind ~= "R" or not s.nonce then return nil end
    if s.pub_key_hex and self.key and s.pub_key_hex:upper() ~= self.key:upper() then return nil end
    return self:_finish(s.nonce, s)
end

--- Resolve probes older than their mode's timeout as lost. Returns the
--- number resolved.
--- @function Session:sweep()
function Session:sweep()
    local now, n = ez.system.millis(), 0
    for nonce, p in pairs(self.pending) do
        if now - p.sent_ms > (M.TIMEOUT_MS[p.mode] or 60000) then
            self:_finish(nonce, nil)
            n = n + 1
        end
    end
    return n
end

--- Close the log: probes still in flight count as lost.
--- @function Session:close()
function Session:close()
    if self.closed then return end
    for nonce in pairs(self.pending) do self:_finish(nonce, nil) end
    self.closed = true
end

--- Points (rows with a position) of the most recently opened log, for
--- the live map overlay. Empty before any log was opened.
--- @function live_points()
function M.live_points()
    return live and live.points or {}
end

--- True while the most recent log is still open.
--- @function live_running()
function M.live_running()
    return live ~= nil and not live.closed
end

--- Saved logs, newest first: { { name, path, size } }.
--- @function list()
function M.list()
    local out = {}
    for _, e in ipairs(ez.storage.list_dir(M.DIR) or {}) do
        if not e.is_dir and e.name:match("%.csv$") then
            out[#out + 1] = { name = e.name, path = M.DIR .. "/" .. e.name, size = e.size or 0 }
        end
    end
    -- Names start with the unix time, so sort by that number. The first
    -- walk files (YYYYmmdd-HHMMSS.csv) have a smaller prefix and sort as
    -- older; "boot..." names (clock unset) sort last.
    local function key(e) return tonumber(e.name:match("^(%d+)")) or 0 end
    table.sort(out, function(a, b)
        local ka, kb = key(a), key(b)
        if ka ~= kb then return ka > kb end
        return a.name > b.name
    end)
    return out
end

local function split_csv(line)
    local f = {}
    for v in (line .. ","):gmatch("([^,]*),") do f[#f + 1] = v end
    return f
end

--- Rows with a position from CSV text, at most MAX_POINTS. Columns are
--- found by header name, so files with the older walk header load too.
--- @function parse(body)
function M.parse(body)
    local pts, idx = {}, nil
    for line in tostring(body or ""):gmatch("[^\r\n]+") do
        local f = split_csv(line)
        if not idx then
            idx = {}
            for i, name in ipairs(f) do idx[name] = i end
            if not (idx.lat and idx.lon and idx.ok) then return nil, "not a coverage log" end
        else
            local function col(n) return idx[n] and f[idx[n]] or nil end
            local lat, lon = tonumber(col("lat")), tonumber(col("lon"))
            if lat and lon then
                pts[#pts + 1] = {
                    t = tonumber(col("time")), mode = col("mode"), ok = col("ok") == "1",
                    lat = lat, lon = lon, rssi = tonumber(col("rssi")), snr = tonumber(col("snr")),
                    hops = tonumber(col("hops")), path = hop_path.parse(col("path")),
                    up_rssi = tonumber(col("up_rssi")), up_hops = tonumber(col("up_hops")),
                    target_name = col("target_name"),
                }
                if #pts >= M.MAX_POINTS then break end
            end
        end
    end
    if not idx then return nil, "empty file" end
    return pts
end

--- Read and parse a saved log. Returns points or nil and a reason.
--- @function load(path)
function M.load(path)
    local body = ez.storage.read_file(path)
    if not body then return nil, "could not read " .. path end
    return M.parse(body)
end

--- Upload a saved log to the home hub (server/homehub, POST
--- /api/coverage/upload). Uses prefs hub_url and hub_cov_tok unless
--- given. Must run in a coroutine (HTTP yields). Returns the hub's
--- decoded answer ({ ok, rows, stripped }) or nil and a reason.
--- @function upload(path, url, token)
function M.upload(path, url, token)
    url = url or ez.storage.get_pref("hub_url", "")
    token = token or ez.storage.get_pref("hub_cov_tok", "")
    if url == "" or token == "" then return nil, "hub address or token not set" end
    local name = path:match("([^/]+)$")
    if not name or not name:match("^[A-Za-z0-9_-]+%.csv$") then return nil, "bad file name" end
    local body = ez.storage.read_file(path)
    if not body then return nil, "could not read " .. path end
    -- Network claim for the upload: WiFi stays on and out of modem sleep.
    local wp = package.loaded["services.wifi_power"]
    if wp then wp.need("cov_upload") end
    local r = ez.http.fetch(url:gsub("/+$", "") .. "/api/coverage/upload?name=" .. name, {
        method = "POST", body = body, timeout = 20000,
        headers = { ["Authorization"] = "Bearer " .. token, ["Content-Type"] = "text/csv" },
    })
    if wp then wp.release("cov_upload") end
    if not r or not r.ok then return nil, (r and r.error) or "no answer from hub" end
    if r.status ~= 200 then return nil, "hub answered " .. tostring(r.status) end
    local ok, data = pcall(ez.storage.json_decode, r.body or "")
    return ok and type(data) == "table" and data or { ok = true }
end

return M
