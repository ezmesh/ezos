-- Settings -> Home node (issue #185).
--
-- Unpaired: find home nodes (LAN broadcast + mesh) or probe a LAN
-- address, then pair. Pairing shows a 6-digit code that must match the
-- node's OLED; the user accepts on the node (PRG button) and this
-- screen keeps asking until the node confirms.
--
-- Paired: node status, repeat / RF-mute toggles, TX power, stored
-- message count, Collect now, Sync contacts, Unpair. All changes go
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
    }
end

function HomeNode:_set(t)
    if self._alive then self:set_state(t) end
end

function HomeNode:on_enter()
    self._alive = true
    if self._sub then return end
    self._sub = ez.bus.subscribe("home_node/changed", function()
        self:_set({})
    end)
    if hn.get_node() and not hn.get_status() then self:_refresh() end
end

function HomeNode:on_exit()
    self._alive = false
    if self._sub then ez.bus.unsubscribe(self._sub); self._sub = nil end
end

local function reason(status, body)
    if status == nil then return body or "no answer" end
    return (body or ""):gsub("[^\32-\126]", "?")
end

function HomeNode:_refresh()
    self:_set({ busy = "Asking the node..." })
    hn.refresh(function(status, body)
        self:_set({ busy = false,
                    message = status == hn.ST_OK and "Updated" or reason(status, body) })
    end)
end

function HomeNode:_command(text, label)
    self:_set({ busy = label or "Sending..." })
    hn.request(text, function(status, body)
        local msg = reason(status, body)
        self:_set({ busy = false, message = msg })
        if status == hn.ST_OK then hn.refresh() end
    end)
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
            self:_set({ pairing = false, found = nil, message = "Paired with " .. p.info.name })
            hn.refresh()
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
    self:_set({ pairing = { info = info, code = nil, started = ez.system.millis() },
                message = nil })
    self:_pair_loop()
end

local function heading(text)
    return ui.padding({ 10, 8, 4, 8 }, ui.text_widget(text, { color = "ACCENT", font = "ark12" }))
end

local function note(text)
    return ui.padding({ 2, 8, 6, 8 },
        ui.text_widget(text, { wrap = true, color = "TEXT_MUTED", font = "ark12" }))
end

function HomeNode:_build_unpaired(state, c)
    if state.pairing then
        local p = state.pairing
        c[#c + 1] = heading("Pairing with " .. p.info.name)
        c[#c + 1] = ui.padding({ 6, 8, 2, 8 },
            ui.text_widget("Code: " .. hn.confirm_code(p.info.pub), { font = "ark12" }))
        c[#c + 1] = note(p.code and
            "The node shows a code. If it matches, press PRG on the node " ..
            "(or type `pair ok` on its serial console)." or
            "Asking the node...")
        if p.code and p.code ~= hn.confirm_code(p.info.pub) then
            c[#c + 1] = note("Warning: the node reported a different code (" ..
                p.code .. "). Do not accept it.")
        end
        c[#c + 1] = ui.list_item({ title = "Cancel", on_press = function()
            self:_set({ pairing = false, message = "Pairing cancelled" })
        end })
        return
    end
    c[#c + 1] = note("Pair this device with an ezOS home node to manage it " ..
        "and to collect DMs it stored while you were away.")
    c[#c + 1] = ui.list_item({ title = "Find home nodes",
        subtitle = "LAN broadcast and mesh", on_press = function() self:_discover() end })
    c[#c + 1] = ui.list_item({ title = "Enter LAN address...",
        on_press = function() self:_probe() end })
    if state.found then
        c[#c + 1] = heading("Found")
        for _, n in ipairs(state.found) do
            local sub = (n.ip or "via mesh") ..
                (n.paired and (n.pair_window and " | pairing open" or " | paired") or " | unpaired")
            c[#c + 1] = ui.list_item({ title = n.name ~= "" and n.name or n.pub_hex:sub(1, 8),
                subtitle = sub, on_press = function() self:_start_pair(n) end })
        end
    end
end

