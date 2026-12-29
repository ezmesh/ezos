-- Time and signal formatting for the DM and channel conversation screens.
-- Pure: every function takes the current time as arguments, so the host
-- test (tools/tests/chat_time.lua) can drive it without a device.
--
-- Message records carry one of three time sources:
--   * Unix seconds in `timestamp` (received DMs and channel messages:
--     the sender's wire clock; own channel posts: our wire clock).
--   * millis() since boot in `timestamp` (own DMs), with the wire value
--     in `wire_ts`.
--   * A counter (pref mesh_time = "counter") or a peer with an unset
--     clock: small numbers that are not a date.
-- Only values that look like a real date are shown; everything else is
-- treated as "time unknown" rather than printed as 1970.

local M = {}

-- 2020-01-01 UTC. Below this, a clock (ours or the peer's) is unset.
M.CLOCK_MIN = 1577836800
-- A new time divider starts when two messages are further apart than this.
M.GAP_S = 10 * 60
-- Peer clocks a little ahead of ours are normal; a day ahead is not.
local FUTURE_SLACK = 24 * 3600

local DAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun",
                 "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function clock_ok(now) return now and now >= M.CLOCK_MIN end

-- Unix seconds for a message record, or nil when it has no usable time.
-- `now` is the wall clock (os.time()), `now_ms` is millis() since boot.
--- Unix seconds for a message record, or nil when it has no usable time.
--- @function epoch(msg, now, now_ms)
function M.epoch(msg, now, now_ms)
    if not clock_ok(now) or type(msg) ~= "table" then return nil end
    local ts = tonumber(msg.timestamp)
    local w = tonumber(msg.wire_ts)
    local e
    if w and w >= M.CLOCK_MIN then
        -- Own DM with the wire stamp we sent: our clock at send time.
        -- Preferred over the millis() stamp, which cannot tell this boot
        -- from an earlier one.
        e = w
    elseif ts and ts >= M.CLOCK_MIN then
        e = ts
    elseif ts and ts > 0 and ts < 1000000000 and msg.is_self and now_ms
        and ts <= now_ms then
        -- Own DM: millis() stamp from this boot. A value above now_ms is
        -- from an earlier boot and has no age.
        e = now - (now_ms - ts) // 1000
    end
    if not e or e > now + FUTURE_SLACK then return nil end
    return math.floor(e)
end

-- os.date("*t") wrapper: local time when the firmware honours tz_posix.
local function parts(t, date_fn)
    local ok, r = pcall(date_fn or os.date, "*t", t)
    if ok and type(r) == "table" then return r end
    return nil
end

local function same_day(a, b)
    return a.year == b.year and a.month == b.month and a.day == b.day
end

-- Compact label: "14:05" today, "Wed 14:05" within the last week,
-- "24 Dec 14:05" before that. nil when either time is unusable.
--- Compact time label for a divider, or nil when either time is unusable.
--- @function label(e, now, date_fn)
function M.label(e, now, date_fn)
    if not e or not clock_ok(now) then return nil end
    local t, n = parts(e, date_fn), parts(now, date_fn)
    if not t or not n then return nil end
    local hm = string.format("%02d:%02d", t.hour, t.min)
    if same_day(t, n) then return hm end
    if e <= now and now - e < 6 * 86400 and t.wday then
        return DAYS[t.wday] .. " " .. hm
    end
    return string.format("%d %s %s", t.day, MONTHS[t.month] or "?", hm)
end

-- Divider labels for a message list: returns { [index] = label } for each
-- message that starts a new time group (the first dated message, a gap
-- over GAP_S, or a new calendar day). Undated messages never start a
-- group and don't reset the gap.
--- Indexes of the messages that start a new time group.
--- @function dividers(msgs, now, now_ms, date_fn)
function M.dividers(msgs, now, now_ms, date_fn)
    local out = {}
    local prev, prev_parts
    for i, m in ipairs(msgs or {}) do
        local e = M.epoch(m, now, now_ms)
        if e then
            local p = parts(e, date_fn)
            local new_day = prev_parts and p and not same_day(p, prev_parts)
            if not prev or math.abs(e - prev) > M.GAP_S or new_day then
                out[i] = M.label(e, now, date_fn)
            end
            prev, prev_parts = e, p
        end
    end
    return out
end

-- Signal strength for display. 0 dBm and nil mean "not measured"
-- (restored nodes, mailbox and LAN-bridged packets), shown as "--".
--- Signal strength text; "--" when not measured.
--- @function rssi_label(v)
function M.rssi_label(v)
    v = tonumber(v)
    if not v or v == 0 then return "--" end
    return string.format("%d dBm", math.floor(v))
end

--- SNR text; "--" when not measured.
--- @function snr_label(v)
function M.snr_label(v)
    v = tonumber(v)
    if not v then return "--" end
    return string.format("%.1f dB", v)
end

-- Short delivery-state word for own DM bubbles plus the theme token it
-- is drawn in. Text, not only colour, so a failed send is readable.
local STATUS = {
    pending     = { "sending", "AMBER" },
    sent        = { "sent", "MUTED" },
    delivered   = { "delivered", "ACCENT" },
    read        = { "read", "ACCENT" },
    unconfirmed = { "no ack", "AMBER" },
    failed      = { "not delivered", "RED" },
}

--- Delivery state word and theme colour name for an own DM.
--- @function status(s)
function M.status(s)
    local r = STATUS[s or "sent"] or STATUS.sent
    return r[1], r[2]
end

-- Rows for the chat "Show copies" list: one per recorded transmission of
-- a folded re-send (msg.copies, see services.channels FOLD_WINDOW), first
-- one first. Time is the sender's stamp of that copy, our receive time
-- when it has none. `now` is os.time().
--- Rows ({ title, subtitle }) describing each copy of a folded re-send.
--- @function copy_rows(msg, now, date_fn)
function M.copy_rows(msg, now, date_fn)
    local rows = {}
    local copies = msg.copies or {}
    for i, c in ipairs(copies) do
        local e = M.epoch({ timestamp = c.ts }, now) or M.epoch({ timestamp = c.rx }, now)
        local parts = { "Signal " .. M.rssi_label(c.rssi), "SNR " .. M.snr_label(c.snr) }
        if c.hops then parts[#parts + 1] = c.hops .. " hops" end
        rows[#rows + 1] = { title = "#" .. i .. "  " .. ((e and M.label(e, now, date_fn)) or "time unknown"),
            subtitle = table.concat(parts, " | ") }
    end
    local shown = #copies
    if (msg.sent or 0) > shown and shown > 0 then
        rows[#rows + 1] = { title = (msg.sent - shown) .. " older copies not kept" }
    end
    return rows
end

return M
