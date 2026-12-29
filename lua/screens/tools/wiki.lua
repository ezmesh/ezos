-- Offline reference browser: title search over a .ezwiki index on SD
-- (format in util.wiki_index). Typing a prefix runs a binary search on
-- the index file; picking a title opens that article's byte range of the
-- body file in the Reader. Nothing but the visible results is in RAM.
local ui = require('ezui')
local screen = require('ezui.screen')
local wi = require('util.wiki_index')

local Wiki = { title = 'Wiki', text_entry = true }

local MAX_RESULTS = 20
local DEBOUNCE_MS = 150

function Wiki:read(offset, length)
    return ez.storage.read_bytes(self._state.path, offset, length)
end

function Wiki:on_enter()
    if self.header or self._state.error then return end
    local path = self._state.path
    if type(path) ~= 'string' then
        self:set_state({ error = 'No wiki selected. Open a .ezwiki file from Files.' }); return
    end
    self.title = (path:match('([^/]+)%.ezwiki$') or 'Wiki'):gsub('[^\32-\126]', '?')
    local header, err = wi.parse_header(self:read(0, wi.REC))
    if not header then self:set_state({ error = err }); return end
    self.header = header
    self.body_path = (path:match('^(.*/)') or '') .. header.body
    self:run('')
    local focus = require('ezui.focus')
    if #focus.chain > 0 then
        focus.index = 1
        focus._update_marks()
        focus.enter_edit()
    end
end

function Wiki:run(q)
    self._state.ran = q
    local list, more = wi.search(function(o, n) return self:read(o, n) end,
        self.header.count, q, MAX_RESULTS)
    if not list then self:set_state({ error = more }); return end
    self:set_state({ results = list, more = more })
end

-- Debounced search: runs once the query has been stable for DEBOUNCE_MS.
-- update() only runs while this screen is on top.
function Wiki:update()
    local s = self._state
    if not self.header or s.query == nil or s.query == s.ran then return end
    if ez.system.millis() - (s.typed_ms or 0) >= DEBOUNCE_MS then self:run(s.query) end
end

function Wiki:open(e)
    require('screens.tools.reader').open(self.body_path, {
        start = e.offset, stop = e.offset + e.length, md = true, name = e.title })
end

function Wiki:build(state)
    local items = {}
    items[#items + 1] = ui.padding({4, 6, 2, 6}, ui.text_input({
        value = state.query or '',
        placeholder = 'Title starts with...',
        on_change = function(v)
            state.query = v
            state.typed_ms = ez.system.millis()
        end,
        -- Enter leaves the text field and moves focus to the first title,
        -- so Up/Down then walk the list and Enter opens one.
        on_submit = function(v)
            if self.header and v ~= state.ran then self:run(v) end
            local focus = require('ezui.focus')
            if #focus.chain > 1 then
                focus.index = 2
                focus._update_marks()
                screen.invalidate()
            end
        end,
        on_empty_backspace = function() screen.pop(); return 'handled' end,
    }))
    local body = {}
    if state.error then
        body[1] = ui.paragraph(state.error, { color = 'MUTED' })
    elseif state.results and #state.results == 0 then
        body[1] = ui.paragraph('No titles match.', { color = 'MUTED' })
    else
        for _, e in ipairs(state.results or {}) do
            body[#body + 1] = ui.list_item({ title = e.title,
                on_press = function() self:open(e) end })
        end
        if state.more then
            body[#body + 1] = ui.list_item({ title = 'More...',
                subtitle = 'Type more of the title', disabled = true })
        end
    end
    items[#items + 1] = ui.scroll({ grow = 1 },
        ui.padding({2, 4, 2, 4}, ui.vbox({ gap = 0 }, body)))
    items[#items + 1] = ui.hint_bar({{'enter', 'list/open'}, {'ud', 'pick'}, {'back', 'back'}})
    return ui.vbox({ gap = 0, bg = 'BG' }, items)
end

function Wiki:handle_key(key)
    if key.special == 'BACKSPACE' then
        if require('ezui.focus').editing then return nil end
        return 'pop'
    end
    if key.special == 'ESCAPE' then return 'pop' end
    return nil
end

function Wiki.open_path(path)
    screen.push(screen.create(Wiki, { path = path, query = '' }))
end

return Wiki
