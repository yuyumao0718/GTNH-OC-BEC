local make = assert(loadfile(ROOT .. 'tests/simplified.lua'))('fixture')
local U = dofile(ROOT .. 'ma_util.lua')

for _, arrays in ipairs({ 1, 6, 10, 30 }) do
    local count = arrays * 16 + 5
    local w = make(arrays, count, { nodes = 16 })
    w.cfg.fieldLimit = 1e9
    w.stock.entangled_neutronium = 1e8
    w.boot()
    local checks = {}
    for address, node in pairs(w.nodes) do
        local p = w.components[address]
        local original = p.getParallelRecipesInProgress
        p.getParallelRecipesInProgress = function()
            checks[node.array] = (checks[node.array] or 0) + 1
            return original()
        end
    end
    w.finish(10000)
    assert(w.produced == count and w.admitted == count)
    for _, a in ipairs(w.cfg.arrays) do
        assert(
            (checks[a.address] or 0) == (a.address == w.cfg.arrays[1].address and 1 or 0),
            'one sample for the newly learned recipe'
        )
    end
    for _, n in pairs(w.nodes) do
        assert(n.count == 1 or n.count == 2, "keep each node's own allocation")
    end
end
print(
    '  PASS 1/6/10/30 arrays learn from one shared recipe sample and preserve unequal allocations'
)

do
    local w = make(1, 32, { nodes = 16 })
    local p = w.components[w.cfg.arrays[1].nodes[2].address]
    local original = p.setMaxParallel
    p.setMaxParallel = function()
        return original(1)
    end
    for _ = 1, 100 do
        w.tick()
    end
    assert(not next(w.e.errors) and w.state.admission and w.closed)
    assert(w.produced == 0, 'leftover input must block startup')
end
print('  PASS a short intake outside the representative waits for the shared-network remainder')

do
    local w = make(1, 32, { nodes = 16 })
    local address = w.cfg.arrays[1].nodes[2].address
    local enable = w.components[address].setWorkAllowed
    w.components[address].setWorkAllowed = function(value)
        enable(value)
        if value then
            w.advance()
        end
    end
    w.e.io.pulse = function()
        return w.nodes[address].active
    end
    for _ = 1, 100 do
        w.tick()
        local b = w.state.arrays.a1.batch
        if b and b.phase == 'admit' and w.nodes[address].active then
            break
        end
    end
    assert(w.state.arrays.a1.batch.phase == 'admit' and w.nodes[address].active)
    local saved = U.copy(w.state)
    local p = w.components[address]
    local original = p.getParallelRecipesInProgress
    p.getParallelRecipesInProgress = function()
        return original() + 1
    end
    local ok = pcall(function()
        w.boot(saved)
        for _ = 1, 100 do
            w.tick()
        end
    end)
    assert(not ok or next(w.e.errors), 'resume must inspect non-representative active nodes')
    assert(w.produced == 0)
end
print('  PASS interrupted intake still verifies non-representative nodes during recovery')

for _, total in ipairs({ 48, 56 }) do
    local w = make(1, total, { nodes = 16 })
    w.deliveryBatch = total == 48 and 16 or 32
    local writes, reads = 0, 0
    for address in pairs(w.nodes) do
        local p = w.components[address]
        local read = p.getParameters
        p.getParameters = function()
            reads = reads + 1
            return read()
        end
        local original = p.setMaxParallel
        p.setMaxParallel = function(value)
            writes = writes + 1
            return original(value)
        end
    end
    w.finish(10000)
    assert(
        reads == 16 and writes == (total == 48 and 0 or 24),
        'write only changed maximum parallel'
    )
    w.e:pause()
    w.boot(U.copy(w.saved))
    assert(not next(w.e.maxParallel), 'restart must forget previously written values')
end
print('  PASS unchanged parallel is reused, uneven later orders update only changed nodes')

