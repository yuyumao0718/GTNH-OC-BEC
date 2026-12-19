local make = assert(loadfile(ROOT .. 'tests/simplified.lua'))('fixture')
local U = dofile(ROOT .. 'ma_util.lua')
-- The five counts left in the six-array receiver after a server crash.
local wave = make(6, 0, { nodes = 16 })
wave.pattern.inputs = {
    { name = 'coil', label = 'UIV 线圈', size = 1, damage = 0 },
    { name = 'rod', label = '原初恒坚钢长杆', size = 1, damage = 0 },
    { name = 'wire', label = '对立合金细线', size = 8, damage = 0 },
    { name = 'gt', label = '中立合金箔', size = 4, damage = 29190 },
    { name = 'gt', label = '静寂合金螺丝', size = 8, damage = 27189 },
}
local stock = U.copy(wave.pattern.inputs)
for i, n in ipairs({ 1344904, 1344904, 10759232, 5379612, 10759224 }) do
    stock[i].size, stock[i].label = n, nil
end
wave.components.receiver.getItemsInNetwork = function()
    return stock
end
wave.boot()
for _ = 1, 50 do
    wave.tick()
    if wave.e.missing then
        break
    end
end
return wave, stock
