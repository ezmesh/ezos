-- services/gps: user-facing gate around the ez.gps binding, and owner of
-- the receiver's power (issue #327).
--
-- Power: consumers call gps.acquire(tag) / gps.release(tag) (or the timed
-- gps.request_fix(tag, ms)); util/gps_demand decides from those holds, the
-- mode and the power tier whether the receiver should be on, and this
-- service applies it with ez.gps.set_power (UBX-RXM-PMREQ backup). Reads
-- (get_location etc.) never power the receiver up by themselves.
--
-- Preferences (stored under NVS via ez.storage.get_pref):
--   gps_enabled   : boolean (default true)        master switch
--   gps_mode      : "demand" (default) | "always" power policy while enabled
--   gps_sync_mode : "never" | "boot" | "hourly"   clock sync cadence

local gps = {}

local PREF_ENABLED   = "gps_enabled"
local PREF_SYNC_MODE = "gps_sync_mode"
local PREF_MODE      = "gps_mode"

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

--- Persist boolean v as the GPS enable preference (the master switch).
--- @function set_enabled(v)
function gps.set_enabled(v)
    ez.storage.set_pref(PREF_ENABLED, v and true or false)
    if gps._apply_prefs then gps._apply_prefs() end
end

--- Return the power mode: "demand" (power only while something holds the
--- GPS), "always" or "off" (master switch off).
--- @function get_mode()
function gps.get_mode()
    if not pref_bool(PREF_ENABLED, DEFAULTS.enabled) then return "off" end
    local m = ez.storage.get_pref(PREF_MODE, "demand")
    return m == "always" and "always" or "demand"
end

