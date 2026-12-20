local ui, dialog, sos = require('ezui'), require('ezui.dialog'), require('services.sos')
local S = { title = 'SOS' }
function S:update()
    local t = ez.system.millis() // 1000
    if self._second ~= t then self._second = t; self:set_state({}) end
end
function S:build(state)
    local rows = {}
    local function item(title, fn) rows[#rows+1] = ui.list_item({title=title, on_press=fn}) end
    rows[#rows+1] = ui.text_widget(sos.active() and 'SOS ACTIVE' or 'SOS stopped', {color='RED'})
    rows[#rows+1] = ui.text_widget((state.error ~= '' and state.error) or sos.status or 'Alt+Shift+S opens SOS', {wrap=true})
    item(sos.active() and 'Stop SOS' or 'Start SOS...', function()
        if sos.active() then sos.stop(); self:set_state({}); return end
        dialog.confirm({title='Send SOS?', message='Send your location repeatedly to selected contacts?', ok_label='Start SOS'}, function()
            local ok, err = sos.start(); self:set_state({error=ok and '' or err})
        end)
    end)
    rows[#rows+1] = ui.text_widget('Back leaves screen; Stop SOS ends sending.', {wrap=true})
    if not sos.active() then
        item('Interval: ' .. sos.interval() .. ' min', function()
            dialog.prompt({title='Interval (1-60 min)',value=tostring(sos.interval())}, function(v)
                local n=tonumber(v)
                local ok=n and n==math.floor(n) and n>=1 and n<=60 and ez.storage.set_pref('sos_interval',tostring(n))
                self:set_state({error=ok and '' or 'Use 1-60 whole minutes; save may fail'})
            end)
        end)
        item('Message: ' .. sos.message(), function()
            dialog.prompt({title='SOS message (40 chars)',value=sos.message()}, function(v)
                local ok=ez.storage.set_pref('sos_message',v:gsub('[^ -~]','?'):sub(1,40))
                self:set_state({error=ok and '' or 'Could not save'})
            end)
        end)
        local selected={}
        for _,k in ipairs(sos.contacts()) do selected[k]=true end
        for _,c in ipairs(require('services.contacts').get_all()) do
            item((selected[c.pub_key_hex] and '[x] ' or '[ ] ') .. c.name:gsub('[^ -~]','?'), function()
                self:set_state({error=sos.toggle_contact(c.pub_key_hex) and '' or 'Maximum 4 contacts; save may fail'})
            end)
        end
    end
    return ui.vbox({gap=0,bg='BG'}, {ui.title_bar('SOS',{back=true}),ui.scroll({grow=1},ui.vbox({gap=2},rows)),ui.hint_bar({{'enter','select'},{'back','back'}})})
end
function S:handle_key(key) if key.special=='BACKSPACE' or key.special=='ESCAPE' then return 'pop' end end
return S
