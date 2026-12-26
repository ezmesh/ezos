-- Text / Lua editor. The only text editor on the device: the Apps menu
-- entry and the file manager ("Open with" Text Editor) both open it.
--
-- Plain line editor with line numbers, soft scroll, undo, touch-to-place
-- cursor, and Save / Open via dialog.prompt. .lua files additionally get
-- line-local syntax highlighting, Lua keyword completion and a Run action.
-- The model is deliberately simple:
--
--   * lines : array of strings (one per row, no trailing newline).
--   * row   : 1-based cursor row index into `lines`.
--   * col   : 1-based cursor column = byte offset within the line + 1.
--             Plain ASCII assumed; multi-byte UTF-8 characters survive
--             round-trip through file I/O but the cursor steps by
--             *bytes* mid-glyph, which is fine for code and acceptable
--             for casual text entry.
--   * scroll_row : the topmost visible row.
--
-- Keys:
--   arrows      move cursor (with horizontal clamping at line ends)
--   HOME / END  start / end of the current line (remote tool only)
--   ENTER       split line at cursor
--   BACKSPACE   delete left of cursor / merge with previous line
--   DEL         delete right of cursor / pull next line in
--   character   insert byte at cursor
--   SPACE       accept the highlighted keyword completion (.lua) if one
--               is shown, else insert a space
--   Alt+Space   insert a literal space (bypass completion)
--   Alt+Left/Right  move through the keyword completions
--   Alt+S       save (prompts for path, prefilled with the current one)
--   Alt+O       open file (prompts for path)
--   Alt+N       new (clears, drops the current path)
--   Alt+Z       undo last edit (up to 100 steps; consecutive
--               character inserts coalesce into one step)
--   Alt+Q       quit (asks first when there are unsaved edits)
--   Alt+M       actions menu: Save, Open, New, Undo, Run (.lua), Quit
--   Back        close screen ONLY when there's nothing to delete
--               (otherwise the back key doubles as delete-left); a
--               dirty buffer asks before discarding
--
-- The T-Deck has no Ctrl key (see CLAUDE.md "Keyboard layout"), so the
-- traditional Ctrl+S/O/N shortcuts are wired to Alt instead.
--
-- Open with Editor.open(path), or push with initial state
-- `{ path = "/sd/foo.lua" }` (a bare path string is accepted too).

local ui     = require("ezui")
local node   = require("ezui.node")
local theme  = require("ezui.theme")
local focus  = require("ezui.focus")
local dialog = require("ezui.dialog")

local Editor = { title = "Editor", text_entry = true }

-- ---------------------------------------------------------------------------
-- Editor view node
-- ---------------------------------------------------------------------------
--
-- A focusable node owning the buffer state. Drawing is straightforward
-- (one draw_text per visible line + a 2px-wide cursor caret); editing
-- is done from on_key. We track the buffer on the node itself so a
-- screen rebuild doesn't reset state.

local LINE_NUMBER_W = 28
local PAD_X         = 4
local PAD_Y         = 2

-- Undo history depth. Each snapshot stores a shallow copy of the
-- `lines` array (strings are immutable in Lua, so sharing the
-- string entries is safe and cheap) plus cursor + scroll position.
-- A 100-row buffer with 100 snapshots is ~80 KB of Lua table
-- overhead; well within budget on a buffer this size.
local UNDO_DEPTH    = 100

-- ---------------------------------------------------------------------------
-- Lua syntax highlighting and keyword completion (only for .lua paths)
-- ---------------------------------------------------------------------------

local KEYWORDS = {
    "and", "break", "do", "else", "elseif", "end", "false", "for",
    "function", "goto", "if", "in", "local", "nil", "not", "or",
    "repeat", "return", "then", "true", "until", "while",
}
local KEYWORD_SET = {}
for _, k in ipairs(KEYWORDS) do KEYWORD_SET[k] = true end

