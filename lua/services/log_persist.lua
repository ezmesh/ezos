-- Persistent log service.
--
-- The C side keeps a 16 KiB in-memory ring buffer of every LOG()
-- and ez.log() call (see src/util/log.cpp). That buffer is great
-- for live debugging but disappears the moment the device reboots.
-- This service teesthe buffer to flash so we can scroll back the
-- last several boots' worth of activity from the on-device shell.
--
-- Strategy:
--   1. Drain the ring every FLUSH_INTERVAL_MS via ez.system.drain_logs().
--   2. Append the new bytes to /fs/logs/system.log.
--   3. When system.log exceeds MAX_FILE_BYTES, rotate it to
--      system.log.old (overwriting whatever was there before) and
--      start a fresh current file. Two-file rotation gives ~2x
--      MAX_FILE_BYTES of history while keeping flash wear bounded.
--   4. On boot, stamp a marker line that records the reset reason --
--      "panic" / "task_wdt" / "brownout" make a previous crash obvious
--      even when the actual stack trace was lost (the panic happens
--      faster than we can flush the ring to flash).
--
-- The shell `logs` command reads back system.log.old + system.log
-- and prints the requested tail.

local M = {}

local LOG_DIR        = "/fs/logs"
local CURRENT_PATH   = LOG_DIR .. "/system.log"
local ROTATED_PATH   = LOG_DIR .. "/system.log.old"

-- Per-file cap. 64 KiB is roughly 1k lines at the typical 60 chars/
-- line average -- enough to span a couple of boot cycles with a
-- comfortable margin of post-boot activity. Two of these (.old +
-- current) means ~128 KiB of on-disk history.
local MAX_FILE_BYTES = 64 * 1024

-- Drain cadence. The C-side panic flush (log_panic_flush in
-- src/util/log.cpp) covers caught Lua errors and graceful
-- shutdowns, so the ring almost always survives even if the
-- periodic flusher is mid-sleep when a crash hits. The cadence
-- below sets the worst-case loss window for *uncaught* panics
-- that bypass both hooks; 1 s feels like the right floor on
-- LittleFS -- tighter intervals start to dominate the flash wear
-- budget without meaningfully shrinking the loss window.
local FLUSH_INTERVAL_MS = 1000

-- Cached current-file size so we don't stat() before every flush.
-- Updated as we append; resync'd when we rotate.
local current_size = 0

-- Number of rotations since boot; part of signature().
local rotations = 0

-- The most recent bytes written to CURRENT_PATH, at most RECENT_MAX.
-- read_current() serves small deltas from here, because every LittleFS
-- open costs 15-90 ms (more as the filesystem fills) and the System Log
-- viewer polls once a second.
local RECENT_MAX = 8 * 1024
local recent = ""

local function remember(chunk)
    recent = recent .. chunk
    if #recent > RECENT_MAX then recent = recent:sub(-RECENT_MAX) end
end

local function ensure_dir()
    -- mkdir is idempotent, so it's cheaper than a separate exists()
    -- check + conditional create.
    ez.storage.mkdir(LOG_DIR)
end

local function file_size(path)
    -- ez.storage.size() isn't exposed everywhere, so fall back to
    -- read-and-measure when needed. The current file is small (<=
    -- MAX_FILE_BYTES) so the read is cheap.
    if ez.storage.file_size then
        return ez.storage.file_size(path) or 0
    end
    local data = ez.storage.read_file(path)
    return data and #data or 0
end

-- Append `chunk` to CURRENT_PATH, rotating first if the new size
-- would push over MAX_FILE_BYTES. We use ez.storage.append_file
-- (LittleFS open with mode "a") rather than read-modify-write
-- because the C-side panic flush also appends to this file --
-- read-modify-write would silently discard panic-appended bytes
-- on the next periodic flush.
local function append_or_rotate(chunk)
    if current_size + #chunk > MAX_FILE_BYTES then
        local old = ez.storage.read_file(CURRENT_PATH)
        if old then
            ez.storage.write_file(ROTATED_PATH, old)
        end
        ez.storage.write_file(CURRENT_PATH, chunk)
        current_size = #chunk
        rotations = rotations + 1
        recent = ""
        remember(chunk)
        return
    end
    if ez.storage.append_file(CURRENT_PATH, chunk) then
        current_size = current_size + #chunk
        remember(chunk)
    end
