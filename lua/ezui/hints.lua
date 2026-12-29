-- ezui.hints: choose what the hint bar shows (issues #500, #501).
--
-- Pure functions, no drawing: dl.draw_hint_bar calls them with a width
-- function, and tools/tests/hint_bar.lua runs them on the host.
--
-- A hint is { key, label [, short] }. `key` is the keycap text ("enter",
-- "back", "lr", "ud", "Alt+M", a letter); `short` is an optional shorter
-- label used when the bar is too narrow (Large text).
--
-- Three steps:
--   1. merge()  -- hints of the focused widget come first. They replace
--                  the screen's hints for the focus keys (enter, lr), so
--                  the bar never says "toggle" while a dropdown is focused.
--   2. prepare() -- add "Alt+M more" when the screen has a menu, drop
--                  Alt+M when there is nothing to open.
--   3. fit()    -- if the bar is too narrow: shorten labels, then move
--                  low-priority hints into the Alt+M menu. Back is never
--                  dropped; the first (primary) hint goes last.

local M = {}

-- Keys whose meaning depends on the focused widget. A focused widget
-- that declares hints owns these; the screen's own entries for them are
-- dropped.
M.FOCUS_KEYS = { enter = true, lr = true, left = true, right = true }

local function key_of(h) return type(h[1]) == "string" and h[1]:lower() or "" end
M.key_of = key_of

local function is_back(h) return key_of(h) == "back" end
local function is_more(h) return key_of(h) == "alt+m" end

--- Default hints for a focusable widget, or nil. A node's own `hints`
--- field (list, or function(node) -> list) wins over the type default.
--- @function widget_hints(n, editing)
function M.widget_hints(n, editing)
    if not n then return nil end
    local h = n.hints
    if type(h) == "function" then
        local ok, r = pcall(h, n)
        h = ok and r or nil
    end
    if type(h) == "table" then return h end
    if h == false then return nil end
    local t = n.type
    if t == "toggle" then
        return { { "enter", "toggle" } }
    elseif t == "slider" then
        return { { "lr", "adjust" } }
    elseif t == "dropdown" then
        return { { "enter", n.open and "pick" or "choose" } }
    elseif t == "text_input" and editing then
        return { { "enter", "done" } }
    elseif t == "button" and type(n.label) == "string" and n.label ~= "" then
        local label = n.label:lower():gsub("[^\32-\126]", "")
        if #label > 12 then label = label:match("^(%S+)") or label:sub(1, 12) end
        return { { "enter", label } }
    end
    return nil
end

--- Merge the focused widget's hints with the screen's. Context hints go
--- first; a screen hint is dropped when its key is already in the
--- context set or is a focus key the context set owns.
--- @function merge(context, screen_hints)
function M.merge(context, screen_hints)
    screen_hints = screen_hints or {}
    if not context or #context == 0 then return screen_hints end
    local out, seen = {}, {}
    for _, h in ipairs(context) do
        out[#out + 1] = h
        seen[key_of(h)] = true
    end
    for _, h in ipairs(screen_hints) do
        local k = key_of(h)
        if not seen[k] and not M.FOCUS_KEYS[k] then
            out[#out + 1] = h
            seen[k] = true
        end
    end
    return out
end

--- Add or remove the Alt+M hint. `has_menu`: the screen defines an
--- actions menu. An Alt+M hint on a screen without one is dropped (the
--- chord would do nothing); fit() puts it back if hints overflow.
--- Returns a new list; the input is not modified.
--- @function prepare(hints, has_menu)
function M.prepare(hints, has_menu)
    local out, have_more = {}, false
    for _, h in ipairs(hints or {}) do
        if is_more(h) then
            if has_menu and not have_more then
                out[#out + 1] = h; have_more = true
            end
        else
            out[#out + 1] = h
        end
    end
    if has_menu and not have_more then
        local pos = #out + 1
        if pos > 1 and is_back(out[pos - 1]) then pos = pos - 1 end
        table.insert(out, pos, { "Alt+M", "more" })
    end
    return out
end

-- Horizontal geometry, shared with dl.draw_hint_bar: 8 px left margin,
-- keycap, 4 px, label, 12 px between hints, 4 px right margin.
M.LEFT, M.KEY_GAP, M.GAP, M.RIGHT = 8, 4, 12, 4

local function label_of(h, short)
    if short then
        if h[3] then return h[3] end
        local l = h[2] or ""
        -- First word, at most 6 characters ("start here" -> "start").
        l = l:match("^(%S+)") or l
        if #l > 6 then l = l:sub(1, 6) end
        return l
    end
    return h[2] or ""
end

local function total_width(list, measure)
    local w = M.LEFT + M.RIGHT
    for i, h in ipairs(list) do
        w = w + measure.key(h[1]) + M.KEY_GAP + measure.text(h[2] or "")
        if i > 1 then w = w + M.GAP end
    end
    return w
end
M.total_width = total_width

local function relabel(list, short)
    local out = {}
    for i, h in ipairs(list) do out[i] = { h[1], label_of(h, short) } end
    return out
end

--- Pick the hints that fit in width `w`.
--- `measure` = { key = fn(key) -> px, text = fn(label) -> px }.
--- Returns shown (list of { key, label } in their original order) and
--- overflow (the dropped hints, for the Alt+M menu).
--- @function fit(hints, w, measure)
function M.fit(hints, w, measure)
    hints = hints or {}
    local full = relabel(hints, false)
    if total_width(full, measure) <= w then return full, {} end
    local short = relabel(hints, true)
    if total_width(short, measure) <= w then return short, {} end

    -- Priority: Back, then Alt+M (the door to whatever is dropped), then
    -- the first hint, then the others in order.
    local order, more_idx = {}, nil
    for i, h in ipairs(hints) do if is_back(h) then order[#order + 1] = i end end
    for i, h in ipairs(hints) do
        if is_more(h) then more_idx = i; order[#order + 1] = i; break end
    end
    local first
    for i, h in ipairs(hints) do
        if not is_back(h) and not is_more(h) then
            if not first then first = i end
        end
    end
    if first then order[#order + 1] = first end
    for i, h in ipairs(hints) do
        if i ~= first and i ~= more_idx and not is_back(h) and not is_more(h) then
            order[#order + 1] = i
        end
    end

    local function build(keep_n, bare)
        local keep = {}
        for j = 1, keep_n do keep[order[j]] = true end
        local list, over = {}, {}
        local need_more = false
        for i, h in ipairs(hints) do
            if keep[i] then
                local l = label_of(h, true)
                if bare and bare[i] then l = "" end
                list[#list + 1] = { h[1], l, _i = i }
            elseif not is_more(h) then
                over[#over + 1] = h; need_more = true
            end
        end
        if need_more and not more_idx then
            -- No Alt+M in the set: add one in front of a trailing Back.
            local pos = #list + 1
            if pos > 1 and is_back(list[pos - 1]) then pos = pos - 1 end
            table.insert(list, pos, { "Alt+M", bare and "" or "more" })
        end
        return list, over
    end

    -- Drop from the end of the priority order, but not the primary hint
    -- yet: losing labels is better than losing it.
    local min_keep = #order
    for j, i in ipairs(order) do if i == first then min_keep = j end end
    for keep_n = #order - 1, math.min(min_keep, #order - 1), -1 do
        local list, over = build(keep_n)
        if total_width(list, measure) <= w then return list, over end
    end
    -- Still too wide with only the top priorities: show keycaps without
    -- labels, Back keeping its label longest.
    local bare = {}
    for i, h in ipairs(hints) do if not is_back(h) then bare[i] = true end end
    for keep_n = #order, 1, -1 do
        local list, over = build(keep_n, bare)
        if total_width(list, measure) <= w then return list, over end
    end
    local list, over = build(1, bare)
    return list, over
end

return M
