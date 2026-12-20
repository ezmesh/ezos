-- services/gps: user-facing gate around the ez.gps binding.
--
-- The hardware UART is always parsing NMEA on-device (see src/main.cpp),
-- so "on-demand" mode here is a UI gate rather than a power saving — screens
-- that ask for a fix via this service get nil when the user has GPS turned
-- off in settings. Time-sync runs as a long-lived coroutine started at boot.
--
-- Preferences (stored under NVS via ez.storage.get_pref):
--   gps_enabled   : boolean (default true)        power gate
--   gps_sync_mode : "never" | "boot" | "hourly"   clock sync cadence

local gps = {}

local PREF_ENABLED   = "gps_enabled"
local PREF_SYNC_MODE = "gps_sync_mode"

local DEFAULTS = {
    enabled   = true,
    sync_mode = "boot",
}

-- ---------------------------------------------------------------------------
-- Preference helpers
-- ---------------------------------------------------------------------------

local function pref_bool(key, default)
    local v = ez.storage.get_pref(key, nil)
    if v == nil then return default end
    if type(v) == "boolean" then return v end
    if type(v) == "number" then return v ~= 0 end
    if type(v) == "string" then return v == "1" or v == "true" end
    return default
end

--- Return whether GPS use is enabled by preference or an active SOS.
--- @function is_enabled()
function gps.is_enabled()
    return (package.loaded["services.sos"] and package.loaded["services.sos"].active()) or pref_bool(PREF_ENABLED, DEFAULTS.enabled)
end

--- Persist boolean v as the GPS enable preference.
--- @function set_enabled(v)
function gps.set_enabled(v)
    ez.storage.set_pref(PREF_ENABLED, v and true or false)
end

--- Return never, boot or hourly; invalid saved modes fall back to boot.
--- @function get_sync_mode()
function gps.get_sync_mode()
    local v = ez.storage.get_pref(PREF_SYNC_MODE, DEFAULTS.sync_mode)
    if v == "never" or v == "boot" or v == "hourly" then return v end
    return DEFAULTS.sync_mode
end

--- Persist mode verbatim; callers should supply never, boot or hourly. get_sync_mode handles invalid values.
--- @function set_sync_mode(mode)
function gps.set_sync_mode(mode)
    ez.storage.set_pref(PREF_SYNC_MODE, mode)
end

-- ---------------------------------------------------------------------------
-- Data access (gated)
-- ---------------------------------------------------------------------------

--- Returns the GPS location table (lat, lon, alt, valid, age) when the user
--- has GPS enabled. Returns nil otherwise — callers should treat nil identically
--- to "no fix" so code paths stay simple.
--- @function get_location()
function gps.get_location()
    if not gps.is_enabled() then return nil end
    return ez.gps.get_location()
end

--- Return receiver time when enabled, otherwise nil.
--- @function get_time()
function gps.get_time()
    if not gps.is_enabled() then return nil end
    return ez.gps.get_time()
end

--- Return receiver satellite data when enabled, otherwise nil.
--- @function get_satellites()
function gps.get_satellites()
    if not gps.is_enabled() then return nil end
    return ez.gps.get_satellites()
end

-- ---------------------------------------------------------------------------
-- Chip identification + constellation control (UBX)
-- ---------------------------------------------------------------------------
--
-- The T-Deck Plus ships with one of two GPS variants — u-blox MIA-M10Q or
-- Quectel L76K. We probe via UBX-MON-VER on demand and look up the chip's
-- capabilities in CHIP_TABLE. Constellation toggles are written via UBX-
-- CFG-VALSET into RAM + BBR (the M10Q ROM variant won't accept Flash
-- writes), so the change persists across warm boots — the chip's onboard
-- VBAT keeps BBR alive.
--
-- The capability table lists, for each known chip, which constellations
-- the silicon can actually decode. The MIA-M10Q is GPS / Galileo / BeiDou
-- / QZSS / SBAS only — its single L1 RF front-end can't tune GLONASS L1
-- (FDMA at 1602 MHz), so the chip NAKs any VALSET that tries to enable it.

local CHIP_TABLE = {
    -- hwVersion prefix -> capability bundle.
    ["000A"] = {
        name = "u-blox M10",
        constellations = {
            { id = "gps",     label = "GPS",     key = 0x1031001F,
              locked = true,
              hint = "Required for any fix. Can't be disabled." },
            { id = "galileo", label = "Galileo", key = 0x10310021 },
            { id = "beidou",  label = "BeiDou",  key = 0x10310022 },
            { id = "qzss",    label = "QZSS",    key = 0x10310024,
              hint = "Regional augmentation over Asia/Oceania." },
            { id = "sbas",    label = "SBAS",    key = 0x10310020,
              hint = "Wide-area corrections (WAAS/EGNOS). Needs GPS." },
            -- No GLONASS entry: the MIA-M10Q variant on this board's
            -- single L1 front-end can't decode GLONASS L1; VALSET to
            -- enable GLO_ENA gets NAK'd. Other M10 variants (MAX-M10S
            -- etc.) do support it — if we ever ship on those, split
            -- the table by hwVersion + swVersion combo.
        },
    },
}

