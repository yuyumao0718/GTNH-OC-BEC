-- Each ME-IO port belongs to one transposer.
local L = {}
L.__index = L
function L.new(cfg, proxy, U)
    return setmetatable({ proxy = proxy, inventories = U.index(cfg.inventories) }, L)
end
function L:stack(id, slot)
    local e = self.inventories[id]
    return self.proxy(e.transposer).getStackInSlot(e.side, slot)
end

function L:transfer(source, target, sourceSlot, targetSlot)
    local from, to = self.inventories[source], self.inventories[target]
    local mover = self.proxy(from.transposer)
    return assert(mover.transferItem(from.side, to.side, 1, sourceSlot, targetSlot)) > 0
end
return L