end

local function flush_now()
    -- Loop in case the cumulative pending bytes exceed the per-call
    -- cap (default 4 KiB in the C binding). Bail when drain returns
    -- empty -- guarantees forward progress.
    while true do
        local chunk = ez.system.drain_logs()
        if not chunk or #chunk == 0 then return end
        append_or_rotate(chunk)
    end
end

-- Stamp a single line at the start of every boot session. Records
-- the reset reason (so a previous panic / watchdog / brownout is
-- obvious in the history) and a unix timestamp for human-friendly
-- correlation with the live serial log.
local function write_session_header()
    local reason = "unknown"
    if ez.system.get_reset_reason then
        reason = ez.system.get_reset_reason()
    end
    local ts = ez.system.get_time_unix and ez.system.get_time_unix() or 0
    local marker = string.format(
        "==== boot %s reset=%s uptime_ms=%d ====\n",
        os.date("%Y-%m-%d %H:%M:%S", ts),
        reason,
        ez.system.millis())
    -- Reuse the same append path so rotation logic only lives in
    -- one place. The marker isn't routed through the ring buffer
    -- because a) it'd inherit the [Lua] tag from ez.log, which
    -- would muddy the visual separator, and b) we want it on disk
    -- *before* the rest of the boot session so the structure of
    -- "header, then everything else" is preserved.
    append_or_rotate(marker)
    -- For panic-class reasons, also surface a notification-friendly
    -- log line so the user notices when scrolling the live tail.
    if reason == "panic" or reason == "task_wdt"
       or reason == "int_wdt" or reason == "brownout"
       or reason == "wdt" then
        ez.log("[log_persist] previous boot ended in " .. reason)
    end
end

-- First read of the backwards tail scan is n * TAIL_BYTES_PER_LINE
-- bytes (at least TAIL_MIN_CHUNK); each further read doubles. Lines
-- average ~50 bytes, so one read usually covers the request. Every
-- ez.storage.read_bytes call reopens the file (~20 ms on LittleFS),
-- which is why a few large reads beat many small ones.
local TAIL_BYTES_PER_LINE = 64
local TAIL_MIN_CHUNK      = 4096

-- Upper bound on bytes the tail scan will read, whatever `n` is. Both
-- files together are at most 2 * MAX_FILE_BYTES, so this only matters
-- for a caller asking for more lines than the history holds.
local TAIL_MAX_BYTES = 2 * MAX_FILE_BYTES

local function count_newlines(s)
    local c, i = 0, 0
    while true do
        i = s:find("\n", i + 1, true)
        if not i then return c end
        c = c + 1
    end
end

