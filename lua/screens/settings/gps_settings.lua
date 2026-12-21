-- GPS settings screen
-- Power mode (on demand / always on / off) and time-sync cadence. Changes
-- apply immediately through services.gps, which powers the receiver.

local ui        = require("ezui")
local gps_svc   = require("services.gps")
local gps_track = require("services.gps_track")

local GPS = { title = "GPS" }

-- Human-readable labels for the sync_mode enum. Order matches index → value below.
local SYNC_LABELS = { "Never", "At boot", "Hourly" }
local SYNC_VALUES = { "never", "boot",   "hourly" }

-- Power modes, see services.gps get_mode()/set_mode().
local MODE_LABELS = { "On demand (recommended)", "Always on", "Off" }
local MODE_VALUES = { "demand", "always", "off" }

local function mode_index()
    local cur = gps_svc.get_mode()
    for i, v in ipairs(MODE_VALUES) do
        if v == cur then return i end
    end
    return 1
end

local function sync_mode_index()
    local cur = gps_svc.get_sync_mode()
    for i, v in ipairs(SYNC_VALUES) do
        if v == cur then return i end
    end
    return 2  -- default "boot"
end

function GPS.initial_state()
    return {
        mode_index = mode_index(),
        sync_index = sync_mode_index(),
        chip       = nil,            -- filled in on_enter via UBX-MON-VER
        constellations = nil,        -- map of id -> bool, filled in on_enter
        toggle_error = nil,          -- transient "couldn't apply" message
    }
end

-- Background-load chip identification + per-constellation state. Each
-- VALGET is a synchronous round-trip (~150ms), so doing six in a row
-- on the build path would freeze the UI. We do them in on_enter while
-- the screen is settling and rebuild once the data lands.
function GPS:on_enter()
    -- Power the receiver while this screen is open: the chip probe and
    -- the live status below need it awake.
    gps_svc.acquire("settings")
    spawn(function()
        local chip = gps_svc.identify_chip(800)
        if not chip then
            self:set_state({ chip = { unsupported = true } })
            return
        end
        local caps = chip.capabilities
        local cmap = {}
        for _, c in ipairs(caps.constellations) do
            cmap[c.id] = ez.gps.get_signal_enabled(c.key, 300)
        end
        self:set_state({ chip = chip, constellations = cmap })
    end)
end

function GPS:on_exit()
    gps_svc.release("settings")
end

