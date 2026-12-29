-- Reading order of the on-device manual.
--
-- lua/docs/manual/toc.json lists the manual pages in groups, in the order
-- a reader should meet them. The docs website builds its sidebar from the
-- same file (tools/manual_toc.py), so both show one table of contents.
-- This module turns the decoded file plus the pages that are embedded in
-- this firmware into the sections of the Help list. Pure: no ez.* calls,
-- so the host test tools/tests/manual_toc.lua can run it.

local M = {}

-- Title of the section for embedded pages the TOC does not name. The
-- docs build refuses such a page, so this only shows on a firmware built
-- with a stale or unreadable TOC; the pages stay reachable either way.
M.OTHER_TITLE = "More pages"

--- Group embedded manual pages into Help sections.
--- A TOC entry that is not embedded (a web-only or generated page) is left
--- out, and so is a group with no embedded page.
--- @function sections(toc, paths, title_of)
--- @param toc table|nil  decoded toc.json: { groups = { { title, pages = { "messages", "settings/power", ... } }, ... } }
--- @param paths table  embedded doc paths, e.g. "@manual/messages.md"
--- @param title_of function  maps a doc path to the row label
--- @return table  list of { title = string, rows = { { label, path }, ... } }
function M.sections(toc, paths, title_of)
    local embedded, used = {}, {}
    for _, p in ipairs(paths) do
        if p:sub(1, 8) == "@manual/" and p:sub(-3) == ".md" then
            embedded[p] = true
        end
    end

    local out = {}
    local groups = type(toc) == "table" and type(toc.groups) == "table" and toc.groups or {}
    for _, group in ipairs(groups) do
        local rows = {}
        for _, id in ipairs(type(group.pages) == "table" and group.pages or {}) do
            local path = "@manual/" .. tostring(id) .. ".md"
            if embedded[path] and not used[path] then
                used[path] = true
                rows[#rows + 1] = { label = title_of(path), path = path }
            end
        end
        if #rows > 0 then
            out[#out + 1] = { title = tostring(group.title or ""), rows = rows }
        end
    end

    local rest = {}
    for p in pairs(embedded) do
        if not used[p] then rest[#rest + 1] = { label = title_of(p), path = p } end
    end
    if #rest > 0 then
        table.sort(rest, function(a, b) return a.label:lower() < b.label:lower() end)
        out[#out + 1] = { title = M.OTHER_TITLE, rows = rest }
    end
    return out
end

return M
