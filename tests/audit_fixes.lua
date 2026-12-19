local C = dofile(ROOT .. 'ma_config.lua')
local U = dofile(ROOT .. 'ma_util.lua')
local M = dofile(ROOT .. 'ma_materials.lua')
local G = dofile(ROOT .. 'ma_gui.lua')
local F = dofile(ROOT .. 'ma_editor.lua')
local make = assert(loadfile(ROOT .. 'tests/simplified.lua'))('fixture')

local function newUI(size)
    return G.new({
        getResolution = function()
            return size[1], size[2]
        end,
        set = function() end,
        setForeground = function() end,
        setBackground = function() end,
    }, {}, { len = utf_len, sub = utf_sub, wlen = utf_width, char = utf_char }, C, M)
end

local function text(ui)
    local result = {}
    for _, row in ipairs(ui.rows) do
        for _, span in ipairs(row) do
            result[#result + 1] = span[2]
        end
    end
    return table.concat(result, ' | ')
end

local function field(editor, label)
    for _, f in ipairs(editor:form()) do
        if f.label == label then
            return f
        end
    end
    error('missing field: ' .. label)
end

local function click(editor, id)
    editor:draw()
    for _, h in ipairs(editor.ui.hits) do
        if h.id == id then
            assert(h.x + h.w - 1 <= editor.ui.w and h.y <= editor.ui.h)
            editor:event('touch', 'screen', h.x, h.y, 0)
            return
        end
    end
    error('missing control: ' .. id)
end

local function untilPhase(w, phase)
    for _ = 1, 2000 do
        w.tick()
        local b = w.state.arrays.a1.batch
        if b and b.phase == phase then
            return b
        end
    end
    error('phase not reached: ' .. phase)
end

do
    local ex = dofile(ROOT .. 'examples/two-arrays.lua')
    ex.cfg.intakeTimeout = nil
    assert(C.defaults(ex.cfg).intakeTimeout == 10)
    local editor = F.new(newUI({ 160, 50 }), ex.cfg, ex.component, {
        U = U,
        write = function() end,
        draft = function() end,
    })
    local label = '取料超时定位（秒，0 关闭）'
    editor:act('tab:3')
    editor:activate(field(editor, label))
    editor:event('clipboard', 'keyboard', '0')
    click(editor, 'confirm-edit')
    editor:act('select:2')
    assert(field(editor, label).get() == 0 and C.validate(ex.cfg, ex.component, U))
    ex.cfg.intakeTimeout = -1
    assert(not pcall(C.validate, ex.cfg, ex.component, U))
end
print('  PASS timeout defaults to ten seconds and is shared by all array settings')

do
    local ex = dofile(ROOT .. 'examples/shared-bees.lua')
    local size = { 160, 50 }
    local ui = newUI(size)
    local editor = F.new(ui, ex.cfg, ex.component, {
        U = U,
        draft = function()
            error('paging must not change the configuration')
        end,
    })
    local function scroll(x, direction)
        editor:event('scroll', 'screen', x, 8, direction)
        editor:draw()
    end
    for tab = 1, 4 do
        editor:act('tab:' .. tab)
        for i in ipairs(editor:objects()) do
            editor:act('select:' .. i)
            editor:draw()
            local before = text(ui)
            assert(not before:find('下一页') and not before:find('翻页'))
            assert((before:find('下一个') ~= nil) == (#editor:objects() > 1))
            scroll(60, -1)
            assert(text(ui) == before)
            editor:event('key_down', 'keyboard', 93, 27)
            editor:draw()
            assert(text(ui) == before)
        end
    end
    editor:act('tab:3')
    editor:draw()
    scroll(3, -1)
    assert(editor.pos == 2 and editor.offset == 1)
    size[1], size[2] = 80, 25
    editor:event('screen_resized')
    editor:draw()
    scroll(60, -1)
    assert(editor.offset == 7)
    click(editor, 'next')
    editor:draw()
    local last = text(ui)
    assert(editor.offset == 13 and last:find('箱子 2 的方向'))
    scroll(60, -1)
    scroll(3, -1)
    assert(text(ui) == last)
    editor:event('key_down', 'keyboard', 0, 201)
    assert(editor.offset == 7)
    click(editor, 'prev')
    assert(editor.offset == 1)
    editor:nodePicker(ex.cfg.arrays[2])
    editor:draw()
    assert(text(ui):find('下一页') and not text(ui):find('下一个'))
    scroll(60, -1)
    assert(editor.popup.page == 2 and editor.pos == 2)
    editor:act('back')
    editor:draw()
    scroll(60, -1)
    size[1], size[2] = 160, 50
    editor:event('screen_resized')
    editor:draw()
    assert(editor.offset == 1 and not text(ui):find('下一页'))
    editor:nodePicker(ex.cfg.arrays[2])
    editor:draw()
    local picker = text(ui)
    assert(not picker:find('下一页') and not picker:find('下一个'))
    scroll(3, -1)
    assert(text(ui) == picker)
end
print(
    '  PASS single-page settings stay put and long forms, pickers and object lists page independently'
)

do
    local w = make(2, 64, { nodes = 16 })
    w.cfg.intakeTimeout = 1
    w.components['a2:n2'].setMaxParallel = function()
        w.nodes['a2:n2'].max = 1
    end
    w.components['a2:n3'].getParallelRecipesInProgress = function()
        error('offline')
    end
    for _ = 1, 60 do
        w.tick()
    end
    assert(not next(w.e.errors) and w.closed and w.state.admission.problem == 'a2')
    for _, size in ipairs({ { 80, 25 }, { 120, 38 }, { 160, 50 } }) do
        local ui = newUI(size)
        ui:runtime(w.e, w.r)
        assert(text(ui):find('取料超时 · 观测阵列 2 节点 #2', 1, true))
        ui.tab, ui.selected[2], ui.nodeOnly = 2, 2, true
        ui:runtime(w.e, w.r)
        local screen = text(ui)
        assert(screen:find('#2  实际取料 1 份，计划 2 份', 1, true))
        assert(screen:find('#3  无法读取节点', 1, true) and screen:find('a2:n3', 1, true))
        assert(screen:find('#1  已取料 2 份', 1, true))
    end
end
print('  PASS timeout shows the affected array, short intake, unreachable node and addresses')

do
    local w = make(1, 16, { nodes = 16 })
    w.cfg.intakeTimeout = 1
    local receiver = w.components.receiver
    local read = receiver.getItemsInNetwork
    receiver.getItemsInNetwork = function()
        if w.admitted == 16 then
            return { { name = 'extra', damage = 0, size = 1 } }
        end
        return read()
    end
    for _ = 1, 60 do
        w.tick()
    end
    local ui = newUI({ 80, 25 })
    ui:runtime(w.e, w.r)
    assert(w.closed and text(ui):find('请检查公共原料子网', 1, true))
    receiver.getItemsInNetwork = read
    w.finish()
    ui:runtime(w.e, w.r)
    assert(not text(ui):find('取料超时', 1, true))
end
print('  PASS unexpected AE remainder points to the subnet and clears after the balance matches')

do
    local ex = dofile(ROOT .. 'examples/shared-bees.lua')
    assert(C.validate(ex.cfg, ex.component, U))
    local a, b = ex.cfg.arrays[1], ex.cfg.arrays[2]
    local inv = U.index(ex.cfg.inventories)
    local before = U.copy(inv[b.loadPort])
    inv[b.loadPort].transposer = inv[a.loadPort].transposer
    inv[b.loadPort].side = inv[a.loadPort].side
    local ok, err = pcall(C.validate, ex.cfg, ex.component, U)
    assert(not ok and err:find('ME-IO 端口重复分配', 1, true))
    inv[b.loadPort].transposer, inv[b.loadPort].side = before.transposer, before.side
    assert(C.validate(ex.cfg, ex.component, U))
    local f = ex.cfg.feeds[1]
    inv[f.io].transposer, inv[f.io].side = inv[a.loadPort].transposer, inv[a.loadPort].side
    ok, err = pcall(C.validate, ex.cfg, ex.component, U)
    assert(not ok and err:find('ME-IO 端口重复分配', 1, true))
end
print(
    '  PASS physical ME-IO aliases are rejected across arrays and precache; shared pools remain valid'
)

do
    local ex = dofile(ROOT .. 'examples/two-arrays.lua')
    local a, b = table.unpack(ex.cfg.arrays)
    local aNodes, bNodes = a.nodes, b.nodes
    a.nodes, b.nodes = {}, {}
    local hidden = {}
    local list = ex.component.list
    ex.component.list = function(...)
        local nextDevice = list(...)
        return function()
            local address, kind
            repeat
                address, kind = nextDevice()
            until not address or not hidden[address]
            return address, kind
        end
    end
    local editor = F.new(newUI({ 160, 50 }), ex.cfg, ex.component, {})
    editor:act('tab:3')
    local bind = 'field:' .. field(editor, '绑定未分配节点').index
    click(editor, bind)
    assert(not editor.popup and #a.nodes == 0 and editor.message:find('32', 1, true))
    click(editor, 'select:2')
    hidden[b.address] = true
    click(editor, bind)
    assert(editor:object().value == a and #a.nodes == 0 and #b.nodes == 0)
    click(editor, 'refresh')
    assert(#editor:objects() == 1 and editor:object().value == a)
    click(editor, bind)
    assert(#a.nodes == 0 and editor.message:find('32', 1, true))
    for _, n in ipairs(bNodes) do
        hidden[n.address] = true
    end
    click(editor, 'refresh')
    click(editor, bind)
    assert(U.equal(a.nodes, aNodes) and #b.nodes == 0 and #ex.cfg.arrays == 2)
    hidden = {}
    click(editor, 'refresh')
    click(editor, 'select:2')
    click(editor, bind)
    assert(U.equal(b.nodes, bNodes))

    -- Removing an earlier row keeps the current array and its manual picker.
    click(editor, 'field:' .. field(editor, '关联的传送节点：16 个').index)
    hidden[a.address] = true
    click(editor, 'refresh')
    assert(#editor:objects() == 1 and editor:object().value == b and editor.popup)
    hidden[a.address], hidden[b.address] = nil, true
    click(editor, 'refresh')
    assert(editor:object().value == a and not editor.popup and not editor.edit)
    hidden[a.address] = true
    click(editor, 'refresh')
    assert(#editor:objects() == 0 and not editor:object())
    hidden = {}
    click(editor, 'refresh')
    assert(#editor:objects() == 2 and U.equal(a.nodes, aNodes) and U.equal(b.nodes, bNodes))
end
print(
    '  PASS two-array disconnect, live list, explicit one-click retry, stable selection and reconnect'
)

do
    local ex = dofile(ROOT .. 'examples/shared-bees.lua')
    local cfg, a = ex.cfg, ex.cfg.arrays[1]
    cfg.arrays[2].enabled = false
    for _, inv in ipairs(cfg.inventories) do
        if inv.transposer == 'TA' then
            inv.transposer = ''
        end
    end
    table.insert(cfg.inventories, { id = 'unused', transposer = 'TA', side = 5 })
    local writes, fullScans = 0, 0
    local visible = { 'TB', 'TF' }
    local list = ex.component.list
    ex.component.list = function(kind, exact)
        if not kind then
            fullScans = fullScans + 1
            return list()
        end
        assert(kind == 'transposer' and exact)
        local i = 0
        return function()
            i = i + 1
            return visible[i]
        end
    end
    local editor = F.new(newUI({ 160, 50 }), cfg, ex.component, {
        draft = function()
            writes = writes + 1
        end,
    })
    editor:act('tab:3')
    local f = field(editor, '蜂群转运器')
    local button = 'field:' .. f.index
    assert(editor:value(f) == '绑定未分配转运器')
    click(editor, button)
    assert(#editor.popup.options == 0 and writes == 0)
    table.insert(visible, 'TE')
    table.insert(visible, 'TA')
    click(editor, 'back')
    click(editor, button)
    assert(#editor.popup.options == 2 and editor.popup.options[1].value == 'TA')
    assert(f.get() == '' and writes == 0)
    table.remove(visible, 3)
    click(editor, 'refresh')
    assert(#editor.popup.options == 1 and f.get() == '' and writes == 0)
    click(editor, 'back')
    click(editor, button)
    assert(not editor.popup and editor:value(f) == 'TA' and writes == 1)
    assert(editor:inventory(a.unloadPort).transposer == 'TA')
    for _, box in ipairs(a.beeBoxes) do
        assert(editor:inventory(box.inventory).transposer == 'TA')
    end
    -- A box connection from a previous pool still belongs to this array.
    table.insert(cfg.inventories, { id = 'old-box', transposer = 'TA', side = 4 })
    table.insert(a.beeBoxes, { box = 3, inventory = 'old-box' })
    table.insert(visible, 'TD')
    click(editor, button)
    assert(#editor.popup.options == 1 and editor.popup.options[1].value == 'TD')
    assert(f.get() == 'TA' and writes == 1)
    table.insert(visible, 'TC')
    click(editor, 'refresh')
    assert(#editor.popup.options == 2 and editor.popup.options[1].value == 'TC')
    click(editor, 'pick:1')
    assert(f.get() == 'TC' and writes == 2)
    assert(editor:inventory('old-box').transposer == 'TC' and editor:inventory('old-box').side == 4)
    click(editor, button)
    assert(#editor.popup.options == 2 and editor.popup.options[1].value == 'TA')
    assert(fullScans == 1)
    click(editor, 'back')
    editor:act('tab:1')
    for i, o in ipairs(editor:objects()) do
        if o.kind == 'feed' then
            editor:act('select:' .. i)
            break
        end
    end
    editor.devices = { { address = 'TB', kind = 'transposer' } }
    local fluid = field(editor, '流体转运器')
    click(editor, 'field:' .. fluid.index)
    assert(#editor.popup.options == 1 and editor.popup.options[1].value == 'TB')
    assert(fluid.get() == 'TF' and writes == 2)
end
print(
    '  PASS array-only free transposer selection, live refresh, rebind and unchanged manual fluid selection'
)

for _, size in ipairs({ { 80, 25 }, { 120, 38 }, { 160, 50 } }) do
    local ex = dofile(ROOT .. 'examples/shared-bees.lua')
    local ui = newUI(size)
    local writes = 0
    local editor = F.new(ui, ex.cfg, ex.component, {
        U = U,
        write = function() end,
        draft = function()
            writes = writes + 1
        end,
    })
    editor:act('tab:3')
    local original = U.copy(ex.cfg)
    editor:activate(field(editor, '关联的传送节点：16 个'))
    assert(editor.popup and writes == 0 and U.equal(original, ex.cfg))
    click(editor, 'refresh')
    assert(writes == 0)
    click(editor, 'back')
    editor:activate(field(editor, '绑定未分配节点'))
    assert(editor.message:find('已绑定 0 个节点', 1, true) and writes == 0)
    local a = ex.cfg.arrays[1]
    local node = table.remove(a.nodes)
    editor:activate(field(editor, '绑定未分配节点'))
    assert(writes == 1 and #a.nodes == 16 and a.nodes[16].address == node.address)
    assert(editor.message:find('已绑定 1 个节点', 1, true))
    local otherNodes = ex.cfg.arrays[2].nodes
    ex.cfg.arrays[2].nodes = {}
    editor:activate(field(editor, '绑定未分配节点'))
    assert(not editor.popup and writes == 1)
    assert(editor.message:find('未分配节点超过本阵列剩余位置', 1, true))
    ex.cfg.arrays[2].nodes = otherNodes
    editor:activate(field(editor, '算力奇点等待阈值（秒）'))
    editor:event('clipboard', 'keyboard', 'bad')
    click(editor, 'confirm-edit')
    assert(editor.edit and editor.message:find('请输入', 1, true))
    click(editor, 'cancel-edit')
    assert(not editor.edit and ex.cfg.singularityWait == 300 and writes == 1)
    editor:activate(field(editor, '算力奇点等待阈值（秒）'))
    editor:event('clipboard', 'keyboard', '120')
    click(editor, 'confirm-edit')
    assert(not editor.edit and ex.cfg.singularityWait == 120 and writes == 2)
    editor:activate(field(editor, '阵列名称'))
    editor:event('clipboard', 'keyboard', '未保存名称')
    click(editor, 'cancel-edit')
    assert(a.name ~= '未保存名称' and writes == 2)
    editor:activate(field(editor, '阵列名称'))
    editor:event('clipboard', 'keyboard', '测试阵列')
    click(editor, 'confirm-edit')
    assert(a.name == '测试阵列' and writes == 3)
    editor:act('tab:4')
    editor:activate(field(editor, '主网样板 ME 接口：2 个'))
    assert(editor.popup and writes == 3)
    click(editor, 'back')
    editor:act('tab:3')
    local door = a.diode
    a.diode = ''
    editor:activate(field(editor, '麦克斯韦门：未绑定'))
    assert(a.diode == door and not editor.popup and writes == 4)

    editor:act('tab:2')
    for i, o in ipairs(editor:objects()) do
        if o.kind == 'box' and o.box == 1 then
            editor:act('select:' .. i)
            break
        end
    end
    editor:draw()
    local slots = {}
    for _, h in ipairs(ui.hits) do
        local number = h.id:match('^slot:(%d+)$')
        if number then
            slots[tonumber(number)] = h
        end
    end
    assert(#slots == 27)
    for i, h in ipairs(slots) do
        assert(ui:hit(h.x + h.w - 1, h.y + 1) == h.id)
        assert(ui:hit(h.x, h.y + 2) ~= h.id)
        editor:event('touch', 'screen', h.x, h.y, 0)
        assert(editor.selected[i])
        editor:event('touch', 'screen', h.x + 1, h.y + 1, 0)
        assert(not editor.selected[i])
    end
    for i, o in ipairs(editor:objects()) do
        if o.kind == 'pool' then
            editor.pos = i
            break
        end
    end
    editor:activate(field(editor, '新增箱子'))
    assert(writes == 5)
    editor:act('tab:3')
    field(editor, '蜂群转运器').set('TA')
    field(editor, '箱子 3 的方向').set(4)
    click(editor, 'save')
    assert(editor.saved, editor.message)
    assert(C.validate(ex.cfg, ex.component, U))

    local empty = dofile(ROOT .. 'examples/two-arrays.lua')
    empty.cfg.beePools = {}
    editor = F.new(ui, empty.cfg, empty.component, { U = U, write = function() end })
    editor:act('tab:3')
    editor:activate(field(editor, '使用的蜂群池'))
    editor:draw()
    assert(
        text(ui):find('新增蜂群池', 1, true)
            and not text(ui):find('没有可选设备', 1, true)
    )
end
print(
    '  PASS picker draft writes, binding messages, edit confirmation/cancel and empty-box saves at all resolutions'
)

do
    local w = make(1, 2)
    w.stock.entangled_neutronium = 0
    untilPhase(w, 'wait')
    local ui = newUI({ 160, 50 })
    ui:runtime(w.e, w.r)
    assert(text(ui):find('#1  已取料 1 份', 1, true))
end
do
    local w = make(1, 3, { nodes = 3, stageTicks = 400 })
    local b = untilPhase(w, 'run')
    w.nodes['a1:n1'].active = false
    w.nodes['a1:n2'].progress = 1
    w.e:recover(w.cfg.arrays[1], w.state.arrays.a1)
    b = w.state.arrays.a1.batch
    assert(#b.workers == 2 and b.workers[1].address == 'a1:n2')
    w.e:array(w.cfg.arrays[1])
    w.e.io.proxy = function()
        error('GUI must not read hardware')
    end
    local ui = newUI({ 160, 50 })
    ui:runtime(w.e, w.r)
    assert(text(ui):find('#1  空闲', 1, true))
    assert(text(ui):find('#2  1 并行', 1, true) and text(ui):find('#3  1 并行', 1, true))
    w.cfg.arrays[1].nodes[1], w.cfg.arrays[1].nodes[3] =
        w.cfg.arrays[1].nodes[3], w.cfg.arrays[1].nodes[1]
    ui:runtime(w.e, w.r)
    assert(text(ui):find('#1  1 并行', 1, true) and text(ui):find('#3  空闲', 1, true))
end
print(
    '  PASS accepted input and recovered sparse/reordered node identities display without hardware reads'
)

do
    local w = make(1, 2, { stageTicks = 400 })
    untilPhase(w, 'run')
    for _ = 1, 80 do
        w.tick()
    end
    local progress = w.nodes['a1:n1'].progress
    w.inputName = 'unexpected-output'
    w.inventories.receiver.slots[1].contents = 1
    for _ = 1, 80 do
        w.tick()
    end
    assert(w.e.errors.lane:find('已停止接单', 1, true))
    assert(not w.e.errors.lane:find('机器保持暂停', 1, true))
    assert(w.nodes['a1:n1'].progress > progress and w.closed)
    w.e:requestStop()
    local ok, err = pcall(w.e.drain, w.e)
    assert(
        not ok
            and err:find('无法完成已接订单', 1, true)
            and err:find(w.e.errors.lane, 1, true)
    )
end
do
    local w = make(1, 0)
    w.addFeed('feed', 1)
    w.boot()
    local ui = newUI({ 160, 50 })
    w.e.stock = { entangled_neutronium = 750 }
    w.e.reserved = {}
    w.r.s.active['molten.neutronium'] = true
    ui:runtime(w.e, w.r)
    assert(text(ui):find('等待预缓存', 1, true))
    w.r.s.feeds.feed.pending[1] = { amount = 576 }
    ui:runtime(w.e, w.r)
    assert(text(ui):find('正在预缓存', 1, true))
    w.r.s.feeds.feed.pending = {}
    w.r.s.feeds.feed.loading = { index = 1, phase = 'out' }
    ui:runtime(w.e, w.r)
    assert(text(ui):find('正在预缓存', 1, true))
    w.r.s.feeds.feed.loading = nil
    w.r.s.active['molten.neutronium'] = false
    ui:runtime(w.e, w.r)
    assert(not text(ui):find('等待预缓存', 1, true) and text(ui):find('充足', 1, true))
end
do
    local w = make(2, 2, { nodes = 2 })
    w.finish()
    local key = next(w.state.patterns)
    w.cfg.beePools[1].cells[2] = nil
    w.boot(w.state)
    w.state.queue = { { key = key, count = 1, id = 30 } }
    w.e:array(w.cfg.arrays[1])
    assert(w.e.status.a1:find('当前待分配订单', 1, true))
    w.e:schedule()
    w.e:array(w.cfg.arrays[1])
    assert(w.e.status.a1 == '空闲')
    w.cfg.beePools[1].cells[2] = { tier = 2, box = 1, slot = 2 }
    w.boot(w.state)
    w.e:array(w.cfg.arrays[1])
    assert(w.e.status.a1 == '空闲')
end
print('  PASS admission fault scope, precache activity and current-order-only capability messages')

do
    local I = dofile(ROOT .. 'ma_intake.lua')
    local function pattern(names)
        local inputs = {}
        for i, name in ipairs(names) do
            inputs[i] = { name = name, damage = 0, size = 1 }
        end
        return {
            isCraftable = false,
            inputs = inputs,
            outputs = { { name = 'output', damage = 0, size = 1 } },
        }
    end
    local a, b = pattern({ 'a', 'b' }), pattern({ 'a', 'c' })
    local catalog = I.catalog({ a, b })
    assert(not pcall(I.catalog, { a, a }))
    assert(not pcall(I.catalog, { a, pattern({ 'a' }) }))
    assert(I.identify(catalog, I.inventory(pattern({ 'a' }).inputs)) == nil)
    assert(I.identify(catalog, I.inventory(a.inputs)).inputs[I.key(a.inputs[2])] == 1)
    assert(not pcall(I.identify, catalog, I.inventory(pattern({ 'a', 'b', 'c' }).inputs)))
    -- A unique partial order can name a material even if none has arrived yet.
    local partial = I.inventory({ { name = 'b', size = 100, damage = 0 } })
    local p = I.identify(catalog, partial)
    local total, complete = I.receipts(p, partial)
    assert(total == 100 and complete == 0)
    local missing = I.shortages(catalog, p, partial, total)
    assert(#missing == 1 and missing[1].label == 'a:0' and missing[1].count == 100)
    partial[I.key(a.inputs[1])] = 97
    assert(not pcall(I.receipts, p, partial), 'mixed deliveries still require inspection')
end
print(
    '  PASS catalog uniqueness still rejects ambiguous templates; partial and mixed deliveries stay distinct'
)
