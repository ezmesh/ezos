-- Isolated recorder regression tests; storage faults never touch the real SD.
-- Run locally: lua tools/remote/tests/fixtures/gps_track.lua
local source = ...
if not source then
    local f = assert(io.open("lua/services/gps_track.lua"))
    source = f:read("*a")
    f:close()
end

local function session(opts)
    opts = opts or {}
    local files, tick, sampler, attempts = {}, 0, nil, 0
    local storage = {
        mkdir = function() return true end,
        exists = function(path) return not opts.removed and files[path] ~= nil end,
        read_file = function(path) return files[path] end,
        write_file = function(path, data)
            if opts.rewrite_fail and path:sub(-4) == ".tmp" then
                return false, "Write incomplete"
            end
            files[path] = data
            return true
        end,
        append_file = function(path, data)
            attempts = attempts + 1
            if opts.fail_at == attempts then
                files[path] = files[path] .. data:sub(1, opts.short or 0)
                return false, "Write incomplete"
            end
            files[path] = files[path] .. data
            return true
        end,
        write_at = function(path, offset, data)
            if opts.close_fail then return false, "Cannot open file" end
            files[path] = files[path]:sub(1, offset) .. data
                .. files[path]:sub(offset + #data + 1)
            return true
        end,
        rename = function(from, to)
            if opts.rename_fail then return false, "rename failed" end
            files[to], files[from] = files[from], nil
            return true
        end,
    }
    if opts.legacy then storage.write_at = nil end
    local env = setmetatable({
        ez = {
            storage = storage,
            system = {
                millis = function() return tick * 1000 end,
                get_time_unix = function() return 1700000000 + tick end,
            },
            gps = { get_location = function()
                return { valid = true, lat = 52 + tick / 100000, lon = 4 }
            end },
        },
        require = function() return { is_enabled = function() return true end } end,
        spawn = function(fn) sampler = coroutine.create(fn) end,
        defer = coroutine.yield,
    }, { __index = _G })
    local track = assert(load(source, "gps_track", "bt", env))()
    assert(track.start({ min_interval_s = 1, min_distance_m = 0 }))
    local function sample(n)
        for _ = 1, n do
            tick = tick + 1
            assert(coroutine.resume(sampler))
        end
    end
    return track, sample, function() return attempts end
end

-- A full card on the first append must not report the preview as saved.
local track, sample, attempts = session({ fail_at = 1, close_fail = true })
sample(1)
local info, err = track.stop()
assert(info.saved_points == 0 and #info.points == 1 and err)
assert(info.write_error and info.finalise_error and not info.closed)
assert(#assert(track.load(info.path)).points == 0)
assert(not track.is_active())

-- A short record must remain the tail even if storage later recovers.
track, sample, attempts = session({ fail_at = 2, short = 6 })
sample(5)
info, err = track.stop()
assert(info.saved_points == 1 and #info.points == 5 and err)
assert(info.write_error and not info.finalise_error and info.closed)
assert(attempts() == 2)
assert(#assert(track.load(info.path)).points == 1)

-- Removal after a confirmed write prevents header access on stop.
local opts = {}
track, sample = session(opts)
sample(1)
opts.removed = true
opts.fail_at = 2
sample(1)
info, err = track.stop()
assert(info.saved_points == 1 and info.write_error and info.finalise_error and err)

-- Preview capacity must not cap the saved count or decoded trip.
track, sample = session()
sample(1025)
info, err = track.stop()
assert(not err and info.saved_points == 1025 and #info.points == 1024)
local loaded = assert(track.load(info.path))
-- load() may thin the map preview (long-track viewer); count records via
-- stats() when it exists, else the full decode.
local saved = track.stats and assert(track.stats(info.path)).count or #loaded.points
assert(saved == 1025 and loaded.header.closed)
-- A fresh session must reset the confirmed count and previous errors.
assert(track.start({ min_interval_s = 1, min_distance_m = 0 }))
sample(1)
info, err = track.stop()
assert(not err and info.saved_points == 1)

-- Finalisation alone can fail; retain confirmed points and its own error.
for _, fault in ipairs({
    { close_fail = true },
    { legacy = true, rewrite_fail = true },
    { legacy = true, rename_fail = true },
    { legacy = true },
}) do
    track, sample = session(fault)
    sample(1)
    info, err = track.stop()
    local failed = fault.close_fail or fault.rewrite_fail or fault.rename_fail
    assert(info.saved_points == 1 and not info.write_error)
    assert((err ~= nil) == not not failed)
    assert((info.finalise_error ~= nil) == not not failed)
    loaded = assert(track.load(info.path))
    assert(#loaded.points == 1 and loaded.header.closed == not failed)
end
return true