function GPS:build(state)
    local content = {}

    -- Section: Power
    content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
        ui.text_widget("Power", { color = "ACCENT", font = "ark12" })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(MODE_LABELS, {
            label = "GPS",
            value = state.mode_index,
            on_change = function(idx)
                state.mode_index = idx
                gps_svc.set_mode(MODE_VALUES[idx])
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "On demand: the receiver runs only while the map, navigation, a "
            .. "track, live location, SOS or a clock sync needs it, and sleeps "
            .. "30 s after. Off: the map hides your position and screens see no fix.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- Section: Clock sync
    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Clock sync", { color = "ACCENT", font = "ark12" })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(SYNC_LABELS, {
            label = "Mode",
            value = state.sync_index,
            on_change = function(idx)
                state.sync_index = idx
                gps_svc.set_sync_mode(SYNC_VALUES[idx])
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
        ui.text_widget(
            "At boot: sync once on first fix after boot. Hourly: re-sync every hour. "
            .. "The GPS clock is satellite-accurate, useful when no NTP server is available.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    -- Section: Chip + constellations
    --
    -- Chip identification comes from UBX-MON-VER (cached after the
    -- first probe). Constellation toggles drive UBX-CFG-VALSET writes
    -- to RAM + BBR; ACK / NAK from the chip is the source of truth, so
    -- on NAK we revert the local UI state to whatever the chip
    -- reports back. The chip gates which constellations are even
    -- shown — the MIA-M10Q's capability table doesn't list GLONASS,
    -- so its row never appears.
    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Chip", { color = "ACCENT", font = "ark12" })
    )
    if state.chip == nil then
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget("Detecting...", { font = "ark12", color = "TEXT_MUTED" })
        )
    elseif state.chip.unsupported then
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget("No UBX response (L76K variant?)",
                { font = "ark12", color = "TEXT_MUTED" })
        )
    else
        local caps = state.chip.capabilities or {}
        content[#content + 1] = ui.padding({ 2, 8, 0, 8 },
            ui.text_widget(string.format("%s  (hw %s)",
                caps.name or "Unknown",
                state.chip.hw or "?"),
                { font = "ark12", color = "TEXT_SEC" })
        )
        content[#content + 1] = ui.padding({ 0, 8, 2, 8 },
            ui.text_widget(state.chip.sw or "",
                { font = "ark10", color = "TEXT_MUTED" })
        )
        if caps.unknown then
            content[#content + 1] = ui.padding({ 2, 8, 4, 8 },
                ui.text_widget(
                    "Unknown chip -- toggles below are best-effort. "
                    .. "If a toggle won't stick, the chip doesn't support that signal.",
                    { wrap = true, font = "ark10", color = "WARNING" })
            )
        end

        -- Per-constellation toggles
        if state.constellations and caps.constellations then
            content[#content + 1] = ui.padding({ 8, 8, 4, 8 },
                ui.text_widget("Constellations", { color = "ACCENT", font = "ark12" })
            )
            for _, c in ipairs(caps.constellations) do
                local cur = state.constellations[c.id]
                if c.locked then
                    -- Render locked rows as text instead of an
                    -- interactive toggle so the user can't bump them.
                    content[#content + 1] = ui.padding({ 2, 8, 0, 8 },
                        ui.text_widget(
                            string.format("%s -- always on", c.label),
                            { font = "ark12", color = "TEXT" })
                    )
                else
                    content[#content + 1] = ui.padding({ 2, 8, 0, 8 },
                        ui.toggle(c.label, cur and true or false, {
                            on_change = function(val)
                                -- Optimistically flip the UI; if
                                -- VALSET NAKs we revert and surface
                                -- a transient error message.
                                state.constellations[c.id] = val
                                state.toggle_error = nil
                                self:set_state({})
                                spawn(function()
                                    local ok = gps_svc.write_constellation(c.id, val)
                                    if not ok then
                                        state.constellations[c.id] = not val
                                        state.toggle_error = c.label
                                            .. ": chip rejected change"
                                        self:set_state({})
                                    end
                                end)
                            end,
                        })
                    )
                end
                if c.hint then
                    content[#content + 1] = ui.padding({ 0, 8, 4, 8 },
                        ui.text_widget(c.hint,
                            { wrap = true, font = "ark10", color = "TEXT_MUTED" })
                    )
                end
            end
            if state.toggle_error then
                content[#content + 1] = ui.padding({ 4, 8, 4, 8 },
                    ui.text_widget(state.toggle_error,
                        { wrap = true, font = "ark12", color = "WARNING" })
                )
            end
        end
    end

    -- Section: Status (live)
    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Status", { color = "ACCENT", font = "ark12" })
    )

    local info = gps_svc.demand_info()
    if info then
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget(string.format("Receiver: %s  |  used by: %s",
                info.state, #info.holds > 0 and table.concat(info.holds, " ") or "-"),
                { wrap = true, font = "ark12", color = "TEXT_SEC" })
        )
    end

    local loc = ez.gps.get_location()
    local sats = ez.gps.get_satellites()
    local fix_line
    if loc and loc.valid then
        -- Positions arrive every second; mention the age only when they stop.
        local age = loc.age or 0
        fix_line = age < 2000 and string.format("Fix: %.5f, %.5f", loc.lat, loc.lon)
            or string.format("Fix: %.5f, %.5f  (last update %ds ago)", loc.lat, loc.lon, age // 1000)
    else
        fix_line = "Fix: none"
    end
    content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
        ui.text_widget(fix_line, { font = "ark12", color = "TEXT_SEC" })
    )

    if sats then
        content[#content + 1] = ui.padding({ 2, 8, 2, 8 },
            ui.text_widget(
                string.format("Satellites: %d  |  HDOP: %.1f", sats.count or 0, sats.hdop or 99.9),
                { font = "ark12", color = "TEXT_SEC" })
        )
    end

    -- Raw UART + parser diagnostics. Paired with a short hint line so
    -- the meaning of each stat is on-screen rather than buried in docs.
    local stats = ez.gps.get_stats and ez.gps.get_stats()
    if stats then
        local function stat_line(text)
            return ui.padding({ 1, 8, 0, 8 },
                ui.text_widget(text, { font = "ark12", color = "TEXT_SEC" }))
        end
        local function hint_line(text)
            return ui.padding({ 0, 8, 3, 8 },
                ui.text_widget(text, { font = "ark10", color = "TEXT_MUTED" }))
        end

        local last_rx
        if stats.last_byte_age == nil then
            last_rx = "--"
        elseif stats.last_byte_age < 1000 then
            last_rx = string.format("%dms", stats.last_byte_age)
        else
            last_rx = string.format("%.1fs", stats.last_byte_age / 1000)
        end
        content[#content + 1] = stat_line(
            string.format("Bytes: %d  |  Last RX: %s", stats.chars or 0, last_rx))
        content[#content + 1] = hint_line(
            "UART flow. Last RX <2s means the module is talking.")

        content[#content + 1] = stat_line(
            string.format("Passed: %d  |  CRC err: %d  |  With fix: %d",
                          stats.passed or 0, stats.failed or 0, stats.sentences or 0))
        content[#content + 1] = hint_line(
            "Valid NMEA vs bad checksums. With fix = carries a position.")

        local siv  = stats.sats_in_view or -1
        local used = sats and sats.count or 0
        local sat_line_text = (siv >= 0)
            and string.format("Sats: %d used / %d in view", used, siv)
            or  string.format("Sats: %d used / -- in view", used)
        content[#content + 1] = stat_line(sat_line_text)
        content[#content + 1] = hint_line(
            "In view = antenna sees. Used = locked into the fix.")

        local mode_names = { [1] = "no fix", [2] = "2D fix", [3] = "3D fix" }
        local quality_names = {
            [0] = "invalid", [1] = "GPS", [2] = "DGPS",
            [4] = "RTK fix", [5] = "RTK float", [6] = "dead reckoning",
        }
        local mode_str    = mode_names[stats.fix_mode] or "--"
        local quality_str = quality_names[stats.fix_quality] or "--"
        content[#content + 1] = stat_line(
            string.format("Mode: %s  |  Quality: %s", mode_str, quality_str))
        content[#content + 1] = hint_line(
            "Fix dimensionality and source (GPS / DGPS / RTK).")

        if stats.talkers and stats.talkers ~= "" then
            content[#content + 1] = stat_line(
                string.format("Talkers: %s", stats.talkers))
            content[#content + 1] = hint_line(
                "NMEA prefixes seen. GN=combined, GP=GPS, GL=GLONASS, GA=Galileo, GB=BeiDou, GQ=QZSS.")
        end
    end

    content[#content + 1] = ui.list_item({
        title = "Reset counters",
        subtitle = "Zero bytes / CRC / sat totals",
        on_press = function()
            ez.gps.reset_stats()
            self:set_state({})
        end,
    })

    -- Section: Track recording. The recorder is started/stopped from
    -- the Map screen; this panel only configures the sampling rule.
    content[#content + 1] = ui.padding({ 12, 8, 4, 8 },
        ui.text_widget("Track recording", { color = "ACCENT", font = "ark12" })
    )

    local track_prefs = gps_track.get_prefs()
    local INTERVAL_LABELS = { "1 s", "2 s", "5 s", "10 s", "30 s" }
    local INTERVAL_VALUES = { 1, 2, 5, 10, 30 }
    local DISTANCE_LABELS = { "Off", "2 m", "5 m", "10 m", "25 m" }
    local DISTANCE_VALUES = { 0, 2, 5, 10, 25 }

    local function index_for(arr, want)
        for i, v in ipairs(arr) do if v == want then return i end end
        return 1
    end

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(INTERVAL_LABELS, {
            label    = "Min interval",
            value    = index_for(INTERVAL_VALUES, track_prefs.min_interval_s),
            on_change = function(idx)
                gps_track.set_prefs({ min_interval_s = INTERVAL_VALUES[idx] })
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 6, 2, 6 },
        ui.dropdown(DISTANCE_LABELS, {
            label    = "Min distance",
            value    = index_for(DISTANCE_VALUES, track_prefs.min_distance_m),
            on_change = function(idx)
                gps_track.set_prefs({ min_distance_m = DISTANCE_VALUES[idx] })
            end,
        })
    )

    content[#content + 1] = ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(
            "A point is recorded only when BOTH thresholds clear. "
            .. "Tighter rules grow the file faster; looser rules can "
            .. "lose corners on a winding track. Start/stop via Map "
            .. "-> Alt+M.",
            { wrap = true, color = "TEXT_MUTED", font = "ark12" })
    )

    content[#content + 1] = ui.list_item({
        title = "Sync clock now",
        subtitle = "Requires a valid GPS time",
        on_press = function()
            if ez.gps.sync_time() then
                self:set_state({})
            end
        end,
    })

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("GPS", { back = true }),
        ui.scroll({ grow = 1, scroll_offset = state._scroll or 0 },
            ui.vbox({ gap = 0 }, content)),
        ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
    })
end

function GPS:update()
    -- Keep the live status fresh (fix, sat count) while the screen is open.
    -- Throttle to ~1 Hz so we don't rebuild the tree every frame.
    local now = ez.system.millis()
    if (now - (self._last_refresh or 0)) > 1000 then
        self._last_refresh = now
        self:set_state({})
    end
end

function GPS:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return GPS
