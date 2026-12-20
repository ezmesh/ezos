package.path='lua/?.lua;lua/?/init.lua;'..package.path
local fmt=require('util.backup_format')
local prefs={screen_bright=101,joined_channels='private|test-only-password|0',wifi_pass='MUST NOT EXPORT',hn_node='MUST NOT EXPORT'}
local disk={['/sd']=true,['/sd/assets']=true,['/sd/assets/example.txt']='asset'}
local journal={pending='',retired=false,held=false,keep=false}
local source_identity='test identity'; local staged; local restarted=false; local fail_path
local bundles={}; local counter=0
fmt.seal=function(state,pass)
    counter=counter+1; local blob='encrypted-fixture-'..counter
    bundles[blob]={state=fmt.decode(fmt.encode(state)),pass=pass}
    return blob
end
fmt.open=function(blob,pass)
    local b=assert(bundles[blob],'damaged fixture')
    assert(b.pass==pass,'wrong passphrase')
    return fmt.decode(fmt.encode(b.state)),{created=123,label='test'}
end
local function listing(dir)
    local out={}
    for p,v in pairs(disk) do
        if p:sub(1,#dir+1)==dir..'/' then
            local name=p:sub(#dir+2)
            if not name:find('/') then out[#out+1]={name=name,is_dir=v==true} end
        end
    end
    return out
end
local contacts={a={name='Peer',notes='',ack=true}}
package.loaded['services.contacts']={
    get_all=function() return {{pub_key_hex=string.rep('a',64),name='Peer',notes='',ack_enabled=true}} end,
    restore_backup=function(c) contacts=c; return true end,
}
package.loaded['services.direct_messages']={backup_history=function() return '{}' end}
package.loaded['services.channels']={backup_history=function() return '{}' end}
ez={storage={
    get_pref=function(k,d) if prefs[k]==nil then return d end return prefs[k] end,
    set_pref=function(k,v) prefs[k]=v; return true end,
    is_sd_available=function() return true end,
    exists=function(p) return disk[p]~=nil end,
    mkdir=function(p) disk[p]=true; return true end,
    list_dir=listing,
    file_size=function(p) return type(disk[p])=='string' and #disk[p] or -1 end,
    read_file=function(p) return disk[p] end,
    write_file=function(p,s) if p==fail_path then return false end disk[p]=s; return true end,
    rename=function(a,b) if disk[a]==nil then return false end disk[b]=disk[a]; disk[a]=nil; return true end,
    remove=function(p) disk[p]=nil; return true end,
    json_decode=function(s) return s=='{}' and {} or nil end,
},identity={
    backup_record=function() return source_identity end,
    validate_backup=function(s) return s=='test identity' end,
    stage_backup=function(s) assert(journal.pending~=''); staged=s; return true end,
    backup_status=function() return journal end,
    backup_control=function(action,path,keep)
        journal.held=true
        if action=='begin' then journal.pending=path; journal.keep=keep
        elseif action=='finish' then journal.pending=''
        elseif action=='retire' then journal.retired=true end
        return true
    end,
},crypto={random_bytes=function() return 'random' end,bytes_to_hex=function() return 'abcd' end},
mesh={get_node_name=function() return 'test' end},system={restart=function() restarted=true end}}
local b=require('services.backup')
local path=b.create('test-passphrase',{assets=true,history=true})
local state,summary=b.inspect(path,'test-passphrase')
assert(summary.contacts==1 and summary.channels==1 and summary.files==3)
assert(not state.prefs.wifi_pass and not state.prefs.hn_node)
assert(not journal.held and prefs.screen_bright==101)
assert(#b.list()==1)
assert(not pcall(b.inspect,path,'incorrect'))
assert(not journal.held)
local modified=fmt.decode(fmt.encode(state)); modified.files['/fs/boot.lua']='bad'
assert(not pcall(b.validate,modified))
modified=fmt.decode(fmt.encode(state)); modified.prefs.hn_node='bad'
assert(not pcall(b.validate,modified))
modified=fmt.decode(fmt.encode(state)); modified.contacts[string.rep('a',64)].ack='bad'
assert(not pcall(b.validate,modified))
local loop=function() end; _G.main_loop=loop
fail_path='/sd/assets/example.txt.bkp-tmp'
assert(not pcall(b.restore,path,'test-passphrase',true))
assert(journal.pending==path and journal.held and not restarted and _G.main_loop==loop)
assert(not pcall(b.restore,path,'test-passphrase',false)) -- preserve journal choice
fail_path=nil
assert(b.restore(path,'test-passphrase',true,function(phase)
    if phase=='Reboot required' then assert(b.applying, 'final progress must not yield to the paused UI loop') end
end))
assert(not b.applying)
assert(journal.pending=='' and restarted and staged==nil and _G.main_loop==loop)
assert(prefs.wifi_pass=='MUST NOT EXPORT' and prefs.hn_node=='MUST NOT EXPORT')
assert(b.restore(path,'test-passphrase',false)); assert(staged=='test identity')
source_identity='different identity'
assert(not pcall(b.retire,path,'test-passphrase')); assert(not journal.retired)
source_identity='test identity'; assert(b.retire(path,'test-passphrase')); assert(journal.retired)
print('Backup service: selection, validation, journal retry, keep identity, retirement: PASS')
