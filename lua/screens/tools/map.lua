-- Map screen: offline TDMAP viewer with GPS integration.
-- Thin screen that composes services/map_archive with the map_view widget.

local ui          = require("ezui")
local theme       = require("ezui.theme")
local screen_mod  = require("ezui.screen")
local map_archive = require("services.map_archive")
local map_view    = require("ezui.widgets.map_view").map_view
local gps_svc     = require("services.gps")
local gps_track   = require("services.gps_track")
local contacts    = require("services.contacts")
local link_quality = require("services.link_quality")
local coverage_log = require("services.coverage_log")

-- Peer visibility prefs. Defaults intentionally favour "show nearby
-- infrastructure + my contacts, but not strangers" -- see issue #125.
-- NVS keys are capped at 15 chars; these are deliberately tight.
local PEER_PREF_REPEATERS = "map_peer_inf"  -- repeaters + room servers
local PEER_PREF_CONTACTS  = "map_peer_con"  -- chat nodes I've added
local PEER_PREF_ALL_CHAT  = "map_peer_all"  -- every chat node we've heard
local PEER_PREF_STALE     = "map_peer_stale" -- include 24h-7d old peers

-- Observed-coverage overlay toggle (issue #121). Off by default so the
-- map stays uncluttered for users who don't care; the M-key menu turns
-- it on. NVS key <= 15 chars.
local COVERAGE_PREF = "map_coverage"

-- Cached mesh peer list for the overlays (see gather_peers below).
-- Kept up here so on_enter can drop it after the peer prefs changed.
local _peers = { list = nil, ms = 0, dirty = false, sub = nil }

-- Staleness thresholds (seconds since the peer's last ADVERT).
local STALE_DIM_AGE = 24 * 60 * 60      -- 24h: dim
local STALE_HIDE_AGE = 7 * 24 * 60 * 60 -- 7d:  hide entirely

local function pref_on(key, default_on)
    local v = ez.storage.get_pref(key, default_on and "1" or "0")
    return v == "1" or v == 1 or v == true
end

-- Last-view prefs are keyed per archive so switching between, say, a world
-- overview and a city detail archive doesn't strand you outside the new
-- archive's bounds.
local map_prefs = require("util.map_prefs")
-- Fallback center when no saved view exists. Roughly central Netherlands at a
-- zoom that shows the whole country on a 320×240 viewport.
local DEFAULT_VIEW = { lat = 52.1, lon = 5.3, zoom = 6 }

-- Alternate palette order for the T-toggle. Must match keys registered in
-- ezui.theme (built-in: "dark", "light").
local THEMES = { "dark", "light" }

local Map = { title = "Map" }

-- Parse the last-view pref blob: "lat,lon,zoom". Returns nil on any failure so
-- the caller falls back to DEFAULT_VIEW.
local function parse_saved_view(raw)
    if type(raw) ~= "string" then return nil end
    local lat, lon, z = raw:match("^(-?[%d%.]+),(-?[%d%.]+),(%d+)$")
    if not lat then return nil end
    return { lat = tonumber(lat), lon = tonumber(lon), zoom = tonumber(z) }
end

-- initial_state(path): the loader screen passes the archive path so the
-- restored view, title, and on-disk pref are all scoped to that archive.
-- A bare call (no path) keeps the legacy /sd/maps/world.tdmap default so
-- direct ui.push_screen invocations during development still work.
function Map.initial_state(archive_path)
    archive_path = archive_path or "/sd/maps/world.tdmap"
    local saved = parse_saved_view(map_prefs.get_view(archive_path))
    local v = saved or DEFAULT_VIEW
    return {
        archive_path    = archive_path,
        archive         = nil,
        loading         = true,
        error           = nil,
        center_lat      = v.lat,
        center_lon      = v.lon,
        zoom            = v.zoom,
        show_labels     = true,
        follow_gps      = false,
        used_saved_view = saved ~= nil,  -- If false, snap to archive bounds on load
    }
end

-- UI restore hooks (services.ui_restore, issue #384): centre, zoom
-- and the label layer. Applied before the archive finishes loading, so
-- used_saved_view keeps the loader from snapping to the archive bounds.
function Map.save_state(inst)
    local s = inst._state
    if not s or type(s.center_lat) ~= "number" then return nil end
    return { lat = s.center_lat, lon = s.center_lon, zoom = s.zoom,
             labels = s.show_labels ~= false, follow = s.follow_gps == true }
end

function Map.restore_state(inst, t)
    if type(t.lat) ~= "number" or type(t.lon) ~= "number" or type(t.zoom) ~= "number" then return end
    inst:set_state({ center_lat = t.lat, center_lon = t.lon, zoom = t.zoom,
                     show_labels = t.labels ~= false, follow_gps = t.follow == true,
                     used_saved_view = true })
end

-- How long the archive open may take before the screen gives up.
local OPEN_TIMEOUT_MS = 10000
-- Error text for "no archive at all", so build() can show the empty state.
local NO_ARCHIVE = "No map archives found"

-- Open every archive under /sd/maps (plus `path`). Returns nil and
-- NO_ARCHIVE when neither `path` nor any .tdmap in /sd/maps exists, so
-- the caller does not wait on reads of a file that is not there.
local function open_archives(path)
    local any = ez.storage.exists(path)
    if not any then
        for _, f in ipairs(ez.storage.list_dir("/sd/maps") or {}) do
            if not f.is_dir and f.name:lower():match("%.tdmap$") then any = true; break end
        end
    end
    if not any then return nil, NO_ARCHIVE end
    return map_archive.open_all(path)
end

function Map:on_enter()
    local inst = self
    -- Power the receiver while the map is open (released in on_exit).
    gps_svc.acquire("map")
    -- Peer prefs may have changed in Settings while we were away.
    _peers.list = nil

    -- Tap-to-recenter and drag-to-pan are handled inside the map_view
    -- widget itself (on_touch_down / on_touch_drag / on_touch_up). The
    -- bridge cancels touch/tap dispatch the moment an owns_touch widget
    -- sees a move event, so this screen used to leak a duplicate
    -- subscriber on every re-entry without ever firing it.
    local s = self._state
    if s.archive or s.error then return end
    local path = s.archive_path or "/sd/maps/world.tdmap"
    -- async.task wraps spawn with begin()/done() so the status-bar
    -- spinner reflects this load and clears even if something errors.
    local async = require("ezui.async")
    -- The open must always resolve: a missing SD card or archive, a
    -- raised error inside the task, or an open that never returns all
    -- end in the "No map" / error view instead of an endless spinner.
    local settle = require("ezui.load_state").watchdog(OPEN_TIMEOUT_MS, function()
        if inst._map_exited then return end
        inst:set_state({ loading = false, error = "Timed out opening the map archive" })
    end)
    async.task(function()
        local ok, arc, err = pcall(open_archives, path)
        if not ok then arc, err = nil, tostring(arc) end
        if inst._map_exited or not settle() then
            if arc then arc:close() end
            return
        end
        if not arc then
            inst:set_state({ loading = false, error = err or "failed to open archive",
                             no_archive = err == NO_ARCHIVE })
            return
        end
        -- Clamp the restored zoom against this archive's bounds.
        local z = inst._state.zoom or DEFAULT_VIEW.zoom
        if z < arc.header.min_zoom then z = arc.header.min_zoom end
        if z > arc.header.max_zoom then z = arc.header.max_zoom end

        -- Snap to archive center when there's no saved view OR when the
        -- saved view sits outside the archive's bounds (e.g. you panned
        -- around in a Netherlands archive and then opened a Spain one).
        local center_lat = inst._state.center_lat
        local center_lon = inst._state.center_lon
        local b = arc.header.bounds
        local saved_outside = b and (
            (center_lat or 0) < b.south or (center_lat or 0) > b.north
            or (center_lon or 0) < b.west  or (center_lon or 0) > b.east)
        if (not inst._state.used_saved_view and b) or saved_outside then
            center_lat = (b.north + b.south) / 2
            center_lon = (b.east  + b.west ) / 2
        end

        -- Every completed async tile load invalidates the screen. Without
        -- this the first frame sees "pending" everywhere, tiles land in
        -- cache seconds later, and nothing triggers a repaint.
        arc.on_tile_loaded = function() screen_mod.invalidate() end
        inst:set_state({
            archive    = arc,
            loading    = false,
            zoom       = z,
            center_lat = center_lat,
            center_lon = center_lon,
        })
    end)
end

function Map:on_exit()
    self._map_exited = true
    gps_svc.release("map")
    local s = self._state
    if s.archive then
        -- Leaving the map must never raise: a screen created without
        -- initial_state() has no archive_path (on_enter falls back to
        -- the default archive), and saving the view is best effort.
        local path = s.archive_path or "/sd/maps/world.tdmap"
        local ok, err = pcall(map_prefs.set_view, path, string.format(
            "%.6f,%.6f,%d", tonumber(s.center_lat) or 0, tonumber(s.center_lon) or 0,
            math.tointeger(s.zoom) or DEFAULT_VIEW.zoom))
        if not ok then ez.log("[map] saving view failed: " .. tostring(err)) end
        pcall(s.archive.close, s.archive)
        s.archive = nil
    end
end

-- Called from screen.update() each frame. Cheap on non-follow frames; when
-- follow_gps is on, pulls the latest fix and recenters the map. While a
-- track recording session is active we invalidate every ~1 s so the live
-- polyline tail extends in step with the recorder's sampling cadence.
function Map:update()
    local s = self._state
    if gps_track.is_active() or require("services.navigation").target()
        or require("services.live_location").accept_incoming() then
        local now = ez.system.millis()
        if (now - (self._last_track_tick or 0)) > 1000 then
            self._last_track_tick = now
            screen_mod.invalidate()
        end
    end
    if not (s.follow_gps and s.archive) then return end
    local loc = gps_svc.get_location()
    if not (loc and loc.valid) then return end
    -- Skip tiny deltas so we don't trigger a rebuild every tick from GPS noise.
    local dlat = math.abs((s.center_lat or 0) - loc.lat)
    local dlon = math.abs((s.center_lon or 0) - loc.lon)
    if dlat < 1e-5 and dlon < 1e-5 then
        screen_mod.invalidate()
        return
    end
    self:set_state({ center_lat = loc.lat, center_lon = loc.lon })
end

function Map:handle_key(key)
    local ch = key.character
    local s = self._state

    -- Zoom / labels. ezui.focus only routes arrow keys to the focused widget;
    -- character keys fall through to the screen, so zoom lives here rather
    -- than inside map_view's on_key (where it never gets called).
    -- Bare i / o zoom too: + and - need the sym layer on the device.
    if ch == "+" or ch == "=" or ch == "i" or ch == "I" or key.special == "PAGE_UP" then
        local arc = s.archive
        if arc then
            local z = math.min((s.zoom or 0) + 1, arc.header.max_zoom)
            if z ~= s.zoom then
                arc:invalidate_missing()
                self:set_state({ zoom = z })
            end
        end
        return "handled"
    end
    if ch == "-" or ch == "_" or ch == "o" or ch == "O" or key.special == "PAGE_DOWN" then
        local arc = s.archive
        if arc then
            local z = math.max((s.zoom or 0) - 1, arc.header.min_zoom)
            if z ~= s.zoom then
                arc:invalidate_missing()
                self:set_state({ zoom = z })
            end
        end
        return "handled"
    end
    if ch == "l" or ch == "L" then
        self:set_state({ show_labels = not (s.show_labels ~= false) })
        return "handled"
    end

    -- H = "home": jump once to the current GPS fix without toggling follow-mode.
    -- (G still toggles follow-mode; use H when you just want a one-shot recenter.)
    if ch == "h" or ch == "H" then
        local loc = gps_svc.get_location()
        if loc and loc.valid then
            self:set_state({
                center_lat = loc.lat,
                center_lon = loc.lon,
                follow_gps = false,
            })
        end
        return "handled"
    end

    if ch == "g" or ch == "G" then
        -- First press: jump to current fix if available. Second press: toggle follow-mode.
        local loc = gps_svc.get_location()
        if loc and loc.valid and not s.follow_gps then
            self:set_state({
                follow_gps = true,
                center_lat = loc.lat,
                center_lon = loc.lon,
            })
        else
            self:set_state({ follow_gps = not s.follow_gps })
        end
        return "handled"
    end
    if ch == "t" or ch == "T" then
        local current = theme.name or "dark"
        local next_theme = (current == THEMES[1]) and THEMES[2] or THEMES[1]
        theme.set(next_theme)
        ez.storage.set_pref("theme", next_theme)
        self:set_state({})
        return "handled"
    end
    return nil
end

-- Alt+M actions on the Map.
--
-- "Set as broadcast home" is the issue #127 entry point: there is no
-- Settings entry and no dedicated picker screen. The user pans the map
-- so the centre crosshair sits on their authored "approximately me"
-- point (town centre, a nearby park -- not their actual home), then
-- commits via this menu. We write decimal-e6 strings into
-- `adv_home_lat` / `adv_home_lon` and `MeshCore::sendAnnounce()`
-- (C++ side) picks them up on the next outgoing ADVERT.
--
-- The "Clear" entry only shows when at least one half is set so the
-- menu doesn't grow useless entries in the default case.
local function home_is_set()
    local lat = ez.storage.get_pref("adv_home_lat", "")
    local lon = ez.storage.get_pref("adv_home_lon", "")
    return (lat ~= "" and lat ~= nil) or (lon ~= "" and lon ~= nil)
end

-- Push a list-of-options menu. Used by the location-sharing actions to
-- pick a destination contact or channel after the user has panned to
-- the point they want to share. Pops itself before invoking on_pick so
-- the user lands back on the map (not on a stale picker) when the
-- destination chat takes over.
local function push_destination_picker(title, items, on_pick)
    local MenuDialog = require("screens.dialog.menu")
    local entries = {}
    for _, item in ipairs(items) do
        entries[#entries + 1] = {
            title = item.title,
            subtitle = item.subtitle,
            on_press = function() on_pick(item.value) end,
        }
    end
    if #entries == 0 then
        entries[#entries + 1] = {
            title = "(nothing to share to)",
            disabled = true,
        }
    end
    screen_mod.push(screen_mod.create(MenuDialog,
        MenuDialog.initial_state(entries, title)))
end

function Map:menu()
    local notifications = require("services.notifications")
    local nav = require("services.navigation")
    local Nav = require("screens.tools.navigation")
    local items = {}
    items[#items + 1] = {
        title = "Live location",
        subtitle = "Start or stop sharing with selected recipients",
        on_press = function()
            local def = require("screens.tools.live_location")
            screen_mod.push(screen_mod.create(def, def.initial_state()))
        end,
    }

    -- Parity with the +, -, L and H shortcuts: those need the punctuation
    -- layer or Page keys the device does not have.
    local function set_zoom(delta)
        local st, arc = self._state, self._state.archive
        if not arc then return end
        local z = math.max(arc.header.min_zoom,
            math.min((st.zoom or 0) + delta, arc.header.max_zoom))
        if z ~= st.zoom then
            arc:invalidate_missing()
            self:set_state({ zoom = z })
        end
    end
    items[#items + 1] = { title = "Zoom in", key = "i", on_press = function() set_zoom(1) end }
    items[#items + 1] = { title = "Zoom out", key = "o", on_press = function() set_zoom(-1) end }
    items[#items + 1] = {
        title = string.format("Centre %.4f, %.4f", self._state.center_lat or 0, self._state.center_lon or 0),
        subtitle = "Coordinates of the map centre",
        disabled = true,
    }
    items[#items + 1] = {
        title = "Map settings",
        subtitle = "Peer pins, staleness",
        on_press = function()
            local def = require("screens.settings.map_settings")
            screen_mod.push(screen_mod.create(def, def.initial_state and def.initial_state() or {}))
        end,
    }
    items[#items + 1] = {
        title = (self._state.show_labels ~= false) and "Hide labels" or "Show labels",
        key = "l",
        on_press = function()
            self:set_state({ show_labels = not (self._state.show_labels ~= false) })
        end,
    }
    items[#items + 1] = { title = "Centre on my position", key = "h", on_press = function()
        local loc = gps_svc.get_location()
        if loc and loc.valid then
            self:set_state({ center_lat = loc.lat, center_lon = loc.lon })
        else
            notifications.post({ title = "No GPS fix", source = "system" })
        end
    end }
    -- G and T replay through handle_key so the key and menu paths match.
    items[#items + 1] = {
        title = self._state.follow_gps and "Stop following GPS" or "Follow GPS",
        key = "g",
        on_press = function() self:handle_key({ character = "g" }) end,
    }
    items[#items + 1] = {
        title = (theme.name == "light") and "Dark map" or "Light map",
        subtitle = "Switches the system theme",
        key = "t",
        on_press = function() self:handle_key({ character = "t" }) end,
    }

    local function point() return {lat=self._state.center_lat,lon=self._state.center_lon,name="Map point"} end
    local function save(p)
        if not nav.valid(p) then notifications.post({title="No position to save",source="system"}); return end
        require("ezui.dialog").prompt({title="Waypoint name",value="Waypoint"},function(name)
            local ok,err=nav.save(p,name)
            notifications.post({title=ok and "Waypoint saved" or "Save failed",body=err,source="system"})
        end)
    end
    items[#items+1]={title="Navigate to this point",on_press=function() Nav.open(point()) end}
    items[#items+1]={title="Save this point",on_press=function() save(point()) end}
    items[#items+1]={title="Save GPS position",on_press=function()
        local p=gps_svc.get_location(); save(nav.fresh(p) and p or nil)
    end}
    items[#items+1]={title="Navigate to waypoint...",on_press=function()
        local list,err=nav.waypoints()
        if not list then notifications.post({title="Cannot read waypoints",body=err,source="system"}); return end
        local entries={}
        for _,p in ipairs(list) do entries[#entries+1]={title=p.name,value=p} end
        push_destination_picker("Waypoints",entries,Nav.open)
    end}
    items[#items+1]={title="Navigate to contact...",on_press=function()
        local entries={}
        for _,n in ipairs(ez.mesh.get_nodes() or {}) do
            if n.has_location and n.pub_key_hex and contacts.is_contact(n.pub_key_hex) and nav.valid(n) then
                entries[#entries+1]={title=nav.name(n.name),subtitle="Last known position",value={lat=n.lat,lon=n.lon,name=n.name}}
            end
        end
        push_destination_picker("Contact positions",entries,Nav.open)
    end}
    local recording=gps_track.current()
    if recording and recording.start_point then
        local p=recording.start_point
        items[#items+1]={title="Back to start",on_press=function() Nav.open({lat=p.lat,lon=p.lon,name="Track start"}) end}
    end
    if nav.target() then
        items[#items+1]={title="Show navigation",on_press=function() Nav.open() end}
        items[#items+1]={title="Stop navigation",on_press=function() nav.stop(); self:set_state({}) end}
    end

    items[#items + 1] = {
        title    = "Set as broadcast home",
        subtitle = "Broadcast this point in every ADVERT",
        on_press = function()
            local s = self._state
            local lat = s.center_lat
            local lon = s.center_lon
            if type(lat) ~= "number" or type(lon) ~= "number" then
                notifications.post({
                    title  = "Broadcast home not set",
                    body   = "Pan the map first so the centre is on a point.",
                    source = "system",
                })
                return
            end
            -- Decimal-e6 string keeps Lua-side and C++-side parsers
            -- agreed on encoding; the C++ ADVERT path packs the same
            -- integer into the wire format.
            local lat_e6 = math.floor(lat * 1000000 + (lat >= 0 and 0.5 or -0.5))
            local lon_e6 = math.floor(lon * 1000000 + (lon >= 0 and 0.5 or -0.5))
            ez.storage.set_pref("adv_home_lat", tostring(lat_e6))
            ez.storage.set_pref("adv_home_lon", tostring(lon_e6))
            notifications.post({
                title  = "Broadcast home set",
                body   = string.format(
                    "%.4f, %.4f -- this is broadcast in cleartext to " ..
                    "every node that hears your adverts. Treat it as " ..
                    "public.", lat, lon),
                source = "system",
            })
        end,
    }

    if home_is_set() then
        items[#items + 1] = {
            title    = "Clear broadcast home",
            subtitle = "Stop including a location in ADVERTs",
            on_press = function()
                ez.storage.set_pref("adv_home_lat", "")
                ez.storage.set_pref("adv_home_lon", "")
                notifications.post({
                    title  = "Broadcast home cleared",
                    body   = "Your ADVERTs no longer include a location.",
                    source = "system",
                })
            end,
        }
    end

    -- ---- Track recording (issue #108) ----
    if gps_track.is_active() then
        items[#items + 1] = {
            title    = "Stop recording route",
            subtitle = "Finalise and save the current track",
            on_press = function()
                local info, err = gps_track.stop()
                if info then
                    notifications.post({
                        title = err and "Track incomplete" or "Track saved",
                        body  = (info.label or "track")
                            .. "  (" .. tostring(info.saved_points) .. " points written)"
                            .. (err and (" - " .. err) or ""),
                        source = "system",
                    })
                    -- Force a rebuild so the status strip drops the REC badge.
                    self:set_state({})
                end
            end,
        }
    else
        items[#items + 1] = {
            title    = "Start recording route",
            subtitle = "Append every fix to /sd/tracks/...eztrack",
            on_press = function()
                local ok, err = gps_track.start({})
                if not ok then
                    notifications.post({
                        title = "Cannot start recording",
                        body  = err or "unknown error",
                        source = "system",
                    })
                    return
                end
                notifications.post({
                    title = "Recording started",
                    body  = "Stop via Alt+M when done.",
                    source = "system",
                })
                self:set_state({})
            end,
        }
    end

    items[#items + 1] = {
        title    = "Open saved track...",
        subtitle = "Browse and open previous recordings",
        on_press = function()
            local Viewer = require("screens.tools.track_viewer")
            screen_mod.push(screen_mod.create(Viewer, Viewer.initial_state()))
        end,
    }

    -- ---- Coverage logs (services/coverage_log) ----
    items[#items + 1] = {
        title    = "Coverage log...",
        subtitle = "Show a saved signal test / walk log",
        on_press = function()
            local logs = coverage_log.list()
            if #logs == 0 then
                notifications.post({ title = "No coverage logs",
                    body = "Run a Signal test with Log coverage on, or a Coverage walk.",
                    source = "system" })
                return
            end
            local map_self = self
            local opts = {}
            for _, lg in ipairs(logs) do
                opts[#opts + 1] = { title = lg.name, value = lg.path,
                    subtitle = string.format("%d KB", math.ceil(lg.size / 1024)) }
            end
            push_destination_picker("Coverage logs", opts, function(path)
                local pts, err = coverage_log.load(path)
                if not pts then
                    notifications.post({ title = "Cannot open log", body = err, source = "system" })
                    return
                end
                local upd = { walk_points = pts }
                if pts[1] then
                    upd.center_lat, upd.center_lon, upd.follow_gps = pts[1].lat, pts[1].lon, false
                end
                map_self:set_state(upd)
            end)
        end,
    }
    items[#items + 1] = {
        title    = "Upload coverage log...",
        subtitle = "Send a log to your home hub over Wi-Fi",
        on_press = function()
            local logs = coverage_log.list()
            if #logs == 0 then
                notifications.post({ title = "No coverage logs", source = "system" })
                return
            end
            local dialog = require("ezui.dialog")
            local function send(path)
                spawn(function()
                    local res, err = coverage_log.upload(path)
                    notifications.post({
                        title = res and "Coverage log uploaded" or "Upload failed",
                        body = res and string.format("%s rows, %s hidden near home",
                                tostring(res.rows or "?"), tostring(res.stripped or 0))
                            or tostring(err),
                        source = "system",
                    })
                end)
            end
            local function pick()
                local opts = {}
                for _, lg in ipairs(logs) do
                    opts[#opts + 1] = { title = lg.name, value = lg.path,
                        subtitle = string.format("%d KB", math.ceil(lg.size / 1024)) }
                end
                push_destination_picker("Upload to hub", opts, send)
            end
            -- Ask for the hub address and token the first time.
            local function need_token()
                if ez.storage.get_pref("hub_cov_tok", "") ~= "" then return pick() end
                dialog.prompt({ title = "Hub upload token",
                    message = "From coverage.token in the hub's secrets_dir",
                    password = true }, function(v)
                    if v and v ~= "" then
                        ez.storage.set_pref("hub_cov_tok", v)
                        pick()
                    end
                end)
            end
            if ez.storage.get_pref("hub_url", "") ~= "" then return need_token() end
            dialog.prompt({ title = "Home hub address",
                placeholder = "http://192.168.1.10:8080" }, function(v)
                if v and v:match("^https?://") then
                    ez.storage.set_pref("hub_url", v)
                    need_token()
                end
            end)
        end,
    }
    if self._state.walk_points then
        items[#items + 1] = {
            title = "Hide saved log",
            subtitle = "Back to the running or last test",
            on_press = function() self:set_state({ walk_points = false }) end,
        }
    end

    -- ---- Observed coverage overlay (issue #121) ----
    local coverage_on = pref_on(COVERAGE_PREF, false)
    items[#items + 1] = {
        title    = coverage_on
            and "Hide observed coverage"
            or  "Show observed coverage",
        subtitle = coverage_on
            and "Stop drawing distance rings around peers"
            or  "Ring at peer-to-here distance, styled by signal",
        on_press = function()
            ez.storage.set_pref(COVERAGE_PREF, coverage_on and "0" or "1")
            self:set_state({})
        end,
    }

    -- Share the current map center (the crosshair) as an ezme.sh
    -- location share. The DM variant encrypts to the recipient; the
    -- channel variant is plaintext. Both flow through the same
    -- chat send pipeline as a regular message, so the recipient sees
    -- a chat bubble they can act on via the standard context menu.
    local sharing_svc = require("services.sharing")

    items[#items + 1] = {
        title    = "Share this point -> DM...",
        subtitle = "Send the map center to a contact (encrypted)",
        on_press = function()
            local s = self._state
            local lat, lon = s.center_lat, s.center_lon
            if type(lat) ~= "number" or type(lon) ~= "number" then
                notifications.post({
                    title = "Cannot share",
                    body = "No map center -- open a map archive first.",
                    source = "system",
                })
                return
            end
            local contacts_svc = require("services.contacts")
            local picker = {}
            for _, c in ipairs(contacts_svc.get_all()) do
                picker[#picker + 1] = {
                    title = c.name or c.pub_key_hex:sub(1, 8),
                    subtitle = c.pub_key_hex:sub(1, 12) .. "...",
                    value = c,
                }
            end
            push_destination_picker("Share location to", picker, function(contact)
                local dm_svc = require("services.direct_messages")
                local url, err = sharing_svc.encode_gps_dm(
                    contact.pub_key_hex, lat, lon, nil)
                if url then
                    dm_svc.send(contact.pub_key_hex, url)
                    notifications.post({
                        title = "Location shared",
                        body = "Sent to " .. (contact.name or "contact"),
                        source = "system",
                    })
                else
                    notifications.post({
                        title = "Share failed",
                        body = err or "unknown error",
                        source = "system",
                    })
                end
            end)
        end,
    }

    items[#items + 1] = {
        title    = "Share this point -> Channel...",
        subtitle = "Post the map center to a channel (visible to all)",
        on_press = function()
            local s = self._state
            local lat, lon = s.center_lat, s.center_lon
            if type(lat) ~= "number" or type(lon) ~= "number" then
                notifications.post({
                    title = "Cannot share",
                    body = "No map center -- open a map archive first.",
                    source = "system",
                })
                return
            end
            local channels_svc = require("services.channels")
            local picker = {}
            for _, ch in ipairs(channels_svc.get_list()) do
                picker[#picker + 1] = {
                    title = ch.name,
                    subtitle = "Post to this channel",
                    value = ch.name,
                }
            end
            push_destination_picker("Share location to", picker, function(channel_name)
                local url, err = sharing_svc.encode_gps_channel(lat, lon, nil)
                if url then
                    channels_svc.send(channel_name, url)
                    notifications.post({
                        title = "Location shared",
                        body = "Posted to " .. channel_name,
                        source = "system",
                    })
                else
                    notifications.post({
                        title = "Share failed",
                        body = err or "unknown error",
                        source = "system",
                    })
                end
            end)
        end,
    }

    return items
end

-- Clip a ray from (cx, cy) through (px, py) to the rectangle [x, x+w] × [y, y+h].
-- Returns the (edge_x, edge_y) where the ray exits the rectangle. Only called
-- when (px, py) is known to be OUTSIDE the rectangle, so a valid exit always
-- exists and we don't need a miss case.
local function ray_to_edge(cx, cy, px, py, x, y, w, h)
    local dx = px - cx
    local dy = py - cy
    -- Parametric t at each potential exit plane; pick the smallest positive.
    local t = math.huge
    if dx > 1e-9 then       t = math.min(t, (x + w - 1 - cx) / dx)
    elseif dx < -1e-9 then  t = math.min(t, (x         - cx) / dx) end
    if dy > 1e-9 then       t = math.min(t, (y + h - 1 - cy) / dy)
    elseif dy < -1e-9 then  t = math.min(t, (y         - cy) / dy) end
    return cx + dx * t, cy + dy * t, dx, dy
end

-- Draw a small triangle arrow with its tip at (ax, ay) pointing in direction
-- (dx, dy). Size is half-length of the arrow in pixels.
local function draw_arrow(d, ax, ay, dx, dy, size, fill_color, outline_color)
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 1e-6 then return end
    local ux, uy = dx / len, dy / len       -- forward unit vector
    local vx, vy = -uy, ux                  -- perpendicular (left)
    -- Tip slightly inset so the triangle sits inside the viewport, not on the edge.
    local tx, ty = ax - ux * 2, ay - uy * 2
    -- Base center is behind the tip, base corners extend sideways.
    local bx, by = tx - ux * size, ty - uy * size
    local b1x, b1y = bx + vx * size * 0.6, by + vy * size * 0.6
    local b2x, b2y = bx - vx * size * 0.6, by - vy * size * 0.6
    d.fill_triangle(math.floor(tx), math.floor(ty),
                    math.floor(b1x), math.floor(b1y),
                    math.floor(b2x), math.floor(b2y), fill_color)
    d.draw_triangle(math.floor(tx), math.floor(ty),
                    math.floor(b1x), math.floor(b1y),
                    math.floor(b2x), math.floor(b2y), outline_color)
end

-- ASCII-sanitize a peer-originated string, keeping drawable emoji.
-- Built-in bitmap fonts only cover 0x20..0x7E (see CLAUDE.md). Mirror notifications.lua's policy
-- of replacing the offending byte with '?' rather than dropping it, so
-- the truncation length stays predictable.
local function ascii_safe(s)
    if type(s) ~= "string" then return "" end
    return require("util.charset").display(s)
end

-- Build the list of peers to draw, filtered by the user's visibility
-- prefs and the staleness thresholds. Returns an array of:
--   { lat, lon, role, name, stale }
-- `stale` is true when 24h < age < 7d AND the "show stale" pref is on.
-- Sorted infrastructure-last so room/repeater pins occlude chat pins
-- when they overlap (infrastructure is the more useful sighting).
-- Mesh nodes with a usable location, filtered by the peer prefs.
-- ez.mesh.get_nodes() builds a table per known node (up to 128) and the
-- filter reads four prefs from NVS: measured at 85-330 ms on the
-- device. The peers and coverage overlays both called it on every
-- frame, which made panning crawl. Node positions only change on an
-- ADVERT, so the filtered list is cached and rebuilt when a
-- mesh/node_discovered event marked it dirty (at most every
-- NODE_REFRESH_MS) or when it is NODE_MAX_AGE_MS old (ages and
-- contact changes). Live-location peers are cheap and merged fresh.
local NODE_REFRESH_MS = 5000
local NODE_MAX_AGE_MS = 30000

local function gather_mesh_peers()
    local show_infra   = pref_on(PEER_PREF_REPEATERS, true)
    local show_contact = pref_on(PEER_PREF_CONTACTS,  true)
    local show_all     = pref_on(PEER_PREF_ALL_CHAT,  false)
    local show_stale   = pref_on(PEER_PREF_STALE,     false)
    if not (show_infra or show_contact or show_all) then return {} end

    local nodes = ez.mesh.get_nodes() or {}
    local out = {}
    for _, n in ipairs(nodes) do
        if n.has_location then
            local age = n.age_seconds or 0
            local stale = age > STALE_DIM_AGE
            local ancient = age > STALE_HIDE_AGE
            local include = false
            if n.role == 2 or n.role == 3 then         -- repeater / room
                include = show_infra
            elseif n.role == 1 or n.role == 0 then     -- chat client (or unknown)
                if show_all then
                    include = true
                elseif show_contact and n.pub_key_hex
                       and contacts.is_contact(n.pub_key_hex) then
                    include = true
                end
            end
            if include and not ancient and (not stale or show_stale) then
                out[#out + 1] = {
                    lat         = n.lat,
                    lon         = n.lon,
                    role        = n.role or 0,
                    name        = ascii_safe(n.name or ""),
                    stale       = stale,
                    pub_key_hex = n.pub_key_hex,
                }
            end
        end
    end
    -- Chat first, infrastructure last -- the more important pin paints on top.
    table.sort(out, function(a, b) return (a.role or 0) < (b.role or 0) end)
    return out
end

local function gather_peers()
    if not _peers.sub and ez.bus and ez.bus.subscribe then
        _peers.sub = ez.bus.subscribe("mesh/node_discovered", function()
            _peers.dirty = true
        end)
    end
    local now = ez.system.millis()
    local age = now - _peers.ms
    if not _peers.list or age >= NODE_MAX_AGE_MS
            or (_peers.dirty and age >= NODE_REFRESH_MS) then
        _peers.list = gather_mesh_peers()
        _peers.ms = now
        _peers.dirty = false
    end
    local node_list = _peers.list
    local live = require("services.live_location").peers()
    if #live == 0 then return node_list end
    local live_keys = {}
    for _, p in ipairs(live) do if p.pub_key_hex then live_keys[p.pub_key_hex] = true end end
    local out = {}
    for _, p in ipairs(node_list) do
        if not (p.pub_key_hex and live_keys[p.pub_key_hex]) then out[#out + 1] = p end
    end
    for _, p in ipairs(live) do out[#out + 1] = p end
    -- Chat first, infrastructure last -- the more important pin paints on top.
    table.sort(out, function(a, b) return (a.role or 0) < (b.role or 0) end)
    return out
end

-- Draw a single peer pin. Shape depends on role; tone depends on
-- staleness so the user can tell at a glance which peers are fresh.
local function draw_peer_pin(d, px, py, peer, ink, halo)
    local ix, iy = math.floor(px), math.floor(py)
    if peer.role == 2 then
        -- Repeater: upward triangle (antenna).
        d.fill_triangle(ix, iy - 5, ix - 4, iy + 3, ix + 4, iy + 3, ink)
        d.draw_triangle(ix, iy - 5, ix - 4, iy + 3, ix + 4, iy + 3, halo)
    elseif peer.role == 3 then
        -- Room server: filled square (hub).
        d.fill_rect(ix - 4, iy - 4, 9, 9, ink)
        d.draw_rect(ix - 4, iy - 4, 9, 9, halo)
    else
        -- Chat node / contact: filled circle.
        d.fill_circle(ix, iy, 3, ink)
        d.draw_circle(ix, iy, 4, halo)
    end
end

-- Peer names drawn per frame (issue #540). Names are only drawn for
-- contacts and live-location peers plus the NEAREST_NAMES other peers
-- closest to the view centre; the rest show a pin only.
local MAX_PEER_NAMES = 8
local NEAREST_NAMES  = 5
-- Pins whose projected positions fall in the same CLUSTER_PX square
-- collapse into one pin with a count, so a city with dozens of nodes
-- reads as "23" instead of a solid blob.
local CLUSTER_PX = 14

local function boxes_overlap(ax, ay, aw, ah, b)
    return not (ax + aw < b[1] or ax > b[1] + b[3] or ay + ah < b[2] or ay > b[2] + b[4])
end

-- Peer overlay: pins for every peer with a recent ADVERT location.
-- `label_rects` holds the screen rects of the place names map_view drew
-- this frame; peer names that would cover one are skipped.
local function make_peers_overlay()
    -- Peer names and cluster counts keep the Normal font size under Large
    -- text, like the map's place names (theme.with_fixed_text).
    local function draw(d, x, y, w, h, project, label_rects)
        local peers = gather_peers()
        if #peers == 0 then return end

        local text_ink  = theme.color("TEXT")
        local muted_ink = theme.color("TEXT_MUTED")
        local accent    = theme.color("ACCENT")
        local deep      = theme.color("ACCENT_DEEP")
        local bg        = theme.color("BG")
        local cx, cy    = x + w / 2, y + h / 2

        -- Bucket visible peers into clusters.
        local cells, order = {}, {}
        for _, peer in ipairs(peers) do
            local px, py = project(peer.lat, peer.lon)
            if px and py and px >= x - 6 and px <= x + w + 5
                    and py >= y - 6 and py <= y + h + 5 then
                local key = math.floor(px / CLUSTER_PX) * 4096 + math.floor(py / CLUSTER_PX)
                local c = cells[key]
                if not c then
                    c = { list = {} }
                    cells[key] = c
                    order[#order + 1] = c
                end
                c.list[#c.list + 1] = { peer = peer, px = px, py = py }
            end
        end

        local singles = {}
        for _, c in ipairs(order) do
            if #c.list == 1 then
                local e = c.list[1]
                local peer = e.peer
                local is_contact = peer.live_age ~= nil or (peer.pub_key_hex
                    and contacts.is_contact(peer.pub_key_hex)) or false
                local ink  = peer.stale and muted_ink or (is_contact and accent or deep)
                local halo = peer.stale and bg or text_ink
                draw_peer_pin(d, e.px, e.py, peer, ink, halo)
                if peer.name ~= "" then
                    e.is_contact = is_contact
                    e.dist = (e.px - cx) ^ 2 + (e.py - cy) ^ 2
                    singles[#singles + 1] = e
                end
            else
                -- Cluster: one pin at the mean position with the count.
                local sx, sy, any_contact = 0, 0, false
                for _, e in ipairs(c.list) do
                    sx, sy = sx + e.px, sy + e.py
                    if e.peer.pub_key_hex and contacts.is_contact(e.peer.pub_key_hex) then
                        any_contact = true
                    end
                end
                local mx = math.floor(sx / #c.list)
                local my = math.floor(sy / #c.list)
                local label = tostring(#c.list)
                theme.set_font("ark10")
                local tw = theme.text_width(label)
                local bw = math.max(11, tw + 5)
                local fill = any_contact and accent or deep
                d.fill_rect(mx - bw // 2, my - 5, bw, 11, fill)
                d.draw_rect(mx - bw // 2 - 1, my - 6, bw + 2, 13, bg)
                d.draw_text(mx - tw // 2, my - theme.font_height() // 2,
                    label, theme.color("ACCENT_INK"))
                theme.set_font("medium")
            end
        end

        -- Contacts first, then the rest by distance from the centre.
        table.sort(singles, function(a, b)
            if a.is_contact ~= b.is_contact then return a.is_contact end
            return a.dist < b.dist
        end)
        local name_boxes = {}
        local others = 0
        theme.set_font("ark10")
        local lh = theme.font_height()
        for _, e in ipairs(singles) do
            if #name_boxes >= MAX_PEER_NAMES then break end
            local peer = e.peer
            local allowed = e.is_contact
            if not allowed and others < NEAREST_NAMES then
                allowed = true
                others = others + 1
            end
            if allowed then
                local label = require("util.charset").ascii(peer.name)
                if #label > 10 then label = label:sub(1, 10) end
                if peer.live_age then
                    label = label .. (peer.channel and " group " or " live ") .. math.floor(peer.live_age/60) .. "m"
                end
                local tw = theme.text_width(label)
                local lx = math.floor(e.px - tw / 2)
                local ly = math.floor(e.py + 6)
                local free = lx + tw > x and lx < x + w and ly < y + h
                for i = 1, #name_boxes do
                    if not free then break end
                    if boxes_overlap(lx, ly, tw, lh, name_boxes[i]) then free = false end
                end
                for i = 1, #(label_rects or {}) do
                    if not free then break end
                    if boxes_overlap(lx, ly, tw, lh, label_rects[i]) then free = false end
                end
                if free then
                    name_boxes[#name_boxes + 1] = { lx, ly, tw, lh }
                    -- 4-direction halo so the name stays legible on
                    -- any tile color, matching map_view's label style.
                    local label_ink = peer.stale and muted_ink or text_ink
                    d.draw_text(lx - 1, ly,     label, bg)
                    d.draw_text(lx + 1, ly,     label, bg)
                    d.draw_text(lx,     ly - 1, label, bg)
                    d.draw_text(lx,     ly + 1, label, bg)
                    d.draw_text(lx,     ly,     label, label_ink)
                end
            end
        end
        theme.set_font("medium")
    end
    return function(...) return theme.with_fixed_text(draw, ...) end
end

-- Draw a stippled (dashed / dotted) circle outline. The display
-- bindings only ship a solid draw_circle, so we walk the angle in
-- steps and draw / skip pixels by stride. stride 1 = every angle
-- sample (solid-ish), 2 = dashed, 3+ = dotted. Keeps the perimeter
-- pixel-counted so we never burn cycles on offscreen circles.
local function draw_dashed_circle(d, cx, cy, r, color, stride)
    if r < 2 then
        d.draw_circle(math.floor(cx), math.floor(cy), math.floor(r), color)
        return
    end
    -- Sample every ~1px along the circumference. 2*pi*r samples is
    -- finer than we need at small r and reasonable up to r ~120 px
    -- (the largest ring we'd ever draw before clipping kicks in).
    local steps = math.max(16, math.floor(2 * math.pi * r))
    local two_pi = 2 * math.pi
    for i = 0, steps - 1 do
        if (i % stride) == 0 then
            local a = (i / steps) * two_pi
            local px = math.floor(cx + r * math.cos(a))
            local py = math.floor(cy + r * math.sin(a))
            -- A single pixel reads as a dot at the stride densities
            -- we use (2 / 3 / 4). fill_rect 1x1 is cheaper than a
            -- draw_line of length 1 and reuses the rect path.
            d.fill_rect(px, py, 1, 1, color)
        end
    end
end

-- Coverage overlay (issue #121): for each peer with a recent location
-- and enough RSSI samples in the link_quality buffer, draw rings at
-- the observed peer-to-here distance. The bucket determines the inner
-- ring style; "good" links also draw extrapolated outer rings as the
-- "where can I probably reach" hint.
--
-- Honest about limits: this is an _observed_ heuristic, not a
-- prediction. Peers with fewer than MIN_RECENT samples in the last
-- hour are skipped (handled inside link_quality.get_quality).
local function make_coverage_overlay()
    return function(d, x, y, w, h, project)
        if not pref_on(COVERAGE_PREF, false) then return end
        -- Anchor the rings at the user's current GPS fix. Without a
        -- fix the "distance peer-to-here" has no meaning, so skip the
        -- whole overlay rather than guessing.
        local loc = gps_svc.get_location()
        if not (loc and loc.valid) then return end

        local accent = theme.color("ACCENT")
        local muted  = theme.color("TEXT_MUTED")

        local peers = gather_peers()
        for _, peer in ipairs(peers) do
            if peer.pub_key_hex then
                local q = link_quality.get_quality(peer.pub_key_hex)
                if q then
                    -- Convert the observed distance into screen pixels
                    -- via the projector. The peer's projected point and
                    -- the user's projected point are in the same screen
                    -- frame, so the pixel delta is the ring radius.
                    local upx, upy = project(loc.lat, loc.lon)
                    local ppx, ppy = project(peer.lat, peer.lon)
                    if upx and ppx then
                        local dx = ppx - upx
                        local dy = ppy - upy
                        local r = math.sqrt(dx * dx + dy * dy)
                        -- Clip cheaply: bail if even the inner ring is
                        -- entirely beyond the viewport diagonal, or so
                        -- small a circle round-trips to a degenerate
                        -- dot under the pin.
                        local diag = math.sqrt(w * w + h * h)
                        if r >= 6 and r <= diag * 1.2 then
                            -- Rings surround each peer at the
                            -- empirical user-to-peer distance, so the
                            -- centre is the peer's projected point.
                            -- Anchoring on the user's GPS dot instead
                            -- drew every ring as a bullseye through
                            -- the peer pin, which is not what the
                            -- "Observed coverage" overlay describes.
                            local cx, cy = ppx, ppy
                            -- Inner ring: empirical distance, styled
                            -- by the observed bucket.
                            if q.bucket == "good" then
                                d.draw_circle(math.floor(cx), math.floor(cy),
                                    math.floor(r), accent)
                                -- Extrapolated outer rings only for
                                -- "good" links: we have confidence
                                -- to project outward to a marginal /
                                -- poor envelope.
                                local r_marg = r * 1.6
                                local r_poor = r * 2.5
                                if r_marg <= diag * 1.2 then
                                    draw_dashed_circle(d, cx, cy, r_marg,
                                        muted, 2)
                                end
                                if r_poor <= diag * 1.2 then
                                    draw_dashed_circle(d, cx, cy, r_poor,
                                        muted, 3)
                                end
                            elseif q.bucket == "marginal" then
                                draw_dashed_circle(d, cx, cy, r, accent, 2)
                            else  -- "poor"
                                draw_dashed_circle(d, cx, cy, r, muted, 3)
                            end
                        end
                    end
                end
            end
        end
    end
end

-- Polyline overlay used for both the live in-progress recording and the
-- "Open saved track" preview from track_viewer. `pts` is an array of
-- { lat, lon } in chronological order. Draws line segments in the theme
-- accent colour with a small dot at the head (most recent point) so the
-- user can tell direction at a glance.
local function make_track_overlay(pts, opts)
    opts = opts or {}
    local accent_token = opts.color_token or "ACCENT"
    return function(d, x, y, w, h, project)
        if not pts or #pts < 1 then return end
        local ink = theme.color(accent_token)
        local halo = theme.color("BG")
        -- Track previous projected coord so we draw a single segment per
        -- pair. project() returns nil for out-of-archive lookups, in which
        -- case we restart the segment.
        local prev_px, prev_py
        for i, p in ipairs(pts) do
            local px, py = project(p.lat, p.lon)
            if not (px and py) then
                prev_px, prev_py = nil, nil
            else
                if prev_px then
                    -- Clip is cheap relative to redraw, so just draw and
                    -- let the framebuffer ignore off-screen pixels. The
                    -- overlay runs once per frame.
                    d.draw_line(math.floor(prev_px), math.floor(prev_py),
                                math.floor(px), math.floor(py), ink)
                end
                prev_px, prev_py = px, py
            end
            -- Head dot
            if i == #pts and px and py then
                local ix, iy = math.floor(px), math.floor(py)
                d.fill_circle(ix, iy, 3, ink)
                d.draw_circle(ix, iy, 4, halo)
            end
        end
    end
end

-- Coverage log points (services/coverage_log): one square per probe.
-- Accent = reply with no repeater in between (0 hops), amber = reply
-- through repeaters, red = no reply. At one spot the better result wins:
-- a direct reply is drawn over a relayed one, any reply over a miss.
-- `pts` is a saved log; nil draws the running or last log (live dots).
local function point_kind(p)
    if not p.ok then return "miss" end
    return (p.hops or 0) == 0 and "direct" or "mesh"
end

local function make_walk_overlay(pts)
    return function(d, x, y, w, h, project)
        local list = pts or coverage_log.live_points()
        if not list or #list == 0 then return end
        local col = {
            direct = theme.color("ACCENT"), mesh = theme.color("AMBER"),
            miss = theme.color("RED"), halo = theme.color("BG"),
        }
        for pass = 1, 3 do
            for _, p in ipairs(list) do
                local kind = point_kind(p)
                local rank = kind == "miss" and 1 or (kind == "mesh" and 2 or 3)
                if rank == pass then
                    local px, py = project(p.lat, p.lon)
                    if px and py and px >= x - 3 and px <= x + w + 2 and py >= y - 3 and py <= y + h + 2 then
                        local ix, iy = math.floor(px), math.floor(py)
                        d.fill_rect(ix - 3, iy - 3, 7, 7, col.halo)
                        d.fill_rect(ix - 2, iy - 2, 5, 5, col[kind])
                    end
                end
            end
        end
    end
end

-- GPS overlay: user-position dot when visible, edge arrow when off-screen.
-- Nothing if GPS is disabled in settings or no fix is available.
local function make_gps_overlay()
    return function(d, x, y, w, h, project)
        local loc = gps_svc.get_location()
        if not (loc and loc.valid) then return end
        local px, py = project(loc.lat, loc.lon)
        local accent = theme.color("ACCENT")
        local text   = theme.color("TEXT")
        local bg     = theme.color("BG")

        if px >= x and px <= x + w - 1 and py >= y and py <= y + h - 1 then
            -- In-view: target-style marker so it's distinct from other map ink.
            local ix, iy = math.floor(px), math.floor(py)
            d.fill_circle(ix, iy, 4, accent)
            d.draw_circle(ix, iy, 6, text)
            d.draw_circle(ix, iy, 7, bg)    -- halo keeps it legible on any palette
        else
            -- Off-screen: arrow at the viewport edge pointing toward the fix.
            -- Size 18 px: big enough to read on the 320×240 panel but not so
            -- big it dominates the view.
            local cx = x + w / 2
            local cy = y + h / 2
            local ex, ey, dx, dy = ray_to_edge(cx, cy, px, py, x, y, w, h)
            draw_arrow(d, ex, ey, dx, dy, 18, accent, text)
        end
    end
end

-- Scale bar for the status strip: the longest 1/2/5 x 10^n distance
-- that fits in SCALE_MAX_PX at the current zoom and latitude (Web
-- Mercator ground resolution, TILE_SIZE px per tile).
local SCALE_MAX_PX = 60

local function nice_scale(lat, zoom)
    local tile = map_archive.TILE_SIZE or 256
    local mpp = 40075016.686 * math.cos(math.rad(lat or 0)) / (tile * 2 ^ (zoom or 0))
    if mpp <= 0 then return nil end
    local max_m = mpp * SCALE_MAX_PX
    local p = 10 ^ math.floor(math.log(max_m, 10))
    local m = p
    for _, f in ipairs({ 5, 2, 1 }) do
        if f * p <= max_m then m = f * p; break end
    end
    local label = m >= 1000 and (string.format("%g", m / 1000) .. " km")
        or (string.format("%g", m) .. " m")
    return math.max(4, math.floor(m / mpp + 0.5)), label
end

local node_mod = require("ezui.node")
if not node_mod.handler("map_scale") then
    node_mod.register("map_scale", {
        measure = function(n, max_w, max_h)
            theme.set_font("mono")
            local h = theme.font_height()
            theme.set_font("medium")
            return SCALE_MAX_PX + 60, h
        end,
        draw = function(n, d, x, y, w, h)
            local px, label = nice_scale(n.lat, n.zoom)
            if not px then return end
            local ink = theme.color("TEXT")
            local by = y + h - 3
            d.fill_rect(x, by, px, 2, ink)
            d.fill_rect(x, by - 4, 2, 6, ink)
            d.fill_rect(x + px - 2, by - 4, 2, 6, ink)
            theme.set_font("mono")
            d.draw_text(x + px + 4, y + (h - theme.font_height()) // 2, label, theme.color("MUTED"))
            theme.set_font("medium")
        end,
    })
end

function Map:build(state)
    -- "No archive, no error" means the async open() hasn't resolved yet,
    -- regardless of whether the loading flag got seeded. Treat both as
    -- loading so callers that push us with an empty state (e.g. direct
    -- ui.push_screen without initial_state) still see a spinner instead
    -- of the map_view's bare "No map archive loaded" placeholder.
    local path = state.archive_path or "/sd/maps/world.tdmap"
    local ls = require("ezui.load_state")
    if state.loading or (not state.archive and not state.error) then
        return ui.vbox({ gap = 0 }, {
            ui.title_bar("Map", { back = true }),
            ls.view({ kind = "loading", title = "Opening " .. (path:match("[^/]+$") or path) .. "..." }),
            ui.hint_bar({ { "back", "back" } }),
        })
    end

    if state.error then
        local actions = {
            { label = "Choose map", on_press = function()
                local sm = require("ezui.screen")
                sm.replace(sm.create(require("screens.tools.map_loader"), { skip_default = true }))
            end },
            { label = "Help", on_press = function()
                require("screens.tools.help").open_doc("Maps", "@manual/maps.md")
            end },
        }
        return ui.vbox({ gap = 0 }, {
            ui.title_bar("Map", { back = true }),
            ls.view({
                kind  = state.no_archive and "empty" or "error",
                icon  = "map",
                title = state.no_archive and "No map on the SD card" or "Could not open map",
                body  = state.no_archive and "Copy a .tdmap file to /sd/maps/"
                        or tostring(state.error),
                actions = actions,
            }),
            ui.hint_bar({ { "enter", "select" }, { "back", "back" } }),
        })
    end

    -- Status strip: scale bar, zoom level, then the GPS follow and REC
    -- badges. The REC badge stays visible for the whole recording
    -- session since there is no global indicator outside the map.
    -- Centre coordinates moved to the Alt+M menu (issue #541).
    local badges = {}
    if state.follow_gps then badges[#badges + 1] = ui.badge("GPS") end
    if gps_track.is_active() then
        badges[#badges + 1] = ui.badge("REC", { tone = "red" })
    end

    local mv_node = map_view({
        grow        = 1,
        archive     = state.archive,
        center_lat  = state.center_lat,
        center_lon  = state.center_lon,
        zoom        = state.zoom,
        show_labels = state.show_labels,
        overlay_fn  = (function()
            -- Coverage rings paint first (deepest layer), then peer
            -- pins, then any track polyline (saved or in-progress),
            -- then the GPS dot on top so the user's own position is
            -- never occluded by a colocated peer pin, ring sample,
            -- or the track head dot.
            local coverage_fn = make_coverage_overlay()
            local peers_fn    = make_peers_overlay()
            local gps_fn      = make_gps_overlay()
            local walk_fn     = make_walk_overlay(state.walk_points)
            -- state.track_overlay is set by track_viewer; the live
            -- in-progress polyline is read fresh every frame via
            -- gps_track.live_points() so newly captured points
            -- appear without a state rebuild.
            local viewer_pts = state.track_overlay
            local viewer_fn  = viewer_pts and make_track_overlay(viewer_pts) or nil
            return function(d, x, y, w, h, project, label_rects)
                coverage_fn(d, x, y, w, h, project)
                peers_fn(d, x, y, w, h, project, label_rects)
                if viewer_fn then viewer_fn(d, x, y, w, h, project) end
                walk_fn(d, x, y, w, h, project)
                local live_pts = gps_track.live_points()
                if live_pts and #live_pts > 0 then
                    make_track_overlay(live_pts)(d, x, y, w, h, project)
                end
                local nav=require("services.navigation")
                local dest=nav.target()
                local loc=gps_svc.get_location()
                if dest and nav.fresh(loc) then
                    make_track_overlay({loc,dest},{color_token="AMBER"})(d,x,y,w,h,project)
                end
                gps_fn(d, x, y, w, h, project)
            end
        end)(),
        on_move     = function(lat, lon, z)
            -- Mutate state in place: the widget is re-drawing every frame
            -- anyway and a set_state here would force tree rebuilds at
            -- trackball rate. The status strip catches up on the next
            -- rebuild triggered by a zoom/theme/label change.
            local zoom_changed = state.zoom ~= z
            state.center_lat = lat
            state.center_lon = lon
            state.zoom = z
            -- Panning breaks follow-mode: the user is taking over.
            if state.follow_gps then state.follow_gps = false end
            -- A pinch zoom changes the level from inside the widget;
            -- rebuild so the status strip's Z readout follows.
            if zoom_changed then self:set_state({}) end
        end,
    })

    local strip = { { type = "map_scale", lat = state.center_lat or 0, zoom = state.zoom or 0 },
        ui.text_widget("Z" .. tostring(state.zoom or 0), { font = "mono", color = "MUTED" }) }
    for _, b in ipairs(badges) do strip[#strip + 1] = b end
    -- Coverage legend while probe dots are on the map.
    local dots = state.walk_points or coverage_log.live_points()
    if dots and #dots > 0 then
        strip[#strip + 1] = ui.text_widget("0hop", { font = "mono", color = "ACCENT" })
        strip[#strip + 1] = ui.text_widget("relay", { font = "mono", color = "AMBER" })
        strip[#strip + 1] = ui.text_widget("lost", { font = "mono", color = "RED" })
    end
    return ui.vbox({ gap = 0 }, {
        ui.title_bar("Map", { back = true }),
        mv_node,
        ui.padding({ 2, 8, 2, 8 }, ui.hbox({ gap = 8 }, strip)),
        -- Map keys. Hints that do not fit (Large text) move into the
        -- Alt+M menu; the full list is in the Maps manual page.
        ui.hint_bar({ { "i/o", "zoom" }, { "g", "follow GPS", "GPS" },
            { "l", "labels" }, { "back", "back" } }),
    })
end

return Map
