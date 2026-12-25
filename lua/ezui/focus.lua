-- ezui.focus: Focus chain management and key routing
-- Maintains the list of focusable nodes and dispatches input.

local node_mod = require("ezui.node")

local focus = {}

-- Lazy ui_sounds hook. Requiring here at load time would create a cycle
-- (ui_sounds pulls in ezui via boot). The lookup is cheap after the first
-- successful require.
local _sounds
local function play_sound(event)
    if not _sounds then
        local ok, mod = pcall(require, "services.ui_sounds")
        if ok then _sounds = mod end
    end
    if _sounds then _sounds.play(event) end
end

-- Current state
focus.chain = {}     -- Ordered list of focusable nodes
focus.index = 0      -- Currently focused index (0 = none)
focus.editing = false -- True when a text widget has captured input

-- Depth-first search for the first scroll node in the tree. Used by
-- the Alt+UP/DOWN (or granular-scroll) path to find the viewport the
-- user is scrolling in without the screen having to declare it.
function focus._find_scroll(node)
    if not node then return nil end
    if node.type == "scroll" then return node end
    if node.children then
        for _, child in ipairs(node.children) do
            local s = focus._find_scroll(child)
            if s then return s end
        end
    end
    return nil
end

--- Rebuild the focus chain from a node tree
--- @function rebuild(root)
function focus.rebuild(root)
    focus.chain = node_mod.collect_focusable(root)
    -- Clamp index
    if focus.index > #focus.chain then
        focus.index = #focus.chain
    end
    if focus.index < 1 and #focus.chain > 0 then
        focus.index = 1
    end
    -- Mark focused node
    focus._update_marks()
end

--- Get the currently focused node (or nil)
--- @function current()
function focus.current()
    if focus.index >= 1 and focus.index <= #focus.chain then
        return focus.chain[focus.index]
    end
    return nil
end

