local ui=require('ezui')
local screen=require('ezui.screen')
local dialog=require('ezui.dialog')
local backup=require('services.backup')
local M={title='Backup'}

-- A dedicated masked prompt: no passphrase in text captures, logs, or preferences.
local Secret={title='Backup passphrase',text_entry=true}
function Secret:build(s)
    return ui.vbox({gap=8}, {
        ui.title_bar(s.title or 'Backup passphrase',{back=true}),
        ui.text_widget(s.message or 'Passphrase (12+ characters)',{wrap=true}),
        ui.text_widget(string.rep('*',math.min(#(s.pass or ''),32)),{font='mono'}),
        ui.text_widget(tostring(#(s.pass or ''))..' characters',{color='TEXT_MUTED'}),
        ui.hint_bar({{'enter','continue'},{'alt+d','delete'},{'back','cancel'}}),
    })
end
function Secret:on_exit() self._state.pass=nil end
function Secret:handle_key(k)
    local s=self._state
    if k.special=='BACKSPACE' or k.special=='ESCAPE' then return 'pop' end
    if k.special=='ENTER' then
        local pass=s.pass or ''; local cb=s.done
        screen.pop(); cb(pass); return 'handled'
    end
    if k.alt and k.character and k.character:lower()=='d' then s.pass=(s.pass or ''):sub(1,-2)
    elseif k.character and not k.alt and k.character:match('^[ -~]$') and #(s.pass or '')<256 then
        s.pass=(s.pass or '')..k.character
    end
    self:set_state({}); return 'handled'
end
local function secret(title,message,done)
    screen.push(screen.create(Secret,{title=title,message=message,pass='',done=done}))
end
function M.initial_state() return {history=false,assets=true,keep=false,message='',percent=0} end
function M:on_enter()
    local status=ez.identity.backup_status()
    local keep=self._state.keep==true
    if status.pending and status.pending~='' then keep=status.keep==true end
    self:set_state({retired=status.retired,pending=status.pending or '',keep=keep})
end
function M:on_exit() self._cancelled=true end
function M:run(fn,done)
    if self._state.busy then return end
    self._cancelled=false
    self:set_state({busy=true,message='Working...',percent=0})
    spawn(function()
        wait_ms(40)
        local ok,result=pcall(fn,function(message,percent)
            if self._cancelled then error('Cancelled',0) end
            self:set_state({message=message,percent=percent})
            -- Only yield before mutation. The restore journal keeps RF stopped,
            -- and restore() suppresses the UI loop while applying the bundle.
            if not backup.applying and not (ez.identity.backup_status().pending or ''):match('%S') then wait_ms(40) end
            if self._cancelled then error('Cancelled',0) end
        end)
        self:set_state({busy=false,message=ok and 'Done' or tostring(result)})
        self:on_enter() -- Surface a restore journal immediately after an apply failure.
        if ok and done then done(result) end
    end)
end
function M:create(transfer)
    local function start()
        secret('Create backup','Use 12+ characters. No recovery if forgotten.',function(pass)
            if #pass<12 then self:set_state({message='Use at least 12 characters'}); return end
            secret('Confirm passphrase','Type the same passphrase again.',function(confirm)
                if pass~=confirm then self:set_state({message='Passphrases differ'}); return end
                local opts={history=self._state.history,assets=self._state.assets}
                self:run(function(progress)
                    local path=backup.create(pass,opts,progress)
                    if transfer then backup.retire(path,pass) end
                    pass=nil; confirm=nil
                    return path
                end,function(path)
                    self:set_state({message=(transfer and 'Retired. Saved: ' or 'Saved: ')..path,retired=transfer or self._state.retired})
                    require('services.notifications').post({title='Backup saved',body=path,source='system'})
                end)
            end)
        end)
    end
    if transfer then
        dialog.confirm({title='Transfer identity?',message='Create and verify a backup, then stop this device radio permanently. Restore on the replacement. Do not unretire while the replacement is active.',ok_label='Transfer'},start)
    else start() end
end
function M:restore(path)
    local keep=self._state.keep==true
    secret('Restore backup','Enter the backup passphrase.',function(pass)
        self:run(function() local _,summary=backup.inspect(path,pass); return summary end,function(summary)
            local function confirm_restore()
                dialog.confirm({title='Overwrite current state?',message=summary.contacts..' contacts, '..summary.channels..' channels, '..(summary.messages or 0)..' messages, '..summary.files..' files ('..summary.bytes..' bytes). '
                    ..(keep and 'Keep this identity. ' or 'Replace identity. Keep the original device powered off, even if recovered. ')
                    ..(summary.wrapped and 'Original identity passphrase is also required at boot. ' or '')
                    ..'Included preferences and files overwrite current values. Restart follows.',ok_label='Restore'},function()
                    self:run(function(progress) return backup.restore(path,pass,keep,progress) end)
                end,function() pass=nil end)
            end
            confirm_restore()
        end)
    end)
end
function M:build(s)
    local items={ui.text_widget(s.message or '',{wrap=true})}
    if s.busy then
        items[#items+1]=ui.progress((s.percent or 0)/100)
    elseif (s.pending or '')~='' then
        items[#items+1]=ui.text_widget('Restore interrupted. Radio is stopped. Insert the original backup SD and retry.',{wrap=true})
        items[#items+1]=ui.list_item({title='Resume restore',on_press=function() self:restore(s.pending) end})
    else
        items[#items+1]=ui.list_item({title='History: '..(s.history and 'include' or 'omit'),on_press=function() self:set_state({history=not s.history}) end})
        items[#items+1]=ui.list_item({title='Tracks / assets: '..(s.assets and 'include' or 'omit'),on_press=function() self:set_state({assets=not s.assets}) end})
        items[#items+1]=ui.list_item({title='Create backup',on_press=function() self:create(false) end})
        items[#items+1]=ui.list_item({title='Transfer identity',on_press=function() self:create(true) end})
        items[#items+1]=ui.list_item({title='Restore from backup...',on_press=function() self:set_state({files=backup.list()}) end})
        if s.files then items[#items+1]=ui.list_item({title='Restore identity: '..(s.keep and 'keep this device' or 'use backup'),on_press=function() self:set_state({keep=not s.keep}) end}) end
        for _,path in ipairs(s.files or {}) do
            items[#items+1]=ui.list_item({title=path:match('[^/]+$'),on_press=function() self:restore(path) end})
        end
        if s.files and #s.files==0 then items[#items+1]=ui.text_widget('No backups in /sd/backups') end
        if s.retired then
            items[#items+1]=ui.text_widget('RETIRED - radio stopped',{color='ACCENT'})
            items[#items+1]=ui.list_item({title='Unretire this device',on_press=function()
                dialog.confirm({title='Unretire?',message='Only continue if every replacement using this identity is powered off. Reboot to resume radio.',ok_label='Unretire'},function()
                    if ez.identity.backup_control('unretire') then ez.system.restart() end
                end)
            end})
        end
    end
    return ui.vbox({gap=0},{ui.title_bar('Backup',{back=true}),
        ui.scroll({grow=1},ui.vbox({gap=4},items)),ui.hint_bar({{'enter','select'},{'back','back'}})})
end
function M:handle_key(k)
    if k.special=='BACKSPACE' or k.special=='ESCAPE' then return 'pop' end
end
return M
