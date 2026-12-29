-- Power-cut-safe whole-file writes (issue #376).
--
-- write(path, data) writes <path>.tmp first and only then moves it over
-- <path>, so a cut during the write leaves the previous file intact.
-- LittleFS rename replaces an existing target atomically. FAT (SD)
-- refuses to rename onto an existing file, so there the old file is
-- removed first; a cut between remove and rename leaves only the
-- complete <path>.tmp, which read() picks up and moves into place.
--
-- read(path) returns the file, or the leftover <path>.tmp when <path>
-- is missing. A .tmp next to a present <path> is a write that never
-- finished and is ignored (the next write() replaces it).

local M = {}

--- Write data to path via path..".tmp" + rename. Returns true on success.
--- @function write(path, data)
function M.write(path, data)
    local tmp = path .. ".tmp"
    if not ez.storage.write_file(tmp, data) then
        if ez.storage.exists(tmp) then ez.storage.remove(tmp) end
        return false
    end
    -- Second guard against a write that never reached flash (issue #446):
    -- firmware before the write_file commit check could return true for
    -- an empty tmp on a full filesystem. Never rename a short tmp over
    -- the good file.
    local size = ez.storage.file_size and ez.storage.file_size(tmp)
    if size ~= nil and size ~= #data then
        ez.storage.remove(tmp)
        return false
    end
    if ez.storage.rename(tmp, path) then return true end
    -- FAT: the target exists. Remove it and retry; read() covers the gap.
    if ez.storage.exists(path) then ez.storage.remove(path) end
    return ez.storage.rename(tmp, path) and true or false
end

--- Read path, recovering a completed path..".tmp" left by a cut between
--- remove and rename. Returns the data, or nil.
--- @function read(path)
function M.read(path)
    if ez.storage.exists(path) then return ez.storage.read_file(path) end
    local tmp = path .. ".tmp"
    if not ez.storage.exists(tmp) then return nil end
    local data = ez.storage.read_file(tmp)
    if data then ez.storage.rename(tmp, path) end
    return data
end

return M