--- Move focus forward (clamp at end, don't wrap). Fires a scroll/swipe
--- sound so the user gets audible feedback while moving through lists or
--- icon rows; ui_sounds itself gates on the user's pref.
--- @function next()
function focus.next()
    if #focus.chain == 0 then return end
    if focus.index < #focus.chain then
        focus.index = focus.index + 1
        focus._update_marks()
        play_sound("tap")
    end
end

--- Move focus backward (clamp at start, don't wrap)
--- @function prev()
function focus.prev()
    if #focus.chain == 0 then return end
    if focus.index > 1 then
        focus.index = focus.index - 1
        focus._update_marks()
        play_sound("tap")
    end
end

--- Set focus to a specific node
--- @function set(target)
function focus.set(target)
    for i, n in ipairs(focus.chain) do
        if n == target then
            focus.index = i
            focus._update_marks()
            return true
        end
    end
    return false
end

--- Enter/exit edit mode (for text inputs)
--- @function enter_edit()
function focus.enter_edit()
    focus.editing = true
end

--- Exit edit.
--- @function exit_edit()
function focus.exit_edit()
    focus.editing = false
end

-- Update _focused flag on all nodes and auto-scroll to keep focus visible
function focus._update_marks()
    for i, n in ipairs(focus.chain) do
        n._focused = (i == focus.index)
    end
    -- Auto-scroll: ensure focused node is visible in its scroll parent
    local n = focus.current()
    if n and n._scroll_parent then
        focus._auto_scroll(n, n._scroll_parent)
    end
end

-- Scroll a scroll container so that the focused node is visible.
-- After draw, item._y is the on-screen Y (with scroll offset applied).
-- scroll._y is the scroll viewport's screen Y.
-- To get the item's position in content space: content_y = screen_y - scroll_y + offset
function focus._auto_scroll(item, scroll)
    if not item._y or not scroll._y then return end

    local offset = scroll.scroll_offset or 0
    local viewport_h = scroll._view_h or scroll._ah or 0
    local item_h = item._ah or 0

    -- Convert screen position back to content-space position
    local content_y = (item._y - scroll._y) + offset
    local content_bottom = content_y + item_h

    -- Scroll down if item extends below viewport
    if content_bottom > offset + viewport_h then
        scroll.scroll_offset = content_bottom - viewport_h
    end
    -- Scroll up if item is above viewport
    if content_y < offset then
        scroll.scroll_offset = content_y
    end

    -- When focusing the first item in the chain, snap the scroll all the
    -- way to 0 so any non-focusable header (section label, padding) above
    -- the item becomes visible again. Without this the viewport stops at
    -- the item's own top and clips whatever precedes it.
    -- Only when the item still fits at offset 0: a lone focusable item
    -- placed below a tall header (e.g. a Continue button after a long
    -- text) must stay scrolled into view instead of snapping back.
    if focus.index == 1 and item._scroll_parent == scroll
        and content_y + item_h <= viewport_h then
        scroll.scroll_offset = 0
    end
end

-- Pixel-scroll `scroll` by `delta` when focus cannot move further in that
-- direction but content is still hidden beyond the viewport edge. Lets
-- UP/DOWN reveal trailing/leading non-focusable content (and a focused
-- control that sits partly off-screen). Returns true when it scrolled.
function focus._edge_scroll(scroll, delta)
    if not scroll then return false end
    local view_h = scroll._view_h or scroll._ah or 0
    local max_off = math.max(0, (scroll._content_h or 0) - view_h)
    local old = scroll.scroll_offset or 0
    local new = math.max(0, math.min(max_off, old + delta))
    if new == old then return false end
    scroll.scroll_offset = new
    require("ezui.screen").invalidate()
    return true
end

--- Describe a focusable node for the enlarged focus readout
--- (focus_detail): its label, current value and the primary action.
--- Returns a table { label, value, action } of printable strings; any
--- field may be empty.
--- @function describe(n)
function focus.describe(n)
    local t = n.type
    local function s(v) return v ~= nil and tostring(v) or "" end
    local label, value, action = "", "", "Enter: activate"
    if t == "button" then
        label = s(n.label)
        action = "Enter: press"
    elseif t == "toggle" then
        label = s(n.label)
        value = n.value and "On" or "Off"
        action = "Enter: switch"
    elseif t == "list_item" then
        label = s(n.title)
        value = s(n.subtitle)
        action = "Enter: open"
    elseif t == "text_input" then
        label = s(n.label ~= nil and n.label or n.placeholder)
        value = s(n.value)
        action = focus.editing and "Enter: done" or "Enter: edit"
    elseif t == "dropdown" then
        label = s(n.label)
        local opt = n.options and n.options[n.value]
        if type(opt) == "table" then opt = opt.label end
        value = s(opt)
        action = "Enter: choose"
    elseif t == "slider" then
        label = s(n.label)
        value = s(n.value)
        action = "Left/Right: adjust"
    else
        label = s(n.label or n.title or n.text)
        if label == "" then label = "(" .. s(t) .. ")" end
    end
    -- Keep the readout printable ASCII like every other on-device string.
    label = label:gsub("[^\32-\126]", "?")
    value = value:gsub("[^\32-\126]", "?")
    return { label = label, value = value, action = action }
end

--- Route a key event through the focus system.
--- Returns: "handled", "pop", "exit", or nil (unhandled)
--- @function handle_key(key, screen)
function focus.handle_key(key, screen)
    -- If editing, all keys go to the focused widget
    if focus.editing then
        local n = focus.current()
        if n then
            local handler = node_mod.handler(n.type)
            if handler and handler.on_key then
                local result = handler.on_key(n, key)
                if result then return result end
            end
        end
        -- Alt+M always reaches the global screen menu, even from a field
        -- in edit mode (issue #490); the widget has already left edit mode.
        if key.alt and not key.shift
                and (key.character == "m" or key.character == "M") then
            focus.editing = false
            return nil
        end
        -- ESCAPE exits edit mode
        if key.special == "ESCAPE" then
            focus.exit_edit()
            return "handled"
        end
        return "handled"
    end

    -- Let the focused widget handle directional keys first (for grid navigation etc.)
    local n = focus.current()
    if n and (key.special == "UP" or key.special == "DOWN"
           or key.special == "LEFT" or key.special == "RIGHT") then
        local handler = node_mod.handler(n.type)
        if handler and handler.on_key then
            local result = handler.on_key(n, key)
            if result then return result end
        end
    end

    -- Granular / pixel-mode vertical scrolling.
    --
    -- Alt + UP/DOWN always pixel-scrolls the first scroll container in
    -- the tree (universal "scan the page" affordance). When the screen
    -- opts in with `granular_scroll = true` on the screen definition,
    -- the roles swap: plain UP/DOWN pixel-scrolls and Alt+UP/DOWN
    -- falls through to the linear focus nav below.
    if key.special == "UP" or key.special == "DOWN" then
        local granular = screen and screen._def and screen._def.granular_scroll
        local want_pixel
        if granular then
            want_pixel = not key.alt
        else
            want_pixel = key.alt
        end
        if want_pixel then
            local scroll = focus._find_scroll(screen and screen._tree)
            if scroll then
                local step = 12
                local dir = key.special == "UP" and -1 or 1
                scroll.scroll_offset = (scroll.scroll_offset or 0) + step * dir
                if scroll.scroll_offset < 0 then scroll.scroll_offset = 0 end
                require("ezui.screen").invalidate()
                return "handled"
            end
        end
    end

    -- Default navigation: UP/DOWN move focus linearly, ENTER activates
    -- Only consume these keys when there are focusable nodes in the tree
    local at_start = #focus.chain == 0 or focus.index <= 1
    local at_end = #focus.chain == 0 or focus.index >= #focus.chain
    if key.special == "UP" and at_start
        and focus._edge_scroll(focus._find_scroll(screen and screen._tree), -12) then
        return "handled"
    elseif key.special == "DOWN" and at_end
        and focus._edge_scroll(focus._find_scroll(screen and screen._tree), 12) then
        return "handled"
    end
    if key.special == "UP" and #focus.chain > 0 then
        focus.prev()
        return "handled"
    elseif key.special == "DOWN" and #focus.chain > 0 then
        focus.next()
        return "handled"
    elseif key.special == "ENTER" then
        if n then
            local handler = node_mod.handler(n.type)
            if handler and handler.on_activate then
                local result = handler.on_activate(n, key)
                if result then return result end
            end
            return "handled"
        end
    end

    -- Let the screen handle all remaining keys
    if screen and screen.handle_key then
        local result = screen:handle_key(key)
        if result then return result end
    end

    -- Default back: ESCAPE or the physical back-arrow key (BACKSPACE on
    -- the T-Deck keyboard — the left-arrow icon top-right of the block).
    if key.special == "ESCAPE" or key.special == "BACKSPACE" then
        return "pop"
    end

    return nil
end

--- Ensure focused item is visible in a scroll container.
--- Call after focus changes. Adjusts scroll_offset on the scroll node.
--- @function ensure_visible(scroll_node, viewport_h)
function focus.ensure_visible(scroll_node, viewport_h)
    local n = focus.current()
    if not n or not scroll_node then return end

    local offset = scroll_node.scroll_offset or 0
    local item_y = (n._y or 0) - (scroll_node._y or 0) + offset
    local item_h = n._ah or 0

    -- Scroll down if item is below viewport
    if item_y + item_h > offset + viewport_h then
        scroll_node.scroll_offset = item_y + item_h - viewport_h
    end
    -- Scroll up if item is above viewport
    if item_y < offset then
        scroll_node.scroll_offset = item_y
    end
end

return focus
