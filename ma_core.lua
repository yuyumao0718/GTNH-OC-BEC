-- The machines own the active work. Only learned recipes are written to disk.
local E = {}
E.__index = E
local function cellKey(c)
    return c.box .. ':' .. c.slot
end
local phases = {
    admit = '节点取料',
    collect = '收集算力奇点',
    wait = '准备加工',
    run = '加工中',
    ['return'] = '加工完成',
}
function E.new(cfg, state, io, modules)
    local self = setmetatable({
        cfg = cfg,
        s = state,
        io = io,
        U = modules.U,
        I = modules.I,
        N = modules.N,
        M = modules.M,
        status = {},
        catalogs = {},
        arrays = {},
        errors = {},
        observations = {},
        provided = {},
        prepareIndex = 1,
        held = {},
        nodeCache = {},
        maxParallel = {},
        now = 0,
        settled = {},
        filterNames = {},
        filterSlots = {},
        collectAt = {},
        supported = {},
        bands = {},
    }, E)
    local learned = {}
    for key, meta in pairs(state.patterns or {}) do
        if meta.unit and meta.pattern and next(meta.pattern.inputs) then
            learned[key] = meta
        end
    end
    for key in pairs(state) do
        state[key] = nil
    end
    state.patterns, state.arrays, state.queue, state.nextId = learned, {}, {}, 1
    self.save = function()
        if not self.learnedDirty then
            return
        end
        local patterns = {}
        for k, meta in pairs(state.patterns) do
            if meta.unit and next(meta.pattern.inputs) then
                patterns[k] = meta
            end
        end
        self.saveFailed = true
        io.save({ patterns = patterns })
        self.saveFailed, self.learnedDirty = nil, nil
    end
    self.log = modules.Log.new(cfg, io.proxy, self.U)
    for _, b in ipairs(cfg.bands) do
        for _, m in ipairs(self.M) do
            if m.source == b.material then
                self.bands[m.condensate] = true
            end
        end
    end
    if not cfg.externalBees then
        self.beeNodes, self.beeProbes = {}, {}
        self.charge, self.effective = {}, {}
        self.cells, self.boxes, self.poolSupport = {}, {}, {}
        self.pools = self.U.index(cfg.beePools)
        for _, pool in ipairs(cfg.beePools) do
            local cells = {}
            for _, c in ipairs(pool.cells) do
                cells[c.tier] = cells[c.tier] or c
            end
            self.cells[pool.id] = cells
        end
    end
    self.storage = io.proxy(cfg.storage)
    for _, a in ipairs(cfg.arrays) do
        if a.enabled then
            self.arrays[#self.arrays + 1] = a
            state.arrays[a.address] = { done = 0 }
            if not cfg.externalBees then
                self.boxes[a.address] = self.U.index(a.beeBoxes, 'box')
            end
        end
    end
    self.byAddress = self.U.index(self.arrays, 'address')
    return self
end

function E:items(address)
    local counts = self.I.inventory(self.io.proxy(address).getItemsInNetwork())
    return counts
end

function E:startup(stage, detail, done, total)
    if self.io.startup then
        self.io.startup(stage, detail, done, total)
    end
end

function E:stockRead(refresh)
    if refresh or self.stockAt ~= self.now then
        self.stock = self.storage.getStoredCondensate()
        self.stockAt = self.now
    end
    return self.stock
end

-- OC can return nil and a reason instead of throwing. A setter with no
-- return values (including GT's setWorkAllowed) succeeds.
local function checkWrite(result, reason)
    if result == nil and reason then
        error(reason, 0)
    end
end

function E:subscribe(enabled)
    if self.subscribed ~= enabled then
        checkWrite(self.io.proxy(self.cfg.channels[1].buffer).setItemEventSubscription(enabled))
        self.subscribed = enabled
        if enabled then
            self.inputDirty = true
        end
    end
end

function E:event(name, address)
    if
        name == 'network_item_changed'
        and address == self.cfg.channels[1].buffer
        and self.subscribed
    then
        self.inputDirty = true
    end
end

function E:worker(w)
    local cached = self.nodeCache[w.address]
    if not cached or cached.worker ~= w then
        cached = { worker = w }
        self.nodeCache[w.address] = cached
    end
    return cached
end

function E:gate(c, closed)
    local locked = self.stopping or closed
    if self.gateOutput ~= locked then
        checkWrite(self.io.proxy(c.redstone).setOutput(c.gateSide, locked and 15 or 0))
        self.gateOutput = locked
    end
end

function E:requestStop()
    self.stopping = true
    self.inputDirty = true
    self:gate(self.cfg.channels[1], true)
end

function E:pulse()
    return self.io.pulse and self.io.pulse()
end

function E:hold(a, enabled)
    if self.held[a.address] then
        return true
    end
    local p = self.io.proxy(a.address)
    if enabled == nil then
        enabled = p.isWorkAllowed()
    end
    if enabled then
        checkWrite(p.setWorkAllowed(false))
    end
    self.held[a.address] = not p.hasWork()
    return self.held[a.address]
end

function E:pause(starting)
    self.gateOutput = nil
    self.held = {}
    self.resourceScan = nil
    -- Try every stop even on failure, but never start with an uncontrolled consumer.
    local failure
    local function attempt(label, fn, ...)
        local ok, err = pcall(fn, ...)
        if not ok and starting and not failure then
            failure = label .. '失败：' .. tostring(err)
        end
    end
    attempt('取消原料子网订阅', self.subscribe, self, false)
    attempt('锁定下单接口', self.gate, self, self.cfg.channels[1], true)
    for i, a in ipairs(self.arrays) do
        self:startup('暂停节点取料', a, i - 1, #self.arrays)
        if starting and self.idleArrays[a.address] then
            self.held[a.address] = true
        else
            attempt(
                '暂停阵列 ' .. a.address,
                self.hold,
                self,
                a,
                starting and self.wasEnabled[a.address]
            )
            for j, n in ipairs(a.nodes) do
                attempt(
                    ('暂停阵列 %d 节点 #%d（%s）取料'):format(i, j, n.address),
                    function()
                        checkWrite(self.io.proxy(n.address).setWorkAllowed(false))
                    end
                )
            end
        end
    end
    if failure then
        error(failure, 0)
    end
    if not self.saveFailed then
        self.save()
    end
end

function E:catalogsRead()
    for _, c in ipairs(self.cfg.channels) do
        local patterns = {}
        for index, source in ipairs(c.patterns) do
            local p = self.io.proxy(source.address)
            for slot = 1, source.slots do
                self:startup('读取处理样板', '样板接口 ' .. index, slot - 1, source.slots)
                local v = p.getInterfacePattern(slot)
                if v then
                    patterns[index .. ':' .. slot] = v
                end
            end
            self:startup('读取处理样板', '样板接口 ' .. index, source.slots, source.slots)
        end
        self.catalogs[c.id] = self.I.catalog(patterns)
    end
end

function E:check()
    assert(
        self.io.proxy(self.cfg.channels[1].buffer).setItemEventSubscription,
        '公共原料子网 ME 控制器不支持物品变化事件，请检查 OC 版本'
    )
    self:catalogsRead()
    for i, a in ipairs(self.arrays) do
        self:startup('检查观测阵列', a, i - 1, #self.arrays)
        local d = self.io.proxy(a.diode)
        assert(d.hasWork() and d.isWorkAllowed(), '请先启动麦克斯韦门：' .. a.address)
        if not self.cfg.externalBees then
            for _, id in ipairs({ a.loadPort, a.unloadPort }) do
                assert(
                    self.log:size(id) == 12,
                    '蜂群 ME-IO 端口选择有误，请检查转运器和端口方向：' .. id
                )
            end
        end
    end
    self:startup('检查约束场', '检查运行状态与凝聚物库存')
    assert(
        self.storage.hasWork() and self.storage.isWorkAllowed(),
        '请先启动约束场并持续供电'
    )
    assert(
        self.U.total(self.storage.getStoredCondensate()) <= self.cfg.fieldLimit,
        '凝聚物库存超过设置的场强容量'
    )
    return true
end

function E:start(previousCfg)
    -- previousCfg is supplied only after S has drained all accepted work and bees.
    self.wasEnabled = {}
    self.idleArrays = {}
    local previous = self.U.index(previousCfg and previousCfg.arrays or {}, 'address')
    for i, a in ipairs(self.arrays) do
        self:startup('读取阵列状态', a, i - 1, #self.arrays)
        if self.U.equal(a, previous[a.address]) then
            self.idleArrays[a.address] = true
        else
            self.wasEnabled[a.address] = self.io.proxy(a.address).isWorkAllowed()
        end
    end
    self:pause(true)
    self:check()
    if not self.cfg.externalBees then
        self:scanBees()
    end
    if self.storage.getFieldStrength() ~= self.cfg.fieldLimit then
        self.storage.setFieldStrength(self.cfg.fieldLimit)
    end
    self.fieldProgress = self.storage.getWorkProgress()
    self.ready = false
end

function E:channel(c)
    if self.s.admission or #self.s.queue > 0 then
        self:subscribe(false)
        self:gate(c, true)
        return
    end
    self:subscribe(true)
    if not self.inputDirty and self.now < (self.inputAt or 0) then
        return
    end
    self.inputDirty = false
    self.inputAt = self.now + 10
    local counts = self:items(c.buffer)
    if not next(counts) then
        self.settled[c.id] = nil
        self:gate(c, false)
        self.status[c.id] = self.stopping and '已停止接单' or '等待 AE 下单'
        return
    end
    self:gate(c, true)
    if not self.settled[c.id] then
        self.settled[c.id] = self.now
        self.inputAt = self.now + 0.25
        return
    end
    if self.now - self.settled[c.id] < 0.25 then
        self.inputAt = self.settled[c.id] + 0.25
        return
    end
    local p = self.I.identify(self.catalogs[c.id], counts)
    if not p then
        self.status[c.id] = '等待原料到齐'
        return
    end
    local count, complete = self.I.receipts(p, counts)
    if count ~= complete or complete == 0 then
        self.status[c.id] = '等待原料到齐'
        return
    end
    self.s.patterns[p.key] = self.s.patterns[p.key] or { pattern = p }
    self.s.patterns[p.key].pattern = p
    self.s.queue[1] = { key = p.key, count = count }
    self.settled[c.id] = nil
    self:subscribe(false)
end

function E:remaining(s, visit)
    local b = s.batch
    if not b or not b.granted then
        return {}
    end
    if b.phase == 'return' then
        return {}
    end
    if not b.started then
        return self.U.copy(b.reserve)
    end
    local result = {}
    local unit = self.s.patterns[b.key].unit
    for _, w in ipairs(b.workers) do
        local cached = self:worker(w)
        if not cached.done and not cached.full then
            if visit then
                visit()
            end
            -- A suspended scan may resume after this worker finished.
            local consumed = not cached.done and self.io.proxy(w.address).getConsumedCondensate()
            if consumed then
                local full = true
                for k, v in pairs(unit) do
                    local left = v * w.count - (consumed[k] or 0)
                    assert(left >= 0, '节点报告的凝聚物消耗量超过配方需求')
                    result[k] = (result[k] or 0) + left
                    full = full and left == 0
                end
                cached.full = full
            end
        end
    end
    return result
end

function E:waitingDemand()
    local waiting = {}
    for _, a in ipairs(self.arrays) do
        local b = self.s.arrays[a.address].batch
        if
            b
            and b.phase == 'wait'
            and not b.granted
            and self.U.total(b.reserve) <= self.cfg.fieldLimit
        then
            self.U.add(waiting, b.reserve)
        end
    end
    return waiting
end

function E:resources(force)
    -- A complete ledger already covering every waiting batch needs no startup rescan.
    if not self.resourceScan and not force then
        if self.io.time() < (self.resourcesAt or -math.huge) then
            return true
        end
        if self.resourcesFresh then
            local waiting = self:waitingDemand()
            if next(waiting) and self.U.fits(self.free, waiting) then
                return true
            end
        end
    end
    if not self.resourceScan then
        self.resourcesFresh = false
        self.resourceScan = coroutine.create(function()
            local reserved = {}
            local reads = 0
            local function visit()
                -- Yield before the next read, never just to publish a finished scan.
                if reads == 4 or (reads == 2 and self:pulse()) then
                    reads = 0
                    coroutine.yield(false)
                end
                reads = reads + 1
            end
            for i, a in ipairs(self.arrays) do
                if not self.reserved then
                    self:startup('核对凝聚物库存', a, i - 1, #self.arrays)
                end
                local remaining = self:remaining(self.s.arrays[a.address], visit)
                self.U.add(reserved, remaining)
            end
            -- Publish only a complete ledger; no new grants are issued during this scan.
            local stock = self:stockRead(force)
            if not self.reserved then
                assert(
                    self.U.total(reserved) <= self.cfg.fieldLimit,
                    '已开工节点的剩余凝聚物需求超过场强容量'
                )
            end
            self.stock, self.reserved = stock, reserved
            self.free = {}
            for k, v in pairs(self.stock) do
                self.free[k] = math.max(0, v - (self.reserved[k] or 0))
            end
            assert(
                self.U.total(self.stock) <= self.cfg.fieldLimit,
                '凝聚物库存超过场强容量'
            )
            self.resourcesAt = self.io.time() + 1
            self.resourcesFresh = true
            return true
        end)
    end
    local ok, complete = coroutine.resume(self.resourceScan)
    if not ok then
        self.resourceScan = nil
        error(complete, 0)
    end
    if coroutine.status(self.resourceScan) == 'dead' then
        self.resourceScan = nil
    end
    return complete
end

function E:grant(b)
    if b.granted then
        return true
    end
    if self.U.total(b.reserve) > self.cfg.fieldLimit then
        return false
    end
    if not self.U.fits(self.free, b.reserve) then
        return false
    end
    if not self.resourcesFresh or self.resourceScan then
        self.resourcesAt = nil
        return false
    end
    b.granted = true
    self.U.add(self.reserved, b.reserve)
    self.U.add(self.free, b.reserve, -1)
    return true
end

function E:beeCells(a)
    return self.cells[a.beePool]
end

function E:poolSupports(a, meta)
    if self.cfg.externalBees or not meta.steps then
        return true
    end
    local checked = self.poolSupport[meta]
    if not checked then
        checked = {}
        self.poolSupport[meta] = checked
    end
    if checked[a.beePool] == nil then
        local cells = self:beeCells(a)
        local capable = true
        for _, step in ipairs(meta.steps) do
            local found = false
            for tier in pairs(cells) do
                if tier >= step.tier then
                    found = true
                    break
                end
            end
            if not found then
                capable = false
                break
            end
        end
        checked[a.beePool] = capable
    end
    return checked[a.beePool]
end

function E:beeAccess(a, c)
    return self.boxes[a.address][c.box]
end

-- Try one node per poll. Only a missing tier or zero count starts a search;
-- a healthy representative keeps the existing quantity cache and call count.
function E:readBees(a, want, cached, tierOnly)
    local probe = self.beeProbes[a.address]
    local index = probe or self.beeNodes[a.address] or 1
    local n = self.io.proxy(a.nodes[index].address)
    local provided = n.getProvidedTier()
    local missing = not provided
    if provided and (not want or provided.tier == want) then
        local count
        if not tierOnly or probe then
            count = (not probe and cached) or n.getAvailableNanites()
        end
        if not count or count > 0 then
            self.beeNodes[a.address], self.beeProbes[a.address] = index, nil
            return provided.tier, count
        end
        missing = true
    end
    if missing or probe then
        self.beeProbes[a.address] = index % #a.nodes + 1
    end
end

local function scanInstalled(self, a, s)
    for _ = 1, #a.nodes do
        local tier = self:readBees(a)
        if tier then
            self.provided[a.address] = tier
            s.lease, s.reuse = { [tier] = true }, true
            return tier
        end
    end
    self.beeProbes[a.address] = nil
end

-- A slot is reserved only while its cell is physically in an ME-IO port.
function E:scanBees()
    local pending, holes, empty = {}, {}, {}
    for i, a in ipairs(self.arrays) do
        self:startup('读取阵列蜂群', a, i - 1, #self.arrays)
        local s = self.s.arrays[a.address]
        if not self.charge[a.beePool] then
            local charge, missing, sets = {}, {}, {}
            self.charge[a.beePool], holes[a.beePool], empty[a.beePool] = charge, missing, sets
            local cells = self.pools[a.beePool].cells
            for index, c in ipairs(cells) do
                self:startup(
                    '盘点蜂群元件',
                    a.beePool .. ' · 箱子 ' .. c.box .. ' / 槽位 ' .. c.slot,
                    index - 1,
                    #cells
                )
                local stack = self.log:stack(self:beeAccess(a, c).inventory, c.slot)
                if stack then
                    charge[cellKey(c)] = stack.storedItemCount
                    if stack.storedItemCount == 0 then
                        sets[c.tier] = (sets[c.tier] or 0) + 1
                    end
                else
                    missing[#missing + 1] = c
                end
            end
        end
        local tier
        -- Charged cells at home mean no array is using this pool. Search only
        -- when a set is loaded or in transit, and never for a just-drained array.
        if
            (next(empty[a.beePool]) or #holes[a.beePool] > 0)
            and not (self.idleArrays and self.idleArrays[a.address])
        then
            tier = scanInstalled(self, a, s)
        end
        for _, port in ipairs({ a.loadPort, a.unloadPort }) do
            local input = self.log:stack(port, 1)
            local output = self.log:stack(port, 7)
            if input or output then
                local loading = port == a.loadPort
                pending[#pending + 1] = {
                    a = a,
                    s = s,
                    loading = loading,
                    tier = (loading and output or not loading and input) and tier or nil,
                }
            end
        end
    end
    local function priority(task)
        if task.tier then
            return 1
        end
        return task.loading and 2 or 3
    end
    table.sort(pending, function(a, b)
        return priority(a) < priority(b)
    end)
    self.ports = { pending = pending, holes = holes, empty = empty, index = 1 }
    return self:resolvePorts()
end

function E:resolvePorts()
    local ports = self.ports
    if ports.retryAt and self.io.time() < ports.retryAt then
        return false
    end
    for i = ports.index, #ports.pending do
        local task = ports.pending[i]
        self:startup('辨认在途蜂群', task.a, i - 1, #ports.pending)
        local missing = ports.holes[task.a.beePool]
        local tier = task.tier or (missing[1] and missing[1].tier)
        if not task.tier then
            for _, c in ipairs(missing) do
                if c.tier ~= tier then
                    -- A loading port will reveal the grade on its own array after the IO cycle.
                    assert(
                        task.loading,
                        '蜂群元件在 ME-IO 端口中，无法辨认等级；请按等级归位后重新运行'
                    )
                    local provided = self:readBees(task.a, nil, nil, true)
                    if not provided then
                        ports.index = i
                        return false
                    end
                    tier = provided
                    break
                end
            end
        end
        local selected
        for slotIndex, c in ipairs(missing) do
            if c.tier == tier then
                selected = table.remove(missing, slotIndex)
                break
            end
        end
        assert(
            selected and not task.s.bee,
            '请将蜂群 ME-IO 端口中的元件按等级归位后重新运行'
        )
        task.s.bee = { tier = tier, cell = selected, loading = task.loading, phase = 'back' }
        task.s.lease = { [tier] = true }
    end
    for _, missing in pairs(ports.holes) do
        assert(
            #missing == 0,
            '蜂群池有缺少元件的槽位，请按登记等级归位后重新运行'
        )
    end
    -- Each empty cell at home corresponds to one installed set. In-flight
    -- cells have no home slot to account for until their port finishes.
    for _, a in ipairs(self.arrays) do
        local s, sets = self.s.arrays[a.address], ports.empty[a.beePool]
        if not s.bee and next(sets) then
            local tier
            if not ports.retryAt then
                tier = self.provided[a.address]
            elseif not self.provided[a.address] and not self.idleArrays[a.address] then
                tier = scanInstalled(self, a, s)
            end
            if sets[tier] then
                sets[tier] = sets[tier] > 1 and sets[tier] - 1 or nil
            end
        end
    end
    for pool, sets in pairs(ports.empty) do
        local tier = next(sets)
        if tier then
            local detail = pool .. ' · T' .. tier .. ' 蜂群'
            if not ports.retryAt and self.idleArrays then
                self:startup('等待传送节点连接', detail)
                ports.index, ports.retryAt = #ports.pending + 1, self.io.time() + 1
                return false
            end
            error(
                '无法确认蜂群位置（'
                    .. detail
                    .. '），请检查传送节点连接和空元件后重新运行',
                0
            )
        end
    end
    self.ports = nil
    return true
end

function E:borrow(a, s, tier)
    if not s.request or s.request.tier ~= tier then
        s.request = { tier = tier, id = self.s.nextId }
        self.s.nextId = self.s.nextId + 1
    end
    local earlier = 0
    for _, other in ipairs(self.arrays) do
        local req = self.s.arrays[other.address].request
        if other.beePool == a.beePool and req and req.tier == tier and req.id < s.request.id then
            earlier = earlier + 1
        end
    end
    for _, c in ipairs(self.pools[a.beePool].cells) do
        if c.tier == tier and (self.charge[a.beePool][cellKey(c)] or 0) > 0 then
            if earlier == 0 then
                s.request = nil
                s.lease = { [tier] = true }
                return c
            end
            earlier = earlier - 1
        end
    end
end

function E:beeWaiting(a, s)
    for _, other in ipairs(self.cfg.arrays) do
        if other.address ~= a.address and other.beePool == a.beePool then
            local state = self.s.arrays[other.address]
            local request = state and state.request
            if request and s.lease and s.lease[request.tier] then
                return true
            end
        end
    end
    return false
end
function E:collections()
    for _, a in ipairs(self.arrays) do
        local b = self.s.arrays[a.address].batch
        if b and b.phase == 'collect' then
            local c = b.collection
            local elapsed = math.max(0, self.now - (self.collectAt[a.address] or self.now))
            c.elapsed = c.elapsed + elapsed
            self.collectAt[a.address] = self.now
            if self.stopping or #b.workers >= #a.nodes or c.elapsed >= self.cfg.singularityWait then
                b.phase = 'wait'
                self.resourcesAt = nil
                self.collectAt[a.address] = nil
            end
        else
            self.collectAt[a.address] = nil
        end
    end
end

function E:collectOrder(order, idle)
    local selected
    for _, a in ipairs(self.arrays) do
        local b = self.s.arrays[a.address].batch
        if b and b.phase == 'collect' and not self.errors[a.address] then
            selected = a
            break
        end
    end
    selected = selected or idle[1]
    if not selected then
        self.status[self.cfg.channels[1].id] = '等待空闲阵列接收剩余算力奇点原料'
        return
    end
    local s = self.s.arrays[selected.address]
    local b = s.batch or { key = order.key, count = 0, workers = {}, collection = { elapsed = 0 } }
    local used = {}
    for _, w in ipairs(b.workers) do
        used[w.address] = true
    end
    local assigned = 0
    for _, n in ipairs(selected.nodes) do
        if not used[n.address] and assigned < order.count then
            b.workers[#b.workers + 1] = { address = n.address, key = order.key, count = 1 }
            assigned = assigned + 1
        end
    end
    b.count = b.count + assigned
    b.phase = 'admit'
    s.batch = b
    self.s.admission = { members = { selected.address } }
    order.count = order.count - assigned
    if order.count == 0 then
        self.s.queue = {}
    end
end

function E:schedule()
    local order = self.s.queue[1]
    if not order or self.s.admission then
        return
    end
    local meta = self.s.patterns[order.key]
    local idle = {}
    for _, a in ipairs(self.arrays) do
        local s = self.s.arrays[a.address]
        if
            not s.batch
            and not s.bee
            and (not s.lease or s.reuse)
            and not self.errors[a.address]
            and self:poolSupports(a, meta)
        then
            idle[#idle + 1] = a
        end
    end
    if meta.pattern.singularity then
        self:collectOrder(order, idle)
        return
    end
    if #idle == 0 then
        self.status[self.cfg.channels[1].id] = '等待空闲阵列'
        return
    end
    for _, a in ipairs(idle) do
        if order.count <= #a.nodes then
            idle = { a }
            break
        end
    end
    local chosen, nodes = {}, 0
    for _, a in ipairs(idle) do
        chosen[#chosen + 1] = a
        nodes = nodes + #a.nodes
        if nodes >= order.count then
            break
        end
    end
    local active = math.min(nodes, order.count)
    local index = 0
    local members = {}
    for _, a in ipairs(chosen) do
        local b = { key = order.key, count = 0, workers = {}, phase = 'admit' }
        for _, n in ipairs(a.nodes) do
            if index < active then
                index = index + 1
                local count = math.floor(order.count / active)
                    + (index <= order.count % active and 1 or 0)
                assert(
                    count <= 2147483647,
                    '每节点分配份数超过可设置的并行上限，请增加节点或减少单次下单数量'
                )
                b.workers[#b.workers + 1] = { address = n.address, count = count }
                b.count = b.count + count
            end
        end
        self.s.arrays[a.address].batch = b
        members[#members + 1] = a.address
    end
    -- The shared gate remains closed until every intake is confirmed.
    self.s.admission = { members = members }
    self.s.queue = {}
end

-- Only a timed-out intake needs a node snapshot. Check one array per tick,
-- leaving the gate and the original allocation untouched.
function E:diagnoseIntake(admission)
    local index = admission.checkIndex or 1
    local id = admission.members[index]
    if id then
        local b = self.s.arrays[id].batch
        local workers = self.U.index(b.workers, 'address')
        local check = {}
        for i, n in ipairs(self.byAddress[id].nodes) do
            local w = workers[n.address]
            if w and not w.accepted then
                local ok, count = pcall(function()
                    return self.io.proxy(n.address).getParallelRecipesInProgress()
                end)
                if not ok or count ~= w.count then
                    check[i] = (not ok or not count) and '无法读取节点'
                        or count == 0 and '未取料'
                        or '实际取料 ' .. count .. ' 份'
                    check.first = check.first or i
                    admission.problem = admission.problem or id
                end
            end
        end
        b.intakeCheck = check
        admission.checkIndex = index + 1
    end
    if admission.checkIndex > #admission.members then
        admission.nextRead = self.now + 1
    end
end

function E:admissionTick()
    local admission = self.s.admission
    if not admission or admission.nextRead and self.now < admission.nextRead then
        return
    end
    for _, id in ipairs(admission.members) do
        local b = self.s.arrays[id].batch
        if self.errors[id] then
            return
        end
        if b.phase == 'admit' then
            for _, w in ipairs(b.workers) do
                local cached = self:worker(w)
                if not w.accepted and not cached.intake then
                    return
                end
            end
        end
    end
    local queued = self.s.queue[1]
    local remaining = queued
            and self.U.scale(self.s.patterns[queued.key].pattern.inputs, queued.count)
        or {}
    if not self.U.equal(self:items(self.cfg.channels[1].buffer), remaining) then
        if self.cfg.intakeTimeout > 0 then
            admission.checkAt = admission.checkAt or self.io.time() + self.cfg.intakeTimeout
            if self.now >= admission.checkAt then
                self:diagnoseIntake(admission)
            end
        end
        return
    end
    -- The gate is locked and all consumers have fixed caps; AE confirms the whole allocation.
    for _, id in ipairs(admission.members) do
        local b = self.s.arrays[id].batch
        for _, w in ipairs(b.workers) do
            if not w.accepted then
                self.io.proxy(w.address).setWorkAllowed(false)
            end
        end
    end
    local ready = false
    for _, id in ipairs(admission.members) do
        local b = self.s.arrays[id].batch
        b.intakeCheck = nil
        for _, w in ipairs(b.workers) do
            self:recipe(b, w)
            w.accepted = true
        end
        b.reserve = self.U.scale(self.s.patterns[b.key].unit, b.count)
        b.phase = 'wait'
        if b.collection then
            b.collection.elapsed = 0
            self.collectAt[id] = self.now
            if #b.workers < #self.byAddress[id].nodes and not self.stopping then
                b.phase = 'collect'
            end
        end
        if b.phase == 'wait' then
            ready = true
        end
    end
    self.s.admission = nil
    self.status[self.cfg.channels[1].id] = queued and '算力奇点还有原料待领取'
        or '本单已取完'
    self.resourcesAt = nil
    self.save()
    return ready
end

function E:recipe(b, w)
    local own = self.s.patterns[w.key or b.key]
    if not own.unit then
        local n = self.io.proxy(w.address)
        local count = n.getParallelRecipesInProgress()
        local unit = {}
        for name, amount in pairs(n.getRequiredCondensate()) do
            unit[name] = amount / count
        end
        own.unit, own.steps = unit, self.N.steps(n.getRecipeSteps())
        self.learnedDirty = true
    end
    if w.key then
        local base = self.s.patterns[b.key]
        assert(
            self.U.equal(base.unit, own.unit) and self.U.equal(base.steps, own.steps),
            '算力奇点处理样板的凝聚物需求或蜂群阶段不一致'
        )
    end
end

function E:filters(a, unit)
    local names = self.U.keys(unit)
    if #names == 0 then
        names = { 'water' }
    end
    if self.filterNames[a.address] and self.U.equal(self.filterNames[a.address], names) then
        return
    end
    local d = self.io.proxy(a.diode)
    local slots = self.filterSlots[a.address] or d.getCondensateFilterCount()
    self.filterSlots[a.address] = slots
    assert(#names <= slots, '麦克斯韦门过滤槽不足')
    local before = self.filterNames[a.address] or d.getCondensateFilters()
    for i = 1, slots do
        if before[i] ~= names[i] then
            d.setCondensateFilterAt(i, names[i])
        end
    end
    self.filterNames[a.address] = names
end

function E:support(a, meta)
    -- With external control, only the global condensate settings matter.
    local group = self.cfg.externalBees or a.beePool
    local checked = self.supported[meta]
    if checked and checked[group] then
        return
    end
    for name in pairs(meta.unit) do
        assert(
            self.bands[name],
            '请在第 1 页“预缓存纠缠流体配置”中启用 ' .. self.M.name(name)
        )
    end
    assert(self:poolSupports(a, meta), '蜂群池中没有适用于该配方的蜂群')
    checked = checked or {}
    checked[group] = true
    self.supported[meta] = checked
end

function E:bees(a, s, want)
    if not s.bee then
        local current = self.provided[a.address]
        if current == want then
            s.request = nil
            return true
        end
        local cell
        if current then
            for _, c in ipairs(self.pools[a.beePool].cells) do
                if c.tier == current and self.charge[a.beePool][cellKey(c)] == 0 then
                    cell = c
                    break
                end
            end
            if not cell then
                return false
            end
        else
            cell = self:borrow(a, s, want)
            if not cell then
                self.status[a.address] = '等待 T' .. want .. ' 蜂群'
                return false
            end
        end
        local amount = self.charge[a.beePool][cellKey(cell)]
        self.charge[a.beePool][cellKey(cell)] = nil
        s.bee = {
            cell = cell,
            amount = amount,
            tier = current or want,
            loading = not current,
            phase = 'out',
        }
    end
    local b = s.bee
    local c = b.cell
    local box = self:beeAccess(a, c).inventory
    local port = b.loading and a.loadPort or a.unloadPort
    self.status[a.address] = (b.loading and '装载 T' or '回收 T') .. b.tier .. ' 蜂群'
    if b.phase == 'out' then
        if not self.log:transfer(box, port, c.slot, 1) then
            return false
        end
        b.phase = 'back'
        if self:pulse() then
            return false
        end
    end
    if b.phase == 'back' then
        if not self.log:transfer(port, box, 7, c.slot) then
            return false
        end
        b.phase = 'sync'
        if self:pulse() then
            return false
        end
    end
    local current, count
    if b.loading then
        local cacheKey = a.address .. ':' .. b.tier .. ':' .. tostring(b.amount)
        current, count = self:readBees(a, b.tier, b.amount and self.effective[cacheKey])
        if not current then
            return false
        end
        self.effective[cacheKey] = count
        s.rawCount = b.amount
        self.charge[a.beePool][cellKey(c)] = 0
    else
        local n = self.io.proxy(a.nodes[self.beeNodes[a.address] or 1].address)
        if n.getAvailableNanites() ~= 0 then
            return false
        end
        self.charge[a.beePool][cellKey(c)] = s.rawCount
            or self.log:stack(box, c.slot).storedItemCount
        s.rawCount = nil
        s.lease, s.reuse = nil, nil
    end
    self.provided[a.address] = current
    s.bee = nil
    if not b.loading and want then
        return self:bees(a, s, want)
    end
    return current == want
end

-- The 15 circuit singularities in 2.9.0-beta-3 share this recipe. Compressed
-- circuit arrays have the same tier sequence but use different condensates.
local singularTiers = { 10, 5, 9, 1, 4, 8, 8, 4, 4, 8, 8, 4, 2, 6, 7, 3 }
local singularUnit = {
    entangled_neutronium = 147456000,
    entangled_cosmicneutronium = 147456000,
    entangled_bedrockium = 147456000,
    entangled_infinity = 147456000,
}
function E:recover(a, s)
    local workers, total, running = {}, 0, self.wasEnabled[a.address]
    local unit, steps
    for i, conf in ipairs(a.nodes) do
        self:startup('接管节点任务', a, i - 1, #a.nodes)
        local n = self.io.proxy(conf.address)
        if n.hasWork() then
            local count = n.getParallelRecipesInProgress()
            local required = {}
            for k, v in pairs(n.getRequiredCondensate()) do
                required[k] = v / count
            end
            local recipe = self.N.steps(n.getRecipeSteps())
            assert(
                not unit or self.U.equal(unit, required) and self.U.equal(steps, recipe),
                '同一阵列的节点配方阶段或凝聚物需求不同：' .. a.address
            )
            unit, steps = required, recipe
            total = total + count
            workers[#workers + 1] = { address = conf.address, count = count }
            running = running
                or n.getWorkProgress() > 0
                or self.U.total(n.getConsumedCondensate() or {}) > 0
            if self:pulse() then
                return true
            end
        end
    end
    self:startup('接管节点任务', a, #a.nodes, #a.nodes)
    if total == 0 then
        return
    end
    local key, matches, singular = nil, 0, false
    for k, m in pairs(self.s.patterns) do
        if
            next(m.pattern.inputs)
            and self.U.equal(unit, m.unit)
            and self.U.equal(steps, m.steps)
        then
            matches, key = matches + 1, k
            if m.pattern.singularity then
                singular = true
            end
        end
    end
    if not singular and #steps == #singularTiers and self.U.equal(unit, singularUnit) then
        singular = true
        for i, t in ipairs(singularTiers) do
            if steps[i].tier ~= t then
                singular = false
                break
            end
        end
    end
    if matches ~= 1 or singular then
        key = 'recovered:' .. a.address
        self.s.patterns[key] = {
            pattern = {
                label = singular and '算力奇点' or '接管的节点任务',
                inputs = {},
            },
            unit = unit,
            steps = steps,
        }
    end
    local b = {
        key = key,
        workers = workers,
        count = total,
        reserve = self.U.scale(unit, total),
        phase = 'wait',
    }
    s.batch = b
    if singular then
        b.collection = { elapsed = 0 }
        for _, w in ipairs(workers) do
            w.accepted = true
        end
        if not running and #workers < #a.nodes then
            b.phase = 'collect'
            s.reuse = (s.bee or s.lease) and true or nil
            self.collectAt[a.address] = self.now
        end
    end
    if running then
        b.phase, b.started, b.granted = 'run', true, true
        s.reuse = nil
    end
end

-- Read both limits directly on first use. Older drivers without getParameters
-- still initialize both limits as before.
function E:parallel(w)
    local maximum = self.maxParallel[w.address]
    if maximum == w.count then
        return false
    end
    local node = self.io.proxy(w.address)
    local minimum = 1
    if not maximum then
        local params = node.getParameters and assert(node.getParameters()) or {}
        minimum, maximum = params.minParallel, params.maxParallel
    end
    if minimum ~= 1 then
        checkWrite(node.setMinParallel(1))
    end
    if maximum ~= w.count then
        checkWrite(node.setMaxParallel(w.count))
    end
    self.maxParallel[w.address] = w.count
    return minimum ~= 1 or maximum ~= w.count
end

function E:array(a)
    local s = self.s.arrays[a.address]
    local b = s.batch
    local external = self.cfg.externalBees
    if not b or b.phase ~= 'run' then
        self.observations[a.address] = nil
    end
    if not b then
        if not self:hold(a) then
            return
        end
        if not s.reuse or self.stopping or s.bee or self:beeWaiting(a, s) then
            if (s.lease or s.bee or s.request) and not self:bees(a, s, nil) then
                return
            end
        end
        local order = self.s.queue[1]
        self.status[a.address] = order
                and not self:poolSupports(a, self.s.patterns[order.key])
                and '蜂群池中没有适用于当前待分配订单的蜂群'
            or '空闲'
        return
    end
    local meta = self.s.patterns[b.key]
    self.status[a.address] = phases[b.phase]
        .. ' · '
        .. (b.collection and '算力奇点合并加工' or meta.pattern.label)
        .. ' ×'
        .. b.count
    if b.phase ~= 'run' and not self:hold(a) then
        return
    end
    if s.reuse and (s.bee or b.collection or self:beeWaiting(a, s)) then
        if not self:bees(a, s, nil) then
            return
        end
    end
    if b.phase == 'admit' then
        local pending = {}
        for _, w in ipairs(b.workers) do
            local cached = self:worker(w)
            if not w.accepted and not cached.intake then
                pending[#pending + 1] = w
            end
        end
        if #pending > 0 and not self.intakeBusy then
            for index, w in ipairs(pending) do
                if self:parallel(w) then
                    if self.deferredParallel == nil then
                        local methods = self.io.methods and self.io.methods(w.address)
                        self.deferredParallel = methods and methods.setMaxParallel or false
                    end
                    if self.deferredParallel then
                        b.lastWrite = w
                    else
                        self.intakeBusy = true
                    end
                    if self:pulse() then
                        return
                    end
                    if self.intakeDeadline and self.io.time() >= self.intakeDeadline then
                        self.intakeBusy = true
                        if index < #pending then
                            return
                        end
                    end
                end
            end
            -- Release drivers queue limit writes separately from enableWorking.
            -- The last changed node confirms the ordered OC queue has caught up.
            if b.lastWrite then
                local node = self.io.proxy(b.lastWrite.address)
                local params = node.getParameters and assert(node.getParameters())
                    or {
                        minParallel = node.getMinParallel(),
                        maxParallel = node.getMaxParallel(),
                    }
                if params.maxParallel ~= b.lastWrite.count or params.minParallel ~= 1 then
                    return
                end
                b.lastWrite = nil
            end
            for _, w in ipairs(pending) do
                self.io.proxy(w.address).setWorkAllowed(true)
                self:worker(w).intake = true
            end
        end
    elseif b.phase == 'collect' then
        self.status[a.address] = string.format(
            '算力奇点占用 %d/%d 节点；等待下单，超时剩余 %.0f 秒',
            #b.workers,
            #a.nodes,
            math.ceil(math.max(0, self.cfg.singularityWait - b.collection.elapsed))
        )
    elseif b.phase == 'wait' then
        self:support(a, meta)
        if not self:grant(b) then
            if not self:pulse() and not external then
                self:bees(a, s, nil)
            end
            return
        end
        self:filters(a, meta.unit)
        if not external then
            s.reuse = nil
            local tier = self.N.tier(meta.steps[1].tier, self:beeCells(a))
            if not self:bees(a, s, tier) then
                return
            end
        end
        b.phase = 'run'
        b.started = true
        self.io.proxy(a.address).setWorkAllowed(true)
        self.held[a.address] = nil
    elseif b.phase == 'run' then
        if s.bee then
            local loading = s.bee.loading and s.bee.tier or nil
            if not self:bees(a, s, loading) then
                return
            end
        end
        -- Queued arrays have no bees. Only a downshift can advance during unload.
        local scan = not s.request or (b.scanTier or 0) > s.request.tier
        local now = scan and self.io.time()
        local complete
        if now and (not b.nextScan or now >= b.nextScan) then
            b.scanTier = self.provided[a.address]
            b.nextScan = now + 0.25
            local workers = not external and {}
            local views = {}
            for index, w in ipairs(b.workers) do
                local cached = self:worker(w)
                if not cached.done then
                    local n = self.io.proxy(w.address)
                    -- Progress is also readable on idle nodes. Check for completion after reading it.
                    local progress = n.getWorkProgress()
                    if progress and n.hasWork() then
                        local tier = self.N.requested(meta.steps, progress)
                        views[index] = {
                            address = w.address,
                            progress = progress,
                            tier = tier,
                            parallel = w.count,
                            length = meta.steps[#meta.steps].finish,
                        }
                        if workers then
                            workers[#workers + 1] = views[index]
                        end
                    else
                        cached.done = true
                    end
                end
            end
            self.observations[a.address] = views
            complete = not next(views)
            local ref = workers
                and self.N.choose(workers, b.reference, meta.steps[#meta.steps].finish)
            if ref then
                b.reference = ref.progress
                b.targetTier = self.N.tier(ref.tier, self:beeCells(a))
            end
        end
        if complete then
            s.request, b.targetTier = nil, nil
            if not self:hold(a) then
                return
            end
            self:filters(a, {})
            b.phase = 'return'
            self.resourcesAt = nil
            return
        end
        -- Recovered batches are held until their filters can be restored.
        if
            (external or b.targetTier and self:bees(a, s, b.targetTier)) and self.held[a.address]
        then
            self:filters(a, meta.unit)
            self.io.proxy(a.address).setWorkAllowed(true)
            self.held[a.address] = nil
        end
    elseif b.phase == 'return' then
        if not external then
            if self.stopping or s.bee or self:beeWaiting(a, s) then
                if not self:bees(a, s, nil) then
                    return
                end
            else
                s.reuse = s.lease and true or nil
            end
        end
        s.done = s.done + b.count
        s.batch = nil
        s.request = nil
    end
end

function E:drain()
    local failed, reason = next(self.errors)
    if failed then
        error('无法完成已接订单：' .. failed .. ' / ' .. reason)
    end
    if not self.recovered or #self.s.queue > 0 or self.s.admission then
        return false
    end
    for _, a in ipairs(self.arrays) do
        if self.s.arrays[a.address].batch then
            return false
        end
    end
    for _, feed in pairs(self.s.refill.feeds) do
        if feed.loading then
            return false
        end
    end
    if next(self:items(self.cfg.channels[1].buffer)) then
        return false
    end
    for _, a in ipairs(self.arrays) do
        if
            not self:hold(a)
            or not self.cfg.externalBees and not self:bees(a, self.s.arrays[a.address], nil)
        then
            return false
        end
        self:filters(a, {})
    end
    return true
end

function E:arrayTick(a)
    local s = self.s.arrays[a.address]
    local phase = s.batch and s.batch.phase
    if not self.errors[a.address] then
        local ok, err = pcall(self.array, self, a)
        if not ok then
            if self.saveFailed then
                error(err, 0)
            end
            self.errors[a.address] = err
            self.held[a.address] = nil
            self:hold(a)
            for _, n in ipairs(a.nodes) do
                self.io.proxy(n.address).setWorkAllowed(false)
            end
        end
    end
    if phase == 'run' or phase == 'admit' or s.bee then
        return self:pulse()
    end
end

function E:prepareArrays()
    local deadline = self.io.time() + 0.15
    for _ = 1, #self.arrays do
        local index = self.prepareIndex
        local a = self.arrays[index]
        self.prepareIndex = index % #self.arrays + 1
        local b = self.s.arrays[a.address].batch
        if b and b.phase == 'wait' then
            if self:arrayTick(a) then
                return true
            end
            if b.phase == 'run' then
                self.processing = true
            end
            if self.io.time() >= deadline then
                break
            end
        end
    end
end

function E:tick()
    self.now = self.io.time()
    if not self.ready then
        local p = self.storage.getWorkProgress()
        if p < self.fieldProgress then
            self.ready = true
        end
        self.fieldProgress = p
    end
    if not self.ready then
        return
    end
    -- Every assembler must finish its old cycle before the first resource snapshot.
    if not self.recovered then
        if self.ports and not self:resolvePorts() then
            return
        end
        for _, a in ipairs(self.arrays) do
            if not self:hold(a) then
                self:startup('等待阵列停止', a)
                return
            end
        end
        for _, a in ipairs(self.arrays) do
            if not self.idleArrays[a.address] and self:recover(a, self.s.arrays[a.address]) then
                return
            end
        end
        self.idleArrays = nil
        self.recovered = true
    end
    if not self:resources() and not self.reserved then
        return
    end
    if self:pulse() then
        return
    end
    self:collections()
    for _, c in ipairs(self.cfg.channels) do
        if not self.errors[c.id] then
            local ok, err = pcall(self.channel, self, c)
            if not ok then
                if self.saveFailed then
                    error(err, 0)
                end
                self.errors[c.id] = err
                self:gate(c, true)
            end
        end
    end
    if not self.errors[self.cfg.channels[1].id] then
        self:schedule()
    end
    self.processing = false
    -- Service active arrays first. Arrays needing no parameter writes can open in the same pass.
    for _, a in ipairs(self.arrays) do
        local b = self.s.arrays[a.address].batch
        if (not b or b.phase ~= 'admit' and b.phase ~= 'wait') and self:arrayTick(a) then
            return
        end
        if b and b.phase == 'run' then
            self.processing = true
        end
    end
    if self:prepareArrays() then
        return
    end
    self.intakeBusy = false
    self.intakeDeadline = self.processing and self.io.time() + 0.15
    for _, a in ipairs(self.arrays) do
        local b = self.s.arrays[a.address].batch
        if b and b.phase == 'admit' and self:arrayTick(a) then
            return
        end
    end
    local admitted = self:admissionTick()
    if admitted and not self.resourceScan then
        if not self.resourcesFresh and not self:resources(true) then
            return
        end
        self:prepareArrays()
    end
end
return E
