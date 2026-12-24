-- One ledger per raw AE network, regardless of how many entanglers share it.
local R = {}
R.__index = R
function R.new(engine)
    if engine.cfg.externalRefill then
        return nil
    end
    local self = setmetatable({
        e = engine,
        materials = engine.M.byName,
        bands = engine.U.index(engine.cfg.bands, 'material'),
        detail = {},
        retry = {},
    }, R)
    local e = engine
    local progress = e.io.startup
    self.s = { feeds = {}, generators = {}, active = {} }
    e.s.refill = self.s
    self.draining = true
    for _, f in ipairs(e.cfg.feeds) do
        local state = { pending = {} }
        self.s.feeds[f.id] = state
        self.retry[f.id] = {}
        for i, c in ipairs(f.cells) do
            if progress then
                progress('盘点预缓存元件', e.M.name(c.material), i - 1, #f.cells)
            end
            local stack = e.log:stack(c.inventory, c.slot)
            if not stack then
                assert(
                    not state.loading and (e.log:stack(f.io, 1) or e.log:stack(f.io, 7)),
                    '请将预缓存流体元件放回登记的驱动器槽位'
                )
                state.loading = { index = i, phase = 'io' }
            elseif stack.storedFluidCount >= self.materials[c.material].unit then
                state.pending[i] = { amount = stack.storedFluidCount }
            end
        end
        if progress then
            progress('盘点预缓存元件', '预缓存元件检查完成', #f.cells, #f.cells)
        end
    end
    return self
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
        local s = self.s.generators[g.address]
        -- Startup and emptying a cell can reveal new work. Between them, follow busy machines only.
        if g.feed == feed or (not feed and s.busy) then
            local p = e.io.proxy(g.address)
            local busy = p.hasWork()
            local progress = busy and p.getWorkProgress() or 0
            if not s then
                s = { epoch = 0 }
                self.s.generators[g.address] = s
                p.setWorkAllowed(true)
            elseif s.busy and (not busy or progress < s.progress) then
                s.epoch = s.epoch + 1
            end
            s.busy, s.progress = busy, progress
        end
    end
end

function R:observe(f)
    local e = self.e
    local s = self.s.feeds[f.id]
    local released = false
    for i, pending in pairs(s.pending) do
        if pending.finish then
            local done = true
            for address, epoch in pairs(pending.finish) do
                local g = self.s.generators[address]
                if g.busy and g.epoch < epoch then
                    done = false
                    break
                end
            end
            if done then
                s.pending[i] = nil
                released = true
            end
        else
            local c = f.cells[i]
            local amount = e.log:stack(c.inventory, c.slot).storedFluidCount
            if amount < self.materials[c.material].unit then
                -- The last input may have started a cycle since the preceding machine read.
                self:generators(f.id)
                pending.finish = {}
                for _, g in ipairs(e.cfg.generators) do
                    local gs = self.s.generators[g.address]
                    if g.feed == f.id and gs.busy then
                        pending.finish[g.address] = gs.epoch + 1
                    end
                end
            end
        end
    end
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
        task.since = task.since or e.now
        if task.nextAt and e.now < task.nextAt then
            return
        end
        local stack = e.log:stack(f.io, 7)
        if stack then
            task.amount = stack.storedFluidCount
            task.phase = 'back'
        elseif e.now - task.since >= 30 then
            task.nextAt = e.now + 1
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
    -- Reuse the dispatch snapshot until an in-flight amount leaves the pending total.
    if released then
        e.stock = e.storage.getStoredCondensate()
    end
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
                    local stack = e.log:stack(c.inventory, c.slot)
                    local cap = stack.storedFluidCount + stack.remainingFluidCount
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
