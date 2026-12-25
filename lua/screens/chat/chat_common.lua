-- Shared chat bubble node type for channel and DM screens
-- Registers the "chat_bubble" node type with left/right alignment.
-- Bubbles are focusable for keyboard navigation and context menus.
--
-- Share-card mode: when the screen attaches a `share` table to the
-- bubble node, the bubble switches to a wider, card-style layout that
-- previews what tapping it would do (Add contact / Join channel) and
-- shows a state line ("Tap to add" / "Already added" / "Cannot open").
-- The screen owns the parse + decode work because invite tokens need
-- the sender pubkey and a per-screen cache to avoid re-running X25519
-- on every rebuild; chat_common just renders what it's given.

local theme = require("ezui.theme")
local node_mod = require("ezui.node")
local text_mod = require("ezui.text")
local dl = require("ezui.dl")

local chat = {}

-- Constants
local BUBBLE_MAX_PCT = 0.78   -- bubble max width as fraction of container
local SHARE_MAX_PCT  = 0.92   -- share cards take more width than text bubbles
local PAD_X = 6
local PAD_Y = 4
local RADIUS = 2      -- stepped corner cut (dl.box), no antialiasing
local BUBBLE_GAP = 4

-- Measure / draw helpers for share-card bubbles. Kept in their own
-- pair so the regular chat-bubble path stays untouched and easy to
-- read; the dispatcher in measure/draw chooses based on n.share.
local function measure_share(n, max_w)
    local share = n.share
    local msg = n.msg or {}
    local card_max = math.floor(max_w * SHARE_MAX_PCT)
    local inner_w = card_max - PAD_X * 2

    -- Kind label (tiny), main title (small), action hint (tiny). Title
    -- can wrap if the name is unusually long; the others are
    -- single-line. Received cards also get an RSSI footer line in the
    -- tiny font when msg.rssi is set, matching the plain-text bubble.
    dl.font("mono")
    local meta_h = theme.font_height() + 1

    dl.font("title")
    local title_lines = text_mod.wrap(share.title or "", inner_w)
    n._share_title_lines = title_lines
    local title_h = theme.font_height() * #title_lines
    local title_line_h = theme.font_height()

    dl.font("sec")
    local action_h = theme.font_height() + 1
    local rssi_h = 0
    if (not msg.is_self) and msg.rssi then
        dl.font("mono")
        rssi_h = theme.font_height() + 1
    end

    n._card_w = card_max
    n._title_h = title_h
    n._meta_h = meta_h
    n._action_h = action_h
    n._rssi_h = rssi_h
    n._line_h = title_line_h

    local total_h = meta_h + title_h + action_h + rssi_h + PAD_Y * 2 + BUBBLE_GAP
    return max_w, total_h
end

local function draw_share(n, d, x, y, w, h)
    local share = n.share
    local msg = n.msg or {}
    local focused = n._focused

    local card_w = n._card_w or math.floor(w * SHARE_MAX_PCT)
    local title_h = n._title_h or 12
    local meta_h = n._meta_h or 10
    local action_h = n._action_h or 10
    local rssi_h = n._rssi_h or 0
    local card_h = meta_h + title_h + action_h + rssi_h + PAD_Y * 2

    local cx = msg.is_self and (x + w - card_w - 2) or (x + 2)
    local cy = y

    -- Card: S2 fill on a 1 px LINE ring so it stands apart from plain
    -- bubbles; focus is the shared S2 + 2 px accent ring.
    if focused then
        dl.focus_box(d, cx, cy, card_w, card_h, RADIUS)
    else
        dl.ring(d, cx, cy, card_w, card_h, RADIUS, dl.c("LINE"), dl.c("S2"), 1)
    end

    local ty = cy + PAD_Y

    -- Kind label, e.g. "CONTACT CARD" / "CHANNEL INVITE"
    dl.font("mono")
    d.draw_text(cx + PAD_X, ty, dl.ascii(share.kind_label or "SHARE"), dl.c("ACCENT"))
    ty = ty + meta_h

    -- Title (the contact name or channel name)
    dl.font("title")
    for _, line in ipairs(n._share_title_lines or { share.title or "" }) do
        d.draw_text(cx + PAD_X, ty, dl.ascii(line), dl.c("TEXT"))
        ty = ty + n._line_h
    end

    -- Action hint, color-coded: muted for done/disabled states, accent
    -- for the actionable "Tap to ..." paths.
    dl.font("sec")
    local hint_color = share.disabled and dl.c("MUTED") or dl.c("ACCENT")
    d.draw_text(cx + PAD_X, ty, dl.ascii(share.action_hint or "Tap for details"), hint_color)
    ty = ty + action_h

    -- RSSI footer: received cards mirror the plain-text bubble's
    -- meta line so link quality is visible regardless of payload type.
    if rssi_h > 0 and msg.rssi then
        dl.font("mono")
        local rssi_str = string.format("%d dBm", math.floor(msg.rssi))
        d.draw_text(cx + PAD_X, ty, rssi_str, dl.c("MUTED"))
    end
