-- One ledger per raw AE network, regardless of how many entanglers share it.
local R = {}
R.__index = R
function R.new(engine)
    local self = setmetatable({
        e = engine,
        materials = {},
        bands = {},
        detail = {},
        returns = {},
        initialized = {},
        retry = {},
    }, R)
    local e = engine
    local progress = e.io.startup
    self.s = { feeds = {}, generators = {}, active = {} }
    e.s.refill = self.s
    self.draining = true
    for _, m in ipairs(e.M) do
        self.materials[m.source] = m
    end
    for _, b in ipairs(e.cfg.bands) do
        assert(self.materials[b.material], '未知流体：' .. b.material)
        self.bands[b.material] = b
    end
    for _, f in ipairs(e.cfg.feeds) do
        if progress then
            progress('检查预缓存设备', '主网流体转运 ME-IO 端口')
        end
        local state = { pending = {} }
        self.s.feeds[f.id] = state
        self.retry[f.id] = {}
        assert(e.log:size(f.io) == 12, '主网流体转运 ME-IO 端口应有 12 个槽')
        for i, c in ipairs(f.cells) do
            if progress then
                progress('盘点预缓存元件', e.M.name(c.material), i - 1, #f.cells)
            end
            local stack = e.log:stack(c.inventory, c.slot)
            if stack then
                self:cell(c, stack)
            else
                assert(
                    not state.loading and (e.log:stack(f.io, 1) or e.log:stack(f.io, 7)),
                    '请将预缓存流体元件放回登记的驱动器槽位'
                )
                state.loading = { index = i, phase = 'io' }
            end
        end
        if progress then
            progress('盘点预缓存元件', '预缓存元件检查完成', #f.cells, #f.cells)
        end
    end
    return self
end

function R:cell(c, stack)
    local e = self.e
    local source = c.inventory
    stack = stack
        or assert(
            e.log:stack(source, c.slot),
            '指定驱动器槽位中没有流体元件：' .. source .. ':' .. c.slot
        )
    assert(
        stack.storedFluidCount and stack.remainingFluidCount,
        '驱动器槽位须放置已分区的 ME 流体存储元件'
    )
    for _, fluid in pairs(stack.availableFluids or {}) do
        assert(
            fluid.name == c.material,
            '流体元件中含有其他流体，预期流体为：' .. c.material
        )
    end
    return stack.storedFluidCount, stack.storedFluidCount + stack.remainingFluidCount
end

function R:generators(feed)
    local e = self.e
    if not feed and e.now < (self.generatorAt or -math.huge) then
        return
    end
    if not feed then
        self.generatorAt = e.io.time() + 5
    end
    for _, g in ipairs(e.cfg.generators) do
        if not feed or g.feed == feed then
            local p = e.io.proxy(g.address)
            local busy = p.hasWork()
            local progress = busy and p.getWorkProgress() or 0
            local s = self.s.generators[g.address] or { epoch = 0 }
            self.s.generators[g.address] = s
            if s.busy and (not busy or progress < s.progress) then
                s.epoch = s.epoch + 1
            end
            s.busy, s.progress = busy, progress
            self.enabled = self.enabled or {}
            if not self.enabled[g.address] then
                p.setWorkAllowed(true)
                self.enabled[g.address] = true
            end
        end
    end
end

function R:observe(f)
    local e = self.e
    local s = self.s.feeds[f.id]
    local released = false
    for i, c in ipairs(f.cells) do
        if not s.loading or s.loading.index ~= i then
            local m = self.materials[c.material]
            local pending = s.pending[i]
            local amount
            if not self.initialized[f.id] or pending and not pending.finish then
                amount = self:cell(c)
            end
            -- A machine can start between the earlier machine sample and this cell read.
            if pending and not pending.finish and amount < m.unit then
                self:generators(f.id)
            end
            if pending then
                if pending.finish then
                    local done = true
                    for address, epoch in pairs(pending.finish) do
                        local g = self.s.generators[address]
                        if g.busy and g.epoch < epoch then
                            done = false
                        end
                    end
                    if done then
                        s.pending[i] = nil
                        released = true
                    end
                elseif amount < m.unit then
                    pending.finish = {}
                    for _, g in ipairs(e.cfg.generators) do
                        if g.feed == f.id then
                            local gs = self.s.generators[g.address]
                            if gs.busy then
                                pending.finish[g.address] = gs.epoch + 1
                            end
                        end
                    end
                end
            end
            if not s.pending[i] and amount and amount >= m.unit then
                s.pending[i] = { amount = amount }
            end
        end
    end
    self.initialized[f.id] = true
    return released
end

function R:receive(f)
    local e = self.e
    local s = self.s.feeds[f.id]
    local task = s.loading
    if not task then
        return
    end
    local c = f.cells[task.index]
    if task.phase == 'out' then
        if e.log:transfer(c.inventory, f.io, c.slot, 1) then
            task.phase = 'io'
        end
    elseif task.phase == 'io' then
        local wait = self.returns[f.id]
        if not wait or wait.task ~= task then
            wait = { task = task, since = e.now }
            self.returns[f.id] = wait
        end
        if e.now < (wait.nextAt or -math.huge) then
            return
        end
        local stack = e.log:stack(f.io, 7)
        if stack then
            self.returns[f.id] = nil
            task.amount = self:cell(c, stack)
            task.phase = 'back'
        elseif e.now - wait.since >= 30 then
            wait.nextAt = e.now + 1
        end
    elseif task.phase == 'back' then
        if e.log:transfer(f.io, c.inventory, 7, c.slot) then
            if task.amount >= self.materials[c.material].unit then
                s.pending[task.index] = { amount = task.amount }
            else
                self.retry[f.id][task.index] = e.now + 5
            end
            s.loading = nil
        end
    end
end

function R:tick()
    if not self.e.reserved then
        return
    end
    if self.e.now < (self.scanAt or -math.huge) then
        for _, f in ipairs(self.e.cfg.feeds) do
            self:receive(f)
        end
        return
    end
    self:scan()
    self.scanAt = self.e.io.time() + 1
end

function R:scan()
    local e = self.e
    if not self.draining then
        self:generators()
    end
    local released = false
    for _, f in ipairs(e.cfg.feeds) do
        released = self:observe(f) or released
        self:receive(f)
    end
    if self.draining then
        -- Read machines after their input cells: a cell may just have emptied into a new cycle.
        for _, f in ipairs(e.cfg.feeds) do
            self:generators(f.id)
        end
        local old = false
        for _, g in pairs(self.s.generators) do
            old = old or g.busy
        end
        for _, f in pairs(self.s.feeds) do
            old = old or f.loading or next(f.pending)
        end
        if old then
            for _, f in ipairs(e.cfg.feeds) do
                self.detail[f.id] = '等待已有纠缠加工完成'
            end
            return
        end
        self.draining = false
        released = true
    end
    -- Accepted orders may still need condensate while a normal shutdown drains them.
    if e.stopping and #e.s.queue == 0 then
        local busy = false
        for _, s in pairs(e.s.arrays) do
            if s.batch then
                busy = true
            end
        end
        if not busy then
            return
        end
    end
    -- Clearing a completed production claim must precede the matching stock read.
    e:stockRead(released)
    local pending = {}
    for _, f in ipairs(e.cfg.feeds) do
        local s = self.s.feeds[f.id]
        for i, p in pairs(s.pending) do
            local key = self.materials[f.cells[i].material].condensate
            pending[key] = (pending[key] or 0) + p.amount
        end
        if s.loading then
            local key = self.materials[f.cells[s.loading.index].material].condensate
            pending[key] = (pending[key] or 0) + (s.loading.capacity or 0)
        end
    end
    -- Potential output is retained until every generator consuming that cell has finished.
    local capacity = e.U.total(e.stock) + e.U.total(pending)
    -- Grants issued this tick are already reserved. Count only batches still waiting.
    local waiting = e:waitingDemand()
    for _, b in ipairs(e.cfg.bands) do
        local m = self.materials[b.material]
        local free = (e.stock[m.condensate] or 0) - (e.reserved[m.condensate] or 0)
        if free <= b.low or free < (waiting[m.condensate] or 0) then
            self.s.active[b.material] = true
        end
        if free >= math.max(b.high, waiting[m.condensate] or 0) then
            self.s.active[b.material] = false
        end
    end
    for _, f in ipairs(e.cfg.feeds) do
        local s = self.s.feeds[f.id]
        self.detail[f.id] = s.loading and '搬运流体元件'
            or next(s.pending) and '等待纠缠装置加工'
            or '库存充足'
        if not s.loading and not next(s.pending) then
            for _, c in ipairs(f.cells) do
                if self.s.active[c.material] then
                    self.detail[f.id] = '等待补充原料'
                    break
                end
            end
        end
        if not s.loading then
            for offset = 1, #f.cells do
                local i = ((s.cursor or 0) + offset - 1) % #f.cells + 1
                local c = f.cells[i]
                local m = self.materials[c.material]
                local b = self.bands[c.material]
                local target = (e.reserved[m.condensate] or 0)
                    + math.max(b.high, waiting[m.condensate] or 0)
                local forecast = (e.stock[m.condensate] or 0) + (pending[m.condensate] or 0)
                if
                    self.s.active[c.material]
                    and forecast < target
                    and not s.pending[i]
                    and e.now >= (self.retry[f.id][i] or 0)
                then
                    local _, cap = self:cell(c)
                    if capacity + cap <= e.cfg.fieldLimit then
                        s.cursor = i
                        s.loading = { index = i, phase = 'out', capacity = cap }
                        pending[m.condensate] = (pending[m.condensate] or 0) + cap
                        capacity = capacity + cap
                        self.detail[f.id] = '搬运流体元件'
                        break
                    else
                        self.detail[f.id] = '当前元件完全存入有超出场强上限风险'
                    end
                end
            end
        end
    end
end
return R
