package.path='lua/?.lua;lua/?/init.lua;'..package.path
local pushed,confirmation
local writes=0
package.loaded.ezui={}
package.loaded['ezui.screen']={create=function(def,state) return {def=def,state=state} end,push=function(s) pushed=s end}
package.loaded['ezui.dialog']={confirm=function(opts,ok,cancel) confirmation={opts=opts,ok=ok,cancel=cancel} end}
package.loaded['services.backup']={inspect=function() return {},{contacts=2,channels=1,files=0,bytes=0} end,
    restore=function() writes=writes+1 end,create=function() writes=writes+1 end}
ez={identity={backup_status=function() return {pending='',retired=false} end}}
local M=require('screens.settings.backup')
local self={_state=M.initial_state()}
setmetatable(self,{__index=M})
function self:set_state(t) for k,v in pairs(t) do self._state[k]=v end end
function self:run(fn,done) local result=fn(function() end); if done then done(result) end end
self:on_enter()
self._state.keep=true
self:restore('/sd/backups/test.ezbkp')
self:on_enter() -- returning from the secret prompt must preserve the choice
assert(self._state.keep)
pushed.state.done('test-passphrase')
assert(confirmation.opts.message:find('Keep this identity',1,true))
assert(writes==0)
confirmation.cancel()
self._state.keep=false
self:restore('/sd/backups/test.ezbkp'); self:on_enter(); pushed.state.done('test-passphrase')
assert(confirmation.opts.message:find('Keep the original device powered off',1,true))
assert(writes==0)
confirmation.cancel()
self:create(true)
assert(confirmation.opts.title=='Transfer identity?' and writes==0)
assert(self:handle_key({special='BACKSPACE'})=='pop')
print('Backup UI: identity choice survives prompts, dry run and Back cancellation: PASS')

local status={pending='/sd/backups/pending.ezbkp',keep=false,held=true}
ez.identity.backup_status=function() return status end
self._state.keep=true; self:on_enter(); assert(self._state.keep==false)
-- Home-node admin must pause before touching counters, key cache or sockets.
package.loaded['services.home_node']=nil
local home=require('services.home_node')
local paused=false
home.request('collect 3',function(st,err) paused=st==nil and err:find('paused')~=nil end)
assert(paused)
paused=false
home._send({cb=function(st,err) paused=st==nil and err:find('paused')~=nil end})
assert(paused)
print('Backup recovery choice and home-admin hold: PASS')

-- The final restore progress must not wait on a scheduler whose loop is paused.
local co
spawn=function(fn) co=coroutine.create(fn); assert(coroutine.resume(co)) end
wait_ms=function() coroutine.yield() end
local backing=package.loaded['services.backup']
status.pending=''; status.held=false
self._state.busy=false
local done=false
M.run(self,function(progress)
    backing.applying=true
    progress('Reboot required',100)
    backing.applying=false
    return true
end,function() done=true end)
assert(coroutine.resume(co))
assert(coroutine.status(co)=='dead' and done)
print('Backup final progress cannot deadlock the paused scheduler: PASS')
