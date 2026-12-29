--- Mentions in the MeshCore `@[Name]` format. Pure Lua, no ez.* calls.
---
--- MeshCore companion apps insert a mention as `@[` + display name + `]`.
--- The name may contain spaces; it ends at the first `]`. An `@[` with no
--- closing bracket (or an empty `@[]`) is ordinary text, not a mention.
--- Names are compared case-insensitively after trimming surrounding
--- spaces, because peers type them by hand as often as they pick them.
---
--- The same parser drives the chat bubble highlight, the bubble context
--- menu and the notification mention check in boot.lua, so a message
--- that is highlighted as mentioning you is also the one that counts as a
--- mention for "Mentions only" channels and the DND exemption.

local M = {}

-- Longest name accepted inside the brackets. MeshCore node names are at
-- most 32 bytes; a little slack covers multi-byte characters.
M.MAX_NAME = 48

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Normalised form of a name for comparisons (trimmed, lower case).
--- Returns nil for nil / empty input.
--- @function norm(name)
function M.norm(name)
    if type(name) ~= "string" then return nil end
    local t = trim(name)
    if t == "" then return nil end
    return t:lower()
end

--- Find every mention in `text`. Returns a list of
--- `{ name = "Name", s = start_byte, e = end_byte }` where s..e covers
--- the whole `@[Name]` token in `text`. Unclosed or empty brackets and
--- names longer than MAX_NAME are skipped (left as text).
--- @function parse(text)
function M.parse(text)
    local out = {}
    if type(text) ~= "string" or text == "" then return out end
    local pos = 1
    while true do
        local s = text:find("@[", pos, true)
        if not s then break end
        local close = text:find("]", s + 2, true)
        if not close then break end            -- unclosed: rest is text
        local raw = text:sub(s + 2, close - 1)
        local name = trim(raw)
        -- A nested "@[" means this one was never closed; restart there.
        local nested = raw:find("@[", 1, true)
        if nested then
            pos = s + 1 + nested
        elseif name ~= "" and #raw <= M.MAX_NAME then
            out[#out + 1] = { name = name, s = s, e = close }
            pos = close + 1
        else
            pos = s + 2
        end
    end
    return out
end

--- Distinct mentioned names in order of first appearance (case-folded
--- duplicates dropped, first spelling kept).
--- @function names(text)
function M.names(text)
    local seen, out = {}, {}
    for _, m in ipairs(M.parse(text)) do
        local k = m.name:lower()
        if not seen[k] then seen[k] = true; out[#out + 1] = m.name end
    end
    return out
end

--- True when `text` contains `@[name]` for the given name
--- (case-insensitive). False for an empty / nil name.
--- @function mentions_name(text, name)
function M.mentions_name(text, name)
    local want = M.norm(name)
    if not want then return false end
    for _, m in ipairs(M.parse(text)) do
        if m.name:lower() == want then return true end
    end
    return false
end

--- Text as it is shown in a bubble: every `@[Name]` becomes `@Name`.
--- Returns the display string and a list of spans
--- `{ s, e, name }` (byte offsets into the display string).
--- @function display(text)
function M.display(text)
    if type(text) ~= "string" then return "", {} end
    local found = M.parse(text)
    if #found == 0 then return text, {} end
    local parts, spans = {}, {}
    local pos, len = 1, 0
    for _, m in ipairs(found) do
        local before = text:sub(pos, m.s - 1)
        parts[#parts + 1] = before
        len = len + #before
        local shown = "@" .. m.name
        parts[#parts + 1] = shown
        spans[#spans + 1] = { s = len + 1, e = len + #shown, name = m.name }
        len = len + #shown
        pos = m.e + 1
    end
    parts[#parts + 1] = text:sub(pos)
    return table.concat(parts), spans
end

--- Split a wrapped display line into coloured segments. `line` starts at
--- byte `line_start` of the display string the spans refer to.
--- Returns a list of `{ text, name? }`; segments with `name` are (part
--- of) a mention. A mention broken across two lines yields a mention
--- segment on each.
--- @function segments(line, line_start, spans)
function M.segments(line, line_start, spans)
    local out = {}
    local line_end = line_start + #line - 1
    local pos = line_start
    for _, sp in ipairs(spans or {}) do
        if sp.e >= pos and sp.s <= line_end then
            local s = math.max(sp.s, pos)
            local e = math.min(sp.e, line_end)
            if s > pos then
                out[#out + 1] = { text = line:sub(pos - line_start + 1, s - line_start) }
            end
            out[#out + 1] = { text = line:sub(s - line_start + 1, e - line_start + 1),
                              name = sp.name }
            pos = e + 1
        end
    end
    if pos <= line_end then
        out[#out + 1] = { text = line:sub(pos - line_start + 1) }
    end
    return out
end

--- Index of the most recent message before `before` in `msgs` that was
--- sent by `name`. `sender_of(msg)` returns the display name of a
--- message's sender (the caller knows how DMs and channels name senders).
--- Returns nil when there is none.
--- @function find_previous(msgs, before, name, sender_of)
function M.find_previous(msgs, before, name, sender_of)
    local want = M.norm(name)
    if not want or type(msgs) ~= "table" then return nil end
    for i = math.min((before or (#msgs + 1)) - 1, #msgs), 1, -1 do
        local who = sender_of(msgs[i])
        if M.norm(who) == want then return i end
    end
    return nil
end

return M
