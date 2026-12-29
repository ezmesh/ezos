-- Signal tester screen
--
-- Pings a selected contact at a fixed interval and charts the RSSI of the
-- received replies against time. Two transports:
--   Direct — services.signal_test "SIGT" custom packet, not forwarded by
--            stock MeshCore repeaters, so the chart reflects raw direct
--            radio link quality between the two devices.
--   DM     — encrypted TXT_MSG through the normal DM path, which WILL go
--            through repeaters if the peer is out of direct range. The
--            RSSI then represents the last hop, not end-to-end; that
--            contrast with Direct mode is the whole reason both exist.
--   Flood  — SIGT custom packet sent FLOOD with no stored path (every
--            time), answered FLOOD; each reply shows the hops and the
--            repeater path both ways. Airtime-heavy, so at most one ping
--            per 30 s (Alt+M sets 30-300 s) and the test stops itself
--            after 2 h or when the screen closes.
--
-- With "Log coverage" on, the GPS is held on while the test runs and
-- every ping becomes a row in a services/coverage_log CSV, with the
-- position when the fix is at most 10 s old and none otherwise (Map > Alt+M > Coverage log...);
-- "Also record track" starts a gps_track recording alongside. The screen
-- holds a wakelock while a test runs.
--
-- Depends on lua/services/signal_test.lua being initialized at boot, which
-- installs the responder hooks on every firmware-flashed peer.

local ui            = require("ezui")
local node          = require("ezui.node")
local theme         = require("ezui.theme")
local screen_mod    = require("ezui.screen")
local contacts_svc  = require("services.contacts")
local signal_test   = require("services.signal_test")
local coverage_log  = require("services.coverage_log")
local hop_path      = require("util.hop_path")

-- ---------------------------------------------------------------------------
-- Chart widget (registered once on module load)
-- ---------------------------------------------------------------------------

-- Y-axis bounds. The low end is just past where stock LoRa with high SF /
-- low coding rate still squeaks through (-120 dBm) and the high end is
-- comfortably above line-of-sight close-range (-30 dBm). Any sample
-- outside this range gets clipped to the nearest edge so the trace never
-- escapes the chart box.
local CHART_MIN_DBM = -130
local CHART_MAX_DBM = -30

-- Reference lines. Labels correspond to the working-guide numbers the
-- user is calibrating against:
--   -60  line-of-sight close range
--   -80  solid
--   -100 getting thin
--   -120 where SF / coding rate start earning their keep
local CHART_REFS = {
    { dbm = -60,  label = "-60 LOS",   color = "SUCCESS" },
    { dbm = -80,  label = "-80 solid", color = "INFO" },
    { dbm = -100, label = "-100 thin", color = "WARNING" },
    { dbm = -120, label = "-120 edge", color = "ERROR" },
}

local CHART_LEFT_PAD = 26  -- room for axis labels ("-120")
local CHART_RIGHT_PAD = 4
local CHART_TOP_PAD = 4
local CHART_BOT_PAD = 4

local function rssi_color(rssi)
    if rssi >= -60  then return theme.color("SUCCESS") end
    if rssi >= -80  then return theme.color("INFO") end
    if rssi >= -100 then return theme.color("WARNING") end
    return theme.color("ERROR")
end