--- Read both rotated + current and return the last `n` lines. If
--- `n` is nil or 0, returns everything we have.
---
--- The tail is read from the end of the current file backwards in
--- growing pieces (falling through to the rotated file), stopping
--- once more than `n` newlines have been collected. Cost is linear in
--- the bytes read, not in the size of the history.
--- @function read_tail(n)
function M.read_tail(n)
    if not n or n <= 0 then
        local old     = ez.storage.read_file(ROTATED_PATH) or ""
        local current = ez.storage.read_file(CURRENT_PATH) or ""
        return old .. current
    end

    -- Collected chunks, newest first; reversed before joining.
    local chunks, total, newlines = {}, 0, 0
    -- A trailing newline at the very end of the history terminates the
    -- last line rather than starting an empty one.
    local trailing_nl = nil
    local want = math.max(TAIL_MIN_CHUNK, n * TAIL_BYTES_PER_LINE)
    for _, path in ipairs({ CURRENT_PATH, ROTATED_PATH }) do
        local pos = file_size(path)
        while pos > 0 and newlines <= n and total < TAIL_MAX_BYTES do
            local len = math.min(want, pos, TAIL_MAX_BYTES - total)
            want = want * 2
            local chunk = ez.storage.read_bytes(path, pos - len, len)
            if not chunk then break end
            pos = pos - len
            if trailing_nl == nil then
                trailing_nl = chunk:sub(-1) == "\n"
            end
            chunks[#chunks + 1] = chunk
            total = total + #chunk
            newlines = newlines + count_newlines(chunk)
        end
        if newlines > n or total >= TAIL_MAX_BYTES then break end
    end

    local rev = {}
    for i = #chunks, 1, -1 do rev[#rev + 1] = chunks[i] end
    local body = table.concat(rev)
    if trailing_nl then body = body:sub(1, -2) end
    local open_tail = #body > 0 and not trailing_nl

    -- Keep the last n lines: find the start of line (#lines - n + 1)
    -- with one forward pass over the (bounded) body.
    local lines = count_newlines(body) + 1
    if lines <= n then return body, open_tail end
    local skip, i = lines - n, 0
    for _ = 1, skip do i = body:find("\n", i + 1, true) end
    return body:sub(i + 1), open_tail
end

--- Delete both log files and reset the tracked size, so position()
--- and read_current() stay in step with the now-empty file.
--- @function clear()
function M.clear()
    ez.storage.remove(CURRENT_PATH)
    ez.storage.remove(ROTATED_PATH)
    current_size = 0
    rotations = rotations + 1
    recent = ""
end

--- Current write position: rotation count since boot and the size of
--- the current file, both tracked in memory (no file I/O). Pass the
--- size to read_current() later to get only the bytes appended since.
--- @function position()
function M.position()
    return rotations, current_size
end

--- Bytes of the current log file from `offset` up to the tracked end,
--- or "" when nothing was appended, or nil on a read error (the caller
--- should fall back to read_tail). Deltas that fit in the in-memory
--- copy of the latest writes are returned without touching the file.
--- @function read_current(offset)
function M.read_current(offset)
    if offset >= current_size then return "" end
    local delta = current_size - offset
    if delta <= #recent then return recent:sub(-delta) end
    return ez.storage.read_bytes(CURRENT_PATH, offset, delta)
end

--- Append newly read log text to a line array in place, keeping at most
--- `cap` lines. `open_tail` says whether the array's last line is still
--- unterminated (its rest may arrive in `text`). Returns the new
--- open_tail for the next call.
--- @function append_lines(lines, text, open_tail, cap)
function M.append_lines(lines, text, open_tail, cap)
    if text == "" then return open_tail end
    local start = 1
    if open_tail and #lines > 0 then
        local nl = text:find("\n", 1, true)
        lines[#lines] = lines[#lines] .. text:sub(1, (nl or #text + 1) - 1)
        if not nl then return true end
        start = nl + 1
    end
    while start <= #text do
        local nl = text:find("\n", start, true)
        if not nl then
            lines[#lines + 1] = text:sub(start)
            open_tail = true
            break
        end
        lines[#lines + 1] = text:sub(start, nl - 1)
        start = nl + 1
    end
    if start > #text then open_tail = false end
    local extra = #lines - cap
    if extra > 0 then
        local total = #lines
        table.move(lines, extra + 1, total, 1)
        for i = total - extra + 1, total do lines[i] = nil end
    end
    return open_tail
end

--- Change token for the on-disk log, built from in-memory counters so
--- it costs no file I/O. Viewers compare it between polls and skip the
--- reread when it is unchanged. Every append through this service
--- changes it; a viewer that deletes the files must force its reread.
--- @function signature()
function M.signature()
    return rotations .. ":" .. current_size
end

--- Return current and rotated persistent log paths.
--- @function get_paths()
function M.get_paths()
    return CURRENT_PATH, ROTATED_PATH
end

--- Force an immediate flush. Useful right before something the
--- caller suspects might crash (e.g. firmware OTA apply, an
--- unstable driver init) so the log file has the most recent
--- in-memory bytes already on disk if the device hangs after.
--- @function flush()
function M.flush()
    flush_now()
end

--- Write a boot separator and start periodic log draining. Called once at boot.
--- @function init()
function M.init()
    ensure_dir()
    current_size = file_size(CURRENT_PATH)
    write_session_header()
    -- Drain whatever the boot sequence has already pushed into the
    -- ring before we go periodic.
    flush_now()
    ez.system.set_interval(FLUSH_INTERVAL_MS, flush_now)
    ez.log("[log_persist] active -> " .. CURRENT_PATH)
end

return M
