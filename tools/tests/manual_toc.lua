-- Host test: util.manual_toc.sections() builds the Help list from the
-- manual TOC and the pages embedded in firmware.
-- Run: lua tools/tests/manual_toc.lua
package.path = 'lua/?.lua;' .. package.path
local toc_mod = require('util.manual_toc')

local function title_of(path) return "T:" .. path end

local toc = { groups = {
    { title = "Start here", pages = { "index", "getting-started" } },
    { title = "Web only",   pages = { "menu/index" } },
    { title = "Settings",   pages = { "settings/power", "settings", "index" } },
} }
local paths = {
    "@about.md", "@manual/toc.json", "@manual/settings.md", "@manual/index.md",
    "@manual/zebra.md", "@manual/getting-started.md", "@manual/settings/power.md",
    "@manual/apple.md",
}

local s = toc_mod.sections(toc, paths, title_of)
assert(#s == 3, "expected 3 sections, got " .. #s)
assert(s[1].title == "Start here" and #s[1].rows == 2)
assert(s[1].rows[1].path == "@manual/index.md", "TOC order not kept")
assert(s[1].rows[2].path == "@manual/getting-started.md")
-- The group whose only page is not embedded disappears; a page listed
-- twice shows once, at its first place.
assert(s[2].title == "Settings" and #s[2].rows == 2)
assert(s[2].rows[1].path == "@manual/settings/power.md")
assert(s[2].rows[2].label == "T:@manual/settings.md")
-- Embedded pages missing from the TOC stay reachable, sorted by label.
assert(s[3].title == toc_mod.OTHER_TITLE and #s[3].rows == 2)
assert(s[3].rows[1].path == "@manual/apple.md" and s[3].rows[2].path == "@manual/zebra.md")

-- No readable TOC: every page lands in the fallback section.
for _, bad in ipairs({ false, {}, { groups = "x" } }) do
    local f = toc_mod.sections(bad or nil, paths, title_of)
    assert(#f == 1 and #f[1].rows == 6, "fallback section wrong")
end

-- Non-manual docs and the TOC file itself are never rows.
for _, sec in ipairs(s) do
    for _, r in ipairs(sec.rows) do
        assert(r.path ~= "@about.md" and r.path ~= "@manual/toc.json")
    end
end

print("manual_toc.lua: ok")