node.register("sig_chart", {
    measure = function(n, max_w, max_h)
        return max_w, n.height or 120
    end,

    draw = function(n, d, x, y, w, h)
        -- Background
        d.fill_rect(x, y, w, h, theme.color("S1"))
        d.draw_rect(x, y, w, h, theme.color("LINE"))

        local plot_x = x + CHART_LEFT_PAD
        local plot_y = y + CHART_TOP_PAD
        local plot_w = w - CHART_LEFT_PAD - CHART_RIGHT_PAD
        local plot_h = h - CHART_TOP_PAD - CHART_BOT_PAD
        if plot_w < 4 or plot_h < 4 then return end

        local span_dbm = CHART_MAX_DBM - CHART_MIN_DBM

        local function y_for(dbm)
            if dbm > CHART_MAX_DBM then dbm = CHART_MAX_DBM end
            if dbm < CHART_MIN_DBM then dbm = CHART_MIN_DBM end
            local norm = (dbm - CHART_MIN_DBM) / span_dbm
            return plot_y + plot_h - math.floor(norm * plot_h)
        end

        -- Reference lines + axis labels. Dashed horizontal lines at each
        -- guide-book threshold so the live trace can be read against the
        -- field-strength rubric at a glance.
        theme.set_font("mono")
        local label_x = x + 2
        for _, ref in ipairs(CHART_REFS) do
            local ry = y_for(ref.dbm)
            local col = theme.color(ref.color)
            -- 4-on/3-off dashed hline so the reference is visible but
            -- doesn't compete with the trace for attention.
            local seg_x = plot_x
            while seg_x < plot_x + plot_w do
                local seg_end = math.min(seg_x + 4, plot_x + plot_w)
                d.draw_hline(seg_x, ry, seg_end - seg_x, col)
                seg_x = seg_x + 7
            end
            d.draw_text(label_x, ry - 4, tostring(ref.dbm), col)
        end

        -- Trace. Samples carry absolute t_ms; window_ms and now_ms are
        -- passed by the screen so the chart slides continuously without
        -- the node having to touch the clock.
        local samples  = n.samples or {}
        local now_ms   = n.now_ms or ez.system.millis()
        local window   = n.window_ms or 60000
        local start_ms = now_ms - window

        local function x_for(t_ms)
            local norm = (t_ms - start_ms) / window
            if norm < 0 then norm = 0 end
            if norm > 1 then norm = 1 end
            return plot_x + math.floor(norm * plot_w)
        end

        local prev_x, prev_y
        for _, s in ipairs(samples) do
            if s.t_ms >= start_ms and s.rssi then
                local sx, sy = x_for(s.t_ms), y_for(s.rssi)
                local col = rssi_color(s.rssi)
                if prev_x then
                    d.draw_line(prev_x, prev_y, sx, sy, col)
                end
                d.fill_rect(sx - 1, sy - 1, 3, 3, col)
                prev_x, prev_y = sx, sy
            else
                -- A sample that falls off the left edge still informs
                -- the next segment's starting point, so advance prev
                -- without drawing.
                prev_x, prev_y = nil, nil
            end
        end

        -- "Now" tick on the right edge so it's obvious which way time flows.
        d.fill_rect(plot_x + plot_w - 1, plot_y, 1, plot_h,
            theme.color("MUTED"))
    end,
})

-- ---------------------------------------------------------------------------
-- Screen
-- ---------------------------------------------------------------------------

local MODE_DIRECT = "direct"
local MODE_DM     = "dm"
local MODE_FLOOD  = "flood"
local NEXT_MODE = { [MODE_DIRECT] = MODE_DM, [MODE_DM] = MODE_FLOOD, [MODE_FLOOD] = MODE_DIRECT }
local MODE_LABEL = {
    [MODE_DIRECT] = "Direct (no relay)",
    [MODE_DM]     = "DM (may relay)",
    [MODE_FLOOD]  = "Flood (path shown)",
}

-- Flood pings make every repeater in scope re-broadcast, so their
-- interval is never below 30 s. Pref sigt_flood_s (seconds) holds the
-- user's choice from the Alt+M menu, clamped to 30..300.
local FLOOD_MIN_S, FLOOD_MAX_S = 30, 300
local FLOOD_CHOICES = { 30, 60, 120, 300 }
local FLOOD_PREF = "sigt_flood_s"
-- A forgotten flood test stops itself after this long.
local FLOOD_MAX_RUN_MS = 2 * 60 * 60 * 1000
local LOG_PREF   = "sigt_log"     -- "1" = write a coverage log (default)
local TRACK_PREF = "sigt_track"   -- "1" = also record a GPS track
local WAKELOCK = "signal_test"

local function flood_interval_s()
    local v = tonumber(ez.storage.get_pref(FLOOD_PREF, FLOOD_MIN_S)) or FLOOD_MIN_S
    if v < FLOOD_MIN_S then v = FLOOD_MIN_S end
    if v > FLOOD_MAX_S then v = FLOOD_MAX_S end
    return math.floor(v)
end

