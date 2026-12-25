local ui = require('ezui')
local theme = require('ezui.theme')
require('ezui.node').register('radio_history', {
    -- Shorter graphs on compact panels so the text below them stays on screen.
    measure = function(_, w) return w, theme.M.COMPACT and 30 or 52 end,
    draw = function(n, d, x, y, w, h)
        d.fill_rect(x, y, w, h, theme.color('S1'))
        d.draw_hline(x, y+h-1, w, theme.color('LINE'))
        for i, m in ipairs(n.data.minutes) do
            local value
            if n.noise then value = m.noise_dbm and (m.noise_dbm + 140) / 100
            else
                local duration = i == 60 and math.max(1, n.data.elapsed_ms) * 1000 or 60000000
                value = (m.tx_us + m.rx_us) / duration
            end
            if value then
                local height = math.max(1, math.floor(math.max(0, math.min(1, value)) * (h-2)))
                d.fill_rect(x + math.floor((i-1)*w/60), y+h-1-height,
                    math.max(1, math.floor(w/60)-1), height, theme.color(n.noise and 'AMBER' or 'ACCENT'))
            end
        end
    end,
})
local Screen = { title = 'Radio monitor' }
function Screen:update()
    local t = ez.system.millis() // 1000
    if t ~= self._second then self._second = t; self:set_state({}) end
end
function Screen:build()
    local data = ez.radio.monitor()
    local rows = {}
    local function text(s) rows[#rows+1] = ui.paragraph(s, { wrap = false, pad = 0 }) end
    if not data then text('Radio unavailable') else
        local m = data.minutes[60]
        text('Estimated airtime: 0-100%')
        rows[#rows+1] = { type = 'radio_history', data = data }
        text(string.format('Now TX %.2f%% RX %.2f%%', m.tx_us / math.max(1,data.elapsed_ms) / 10,
            m.rx_us / math.max(1,data.elapsed_ms) / 10))
        text('Listening RSSI: -140 to -40 dBm')
        rows[#rows+1] = { type = 'radio_history', data = data, noise = true }
        text(m.noise_dbm and string.format('Mean %.1f dBm (%d samples)', m.noise_dbm, m.samples) or 'No RSSI samples yet')
        text('Last hour -> now; 1 bar/minute')
        text('RX type counts since boot:')
        local names = {'REQ','RESPONSE','DM','ACK','ADVERT','CHANNEL','DATA','ANON','PATH','TRACE','MULTIPART','CONTROL'}
        for i, count in ipairs(data.types) do
            text(string.format('%s: %d', names[i] or (i == 16 and 'CUSTOM' or ('Type '..(i-1))), count))
        end
        text('RX hops since boot (nonzero):')
        local any = false
        for i, count in ipairs(data.hops) do
            if count > 0 then text(string.format('%d hops: %d', i-1, count)); any = true end
        end
        if not any then text('No packets yet') end
        text('Decoded airtime only; not all traffic.')
        text('RSSI may include packets/interference.')
    end
    return ui.vbox({ gap = 2 }, {
        ui.scroll({ grow = 1 }, ui.vbox({ gap = 2 }, rows)), ui.hint_bar({{'back','back'}}),
    })
end
function Screen:handle_key(key)
    if key.special == 'BACKSPACE' or key.special == 'ESCAPE' then return 'pop' end
end
return Screen
