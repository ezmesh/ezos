-- Host test for lua/util/flood_scope.lua (per-channel / per-contact
-- Reach storage and parsing).
package.path = "lua/?.lua;" .. package.path
local fs = require("util.flood_scope")

local fails = 0
local function eq(got, want, what)
    if got ~= want then
        fails = fails + 1
        print(("FAIL %s: got %s, want %s"):format(what, tostring(got), tostring(want)))
    end
end

local function valid(name)
    return #name <= 30 and name:match("^[%w%-]+$") ~= nil
end

-- normalize
eq(fs.normalize("", valid), "", "empty = default")
eq(fs.normalize(nil, valid), "", "nil = default")
eq(fs.normalize("  ", valid), "", "blank = default")
eq(fs.normalize("*", valid), "*", "star = unscoped")
eq(fs.normalize(" * ", valid), "*", "padded star")
eq(fs.normalize("NL-zh", valid), "NL-zh", "case kept (region key hash is case-sensitive)")
eq(fs.normalize("#nl", valid), "nl", "leading hash dropped")
eq(fs.normalize("nl, be", valid), "nl,be", "list kept")
eq(fs.normalize("nl,nl,be", valid), "nl,be", "dedup")
eq(fs.normalize(",,", valid), "", "only commas = default")
eq(fs.normalize("bad name", valid), nil, "invalid rejected")
eq(fs.normalize("nl,bad name", valid), nil, "any invalid entry rejected")
eq(fs.normalize("a,b,c,d,e", valid), nil, "too many entries")
eq(fs.normalize("nl", nil), "nl", "no validator")

-- to_arg: nil = default scope, "" = unscoped, first region otherwise
eq(fs.to_arg(""), nil, "default arg")
eq(fs.to_arg("*"), "", "unscoped arg")
eq(fs.to_arg("nl-zh"), "nl-zh", "region arg")
eq(fs.to_arg("nl,be"), "nl", "only first region on air")

-- label / effective
eq(fs.label("", "nl"), "Default (nl)", "label default")
eq(fs.label("", ""), "Default (everywhere)", "label default unscoped")
eq(fs.label("*", "nl"), "Everywhere", "label unscoped")
eq(fs.label("be,nl", "nl"), "be", "label region")
eq(fs.effective("", "nl"), "nl", "effective default")
eq(fs.effective("", ""), nil, "effective default unscoped")
eq(fs.effective("*", "nl"), nil, "effective unscoped")
eq(fs.effective("de,nl", "nl"), "de", "effective first")

-- Every label and help text must be printable ASCII (bitmap fonts).
for _, s in ipairs({ fs.HELP, fs.label("", "nl"), fs.label("*") }) do
    eq(s:find("[^\32-\126]") == nil, true, "ascii: " .. s)
end

if fails > 0 then
    print(("flood_scope: %d failure(s)"):format(fails))
    os.exit(1)
end
print("flood_scope: ok")