local function pref_on(key, default)
    return ez.storage.get_pref(key, default and "1" or "0") == "1"
end

-- Rolling window of samples shown on the chart. Tuned to match the slower
-- 15 s ping cadence: a 4 min window at ~16 samples gives enough context
-- to see a walk-around trace without the chart feeling empty early on.
local MAX_SAMPLES  = 64
local CHART_WINDOW_MS = 4 * 60 * 1000

-- Returns true iff our node's pubkey sorts strictly below the peer's.
-- Used to pick a deterministic initiator when both peers have the tester
-- open: exactly one side sends pings, both sides chart the pingpong. If
-- either pubkey is unavailable (mesh not up yet, no peer selected), we
-- return false so nothing transmits and the test waits for the state.
local function is_initiator(state)
    -- Flood tests are started on purpose and home nodes never ping, so
    -- the device that pressed Start always sends.
    if state.mode == MODE_FLOOD then return true end
    local my = ez.mesh.get_public_key_hex and ez.mesh.get_public_key_hex()
    if not my or not state.peer_key then return false end
    return my < state.peer_key
end

-- Ping cadence, per transport. Direct (zero-hop REQ) is cheap — one
-- short packet hitting the peer's radio directly — so 15 s gives
-- dense coverage when walking around. DM mode rides the encrypted
-- TXT_MSG path with its own retries + possible repeater hops and is
-- genuinely costly on airtime; 60 s keeps that mode's footprint on
-- the mesh within reason. The active interval is picked from
-- PING_INTERVAL_MS[state.mode] when the test starts, and a mode
-- toggle stops the test so the next start picks up the new cadence.
local PING_INTERVAL_MS = {
    [MODE_DIRECT] = 15000,
    [MODE_DM]     = 60000,
}

-- Pending outgoing pings we haven't seen a reply for. Key = nonce, value
-- = send_ms. Used to compute round-trip time on reply (recorded into the
-- sample) and to drive the "lost" counter when a nonce is overwritten by
-- a newer ping without ever being matched.
local pending = {}

local function gen_nonce()
    -- 7 hex chars is plenty of entropy inside the 1 s interval window,
    -- and stays within lua_Integer range (0x7FFFFFFF) on the int32 Lua
    -- build the firmware ships with — math.random(0, 0xFFFFFFFF) overflows.
    return string.format("%07x", math.random(0, 0x7FFFFFFF))
end

local Screen = { title = "Signal test" }
local reply_rows, log_status

function Screen.initial_state()
    return {
        peer_key  = nil,  -- contact pub_key_hex
        peer_name = nil,
        mode      = MODE_DIRECT,
        running   = false,
        samples   = {},
        sent      = 0,
        received  = 0,
        last_rssi = nil,
    }
end

local function avg_rssi(samples)
    local sum, n = 0, 0
    for _, s in ipairs(samples) do
        if s.rssi then
            sum = sum + s.rssi
            n = n + 1
        end
    end
    if n == 0 then return nil end
    return sum / n
end