--- Set the power mode. "off" clears the master switch; "demand" and
--- "always" set it and store the mode.
--- @function set_mode(mode)
function gps.set_mode(mode)
    if mode == "off" then
        ez.storage.set_pref(PREF_ENABLED, false)
    else
        ez.storage.set_pref(PREF_MODE, mode == "always" and "always" or "demand")
        ez.storage.set_pref(PREF_ENABLED, true)
    end
    if gps._apply_prefs then gps._apply_prefs() end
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
    local loc = ez.gps.get_location()
    -- A fix from before the receiver was last powered up (or while it is
    -- off) is a last-known position, not the current one.
    if loc and loc.valid and ez.gps.get_power then
        local p = ez.gps.get_power()
        if not p.on or (loc.age or 0) > p.since_ms then
            loc.valid = false
            loc.stale = true
        end
    end
    return loc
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
-- Receiver power on demand (issue #327)
-- ---------------------------------------------------------------------------

local demand_mod = require("util.gps_demand")
local _demand = nil          -- util/gps_demand instance, created by init_power()
local _tick_pending = false  -- a follow-up tick timer is scheduled
local _db_before_off = nil   -- set by the database backup section below

local function tier()
    local p = package.loaded["services.power"]
    return (p and p.current_mode and p.current_mode()) or "normal"
end

local function now() return ez.system.millis() end

local function apply(on)
    if not (ez.gps and ez.gps.set_power) then return end
    if on then
        ez.gps.set_power(true)
        ez.log("[gps] receiver on")
        -- Waking from backup reboots the receiver, which drops RAM-layer
        -- settings; re-enable AssistNow Autonomous once it is up.
        ez.system.set_timer(600, function()
            if _demand and _demand.powered then
                ez.gps.set_signal_enabled(0x10230001, true, 800)
                gps.trim_nmea()
            end
        end)
        ez.bus.post("gps/power", { on = true })
    else
        local function off()
            -- Something may have acquired it while the database dumped.
            if _demand and _demand.powered then return end
            if ez.gps.set_power(false) then
                ez.log("[gps] receiver off")
                ez.bus.post("gps/power", { on = false })
            else
                -- A database restore is still streaming: try again soon.
                ez.system.set_timer(2000, function()
                    if _demand and not _demand.powered then off() end
                end)
            end
        end
        if _db_before_off then _db_before_off(off) else off() end
    end
end

-- NMEA sentences the parser never reads. TinyGPS++ uses GGA and RMC; the
-- status code reads GSA (fix mode) and GSV (satellites in view). GLL and
-- VTG repeat what RMC already carries, so they are switched off on UART1
-- (CFG-MSGOUT-NMEA_ID_GLL_UART1 / _VTG_UART1, rate 0) to cut the bytes
-- the ESP32 receives and parses every second. CFG-VALSET writes RAM +
-- BBR, and this runs again on every receiver power-up.
local NMEA_OFF_KEYS = { 0x209100CA, 0x209100B1 }

--- Switch off the NMEA sentences ezOS does not parse (GLL, VTG).
--- @function trim_nmea()
function gps.trim_nmea()
    for _, k in ipairs(NMEA_OFF_KEYS) do
        ez.gps.set_signal_enabled(k, false, 300)
    end
end

local function tick()
    if not _demand then return end
    _demand:set_tier(tier())
    local _, changed = _demand:tick(now())
    if changed then apply(_demand.powered) end
    -- Keep ticking only while something is time-based: a grace period
    -- running or a timed hold. Otherwise acquire/release drive it, so an
    -- idle device does not wake every second for the GPS.
    local timed = _demand:state() == "grace"
    for _, h in pairs(_demand.holds) do if h.dur then timed = true end end
    if timed and not _tick_pending then
        _tick_pending = true
        ez.system.set_timer(1000, function()
            _tick_pending = false
            tick()
        end)
    end
end

--- Hold the receiver on under a tag until release(tag). Re-acquiring a tag
--- refreshes it. opts.kind: "user" (default; something the user started),
--- "background" (system duty; ignored in survival) or "sos" (overrides
--- the master switch and every tier). opts.timeout_ms makes the hold
--- expire on its own.
--- @function acquire(tag, opts)
--- @example
--- gps.acquire("map")      -- on_enter
--- gps.release("map")      -- on_exit
--- @end
function gps.acquire(tag, opts)
    if not _demand then gps.init_power() end
    _demand:acquire(tag, now(), opts)
    tick()
end

--- Drop the hold for tag; the receiver powers down after the grace period
--- (30 s, 10 s frugal, 0 survival) once nothing else holds it.
--- @function release(tag)
function gps.release(tag)
    if not _demand then return end
    _demand:release(tag)
    tick()
end

--- Power up for at most timeout_ms (default 120 s) to get a fix for a
--- one-off need, such as sharing the current position. Returns true when
--- a fresh fix is already available (no wait needed).
--- @function request_fix(tag, timeout_ms)
function gps.request_fix(tag, timeout_ms)
    local loc = gps.get_location()
    if loc and loc.valid then return true end
    gps.acquire(tag, { timeout_ms = timeout_ms or 120000 })
    return false
end

--- Whether tag currently holds the receiver.
--- @function holding(tag)
function gps.holding(tag)
    return _demand ~= nil and _demand:holding(tag)
end

--- Whether the receiver is currently powered.
--- @function is_powered()
function gps.is_powered()
    if not _demand then return true end
    return _demand.powered
end

--- "off", "searching" or "fix", for status indicators.
--- @function power_state()
function gps.power_state()
    if not gps.is_powered() then return "off" end
    local loc = gps.get_location()
    return (loc and loc.valid) and "fix" or "searching"
end

--- Diagnostics: { mode, tier, state, holds = {"tag:kind", ...} }.
--- @function demand_info()
function gps.demand_info()
    if not _demand then return nil end
    return { mode = _demand.mode, tier = _demand.tier, state = _demand:state(),
        holds = _demand:tags() }
end

function gps._apply_prefs()
    if not _demand then return end
    _demand:set_mode(gps.get_mode())
    tick()
end

--- Create the power state machine from the prefs and start applying it.
--- Called from boot; safe to call again. The receiver is on at boot, so
--- without a hold it powers down after the grace period.
--- @function init_power()
function gps.init_power()
    if _demand then return end
    _demand = demand_mod.new({ mode = gps.get_mode(), tier = tier(), powered = true })
    ez.bus.subscribe("power/mode_changed", function() tick() end)
    tick()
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

-- True when NTP set the system clock recently enough that a GPS time fix
-- adds nothing: synced this boot, at most NTP_FRESH_MS ago, and the clock
-- reads a plausible year. The receiver draws 35-40 mA while it searches,
-- and indoors a boot-time sync searches for the full five minutes.
local NTP_FRESH_MS = 2 * 3600 * 1000
local function clock_set_by_ntp()
    local n = ez.ntp
    if not (n and n.is_synced and n.is_synced()) then return false end
    local at = n.last_sync_ms and n.last_sync_ms()
    if not at or ez.system.millis() - at > NTP_FRESH_MS then return false end
    local t = ez.system.get_time and ez.system.get_time()
    return t ~= nil and (t.year or 0) >= 2024
end
gps._clock_set_by_ntp = clock_set_by_ntp

local function try_sync_once(max_wait_ms)
    if power_blocks_sync() then return false end
    if not gps.is_enabled() then return false end
    if clock_set_by_ntp() then return true end
    -- Duty cycle: hold the receiver for this attempt only.
    gps.acquire("clock", { kind = "background", timeout_ms = max_wait_ms })
    local ok = false
    local started = ez.system.millis()
    while ez.system.millis() - started < max_wait_ms do
        if power_blocks_sync() then gps.release("clock") return false end
        -- NTP got there first (WiFi connects a few seconds into boot):
        -- drop the claim now instead of searching for satellites.
        if clock_set_by_ntp() then
            ez.log("[gps] clock set by NTP, GPS time sync skipped")
            ok = true
            break
        end
        if gps.is_enabled() then
            -- Time doesn't need a position fix — the module emits a valid
            -- UTC in GPRMC/GPZDA as soon as it's decoded the time-of-week
            -- from any tracked satellite, usually well before enough sats
            -- are locked for a 2D/3D fix. The year >= 2024 guard rejects
            -- the parser's initial "valid but zeroed" state.
            -- Only time decoded since this power-up counts.
            local t = ez.gps.get_time()
            local p = ez.gps.get_power and ez.gps.get_power()
            if t and t.valid and (t.year or 0) >= 2024
                    and (not p or (t.age and t.age >= 0 and t.age <= p.since_ms)) then
                if ez.gps.sync_time() then
                    ez.log("[gps] synced system clock to GPS time")
                    ok = true
                    break
                end
            end
        end
        -- Sleep in small chunks so toggling the enable flag takes effect quickly.
        wait_ms(POLL_MS)
    end
    gps.release("clock")
    return ok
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
                    wait_ms(30 * 1000)
                end
            elseif mode == "hourly" then
                try_sync_once(2 * 60 * 1000)
                local next_sync = ez.system.millis() + HOUR_MS
                while ez.system.millis() < next_sync and gps.get_sync_mode() == "hourly" do
                    wait_ms(30 * 1000)
                end
            else
                -- "never" — poll the mode occasionally in case the user enables it.
                wait_ms(30 * 1000)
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
local _fix_logged = nil   -- last fix state written to ttff.log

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
        if require("util.atomic_file").write(gps.DB_PATH, data) then
            _db_last_save = ez.system.millis()
            print(string.format("[gps] saved navigation database (%d bytes)", #data))
            db_log("saved " .. #data)
        end
    end
end

local function db_tick()
    ez.system.set_timer(30000, db_tick)
    if not _ttff_logged and ez.gps.time_to_first_fix() > 0 then
        _ttff_logged = true
        db_log("first_fix_ms " .. ez.gps.time_to_first_fix())
    end
    local loc = gps.get_location()
    -- Log fix gains and losses (30 s resolution) so a field test can be
    -- read back: TinyGPS keeps valid=true after the sky is lost, so a
    -- fix counts as held only while it is at most 10 s old.
    local fresh = gps.is_powered() and loc ~= nil and loc.valid and (loc.age or -1) >= 0
        and loc.age <= 10000
    if fresh ~= _fix_logged and (fresh or _fix_logged ~= nil) then
        local s = ez.gps.get_satellites and ez.gps.get_satellites()
        db_log(string.format("fix %s sats=%s", fresh and "on" or "lost",
            tostring(s and s.count or "?")))
    end
    _fix_logged = fresh
    if not (gps.is_powered() and loc and loc.valid) then _db_fix_since = nil return end
    local now = ez.system.millis()
    _db_fix_since = _db_fix_since or now
    local due = _db_last_save and (now - _db_last_save >= DB_SAVE_EVERY_MS)
        or (not _db_last_save and now - _db_fix_since >= DB_FIRST_SAVE_MS)
    if due and ez.gps.dump_database() then
        ez.system.set_timer(500, db_poll_dump)
    end
end

-- Before an on-demand power-down: if the receiver has had a fix long
-- enough to collect ephemeris and the backup is older than the save
-- interval, dump it first so the next boot starts warm. The receiver
-- keeps its data in backup mode anyway; the file only matters after a
-- reboot. `off` runs when the dump is done (or at once).
local DB_SAVE_BEFORE_OFF_MS = 5 * 60 * 1000
_db_before_off = function(off)
    local now = ez.system.millis()
    local due = _db_fix_since and now - _db_fix_since >= DB_SAVE_BEFORE_OFF_MS
        and (not _db_last_save or now - _db_last_save >= DB_SAVE_EVERY_MS)
    _db_fix_since = nil
    if not (due and ez.gps.dump_database and ez.gps.dump_database()) then
        off()
        return
    end
    local function poll()
        if ez.gps.database_state() == "running" then
            ez.system.set_timer(500, poll)
            return
        end
        db_poll_dump()
        off()
    end
    ez.system.set_timer(500, poll)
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
    -- Keep the receiver on while the restore streams in.
    gps.acquire("dbrestore", { kind = "background", timeout_ms = 20000 })
    local ana = ez.gps.set_signal_enabled(0x10230001, true, 800)
    db_log("ana " .. tostring(ana))
    gps.trim_nmea()
    local data = require("util.atomic_file").read(gps.DB_PATH)
    if data then
        if ez.gps.restore_database(data) then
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

--- Posted when the service powers the receiver up or down.
--- @bus gps/power
--- @payload { on = boolean }

--- @pref gps_mode
--- demand (default) or always; power policy while gps_enabled is on.

--- @pref gps_sync_mode
--- never, boot (default), hourly; GPS-to-system-clock sync policy.

return gps
