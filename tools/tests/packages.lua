-- Run from the repository root: lua tools/tests/packages.lua
--
-- Builds real .ezpkg archives with tools/pkg/build_pkg.py (needs
-- python3), then drives lua/util/ezpkg.lua and lua/services/packages.lua
-- against an in-memory filesystem stub of ez.storage.
package.path = 'lua/?.lua;' .. package.path

local tmp = os.tmpname()
os.remove(tmp)
assert(os.execute('mkdir -p ' .. tmp))

-- ---------------------------------------------------------------------
-- Host stand-ins for firmware bindings
-- ---------------------------------------------------------------------

-- SHA-256 (Lua 5.4 integers).
local K = {
 0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
 0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
 0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
 0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
 0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
 0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
 0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
 0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2}
local M32 = 0xffffffff
local function rotr(x, n) return ((x >> n) | (x << (32 - n))) & M32 end
local function sha256(msg)
 local h = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}
 local ml = #msg * 8
 msg = msg .. '\128' .. string.rep('\0', (55 - #msg) % 64) .. string.pack('>I8', ml)
 local w = {}
 for c = 1, #msg, 64 do
  for i = 0, 15 do w[i] = string.unpack('>I4', msg, c + i * 4) end
  for i = 16, 63 do
   local s0 = rotr(w[i-15], 7) ~ rotr(w[i-15], 18) ~ (w[i-15] >> 3)
   local s1 = rotr(w[i-2], 17) ~ rotr(w[i-2], 19) ~ (w[i-2] >> 10)
   w[i] = (w[i-16] + s0 + w[i-7] + s1) & M32
  end
  local a, b, cc, d, e, f, g, hh = table.unpack(h)
  for i = 0, 63 do
   local t1 = (hh + (rotr(e, 6) ~ rotr(e, 11) ~ rotr(e, 25)) + ((e & f) ~ (~e & g)) + K[i+1] + w[i]) & M32
   local t2 = ((rotr(a, 2) ~ rotr(a, 13) ~ rotr(a, 22)) + ((a & b) ~ (a & cc) ~ (b & cc))) & M32
   hh, g, f, e, d, cc, b, a = g, f, e, (d + t1) & M32, cc, b, a, (t1 + t2) & M32
  end
  for i, v in ipairs({a, b, cc, d, e, f, g, hh}) do h[i] = (h[i] + v) & M32 end
 end
 return string.pack('>I4I4I4I4I4I4I4I4', table.unpack(h))
end
assert(sha256('abc'):gsub('.', function(c) return ('%02x'):format(c:byte()) end)
 == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')

-- Minimal JSON (objects, arrays, strings, numbers, booleans, null).
local function json_decode(s)
 local pos = 1
 local function ws() pos = s:find('[^ \t\r\n]', pos) or #s + 1 end
 local value
 local function str()
  local out = {}
  pos = pos + 1
  while true do
   local c = s:sub(pos, pos)
   if c == '"' then pos = pos + 1 return table.concat(out) end
   if c == '\\' then
    local n = s:sub(pos + 1, pos + 1)
    local map = {n = '\n', t = '\t', r = '\r', b = '\b', f = '\f'}
    if n == 'u' then out[#out+1] = utf8.char(tonumber(s:sub(pos + 2, pos + 5), 16)) pos = pos + 6
    else out[#out+1] = map[n] or n pos = pos + 2 end
   elseif c == '' then error('unterminated string')
   else out[#out+1] = c pos = pos + 1 end
  end
 end
 function value()
  ws()
  local c = s:sub(pos, pos)
  if c == '{' then
   local t = {} pos = pos + 1 ws()
   if s:sub(pos, pos) == '}' then pos = pos + 1 return t end
   while true do
    ws() local k = str() ws() assert(s:sub(pos, pos) == ':') pos = pos + 1
    t[k] = value() ws()
    local d = s:sub(pos, pos) pos = pos + 1
    if d == '}' then return t end
    assert(d == ',', 'bad object')
   end
  elseif c == '[' then
   local t = {} pos = pos + 1 ws()
   if s:sub(pos, pos) == ']' then pos = pos + 1 return t end
   while true do
    t[#t+1] = value() ws()
    local d = s:sub(pos, pos) pos = pos + 1
    if d == ']' then return t end
    assert(d == ',', 'bad array')
   end
  elseif c == '"' then return str()
  elseif s:sub(pos, pos + 3) == 'true' then pos = pos + 4 return true
  elseif s:sub(pos, pos + 4) == 'false' then pos = pos + 5 return false
  elseif s:sub(pos, pos + 3) == 'null' then pos = pos + 4 return nil
  else
   local num = s:match('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
   if not num or num == '' then error('bad json at ' .. pos) end
   pos = pos + #num
   return math.tointeger(tonumber(num)) or tonumber(num)
  end
 end
 local v = value() ws()
 if pos <= #s then error('trailing json') end
 return v
end
local function json_encode(v)
 local t = type(v)
 if t == 'table' then
  if #v > 0 or next(v) == nil then
   local parts = {}
   for _, x in ipairs(v) do parts[#parts+1] = json_encode(x) end
   return '[' .. table.concat(parts, ',') .. ']'
  end
  local parts = {}
  for k, x in pairs(v) do parts[#parts+1] = json_encode(tostring(k)) .. ':' .. json_encode(x) end
  return '{' .. table.concat(parts, ',') .. '}'
 elseif t == 'string' then
  return '"' .. v:gsub('[%c"\\]', function(c) return ('\\u%04x'):format(c:byte()) end) .. '"'
 end
 return tostring(v)
end

-- In-memory filesystem: files[path] = bytes, dirs[path] = true.
local files, dirs, prefs = {}, {['/fs'] = true, ['/sd'] = true}, {}
local sd_present = true
local function parent(p) return p:match('^(.*)/[^/]*$') end
local function on_sd(p) return p:sub(1, 4) == '/sd/' end
local function blocked(p) return on_sd(p) and not sd_present end
local fail_rename_to
local storage = {
 exists = function(p) if blocked(p) then return false end return files[p] ~= nil or dirs[p] ~= nil end,
 file_size = function(p) return files[p] and #files[p] or nil end,
 read_bytes = function(p, off, len)
  local d = files[p]; if not d then return nil end
  return d:sub(off + 1, off + len)
 end,
 read_file = function(p) return files[p] end,
 write_file = function(p, data)
  if blocked(p) or not dirs[parent(p)] then return false end
  files[p] = data return true
 end,
 remove = function(p) if files[p] then files[p] = nil return true end return false end,
 mkdir = function(p)
  if dirs[p] or files[p] or not dirs[parent(p)] or blocked(p) then return false end
  dirs[p] = true return true
 end,
 rmdir = function(p)
  if not dirs[p] then return false end
  for k in pairs(files) do if k:sub(1, #p + 1) == p .. '/' then return false end end
  for k in pairs(dirs) do if k:sub(1, #p + 1) == p .. '/' then return false end end
  dirs[p] = nil return true
 end,
 rename = function(a, b)
  if b == fail_rename_to then fail_rename_to = nil return false end
  if files[b] or dirs[b] or not dirs[parent(b)] then return false end
  if files[a] then files[b], files[a] = files[a], nil return true end
  if not dirs[a] then return false end
  local moves = {}
  for k, v in pairs(files) do if k:sub(1, #a + 1) == a .. '/' then moves[k] = v end end
  for k, v in pairs(moves) do files[k] = nil files[b .. k:sub(#a + 1)] = v end
  local dmoves = {}
  for k in pairs(dirs) do if k == a or k:sub(1, #a + 1) == a .. '/' then dmoves[#dmoves+1] = k end end
  for _, k in ipairs(dmoves) do dirs[k] = nil dirs[b .. k:sub(#a + 1)] = true end
  return true
 end,
 list_dir = function(p)
  local out, seen = {}, {}
  for k, v in pairs(files) do
   if parent(k) == p then out[#out+1] = {name = k:match('[^/]+$'), is_dir = false, size = #v} end
  end
  for k in pairs(dirs) do
   if parent(k) == p and not seen[k] then seen[k] = true out[#out+1] = {name = k:match('[^/]+$'), is_dir = true, size = 0} end
  end
  return out
 end,
 get_pref = function(k, d) return prefs[k] or d end,
 set_pref = function(k, v) assert(#k <= 15) prefs[k] = v return true end,
 is_sd_available = function() return sd_present end,
 json_decode = json_decode,
 json_encode = json_encode,
}

local verify_result = true
local posted = 0
ez = {
 storage = storage,
 crypto = {
  sha256 = sha256,
  bytes_to_hex = function(s) return (s:gsub('.', function(c) return ('%02x'):format(c:byte()) end)) end,
  hex_to_bytes = function(h) return (h:gsub('%x%x', function(x) return string.char(tonumber(x, 16)) end)) end,
  ed25519_verify = function(pub, msg, sig) assert(#pub == 32 and #sig == 64) return verify_result end,
 },
 compression = {
  inflate = function(data, size)
   local inp = tmp .. '/inflate.bin'
   local fh = assert(io.open(inp, 'wb')) fh:write(data) fh:close()
   local p = assert(io.popen('python3 -c "import sys,zlib;sys.stdout.buffer.write(zlib.decompress(open(sys.argv[1],\'rb\').read()))" ' .. inp, 'r'))
   local out = p:read('a') p:close()
   if #out ~= size then return nil, 'size' end
   return out
  end,
 },
 system = {
  get_firmware_info = function() return {version = '0.1.0'} end,
  get_time_unix = function() return 1700000000 end,
 },
 bus = {post = function() posted = posted + 1 end},
 log = function() end,
}

-- ---------------------------------------------------------------------
-- Package fixtures
-- ---------------------------------------------------------------------

local function write(path, data)
 assert(os.execute('mkdir -p ' .. path:match('^(.*)/')))
 local fh = assert(io.open(path, 'wb')) fh:write(data) fh:close()
end
local function slurp(path)
 local fh = assert(io.open(path, 'rb')) local d = fh:read('a') fh:close() return d
end

-- Build packages/<dir> with the given manifest table text; returns bytes.
local function build(name, manifest, extra_args, env)
 local dir = tmp .. '/' .. name
 write(dir .. '/manifest.json', manifest)
 write(dir .. '/main.lua', 'local util = require("pkg.demo.lib.util")\n' ..
  'return { title = "Demo", answer = util.answer, version = ' .. ('%q'):format(name) .. ' }\n')
 write(dir .. '/lib/util.lua', 'return { answer = 42 }\n')
 local out = tmp .. '/' .. name .. '.ezpkg'
 local cmd = (env or '') .. 'python3 tools/pkg/build_pkg.py build ' .. dir .. ' -o ' .. out ..
  ' ' .. (extra_args or '') .. ' > /dev/null 2>&1'
 assert(os.execute(cmd), 'build_pkg failed: ' .. cmd)
 return slurp(out)
end
local function manifest(version, extra)
 return '{"id":"demo","name":"Demo","summary":"Test package","version":"' .. version ..
  '","api":1,"category":"tools","entry":"main.lua","icon":"grid",' ..
  '"permissions":["network"]' .. (extra or '') .. ',"files":["main.lua","lib/util.lua"]}'
end

local v1 = build('v1', manifest('1.0.0'))
local v2 = build('v2', manifest('1.1.0'), '--no-compress')
local inbox = '/sd/pkg/inbox'
dirs['/sd/pkg'] = true dirs[inbox] = true
files[inbox .. '/demo-1.0.0.ezpkg'] = v1
files[inbox .. '/demo-1.1.0.ezpkg'] = v2
files[inbox .. '/notes.txt'] = 'x'

local ezpkg = require('util.ezpkg')
local packages = require('services.packages')
packages.init()

-- ---------------------------------------------------------------------
-- Format + validation
-- ---------------------------------------------------------------------

local pkg, m = ezpkg.inspect(inbox .. '/demo-1.0.0.ezpkg')
assert(pkg, m)
assert(m.id == 'demo' and #m.files == 2 and m.install_size > 0)
assert(pkg.entries[2].name == 'main.lua' and pkg.entries[2].method == 1)

local good = json_decode(manifest('1.0.0'):gsub('"files":%[[^%]]*%]',
 '"files":[{"path":"main.lua","size":1,"sha256":"' .. ('a'):rep(64) .. '"}]'))
assert(ezpkg.validate_manifest(good))
local function bad(field, value)
 local copy = {} for k, v in pairs(good) do copy[k] = v end
 copy[field] = value
 assert(not ezpkg.validate_manifest(copy), field)
end
bad('id', 'thirteenchars') bad('id', 'Caps') bad('id', 'inbox') bad('id', 'store') bad('name', 'caf\195\169')
bad('version', '1.0') bad('api', 1.5) bad('entry', 'other.lua')
bad('files', {{path = '../evil.lua', size = 1, sha256 = ('a'):rep(64)}})
bad('files', {{path = 'manifest.json', size = 1, sha256 = ('a'):rep(64)}})
for _, p in ipairs({'a/../b', '.hidden', 'a//b', '/abs', 'a/b/c/d/e'}) do
 assert(not ezpkg.valid_path(p), p)
end
assert(ezpkg.valid_path('lib/util.lua'))
assert(ezpkg.compare_versions('0.0.113', '0.1.0') == -1)
assert(ezpkg.compare_versions('v1.2.3-dirty', '1.2.3') == 0)

-- Truncated, trailing bytes, bad magic, unlisted entry.
local function rejects(bytes, why)
 files['/sd/t.ezpkg'] = bytes
 local ok, err = ezpkg.inspect('/sd/t.ezpkg')
 assert(not ok, why)
 return err
end
rejects(v1:sub(1, -2), 'truncated')
rejects(v1 .. 'x', 'trailing')
rejects('ZZ' .. v1:sub(3), 'magic')
do
 local count = string.unpack('<I2', v1, 9)
 local extra = string.pack('<B', 5) .. 'x.lua' .. string.pack('<BI4I4', 0, 1, 1) .. 'y'
 local err = rejects(v1:sub(1, 8) .. string.pack('<I2', count + 1) .. v1:sub(11) .. extra, 'unlisted')
 assert(err:find('unlisted'), err)
end

-- ---------------------------------------------------------------------
-- Install gates
-- ---------------------------------------------------------------------

local list = packages.list_inbox()
assert(#list == 2 and list[1].name == 'demo-1.0.0.ezpkg')

local ok, err = packages.install_file(inbox .. '/demo-1.0.0.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('sideloading'), err)
packages.set_sideload(true)
ok, err = packages.install_file(inbox .. '/demo-1.0.0.ezpkg')
assert(not ok and err:find('not confirmed'), err)

local rec = assert(packages.install_file(inbox .. '/demo-1.0.0.ezpkg', {allow_unsigned = true}))
assert(rec.version == '1.0.0' and rec.location == 'fs' and rec.source == 'sideload' and not rec.signed)
assert(files['/fs/pkg/demo/main.lua'] and files['/fs/pkg/demo/lib/util.lua'])
assert(files['/fs/pkg/demo/manifest.json'] == ezpkg.read_entry(pkg, pkg.entries[1]))
assert(files['/fs/pkg/index.json'] and not dirs['/fs/pkg/.staging/demo'])

-- Registry survives a reload.
packages.reset_cache()
assert(packages.get('demo').version == '1.0.0')

-- Loader: entry module + nested module through the pkg.* searcher.
local def = require('pkg.demo')
assert(def.title == 'Demo' and def.answer == 42 and def.version == 'v1')
assert(require('pkg.demo.lib.util').answer == 42)
assert(not pcall(require, 'pkg.nothere'))

-- A file changed on disk after install is refused at load time.
do
  local util_path = packages.install_dir(packages.get('demo')) .. '/lib/util.lua'
  local orig = files[util_path]
  files[util_path] = 'return { answer = 7 }'
  package.loaded['pkg.demo.lib.util'] = nil
  local ok, err = pcall(require, 'pkg.demo.lib.util')
  assert(not ok and tostring(err):find('modified'), tostring(err))
  files[util_path] = orig
  package.loaded['pkg.demo.lib.util'] = nil
  assert(require('pkg.demo.lib.util').answer == 42)
end

-- Launch pushes the screen via ezui.screen.
local pushed
package.loaded['ezui.screen'] = {
 create = function(d, s) return {def = d, state = s} end,
 push = function(inst) pushed = inst end,
}
assert(packages.launch('demo') and pushed.def == def)
local entries = packages.list_launchable()
assert(#entries == 1 and entries[1].mod == 'pkg:demo' and entries[1].category == 'tools')
assert(entries[1].subtitle:find('sideload'))

-- Upgrade replaces files and drops cached modules.
rec = assert(packages.install_file(inbox .. '/demo-1.1.0.ezpkg', {allow_unsigned = true}))
assert(rec.version == '1.1.0' and package.loaded['pkg.demo'] == nil)
assert(require('pkg.demo').version == 'v2' and not dirs['/fs/pkg/.old/demo'])

-- Downgrade needs confirmation.
ok, err = packages.install_file(inbox .. '/demo-1.0.0.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('older'), err)

-- Corrupt file content: hash check fails, installed version untouched.
do
 local i = v2:find('answer = 42', 1, true)
 files['/sd/bad.ezpkg'] = v2:sub(1, i - 1) .. 'answer = 43' .. v2:sub(i + 11)
 files['/sd/bad.ezpkg'] = files['/sd/bad.ezpkg']:gsub('"version":"1.1.0"', '"version":"1.2.0"')
 ok, err = packages.install_file('/sd/bad.ezpkg', {allow_unsigned = true})
 assert(not ok and err:find('checksum'), err)
 assert(packages.get('demo').version == '1.1.0')
 assert(files['/fs/pkg/demo/lib/util.lua'] == 'return { answer = 42 }\n')
 assert(not dirs['/fs/pkg/.staging/demo'])
end

-- Failed swap rolls the old version back into place.
fail_rename_to = '/fs/pkg/demo'
ok, err = packages.install_file(inbox .. '/demo-1.1.0.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('into place'), err)
fail_rename_to = nil
assert(files['/fs/pkg/demo/main.lua'] and packages.get('demo').version == '1.1.0')

-- Interrupted swap (dir moved aside, power cut) is repaired by init().
assert(storage.rename('/fs/pkg/demo', '/fs/pkg/.old/demo'))
packages.init()
assert(files['/fs/pkg/demo/main.lua'])

-- API / firmware compatibility.
files['/sd/api.ezpkg'] = build('api', (manifest('2.0.0'):gsub('"api":1', '"api":2')))
ok, err = packages.install_file('/sd/api.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('API'), err)
files['/sd/fw.ezpkg'] = build('fw', manifest('2.0.0', ',"min_firmware":"0.2.0"'))
ok, err = packages.install_file('/sd/fw.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('firmware'), err)

-- ---------------------------------------------------------------------
-- Signatures
-- ---------------------------------------------------------------------

local signed = build('signed', manifest('3.0.0'), '--sign',
 'STORE_SIGNING_PRIVKEY=' .. ('QUFB'):rep(10) .. 'QUE= ')
files['/sd/signed.ezpkg'] = signed
packages.STORE_PUBKEY_HEX = ('11'):rep(32)
packages.set_sideload(false)
verify_result = false
ok, err = packages.install_file('/sd/signed.ezpkg')
assert(not ok and err:find('signature'), err)
verify_result = true
rec = assert(packages.install_file('/sd/signed.ezpkg', {source = 'store'}))
assert(rec.signed and rec.source == 'store' and files['/fs/pkg/demo/manifest.sig'])
-- An unsigned package may not silently replace a signed one.
packages.set_sideload(true)
files['/sd/v4.ezpkg'] = build('v4', manifest('4.0.0'))
ok, err = packages.install_file('/sd/v4.ezpkg', {allow_unsigned = true})
assert(not ok and err:find('signed'), err)
assert(packages.install_file('/sd/v4.ezpkg', {allow_unsigned = true, allow_replace = true}))

-- SD install + missing card.
rec = assert(packages.install_file(inbox .. '/demo-1.1.0.ezpkg',
 {allow_unsigned = true, allow_replace = true, location = 'sd'}))
assert(rec.location == 'sd' and files['/sd/pkg/demo/main.lua'] and not dirs['/fs/pkg/demo'])
sd_present = false
assert(packages.list_launchable()[1].problem:find('SD'))
assert(not packages.launch('demo'))
sd_present = true

-- Uninstall.
assert(packages.uninstall('demo'))
assert(not packages.get('demo') and not dirs['/sd/pkg/demo'] and package.loaded['pkg.demo'] == nil)
assert(not packages.uninstall('demo'))
assert(#packages.list() == 0 and posted > 0)

-- The real wasteland package builds and inspects cleanly.
local wl = tmp .. '/wasteland.ezpkg'
assert(os.execute('python3 tools/pkg/build_pkg.py build packages/wasteland -o ' .. wl .. ' > /dev/null 2>&1'))
files['/sd/wasteland.ezpkg'] = slurp(wl)
local _, wm = assert(ezpkg.inspect('/sd/wasteland.ezpkg'))
assert(wm.id == 'wasteland' and wm.entry == 'main.lua')
assert(packages.install_file('/sd/wasteland.ezpkg', {allow_unsigned = true}))

-- Malformed registry records are dropped on load, not trusted.
files['/fs/pkg/index.json'] = json_encode({packages = {
 {id = 'okpkg', api = 1, entry = 'main.lua', name = 'Ok'},
 {id = 'noapi', entry = 'main.lua'},
 {id = 'badloc', api = 1, entry = 'main.lua', location = 'nowhere'},
 {id = 'inbox', api = 1, entry = 'main.lua'},
 {id = 'badname', api = 1, entry = 'main.lua', name = {}},
 'not a table',
}})
packages.reset_cache()
assert(packages.get('okpkg') and not packages.get('noapi') and not packages.get('badloc')
 and not packages.get('inbox') and not packages.get('badname'))
assert(#packages.list_launchable() == 1)

os.execute('rm -rf ' .. tmp)
print('packages tests passed')
