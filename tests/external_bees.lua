local C = dofile(ROOT .. 'ma_config.lua')
local U = dofile(ROOT .. 'ma_util.lua')
local Recovery = dofile(ROOT .. 'ma_recovery.lua')
local make = assert(loadfile(ROOT .. 'tests/simplified.lua'))('fixture')
local fluid = 'entangled_neutronium'

do
    local ex = dofile(ROOT .. 'examples/two-arrays.lua')
    local cfg, component = ex.cfg, ex.component
    cfg.externalBees = nil
    assert(C.defaults(cfg).externalBees == false and C.validate(cfg, component, U))
    local saved = U.copy(cfg)
    cfg.externalBees = true
    local _, active = C.validate(cfg, component, U)
    assert(#active.inventories == 2 and #active.beePools == 0)
    cfg.externalBees = false
    assert(U.equal(saved, cfg) and C.validate(cfg, component, U))

    cfg.externalBees = true
    cfg.arrays[1].loadPort = ''
    cfg.arrays[1].beeBoxes[1].box = 0
    cfg.beePools[1].cells[1].slot = 28
    local deviceType = component.type
    component.type = function(address)
        assert(address ~= 'TA' and address ~= 'TB', 'checked an external bee transposer')
        return deviceType(address)
    end
    assert(C.validate(cfg, component, U))
    assert(Recovery.check(cfg, saved, U, function()
        error('read a bee device when switching to external control')
    end))
    cfg.feeds[1].io = ''
    assert(not pcall(C.validate, cfg, component, U))
    cfg.feeds[1].io = saved.feeds[1].io
    table.remove(cfg.arrays[1].nodes)
    local ok, err = pcall(Recovery.check, cfg, saved, U, function()
        return {
            hasWork = function()
                return true
            end,
        }
    end)
    assert(not ok and tostring(err):find('请保留正在加工的传送节点', 1, true))
end
print('  PASS external mode preserves OC settings and still checks fluid devices and active nodes')

local function external(arrays, count)
    local w = make(arrays, count, { nodes = 16 })
    w.cfg.externalBees = true
    w.highTier = 10
    local function forbidden()
        error('external mode queried the bee supply')
    end
    for address in pairs(w.nodes) do
        local node = w.components[address]
        node.getProvidedTier, node.getAvailableNanites = forbidden, forbidden
    end
    for id in pairs(w.arrays) do
        w.components[id .. ':transposer'] = nil
    end
    return w
end

-- A new installation has no bee hardware or pool. The external circuit supplies
-- T1, then deliberately withholds T10 while the OC is interrupted.
for _, pause in ipairs({ true, false }) do
    local w = external(6, 192)
    w.cfg.beePools, w.cfg.inventories = {}, {}
    for _, a in ipairs(w.cfg.arrays) do
        a.beePool, a.loadPort, a.unloadPort, a.beeBoxes = '', '', '', {}
        w.arrays[a.address].tier = 1
    end
    assert(C.validate(w.cfg, nil, U))
    w.boot()
    for _ = 1, 100 do
        w.tick()
    end
    assert(not next(w.e.errors) and w.admitted == 192 and w.produced == 0)
    for id, a in pairs(w.arrays) do
        assert(a.enabled and w.components[id .. ':diode'].getCondensateFilterAt(1) == fluid)
        w.e:display(id)
        local view = w.e.observations[id][16]
        assert(view.tier == 10 and view.progress == 4 and view.parallel == 2)
    end
    if pause then
        w.e:pause()
        assert(w.closed and not w.arrays.a1.enabled)
        w.boot(U.copy(w.saved))
    else
        w.boot()
    end
    for _ = 1, 30 do
        w.tick()
    end
    for _, a in pairs(w.arrays) do
        assert(a.enabled, 'recovered work must restart without a bee reading')
        a.tier = 10
    end
    w.e:requestStop()
    w.finish()
    assert(w.e:drain() and w.closed and w.moves == 0)
    assert(w.stock[fluid] == 50000 - 192 * 144)
    for id, a in pairs(w.arrays) do
        assert(not a.enabled and a.tier == 10 and w.producedBy[id] == 32)
        assert(w.components[id .. ':diode'].getCondensateFilterAt(1) == 'water')
    end
end
print('  PASS six external arrays resume paused or live nodes and drain without bee hardware')

do
    local w = external(1, 4)
    w.cfg.beePools[1].cells = {}
    w.arrays.a1.tier = 10
    w.addFeed('raw', 1)
    w.stock[fluid] = 0
    assert(C.validate(C.defaults(w.cfg), nil, U))
    w.boot()
    w.finish(5000)
    assert(w.refills > 0 and w.moves == 2 * w.refills and not w.beeLoads)
end
print('  PASS stale bee bindings do not disable fluid precaching or prevent intake')

do
    local world = assert(loadfile(ROOT .. 'tests/singularities.lua'))('fixture')
    local w = world({ { kind = 1, count = 3 }, { kind = 16, count = 4, at = 2 } })
    w.cfg.externalBees = true
    w.cfg.beePools = {}
    for _, a in pairs(w.arrays) do
        a.tier = 2
    end
    w.boot()
    w.untilTrue(function()
        return w.produced == 4
    end)
    local batch = w.state.arrays.a1.batch
    assert(batch.phase == 'collect' and #batch.workers == 3 and w.starts[1].array == 'a2')
    w.e:requestStop()
    w.finish()
    assert(w.starts[2].count == 3 and w.e:drain() and w.moves == 0)
end
print('  PASS external control keeps singularity collection and drains partial batches')