-- Six arrays from the save: the first two were set to 5, the other four to 4.
for _, case in ipairs({ { 416, 0 }, { 417, 1 }, { 480, 64 }, { 765832, 96 } }) do
    local count, expected = case[1], case[2]
    local w = make(6, count, { nodes = 16 })
    w.cfg.fieldLimit, w.stock.entangled_neutronium = 1e12, 1e10
    local reads, writes, opened = 0, 0, {}
    for i, a in ipairs(w.cfg.arrays) do
        for j, conf in ipairs(a.nodes) do
            local n, p = w.nodes[conf.address], w.components[conf.address]
            n.max = i <= 2 and 5 or 4
            local read, write, enable = p.getParameters, p.setMaxParallel, p.setWorkAllowed
            p.getParameters = function()
                reads = reads + 1
                return read()
            end
            p.setMinParallel = function()
                error('unexpected minimum write')
            end
            p.setMaxParallel = function(value)
                assert(n.max ~= value)
                writes = writes + 1
                write(value)
            end
            p.setWorkAllowed = function(value)
                if value then
                    local extra = (i - 1) * 16 + j <= count % 96 and 1 or 0
                    assert(n.max == math.floor(count / 96) + extra)
                    opened[w.time] = (opened[w.time] or 0) + 1
                end
                enable(value)
            end
        end
    end
    for _ = 1, 100 do
        w.tick()
        assert(not next(w.e.errors))
        if w.admitted == count and not w.state.admission then
            break
        end
    end
    assert(w.admitted == count and reads == 96 and writes == expected)
    if expected == 0 then
        assert(opened[next(opened)] == 96, 'matching limits must enable all six arrays together')
    end
end
print('  PASS six-array live limits require 0/1/64/96 changed caps; matching limits open together')

do
    local w = make(1, 32, { nodes = 16 })
    w.e.io.methods = function()
        return { setMaxParallel = true }
    end
    local queued, written, enabled = {}, 0, 0
    for address, n in pairs(w.nodes) do
        local p = w.components[address]
        local enable = p.setWorkAllowed
        n.max = 3
        if address == 'a1:n16' then
            n.min, n.max = 2, 2
        end
        local function enqueue(key, value)
            written = written + 1
            queued[written] = function()
                n[key] = value
            end
        end
        p.setMinParallel = function(v)
            enqueue('min', v)
        end
        p.setMaxParallel = function(v)
            enqueue('max', v)
        end
        p.setWorkAllowed = function(value)
            if value then
                assert(n.min == 1 and n.max == 2, 'enable ran ahead of deferred limit writes')
                enabled = enabled + 1
            end
            enable(value)
        end
    end
    for _ = 1, 30 do
        w.tick()
        if written > 0 then
            break
        end
    end
    assert(written == 16 and enabled == 0 and w.closed)
    for i = 1, 15 do
        queued[i]()
    end
    w.tick()
    assert(
        enabled == 0 and written == 16 and w.closed,
        'wait for the last queued change without rewriting'
    )
    queued[16]()
    w.finish()
    assert(written == 16 and enabled == 16 and w.produced == 32)
end
print('  PASS deferred OC writes take effect before opening nodes, including a minimum-only change')

for _, deferred in ipairs({ false, true }) do
    local w = make(1, 2, { nodes = 1 })
    local n, p = w.nodes['a1:n1'], w.components['a1:n1']
    n.min, n.max, p.getParameters = 4, 7, nil
    w.e.io.methods = function()
        return { setMaxParallel = deferred }
    end
    p.getMinParallel = function()
        assert(deferred)
        return n.min
    end
    p.getMaxParallel = function()
        assert(deferred)
        return n.max
    end
    w.finish()
    assert(n.min == 1 and n.max == 2 and w.produced == 2)
end
print('  PASS a node without the combined parameter reader still uses the original setup')

do
    local w = make(1, 16, { nodes = 16 })
    local cells = {}
    for tier = 1, 10 do
        cells[tier] = { tier = tier, slot = tier, count = 32 }
    end
    w.share(cells)
    w.boot()
    local p = w.components['a1:transposer']
    local reads, original = {}, p.getStackInSlot
    p.getStackInSlot = function(side, slot)
        reads[slot] = (reads[slot] or 0) + 1
        return original(side, slot)
    end
    w.finish(10000)
    assert(not next(reads), 'known pool contents should not be reread when starting a batch')
end
print('  PASS starting a batch uses the initial pool inventory')
