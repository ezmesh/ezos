package.path = 'lua/?.lua;' .. package.path
package.preload['ezui'] = function() return {} end
package.preload['ezui.screen'] = function() return {} end
package.preload['ezui.node'] = function() return { register = function() end } end
local qr = require('screens.chat.contact_qr')
local key = string.rep('ab', 32)
assert(qr.url('A &+/?', key) == 'meshcore://contact/add?name=A%20%26%2B%2F%3F&public_key=' .. key .. '&type=1')
assert(not qr.url('test', 'bad'))
assert(not qr.url('test', string.rep('z', 64)))
assert(qr:handle_key({special='BACKSPACE'}) == 'pop')
print('contact QR URL tests passed')