end

if not node_mod.handler("chat_bubble") then
    node_mod.register("chat_bubble", {
        focusable = true,

        measure = function(n, max_w, max_h)
            local msg = n.msg
            if not msg then return max_w, 16 end

            if n.share then
                return measure_share(n, max_w)
            end

            local bubble_max = math.floor(max_w * BUBBLE_MAX_PCT)
            local inner_w = bubble_max - PAD_X * 2

            -- Sender name line (only for received messages)
            dl.font("sec")
            local name_h = 0
            if not msg.is_self then
                name_h = theme.font_height() + 1
            end

            -- Message text wrapped in small font
            dl.font("body")
            local lines = text_mod.wrap(dl.ascii(msg.text or ""), inner_w)
            n._lines = lines
            local line_h = theme.font_height()
            local text_h = line_h * #lines

            -- Compute actual bubble width from longest line
            local max_line_w = 0
            for _, line in ipairs(lines) do
                local lw = theme.text_width(line)
                if lw > max_line_w then max_line_w = lw end
            end

            -- Include sender name width in bubble width calculation
            if not msg.is_self then
                dl.font("sec")
                local name_w = theme.text_width(msg.sender_name or "")
                if msg.count and msg.count > 1 then
                    name_w = name_w + theme.text_width(" (x" .. msg.count .. ")")
                end
                if name_w > max_line_w then max_line_w = name_w end
            end

            -- Meta line (timestamp/rssi/status) in tiny font
            dl.font("mono")
            local meta_h = 0
            if msg.rssi and not msg.is_self then meta_h = theme.font_height() + 1 end
            if msg.is_self then meta_h = 6 end   -- room for the status squares

            -- Reactions footer height. Painted in ark10 under the
            -- meta line when n.reactions is non-empty. One row of pills
            -- is always enough on a 320-wide screen given the cap at
            -- 8 distinct emoji in the palette.
            local reactions_h = 0
            if n.reactions and #n.reactions > 0 then
                dl.font("sec")
                reactions_h = theme.font_height() + 3
            end

            local bubble_w = math.min(max_line_w + PAD_X * 2, bubble_max)
            -- Also widen the bubble to fit the reactions footer if its
            -- pills are wider than the text. Keeps a long reaction row
            -- on one line.
            if n.reactions and #n.reactions > 0 then
                local need = PAD_X * 2
                for _, r in ipairs(n.reactions) do
                    local label = r.emoji
                    if r.count > 1 then label = label .. " " .. r.count end
                    need = need + theme.text_width(label) + 6  -- pad + gap
                end
                if need > bubble_w and need <= bubble_max then bubble_w = need end
            end
            n._bubble_w = bubble_w
            n._text_h = text_h
            n._name_h = name_h
            n._meta_h = meta_h
            n._line_h = line_h
            n._reactions_h = reactions_h

            local total_h = name_h + text_h + meta_h + reactions_h
                + PAD_Y * 2 + BUBBLE_GAP
            return max_w, total_h
        end,

        draw = function(n, d, x, y, w, h)
            local msg = n.msg
            if not msg then return end

            if n.share then
                return draw_share(n, d, x, y, w, h)
            end

            local focused = n._focused
            local bubble_w = n._bubble_w or 100
            local name_h = n._name_h or 0
            local text_h = n._text_h or 12
            local meta_h = n._meta_h or 10
            local line_h = n._line_h or 12
            local reactions_h = n._reactions_h or 0
            local lines = n._lines or { msg.text or "" }

            local bubble_h = name_h + text_h + meta_h + reactions_h + PAD_Y * 2
            local bx, by

            if msg.is_self then
                bx = x + w - bubble_w - 2
            else
                bx = x + 2
            end
            by = y

            -- Bubble: received on S1, sent on S2, stepped corners. Focus
            -- is the shared S2 fill + 2 px accent ring.
            if focused then
                dl.focus_box(d, bx, by, bubble_w, bubble_h, RADIUS)
            else
                dl.surface(d, bx, by, bubble_w, bubble_h, RADIUS,
                    msg.is_self and dl.c("S2") or dl.c("S1"))
            end

            local cy = by + PAD_Y

            -- Sender name (received only)
            if not msg.is_self then
                dl.font("sec")
                local name_text = dl.ascii(msg.sender_name or "?")
                if msg.count and msg.count > 1 then
                    name_text = name_text .. " (x" .. msg.count .. ")"
                end
                d.draw_text(bx + PAD_X, cy, name_text, dl.c("ACCENT"))
                cy = cy + name_h
            end

            -- Message text lines
            dl.font("body")
            for _, line in ipairs(lines) do
                d.draw_text(bx + PAD_X, cy, line, dl.c("TEXT"))
                cy = cy + line_h
            end

            -- Meta line: RSSI for received, empty for sent (status shown via dot)
            dl.font("mono")
            if not msg.is_self then
                if msg.rssi then
                    local rssi_str = string.format("%d dBm", math.floor(msg.rssi))
                    d.draw_text(bx + PAD_X, cy + 1, rssi_str, dl.c("MUTED"))
                end
            end

            -- Reactions footer: a row of `emoji count` pills, painted in
            -- the accent colour. The bubble's bg has already been filled,
            -- so no extra background fill is needed -- the pills just
            -- read as a faint annotation row.
            if n.reactions and #n.reactions > 0 then
                local fx = bx + PAD_X
                local fy = cy + meta_h + 1
                dl.font("sec")
                local ink = dl.c("ACCENT")
                local muted = dl.c("MUTED")
                for _, r in ipairs(n.reactions) do
                    d.draw_text(fx, fy, r.emoji, ink)
                    local w = theme.text_width(r.emoji)
                    if r.count > 1 then
                        local cnt = " " .. r.count
                        d.draw_text(fx + w, fy, cnt, muted)
                        w = w + theme.text_width(cnt)
                    end
                    fx = fx + w + 6
                end
            end

            -- Delivery status: 4 px squares at the bottom-right of sent
            -- bubbles (no circles: nothing is antialiased). One square
            -- for sent / pending / delivered / failed, two for read.
            if msg.is_self then
                local status = msg.status or "sent"
                local col
                if status == "pending" then
                    -- Blinking amber while waiting for the ACK.
                    local pulse = math.floor(ez.system.millis() / 300) % 2
                    col = pulse == 0 and dl.c("AMBER") or dl.c("LINE")
                    n._animating = true
                elseif status == "delivered" or status == "read" then
                    col = dl.c("ACCENT")
                elseif status == "unconfirmed" then
                    col = dl.c("AMBER")
                elseif status == "failed" then
                    col = dl.c("RED")
                else
                    col = dl.c("MUTED")
                end
                local sx = bx + bubble_w - PAD_X - 4
                local sy = by + bubble_h - PAD_Y - 4
                d.fill_rect(sx, sy, 4, 4, col)
                if status == "read" then
                    d.fill_rect(sx - 6, sy, 4, 4, col)
                end
            end
        end,

        on_activate = function(n, key)
            if n.on_press then n.on_press() end
            return "handled"
        end,

        on_key = function(n, key)
            -- Let UP/DOWN pass through to focus system for navigation
            return nil
        end,
    })
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Seconds since a message timestamp. DM and channel records carry either
-- a Unix epoch (once the clock is set) or millis() since boot; anything
-- else (a millis value from before a reboot) has no usable age.
function chat.age_seconds(ts)
    if not ts or ts <= 0 then return nil end
    if ts > 1000000000 then
        local now = os.time()
        if now and now > 1000000000 and now >= ts then return now - ts end
        return nil
    end
    local now_ms = ez.system.millis()
    if ts <= now_ms then return (now_ms - ts) // 1000 end
    return nil
