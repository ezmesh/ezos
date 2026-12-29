-- ezui.layout: Layout containers
-- VBox, HBox, ZStack, Padding, Scroll, Spacer
-- Each is a node type registered with the node system.

local node = require("ezui.node")
local theme = require("ezui.theme")

local layout = {}

-- Helper: resolve padding shorthand
-- padding = number | {top, right, bottom, left} | {vertical, horizontal}
local function resolve_pad(p)
    if not p then return 0, 0, 0, 0 end
    if type(p) == "number" then return p, p, p, p end
    if #p == 2 then return p[1], p[2], p[1], p[2] end
    return p[1] or 0, p[2] or 0, p[3] or 0, p[4] or 0
end

-- ---------------------------------------------------------------------------
-- VBox: vertical stack
-- ---------------------------------------------------------------------------

node.register("vbox", {
    measure = function(n, max_w, max_h)
        local pt, pr, pb, pl = resolve_pad(n.padding)
        local gap = n.gap or 0
        local inner_w = max_w - pl - pr
        local total_h = 0
        local max_child_w = 0

        if n.children then
            for i, child in ipairs(n.children) do
                local cw, ch = node.measure(child, inner_w, max_h - total_h - pt - pb)
                if cw > max_child_w then max_child_w = cw end
                total_h = total_h + ch
                if i < #n.children then total_h = total_h + gap end
            end
        end

        local w = max_w  -- VBox stretches to fill width by default
        local h = total_h + pt + pb
        return w, h
    end,

    draw = function(n, d, x, y, w, h)
        local pt, pr, pb, pl = resolve_pad(n.padding)
        local gap = n.gap or 0
        local inner_w = w - pl - pr
        local cy = y + pt

        -- Optional background
        if n.bg then
            d.fill_rect(x, y, w, h, theme.color(n.bg))
        end

        if n.children then
            -- A trailing hint bar is anchored to the bottom edge (#510):
            -- it is drawn last at y + h - its height, and the children
            -- above it are clipped to the space that is left, so content
            -- taller than the screen can no longer push the bar off it.
            local kids = n.children
            local pin = kids[#kids]
            if not (pin and pin.type == "dl_hint_bar") then pin = nil end
            local pin_h = pin and (pin._h or theme.M.HINT_H) or 0
            local body_h = h - pin_h
            local count = pin and #kids - 1 or #kids

            -- Calculate total fixed height and count grow children
            local total_fixed = 0
            local total_grow = 0
            for i = 1, count do
                local child = kids[i]
                if child.grow and child.grow > 0 then
                    total_grow = total_grow + child.grow
                else
                    total_fixed = total_fixed + (child._h or 0)
                end
                if i < count then total_fixed = total_fixed + gap end
            end

            local avail = body_h - pt - pb - total_fixed
            local overflow = avail < 0
            -- Pixels the children overran by (read by tools/tests/hint_bar.lua).
            n._overflow = overflow and -avail or nil
            if avail < 0 then avail = 0 end
            if pin and overflow then
                d.set_clip_rect(x, y, w, math.max(0, body_h))
            end

            for i = 1, count do
                local child = kids[i]
                local ch
                if child.grow and child.grow > 0 and total_grow > 0 then
                    ch = math.floor(avail * child.grow / total_grow)
                else
                    ch = child._h or 0
                end

                -- Cross-axis alignment
                local cx = x + pl
                local cw = inner_w
                local align = child.align or n.align or "stretch"
                if align == "center" then
                    cx = x + pl + math.floor((inner_w - (child._w or 0)) / 2)
                    cw = child._w or inner_w
                elseif align == "end" then
                    cx = x + pl + inner_w - (child._w or 0)
                    cw = child._w or inner_w
                elseif align == "start" then
                    cw = child._w or inner_w
                end

                node.draw(child, d, cx, cy, cw, ch)
                cy = cy + ch + gap
            end
            if pin then
                if overflow then d.clear_clip_rect() end
                node.draw(pin, d, x, y + h - pin_h, w, pin_h)
            end
        end
    end,
})

-- ---------------------------------------------------------------------------
-- HBox: horizontal stack
-- ---------------------------------------------------------------------------

node.register("hbox", {
    measure = function(n, max_w, max_h)
        local pt, pr, pb, pl = resolve_pad(n.padding)
        local gap = n.gap or 0
        local inner_h = max_h - pt - pb
        local total_w = 0
        local max_child_h = 0

        if n.children then
            for i, child in ipairs(n.children) do
                local cw, ch = node.measure(child, max_w - total_w - pl - pr, inner_h)
                if ch > max_child_h then max_child_h = ch end
                total_w = total_w + cw
                if i < #n.children then total_w = total_w + gap end
            end
        end

        return total_w + pl + pr, max_child_h + pt + pb
    end,

    draw = function(n, d, x, y, w, h)
        local pt, pr, pb, pl = resolve_pad(n.padding)
        local gap = n.gap or 0
        local inner_h = h - pt - pb
        local cx = x + pl

        if n.bg then
            d.fill_rect(x, y, w, h, theme.color(n.bg))
        end

        if n.children then
            -- Calculate grow distribution
            local total_fixed = 0
            local total_grow = 0
            for i, child in ipairs(n.children) do
                if child.grow and child.grow > 0 then
                    total_grow = total_grow + child.grow
                else
                    total_fixed = total_fixed + (child._w or 0)
                end
                if i < #n.children then total_fixed = total_fixed + gap end
            end

            local avail = w - pl - pr - total_fixed
            if avail < 0 then avail = 0 end

            for i, child in ipairs(n.children) do
                local cw
                if child.grow and child.grow > 0 and total_grow > 0 then
                    cw = math.floor(avail * child.grow / total_grow)
                else
                    cw = child._w or 0
                end

                local cy = y + pt
                local ch = inner_h
                local align = child.align or n.align or "stretch"
                if align == "center" then
                    cy = y + pt + math.floor((inner_h - (child._h or 0)) / 2)
                    ch = child._h or inner_h
                elseif align == "start" then
                    ch = child._h or inner_h
                elseif align == "end" then
                    cy = y + pt + inner_h - (child._h or 0)
                    ch = child._h or inner_h
                end

                node.draw(child, d, cx, cy, cw, ch)
                cx = cx + cw + gap
            end
        end
    end,
})

-- ---------------------------------------------------------------------------
-- ZStack: overlapping layers (children drawn back to front)
-- ---------------------------------------------------------------------------

node.register("zstack", {
    measure = function(n, max_w, max_h)
        local max_cw, max_ch = 0, 0
        if n.children then
            for _, child in ipairs(n.children) do
                local cw, ch = node.measure(child, max_w, max_h)
                if cw > max_cw then max_cw = cw end
                if ch > max_ch then max_ch = ch end
            end
        end
        return max_w, max_ch
    end,

    draw = function(n, d, x, y, w, h)
        if n.bg then
            d.fill_rect(x, y, w, h, theme.color(n.bg))
        end
        if n.children then
            for _, child in ipairs(n.children) do
                node.draw(child, d, x, y, w, h)
            end
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Padding: inset wrapper
-- ---------------------------------------------------------------------------

node.register("padding", {
    measure = function(n, max_w, max_h)
        local pt, pr, pb, pl = resolve_pad(n.pad)
        local child = n.children and n.children[1]
        if child then
            local cw, ch = node.measure(child, max_w - pl - pr, max_h - pt - pb)
            return cw + pl + pr, ch + pt + pb
        end
        return pl + pr, pt + pb
    end,

    draw = function(n, d, x, y, w, h)
        local pt, pr, pb, pl = resolve_pad(n.pad)
        -- Optional background. Useful for "pill" effects (active tab,
        -- chip, badge) where the caller wants a coloured rectangle
        -- that sizes to its child instead of stretching like vbox.
        if n.bg then
            d.fill_rect(x, y, w, h, theme.color(n.bg))
        end
        local child = n.children and n.children[1]
        if child then
            node.draw(child, d, x + pl, y + pt, w - pl - pr, h - pt - pb)
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Scroll: scrollable viewport with clip rect
-- ---------------------------------------------------------------------------

-- Height of the fade over the bottom edge of a scroll that has more
-- content below, and the scrollbar width.
local SCROLL_FADE_H = 10
local SCROLLBAR_W = 3

node.register("scroll", {
    measure = function(n, max_w, max_h)
        -- Measure content at unlimited height to find total content height
        local child = n.children and n.children[1]
        if child then
            node.measure(child, max_w, 10000)
            n._content_h = child._h or 0
        else
            n._content_h = 0
        end
        -- Scroll itself takes whatever height is offered
        return max_w, max_h
    end,

    draw = function(n, d, x, y, w, h)
        local offset = n.scroll_offset or 0
        local content_h = n._content_h or 0

        -- Clamp scroll offset. _view_h records the drawn viewport height,
        -- which can be smaller than the measured _h a vbox offered.
        n._view_h = h
        local max_scroll = content_h - h
        if max_scroll < 0 then max_scroll = 0 end
        if offset > max_scroll then offset = max_scroll end
        if offset < 0 then offset = 0 end
        n.scroll_offset = offset

        -- Background
        if n.bg then
            d.fill_rect(x, y, w, h, theme.color(n.bg))
        end

        -- Set hardware clip rect, draw content shifted by scroll offset, then clear.
        -- pcall ensures clip rect is always cleared even if draw errors.
        -- hide_partial_top: when the content is a vbox, start the clip at
        -- the first row that begins at or below the viewport top, so a
        -- row scrolled half under the top edge is left blank instead of
        -- showing a clipped fragment (e.g. a chat bubble whose sender
        -- line is cut). Rows already fully below the edge are unaffected.
        local clip_top = 0
        local child = n.children and n.children[1]
        if n.hide_partial_top and offset > 0 and child and child.type == "vbox"
                and child.children then
            local gap = child.gap or 0
            local row_y = (resolve_pad(child.padding))
            for _, c in ipairs(child.children) do
                local ch = c._h or 0
                if row_y >= offset then break end
                if row_y + ch > offset then
                    clip_top = math.min(h, row_y + ch + gap - offset)
                    break
                end
                row_y = row_y + ch + gap
            end
        end
        n._clip_top = clip_top   -- read by touch_input's viewport check
        d.set_clip_rect(x, y + clip_top, w, h - clip_top)
        if child then
            local ok, err = pcall(node.draw, child, d, x, y - offset, w, content_h)
            if not ok then
                ez.log("[Scroll] draw error: " .. tostring(err))
            end
        end
        d.clear_clip_rect()

        -- Draw scrollbar if content overflows
        if content_h > h then
            -- More content below: fade the partly visible last row into
            -- the background so it reads as "keeps going" rather than as
            -- a half-drawn glyph. Not drawn at the end of the list.
            local fade_y = y + h - SCROLL_FADE_H
            -- Never fade over the focused row: focus scrolling can park it
            -- flush with the bottom edge.
            local f = package.loaded["ezui.focus"]
            f = f and f.current and f.current()
            local covers_focus = f and f._scroll_parent == n and f._y and f._h
                and f._y + f._h > fade_y
            if offset < max_scroll and h > SCROLL_FADE_H * 3 and d.fill_rect_alpha
                    and not covers_focus then
                local bg = theme.color(n.bg or "BG")
                for i = 0, SCROLL_FADE_H - 1 do
                    local a = math.floor(60 + 180 * i / (SCROLL_FADE_H - 1))
                    d.fill_rect_alpha(x, fade_y + i, w, 1, bg, a)
                end
            end
            -- 3 px scrollbar: LINE track, MUTED thumb.
            local bw = SCROLLBAR_W
            local bar_x = x + w - bw
            local bar_h = h
            local thumb_h = math.max(8, math.floor(h * h / content_h))
            local thumb_y = y + math.floor(offset * (bar_h - thumb_h) / max_scroll)
            d.fill_rect(bar_x, y, bw, bar_h, theme.color("SCROLLBAR"))
            d.fill_rect(bar_x, thumb_y, bw, thumb_h, theme.color("SCROLLBAR_T"))
        end
    end,
})

-- ---------------------------------------------------------------------------
-- Spacer: flexible empty space
-- ---------------------------------------------------------------------------

node.register("spacer", {
    measure = function(n, max_w, max_h)
        -- Spacers have zero natural size; they grow to fill via the grow property
        return n.w or 0, n.h or 0
    end,

    draw = function(n, d, x, y, w, h)
        -- Nothing to draw
    end,
})

-- ---------------------------------------------------------------------------
-- Divider: horizontal or vertical line
-- ---------------------------------------------------------------------------

node.register("divider", {
    measure = function(n, max_w, max_h)
        local thickness = n.thickness or 1
        if n.vertical then
            return thickness, max_h
        end
        return max_w, thickness
    end,

    draw = function(n, d, x, y, w, h)
        local color = theme.color(n.color or "BORDER")
        d.fill_rect(x, y, w, h, color)
    end,
})

-- ---------------------------------------------------------------------------
-- Constructor helpers
-- ---------------------------------------------------------------------------

--- Stack children vertically with gap and grow space distribution.
--- @function vbox(props, children)
function layout.vbox(props, children)
    props = props or {}
    props.type = "vbox"
    props.children = children
    return props
end

--- Stack children horizontally with gap and grow space distribution.
--- @function hbox(props, children)
function layout.hbox(props, children)
    props = props or {}
    props.type = "hbox"
    props.children = children
    return props
end

--- Overlay children in order within the same bounds.
--- @function zstack(props, children)
function layout.zstack(props, children)
    props = props or {}
    props.type = "zstack"
    props.children = children
    return props
end

--- Wrap child with padding; opts.bg optionally fills the background.
--- @function padding(pad, child, opts)
function layout.padding(pad, child, opts)
    -- Backwards-compatible signature: padding(pad, child) still works
    -- and ignores any background; pass `{ bg = "ACCENT" }` as the
    -- third arg to render a coloured pill that sizes to its child.
    local n = { type = "padding", pad = pad, children = { child } }
    if opts then
        if opts.bg then n.bg = opts.bg end
    end
    return n
end

--- Wrap a single child with a clipped, keyboard/touch scroll viewport.
--- @function scroll(props, child)
function layout.scroll(props, child)
    props = props or {}
    props.type = "scroll"
    props.children = { child }
    return props
end

--- Consume remaining layout space; grow defaults to 1.
--- @function spacer(props)
function layout.spacer(props)
    props = props or {}
    props.type = "spacer"
    if not props.grow then props.grow = 1 end
    return props
end

--- Draw a separator using the theme line color.
--- @function divider(props)
function layout.divider(props)
    props = props or {}
    props.type = "divider"
    return props
end

return layout
