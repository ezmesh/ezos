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
local chat_time = require("util.chat_time")
local mentions = require("util.mentions")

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
    -- single-line. Signal values live in the context menu (issue #493).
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
end

-- Emoji scale for a message body: 3 for a lone emoji, 2 for two or
-- three, else 1. Older firmware without the binding always gets 1.
-- Suffix after the sender name: "(xN)" for relay copies of one packet,
-- "sent Nx" for re-sends folded by services.channels (see fold_resend
-- there). ASCII only.
local function name_suffix(msg)
    local out = ""
    if msg.count and msg.count > 1 then out = out .. " (x" .. msg.count .. ")" end
    if msg.sent and msg.sent > 1 then out = out .. " sent " .. msg.sent .. "x" end
    return out
end

local function emoji_scale(text)
    local f = ez.display.emoji_only
    local count = f and f(text) or 0
    if count == 1 then return 3 end
    if count == 2 or count == 3 then return 2 end
    return 1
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

            -- Sender name line. Screens set n.show_sender: never in a DM
            -- (the top bar names the peer), only on the first bubble of a
            -- run in a channel (issue #495).
            -- A folded re-send always shows the line, it carries the
            -- "sent Nx" badge.
            local show_sender = (not msg.is_self)
                and (n.show_sender ~= false or (msg.sent or 1) > 1)
            n._show_sender = show_sender
            dl.font("sec")
            local name_h = 0
            if show_sender then
                name_h = theme.font_height() + 1
            end

            -- Message text wrapped in small font. `@[Name]` mentions are
            -- shown as `@Name`; n._spans holds their byte ranges in the
            -- display string and n._starts each wrapped line's offset in
            -- it, so draw() can colour the mention segments. Space runs
            -- are collapsed first because text.wrap rejoins words with a
            -- single space, which keeps the offsets exact. A message of
            -- one to three emoji and nothing else is drawn big: 3x for
            -- one, 2x for two or three (ez.display.set_emoji_scale).
            dl.font("body")
            local shown, spans = mentions.display(
                (dl.ascii(msg.text or ""):gsub(" +", " ")))
            local scale = emoji_scale(shown)
            n._emoji_scale = scale
            ez.display.set_emoji_scale(scale)
            local lines = text_mod.wrap(shown, inner_w)
            n._lines = lines
            n._spans = spans
            if #spans > 0 then
                local starts, cursor = {}, 1
                for li, line in ipairs(lines) do
                    local at = line ~= "" and shown:find(line, cursor, true) or nil
                    starts[li] = at
                    if at then cursor = at + #line end
                end
                n._starts = starts
                local my = ez.mesh and ez.mesh.get_node_name and ez.mesh.get_node_name()
                n._my = mentions.norm(my and dl.ascii(my))
            else
                n._starts = nil
            end
            local line_h = theme.font_height()
            if scale > 1 then line_h = math.max(line_h, ez.display.get_emoji_size()) end
            local text_h = line_h * #lines

            -- Compute actual bubble width from longest line
            local max_line_w = 0
            for _, line in ipairs(lines) do
                local lw = theme.text_width(line)
                if lw > max_line_w then max_line_w = lw end
            end
            ez.display.set_emoji_scale(1)

            -- Include sender name width in bubble width calculation
            if show_sender then
                dl.font("sec")
                local name_w = theme.text_width((msg.sender_name or "") .. name_suffix(msg))
                if name_w > max_line_w then max_line_w = name_w end
            end

            -- Meta line: the delivery-state word on own DM bubbles
            -- (n.show_status). Times are grouped in chat_time dividers
            -- and signal values sit in the context menu, so received
            -- bubbles have no meta line.
            dl.font("mono")
            local meta_h = 0
            if msg.is_self and n.show_status then
                meta_h = theme.font_height() + 1
                local word = chat_time.status(msg.status)
                local sw = theme.text_width(word)
                if sw > max_line_w then max_line_w = sw end
            end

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

            -- Sender name (received, first of a run)
            if n._show_sender then
                dl.font("sec")
                local name_text = dl.ascii(msg.sender_name or "?") .. name_suffix(msg)
                d.draw_text(bx + PAD_X, cy, name_text, dl.c("ACCENT"))
                cy = cy + name_h
            end

            -- Message text lines. Mentions are drawn in the accent; a
            -- mention of the user's own node name gets an accent fill
            -- with ACCENT_INK text so it stands out more.
            dl.font("body")
            ez.display.set_emoji_scale(n._emoji_scale or 1)
            local starts = n._starts
            for li, line in ipairs(lines) do
                local at = starts and starts[li]
                if at then
                    local tx = bx + PAD_X
                    for _, seg in ipairs(mentions.segments(line, at, n._spans)) do
                        local sw = theme.text_width(seg.text)
                        local ink = dl.c("TEXT")
                        if seg.name then
                            if n._my and seg.name:lower() == n._my then
                                d.fill_rect(tx - 1, cy, sw + 2, line_h, dl.c("ACCENT"))
                                ink = dl.c("ACCENT_INK")
                            else
                                ink = dl.c("ACCENT")
                            end
                        end
                        d.draw_text(tx, cy, seg.text, ink)
                        tx = tx + sw
                    end
                else
                    d.draw_text(bx + PAD_X, cy, line, dl.c("TEXT"))
                end
                cy = cy + line_h
            end
            ez.display.set_emoji_scale(1)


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

            -- Delivery state, right-aligned on the meta line under the
            -- text: a word plus its colour, so "not delivered" reads
            -- without relying on RED alone (issue #495).
            if msg.is_self and n.show_status then
                local word, tok = chat_time.status(msg.status)
                dl.font("mono")
                local sw = theme.text_width(word)
                d.draw_text(bx + bubble_w - PAD_X - sw, cy + 1, word, dl.c(tok))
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
-- "chat_time": centred time label between message groups (issue #492),
-- e.g. "--- 14:05 ---" in mono MUTED with LINE rules either side.
-- ---------------------------------------------------------------------------

if not node_mod.handler("chat_time") then
    node_mod.register("chat_time", {
        measure = function(n, max_w, max_h)
            dl.font("mono")
            return max_w, theme.font_height() + 6
        end,
        draw = function(n, d, x, y, w, h)
            dl.font("mono")
            local label = dl.ascii(n.label or "")
            local tw = theme.text_width(label)
            local tx = x + (w - tw) // 2
            local ty = y + (h - theme.font_height()) // 2
            local ly = y + h // 2
            local line = dl.c("LINE")
            if tx - 6 > x + 8 then
                d.fill_rect(x + 8, ly, tx - 6 - (x + 8), 1, line)
                d.fill_rect(tx + tw + 6, ly, x + w - 8 - (tx + tw + 6), 1, line)
            end
            d.draw_text(tx, ty, label, dl.c("MUTED"))
        end,
    })
end

-- ---------------------------------------------------------------------------
-- "chat_hints": the conversation hint bar (issue #491). Reads the focus
-- state at draw time, so it follows the user between the compose box and
-- the bubbles without a rebuild.
-- ---------------------------------------------------------------------------

local HINTS_EDIT   = { { "enter", "send" }, { "ud", "messages" }, { "Alt+M", "actions" } }
local HINTS_BUBBLE = { { "enter", "menu" }, { "ud", "move" }, { "back", "back" } }
local HINTS_IDLE   = { { "enter", "edit" }, { "Alt+M", "actions" }, { "back", "back" } }

if not node_mod.handler("chat_hints") then
    node_mod.register("chat_hints", {
        measure = function(n, max_w, max_h)
            return max_w, theme.M.HINT_H
        end,
        draw = function(n, d, x, y, w, h)
            local focus = require("ezui.focus")
            local cur = focus.current and focus.current()
            local hints
            if focus.editing then
                hints = HINTS_EDIT
            elseif cur and cur.type == "chat_bubble" then
                hints = HINTS_BUBBLE
            else
                hints = HINTS_IDLE
            end
            dl.draw_hint_bar(d, x, y, w, h, hints)
        end,
    })
end

-- Alt+M menu entry that opens the emoji picker and appends the chosen
-- emoji to the screen's compose draft (state.input). Shared by the DM and
-- channel screens.
function chat.emoji_menu_item(inst)
    return {
        title = "Insert emoji...",
        subtitle = "Pick an emoji for your message",
        on_press = function()
            local screen_mod = require("ezui.screen")
            local Picker = require("screens.chat.emoji_picker")
            screen_mod.push(screen_mod.create(Picker, Picker.initial_state({
                on_pick = function(e)
                    -- Insert at the compose box's cursor and move the
                    -- cursor past the emoji. The rebuild copies _cursor
                    -- from the old text_input node, so set it there.
                    local function find(n)
                        if type(n) ~= "table" then return nil end
                        if n.type == "text_input" then return n end
                        for _, c in ipairs(n.children or {}) do
                            local f = find(c)
                            if f then return f end
                        end
                        return find(n.child)
                    end
                    local field = find(inst._tree)
                    local val = inst._state.input or ""
                    local cur = field and field._cursor or #val
                    if cur > #val then cur = #val end
                    if field then field._cursor = cur + #e end
                    inst:set_state({ input = val:sub(1, cur) .. e .. val:sub(cur + 1) })
                end,
            })))
        end,
    }
end

function chat.hints()
    return { type = "chat_hints" }
end

-- Bubble and divider nodes for a message list. `bubble_for(msg, i)`
-- returns the screen's chat_bubble node; this inserts chat_time
-- dividers and, when `opts.channel` is set, shows the sender name only on
-- the first bubble of a run from the same sender. In DMs the sender is
-- never shown and own bubbles carry the delivery-state word.
function chat.message_nodes(msgs, bubble_for, opts)
    opts = opts or {}
    local now = os.time()
    local labels = chat_time.dividers(msgs, now, ez.system.millis())
    local out = {}
    local prev_sender
    for i, msg in ipairs(msgs) do
        if labels[i] then
            out[#out + 1] = { type = "chat_time", label = labels[i] }
            prev_sender = nil
        end
        local node = bubble_for(msg, i)
        node.msg_index = node.msg_index or i
        if opts.channel then
            local who = msg.is_self and "\0self" or (msg.sender_name or "?")
            node.show_sender = who ~= prev_sender
            prev_sender = who
        else
            node.show_sender = false
            node.show_status = true
        end
        out[#out + 1] = node
    end
    return out
end

-- Detail rows for the bubble context menu: time and, for received
-- messages, signal / SNR / hops. Returns a list of { title, subtitle }.
function chat.detail_rows(msg)
    local rows = {}
    local now = os.time()
    local e = chat_time.epoch(msg, now, ez.system.millis())
    local when = e and chat_time.label(e, now)
    -- Received times come from the sender's clock, not ours.
    rows[#rows + 1] = { title = "Time: " .. (when or "unknown"),
        subtitle = (not when) and "Clock not set, or no time on this message" or nil }
    if not msg.is_self then
        local parts = { "Signal " .. chat_time.rssi_label(msg.rssi),
            "SNR " .. chat_time.snr_label(msg.snr) }
        if msg.hops then parts[#parts + 1] = msg.hops .. " hops" end
        rows[#rows + 1] = { title = table.concat(parts, " | ") }
    end
    return rows
end

-- ---------------------------------------------------------------------------
-- Mentions in the bubble context menu
-- ---------------------------------------------------------------------------

--- Add the mention actions for `msg` to a bubble context menu.
--- ctx fields:
---   inst       the conversation screen instance (receives _jump_index)
---   msgs       the message list the bubbles were built from
---   index      position of `msg` in msgs
---   sender_of  function(m) -> display name of m's sender
---   dm_key     pub key of the open DM (no "Open DM" for that peer)
--- For each distinct `@[Name]`: "Go to last message from Name" (the
--- most recent earlier message by that sender in this conversation, via
--- chat.apply_jump on return) and "Open DM with Name" when the name
--- belongs to exactly one saved contact. Actions never fire from the
--- bubble itself; they are menu items, per the chat bubble rule.
--- @function mention_actions(actions, msg, ctx)
function chat.mention_actions(actions, msg, ctx)
    local names = mentions.names(msg and msg.text)
    if #names == 0 then return end
    local ui = require("ezui")
    local screen_mod = require("ezui.screen")
    local my = mentions.norm(ez.mesh.get_node_name and ez.mesh.get_node_name())
    local contacts = require("services.contacts").get_all() or {}
    for _, name in ipairs(names) do
        local label = dl.ascii(name)
        local idx = mentions.find_previous(ctx.msgs, ctx.index, name, ctx.sender_of)
        if idx then
            actions[#actions + 1] = ui.list_item({
                title = "Go to last message from " .. label,
                subtitle = "Earlier in this conversation",
                on_press = function()
                    ctx.inst._jump_index = idx
                    screen_mod.pop()
                end,
            })
        else
            actions[#actions + 1] = ui.list_item({
                title = "No earlier message from " .. label,
                disabled = true,
            })
        end
        local want, key, hits = mentions.norm(name), nil, 0
        if want ~= my then
            for _, c in ipairs(contacts) do
                if c.pub_key_hex and mentions.norm(c.name) == want then
                    if c.pub_key_hex ~= key then hits = hits + 1 end
                    key = c.pub_key_hex
                end
            end
        end
        if hits == 1 and key ~= ctx.dm_key then
            actions[#actions + 1] = ui.list_item({
                title = "Open DM with " .. label,
                subtitle = "Private conversation",
                on_press = function()
                    screen_mod.pop()
                    local DMConv = require("screens.chat.dm_conversation")
                    screen_mod.push(screen_mod.create(DMConv, { contact_key = key }))
                end,
            })
        end
    end
end

--- Finish a "Go to last message" jump on a conversation screen. Call
--- from on_enter after the first rebuild; when inst._jump_index is set,
--- focuses that bubble, scrolls it into view and returns true (the
--- caller then skips its usual "focus the compose box and stick to the
--- bottom" step). Returns false when there is no pending jump.
--- @function apply_jump(inst)
function chat.apply_jump(inst)
    local idx = inst._jump_index
    inst._jump_index = nil
    if not idx or not inst._tree then return false end
    local focus_mod = require("ezui.focus")
    local scroll = focus_mod._find_scroll(inst._tree)
    local content = scroll and scroll.children and scroll.children[1]
    if not content or not content.children then return false end
    local y = 0
    for _, c in ipairs(content.children) do
        if c.type == "chat_bubble" and c.msg_index == idx then
            -- Leave a few pixels above so the previous divider shows.
            scroll.scroll_offset = math.max(0, y - 4)
            focus_mod.editing = false
            focus_mod.set(c)
            require("ezui.screen").invalidate()
            return true
        end
        y = y + (c._h or 0)
    end
    return false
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

--- Short reach tag for a stored flood scope: the region used on air
--- ("nl") or "everywhere" when the flood goes out unscoped.
function chat.reach_tag(scope_value)
    local rp_ok, rp = pcall(function() return require("services.radio_params").get() end)
    local dr = rp_ok and rp and rp.region or ""
    return require("util.flood_scope").effective(scope_value, dr) or "everywhere"
end

return chat
