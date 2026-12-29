-- Settings -> Home node (issue #185).
--
-- List: every paired node with a one-line status, Collect from all,
-- and Add a home node: find nodes (LAN broadcast + mesh) or probe a LAN
-- address, then pair. Pairing shows a 6-digit code that must match the
-- node's OLED; the user accepts on the node (PRG button) and this
-- screen keeps asking until the node confirms.
--
-- Node detail (state.selected = pubkey hex): status, repeat / RF-mute
-- toggles, TX power, stored message count, Collect now, Sync contacts,
-- Unpair, Forget locally. Back returns to the list. All changes go
-- through services.home_node's authenticated admin channel.

local ui     = require("ezui")
local dialog = require("ezui.dialog")
local hn     = require("services.home_node")

local HomeNode = { title = "Home node" }

local PAIR_TIMEOUT_MS = 120000

function HomeNode.initial_state()
    return {
        busy    = nil,   -- short text while a request runs
        message = nil,   -- result of the last action
        found   = nil,   -- discovery results
        pairing = nil,   -- { info, code, started }
        selected = nil,  -- pubkey hex of the node shown in detail
        adding  = nil,   -- true while the add-node section is open
    }
end

-- Longest a request may show its busy line. services.home_node retries
-- over UDP and the mesh, but a node that is off or out of range may
-- never call back; after this the busy line becomes an error so the
-- screen never sits on "Asking..." forever. A late answer still lands.
local BUSY_TIMEOUT_MS = 30000

function HomeNode:_set(t)
    if not self._alive then return end
    if type(t.busy) == "string" then
        self._busy_gen = (self._busy_gen or 0) + 1
        local gen = self._busy_gen
        ez.system.set_timer(BUSY_TIMEOUT_MS, function()
            if self._alive and self._busy_gen == gen and self._state.busy then
                self:set_state({ busy = false,
                    message = "No answer. Check the node is on and in range." })
            end
        end)
    end
    self:set_state(t)
end

function HomeNode:on_enter()
    -- Bring WiFi back if the idle timeout turned it off (services.wifi_power).
    require("services.wifi_power").need("hn_screen")
    self._alive = true
    if self._sub then return end
    self._sub = ez.bus.subscribe("home_node/changed", function()
        self:_set({})
    end)
    if hn.get_node() then self:_refresh() end
end

function HomeNode:on_exit()
    require("services.wifi_power").release("hn_screen")
    self._alive = false
    self._ota_poll = nil
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

-- Declared before every builder: _build_ota (above _build_add) uses them.
local function heading(text)
    return ui.section(text)
end

local function note(text)
    return ui.setting_help(text)
end

local function reason(status, body)
    if status == nil then return body or "no answer" end
    return (body or ""):gsub("[^\32-\126]", "?")
end

-- " (via LAN)" / " (via mesh)" for the path an answer took, "" when unknown.
local function via_text(via)
    if via == "lan" then return " (via LAN)" end
    if via == "mesh" then return " (via mesh)" end
    return ""
end

-- Refreshes `target` (nil = every node).
function HomeNode:_refresh(target)
    self:_set({ busy = target and "Asking the node..." or "Asking the nodes..." })
    hn.refresh(function(status, body)
        local n = target and hn.get_node(target)
        self:_set({ busy = false,
                    message = status == hn.ST_OK and ("Updated" .. via_text(n and n.last_via or hn.last_via))
                        or reason(status, body) })
    end, target)
end

function HomeNode:_command(target, text, label)
    self:_set({ busy = label or "Sending..." })
    hn.request(text, function(status, body, via)
        local msg = reason(status, body)
        if status ~= nil then msg = msg .. via_text(via) end
        self:_set({ busy = false, message = msg })
        if status == hn.ST_OK then hn.refresh(nil, target) end
    end, target)
end

-- Polls the node's update state every few seconds while a check or
-- download runs, so the progress line moves.
function HomeNode:_poll_ota(target)
    if self._ota_poll then return end
    self._ota_poll = true
    -- Bounded: a download takes a few minutes; give up after ~10 so a
    -- node that never comes back does not keep the mesh busy.
    local left = 150
    local function tick()
        left = left - 1
        if not self._alive or not self._ota_poll or left <= 0 then self._ota_poll = nil return end
        hn.update_status(function()
            local n = hn.get_node(target)
            local st = n and n.ota and n.ota.st
            if st == "checking" or st == "downloading" or st == "rebooting" then
                ez.system.set_timer(4000, tick)
            else
                self._ota_poll = nil
                if st == nil then hn.refresh(nil, target) end
            end
        end, target)
    end
    ez.system.set_timer(2000, tick)
end

function HomeNode:_ota(target, action)
    self:_set({ busy = action == "now" and "Starting update..." or "Checking..." })
    hn.update_firmware(action, function(status, body, via)
        self:_set({ busy = false, message = reason(status, body) .. (status ~= nil and via_text(via) or "") })
        if status == hn.ST_OK then self:_poll_ota(target) end
    end, target)
end

local OTA_TEXT = {
    idle = "Not checked yet", checking = "Checking...", uptodate = "Up to date",
    available = "Update available", notnewer = "Published build is not newer",
    downloading = "Downloading", rebooting = "Rebooting into new firmware",
    error = "Update failed",
}

function HomeNode:_build_ota(c, node)
    local o = node.ota
    if not o then return end
    local target = node.pub_hex
    c[#c + 1] = heading("Firmware update")
    local line = (OTA_TEXT[o.st] or o.st or "?")
    if o.st == "downloading" and o.pct then line = line .. " " .. o.pct .. "%" end
    if o.new and (o.st == "available" or o.st == "downloading" or o.st == "notnewer") then
        line = line .. ": " .. o.new
    end
    if o.st == "error" and o.err then line = line .. ": " .. o.err end
    c[#c + 1] = note(line .. " | channel " .. (o.ch or "?") ..
        (o.rb == "1" and " | last update rolled back" or ""))
    if node.role == "a" then
        c[#c + 1] = note("Only the owner can update this node.")
        return
    end
    local busy = o.st == "checking" or o.st == "downloading" or o.st == "rebooting"
    if busy then return end
    c[#c + 1] = ui.list_item({ title = "Check for update", on_press = function()
        self:_ota(target, "check")
    end })
    if o.st == "available" then
        c[#c + 1] = ui.list_item({ title = "Update now", subtitle = o.new,
            on_press = function()
                dialog.confirm({ title = "Update node?", message =
                    "The node downloads the new build over Wi-Fi, keeps repeating " ..
                    "meanwhile, then reboots.", ok_label = "Update" }, function()
                    self:_ota(target, "now")
                end)
            end })
    end
end

function HomeNode:_discover()
    self:_set({ busy = "Searching LAN and mesh...", found = nil, message = nil })
    hn.discover(function(list)
        self:_set({ busy = false, found = list,
                    message = #list == 0 and "No home node answered" or nil })
    end)
end

function HomeNode:_probe()
    dialog.prompt({ title = "Node address", message = "LAN IP of the home node",
                    placeholder = "192.168.1.50" }, function(ip)
        ip = (ip or ""):gsub("%s", "")
        if not ip:match("^%d+%.%d+%.%d+%.%d+$") then return end
        self:_set({ busy = "Asking " .. ip .. "...", found = nil })
        hn.probe(ip, function(list)
            self:_set({ busy = false, found = list,
                        message = #list == 0 and "No answer from " .. ip or nil })
        end)
    end)
end

function HomeNode:_pair_loop()
    local p = self._state.pairing
    if not p or not self._alive then return end
    if ez.system.millis() - p.started > PAIR_TIMEOUT_MS then
        self:_set({ pairing = false, message = "Pairing timed out" })
        return
    end
    hn.pair_step(p.info, function(state, text)
        if not self._alive or not self._state.pairing then return end
        if state == "paired" then
            self:_set({ pairing = false, found = nil, adding = false,
                        message = "Paired with " .. p.info.name })
            hn.refresh(nil, p.info.pub_hex)
        elseif state == "pending" then
            p.code = text
            self:_set({ pairing = p })
            ez.system.set_timer(3000, function() self:_pair_loop() end)
        else
            self:_set({ pairing = false, message = text })
        end
    end)
end

function HomeNode:_start_pair(info)
    info.pair_nc, info.pair_nn = nil, nil
    self:_set({ pairing = { info = info, code = nil, started = ez.system.millis() },
                message = nil })
    self:_pair_loop()
end

function HomeNode:_build_add(state, c)
    if state.pairing then
        local p = state.pairing
        c[#c + 1] = heading("Pairing with " .. p.info.name)
        local mine = hn.confirm_code(p.info)
        c[#c + 1] = ui.setting_status("Code: " .. (mine or "..."), "TEXT")
        c[#c + 1] = note(p.code and
            "The node shows a code. If it matches, press PRG on the node " ..
            "(or type `pair ok` on its serial console)." or
            "Asking the node...")
        if p.code and mine and p.code ~= mine then
            c[#c + 1] = note("Warning: the node reported a different code (" ..
                p.code .. "). Do not accept it.")
        end
        c[#c + 1] = ui.list_item({ title = "Cancel", on_press = function()
            self:_set({ pairing = false, message = "Pairing cancelled" })
        end })
        return
    end
    c[#c + 1] = heading("Add a home node")
    c[#c + 1] = ui.list_item({ title = "Find home nodes",
        subtitle = "LAN broadcast and mesh", on_press = function() self:_discover() end })
    c[#c + 1] = ui.list_item({ title = "Enter LAN address...",
        on_press = function() self:_probe() end })
    if state.found then
        c[#c + 1] = heading("Found")
        for _, n in ipairs(state.found) do
            local sub = (n.ip or "via mesh") ..
                (n.mine and " | yours" or
                 n.paired and (n.pair_window and " | pairing open" or " | paired") or " | unpaired")
            c[#c + 1] = ui.list_item({ title = n.name ~= "" and n.name or n.pub_hex:sub(1, 8),
                subtitle = sub, on_press = function() self:_start_pair(n) end })
        end
    end
end

-- Role cache in services.home_node: "o" primary owner, "s" other owner,
-- "a" admin, nil unknown.
local function role_text(node)
    return node.role == "o" and "owner (primary)" or node.role == "s" and "owner"
        or node.role == "a" and "admin" or "role ?"
end

local ADMIN_ROLE_TEXT = { primary = "owner (primary)", owner = "owner", admin = "admin" }

-- Shows a node's admin-list reply, or the error, and keeps the list.
function HomeNode:_admins_done(target, list, err)
    local admins = self._state.admins or {}
    if list then admins[target] = list end
    self:_set({ busy = false, admins = admins,
                message = err and ("Admins: " .. err) or nil })
end

-- Owner actions for one entry of the node's admin list.
function HomeNode:_admin_menu(target, e)
    local function run(label, fn)
        self:_set({ busy = label })
        fn(function(list, err) self:_admins_done(target, list, err) end)
    end
    local items = {}
    if e.role == "admin" then
        items[#items + 1] = { title = "Make owner", on_press = function()
            run("Promoting...", function(cb) hn.set_admin_role(e.id, "owner", cb, target) end)
        end }
    else
        items[#items + 1] = { title = "Make admin", subtitle = "Not allowed for the last owner",
            on_press = function()
                run("Demoting...", function(cb) hn.set_admin_role(e.id, "admin", cb, target) end)
            end }
        if e.role ~= "primary" then
            items[#items + 1] = { title = "Make primary owner",
                subtitle = "Mailbox keeps this owner's DMs (clears it)", on_press = function()
                    run("Saving...", function(cb) hn.set_primary(e.id, cb, target) end)
                end }
        end
    end
    items[#items + 1] = { title = "Remove", subtitle = "Node forgets this key", on_press = function()
        dialog.confirm({ title = "Remove key?", message = "Key " .. e.id ..
            " can no longer manage this node." }, function()
            run("Removing...", function(cb) hn.remove_admin(e.id, cb, target) end)
        end)
    end }
    local screen_mod = require("ezui.screen")
    local MenuDef = require("screens.dialog.menu")
    screen_mod.push(screen_mod.create(MenuDef, MenuDef.initial_state(items, "Admin " .. e.id)))
end

function HomeNode:_build_admins(state, c, node)
    local target = node.pub_hex
    c[#c + 1] = heading("Admins")
    local list = state.admins and state.admins[target]
    local is_owner = node.role == "o" or node.role == "s"
    if list then
        for _, e in ipairs(list) do
            local item = { title = e.id .. (e.mine and " (you)" or ""),
                           subtitle = ADMIN_ROLE_TEXT[e.role] or e.role }
            if is_owner then
                item.on_press = function() self:_admin_menu(target, e) end
            end
            c[#c + 1] = ui.list_item(item)
        end
        if not is_owner then c[#c + 1] = note("Only an owner can change this list.") end
    end
    c[#c + 1] = ui.list_item({ title = list and "Reload admin list" or "Show admin list",
        on_press = function()
            self:_set({ busy = "Loading..." })
            hn.admins(function(l, err) self:_admins_done(target, l, err) end, target)
        end })
end

function HomeNode:_build_list(state, c)
    local nodes = hn.get_nodes()
    if #nodes == 0 then
        c[#c + 1] = note("Pair this device with one or more ezOS home nodes to " ..
            "manage them and to collect DMs they stored while you were away.")
    else
        c[#c + 1] = heading("Paired nodes")
        for _, n in ipairs(nodes) do
            local st = n.status
            local sub = (n.ip or "mesh only") .. " | " .. role_text(n)
            if st and st.rx then
                sub = sub .. " | mbox " .. (st.mbox or "?") .. " | link " .. (st.link or "?")
                local b = hn.battery(n)
                if b then sub = sub .. " | batt " .. b.pct .. "%" end
            elseif n.status_error then
                sub = sub .. " | " .. n.status_error
            end
            local pub_hex = n.pub_hex
            c[#c + 1] = ui.list_item({ title = n.name ~= "" and n.name or pub_hex:sub(1, 8),
                subtitle = sub, on_press = function()
                    self:_set({ selected = pub_hex, message = nil })
                end })
        end
        c[#c + 1] = ui.list_item({ title = "Refresh all", on_press = function() self:_refresh() end })
        c[#c + 1] = ui.list_item({ title = "Collect from all", subtitle = "Fetch stored DMs",
            on_press = function()
                self:_set({ busy = "Collecting..." })
                hn.collect(function(n, err)
                    self:_set({ busy = false, message = err and ("Collect: " .. err) or
                        (n .. " message(s) collected") })
                    hn.refresh()
                end)
            end })
    end
    if state.adding or state.pairing or #nodes == 0 then
        self:_build_add(state, c)
    elseif #nodes < hn.MAX_NODES then
        c[#c + 1] = ui.list_item({ title = "Add a home node", on_press = function()
            self:_set({ adding = true, message = nil })
        end })
    end
end

function HomeNode:_build_node(state, c, node)
    local target = node.pub_hex
    local st = node.status or {}
    c[#c + 1] = heading(node.name ~= "" and node.name or node.pub_hex:sub(1, 8))
    c[#c + 1] = note(string.format("%s | id %s | %s%s", node.ip or "mesh only",
        node.pub_hex:sub(1, 8), role_text(node),
        node.last_via and (" | last via " .. (node.last_via == "lan" and "LAN" or "mesh")) or ""))
    if st.rx then
        c[#c + 1] = note(string.format("rx %s  tx %s  nodes %s  rssi %s  link %s  wifi %s",
            st.rx, st.tx or "?", st.nodes or "?", st.rssi or "?", st.link or "?", st.wifi or "?"))
    end
    local b = hn.battery(node)
    if b then
        local chg = b.charge == "unknown" and "" or (" | " .. b.charge)
        c[#c + 1] = ui.setting_status(string.format("Battery %d%% (%s mV)%s", b.pct,
            b.mv and tostring(b.mv) or "?", chg), b.pct <= (tonumber(ez.storage.get_pref("hn_batt_low", 20)) or 20) and "RED" or "TEXT")
    elseif st.batt == "none" then
        c[#c + 1] = note("Battery: no reading")
    end
    if st.fw then
        local own = hn.own_version()
        local line
        if st.fw == "old" then
            line = "Firmware: older build without a version, update it"
        elseif own and own ~= st.fw then
            line = "Firmware " .. st.fw .. " | this T-Deck " .. own
        else
            line = "Firmware " .. st.fw .. (own and " (same as this T-Deck)" or "")
        end
        c[#c + 1] = note(line)
    end

    self:_build_ota(c, node)

    c[#c + 1] = heading("Mailbox")
    c[#c + 1] = note(string.format("Stored messages: %s | away: %s",
        st.mbox or "?", st.away or "?"))
    if node.role == "s" or node.role == "a" then
        c[#c + 1] = note("The mailbox stores the primary owner's DMs.")
    end
    c[#c + 1] = ui.list_item({ title = "Collect now", subtitle = "Fetch stored DMs",
        on_press = function()
            self:_set({ busy = "Collecting..." })
            hn.collect(function(n, err)
                self:_set({ busy = false, message = err and ("Collect: " .. err) or
                    (n .. " message(s) collected") })
                hn.refresh(nil, target)
            end, target)
        end })
    c[#c + 1] = ui.list_item({ title = "Sync contacts",
        subtitle = "Send contact hashes for the mailbox filter",
        on_press = function()
            self:_set({ busy = "Syncing..." })
            hn.sync_contacts(function(status, body)
                self:_set({ busy = false, message = reason(status, body) })
            end, target)
        end })

    c[#c + 1] = heading("Radio")
    c[#c + 1] = ui.setting_row(ui.toggle("Repeat", st["repeat"] ~= "off", {
        on_change = function(v) self:_command(target, v and "repeat on" or "repeat off") end }))
    c[#c + 1] = ui.setting_row(ui.toggle("Mute RF receive (bench)", st.rfmute == "on", {
        on_change = function(v) self:_command(target, v and "rfmute on" or "rfmute off") end }))
    c[#c + 1] = ui.list_item({ title = "TX power", subtitle = (st.txpower or "?") .. " dBm",
        on_press = function()
            dialog.prompt({ title = "TX power", message = "dBm, -9 to 22",
                            value = st.txpower or "22" }, function(v)
                local n = tonumber(v)
                if n then self:_command(target, "txpower " .. math.floor(n)) end
            end)
        end })

    self:_build_admins(state, c, node)

    c[#c + 1] = heading("Node")
    c[#c + 1] = ui.list_item({ title = "Refresh status", on_press = function() self:_refresh(target) end })
    c[#c + 1] = ui.list_item({ title = "Reboot node", on_press = function()
        dialog.confirm({ title = "Reboot node?", message = "The node restarts in a few seconds." },
            function() self:_command(target, "reboot") end)
    end })
    if node.role ~= "a" then
        c[#c + 1] = ui.list_item({ title = "Unpair", subtitle = "Node forgets ALL admins and mail",
            on_press = function()
                dialog.confirm({ title = "Unpair?", message =
                    "The node forgets every admin key (also other devices) " ..
                    "and stored messages." }, function()
                    self:_set({ busy = "Unpairing..." })
                    hn.forget(true, function()
                        self:_set({ busy = false, selected = false, message = "Unpaired" })
                    end, target)
                end)
            end })
    end
    c[#c + 1] = ui.list_item({ title = "Forget locally",
        subtitle = "Remove from this T-Deck only",
        on_press = function()
            dialog.confirm({ title = "Forget node?", message =
                "This T-Deck stops using the node. The node keeps its admin list." }, function()
                hn.forget(false, nil, target)
                self:_set({ selected = false, message = "Forgotten" })
            end)
        end })
end

function HomeNode:build(state)
    local c = {}
    if state.busy then
        c[#c + 1] = require("ezui.load_state").status(state.busy)
    elseif state.message then
        c[#c + 1] = ui.setting_status(state.message, "TEXT")
    end
    local node = state.selected and hn.get_node(state.selected)
    if node then
        self:_build_node(state, c, node)
    else
        self:_build_list(state, c)
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar(node and "Home node" or "Home nodes", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, c)),
    })
end

function HomeNode:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then
        -- Back steps out of the node detail, a running pairing or the
        -- add section before leaving the screen.
        if self._state.selected and hn.get_node(self._state.selected) then
            self:set_state({ selected = false, message = nil })
            return "handled"
        elseif self._state.pairing then
            self:set_state({ pairing = false, message = "Pairing cancelled" })
            return "handled"
        elseif self._state.adding then
            self:set_state({ adding = false, found = false })
            return "handled"
        end
        return "pop"
    end
    return nil
end

return HomeNode
