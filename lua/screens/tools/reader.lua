-- SD text / Markdown reader. Keeps one section (at most util.reader_text
-- CHUNK bytes, cut at a line break) in RAM, so file size is unbounded.
-- Positions are byte offsets plus the scroll inside the section; they are
-- saved per file in the NVS pref `reader_pos` (JSON, 8 newest files).
-- Opened with `start`/`stop` (the offline wiki does this), only that byte
-- range of the file is shown and its position is saved as "path#start".
local ui = require('ezui')
local screen = require('ezui.screen')
local rt = require('util.reader_text')

local Reader = { title = 'Reader' }
local CHUNK = rt.CHUNK
local BOTTOM = 1000000   -- scroll offset clamped by layout to the section end

local function positions()
    local ok, value = pcall(ez.storage.json_decode,
        ez.storage.get_pref('reader_pos', '[]'))
    return ok and type(value) == 'table' and value or {}
end

local function size_def()
    return rt.SIZES[rt.size_index(ez.storage.get_pref('reader_size', 'normal'))]
end

function Reader:save()
    if not self.loaded then return end
    local rows = rt.remember(positions(), self.key, self.offset,
        self.body and self.body.scroll_offset or 0)
    if not ez.storage.set_pref('reader_pos', ez.storage.json_encode(rows)) then
        self.save_error = true
    end
end

