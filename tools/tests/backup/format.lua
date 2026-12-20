package.path='lua/?.lua;lua/?/init.lua;'..package.path
local f=require('util.backup_format')
local function equal(a,b) return f.encode(a)==f.encode(b) end
for _,v in ipairs({'',string.rep('x',100000),0,23,24,255,256,65535,65536,-1,true,false,
    {contacts={abc={name='A',notes='nul\0and\255'}},files={['/sd/assets/x']='123'}}}) do
    assert(equal(v,f.decode(f.encode(v))))
end
for _,bytes in ipairs({'','\191','\162\065a\001\065a\002','\090\255\255\255\255','\001\001'}) do
    assert(not pcall(f.decode,bytes))
end
local out=assert(io.open('/tmp/ezos-backup-zlib-test','wb'))
out:write(f.zlib(string.rep('abc\0',40000))); out:close()
print('Backup CBOR bounded round trips and malformed input: PASS')
