-- Assert and report helper for the host binding tests. The runner
-- (host/main.cpp) loads this file before the test script; the script
-- registers cases with t.test() and the runner calls t.run_case() for each
-- one, in a separate process per case.
--
-- Every assert raises on failure, so a case stops at its first failed
-- check and the runner prints the message with a traceback.

t = { cases = {} }

-- Registers a case. `fn` runs later, with a clean copy of all binding state.
function t.test(name, fn)
    t.cases[#t.cases + 1] = { name = name, fn = fn }
end

function t.run_case(index)
    t.cases[index].fn()
end

-- Printable form of a value for failure messages; strings with bytes
-- outside printable ASCII are shown as hex.
local function show(v)
    if type(v) == "string" then
        if v:find("[^\32-\126]") then return "hex:" .. t.hex(v) end
        return string.format("%q", v)
    end
    if type(v) == "table" then
        local parts = {}
        for k, x in pairs(v) do parts[#parts + 1] = tostring(k) .. "=" .. show(x) end
        table.sort(parts)
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return tostring(v)
end

local function same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then
        -- math.type keeps 1 and 1.0 apart: bindings must return the documented kind.
        return a == b and math.type(a) == math.type(b)
    end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end

local function fail(msg, what)
    error((what and (what .. ": ") or "") .. msg, 3)
end

-- Values are equal; tables are compared key by key, recursively.
function t.eq(got, want, what)
    if not same(got, want) then fail("got " .. show(got) .. ", want " .. show(want), what) end
end

function t.ok(cond, what)
    if not cond then fail("expected a true value, got " .. show(cond), what) end
end

-- fn raises an error whose message contains `pattern` (a plain string).
function t.raises(fn, pattern, what)
    local ok, err = pcall(fn)
    if ok then fail("expected an error, got none", what) end
    if pattern and not tostring(err):find(pattern, 1, true) then
        fail("error " .. show(tostring(err)) .. " does not contain " .. show(pattern), what)
    end
end

function t.hex(s)
    return (s:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function t.unhex(h)
    return (h:gsub("%s", ""):gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end))
end
