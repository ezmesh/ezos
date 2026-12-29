-- ezui.text: Text measurement, word wrapping, and truncation
-- Works with the C++ display.text_width() for pixel-accurate layout.

local text = {}

-- Characters are stepped with util.charset.next_boundary so a UTF-8
-- sequence or an emoji cluster (with its skin tone / ZWJ joins) is never
-- split across lines or by truncation.
local next_boundary = require("util.charset").next_boundary

--- Wrap text to fit within max_width pixels.
--- Returns a list of lines (strings).
--- Uses word-break with character-break fallback for long words.
--- @function wrap(str, max_width)
function text.wrap(str, max_width)
    if not str or str == "" then return { "" } end

    local tw = ez.display.text_width
    if not str:find("\n", 1, true) and tw(str) <= max_width then return { str } end

    local lines = {}
    -- Split on existing newlines first
    for segment in str:gmatch("([^\n]*)\n?") do
        if segment == "" and #lines > 0 then
            -- Preserve blank lines from explicit newlines
            lines[#lines + 1] = ""
        else
            text._wrap_segment(segment, max_width, tw, lines)
        end
    end

    if #lines == 0 then lines[1] = "" end
    return lines
end

function text._wrap_segment(segment, max_width, tw, lines)
    if segment == "" then
        lines[#lines + 1] = ""
        return
    end
    if tw(segment) <= max_width then
        lines[#lines + 1] = segment
        return
    end

    local words = {}
    for word in segment:gmatch("%S+") do
        words[#words + 1] = word
    end

    local line = ""
    for _, word in ipairs(words) do
        if line == "" then
            -- First word on line - character-break if it's too long
            if tw(word) > max_width then
                text._char_break(word, max_width, tw, lines)
                line = ""
            else
                line = word
            end
        else
            local test = line .. " " .. word
            if tw(test) <= max_width then
                line = test
            else
                lines[#lines + 1] = line
                if tw(word) > max_width then
                    text._char_break(word, max_width, tw, lines)
                    line = ""
                else
                    line = word
                end
            end
        end
    end
    if line ~= "" then
        lines[#lines + 1] = line
    end
end

function text._char_break(word, max_width, tw, lines)
    local buf = ""
    local i = 1
    while i <= #word do
        local j = next_boundary(word, i)
        local ch = word:sub(i, j - 1)
        i = j
        local test = buf .. ch
        if tw(test) > max_width and buf ~= "" then
            lines[#lines + 1] = buf
            buf = ch
        else
            buf = test
        end
    end
    if buf ~= "" then
        lines[#lines + 1] = buf
    end
end

--- Truncate text to fit max_width pixels, adding ellipsis if needed.
--- @function truncate(str, max_width)
function text.truncate(str, max_width)
    if not str then return "" end
    local tw = ez.display.text_width
    if tw(str) <= max_width then return str end

    local ellipsis = ".."
    local ew = tw(ellipsis)
    local target = max_width - ew
    if target <= 0 then return ellipsis end

    local buf = ""
    local i = 1
    while i <= #str do
        local j = next_boundary(str, i)
        local test = buf .. str:sub(i, j - 1)
        i = j
        if tw(test) > target then
            return buf .. ellipsis
        end
        buf = test
    end
    return buf .. ellipsis
end

--- Count the number of lines text would wrap to at max_width
--- @function line_count(str, max_width)
function text.line_count(str, max_width)
    return #text.wrap(str, max_width)
end

return text