-- Push a sample into state and trigger a rebuild. Called from the bus
-- handler; the subscribe callback passes (self) through the closure.
local function push_sample(self, sample)
    local st = self._state
    st.samples[#st.samples + 1] = sample
    while #st.samples > MAX_SAMPLES do
        table.remove(st.samples, 1)
    end
    st.received = st.received + 1
    st.last_rssi = sample.rssi
    st.last_reply = sample
    self:set_state({})  -- rebuild with the mutated table
end

-- GPS hold for coverage logging (services/gps power on demand).
local function gps_hold(on)
    pcall(function()
        local g = require("services.gps")
        if on then g.acquire("sigt") else g.release("sigt") end
    end)
end

-- millis() of the last flood ping, kept across Stop/Start and screen
-- reopens so restarting cannot beat the 30 s floor. 500 ms of slack so
-- timer jitter on a 30 s interval does not skip every other ping.
local last_flood_ping_ms = nil

-- Fire off a single ping in the current mode. Also invalidates any
-- in-flight nonce for the same peer so the "lost" count reflects only
-- truly missed replies, not old pings that raced a new one.
local function do_ping(self)
    local st = self._state
    if not st.peer_key then return end
    if st.mode == MODE_FLOOD then
        local now = ez.system.millis()
        if last_flood_ping_ms and now - last_flood_ping_ms < FLOOD_MIN_S * 1000 - 500 then return end
        last_flood_ping_ms = now
    end
    local nonce = gen_nonce()
    pending[nonce] = ez.system.millis()
    st.sent = st.sent + 1

    -- Coverage log: every ping becomes a row. Without a fresh fix (GPS
    -- searching, or the last position older than 10 s) the row has no
    -- position, so the map skips it but ok/hops/rssi are kept.
    if self._log then
        self._log:sweep()
        self._log:probe(nonce, st.mode, coverage_log.fix())
    end

    if st.mode == MODE_DIRECT then
        signal_test.ping_direct(st.peer_key, nonce)
    elseif st.mode == MODE_FLOOD then
        signal_test.ping_flood(st.peer_key, nonce)
    else
        signal_test.ping_dm(st.peer_key, nonce)
    end
    self:set_state({})
end

local stop_running

local function start_running(self)
    if self._state.running then return end
    if not self._state.peer_key then return end
    self:set_state({ running = true, started_ms = ez.system.millis(), log_note = nil })
    screen_mod.acquire_wakelock(WAKELOCK)

    if pref_on(LOG_PREF, true) and is_initiator(self._state) then
        gps_hold(true)
        -- lazy: the CSV is created at the first ping.
        self._log = coverage_log.open(self._state.peer_key, self._state.peer_name, { lazy = true })
        if pref_on(TRACK_PREF, false) then
            local gps_track = require("services.gps_track")
            if not gps_track.is_active() then
                local ok, err = gps_track.start({ label = "sigt-" .. coverage_log.slug(self._state.peer_name) })
                if ok then self._track = true
                else self._state.log_note = "Track not started: " .. tostring(err) end
            end
        end
    end

    -- Only the initiator transmits; the responder's hooks (installed via
    -- signal_test.start() on on_enter) will echo incoming pings and post
    -- samples on the bus so this side still charts a trace. Without the
    -- role check both peers would ping each other at the same cadence
    -- and the airtime would double for no added information.
    if is_initiator(self._state) then
        do_ping(self)
        local cadence = PING_INTERVAL_MS[self._state.mode]
                     or PING_INTERVAL_MS[MODE_DIRECT]
        if self._state.mode == MODE_FLOOD then cadence = flood_interval_s() * 1000 end
        self._timer_id = ez.system.set_interval(cadence, function()
            if self._state.mode == MODE_FLOOD
                and ez.system.millis() - (self._state.started_ms or 0) >= FLOOD_MAX_RUN_MS then
                stop_running(self)
                self:set_state({ log_note = "Flood test stopped after 2 h" })
                return
            end
            do_ping(self)
        end)
    end
end

stop_running = function(self)
    if not self._state.running then return end
    self:set_state({ running = false })
    if self._timer_id then
        ez.system.cancel_timer(self._timer_id)
        self._timer_id = nil
    end
    screen_mod.release_wakelock(WAKELOCK)
    if self._log then
        self._log:close()
        if self._log.path then
            self._state.log_note = "Logged to " .. self._log.path
        end
        self._log = nil
        gps_hold(false)
    end
    if self._track then
        self._track = nil
        pcall(function() require("services.gps_track").stop() end)
    end
end