end

-- Compact age the board uses: 33s, 22m, 1h, 3h, 1d.
function chat.age_label(ts)
    local s = chat.age_seconds(ts)
    if not s then return nil end
    if s < 60 then return s .. "s" end
    if s < 3600 then return (s // 60) .. "m" end
    if s < 86400 then return (s // 3600) .. "h" end
    return (s // 86400) .. "d"
end

local function play(name)
    local ok, sounds = pcall(require, "services.ui_sounds")
    if ok and sounds and sounds.play then sounds.play(name) end
end

-- ---------------------------------------------------------------------------
-- "msg_row": the two-line row of the Messages board, shared by Messages
-- and Contacts. Fields: node_id (3-char tile) or icon, title, preview,
-- age, unread, quiet (grey counter), trailing (mono value instead of the
-- age), disabled, on_press. 34 px tall (46 in Large text), focus = S2 + accent ring.
-- ---------------------------------------------------------------------------

if not node_mod.handler("msg_row") then
    node_mod.register("msg_row", {
        focusable = true,
        measure = function(n, max_w, max_h)
            return max_w, theme.M.ROW2_H
        end,
        draw = function(n, d, x, y, w, h)
            local focused = n._focused and not n.disabled
            if focused then dl.focus_box(d, x, y, w, h, 2) end

            local lx = x + 8
            local tile_h = theme.M.TILE + 2
            if n.node_id then
                lx = lx + dl.node_tile(d, lx, y + (h - tile_h) // 2, n.node_id) + 8
            else
                dl.icon_tile(d, n.icon or "hash", lx, y + (h - theme.M.TILE) // 2, false)
                lx = lx + theme.M.TILE + 8
            end

            -- Right column: age on top, counter below.
            dl.font("mono")
            local mfh = theme.font_height()
            local rx = x + w - 8
            local right_w = 0
            local cnt_w = (n.unread and n.unread > 0) and dl.counter_width(n.unread) or 0
            local age = n.age or n.trailing
            dl.font("mono")
            local age_w = age and theme.text_width(age) or 0
            right_w = math.max(cnt_w, age_w)
            local col_h = (age and mfh or 0) + ((cnt_w > 0) and (theme.M.COUNTER_H + 3) or 0)
            local cy = y + (h - col_h) // 2
            if age then
                d.draw_text(rx - age_w, cy, age, dl.c("MUTED"))
                cy = cy + mfh + 3
            end
            if cnt_w > 0 then
                dl.counter(d, rx - cnt_w, cy, n.unread,
                    { quiet = n.quiet, fill = focused and dl.c("INK") or nil })
            end

            -- Name and preview.
            local avail = rx - right_w - 8 - lx
            dl.font("body")
            local fh = theme.font_height()
            dl.font("sec")
            local sfh = theme.font_height()
            local ty = y + (h - fh - sfh - 2) // 2
            dl.font("body")
            local title = dl.ascii(n.title)
            if theme.text_width(title) > avail then
                title = text_mod.truncate(title, avail)
            end
            d.draw_text(lx, ty, title, n.disabled and dl.c("MUTED") or dl.c("TEXT"))
            if n.preview then
                dl.font("sec")
                local p = dl.ascii(n.preview)
                if theme.text_width(p) > avail then p = text_mod.truncate(p, avail) end
                d.draw_text(lx, ty + fh + 2, p, dl.c("MUTED"))
            end
        end,
        on_activate = function(n)
            if n.disabled then play("disabled"); return "handled" end
            play("tap")
            if n.on_press then n.on_press() end
            return "handled"
        end,
    })
end


-- Empty state with a fixed height. ui.empty_state measures to the height
-- it is offered, which inside a scroll (measured at 10000 px) would push
-- everything after it off-screen; this wrapper pins it to `h` px.
if not node_mod.handler("chat_empty") then
    node_mod.register("chat_empty", {
        measure = function(n, max_w, max_h)
            return max_w, n.h or 120
        end,
        draw = function(n, d, x, y, w, h)
            node_mod.handler("empty_state").draw(n, d, x, y, w, h)
        end,
    })
end

function chat.empty(props)
    props.type = "chat_empty"
    return props
end

-- Screen titles come from def.title and are drawn in Ark: keep them to
-- printable ASCII (peer-chosen names may contain anything).
function chat.ascii_title(s)
    return dl.ascii(s or "")
end

return chat
