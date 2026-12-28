-- Sheet chrome shared by the dialog screens (confirm, prompt, menu).
--
-- A dialog is pushed as a full screen, but it is drawn as a sheet over
-- the screen that pushed it: the caller's last node tree and top bar are
-- redrawn, dimmed with a translucent black backdrop (dl.dim), and the dialog
-- content sits in a stepped-corner S1 panel anchored above the key-hint
-- bar, casting a soft shadow upward. Dialog screens set `fullscreen = true`
-- so the sheet owns the whole 320x240 area.
--
-- Usage from a screen's build():
--
--     return sheet.wrap(content_node, hints)
--
-- `content_node` is a normal ezui node (vbox of text, buttons, ...);
-- focusable children inside it still join the focus chain because the
-- sheet exposes it as its only child. `hints` is a hint-bar list such as
-- { { "enter", "select" }, { "back", "cancel" } }.

local theme = require("ezui.theme")
local node  = require("ezui.node")
local dl    = require("ezui.dl")

local sheet = {}

local MARGIN = 8   -- gap between sheet and screen edges
local PAD    = 10  -- inner padding of the sheet

-- Redraw the screen under the dialog (the caller) and dim it.
local function draw_backdrop(d, w, h)
    local screen = require("ezui.screen")
    local stack = screen.stack or {}
    local under = stack[#stack - 1]
    d.fill_rect(0, 0, w, h, dl.c("INK"))
    if under and under._tree then
        local ax, ay, aw, ah = screen.content_area(under)
        -- Mark the backdrop as drawn for `under`, so its top bar does not
        -- register a back target for the sheet (screen.note_tree_back).
        local prev_inst = screen._drawing_inst
        screen._drawing_inst = under
        -- Dark-wallpaper screens (Desktop) keep the dark palette, as
        -- they do in screen.render, so the backdrop matches what was shown.
        if under._def and under._def.dark_surface then
            theme.with_palette("dark", node.draw, under._tree, d, ax, ay, aw, ah)
        else
            node.draw(under._tree, d, ax, ay, aw, ah)
        end
        if not (under._def and under._def.fullscreen) then
            screen._draw_status_bar(d, under.title, false, nil)
        end
        screen._drawing_inst = prev_inst
        d.clear_clip_rect()
    end
    -- The dimmed screen's hint bar is not live; drop its tap targets.
    dl._hint_hits = {}
    dl._hint_overflow = {}
    dl.dim(d, 0, 0, w, h)
end

if not node.handler("dl_sheet") then
    node.register("dl_sheet", {
        measure = function(n, max_w, max_h)
            return max_w, max_h
        end,
        draw = function(n, d, x, y, w, h)
            draw_backdrop(d, w, h)
            local hint_h = n.hints and theme.M.HINT_H or 0
            local content = n.children and n.children[1]
            local sw = w - MARGIN * 2
            -- A tall sheet may also cover the caller's top bar, so long
            -- content (quick settings in Large text) is not cut short.
            local top_gap = n.tall and 0 or theme.M.TOP_H
            local max_ch = h - hint_h - MARGIN * 2 - PAD * 2 - top_gap
            local ch = 0
            if content then
                local _
                _, ch = node.measure(content, sw - PAD * 2, max_ch)
                -- A scroll node claims all offered height; size the
                -- sheet to its content instead.
                if content.type == "scroll" and content._content_h then
                    ch = content._content_h
                end
                if ch > max_ch then ch = max_ch end
            end
            local sh = ch + PAD * 2
            local sx = x + MARGIN
            local sy = y + h - hint_h - MARGIN - sh
            dl.shadow(d, sx, sy, sw, sh, 5, 5, true)
            dl.ring(d, sx, sy, sw, sh, 5, dl.c("LINE"), dl.c("S1"), 1)
            if content then
                node.draw(content, d, sx + PAD, sy + PAD, sw - PAD * 2, ch)
            end
            if n.hints then
                dl.draw_hint_bar(d, x, y + h - hint_h, w, hint_h, n.hints)
            end
        end,
    })
end

--- opts.tall: let the sheet grow over the caller's top bar.
function sheet.wrap(content, hints, opts)
    return { type = "dl_sheet", children = { content }, hints = hints,
             tall = opts and opts.tall or nil }
end

return sheet
