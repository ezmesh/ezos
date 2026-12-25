-- Run from the repository root: lua tools/tests/atomic_file.lua
--
-- Drives lua/util/atomic_file.lua (and dm_replay through it) against an
-- in-memory ez.storage stub. The stub models both rename behaviours
-- (LittleFS replaces an existing target, FAT refuses) and can "cut the
-- power" after any number of storage operations: the cut raises an
-- error, the files as they stood at that moment are what survives.
package.path = 'lua/?.lua;' .. package.path

local files, fat, ops_left = {}, false, nil

local function op()
    if ops_left then
        if ops_left == 0 then error("POWER_CUT", 0) end
        ops_left = ops_left - 1
    end
end

_G.ez = {
    storage = {
        exists = function(p) return files[p] ~= nil end,
        read_file = function(p) return files[p] end,
        write_file = function(p, d)
            op()
            -- A cut mid-write leaves a truncated file behind.
            if ops_left == 0 then files[p] = d:sub(1, #d // 2); error("POWER_CUT", 0) end
            files[p] = d; return true
        end,
        remove = function(p) op(); files[p] = nil; return true end,
        rename = function(a, b)
            op()
            if files[a] == nil or (fat and files[b] ~= nil) then return false end
            files[b], files[a] = files[a], nil; return true
        end,
    },
    -- Not SHA-256: distinct inputs only need distinct 4-byte prefixes here.
    crypto = { sha256 = function(s) return (s .. string.rep("\0", 32)):sub(1, 32) end },
}

package.loaded["util.atomic_file"] = nil
local af = require("util.atomic_file")

local failures = 0
local function check(cond, msg)
    if not cond then failures = failures + 1; print("FAIL: " .. msg) end
end

-- Every cut point, both filesystems: the reader sees the old or the new
-- content in full, never a truncated or missing file.
for _, is_fat in ipairs({ false, true }) do
    for cut = 0, 6 do
        files, fat, ops_left = { ["/f"] = "OLD-CONTENT" }, is_fat, cut
        local ok = pcall(af.write, "/f", "NEW-CONTENT")
        ops_left = nil
        local got = af.read("/f")
        local label = (is_fat and "fat" or "lfs") .. " cut=" .. cut
        check(got == "OLD-CONTENT" or got == "NEW-CONTENT", label .. " got " .. tostring(got))
        if ok then check(got == "NEW-CONTENT", label .. " finished write must read new") end
        -- After a read, the next write must still succeed and win.
        check(af.write("/f", "THIRD") and af.read("/f") == "THIRD", label .. " follow-up write")
        check(files["/f.tmp"] == nil, label .. " no tmp left after follow-up write")
    end
end

-- Recovery moves the .tmp into place so later code sees a normal file.
files, fat = { ["/g.tmp"] = "DATA" }, true
check(af.read("/g") == "DATA" and files["/g"] == "DATA" and files["/g.tmp"] == nil,
    "read() promotes a lone .tmp")
-- A stale .tmp next to the real file is ignored.
files = { ["/h"] = "GOOD", ["/h.tmp"] = "GO" }
check(af.read("/h") == "GOOD", "stale .tmp ignored")
check(af.read("/missing") == nil, "missing file reads nil")

-- dm_replay survives a cut on its save path: the guard state written by
-- the previous accepted message must still be there after "reboot".
files, fat = {}, true
local replay = require("services.dm_replay")
replay.load()
local pub = string.rep("AB", 32)
local function pt(ts, text) return string.pack("<I4", ts) .. "\0" .. text end
check(replay.check(pub, pt(1000, "one")) == "new", "first message new")
for cut = 0, 3 do
    ops_left = cut
    pcall(replay.check, pub, pt(2000 + cut, "two" .. cut))
    ops_left = nil
    replay.load()
    check(replay.check(pub, pt(1000, "one")) == "dup", "cut=" .. cut .. " replay of saved message caught")
end

-- Issue #446: a write that never reached flash must not replace the good
-- file. Case 1: write_file reports the failure (new firmware). Case 2:
-- write_file claims success but the tmp on disk is short (old firmware on
-- a full LittleFS); file_size exposes it.
do
    local st = ez.storage
    local real_write = st.write_file
    files, fat = { ["/k"] = "GOOD" }, false
    st.write_file = function(p, d) files[p] = ""; return false, "Write not committed" end
    check(af.write("/k", "NEWER") == false, "failed write_file returns false")
    check(files["/k"] == "GOOD" and files["/k.tmp"] == nil, "failed write_file keeps old file, drops tmp")
    st.write_file = function(p, d) files[p] = ""; return true end
    st.file_size = function(p) return files[p] and #files[p] or nil end
    check(af.write("/k", "NEWER") == false, "short tmp returns false")
    check(files["/k"] == "GOOD" and files["/k.tmp"] == nil, "short tmp is not renamed over the old file")
    st.write_file = real_write
    check(af.write("/k", "NEWER") == true and files["/k"] == "NEWER", "size check passes a full write")
    st.file_size = nil
end

if failures > 0 then print(failures .. " failure(s)"); os.exit(1) end
print("atomic_file: all tests passed")
