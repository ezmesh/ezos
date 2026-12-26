-- flood_scope: stored form of a per-channel / per-contact flood scope.
--
-- The stored value is a string:
--   ""          use the default region from Settings > Radio
--   "*"         unscoped (plain FLOOD, transport code 0)
--   "a[,b...]"  comma-separated region names; only the FIRST is used on
--               air today. The list form exists so a second region can be
--               added later (upstream MeshCore reserves transport_codes[1]
--               for that) without migrating stored values. Entries after
--               the first are kept but ignored.
--
-- Pure Lua: region-name validation is injected (ez.mesh.region_valid on
-- the device) so host tests can run without firmware bindings.

local M = {}

local MAX_ENTRIES = 4

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Split a stored or typed value into its region list.
--- Returns kind ("default" | "unscoped" | "regions") and the list.
--- @function parse(value)
function M.parse(value)
    local v = trim(tostring(value or ""))
    if v == "" then return "default", {} end
    if v == "*" then return "unscoped", {} end
    local list = {}
    for part in v:gmatch("[^,]+") do
        part = trim(part):gsub("^#", "")
        if part ~= "" then list[#list + 1] = part end
    end
    if #list == 0 then return "default", {} end
    return "regions", list
end

--- Normalise user input into the stored form. `valid(name)` checks one
--- region name. Returns the stored string, or nil when any region entry
--- is invalid or the list is too long.
--- @function normalize(value, valid)
function M.normalize(value, valid)
    local kind, list = M.parse(value)
    if kind == "default" then return "" end
    if kind == "unscoped" then return "*" end
    if #list > MAX_ENTRIES then return nil end
    local seen, out = {}, {}
    for _, name in ipairs(list) do
        if valid and not valid(name) then return nil end
        if not seen[name] then
            seen[name] = true
            out[#out + 1] = name
        end
    end
    return table.concat(out, ",")
end

--- Scope argument for ez.mesh.send_group_packet / build_packet:
--- nil = default region, "" = unscoped, otherwise the first region.
--- @function to_arg(value)
function M.to_arg(value)
    local kind, list = M.parse(value)
    if kind == "default" then return nil end
    if kind == "unscoped" then return "" end
    return list[1]
end

--- Short ASCII label for menus and headers. `default_region` is the
--- Settings > Radio region ("" when unscoped).
--- @function label(value, default_region)
function M.label(value, default_region)
    local kind, list = M.parse(value)
    if kind == "unscoped" then return "Everywhere" end
    if kind == "regions" then return list[1] end
    if default_region and default_region ~= "" then
        return "Default (" .. default_region .. ")"
    end
    return "Default (everywhere)"
end

--- The region actually used on air: a name, or nil for unscoped.
--- @function effective(value, default_region)
function M.effective(value, default_region)
    local kind, list = M.parse(value)
    if kind == "unscoped" then return nil end
    if kind == "regions" then return list[1] end
    if default_region and default_region ~= "" then return default_region end
    return nil
end

M.HELP = "Scoped messages only travel through repeaters that carry "
    .. "that region. Everywhere goes through every repeater that allows "
    .. "untagged traffic, which uses more airtime."

return M
