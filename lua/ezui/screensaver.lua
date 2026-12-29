-- Screensaver: a mesh radar drawn full screen once the idle ladder reaches
-- stage 2 (see ezui/screen.lua).
--
-- The device sits at the centre of three dotted hop rings. Neighbours from
-- ez.mesh.get_nodes() are placed on the ring for their hop count, at an
-- angle derived from their public key, and the rings turn slowly in
-- alternating directions. A received packet (mesh/packet bus, display only:
-- nothing is trusted or acted upon) animates as a dot hopping inward along
-- the packet's path. Below the radar: clock, date, node count and unread
-- messages. Every 10 minutes a beam sweeps once around the screen so each
-- pixel is lit at least once, which counters burn-in on a static layout.
--
-- Redraw rate: 2 fps while nothing moves, 5 fps while a packet hops
-- inward, 15 fps during the burn-in sweep (5 s every 10 minutes; its beam
-- has to pass over every pixel). screen.update() asks wants_frame() each
-- tick and only then marks the screen dirty, so the idle saver costs two
-- frames a second. Frames are drawn at the idle CPU clock (see
-- screen.render). In the frugal and survival power tiers received
-- packets are not animated at all: on a busy mesh the animation would
-- otherwise run most of the time.
-- Any key or touch dismisses it (screen.notify_input() calls stop()).

local theme = require("ezui.theme")
local dl    = require("ezui.dl")

local M = {}

local SW, SH = theme.SCREEN_W, theme.SCREEN_H
local CX, CY = 160, 92
local RX = { 52, 92, 130 }
local RY = { 32, 56, 78 }
local RING_DOTS = 96
local TWO_PI = 2 * math.pi
local ROT_RATE = 0.00004          -- rad per ms, sign alternates per hop

local MAX_NODES = 12
local STALE_S = 6 * 3600          -- not heard for this long = stale
local DATA_REFRESH_MS = 10000     -- node list / unread poll period
local IDLE_FRAME_MS = 500
local PACKET_FRAME_MS = 200       -- packet hop / arrival flash
local SWEEP_FRAME_MS = 66         -- burn-in sweep
local SEGMENT_MS = 900            -- packet hop duration per segment
local FLASH_MS = 400
local SWEEP_EVERY_MS = 10 * 60 * 1000
local SWEEP_MS = 5000
local SWEEP_LEN = 420
local SWEEP_TRAIL = 8
local SWEEP_STEP = 0.035

