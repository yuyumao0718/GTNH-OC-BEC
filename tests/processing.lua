local make = assert(loadfile(ROOT .. 'tests/simplified.lua'))('fixture')
local U = dofile(ROOT .. 'ma_util.lua')
local fluid = 'entangled_neutronium'
local function resources(e)
    for _ = 1, 1000 do
        if e:resources(true) then
            return
        end
    end
    error('resource scan did not complete')
end
local function running(arrays, orders)
    local w = make(arrays or 2, orders or 64, { nodes = 16, stageTicks = 400 })
    for _ = 1, 500 do
        w.tick()
        local ready = true
        for id, machine in pairs(w.arrays) do
            local s = w.state.arrays[id]
            ready = ready and s.batch and s.batch.phase == 'run' and not s.bee and machine.enabled
        end
        if ready then
            return w
        end
    end
    error('arrays did not start')
end

do
    local w = running()
    local reads = {}
    for address in pairs(w.nodes) do
        for _, method in ipairs({
            'getRequiredCondensate',
            'getParallelRecipesInProgress',
            'getConsumedCondensate',
            'getProvidedTier',
            'getAvailableNanites',
        }) do
            local original = w.components[address][method]
            w.components[address][method] = function(...)
                reads[method] = (reads[method] or 0) + 1
                return original(...)
            end
        end
    end
    w.e:tick()
    assert(not next(reads), 'stable hot pass should not reread recipe, bee or consumption data')
    w.time = w.time + 21
    w.e:tick()
    assert(reads.getConsumedCondensate == 4, 'each pass reads at most four outstanding nodes')
    resources(w.e)
    assert(reads.getConsumedCondensate == 32, 'a complete scan must include each active node')
    assert(not reads.getRequiredCondensate and not reads.getParallelRecipesInProgress)
    assert(not reads.getProvidedTier and not reads.getAvailableNanites)
    local a = w.cfg.arrays[1]
    w.e.now = w.e.now + 20
    assert(w.e:bees(a, w.state.arrays[a.address], w.arrays[a.address].tier))
    assert(
        not reads.getProvidedTier and not reads.getAvailableNanites,
        'confirmed bees are reused until unloading or restart'
    )
end
print(
    '  PASS processing reuses fixed metadata and confirmed bees while sampling outstanding consumption'
)

do
    local w = running()
    local calls, checks, progress, status = 0, 0, 0, 0
    for address in pairs(w.nodes) do
        local p = w.components[address]
        local read, get, has = p.getConsumedCondensate, p.getWorkProgress, p.hasWork
        p.getConsumedCondensate = function()
            calls = calls + 1
            return read()
        end
        p.getWorkProgress = function()
            progress = progress + 1
            return get()
        end
        p.hasWork = function()
            status = status + 1
            return has()
        end
    end
    w.e.io.pulse = function()
        checks = checks + 1
        assert(calls == 4 * checks - 2, 'inspect input midway through each four-node slice')
    end
    for i = 1, 8 do
        assert(
            w.e:resources(true) == (i == 8),
            'do not waste an extra pass after the final four reads'
        )
    end
    assert(calls == 32 and checks == 8 and w.e.resourcesFresh)
    w.e.io.pulse = nil
    for _, a in ipairs(w.cfg.arrays) do
        w.state.arrays[a.address].batch.nextScan = nil
        w.e:array(a)
    end
    assert(progress == 32 and status == 32, 'one progress read and one completion check per worker')
end
print('  PASS input service during scans, complete final slice and two reads per active worker')

do
    local w = running(6, 119)
    local reads, checks = {}, 0
    for id, node in pairs(w.nodes) do
        local p = w.components[id]
        local progress, has = p.getWorkProgress, p.hasWork
        p.getWorkProgress = function()
            reads[node.array] = (reads[node.array] or 0) + 1
            return progress()
        end
        p.hasWork = function()
            checks = checks + 1
            return has()
        end
    end
    local function scan()
        reads, checks = {}, 0
        for _, a in ipairs(w.e.arrays) do
            w.state.arrays[a.address].batch.nextScan = nil
            w.e:array(a)
        end
    end
    scan()
    scan()
    assert(checks == 96 and reads.a1 == 16)
    for i = 2, 6 do
        assert(reads['a' .. i] == 1)
    end
    local b = w.state.arrays.a2.batch
    local before, due = b.reference, b.nextScan
    w.e:display('a2')
    w.e:display('a2')
    assert(reads.a2 == 17 and checks == 112 and b.reference == before and b.nextScan == due)
    assert(w.e.observations.a2[1].parallel == 2 and w.e.observations.a2[16].parallel == 1)
    scan()
    assert(checks == 96 and reads.a1 == 1 and reads.a2 == 16)
    w.finish(2000)
