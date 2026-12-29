-- Pure helpers for the two-tier message-history store
-- (services/history_store). No ez.* calls, so the host tests can load it.
--
-- Each tier file decodes to { v = 1, gen = <int>, lists = { [key] = {msg...} },
-- extra = <table|nil> }. `gen` increases on every save. Flash always gets
-- written; SD only while mounted, so the flash copy can be newer than SD.

local M = {}

--- Identity of one message across tiers. Fields are the ones both DM
--- and channel records carry; count and signal fields change in place
--- and are left out on purpose.
--- @function msg_key(m)
function M.msg_key(m)
    return table.concat({
        m.is_self and "1" or "0",
        tostring(m.sender_key or m.sender_name or ""),
        tostring(m.timestamp or ""),
        tostring(m.text or ""),
    }, "\31")
end

--- Merge an older, longer archive list with a newer recent-window list.
--- The archive contributes only the messages before the first recent
--- message; without an overlap the two are concatenated.
--- @function merge_list(archive, recent)
function M.merge_list(archive, recent)
    if not archive or #archive == 0 then return recent or {} end
    if not recent or #recent == 0 then return {} end
    local first = M.msg_key(recent[1])
    local cut = #archive + 1
    for i = #archive, 1, -1 do
        if M.msg_key(archive[i]) == first then cut = i; break end
    end
    local out = {}
    for i = 1, cut - 1 do out[#out + 1] = archive[i] end
    for _, m in ipairs(recent) do out[#out + 1] = m end
    return out
end

--- Combine the decoded flash and SD files (either may be nil) into the
--- file to use. Only one present: that one. SD gen >= flash gen: SD (a
--- superset of the flash window). Flash newer: flash lists and extra,
--- each list prefixed with the older SD messages it lacks; lists absent
--- from the newer flash file were deleted and stay deleted.
--- @function combine(flash, sd)
function M.combine(flash, sd)
    if not flash then return sd end
    if not sd then return flash end
    if (sd.gen or 0) >= (flash.gen or 0) then return sd end
    local lists = {}
    for key, recent in pairs(flash.lists or {}) do
        lists[key] = M.merge_list((sd.lists or {})[key], recent)
    end
    return { v = flash.v, gen = flash.gen, lists = lists, extra = flash.extra }
end

--- Copy of lists with each list cut to its newest cap messages.
--- @function trim(lists, cap)
function M.trim(lists, cap)
    local out = {}
    for key, list in pairs(lists) do
        if cap and #list > cap then
            local t = {}
            for i = #list - cap + 1, #list do t[#t + 1] = list[i] end
            out[key] = t
        else
            out[key] = list
        end
    end
    return out
end

return M
