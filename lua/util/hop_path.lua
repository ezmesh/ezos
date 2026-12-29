-- hop_path: the repeater hashes a packet collected on its way, as text.
--
-- A MeshCore packet's path is a run of per-hop hashes, each the first
-- 1..3 bytes of a repeater's public key. Signal-test replies and coverage
-- logs carry it as upper-case hex per hop joined with "." (e.g. "A1.3F"
-- or "A1B2.3F00" for 2-byte hashes), which is CSV-safe and keeps the hash
-- size readable without a separate field.
--
-- Names are only a guess: a 1-byte hash matches 1 in 256 keys, so several
-- heard nodes can share it. names() prefers repeaters and marks a hash
-- with more than one candidate with a trailing "?".
--
-- Pure Lua (node lists are passed in), so host tests run it directly.

local M = {}

--- Split raw path bytes into a list of upper-case hex hashes.
--- @function split(bytes, hash_size)
function M.split(bytes, hash_size)
    local out = {}
    if type(bytes) ~= "string" or bytes == "" then return out end
    local hs = hash_size or 1
    if hs < 1 or hs > 3 then hs = 1 end
    for i = 1, #bytes - hs + 1, hs do
        out[#out + 1] = (bytes:sub(i, i + hs - 1):gsub(".", function(c)
            return string.format("%02X", c:byte())
        end))
    end
    return out
end

--- Join a hash list into the "A1.3F" text form ("" for no hops).
--- @function join(list)
function M.join(list)
    return table.concat(list or {}, ".")
end

--- Parse the text form back into a list. Rejects anything that is not
--- hex hashes of one consistent size (1..3 bytes); returns {} then.
--- @function parse(text)
function M.parse(text)
    local out = {}
    if type(text) ~= "string" or text == "" then return out end
    local size
    for part in text:gmatch("[^.]+") do
        if not part:match("^%x+$") or #part % 2 ~= 0 or #part > 6 then return {} end
        if size and #part ~= size then return {} end
        size = #part
        out[#out + 1] = part:upper()
    end
    return out
end

--- Likely name per hash. `nodes` is ez.mesh.get_nodes()-shaped (name,
--- pub_key_hex, role). Unknown hashes give nil; ambiguous ones the
--- best candidate plus "?".
--- @function names(list, nodes)
function M.names(list, nodes)
    local out = {}
    for i, h in ipairs(list or {}) do
        local best, count = nil, 0
        for _, n in ipairs(nodes or {}) do
            local key = n.pub_key_hex
            if key and key:sub(1, #h):upper() == h then
                count = count + 1
                -- Only repeaters (role 2) and room servers (3) relay, so
                -- they win over a chat node with the same prefix.
                local relays = n.role == 2 or n.role == 3
                if not best or (relays and not best.relays) then
                    best = { name = n.name, relays = relays }
                end
            end
        end
        if best and best.name and best.name ~= "" then
            out[i] = best.name .. (count > 1 and "?" or "")
        end
    end
    return out
end

--- One-line ASCII description, e.g. "A1 Dak-rep > 3F ?". "direct" for
--- no hops. Names are cut to `max_name` chars (default 10).
--- @function describe(list, nodes, max_name)
function M.describe(list, nodes, max_name)
    if not list or #list == 0 then return "direct" end
    local names = M.names(list, nodes)
    local parts = {}
    for i, h in ipairs(list) do
        local n = names[i] or "?"
        n = n:gsub("[^\32-\126]", "?"):sub(1, max_name or 10)
        parts[#parts + 1] = h .. " " .. n
    end
    return table.concat(parts, " > ")
end

return M