-- Load the section starting at `offset`; `scroll` is the pixel offset to
-- restore inside it (BOTTOM for "end of section"). `limit`, when given,
-- is the exact section length (used when paging back, so the previous
-- section ends where the current one starts instead of overlapping it).
function Reader:load(offset, scroll, limit)
    local data = ''
    if self.size > offset then
        data = ez.storage.read_bytes(self._state.path, offset,
            limit or math.min(CHUNK, self.size - offset))
        if not data then self:set_state({ error = 'Could not read file' }); return end
        local skip = rt.skip_partial(data)
        offset, data = offset + skip, data:sub(skip + 1)
        if not limit then
            data = data:sub(1, rt.cut(data, offset + #data >= self.size))
        end
    end
    self.offset, self.next_offset, self.loaded = offset, offset + #data, true
    self.restore = scroll or 0
    self:set_state({ text = rt.sanitize(data), error = false })
    -- The rebuild copies the old scroll offset onto the new body (ezui
    -- keeps scroll state across rebuilds); apply this section's own.
    self.body.scroll_offset = self.restore
end

function Reader:prev_offset()
    local base = self.base
    if self.offset <= base then return nil end
    local start = math.max(base, self.offset - CHUNK)
    local window = ez.storage.read_bytes(self._state.path, start, self.offset - start)
    if not window then return base end
    return base + rt.prev_start(window, start - base)
end

function Reader:on_enter()
    if self.loaded then return end
    local st = self._state
    if type(st.path) ~= 'string' then
        self:set_state({ error = 'No file selected' }); return
    end
    self.title = rt.sanitize(st.name or st.path:match('[^/]+$') or 'Reader')
    self.size = ez.storage.file_size(st.path)
    if not self.size or self.size < 0 then
        self:set_state({ error = 'File unavailable' }); return
    end
    self.base, self.key = 0, st.path
    if st.start then
        self.base = math.max(0, math.min(st.start, self.size))
        self.size = math.max(self.base, math.min(st.stop or self.size, self.size))
        self.key = st.path .. '#' .. self.base
    end
    local offset, scroll = rt.find_position(positions(), self.key)
    if offset < self.base then offset, scroll = self.base, 0 end
    self:load(math.max(self.base, rt.clamp(offset, self.size)), scroll)
end

function Reader:build(state)
    local content = state.error or state.text or 'Loading...'
    local sz = size_def()
    self.line_h = sz.line
    if not state.path then
        return ui.vbox({gap = 0}, {
            ui.empty_state({ icon = 'file_text', title = state.error or 'No file selected',
                body = 'Open a text file from Files.', grow = 1 }),
            ui.hint_bar({{'back', 'back'}}),
        })
    end
    local md = state.md or (state.path or ''):lower():match('%.md$')
    self.body = ui.scroll({ grow = 1, id = 'reader_body' },
        ui.padding({4, 8, 4, 8}, md and ui.markdown(content, { font = sz.font })
            or ui.text_widget(content, { wrap = true, font = sz.font })))
    self.body.scroll_offset = self.restore or 0
    return ui.vbox({gap = 0}, {
        self.body,
        ui.text_widget(string.format('%d%%  %s%s',
            rt.percent((self.offset or 0) - (self.base or 0),
                (self.size or 0) - (self.base or 0)), sz.label,
            self.save_error and '  (position not saved)' or ''), {font = 'ark12'}),
        ui.hint_bar({{'ud', 'line'}, {'lr', 'page'}, {'Z', 'size'}, {'back', 'back'}}),
    })
end

-- Scroll by `delta` pixels, moving to the neighbouring section when the
-- current one is already at its top or bottom.
function Reader:scroll_by(delta)
    local b = self.body
    -- A section rebuilt since the last frame has no geometry yet; ignore
    -- the key rather than treating the unmeasured body as already at its edge.
    if not b._view_h or not b._content_h then return end
    local cur = b.scroll_offset or 0
    local max = math.max(0, b._content_h - b._view_h)
    if delta > 0 and cur >= max then
        if self.next_offset < self.size then
            self:load(self.next_offset, 0); self:save()
        end
    elseif delta < 0 and cur <= 0 then
        local p = self:prev_offset()
        if p then self:load(p, BOTTOM, self.offset - p); self:save() end
    else
        b.scroll_offset = math.max(0, math.min(max, cur + delta))
        screen.invalidate()
    end
end

function Reader:handle_key(key)
    if key.special == 'BACKSPACE' or key.special == 'ESCAPE' then return 'pop' end
    if not self.loaded then return 'handled' end
    local k, c = key.special, key.character
    local page = math.max(self.line_h, (self.body._view_h or 160) - self.line_h)
    if k == 'UP' then self:scroll_by(-self.line_h)
    elseif k == 'DOWN' then self:scroll_by(self.line_h)
    elseif k == 'LEFT' then self:scroll_by(-page)
    elseif k == 'RIGHT' or k == 'ENTER' or c == ' ' then self:scroll_by(page)
    elseif c == 'z' or c == 'Z' then
        local i = rt.size_index(size_def().id) % #rt.SIZES + 1
        ez.storage.set_pref('reader_size', rt.SIZES[i].id)
        self:set_state({})
        self.body.scroll_offset = 0
    else
        return nil
    end
    return 'handled'
end

-- UI restore hooks (services.ui_restore, issue #384): the section
-- and the scroll offset inside it. on_enter already loaded the last
-- position saved to reader_pos; this replaces it with the newer one.
function Reader.save_state(inst)
    if not inst.loaded then return nil end
    return { offset = inst.offset, scroll = inst.body and inst.body.scroll_offset or 0 }
end

function Reader.restore_state(inst, t)
    if not inst.loaded or type(t.offset) ~= "number" then return end
    local off = math.max(inst.base, rt.clamp(t.offset, inst.size))
    inst:load(off, tonumber(t.scroll) or 0)
end

function Reader:on_exit() self:save() end

--- Open `path`. `opts` (optional): start/stop byte range, md (render as
--- Markdown), name (title shown instead of the file name).
function Reader.open(path, opts)
    local st = {path = path}
    for k, v in pairs(opts or {}) do st[k] = v end
    screen.push(screen.create(Reader, st))
end

-- Actions sheet (Alt+M or the top bar "more" icon).
function Reader:menu()
    local me = self
    return {
        { title = 'Text size', subtitle = size_def().id, key = 'z',
          on_press = function() me:handle_key({ character = 'z' }) end },
    }
end

return Reader