end
print('  PASS six arrays use 21 progress reads and 96 completion checks, switching panels once')

do
    local w = running()
    local a, b = w.e.arrays[2], w.state.arrays.a2.batch
    w.state.patterns[b.key].steps = {
        { start = 0, finish = 200, tier = 1 },
        { start = 200, finish = 400, tier = 1 },
        { start = 400, finish = 800, tier = 2 },
    }
    local function scan(first, rest)
        for i, n in ipairs(a.nodes) do
            w.nodes[n.address].progress = i == 1 and first or rest
        end
        b.nextScan = nil
        w.e:array(a)
    end
    scan(198, 198)
    scan(201, 199)
    assert(not b.probe and b.reference == 199, 'equal tiers must not hide a step boundary')
    scan(202, 201)
    assert(b.probe.address == 'a2:n2' and b.targetTier == 1)
    scan(399, 401)
    assert(not b.probe and b.targetTier == 1, 'wait for the trailing node')
    scan(402, 403)
    assert(b.probe.address == 'a2:n1' and b.targetTier == 2)
end
print('  PASS reselect at each step, including repeated tiers, and follow the slower worker')

do
    local w = running()
    resources(w.e)
    local before =
        { reserved = U.copy(w.e.reserved), free = U.copy(w.e.free), stock = U.copy(w.e.stock) }
    local pulses = 0
    w.e.io.pulse = function()
        pulses = pulses + 1
        return pulses == 1
    end
    assert(not w.e:resources(true))
    assert(pulses == 1, 'resource sampling must poll input before publishing the snapshot')
    w.e:pause()
    assert(not w.e.resourceScan)
    assert(
        U.equal(before.reserved, w.e.reserved)
            and U.equal(before.free, w.e.free)
            and U.equal(before.stock, w.e.stock),
        'interruption must not publish a partial ledger'
    )
    w.e.io.pulse = nil
    w.boot(w.saved)
    w.finish(3000)
end
print('  PASS interrupted resource sampling leaves a complete snapshot and resumes the orders')

do
    local w = running()
    resources(w.e)
    local reservation = w.e.reserved[fluid]
    w.stock[fluid] = reservation + 200
    resources(w.e)
    assert(w.e:grant({ reserve = { [fluid] = 150 } }))
    assert(
        not w.e:grant({ reserve = { [fluid] = 150 } }),
        'same-pass grants must not reuse the same stock'
    )
    w.stock[fluid] = 0
    w.e.resourcesFresh = false
    assert(
        not w.e:grant({ reserve = { [fluid] = 40 } }),
        'new grants must wait for a complete fresh snapshot'
    )
    resources(w.e)
    assert(not w.e:grant({ reserve = { [fluid] = 40 } }))
end
print('  PASS fresh grants refresh stale stock and preserve deductions from earlier grants')

do
    local w = running()
    local s = w.state.arrays[w.cfg.arrays[1].address]
    local first = s.batch.workers[1]
    w.components[first.address].getConsumedCondensate = function()
        w.nodes[first.address].active = false
        return nil
    end
    assert(w.e:remaining(s), 'a node may finish between hasWork and consumed-fluid reads')
end
print('  PASS node completion during consumption sampling does not use missing recipe data')

do
    local w = running()
    for address in pairs(w.nodes) do
        local read = w.components[address].getConsumedCondensate
        w.components[address].getConsumedCondensate = function()
            w.advance()
            return read()
        end
    end
    resources(w.e)
    local actual = 0
    for _, node in pairs(w.nodes) do
        if node.active then
            actual = actual + 144 * node.count - node.consumed
        end
    end
    assert(
        w.e.reserved[fluid] >= actual,
        'slow reads must overestimate remaining obligations, never underestimate them'
    )
    assert(
        w.e.free[fluid] <= w.stock[fluid] - actual,
        'a slow sample must not inflate allocatable stock'
    )
    w.finish(3000)
end
print('  PASS slow consumption callbacks keep reservations conservative until all orders finish')
