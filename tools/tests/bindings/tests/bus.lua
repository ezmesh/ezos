-- ez.bus and the C++ MessageBus (src/lua/bindings/bus_bindings.cpp).
--
-- Messages are queued by post() and delivered by MessageBus::process(),
-- which the firmware runs once per loop pass; host.tick() is that pass.

local bus = ez.bus

-- Returns a subscriber callback and the list of { topic, data } it received.
local function recorder()
    local got = {}
    return function(topic, data) got[#got + 1] = { topic, data } end, got
end

t.test("post is queued and delivered on the next pass with topic and data", function()
    local cb, got = recorder()
    bus.subscribe("a/b", cb)
    bus.post("a/b", "hello")
    t.eq(#got, 0, "post does not call subscribers itself")
    t.eq(bus.pending_count(), 1)
    host.tick()
    t.eq(got, { { "a/b", "hello" } })
    t.eq(bus.pending_count(), 0)
    host.tick()
    t.eq(#got, 1, "delivered once")
end)

t.test("subscribe returns distinct integer ids", function()
    local a = bus.subscribe("x", function() end)
    local b = bus.subscribe("x", function() end)
    t.eq(math.type(a), "integer")
    t.ok(a ~= b)
end)

t.test("topics match exactly", function()
    local cb, got = recorder()
    bus.subscribe("mesh/packet", cb)
    for _, topic in ipairs({ "mesh", "mesh/", "mesh/packet/x", "MESH/PACKET", "mesh/packe", "*" }) do
        bus.post(topic, "no")
    end
    bus.post("mesh/packet", "yes")
    host.tick()
    t.eq(got, { { "mesh/packet", "yes" } })
end)

t.test("payload kinds: string, nil, number and table", function()
    local cb, got = recorder()
    bus.subscribe("p", cb)
    local payload = { n = 1, nested = { "x" } }
    bus.post("p", "text")
    bus.post("p", nil)
    bus.post("p", 42)
    bus.post("p", payload)
    host.tick()
    t.eq(got[1][2], "text")
    t.eq(got[2][2], "", "nil is delivered as an empty string")
    t.eq(got[3][2], "42", "numbers are delivered as strings")
    t.ok(rawequal(got[4][2], payload), "a table is delivered by reference, not copied")
    t.raises(function() bus.post("p", true) end, "string expected")
    t.raises(function() bus.post("p") end, "Expected 2 arguments")
end)

t.test("every subscriber of a table message gets the same table", function()
    local seen = {}
    for i = 1, 3 do
        bus.subscribe("tbl", function(_, data) seen[i] = data; data.count = (data.count or 0) + 1 end)
    end
    bus.post("tbl", {})
    host.tick()
    t.ok(rawequal(seen[1], seen[2]) and rawequal(seen[2], seen[3]))
    t.eq(seen[1].count, 3)
end)

t.test("a posted table is released after delivery", function()
    local weak = setmetatable({}, { __mode = "v" })
    do
        local payload = { "big" }
        weak.delivered = payload
        bus.post("nobody/listens", payload)
    end
    host.tick()
    collectgarbage()
    collectgarbage()
    t.eq(weak.delivered, nil)
end)

t.test("messages are delivered in post order, subscribers in subscribe order", function()
    local order = {}
    for i = 1, 3 do
        bus.subscribe("o", function(_, data) order[#order + 1] = data .. i end)
    end
    bus.post("o", "a")
    bus.post("o", "b")
    host.tick()
    t.eq(order, { "a1", "a2", "a3", "b1", "b2", "b3" })
end)

t.test("unsubscribe stops delivery and reports whether the id existed", function()
    local cb, got = recorder()
    local id = bus.subscribe("u", cb)
    bus.post("u", "1")
    host.tick()
    t.eq(bus.unsubscribe(id), true)
    bus.post("u", "2")
    host.tick()
    t.eq(#got, 1)
    t.eq(bus.unsubscribe(987654), false, "unknown id")
    t.raises(function() bus.unsubscribe("x") end, "number expected")
end)

t.test("unsubscribe drops a message that is already queued", function()
    local cb, got = recorder()
    local id = bus.subscribe("q", cb)
    bus.post("q", "queued")
    bus.unsubscribe(id)
    host.tick()
    t.eq(#got, 0)
end)

t.test("has_subscribers follows subscribe and unsubscribe", function()
    t.eq(bus.has_subscribers("h"), false)
    local a = bus.subscribe("h", function() end)
    local b = bus.subscribe("h", function() end)
    t.eq(bus.has_subscribers("h"), true)
    t.eq(bus.has_subscribers("h/other"), false)
    bus.unsubscribe(a)
    t.eq(bus.has_subscribers("h"), true)
    bus.unsubscribe(b)
    t.eq(bus.has_subscribers("h"), false)
end)

t.test("a subscriber added during delivery gets the next message, not this one", function()
    local late_cb, late = recorder()
    local added = false
    bus.subscribe("s", function()
        if not added then
            added = true
            bus.subscribe("s", late_cb)
        end
    end)
    bus.post("s", "first")
    bus.post("s", "second")
    host.tick()
    t.eq(late, { { "s", "second" } })
end)

t.test("a subscriber unsubscribed during delivery does not get that message", function()
    -- The victim is removed by an earlier subscriber's callback for the
    -- same message, so it receives neither that message nor any later one,
    -- including messages queued in the same pass.
    local victim_cb, victim = recorder()
    local victim_id
    bus.subscribe("d", function() bus.unsubscribe(victim_id) end)
    victim_id = bus.subscribe("d", victim_cb)
    bus.post("d", "first")
    bus.post("d", "second")
    host.tick()
    t.eq(victim, {})
    bus.post("d", "third")
    host.tick()
    t.eq(#victim, 0)
end)

t.test("unsubscribe releases the callback so it can be collected", function()
    local seen = setmetatable({}, { __mode = "k" })
    local ids = {}
    for i = 1, 50 do
        local cb = function() end
        seen[cb] = true
        ids[i] = bus.subscribe("gc", cb)
    end
    for _, id in ipairs(ids) do t.eq(bus.unsubscribe(id), true) end
    collectgarbage("collect")
    collectgarbage("collect")
    t.eq(next(seen), nil, "no unsubscribed callback is still referenced")
    t.eq(bus.unsubscribe(ids[1]), false, "the entry is gone")
end)

t.test("a callback still subscribed is kept alive", function()
    local seen = setmetatable({}, { __mode = "k" })
    do
        local cb = function() end
        seen[cb] = true
        bus.subscribe("alive", cb)
    end
    collectgarbage("collect")
    t.ok(next(seen) ~= nil)
end)

t.test("a subscriber can unsubscribe itself from its callback", function()
    local count, id = 0, nil
    id = bus.subscribe("once", function()
        count = count + 1
        bus.unsubscribe(id)
    end)
    local cb, got = recorder()
    bus.subscribe("once", cb)
    bus.post("once", "1")
    bus.post("once", "2")
    host.tick()
    t.eq(count, 1)
    t.eq(#got, 2, "the other subscriber is unaffected")
end)

t.test("a message posted from a callback is delivered on the next pass", function()
    local cb, got = recorder()
    bus.subscribe("chain/2", cb)
    bus.subscribe("chain/1", function() bus.post("chain/2", "from callback") end)
    bus.post("chain/1", "")
    host.tick()
    t.eq(#got, 0)
    t.eq(bus.pending_count(), 1)
    host.tick()
    t.eq(got, { { "chain/2", "from callback" } })
end)

t.test("an error in a subscriber is logged and the others still run", function()
    local cb, got = recorder()
    bus.subscribe("e", function() error("sub boom") end)
    bus.subscribe("e", cb)
    host.logs()
    bus.post("e", "1")
    bus.post("e", "2")
    host.tick()
    t.eq(#got, 2)
    local logs = table.concat(host.logs(), "")
    t.ok(logs:find("[MessageBus] Callback error:", 1, true))
    t.ok(logs:find("sub boom", 1, true))
end)

t.test("the queue holds 64 messages and drops the rest", function()
    local cb, got = recorder()
    bus.subscribe("full", cb)
    host.logs()
    for i = 1, 70 do bus.post("full", tostring(i)) end
    t.eq(bus.pending_count(), 64)
    t.ok(table.concat(host.logs(), ""):find("Queue full, dropping message", 1, true))
    -- A dropped table message must not leak its registry reference.
    local weak = setmetatable({}, { __mode = "v" })
    do
        local dropped = {}
        weak.dropped = dropped
        bus.post("full", dropped)
    end
    host.tick()
    t.eq(#got, 64)
    t.eq(got[64][2], "64", "the first 64 are kept, in order")
    collectgarbage()
    collectgarbage()
    t.eq(weak.dropped, nil)
    -- The queue is usable again after a full pass.
    bus.post("full", "again")
    host.tick()
    t.eq(#got, 65)
end)

t.test("messages posted by firmware code reach Lua subscribers", function()
    -- MessageBus::post and postTable are what the C++ drivers call.
    local cb, got = recorder()
    bus.subscribe("fw/text", cb)
    bus.subscribe("fw/table", cb)
    host.bus_post("fw/text", "from C++")
    host.bus_post("fw/text")
    host.bus_post_table("fw/table", 7)
    host.tick()
    t.eq(got, { { "fw/text", "from C++" }, { "fw/text", "" }, { "fw/table", { value = 7 } } })
end)

t.test("a table built by firmware code is built once per subscriber", function()
    local seen = {}
    for i = 1, 2 do
        bus.subscribe("fw/each", function(_, data) seen[i] = data end)
    end
    host.bus_post_table("fw/each", 1)
    host.tick()
    t.eq(seen[1], { value = 1 })
    t.ok(not rawequal(seen[1], seen[2]), "each subscriber gets its own copy")
end)

t.test("bus/ping is answered with bus/echo on the following pass", function()
    local cb, got = recorder()
    bus.subscribe("bus/echo", cb)
    bus.post("bus/ping", "marco")
    host.tick()
    t.eq(#got, 0)
    host.tick()
    t.eq(got, { { "bus/echo", "marco" } })
    -- A table ping has no string to echo.
    bus.post("bus/ping", {})
    host.tick()
    host.tick()
    t.eq(got[2], { "bus/echo", "" })
end)

t.test("delivery tells the loop pacer that Lua did work, an empty queue does not", function()
    host.take_work()
    host.tick()
    t.eq(host.take_work(), 0)
    bus.post("nobody", "x")
    host.tick()
    t.eq(host.take_work(), 1)
end)

t.test("a subscription made in a coroutine is called after the coroutine is collected", function()
    local cb, got = recorder()
    coroutine.wrap(function() bus.subscribe("co", cb) end)()
    collectgarbage()
    collectgarbage()
    bus.post("co", "x")
    host.tick()
    t.eq(#got, 1)
end)

t.test("argument checks", function()
    t.raises(function() bus.subscribe("x") end, "Expected 2 arguments")
    t.raises(function() bus.subscribe("x", "not a function") end, "function expected")
    t.raises(function() bus.subscribe({}, function() end) end, "string expected")
    t.raises(function() bus.has_subscribers() end, "Expected 1 arguments")
    t.raises(function() bus.unsubscribe() end, "Expected 1 arguments")
end)

t.test("a delivery that runs out of memory is logged and does not abort", function()
    local got = 0
    bus.subscribe("big/data", function() got = got + 1 end)
    host.bus_post("big/data", string.rep("y", 300000))
    host.mem_limit(64 * 1024)
    host.tick()
    host.mem_limit(nil)
    t.eq(got, 0, "callback not reached")
    local logged = false
    for _, line in ipairs(host.logs()) do
        if line:find("Callback error", 1, true) then logged = true end
    end
    t.ok(logged, "failure logged")
    bus.post("big/data", "small")
    host.tick()
    t.eq(got, 1, "bus still delivers afterwards")
end)

t.test("a result too large for the heap resumes the waiter with nil, out of memory", function()
    local co = coroutine.create(function() return coroutine.yield() end)
    coroutine.resume(co)
    host.mem_limit(64 * 1024)
    local v, err = host.deliver(co, 300000)
    t.eq(v, nil)
    t.eq(err, "out of memory")
end)

t.test("a result that fits is delivered intact", function()
    local co = coroutine.create(function() return coroutine.yield() end)
    coroutine.resume(co)
    local v = host.deliver(co, 1000)
    t.eq(#v, 1000)
end)