-- Message icon from the design board (16x16, # = pixel), packed once into
-- the MSB-first row bytes draw_bitmap_1bit expects.
local MSG_ICON = {
    "................", "................", "..############..", ".##############.",
    ".###.......####.", ".###.......####.", ".##############.", ".##############.",
    ".###....#######.", ".###....#######.", ".##############.", "..############..",
    "...####.........", "...###..........", "...##...........", "................",
}
local msg_bits
local function icon_bits()
    if msg_bits then return msg_bits end
    local out = {}
    for _, row in ipairs(MSG_ICON) do
        local v = 0
        for i = 1, 16 do
            v = v << 1
            if row:sub(i, i) == "#" then v = v | 1 end
        end
        out[#out + 1] = string.char(v >> 8, v & 0xFF)
    end
    msg_bits = table.concat(out)
    return msg_bits
end

local DOW = { "SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT" }
local MON = { "JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC" }
local SAKAMOTO = { 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 }

local function day_of_week(y, m, d)
    if m < 3 then y = y - 1 end
    return (y + y // 4 - y // 100 + y // 400 + SAKAMOTO[m] + d) % 7 + 1
end

local active = false
local sub_id = nil
local next_due = 0
local data_at = -DATA_REFRESH_MS
local data = nil               -- { nodes, count, unread, name }
local packet = nil             -- { route = {...}, t0 = ms }
local flash_until = 0
local sweep_start = nil
local sweep_next = 0

local function ascii_upper(s) return (dl.ascii(s or "")):upper() end

-- ---------------------------------------------------------------------------
-- Data
-- ---------------------------------------------------------------------------

local function hex_frac(hex)
    -- First 4 hex digits of the key as a 0..1 fraction.
    local v = tonumber((hex or ""):sub(1, 4), 16)
    return v and (v / 65536) or nil
end

local function collect()
    local r = { nodes = {}, count = 0, unread = 0, name = "" }
    local radio = ez.mesh and ez.mesh.is_initialized and ez.mesh.is_initialized()
    if radio then
        local nm = ez.mesh.get_node_name and ez.mesh.get_node_name() or ""
        if nm == "" and ez.mesh.get_short_id then nm = ez.mesh.get_short_id() or "" end
        nm = dl.ascii(nm)
        -- Own line, right-aligned: 24 mono glyphs (144 px) fit beside the clock.
        if #nm > 24 then nm = nm:sub(1, 24) end
        r.name = nm
        r.count = ez.mesh.get_node_count and ez.mesh.get_node_count() or 0
        local list = {}
        for _, n in ipairs(ez.mesh.get_nodes() or {}) do
            if n.pub_key_hex and n.age_seconds then list[#list + 1] = n end
        end
        table.sort(list, function(a, b) return a.age_seconds < b.age_seconds end)
        for i = 1, math.min(MAX_NODES, #list) do
            local n = list[i]
            local hop = math.max(1, math.min(3, tonumber(n.hops) or 1))
            r.nodes[i] = {
                hop = hop,
                base = hex_frac(n.pub_key_hex) or ((n.path_hash or 0) / 256),
                id = ascii_upper(n.pub_key_hex:sub(1, 3)),
                stale = n.age_seconds > STALE_S,
                path_hash = n.path_hash,
            }
        end
    end
    local ok, dm = pcall(require, "services.direct_messages")
    if ok and dm and dm.get_total_unread then r.unread = dm.get_total_unread() or 0 end
    return r
end

local function refresh(now)
    if not data or now - data_at >= DATA_REFRESH_MS then
        data = collect()
        data_at = now
    end
    return data
end

-- ---------------------------------------------------------------------------
-- Geometry
-- ---------------------------------------------------------------------------

local function ring_pos(hop, angle)
    return CX + math.floor(RX[hop] * math.cos(angle) + 0.5),
           CY + math.floor(RY[hop] * math.sin(angle) + 0.5)
end

local function node_angle(base, hop, now)
    return base * TWO_PI + now * ROT_RATE * ((hop % 2 == 1) and 1 or -1)
end

-- Bresenham line; `dotted` plots every third pixel.
local function line(d, x0, y0, x1, y1, color, dotted)
    if not dotted then d.draw_line(x0, y0, x1, y1, color); return end
    local dx, dy = math.abs(x1 - x0), -math.abs(y1 - y0)
    local sx = x0 < x1 and 1 or -1
    local sy = y0 < y1 and 1 or -1
    local err = dx + dy
    local i = 0
    while true do
        if i % 3 == 0 then d.draw_pixel(x0, y0, color) end
        if x0 == x1 and y0 == y1 then break end
        local e2 = 2 * err
        if e2 >= dy then err = err + dy; x0 = x0 + sx end
        if e2 <= dx then err = err + dx; y0 = y0 + sy end
        i = i + 1
    end
end

-- ---------------------------------------------------------------------------
-- Packet animation
-- ---------------------------------------------------------------------------

-- Build the route a packet took, outermost hop first. path holds one
-- hash per repeater, first repeater first, so the last byte is the hop
-- next to us. Hashes that match a known node use that node's position;
-- unknown hashes get a stable angle from the byte value.
local function on_packet(_, p)
    if not active or packet or type(p) ~= "table" then return end
    -- Low battery: keep the saver at its idle frame rate.
    local power = package.loaded["services.power"]
    if power and power.current_mode and power.current_mode() ~= "normal" then return end
    local path = type(p.path) == "string" and p.path or ""
    local size = tonumber(p.path_hash_size) or 1
    if size < 1 then size = 1 end
    local hops = #path // size
    local route = {}
    local first = math.max(1, hops - 5)   -- show at most the last 6 hops
    for i = first, hops do
        local hb = path:byte((i - 1) * size + 1)
        route[#route + 1] = { ring = math.min(3, hops - i + 1), hash = hb }
    end
    if #route == 0 then
        route[1] = { ring = 1, hash = math.floor(((p.timestamp or 0) * 7) % 256) }
    end
    packet = { route = route, t0 = ez.system.millis() }
    next_due = 0
end

-- Position of route point `pt` right now.
local function route_point(pt, now)
    local nd = data and data.nodes or {}
    for _, n in ipairs(nd) do
        if n.path_hash == pt.hash then
            return ring_pos(n.hop, node_angle(n.base, n.hop, now))
        end
    end
    local hop = pt.ring
    return ring_pos(hop, node_angle((pt.hash or 0) / 256, hop, now))
end

local function draw_packet(d, now)
    if not packet then return end
    local route = packet.route
    local nseg = #route                    -- last segment ends at "you"
    local el = now - packet.t0
    local seg = el // SEGMENT_MS
    if seg >= nseg then
        packet = nil
        flash_until = now + FLASH_MS
        return
    end
    local function pt(i)
        if i > nseg then return CX, CY end
        return route_point(route[i], now)
    end
    local ax, ay = pt(seg + 1)
    local bx, by = pt(seg + 2)
    local f = (el % SEGMENT_MS) / SEGMENT_MS
    local accent, deep = dl.c("ACCENT"), dl.c("ACCENT_DEEP")
    -- Trail: three earlier positions along the same segment.
    for k = 3, 1, -1 do
        local ff = math.max(0, f - k * 0.1)
        local x = ax + (bx - ax) * ff
        local y = ay + (by - ay) * ff
        d.fill_rect(math.floor(x), math.floor(y), 2, 2, deep)
    end
    d.fill_rect(math.floor(ax + (bx - ax) * f) - 1, math.floor(ay + (by - ay) * f) - 1, 3, 3, accent)
end

-- ---------------------------------------------------------------------------
-- Drawing
-- ---------------------------------------------------------------------------

local function draw_rings(d, now, line_c)
    for hop = 1, 3 do
        local rx, ry = RX[hop], RY[hop]
        for i = 0, RING_DOTS - 1 do
            local a = i * TWO_PI / RING_DOTS
            d.draw_pixel(CX + math.floor(rx * math.cos(a) + 0.5),
                         CY + math.floor(ry * math.sin(a) + 0.5), line_c)
        end
    end
end

local function draw_nodes(d, now, dim, line_c)
    local nodes = data.nodes
    local accent, deep = dl.c("ACCENT"), dl.c("ACCENT_DEEP")
    local ink = dl.c("INK")
    local pos = {}
    for i, n in ipairs(nodes) do
        local x, y = ring_pos(n.hop, node_angle(n.base, n.hop, now))
        pos[i] = { x, y }
    end
    -- Links first so dots and labels sit on top. The route a neighbour
    -- uses is not known, so every link runs to us.
    for i, n in ipairs(nodes) do
        if not n.stale then
            if n.hop == 1 then
                line(d, pos[i][1], pos[i][2], CX, CY, dim, false)
            else
                line(d, pos[i][1], pos[i][2], CX, CY, line_c, true)
            end
        end
    end
    dl.font("mono")
    local fh = theme.font_height()
    local boxes = {}
    for i, n in ipairs(nodes) do
        local x, y = pos[i][1], pos[i][2]
        d.fill_rect(x - 2, y - 2, 4, 4, n.stale and line_c or (n.hop == 1 and accent or deep))
        local w = theme.text_width(n.id)
        local lx = (x < CX) and (x - w - 7) or (x + 5)
        local ly = y - fh // 2
        local clash = false
        for _, b in ipairs(boxes) do
            if lx < b[1] + b[3] and lx + w > b[1] and ly < b[2] + b[4] and ly + fh > b[2] then
                clash = true; break
            end
        end
        if not clash and lx >= 0 and lx + w <= SW then
            d.fill_rect(lx - 1, ly, w + 2, fh, ink)
            d.draw_text(lx, ly, n.id, n.stale and line_c or dim)
            boxes[#boxes + 1] = { lx, ly, w, fh }
        end
    end
end

local function draw_you(d, now)
    local ink = dl.c("INK")
    local flash = now < flash_until
    d.fill_rect(CX - 7, CY - 7, 14, 14, flash and dl.c("ACCENT") or dl.c("LINE"))
    d.fill_rect(CX - 5, CY - 5, 10, 10, ink)
    d.fill_rect(CX - 3, CY - 3, 6, 6, dl.c("AMBER"))
end

local function draw_footer(d, dim)
    local t = ez.system.get_time and ez.system.get_time() or nil
    local clock, date
    if t and t.year and t.year >= 2020 then
        local mm = t.min or t.minute or 0
        if ez.storage.get_pref("time_format", "24h") == "12h" then
            local h = t.hour % 12
            if h == 0 then h = 12 end
            clock = string.format("%d:%02d", h, mm)
        else
            clock = string.format("%02d:%02d", t.hour, mm)
        end
        date = string.format("%s %d %s", DOW[day_of_week(t.year, t.month, t.day)] or "",
            t.day, MON[t.month] or "")
    else
        clock, date = "--:--", "CLOCK NOT SET"
    end
    dl.font("clock")
    d.draw_text(10, 186, clock, dl.c("MUTED"))
    dl.font("mono")
    d.draw_text(10, 220, date, dim)

    -- Unread counter (bottom right), message icon and node count to its left.
    local right = SW - 10
    local cw = dl.counter_width(data.unread)
    local ch = theme.M.COUNTER_H
    local cy = 212
    dl.counter(d, right - cw, cy, data.unread)
    local ix = right - cw - 6 - 16
    d.draw_bitmap_1bit(ix, cy + (ch - 16) // 2, 16, 16, icon_bits(), 1, dl.c("ACCENT"))
    -- Own node name, right-aligned on its own line above the counters.
    if data.name ~= "" then
        dl.font("mono")
        local w = theme.text_width(data.name)
        d.draw_text(right - w, cy - theme.font_height() - 4, data.name, dl.c("AMBER"))
    end
    local ns = string.format("%d node%s", data.count, data.count == 1 and "" or "s")
    dl.font("mono")
    d.draw_text(ix - 8 - theme.text_width(ns), cy + (ch - theme.font_height()) // 2, ns, dim)
end

-- Distance from the centre to the screen edge along (dx, dy), capped at
-- SWEEP_LEN, so the beam is not walked pixel by pixel off screen.
local function edge_len(dx, dy)
    local l = SWEEP_LEN
    if dx > 1e-6 then l = math.min(l, (SW - CX) / dx) elseif dx < -1e-6 then l = math.min(l, -CX / dx) end
    if dy > 1e-6 then l = math.min(l, (SH - CY) / dy) elseif dy < -1e-6 then l = math.min(l, -CY / dy) end
    return l
end

local function draw_sweep(d, now)
    if not sweep_start then return end
    local el = now - sweep_start
    if el >= SWEEP_MS then sweep_start = nil; return end
    local a = el / SWEEP_MS * TWO_PI
    local deep = dl.c("ACCENT_DEEP")
    for k = SWEEP_TRAIL, 1, -1 do
        local ang = a - k * SWEEP_STEP
        local dx, dy = math.cos(ang), math.sin(ang)
        local l = edge_len(dx, dy)
        line(d, CX, CY, CX + math.floor(dx * l + 0.5), CY + math.floor(dy * l + 0.5), deep, true)
    end
    local dx, dy = math.cos(a), math.sin(a)
    local l = edge_len(dx, dy)
    line(d, CX, CY, CX + math.floor(dx * l + 0.5), CY + math.floor(dy * l + 0.5), dl.c("ACCENT"), false)
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Start the saver: subscribe to packets, turn the keyboard backlight off.
--- @function start()
function M.start()
    if active then return end
    active = true
    local now = ez.system.millis()
    data, data_at, packet, sweep_start = nil, -DATA_REFRESH_MS, nil, nil
    flash_until = 0
    sweep_next = now + SWEEP_EVERY_MS
    next_due = 0
    sub_id = ez.bus.subscribe("mesh/packet", on_packet)
    ez.keyboard.set_backlight(0)
    -- The input that stops the saver goes through screen.notify_input(),
    -- which relights the keyboard (kb_light_wake) at the user's level.
    local scr = package.loaded["ezui.screen"]
    if scr then scr._kb_lit = false end
end

--- Stop the saver. The keyboard light is relit by screen.notify_input().
--- @function stop()
function M.stop()
    if not active then return end
    active = false
    if sub_id then ez.bus.unsubscribe(sub_id); sub_id = nil end
    packet, data = nil, nil
end

--- Is active.
--- @function is_active()
function M.is_active() return active end

--- Begin the full-screen burn-in sweep now (it also starts by itself
--- every 10 minutes while the saver is up).
--- @function begin_sweep()
function M.begin_sweep()
    sweep_start = ez.system.millis()
    next_due = 0
end

--- True when the saver wants a new frame. screen.update() polls this so
--- the idle saver redraws about once a second instead of at full rate.
--- @function wants_frame(now)
function M.wants_frame(now)
    return active and now >= next_due
end

--- Milliseconds until the saver wants its next frame, or nil while it
--- is not active. screen.update() reports this to the main loop so the
--- loop can sleep until then.
--- @function next_frame_in(now)
--- @param now ez.system.millis() value
--- @return ms until the next frame (0 = due), or nil
function M.next_frame_in(now)
    if not active then return nil end
    local w = next_due - now
    return w > 0 and w or 0
end

--- Draw one full frame (opaque; covers the screen).
--- @function draw(d)
function M.draw(d)
    if not active then return end
    local now = ez.system.millis()
    if not sweep_start and now >= sweep_next then
        sweep_start = now
        sweep_next = now + SWEEP_EVERY_MS
    end
    refresh(now)

    local ink = dl.c("INK")
    local line_c = dl.c("LINE")
    local dim = dl.mix(dl.c("MUTED"), ink, 0.4)
    d.clear_clip_rect()
    d.fill_rect(0, 0, SW, SH, ink)
    draw_rings(d, now, line_c)
    draw_nodes(d, now, dim, line_c)
    draw_packet(d, now)
    draw_you(d, now)
    draw_footer(d, dim)
    draw_sweep(d, now)

    local frame_ms = IDLE_FRAME_MS
    if sweep_start then
        frame_ms = SWEEP_FRAME_MS
    elseif packet or now < flash_until then
        frame_ms = PACKET_FRAME_MS
    end
    next_due = now + frame_ms
end

return M
