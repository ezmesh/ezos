-- Host test for lua/util/kinetic.lua: run `lua tools/tests/kinetic.lua` from the repo root.
package.path = 'lua/?.lua;' .. package.path
local k = require('util.kinetic')

-- Steady swipe: 1 px/ms over the last 80 ms gives ~1 px/ms.
local tr = k.tracker()
for t = 0, 200, 16 do k.add(tr, 1000 + t, t) end
local v = k.release(tr, 1200)
assert(math.abs(v - 1) < 0.01, 'steady v ' .. v)

-- Pause before lift: last sample is 150 ms old, no fling.
assert(k.release(tr, 1350) == 0, 'pause gives no fling')

-- Slow drag below the threshold, single sample, empty tracker.
local slow = k.tracker()
for t = 0, 80, 16 do k.add(slow, t, t * 0.1) end
assert(k.release(slow, 80) == 0, 'slow drag')
local one = k.tracker(); k.add(one, 0, 0)
assert(k.release(one, 0) == 0, 'single sample')
assert(k.release(k.tracker(), 0) == 0, 'empty')

-- Clamped to MAX_V, sign kept for upward flings.
local fast = k.tracker()
for t = 0, 48, 16 do k.add(fast, t, -t * 50) end
assert(k.release(fast, 48) == -k.MAX_V, 'clamp')

-- Frame-rate independence: 1 step of 60 ms == 6 steps of 10 ms.
local a = k.step(0, 1, 60, -1e9, 1e9)
local b, bv = 0, 1
for _ = 1, 6 do b, bv = k.step(b, bv, 10, -1e9, 1e9) end
assert(math.abs(a - b) < 1e-3, 'dt independent ' .. a .. ' ' .. b)

-- Total coast distance approaches v0 * tau and the fling ends.
local off, vel, run, n = 0, 1, true, 0
while run do off, vel, run = k.step(off, vel, 33, 0, 1e9); n = n + 1 end
assert(off > 0.9 * k.TAU_MS and off <= k.TAU_MS, 'coast ' .. off)
assert(n < 100, 'fling ends')

-- Hard stop at both bounds.
local o, v2, r = k.step(90, 2, 33, 0, 100)
assert(o == 100 and v2 == 0 and r == false, 'upper bound')
o, v2, r = k.step(5, -2, 33, 0, 100)
assert(o == 0 and v2 == 0 and r == false, 'lower bound')

print('kinetic: ok')