-- Fallback used when MON-VER doesn't match anything in CHIP_TABLE. We
-- present the M10's constellation list with a warning flag the UI
-- displays so the user knows the rows are best-effort.
local UNKNOWN_CAPS = {
    name = "Unknown",
    unknown = true,
    constellations = CHIP_TABLE["000A"].constellations,
}

local _chip_info = nil  -- last successful query_chip() result, with .capabilities attached

-- Look the chip up in CHIP_TABLE by hwVersion prefix.
local function match_caps(info)
    if not info or not info.hw then return nil end
    for prefix, caps in pairs(CHIP_TABLE) do
        if info.hw:sub(1, #prefix) == prefix then return caps end
    end
    return nil
end

--- Probe the GPS via UBX-MON-VER and cache the result. Returns the table
--- { hw, sw, capabilities } or nil if the module didn't reply (e.g. it's
--- the L76K variant, which doesn't speak UBX).
--- @function identify_chip(timeout_ms)
function gps.identify_chip(timeout_ms)
    if _chip_info then return _chip_info end
    local info = ez.gps.query_chip(timeout_ms or 1000)
    if not info then return nil end
    info.capabilities = match_caps(info) or UNKNOWN_CAPS
    _chip_info = info
    return info
end

--- Cached result without re-probing.
--- @function get_chip_info()
function gps.get_chip_info()
    return _chip_info or ez.gps.get_chip_info()
end

--- The capability table for the detected chip. Returns UNKNOWN_CAPS if
--- detection has run but didn't recognise the chip, or nil if detection
--- hasn't run yet.
--- @function get_capabilities()
function gps.get_capabilities()
    local info = _chip_info or gps.identify_chip(500)
    if not info then return nil end
    return info.capabilities
end

local function find_constellation(id)
    local caps = gps.get_capabilities()
    if not caps then return nil end
    for _, c in ipairs(caps.constellations) do
        if c.id == id then return c end
    end
    return nil
end

--- Read a constellation's current state from the chip. Returns true,
--- false, or nil (timeout / unknown id).
--- @function read_constellation(id)
function gps.read_constellation(id)
    local c = find_constellation(id)
    if not c then return nil end
    return ez.gps.get_signal_enabled(c.key, 300)
end

--- Toggle a constellation; returns true on ACK, false on NAK / timeout.
--- Setting `gps` off is rejected at this layer because every fix
--- depends on it — even an accidental toggle shouldn't kill the
--- receiver until the user manually re-enables in u-center.
--- @function write_constellation(id, on)
function gps.write_constellation(id, on)
    local c = find_constellation(id)
    if not c then return false end
    if c.locked and not on then return false end
    return ez.gps.set_signal_enabled(c.key, on, 800)
end

-- ---------------------------------------------------------------------------
-- Time sync background loop
-- ---------------------------------------------------------------------------

local HOUR_MS = 3600 * 1000
local POLL_MS = 2000    -- how often to check for a fix

-- Internal state so multiple start() calls don't stack coroutines.
local _sync_started = false

local function power_blocks_sync()
    local ok, power = pcall(require, "services.power")
    if not ok or not power then return false end
    return not power.gps_sync_allowed()
end

local function try_sync_once(max_wait_ms)
    if power_blocks_sync() then return false end
    local started = ez.system.millis()
    while ez.system.millis() - started < max_wait_ms do
        if power_blocks_sync() then return false end
        if gps.is_enabled() then
            -- Time doesn't need a position fix — the module emits a valid
            -- UTC in GPRMC/GPZDA as soon as it's decoded the time-of-week
            -- from any tracked satellite, usually well before enough sats
            -- are locked for a 2D/3D fix. The year >= 2024 guard rejects
            -- the parser's initial "valid but zeroed" state.
            local t = ez.gps.get_time()
            if t and t.valid and (t.year or 0) >= 2024 then
                local ok = ez.gps.sync_time()
                if ok then
                    ez.log("[gps] synced system clock to GPS time")
                    return true
                end
            end
        end
        -- Sleep in small chunks so toggling the enable flag takes effect quickly.
        local wake = ez.system.millis() + POLL_MS
        while ez.system.millis() < wake do defer() end
    end
    return false
end

--- Start the sync coroutine. Idempotent — safe to call from boot.
--- @function start_sync_loop()
function gps.start_sync_loop()
    if _sync_started then return end
    _sync_started = true

    spawn(function()
        while true do
            local mode = gps.get_sync_mode()
            if mode == "boot" then
                try_sync_once(5 * 60 * 1000)
                -- After a successful or failed boot sync, park forever —
                -- user can re-sync by toggling the mode in settings.
                while gps.get_sync_mode() == "boot" do
                    local wake = ez.system.millis() + 30 * 1000
                    while ez.system.millis() < wake do defer() end
                end
            elseif mode == "hourly" then
                try_sync_once(2 * 60 * 1000)
                local next_sync = ez.system.millis() + HOUR_MS
                while ez.system.millis() < next_sync and gps.get_sync_mode() == "hourly" do
                    local wake = ez.system.millis() + 30 * 1000
                    while ez.system.millis() < wake do defer() end
                end
            else
                -- "never" — poll the mode occasionally in case the user enables it.
                local wake = ez.system.millis() + 30 * 1000
                while ez.system.millis() < wake do defer() end
            end
        end
    end)
end


-- ---------------------------------------------------------------------------
-- Navigation database backup
-- ---------------------------------------------------------------------------
-- The T-Deck's GPS has no backup battery, so every boot is a cold start
-- that must download ephemeris from the sky (minutes of clear view). The
-- M10 can export its database (UBX-MGA-DBD): we save it to SD while there
-- is a fix and write it back at boot, which makes the next start warm as
-- long as the ephemeris is still fresh (about 4 h; the almanac and last
-- position still help for weeks).

gps.DB_PATH = "/sd/gps/nav.dbd"
local DB_SAVE_EVERY_MS = 10 * 60 * 1000
-- The first save waits 15 min into a fix: ephemeris is broadcast in 30 s
-- cycles and with a weak signal the receiver needs several passes to
-- collect it for most satellites. An earlier dump holds mostly almanac.
local DB_FIRST_SAVE_MS = 15 * 60 * 1000
local _ttff_logged = false

-- One line per event in /sd/gps/ttff.log, to measure cold vs warm
-- starts in the field: "<uptime s> <unix> <event>".
local function db_log(msg)
    ez.storage.mkdir("/sd/gps")
    ez.storage.append_file("/sd/gps/ttff.log",
        string.format("%d %d %s\n", ez.system.millis() // 1000, os.time() or 0, msg))
end
local _db_last_save = nil
local _db_fix_since = nil

local function db_poll_dump()
    local st = ez.gps.database_state()
    if st == "running" then
        ez.system.set_timer(500, db_poll_dump)
        return
    end
    local data = st == "done" and ez.gps.take_database() or nil
    if data and #data > 0 then
        ez.storage.mkdir("/sd/gps")
        -- Keep the previous backup unless the new one is safely written.
        if ez.storage.write_file(gps.DB_PATH .. ".tmp", data) then
            ez.storage.remove(gps.DB_PATH)
            if ez.storage.rename(gps.DB_PATH .. ".tmp", gps.DB_PATH) then
                _db_last_save = ez.system.millis()
                print(string.format("[gps] saved navigation database (%d bytes)", #data))
                db_log("saved " .. #data)
            end
        end
    end
end

local function db_tick()
    ez.system.set_timer(30000, db_tick)
    if not _ttff_logged and ez.gps.time_to_first_fix() > 0 then
        _ttff_logged = true
        db_log("first_fix_ms " .. ez.gps.time_to_first_fix())
    end
    if not ez.gps.is_valid() then _db_fix_since = nil return end
    local now = ez.system.millis()
    _db_fix_since = _db_fix_since or now
    local due = _db_last_save and (now - _db_last_save >= DB_SAVE_EVERY_MS)
        or (not _db_last_save and now - _db_fix_since >= DB_FIRST_SAVE_MS)
    if due and ez.gps.dump_database() then
        ez.system.set_timer(500, db_poll_dump)
    end
end

--- Restore the saved database (if any) and start the periodic backup.
--- Older chips that don't speak UBX just ignore the frames.
--- @function start_db_backup()
function gps.start_db_backup()
    if not (ez.gps.dump_database and ez.storage.exists) then return end
    -- AssistNow Autonomous (CFG-ANA-USE_ANA): the M10 extrapolates the
    -- orbits it has received a few days ahead. The predictions are part
    -- of the database dump, so a saved backup gives a fast start for
    -- days instead of the ~4 h broadcast ephemeris stays valid. Costs
    -- some receiver CPU (power) for a while after each new ephemeris.
    -- RAM layer only on this ROM chip, so it is set again every boot.
    local ana = ez.gps.set_signal_enabled(0x10230001, true, 800)
    db_log("ana " .. tostring(ana))
    if ez.storage.exists(gps.DB_PATH) then
        local data = ez.storage.read_file(gps.DB_PATH)
        if data and ez.gps.restore_database(data) then
            print(string.format("[gps] restored navigation database (%d bytes)", #data))
            ez.system.set_timer(10000, function()
                local r = ez.gps.restore_result()
                db_log(string.format("restore %d bytes accepted=%d rejected=%d pending=%s",
                    #data, r.accepted, r.rejected, tostring(r.pending)))
            end)
        else
            db_log("restore failed")
        end
    else
        db_log("boot no_backup")
    end
    ez.system.set_timer(30000, db_tick)
end


--- @pref gps_enabled
--- Boolean, default true; active SOS temporarily overrides the read gate.

--- @pref gps_sync_mode
--- never, boot (default), hourly; GPS-to-system-clock sync policy.

return gps
