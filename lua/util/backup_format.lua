-- EZBKP1: bounded CBOR byte strings/maps, zlib stored blocks, secretbox.
-- Header is repeated inside the authenticated plaintext (secretbox has no AAD).
local M = { MAX = 512 * 1024 }
local function need(ok, message) if not ok then error(message, 0) end end
local function head(major, n)
    if n < 24 then return string.char(major * 32 + n) end
    if n < 256 then return string.char(major * 32 + 24, n) end
    if n < 65536 then return string.char(major * 32 + 25) .. string.pack('>I2', n) end
    return string.char(major * 32 + 26) .. string.pack('>I4', n)
end
local function encode(v, depth)
    need(depth < 12, 'bundle nesting limit')
    if type(v) == 'string' then return head(2, #v) .. v end
    if type(v) == 'boolean' then return v and '\245' or '\244' end
    if type(v) == 'number' then
        need(v == math.floor(v) and v >= -2147483648 and v <= 2147483647, 'invalid integer')
        return v >= 0 and head(0,v) or head(1,-1-v)
    end
    need(type(v) == 'table', 'unsupported bundle value')
    local keys = {}
    for k in pairs(v) do
        need(type(k) == 'string', 'bundle keys must be strings')
        keys[#keys+1] = k
    end
    table.sort(keys)
    local out = {head(5,#keys)}
    for _, k in ipairs(keys) do
        out[#out+1] = encode(k,depth+1)
        out[#out+1] = encode(v[k],depth+1)
    end
    return table.concat(out)
end
function M.encode(v) return encode(v,0) end
function M.decode(s)
    local pos, entries = 1, 0
    local function take(n)
        need(n >= 0 and pos+n-1 <= #s, 'truncated bundle')
        local v = s:sub(pos,pos+n-1); pos=pos+n; return v
    end
    local function value(depth)
        need(depth < 12, 'bundle nesting limit')
        entries=entries+1; need(entries <= 16000, 'bundle entry limit')
        local b=take(1):byte()
        if b == 244 then return false elseif b == 245 then return true end
        local major,n=b//32,b%32
        if n == 24 then n=take(1):byte()
        elseif n == 25 then n=string.unpack('>I2',take(2))
        elseif n == 26 then n=string.unpack('>I4',take(4))
        else need(n<24,'unsupported CBOR length') end
        need(n>=0 and n<=2147483647,'CBOR integer outside device range')
        if major == 0 then return n elseif major == 1 then return -1-n
        elseif major == 2 then return take(n)
        elseif major == 5 then
            need(n<=8000,'too many map entries')
            local t={}
            for _=1,n do
                local k=value(depth+1)
                need(type(k)=='string' and t[k]==nil,'invalid or duplicate key')
                t[k]=value(depth+1)
            end
            return t
        end
        error('unsupported CBOR type',0)
    end
    need(#s <= M.MAX,'bundle too large')
    local v=value(0); need(pos==#s+1,'trailing bundle bytes'); return v
end
-- RFC1950 with RFC1951 stored blocks: bounded CPU/memory, interoperable zlib.
-- Compression ratio is intentionally 1:1 on-device; desktop writers may deflate.
function M.zlib(s)
    local a,b=1,0
    for i=1,#s do a=(a+s:byte(i))%65521; b=(b+a)%65521 end
    local out={'\120\001'}
    for i=1,math.max(#s,1),65535 do
        local chunk=s:sub(i,i+65534)
        out[#out+1]=string.char(i+65535>#s and 1 or 0)..string.pack('<I2I2',#chunk,65535-#chunk)..chunk
    end
    out[#out+1]=string.pack('>I4',(b<<16)|a)
    return table.concat(out)
end
local function header(created,label,size,salt,nonce)
    return 'EZBKP1'..string.pack('<I1I4I1',1,created,#label)..label
        ..string.pack('<I4I4I4',size,1024,3)..salt..nonce
end
function M.seal(state, pass, created, label)
    need(type(pass)=='string' and #pass>=12 and #pass<=256,'Use a passphrase of 12 to 256 bytes')
    label=(label or 'device'):gsub('[^A-Za-z0-9_-]','_'):sub(1,16)
    local raw=M.encode(state); need(#raw<=M.MAX,'Bundle exceeds 512 KiB; disable history or assets')
    local salt=assert(ez.crypto.random_bytes(16))
    local nonce=assert(ez.crypto.random_bytes(24))
    local h=header(created,label,#raw,salt,nonce)
    local key=assert(ez.crypto.argon2id(pass,salt,1024,3))
    return h..assert(ez.crypto.secretbox_seal(key,nonce,h..M.zlib(raw)))
end
function M.open(blob,pass)
    need(type(blob)=='string' and #blob>=100 and #blob<=M.MAX+1024,'Invalid backup size')
    need(blob:sub(1,6)=='EZBKP1','Not an EZBKP1 backup')
    local version,created,n,pos=string.unpack('<I1I4I1',blob,7)
    need(version==1 and n<=16,'Unsupported backup version or label')
    local label=blob:sub(pos,pos+n-1); pos=pos+n
    need(label:match('^[A-Za-z0-9_-]*$'),'Invalid backup label')
    local size,mem,passes; size,mem,passes,pos=string.unpack('<I4I4I4',blob,pos)
    need(size>0 and size<=M.MAX and mem==1024 and passes==3,'Unsupported backup size or KDF costs')
    local salt,nonce=blob:sub(pos,pos+15),blob:sub(pos+16,pos+39); pos=pos+40
    local h=blob:sub(1,pos-1)
    local key=assert(ez.crypto.argon2id(pass,salt,mem,passes))
    local plain=assert(ez.crypto.secretbox_open(key,nonce,blob:sub(pos)))
    need(plain:sub(1,#h)==h,'Backup header authentication failed')
    local raw=assert(ez.compression.inflate(plain:sub(#h+1),size))
    need(#raw==size,'Backup size mismatch')
    return M.decode(raw),{created=created,label=label}
end
return M
