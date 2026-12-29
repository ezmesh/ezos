-- Reaction sheet for chat bubbles. Shows the 8 emoji in
-- services.reactions.EMOJI_PALETTE as one row of chips in a bottom
-- sheet over the conversation. LEFT/RIGHT (or the trackball) move the
-- focus, Enter or a tap sends reactions.send(target_pub, target_msg_hash,
-- idx) and closes the sheet. The pop happens
-- BEFORE the send so the user lands back on the chat (the optimistic
-- local record updates synchronously, so the bubble shows the new
-- reaction on rebuild).

local ui         = require("ezui")
local node_mod   = require("ezui.node")
local theme      = require("ezui.theme")
local dl         = require("ezui.dl")
local screen_mod = require("ezui.screen")
local sheet      = require("screens.dialog.sheet")
local reactions  = require("services.reactions")

local Picker = { title = "React", fullscreen = true, back_hint = false, no_restore = true }

local CHIP_H = 32
local CHIP_GAP = 2

function Picker.initial_state(target_pub_hex, target_msg_hash, preview_text)
    return {
        target_pub  = target_pub_hex,
        target_hash = target_msg_hash,
        preview     = preview_text or "",
    }
end

local function send(state, idx)
    screen_mod.pop()
    reactions.send(state.target_pub, state.target_hash, idx)
end

-- One chip per emoji. Chips are focusable, so the focus chain, the
-- touch bridge (tap = activate) and the strong-focus pref all apply.
-- LEFT/RIGHT step through the row like UP/DOWN.
if not node_mod.handler("reaction_chip") then
    node_mod.register("reaction_chip", {
        focusable = true,
        measure = function(n, max_w, max_h)
            return n.chip_w or 34, CHIP_H
        end,
        draw = function(n, d, x, y, w, h)
            if n._focused then
                dl.focus_box(d, x, y, w, h, 2)
            else
                dl.box(d, x, y, w, h, 2, dl.c("S2"))
            end
            dl.font("body")
            local eh = ez.display.get_emoji_size and ez.display.get_emoji_size() or 12
            local ew = theme.text_width(n.emoji)
            d.draw_text(x + math.floor((w - ew) / 2), y + math.floor((h - eh) / 2),
                n.emoji, dl.c("TEXT"))
        end,
        on_key = function(n, key)
            local focus = require("ezui.focus")
            if key.special == "LEFT" then focus.prev(); return "handled" end
            if key.special == "RIGHT" then focus.next(); return "handled" end
            return nil
        end,
        on_activate = function(n, key)
            if n.on_press then n.on_press() end
            return "handled"
        end,
    })
end

function Picker:build(state)
    local items = {}
    if state.preview and state.preview ~= "" then
        -- preview is peer-originated DM text; keep printable ASCII and
        -- drawable emoji, and cut on a character boundary.
        local charset = require("util.charset")
        local snippet = charset.display(state.preview)
        if #snippet > 40 then
            snippet = snippet:sub(1, charset.prev_boundary(snippet, 37)) .. "..."
        end
        items[#items + 1] = ui.text_widget("Re: " .. snippet, {
            color = "TEXT_MUTED", font = "ark10", wrap = true,
        })
    end
    local count = #reactions.EMOJI_PALETTE
    -- Sheet content width: screen minus sheet margins and padding.
    local inner = theme.SCREEN_W - 36
    local chip_w = math.floor((inner - CHIP_GAP * (count - 1)) / count)
    local chips = {}
    for idx = 1, count do
        chips[idx] = {
            type = "reaction_chip", emoji = reactions.EMOJI_PALETTE[idx], chip_w = chip_w,
            on_press = function() send(state, idx) end,
        }
    end
    items[#items + 1] = ui.hbox({ gap = CHIP_GAP }, chips)
    return sheet.wrap(ui.vbox({ gap = 6 }, items),
        { { "lr", "choose" }, { "enter", "send" }, { "back", "close" } })
end

function Picker:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return Picker
