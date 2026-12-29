--- Match a channel message's sender name to a node key. Pure Lua.
---
--- Channel (GRP_TXT) messages carry only the sender's display name, so
--- the "Message sender" / "Add to contacts" actions in the channel
--- bubble menu need a name lookup. A name is used only when it points
--- at exactly one public key; two nodes using the same name are
--- reported as ambiguous instead of guessing.

local M = {}

--- Resolve `name` against saved contacts and heard mesh nodes.
--- `contacts` is a list of { pub_key_hex, name }; `nodes` a list of
--- { pub_key_hex, name, sig_valid }. Only signature-verified nodes
--- count, so an unsigned ADVERT cannot claim someone else's name.
--- Returns a result table:
---   { kind = "contact", key = hex }  -- a saved contact
---   { kind = "node", key = hex }     -- heard but not a contact
---   { kind = "ambiguous", count = n }
---   { kind = "none" }
--- @function resolve(name, contacts, nodes)
function M.resolve(name, contacts, nodes)
    if type(name) ~= "string" or name == "" or name == "Unknown" then
        return { kind = "none" }
    end
    local keys, n = {}, 0
    local is_contact = {}
    for _, c in ipairs(contacts or {}) do
        if c.name == name and c.pub_key_hex then
            is_contact[c.pub_key_hex] = true
            if not keys[c.pub_key_hex] then keys[c.pub_key_hex] = true; n = n + 1 end
        end
    end
    for _, nd in ipairs(nodes or {}) do
        if nd.name == name and nd.pub_key_hex and nd.sig_valid == true
                and not keys[nd.pub_key_hex] then
            keys[nd.pub_key_hex] = true; n = n + 1
        end
    end
    if n == 0 then return { kind = "none" } end
    if n > 1 then return { kind = "ambiguous", count = n } end
    local key = next(keys)
    return { kind = is_contact[key] and "contact" or "node", key = key }
end

return M