-- Line-local tokeniser (no multi-line strings / block comments). Each
-- returned token is { kind, value }; kinds match the colour map below.
local function tokenise(line)
    local tokens = {}
    local i, n = 1, #line
    while i <= n do
        local c = line:sub(i, i)
        if c == "-" and line:sub(i + 1, i + 1) == "-" then
            tokens[#tokens + 1] = { kind = "comment", value = line:sub(i) }
            return tokens
        end
        if c == '"' or c == "'" then
            local quote = c
            local j = i + 1
            while j <= n and line:sub(j, j) ~= quote do
                if line:sub(j, j) == "\\" then j = j + 1 end
                j = j + 1
            end
            tokens[#tokens + 1] = { kind = "string", value = line:sub(i, j) }
            i = j + 1
        elseif c:match("%d") then
            local j = i
            while j <= n and line:sub(j, j):match("[%w%.]") do j = j + 1 end
            tokens[#tokens + 1] = { kind = "number", value = line:sub(i, j - 1) }
            i = j
        elseif c:match("[%a_]") then
            local j = i
            while j <= n and line:sub(j, j):match("[%w_]") do j = j + 1 end
            local word = line:sub(i, j - 1)
            tokens[#tokens + 1] = {
                kind = KEYWORD_SET[word] and "keyword" or "ident",
                value = word,
            }
            i = j
        else
            tokens[#tokens + 1] = { kind = "default", value = c }
            i = i + 1
        end
    end
    return tokens
end

local function token_color(kind)
    if kind == "keyword" then return theme.color("ACCENT")     end
    if kind == "string"  then return theme.color("SUCCESS")    end
    if kind == "comment" then return theme.color("TEXT_MUTED") end
    if kind == "number"  then return theme.color("INFO")       end
    if kind == "ident"   then return theme.color("TEXT")       end
    return theme.color("TEXT_SEC")
end

local function is_lua_path(path)
    return ((path or ""):match("%.([%w]+)$") or ""):lower() == "lua"
end

-- Identifier characters directly left of the cursor on the current line.
local function identifier_prefix(n)
    local line = n._lines[n._row] or ""
    return line:sub(1, n._col - 1):match("[%w_]*$") or ""
end

-- Refresh the completion list for the cursor position. Cleared for
-- non-Lua buffers and when no identifier prefix is being typed.
local function update_completions(n)
    n._completions, n._comp_idx, n._prefix = {}, 0, ""
    if not n._highlight then return end
    local prefix = identifier_prefix(n)
    if #prefix == 0 then return end
    for _, kw in ipairs(KEYWORDS) do
        if kw ~= prefix and kw:sub(1, #prefix) == prefix then
            n._completions[#n._completions + 1] = kw
        end
    end
    n._prefix = prefix
    if #n._completions > 0 then n._comp_idx = 1 end
end

local function ensure_state(n)
    if not n._lines then
        n._lines = { "" }
        n._row, n._col = 1, 1
        n._scroll_row  = 0
        n._undo = {}
        n._undo_last_kind = nil
    end
end

-- Shallow copy of the lines list. Lua strings are immutable so the
-- entries are shared with the live buffer; only the wrapper table is
-- duplicated. O(num_lines) per snapshot rather than O(total_chars).
local function clone_lines(lines)
    local out = {}
    for i = 1, #lines do out[i] = lines[i] end
    return out
end

-- Push a snapshot before a modification. `kind` is a coarse label
-- ("insert" / "newline" / "delete" / "tab" / "paste") used to
-- coalesce consecutive same-kind actions into one undo step --
-- typing "hello" should rewind in one Undo, not five.
-- Leave the editor. A dirty buffer asks first, so neither Alt+Q nor a
-- stray Back at the start of the buffer can throw edits away.
local function close_editor(n)
    if n._dirty then
        require("ezui.dialog").confirm({
            title    = "Discard changes?",
            message  = "Unsaved edits will be lost. " ..
                       "Use Alt+S to save first if you want to keep them.",
            ok_label = "Discard",
            cancel_label = "Keep editing",
        }, function()
            n._dirty = false
            require("ezui.screen").pop()
        end)
        return "handled"
    end
    return "pop"
end

local function push_undo(n, kind)
    n._undo = n._undo or {}
    if kind == "insert" and n._undo_last_kind == "insert" then
        -- Already snapshotted at the start of this typing run; this
        -- character is part of the same step.
        return
    end
    n._undo[#n._undo + 1] = {
        lines      = clone_lines(n._lines),
        row        = n._row,
        col        = n._col,
        scroll_row = n._scroll_row,
    }
    while #n._undo > UNDO_DEPTH do
        table.remove(n._undo, 1)
    end
    n._undo_last_kind = kind
end

-- Restore the most recent snapshot. The line table is replaced
-- wholesale (cheap, since the entries are interned strings); cursor
-- + scroll snap back to where they were captured.
local function pop_undo(n)
    if not n._undo or #n._undo == 0 then return false end
    local snap = table.remove(n._undo)
    n._lines      = snap.lines
    n._row        = snap.row
    n._col        = snap.col
    n._scroll_row = snap.scroll_row or 0
    -- Clear the coalesce tag so the next typing run starts a fresh
    -- snapshot rather than merging into whatever we just popped.
    n._undo_last_kind = nil
    return true
end

if not node.handler("text_editor") then
    node.register("text_editor", {
        focusable = true,

        measure = function(n, max_w, max_h)
            return max_w, max_h
        end,

        draw = function(n, d, x, y, w, h)
            ensure_state(n)
            -- Stash the editor's screen rect so the touch handler
            -- attached at the screen level can map a finger tap back
            -- to (row, col). Recorded every frame because layout can
            -- shift when the title-bar text changes width.
            n._draw_x  = x
            n._draw_y  = y
            n._draw_w  = w
            n._draw_h  = h
            theme.set_font("small")
            local fh   = theme.font_height()
            n._draw_fh = fh
            local rows = math.floor((h - 2 * PAD_Y) / fh)
            if rows < 1 then rows = 1 end

            -- Background.
            d.fill_rect(x, y, w, h, theme.color("BG"))
            -- Vertical separator after the line-number column.
            d.fill_rect(x + LINE_NUMBER_W - 1, y, 1, h, theme.color("BORDER"))

            -- Auto-scroll: keep the cursor inside the visible window.
            -- This runs in draw rather than on_key so a programmatic
            -- jump (Open / large insert) also gets normalised before
            -- the next paint.
            if n._row - 1 < n._scroll_row then
                n._scroll_row = n._row - 1
            elseif n._row > n._scroll_row + rows then
                n._scroll_row = n._row - rows
            end
            if n._scroll_row < 0 then n._scroll_row = 0 end

            local cur_color = theme.color("ACCENT")
            local txt_color = theme.color("TEXT")
            local num_color = theme.color("TEXT_MUTED")
            local code_x    = x + LINE_NUMBER_W + PAD_X
            local code_w    = w - LINE_NUMBER_W - PAD_X * 2

            for i = 0, rows - 1 do
                local row = n._scroll_row + i + 1
                local line = n._lines[row]
                local ly = y + PAD_Y + i * fh
                if line then
                    d.draw_text(x + 4, ly,
                        string.format("%3d", row), num_color)
                    -- Truncate visually -- the underlying string keeps
                    -- everything; we just don't paint past the right
                    -- edge.
                    local visible = line
                    if theme.text_width(visible) > code_w then
                        local lo, hi = 1, #visible
                        while lo < hi do
                            local mid = (lo + hi + 1) // 2
                            if theme.text_width(visible:sub(1, mid)) > code_w then
                                hi = mid - 1
                            else
                                lo = mid
                            end
                        end
                        visible = visible:sub(1, lo)
                    end
                    if n._highlight then
                        local cx = code_x
                        for _, tok in ipairs(tokenise(visible)) do
                            d.draw_text(cx, ly, tok.value, token_color(tok.kind))
                            cx = cx + theme.text_width(tok.value)
                        end
                    else
                        d.draw_text(code_x, ly, visible, txt_color)
                    end
                end

                -- Cursor caret: a 2-pixel-wide vertical bar at the
                -- byte offset corresponding to cursor.col, on the
                -- cursor.row line. Drawn whenever the row is on
                -- screen even if the focused-screen highlight is
                -- elsewhere -- a code editor really needs the caret
                -- visible.
                if row == n._row then
                    local prefix = (n._lines[row] or ""):sub(1, n._col - 1)
                    local cx = code_x + theme.text_width(prefix)
                    d.fill_rect(cx, ly, 2, fh, cur_color)
                end
            end

        end,

        on_key = function(n, key)
            ensure_state(n)
            local r = node.handler("text_editor")._edit_key(n, key)
            -- Any key may have moved the cursor or changed the prefix
            -- being typed; recompute the completion strip and tell the
            -- screen so it can rebuild (the strip is a separate node).
            local had = n._completions and #n._completions or 0
            if n._keep_comp then
                n._keep_comp = nil
            else
                update_completions(n)
            end
            if n._on_change and (had > 0 or #n._completions > 0 or r) then
                n._on_change()
            end
            return r
        end,

        _edit_key = function(n, key)
            local s   = key.special
            local c   = key.character
            local lines = n._lines

            -- Cursor moves end the current "typing run" so the next
            -- character insert starts a fresh undo step instead of
            -- merging into the previous one. Otherwise typing
            -- "hello", arrowing left, and typing "world" would all
            -- live in the same undo entry.
            if s == "UP" or s == "DOWN" or s == "LEFT" or s == "RIGHT" then
                n._undo_last_kind = nil
            end
            -- Keyword completion (.lua buffers) ----------------------
            local comps = n._completions or {}
            if key.alt and #comps > 0 and (s == "LEFT" or s == "RIGHT") then
                local d = (s == "LEFT") and -1 or 1
                n._comp_idx = math.max(1, math.min(#comps, n._comp_idx + d))
                n._keep_comp = true
                return "handled"
            end
            if c == " " and not key.alt and #comps > 0 and n._comp_idx > 0 then
                push_undo(n, "complete")
                local kw  = comps[n._comp_idx]
                local cur = lines[n._row]
                local start = n._col - #(n._prefix or "")
                lines[n._row] = cur:sub(1, start - 1) .. kw .. " " .. cur:sub(n._col)
                n._col = start + #kw + 1
                n._dirty = true
                return "handled"
            end
            if c == " " and key.alt then
                -- Literal space even while a completion is offered.
                push_undo(n, "insert")
                local cur = lines[n._row]
                lines[n._row] = cur:sub(1, n._col - 1) .. " " .. cur:sub(n._col)
                n._col = n._col + 1
                n._dirty = true
                return "handled"
            end

            if s == "HOME" then
                n._undo_last_kind = nil
                n._col = 1
                return "handled"
            elseif s == "END" then
                n._undo_last_kind = nil
                n._col = #lines[n._row] + 1
                return "handled"
            end

            -- Navigation -----------------------------------------------
            if s == "UP" then
                if n._row > 1 then
                    n._row = n._row - 1
                    n._col = math.min(n._col, #lines[n._row] + 1)
                end
                return "handled"
            elseif s == "DOWN" then
                if n._row < #lines then
                    n._row = n._row + 1
                    n._col = math.min(n._col, #lines[n._row] + 1)
                end
                return "handled"
            elseif s == "LEFT" then
                if n._col > 1 then
                    n._col = n._col - 1
                elseif n._row > 1 then
                    n._row = n._row - 1
                    n._col = #lines[n._row] + 1
                end
                return "handled"
            elseif s == "RIGHT" then
                if n._col <= #lines[n._row] then
                    n._col = n._col + 1
                elseif n._row < #lines then
                    n._row = n._row + 1
                    n._col = 1
                end
                return "handled"
            end

            -- Editing --------------------------------------------------
            if s == "ENTER" then
                push_undo(n, "newline")
                local cur  = lines[n._row]
                local left = cur:sub(1, n._col - 1)
                local right = cur:sub(n._col)
                lines[n._row] = left
                table.insert(lines, n._row + 1, right)
                n._row = n._row + 1
                n._col = 1
                n._dirty = true
                return "handled"
            elseif s == "BACKSPACE" then
                if n._col > 1 then
                    push_undo(n, "delete")
                    local cur = lines[n._row]
                    lines[n._row] = cur:sub(1, n._col - 2) .. cur:sub(n._col)
                    n._col = n._col - 1
                    n._dirty = true
                elseif n._row > 1 then
                    push_undo(n, "delete")
                    local prev = lines[n._row - 1]
                    n._col = #prev + 1
                    lines[n._row - 1] = prev .. lines[n._row]
                    table.remove(lines, n._row)
                    n._row = n._row - 1
                    n._dirty = true
                else
                    -- At buffer start with nothing left to delete --
                    -- the BACKSPACE key (the only "back" signal on
                    -- the T-Deck; there is no Esc) doubles as quit.
                    -- For a dirty buffer, push a confirm dialog so
                    -- the user can decide whether to discard their
                    -- edits; clean buffer pops straight out.
                    return close_editor(n)
                end
                return "handled"
            elseif s == "DELETE" then
                local cur = lines[n._row]
                if n._col <= #cur then
                    push_undo(n, "delete")
                    lines[n._row] = cur:sub(1, n._col - 1) .. cur:sub(n._col + 1)
                    n._dirty = true
                elseif n._row < #lines then
                    push_undo(n, "delete")
                    lines[n._row] = cur .. lines[n._row + 1]
                    table.remove(lines, n._row + 1)
                    n._dirty = true
                end
                return "handled"
            end

            -- Alt+S / Alt+O / Alt+N / Alt+Z: shortcut dispatch.
            -- The focus system swallows non-arrow keys when in
            -- editing mode (see focus.handle_key), so the screen's
            -- handle_key never sees these. We handle them inline
            -- by calling callbacks the screen attaches to the node,
            -- with the exception of undo which is purely node-local
            -- and doesn't need a screen-level hook.
            if key.alt and c then
                local lc = c:lower()
                if lc == "q" then
                    return close_editor(n)
                end
                if lc == "z" then
                    pop_undo(n)
                    return "handled"
                end
                if (lc == "s" or lc == "o" or lc == "n") and n._on_shortcut then
                    n._on_shortcut(lc)
                    return "handled"
                end
            end

            -- Plain character insert ----------------------------------
            -- Tab -> 4 spaces because the bitmap font has no real \t
            -- advance, and editing Lua at 4-space indents matches the
            -- rest of this codebase.
            if s == "TAB" then
                push_undo(n, "tab")
                local cur = lines[n._row]
                lines[n._row] = cur:sub(1, n._col - 1) .. "    " .. cur:sub(n._col)
                n._col = n._col + 4
                n._dirty = true
                return "handled"
            end

            if c and not key.alt then
                push_undo(n, "insert")
                local cur = lines[n._row]
                lines[n._row] = cur:sub(1, n._col - 1) .. c .. cur:sub(n._col)
                n._col = n._col + 1
                n._dirty = true
                return "handled"
            end

            return nil
        end,
    })
end

-- ---------------------------------------------------------------------------
-- completion_strip node — horizontally-scrolling pill list centred on
-- the selection. Drawn only when a .lua buffer has active completions.
-- ---------------------------------------------------------------------------

if not node.handler("completion_strip") then
    node.register("completion_strip", {
        measure = function(n, max_w, max_h)
            theme.set_font("small")
            return max_w, theme.font_height() + 8
        end,

        draw = function(n, d, x, y, w, h)
            theme.set_font("small")
            local fh = theme.font_height()

            d.fill_rect(x, y, w, 1, theme.color("BORDER"))

            local items = n.items or {}
            local sel = n.selected or 1
            local pad, gap = 4, 4
            local cx = x + 4

            -- Keep the selected pill roughly centred; walk backwards
            -- from it while we have budget, then draw forward.
            local budget_left = math.floor(w / 2) - 4
            local start, used = sel, 0
            while start > 1 do
                local tw = theme.text_width(items[start - 1]) + pad * 2 + gap
                if used + tw > budget_left then break end
                used = used + tw
                start = start - 1
            end

            local py = y + 4
            for i = start, #items do
                local label = items[i]
                local tw = theme.text_width(label)
                local pw = tw + pad * 2
                if cx + pw > x + w then break end

                if i == sel then
                    require("ezui.dl").box(d, cx, py, pw, fh + 2, 1, theme.color("ACCENT"))
                    d.draw_text(cx + pad, py + 1, label, theme.color("ACCENT_INK"))
                else
                    d.draw_text(cx + pad, py + 1, label, theme.color("TEXT_SEC"))
                end
                cx = cx + pw + gap
            end
        end,
    })
end

-- ---------------------------------------------------------------------------
-- Screen
-- ---------------------------------------------------------------------------

function Editor.initial_state(opts)
    if type(opts) == "string" then opts = { path = opts } end
    opts = opts or {}
    return {
        path     = opts.path or nil,
        boot_buf = opts.text or nil,
        status   = nil,
    }
end

--- Push the editor for `path` (nil = empty, unnamed buffer).
function Editor.open(path)
    local screen_mod = require("ezui.screen")
    screen_mod.push(screen_mod.create(Editor, Editor.initial_state(path)))
end

local function basename(path)
    return (path or ""):match("([^/]+)$") or path or "untitled"
end

function Editor:_status()
    local n = self._editor_node
    if not n then return "" end
    local mark = n._dirty and "*" or " "
    local p    = self._state.path and basename(self._state.path) or "(unsaved)"
    return string.format("%s %s  L%d C%d", mark, p, n._row or 1, n._col or 1)
end

local function split_lines(data)
    -- Tolerate \r\n + \r line endings -- normalise to \n first.
    data = data:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    for line in (data .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = line
    end
    if #lines == 0 then lines = { "" } end
    return lines
end

-- Replace the buffer with `lines`. A new buffer is a hard cut: undo
-- must not step back into the previous file's history.
local function reset_buffer(n, lines, path)
    n._lines = lines
    n._row, n._col = 1, 1
    n._scroll_row = 0
    n._dirty = false
    n._undo = {}
    n._undo_last_kind = nil
    n._highlight = is_lua_path(path)
    n._completions, n._comp_idx, n._prefix = {}, 0, ""
end

function Editor:_load(path)
    self._state.path = path
    local data
    if ez.storage.exists(path) then
        data = ez.storage.read_file(path)
        if not data then
            self._state.status = "Could not read " .. basename(path)
        else
            self._state.status = nil
        end
    else
        -- Opening a path that does not exist yet starts an empty
        -- buffer; Save creates the file.
        self._state.status = "New file (created on save)"
    end
    if self._editor_node then
        reset_buffer(self._editor_node, split_lines(data or ""), path)
    end
    self:set_state({})
end

function Editor:_save(path)
    local n = self._editor_node
    if not n then return end
    local dir = path:match("^(.-)/[^/]+$")
    if dir and #dir > 0 and not ez.storage.exists(dir) then
        ez.storage.mkdir(dir)
    end
    local ok = ez.storage.write_file(path, table.concat(n._lines, "\n"))
    if ok then
        self._state.path = path
        n._dirty = false
        n._highlight = is_lua_path(path)
        self._state.status = "Saved " .. basename(path)
    else
        self._state.status = "Save failed: " .. path
    end
    self:set_state({})
end

-- Compile and run the buffer as Lua in the main state (no sandbox: the
-- script has the same API as any built-in module, so only run code you
-- trust). print() output, the return value or the error goes to the
-- status line.
function Editor:_run()
    local n = self._editor_node
    if not n then return end
    local chunk, err = load(table.concat(n._lines, "\n"),
        "@" .. (self._state.path or "editor"), "t")
    local status
    if not chunk then
        status = "Parse: " .. tostring(err)
    else
        local captured = {}
        local orig_print = _G.print
        _G.print = function(...)
            local parts = {}
            for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end
            captured[#captured + 1] = table.concat(parts, " ")
        end
        local ok, result = pcall(chunk)
        _G.print = orig_print
        if not ok then
            status = "Error: " .. tostring(result)
        elseif #captured > 0 then
            status = "Out: " .. table.concat(captured, "; ")
        elseif result ~= nil then
            status = "-> " .. tostring(result)
        else
            status = "ok"
        end
    end
    -- Printable ASCII only: the bitmap fonts draw nothing else.
    self._state.status = status:gsub("[^\32-\126]", "?"):sub(1, 120)
    self:set_state({})
end

function Editor:on_exit()
    focus.exit_edit()
    if self._touch_subs then
        for _, id in ipairs(self._touch_subs) do
            ez.bus.unsubscribe(id)
        end
        self._touch_subs = nil
    end
end

-- Translate a screen-space touch into a (row, col) inside the
-- editor's buffer. Returns nil if the touch landed outside the editor
-- area (title bar, hint line, or off the right edge of code).
local function touch_to_cursor(n, screen_x, screen_y)
    if not n._draw_x or not n._draw_fh then return nil end
    local fh = n._draw_fh
    local code_x = n._draw_x + LINE_NUMBER_W + PAD_X
    local code_top = n._draw_y + PAD_Y
    local code_bottom = n._draw_y + n._draw_h
    if screen_y < code_top or screen_y >= code_bottom then return nil end

    local rel_y = screen_y - code_top
    local row_in_view = math.floor(rel_y / fh)
    local row = (n._scroll_row or 0) + row_in_view + 1
    if row < 1 then row = 1 end
    if row > #n._lines then row = #n._lines end

    local line = n._lines[row] or ""
    -- Pixel x relative to the start of code text. Walk the line
    -- character-by-character finding the byte offset whose accumulated
    -- width is closest to the tapped x.
    local target_px = screen_x - code_x
    if target_px < 0 then return row, 1 end
    theme.set_font("small")
    local best_col = 1
    for i = 1, #line do
        local sub_w = theme.text_width(line:sub(1, i))
        if sub_w < target_px then
            best_col = i + 1
        else
            -- Choose the closer of [i] and [i+1].
            local prev_w = theme.text_width(line:sub(1, i - 1))
            if (target_px - prev_w) < (sub_w - target_px) then
                best_col = i
            else
                best_col = i + 1
            end
            break
        end
    end
    if best_col > #line + 1 then best_col = #line + 1 end
    if best_col < 1 then best_col = 1 end
    return row, best_col
end

function Editor:on_enter()
    -- Materialise the editor node lazily so we keep its buffer across
    -- rebuilds. The node lives on `self`, not in build()'s tree, so
    -- a set_state-triggered rebuild reuses the same object.
    if not self._editor_node then
        self._editor_node = {
            type = "text_editor",
            grow = 1,
        }
        ensure_state(self._editor_node)
        local scr = self
        self._editor_node._on_change = function() scr:set_state({}) end
        -- Hook the editor's Alt+S / Alt+O / Alt+N dispatch back to
        -- the screen. Done here so the prompt callbacks see the
        -- screen instance via upvalue capture.
        local me = self
        self._editor_node._on_shortcut = function(letter)
            if letter == "s" then
                local path = me._state.path or "/sd/scripts/untitled.lua"
                dialog.prompt({
                    title       = "Save as",
                    message     = "Path",
                    value       = path,
                    placeholder = "/sd/scripts/foo.lua",
                }, function(p)
                    if p and p ~= "" then me:_save(p) end
                end)
            elseif letter == "o" then
                dialog.prompt({
                    title       = "Open",
                    message     = "Path",
                    value       = me._state.path or "/sd/scripts/",
                    placeholder = "/sd/scripts/foo.lua",
                }, function(p)
                    if p and p ~= "" then me:_load(p) end
                end)
            elseif letter == "n" then
                me._state.path = nil
                me._state.status = nil
                reset_buffer(me._editor_node, { "" }, nil)
                me:set_state({})
            end
        end
    end
    -- Force focus into edit mode so plain character keys reach the
    -- text_editor node's on_key (without this, focus.handle_key only
    -- forwards UP/DOWN/LEFT/RIGHT to the focused widget and characters
    -- fall through to scrolling / screen.handle_key).
    focus.enter_edit()

    -- Touch support: tap a line to jump the cursor there. We resolve
    -- the down position to a (row, col) using the editor node's
    -- recorded layout rect, then move the cursor.
    self._touch_subs = self._touch_subs or {}
    if #self._touch_subs == 0 then
        local me = self
        table.insert(self._touch_subs,
            ez.bus.subscribe("touch/down", function(_, data)
                if type(data) ~= "table" then return end
                local ti = require("ezui.touch_input")
                if ti.blocked(me) then return end
                local n = me._editor_node
                if not n then return end
                local row, col = touch_to_cursor(n, data.x, data.y)
                if not row then return end
                n._row = row
                n._col = col
                me:set_state({})
            end))
    end
    -- Load the initial buffer once; on_enter also runs when a dialog
    -- (Save as, Alt+M menu) is popped and must not reload the file.
    if not self._loaded then
        self._loaded = true
        if self._state.boot_buf and not self._state.path then
            reset_buffer(self._editor_node, split_lines(self._state.boot_buf), nil)
            self._state.boot_buf = nil
        elseif self._state.path then
            self:_load(self._state.path)
        end
    end
end

function Editor:build(state)
    local n = self._editor_node
    local items = {
        ui.title_bar(self:_status(), { back = true }),
        n,
    }
    if n and n._completions and #n._completions > 0 then
        items[#items + 1] = {
            type     = "completion_strip",
            items    = n._completions,
            selected = n._comp_idx,
        }
    end
    if state.status then
        items[#items + 1] = ui.padding({ 2, 6, 3, 6 }, ui.text_widget(
            state.status, { font = "small", color = "TEXT_SEC", wrap = true }))
    end
    -- Hints that do not fit move into the Alt+M menu.
    items[#items + 1] = ui.hint_bar({ { "Alt+S", "save" }, { "Alt+O", "open" },
        { "Alt+N", "new" }, { "Alt+Z", "undo" }, { "Alt+Q", "quit" } })
    return ui.vbox({ gap = 0, bg = "BG" }, items)
end

-- Alt+M actions. Run is offered for .lua buffers only so a text file is
-- never compiled as code.
function Editor:menu()
    local n = self._editor_node
    local function act(letter)
        return function() if n and n._on_shortcut then n._on_shortcut(letter) end end
    end
    local items = {
        { title = "Save", key = "Alt+S",
          subtitle = (n and n._dirty) and "Unsaved changes" or "No changes",
          on_press = act("s") },
        { title = "Open", key = "Alt+O", on_press = act("o") },
        { title = "New", key = "Alt+N", on_press = act("n") },
        { title = "Undo", key = "Alt+Z", on_press = function()
            if n then pop_undo(n); self:set_state({}) end
        end },
    }
    if n and n._highlight then
        items[#items + 1] = { title = "Run", subtitle = "Run the buffer as Lua",
            on_press = function() self:_run() end }
    end
    items[#items + 1] = { title = "Quit", key = "Alt+Q", on_press = function()
        if n and close_editor(n) == "pop" then require("ezui.screen").pop() end
    end }
    return items
end

function Editor:handle_key(key)
    -- In editing mode focus.handle_key routes every key to the
    -- text_editor node; this only sees keys the node released, e.g.
    -- BACKSPACE at the start of a clean buffer ("pop" from the node).
    return nil
end

return Editor