function HomeNode:_build_paired(state, c)
    local node = hn.get_node()
    local st = hn.get_status() or {}
    c[#c + 1] = heading(node.name ~= "" and node.name or node.pub_hex:sub(1, 8))
    c[#c + 1] = note(string.format("%s | id %s", node.ip or "mesh only", node.pub_hex:sub(1, 8)))
    if st.rx then
        c[#c + 1] = note(string.format("rx %s  tx %s  nodes %s  rssi %s  link %s  wifi %s",
            st.rx, st.tx or "?", st.nodes or "?", st.rssi or "?", st.link or "?", st.wifi or "?"))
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

    c[#c + 1] = heading("Mailbox")
    c[#c + 1] = note(string.format("Stored messages: %s | away: %s",
        st.mbox or "?", st.away or "?"))
    c[#c + 1] = ui.list_item({ title = "Collect now", subtitle = "Fetch stored DMs",
        on_press = function()
            self:_set({ busy = "Collecting..." })
            hn.collect(function(n, err)
                self:_set({ busy = false, message = err and ("Collect: " .. err) or
                    (n .. " message(s) collected") })
                hn.refresh()
            end)
        end })
    c[#c + 1] = ui.list_item({ title = "Sync contacts",
        subtitle = "Send contact hashes for the mailbox filter",
        on_press = function()
            self:_set({ busy = "Syncing..." })
            hn.sync_contacts(function(status, body)
                self:_set({ busy = false, message = reason(status, body) })
            end)
        end })

    c[#c + 1] = heading("Radio")
    c[#c + 1] = ui.padding({ 2, 6, 2, 6 }, ui.toggle("Repeat", st["repeat"] ~= "off", {
        on_change = function(v) self:_command(v and "repeat on" or "repeat off") end }))
    c[#c + 1] = ui.padding({ 2, 6, 2, 6 }, ui.toggle("Mute RF receive (bench)", st.rfmute == "on", {
        on_change = function(v) self:_command(v and "rfmute on" or "rfmute off") end }))
    c[#c + 1] = ui.list_item({ title = "TX power", subtitle = (st.txpower or "?") .. " dBm",
        on_press = function()
            dialog.prompt({ title = "TX power", message = "dBm, -9 to 22",
                            value = st.txpower or "22" }, function(v)
                local n = tonumber(v)
                if n then self:_command("txpower " .. math.floor(n)) end
            end)
        end })

    c[#c + 1] = heading("Node")
    c[#c + 1] = ui.list_item({ title = "Refresh status", on_press = function() self:_refresh() end })
    c[#c + 1] = ui.list_item({ title = "Reboot node", on_press = function()
        dialog.confirm({ title = "Reboot node?", message = "The node restarts in a few seconds." },
            function() self:_command("reboot") end)
    end })
    c[#c + 1] = ui.list_item({ title = "Unpair", subtitle = "Forget this node and clear its mailbox",
        on_press = function()
            dialog.confirm({ title = "Unpair?", message =
                "The node forgets all admin keys and stored messages." }, function()
                self:_set({ busy = "Unpairing..." })
                hn.forget(true, function()
                    self:_set({ busy = false, message = "Unpaired" })
                end)
            end)
        end })
    c[#c + 1] = ui.list_item({ title = "Forget locally",
        subtitle = "Use when the node is gone or was reset",
        on_press = function()
            hn.forget(false)
            self:_set({ message = "Forgotten" })
        end })
end

function HomeNode:build(state)
    local c = {}
    if state.busy then
        c[#c + 1] = ui.padding({ 6, 8, 2, 8 },
            ui.text_widget(state.busy, { color = "ACCENT", font = "ark12" }))
    elseif state.message then
        c[#c + 1] = ui.padding({ 6, 8, 2, 8 },
            ui.text_widget(state.message, { wrap = true, font = "ark12" }))
    end
    if hn.get_node() then
        self:_build_paired(state, c)
    else
        self:_build_unpaired(state, c)
    end
    return ui.vbox({ gap = 0, bg = "BG" }, {
        ui.title_bar("Home node", { back = true }),
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 0 }, c)),
    })
end

function HomeNode:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
    return nil
end

return HomeNode