-- Peers to offer: contacts, the paired home node, then up to 20 recently
-- heard repeaters with a known key (home nodes answer pings from their
-- owner and admins without being a contact).
local function peer_candidates()
    local out, seen = {}, {}
    local function add(key, name, sub)
        if not key or seen[key:upper()] then return end
        seen[key:upper()] = true
        out[#out + 1] = { pub_key_hex = key, name = name ~= "" and name or key:sub(1, 8), sub = sub }
    end
    for _, c in ipairs(contacts_svc.get_all()) do add(c.pub_key_hex, c.name) end
    local ok, hn = pcall(require, "services.home_node")
    local n = ok and hn.get_node and hn.get_node() or nil
    if n and n.pub_hex then add(n.pub_hex, n.name or "Home node", "paired home node") end
    local heard = {}
    for _, nd in ipairs(ez.mesh.get_nodes and ez.mesh.get_nodes() or {}) do
        if nd.pub_key_hex and nd.role == 2 then heard[#heard + 1] = nd end
    end
    table.sort(heard, function(a, b) return (a.age_seconds or 1e9) < (b.age_seconds or 1e9) end)
    for i = 1, math.min(#heard, 20) do
        local nd = heard[i]
        add(nd.pub_key_hex, (nd.name or ""):gsub("[^\32-\126]", "?"), "heard repeater")
    end
    return out
end

local function pick_contact(self)
    local contacts = peer_candidates()

    -- Stash the signal-test screen under a dedicated name. Inside
    -- Picker:build the implicit `self` rebinds to the picker instance
    -- (method-call convention), so without this alias the on_press
    -- handlers would write their set_state() onto the picker's own
    -- state table — which is why earlier builds left the tester's
    -- Peer row stuck on "<pick>" after selection.
    local tester = self

    local Picker = { title = "Pick peer" }
    function Picker:build(_state)
        local rows = {}
        rows[#rows + 1] = ui.title_bar("Pick peer", { back = true })
        if #contacts == 0 then
            rows[#rows + 1] = ui.padding({ 20, 10, 10, 10 },
                ui.text_widget("No contacts yet", {
                    color = "MUTED", text_align = "center",
                })
            )
        else
            local items = {}
            for _, c in ipairs(contacts) do
                items[#items + 1] = ui.list_item({
                    title    = c.name,
                    subtitle = (c.sub and (c.sub .. " ") or "") .. c.pub_key_hex:sub(1, 8),
                    on_press = function()
                        -- Stopping any running test before the peer swap
                        -- avoids a stray reply from the old peer being
                        -- charted against the new peer's nonce space.
                        stop_running(tester)
                        tester:set_state({
                            peer_key  = c.pub_key_hex,
                            peer_name = c.name,
                            samples   = {},
                            sent      = 0,
                            received  = 0,
                            last_rssi = nil,
                        })
                        pending = {}
                        screen_mod.pop()
                    end,
                })
            end
            rows[#rows + 1] = ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, items))
        end
        return ui.vbox({ gap = 0, bg = "BG" }, rows)
    end
    function Picker:handle_key(k)
        if k.special == "BACKSPACE" or k.special == "ESCAPE" then return "pop" end
    end
    screen_mod.push(screen_mod.create(Picker, {}))
end

local function fmt_db(v) return v and string.format("%d", math.floor(v + 0.5)) or "--" end

-- Last reply in detail: hops and path both ways, with likely repeater
-- names (a 1-byte hash is only a guess, marked "?" when ambiguous).
reply_rows = function(state)
    local r = state.last_reply
    if not r then return ui.vbox({ gap = 0 }, {}) end
    local nodes = ez.mesh.get_nodes and ez.mesh.get_nodes() or {}
    local rows = {}
    local function mono(text, color)
        rows[#rows + 1] = ui.padding({ 1, 8, 1, 8 },
            ui.text_widget(text, { color = color or "TEXT", font = "mono", wrap = true }))
    end
    mono(string.format("back %s dBm %s dB, %d hop", fmt_db(r.rssi), fmt_db(r.snr), r.hops or 0))
    if r.path and (#r.path > 0 or state.mode == MODE_FLOOD) then
        mono("  " .. hop_path.describe(r.path, nodes), "MUTED")
    end
    if r.up_rssi then
        mono(string.format("there %s dBm %s dB, %d hop", fmt_db(r.up_rssi), fmt_db(r.up_snr), r.up_hops or 0))
        if r.up_path then mono("  " .. hop_path.describe(r.up_path, nodes), "MUTED") end
    end
    return ui.vbox({ gap = 0 }, rows)
end

-- Coverage-log status: GPS state, file path, notes.
log_status = function(self, state)
    local rows = {}
    local function line(text, color)
        rows[#rows + 1] = ui.padding({ 1, 8, 1, 8 },
            ui.text_widget(text, { color = color or "MUTED", wrap = true }))
    end
    if state.running and self._log then
        local st = self._log.stats
        local g = coverage_log.gps_status()
        line(coverage_log.gps_line(g), g.state == "fix" and "MUTED" or "AMBER")
        line(string.format("logged %d | ok %d | lost %d", st.sent, st.ok, st.lost))
        if st.no_fix > 0 then
            line(string.format("%d pings without a fresh fix (no position)", st.no_fix), "AMBER")
        end
        if self._log.write_error then line(self._log.write_error, "RED") end
    end
    if state.running and state.mode == MODE_FLOOD then
        local left = FLOOD_MAX_RUN_MS - (ez.system.millis() - (state.started_ms or 0))
        line(string.format("Flood: 1 ping / %d s, stops in %d min",
            flood_interval_s(), math.max(0, math.ceil(left / 60000))))
    end
    if state.log_note then line(state.log_note) end
    return ui.vbox({ gap = 0 }, rows)
end

function Screen:build(state)
    local peer_text = state.peer_name
        and (state.peer_name .. "  " .. (state.peer_key or ""):sub(1, 8))
        or "Pick a contact..."

    local mode_label = MODE_LABEL[state.mode] or state.mode
    local role = is_initiator(state) and "initiator" or "responder"

    local sample_count = #state.samples
    local last_str = state.last_rssi
        and string.format("%d dBm", math.floor(state.last_rssi))
        or "--"
    local avg = avg_rssi(state.samples)
    local avg_str = avg and string.format("%d dBm", math.floor(avg)) or "--"
    -- Loss is only meaningful on the initiator side, which tracks a
    -- sent-vs-received delta. The responder doesn't send; hide that
    -- field so it doesn't bogusly show the received count as "lost".
    local stats
    if is_initiator(state) then
        local lost = math.max(0, state.sent - state.received)
        stats = string.format("%s | %d rx | last %s | avg %s | lost %d",
            role, sample_count, last_str, avg_str, lost)
    else
        stats = string.format("%s | %d rx | last %s | avg %s",
            role, sample_count, last_str, avg_str)
    end

    local has_peer = state.peer_key ~= nil
    local start_label
    if not has_peer then
        start_label = "Pick peer first"
    elseif state.running then
        start_label = "Stop"
    else
        start_label = "Start"
    end

    -- Title stays pinned; everything else lives inside a scroll so the
    -- chart + stats + Start button are reachable on the 240 px screen
    -- even with the chart taking 115 px. Trackball/UP/DOWN walks the
    -- focus chain (peer row, mode row, button) and ezui auto-scrolls
    -- the focused widget into view; finger drag pans via touch_input.
    local scroll_content = ui.vbox({ gap = 0 }, {
        ui.list_item({
            compact  = true,
            title    = "Peer: " .. (state.peer_name or "<pick>"),
            trailing = state.peer_key and state.peer_key:sub(1, 8) or nil,
            on_press = function() pick_contact(self) end,
        }),

        ui.list_item({
            compact  = true,
            title    = "Mode: " .. mode_label,
            on_press = function()
                stop_running(self)
                self:set_state({
                    mode      = NEXT_MODE[state.mode] or MODE_DIRECT,
                    last_reply = nil,
                    samples   = {},
                    sent      = 0,
                    received  = 0,
                    last_rssi = nil,
                })
                pending = {}
            end,
        }),

        ui.padding({ 4, 6, 2, 6 }, {
            type = "sig_chart",
            height = 115,
            samples = state.samples,
            now_ms = ez.system.millis(),
            window_ms = CHART_WINDOW_MS,
        }),

        ui.padding({ 0, 8, 0, 8 },
            ui.text_widget(stats, { color = "MUTED", font = "mono" })
        ),

        reply_rows(state),

        ui.padding({ 2, 8, 6, 8 },
            ui.button(start_label, {
                on_press = function()
                    if not has_peer then
                        pick_contact(self)
                    elseif state.running then
                        stop_running(self)
                    else
                        start_running(self)
                    end
                end,
            })
        ),

        ui.padding({ 2, 8, 0, 8 }, ui.toggle("Log coverage (GPS)", pref_on(LOG_PREF, true), {
            on_change = function(v)
                ez.storage.set_pref(LOG_PREF, v and "1" or "0")
                self:set_state({})
            end,
        })),
        ui.padding({ 2, 8, 6, 8 }, ui.toggle("Also record track", pref_on(TRACK_PREF, false), {
            on_change = function(v)
                ez.storage.set_pref(TRACK_PREF, v and "1" or "0")
                self:set_state({})
            end,
        })),
        log_status(self, state),
    })

    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Signal test", { back = true }),
        ui.scroll({ grow = 1 }, scroll_content),
        ui.hint_bar({ { "enter", "select" }, { "P", "purge" }, { "back", "back" } }),
    })
end

function Screen:on_enter(resumed)
    -- resumed = true when an overlay on top was popped. The subscriptions
    -- and timers from the first show are still live until on_exit.
    if resumed then return end
    -- Install the responder + DM hook only while the screen is open. The
    -- peer must also have this screen open (or at least have the service
    -- started) for pings to come back. No background traffic otherwise.
    signal_test.start()

    self._sub = ez.bus.subscribe("signal_test/sample", function(_t, s)
        if not s then return end
        -- Gate on `running` so samples only land on the chart during an
        -- active test. Without this, the responder would keep recording
        -- every incoming ping even after the operator hit Stop.
        if not self._state.running then return end
        if self._state.peer_key and (s.pub_key_hex or ""):upper() ~= self._state.peer_key:upper() then return end
        -- Only credit samples whose mode matches what we're currently
        -- testing. Otherwise a stale DM reply to a previous Direct run
        -- would show up on the fresh Direct chart (and vice versa).
        if s.mode ~= self._state.mode then return end
        if s.nonce and pending[s.nonce] then
            pending[s.nonce] = nil
        end
        if self._log then self._log:on_sample(s) end
        push_sample(self, {
            t_ms = s.t_ms, rssi = s.rssi, snr = s.snr, hops = s.hops, path = s.path,
            up_rssi = s.up_rssi, up_snr = s.up_snr, up_hops = s.up_hops, up_path = s.up_path,
        })
    end)

    -- Tick screen invalidation so the chart's rolling window slides even
    -- when no new samples arrived since the last frame.
    -- While a logged test runs, rebuild every 2 s so the GPS line (fix
    -- age, satellites) stays live between pings.
    local ticks = 0
    self._redraw_timer = ez.system.set_interval(500, function()
        ticks = ticks + 1
        if ticks % 4 == 0 and self._state.running and self._log then
            self:set_state({})
        else
            screen_mod.invalidate()
        end
    end)
end

function Screen:on_exit()
    stop_running(self)
    if self._sub then
        ez.bus.unsubscribe(self._sub)
        self._sub = nil
    end
    if self._redraw_timer then
        ez.system.cancel_timer(self._redraw_timer)
        self._redraw_timer = nil
    end
    -- Tear the responder down so the device stops answering SIGT pings
    -- and stops storing SIGT DM replies once the tester is closed.
    signal_test.stop()
end

function Screen:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        return "pop"
    end
    -- Convenience: 'p' purges any SIGT pings/replies that leaked into the
    -- DM conversation with the active peer. Useful after a DM-mode run.
    if key.character == "p" and self._state.peer_key then
        signal_test.purge_dm_history(self._state.peer_key)
        return "handled"
    end
    return nil
end

-- Actions sheet (Alt+M or the top bar "more" icon).
function Screen:menu()
    local peer = self._state.peer_key
    local cur = flood_interval_s()
    local nxt = FLOOD_CHOICES[1]
    for i, v in ipairs(FLOOD_CHOICES) do
        if v == cur then nxt = FLOOD_CHOICES[i % #FLOOD_CHOICES + 1] end
    end
    return {
        { title = string.format("Flood interval: %d s", cur),
          subtitle = string.format("Change to %d s (applies at next Start)", nxt),
          on_press = function()
              ez.storage.set_pref(FLOOD_PREF, tostring(nxt))
              self:set_state({})
          end },
        { title = "Purge test DMs", key = "p", disabled = not peer,
          subtitle = not peer and "Pick a peer first" or nil,
          on_press = function()
              if peer then signal_test.purge_dm_history(peer) end
          end },
    }
end

return Screen
