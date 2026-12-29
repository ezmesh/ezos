-- Bounded recursive descent; user input is never executable Lua.
local M = { MAX_INPUT = 256 }
local functions = {
    sqrt = math.sqrt, abs = math.abs, floor = math.floor, ceil = math.ceil,
    sin = math.sin, cos = math.cos, tan = math.tan, ln = math.log,
    log = function(x) return math.log(x, 10) end,
    round = function(x) return x < 0 and math.ceil(x - 0.5) or math.floor(x + 0.5) end,
}
local function finite(x)
    if x ~= x or x == math.huge or x == -math.huge then error('Math domain or overflow', 0) end
    return x
end
--- Format a number using 12 significant digits, normalizing negative zero. Use evaluate to validate finiteness.
--- @function format(value)
function M.format(value)
    return string.format('%.12g', value == 0 and 0 or value)
end
--- Evaluate a bounded arithmetic expression without executing Lua.
--- @param source Expression string, at most 256 bytes; supports arithmetic, parentheses and named math functions/constants.
--- @param ans Optional previous finite result for ans.
--- @param opts Optional table; opts.degrees = true makes sin/cos/tan take degrees.
--- @return Finite number or nil, error; recursion limited to 32 levels.
--- @function evaluate(source, ans, opts)
function M.evaluate(source, ans, opts)
    local degrees = type(opts) == 'table' and opts.degrees
    if type(source) ~= 'string' or #source > M.MAX_INPUT then return nil, 'Expression too long' end
    local function parse()
        local pos, depth = 1, 0
        local expression, unary
        local function peek()
            while source:sub(pos, pos):match('%s') do pos = pos + 1 end
            return source:sub(pos, pos)
        end
        local function take(c)
            if peek() == c then pos = pos + 1; return true end
            return false
        end
        local function nested(fn)
            depth = depth + 1
            if depth > 32 then error('Expression too deep', 0) end
            local value = fn()
            depth = depth - 1
            return value
        end
        local function primary()
            if take('(') then
                local value = nested(expression)
                if not take(')') then error('Missing )', 0) end
                return value
            end
            local c = peek()
            if c:match('[%d.]') then
                local rest = source:sub(pos)
                local token = rest:match('^%d+%.?%d*') or rest:match('^%.%d+')
                if not token then error('Expected number', 0) end
                pos = pos + #token
                if source:sub(pos, pos):match('[eE]') then
                    local exponent = source:sub(pos):match('^[eE][+-]?%d+')
                    if not exponent then error('Invalid exponent', 0) end
                    token = token .. exponent; pos = pos + #exponent
                end
                return finite(tonumber(token) + 0.0)
            end
            local name = source:sub(pos):match('^[A-Za-z]+')
            if name then
                pos = pos + #name; name = name:lower()
                if name == 'pi' then return math.pi end
                if name == 'e' then return math.exp(1) end
                if name == 'ans' then return finite((ans or 0) + 0.0) end
                local fn = functions[name]
                if not fn then error('Unknown name', 0) end
                if not take('(') then error('Expected (', 0) end
                local value = nested(expression)
                if not take(')') then error('Missing )', 0) end
                if degrees and (name == 'sin' or name == 'cos' or name == 'tan') then
                    -- Whole quarter turns give exact results; math.rad(180)
                    -- is not exactly pi, so sin(180) would print -8.7e-08.
                    if value % 90 == 0 then
                        local q = math.floor(value / 90) % 4
                        local sin_q, cos_q = ({0, 1, 0, -1})[q + 1], ({1, 0, -1, 0})[q + 1]
                        if name == 'sin' then return sin_q end
                        if name == 'cos' then return cos_q end
                        if cos_q == 0 then error('Math domain or overflow', 0) end
                        return sin_q / cos_q
                    end
                    value = math.rad(value)
                end
                return finite(fn(value))
            end
            error('Expected number', 0)
        end
        local function power()
            local value = primary()
            if take('^') then value = finite(value ^ nested(unary)) end
            return value
        end
        unary = function()
            if take('-') then return -nested(unary) end
            if take('+') then return nested(unary) end
            return power()
        end
        local function product()
            local value = unary()
            while true do
                local op = peek()
                if op ~= '*' and op ~= '/' and op ~= '%' then return value end
                pos = pos + 1
                local rhs = unary()
                if (op == '/' or op == '%') and rhs == 0 then error('Division by zero', 0) end
                if op == '*' then value = value * rhs
                elseif op == '/' then value = value / rhs
                else value = value % rhs end
                value = finite(value)
            end
        end
        expression = function()
            local value = product()
            while true do
                local op = peek()
                if op ~= '+' and op ~= '-' then return value end
                pos = pos + 1
                local rhs = product()
                value = finite(op == '+' and value + rhs or value - rhs)
            end
        end
        local value = expression()
        if peek() ~= '' then error('Unexpected input', 0) end
        return value
    end
    local ok, value = pcall(parse)
    if ok then return value end
    return nil, value
end

--- @field MAX_INPUT
--- Maximum expression length: 256 bytes.

return M
