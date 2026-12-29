local ui = require("ezui")
local screen = require("ezui.screen")
local QR = { title = "My contact QR", fullscreen = true }

function QR.url(name, key)
    if type(key) ~= "string" or #key ~= 64 or key:find("[^%x]") then
        return nil, "Public identity unavailable"
    end
    local escaped = (name or ""):gsub("[^A-Za-z0-9_.~-]", function(c)
        return string.format("%%%02X", c:byte())
    end)
    return "meshcore://contact/add?name=" .. escaped .. "&public_key=" .. key .. "&type=1"
end

require("ezui.node").register("contact_qr", {
    measure = function(_, w, h) return w, h end,
    draw = function(n, d, x, y, w, h)
        d.fill_rect(x, y, w, h, 0xFFFF)
        local rows = n.rows
        local scale = math.floor(math.min(w, h) / (#rows + 8))
        local left = x + math.floor((w - #rows * scale) / 2)
        local top = y + math.floor((h - #rows * scale) / 2)
        for j, row in ipairs(rows) do
            for i = 1, #row do
                if row:sub(i,i) == "1" then
                    d.fill_rect(left + (i-1)*scale, top + (j-1)*scale, scale, scale, 0)
                end
            end
        end
    end,
})

function QR:on_enter()
    if self._state.rows or self._state.error then return end
    -- state.url is set when opened through open_url (e.g. a channel
    -- share link); otherwise show this node's own contact link.
    local url, err = self._state.url, nil
    if not url then
        url, err = QR.url(ez.mesh.get_node_name(), ez.mesh.get_public_key_hex())
    end
    local rows
    if url then rows, err = ez.display.qr_encode(url) end
    self:set_state({ rows = rows, error = err })
end
function QR:build(state)
    if not state.rows then
        return ui.text_widget(state.error or "Loading QR...", { wrap = true })
    end
    return { type = "contact_qr", rows = state.rows, grow = 1 }
end
function QR:handle_key(key)
    if key.special == "BACKSPACE" or key.special == "ESCAPE" then return "pop" end
end
function QR.open()
    screen.push(screen.create(QR, {}))
end
--- Show an arbitrary meshcore:// link as a full-screen QR code.
function QR.open_url(url, title)
    local def = {}
    for k, v in pairs(QR) do def[k] = v end
    def.title = title or QR.title
    screen.push(screen.create(def, { url = url }))
end
return QR
