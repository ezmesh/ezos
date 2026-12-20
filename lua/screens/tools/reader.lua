-- Bounded SD text reader. Chunk offsets are stable across font changes.
local ui = require('ezui')
local screen = require('ezui.screen')
local Reader = { title = 'Reader' }
local CHUNK = 2048
local function ascii(s)
    return (s:gsub('[^\32-\126\n\r\t]', '?'))
end
local function positions()
    local ok, value = pcall(ez.storage.json_decode,
        ez.storage.get_pref('reader_pos', '[]'))
    return ok and type(value) == 'table' and value or {}
end
function Reader:save()
    if not self.loaded then return end
    local rows = positions()
    local out = {{ path = self._state.path, offset = self.offset,
        scroll = self.body and self.body.scroll_offset or 0 }}
    for _, row in ipairs(rows) do
        if type(row) == 'table' and row.path ~= self._state.path and #out < 8 then
            out[#out + 1] = row
        end
    end
    local ok = ez.storage.set_pref('reader_pos', ez.storage.json_encode(out))
    if not ok then self.save_error = true end
end
function Reader:load(offset, scroll)
    local data = self.size == 0 and '' or ez.storage.read_bytes(self._state.path, offset, CHUNK)
    if not data then self:set_state({ error = 'Could not read file' }); return end
    self.offset, self.loaded = offset, true
    self.restore = scroll or 0
    self:set_state({ text = ascii(data), error = false })
end
function Reader:on_enter()
    if self.loaded then return end
    self.title = ascii(self._state.path:match('[^/]+$') or 'Reader')
    self.size = ez.storage.file_size(self._state.path)
    if not self.size or self.size < 0 then
        self:set_state({ error = 'File unavailable' }); return
    end
    local offset, scroll = 0, 0
    for _, row in ipairs(positions()) do
        if type(row) == 'table' and row.path == self._state.path then
            offset = tonumber(row.offset) or 0
            scroll = math.max(0, tonumber(row.scroll) or 0)
        end
    end
    offset = math.max(0, math.min(math.floor(offset / CHUNK) * CHUNK,
        math.floor(math.max(0, self.size - 1) / CHUNK) * CHUNK))
    self:load(offset, scroll)
end
function Reader:build(state)
    local content = state.error or state.text or 'Loading...'
    local md = state.path:lower():match('%.md$')
    self.body = ui.scroll({ grow = 1, id = 'reader_body' },
        ui.padding({4, 8, 4, 8}, md and ui.markdown(content)
            or ui.text_widget(content, {wrap = true, font = 'ark12'})))
    self.body.scroll_offset = self.restore or 0
    return ui.vbox({gap = 0}, {
        self.body,
        ui.text_widget(string.format('%d / %d%s', (self.offset or 0) // CHUNK + 1,
            math.max(1, math.ceil((self.size or 0) / CHUNK)),
            self.save_error and ' (position not saved)' or ''), {font = 'ark12'}),
        ui.hint_bar({{'ud', 'page'}, {'lr', 'section'}, {'back', 'back'}}),
    })
end
function Reader:handle_key(key)
    if key.special == 'BACKSPACE' or key.special == 'ESCAPE' then return 'pop' end
    if not self.loaded then return 'handled' end
    local k = key.special
    if k == 'LEFT' or k == 'RIGHT' then
        local next_offset = self.offset + (k == 'LEFT' and -CHUNK or CHUNK)
        if next_offset >= 0 and next_offset < self.size then
            self:load(next_offset)
            -- Screen rebuild preserves scroll state; explicitly reset it.
            self.body.scroll_offset = 0
            self:save()
        end
        return 'handled'
    elseif k == 'UP' or k == 'DOWN' or key.character == ' ' then
        self.body.scroll_offset = math.max(0, (self.body.scroll_offset or 0)
            + (k == 'UP' and -160 or 160))
        screen.invalidate()
        return 'handled'
    end
end
function Reader:on_exit() self:save() end
function Reader.open(path)
    screen.push(screen.create(Reader, {path = path}))
end
return Reader
