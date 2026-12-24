local C = {}
local function field(key, label, kind, default, extra)
    local f = { key = key, label = label, kind = kind, default = default }
    for k, v in pairs(extra or {}) do
        f[k] = v
    end
    return f
end

local function list(key, label, fields)
    return field(key, label, 'list', nil, { fields = fields })
end

local function ref(key, label, source)
    return field(key, label, 'choice', '', { source = source })
end

local function num(key, label, default, lo, hi)
    return field(key, label, 'number', default, { lo = lo or 0, hi = hi or 2147483647 })
end

local function dev(key, label, kind)
    return ref(key, label, 'device:' .. kind)
end

local function direction(key, label)
    return num(key, label, 0, 0, 5)
end

local function idField()
    return field('id', '名称 / ID', 'text', '')
end

local function arrayFields(...)
    return {
        dev('address', '观测阵列', 'assembler'),
        field('enabled', '启用', 'boolean', true),
        dev('diode', '麦克斯韦门', 'bec_diode'),
        list('nodes', '关联的传送节点', { dev('address', '节点', 'bec_io_node') }),
        ...,
    }
end

local externalArrayFields = arrayFields()
local managedArrayFields = arrayFields(
    ref('beePool', '使用的蜂群池', 'beePools'),
    ref('loadPort', '蜂群装载 ME-IO 端口', 'inventories'),
    ref('unloadPort', '蜂群回收 ME-IO 端口', 'inventories'),
    list('beeBoxes', '蜂群箱连接', {
        num('box', '箱子编号', 1, 1),
        ref('inventory', '蜂群箱连接', 'inventories'),
    })
)
C.schema = {
    dev('storage', '共享约束场', 'bec_storage'),
    num('fieldLimit', '约束场强度 L', 1000000000000, 1, 9007199254740991),
    field('externalRefill', '预缓存控制方式', 'boolean', false),
    field('externalBees', '蜂群切换方式', 'boolean', false),
    num('singularityWait', '算力奇点等待阈值（秒）', 300, 1),
    num('intakeTimeout', '取料超时定位（秒，0 关闭）', 10),
    num('batchThreshold', '动态分批阈值（秒，0 关闭）', 0),
    list('inventories', '元件容器连接', {
        idField(),
        dev('transposer', '连接容器的转运器', 'transposer'),
        direction('side', '容器方向'),
    }),
    list('channels', 'AE下单', {
        idField(),
        list(
            'patterns',
            '主网样板接口列表',
            { dev('address', '样板接口', 'pattern'), num('slots', '样板槽数', 36, 1, 128) }
        ),
        dev('buffer', '公共原料子网 ME 控制器', 'buffer'),
        dev('redstone', '接单红石 I/O', 'redstone'),
        direction('gateSide', '红石输出方向'),
    }),
    list('beePools', '共享蜂群池', {
        idField(),
        list('cells', '蜂群元件', {
            num('tier', '等级', 1, 1, 10),
            num('box', '箱子编号', 1, 1),
            num('slot', '末影箱槽位（1–27）', 1, 1, 27),
        }),
    }),
    list('arrays', '观测阵列', managedArrayFields),
    list('generators', '纠缠装置', {
        dev('address', '纠缠装置', 'generator'),
        ref('feed', '预缓存设备', 'feeds'),
    }),
    list('feeds', '预缓存设备', {
        idField(),
        ref('io', '主网流体转运 ME-IO 端口', 'inventories'),
        num('drive1Side', '第一台流体驱动器方向', 0, 0, 5),
        num('drive2Side', '第二台流体驱动器方向', 2, 0, 5),
        list('cells', '分区流体元件', {
            ref('material', '流体', 'materials'),
            num('slot', '驱动器槽位', 1, 1),
            ref('inventory', '流体驱动器', 'inventories'),
        }),
    }),
    list('bands', '流体预缓存', {
        ref('material', '流体', 'materials'),
        num('low', '下限 L', 1000000, 0, 9007199254740991),
        num('high', '目标 L', 2000000, 1, 9007199254740991),
    }),
}

function C.newRecord(fields, r)
    r = r or {}
    for _, f in ipairs(fields) do
        local key = f.key
        if r[key] == nil then
            r[key] = f.kind == 'list' and {} or f.default
        elseif f.kind == 'list' then
            assert(type(r[key]) == 'table', f.label .. '必须是列表')
            for _, child in ipairs(r[key]) do
                C.newRecord(f.fields, child)
            end
        end
    end
    return r
end

function C.defaults(cfg)
    return C.newRecord(C.schema, cfg)
end

local nativeKinds =
    { bec_io_node = true, bec_storage = true, bec_diode = true, transposer = true, redstone = true }

function C.scan(component, cfg)
    local devices = {}
    for a, k in component.list() do
        local d = { address = a, kind = k, methods = nativeKinds[k] and {} or component.methods(a) }
        if d.methods.getName then
            local ok, n = pcall(component.invoke, a, 'getName')
            if ok then
                d.name = n
            end
        end
        devices[#devices + 1] = d
    end
    table.sort(devices, function(a, b)
        return a.address < b.address
    end)
    local saved, online = {}, {}
    for _, a in ipairs(cfg.arrays) do
        saved[a.address] = true
    end
    for _, d in ipairs(devices) do
        if C.matches(d, 'assembler') then
            online[d.address] = true
            if not saved[d.address] then
                local x = C.newRecord(managedArrayFields)
                x.address = d.address
                if not cfg.externalBees and #cfg.beePools == 1 then
                    x.beePool = cfg.beePools[1].id
                end
                cfg.arrays[#cfg.arrays + 1] = x
            end
        end
    end
    return devices, online
end

function C.matches(d, kind)
    if kind == 'assembler' then
        return d.name == 'multi.bec.assembler'
    end
    if kind == 'generator' then
        return d.name == 'multi.bec.generator'
    end
    if kind == 'pattern' then
        return d.methods.getInterfacePattern ~= nil
    end
    if kind == 'buffer' then
        return d.methods.getItemsInNetwork ~= nil
    end
    return d.kind == kind
end

function C.unboundNodes(cfg, devices)
    local used = {}
    for _, a in ipairs(cfg.arrays) do
        for _, n in ipairs(a.nodes) do
            used[n.address] = true
        end
    end
    local nodes = {}
    for _, d in ipairs(devices) do
        if C.matches(d, 'bec_io_node') and not used[d.address] then
            nodes[#nodes + 1] = d
        end
    end
    return nodes
end

function C.bindNodes(cfg, array, devices)
    local nodes = C.unboundNodes(cfg, devices)
    if #array.nodes + #nodes > 16 then
        return false,
            string.format(
                '未分配节点超过本阵列剩余位置：在线未分配 %d 个，可再绑定 %d 个。请断开其他阵列的节点后重试，或点“关联的传送节点”手选。',
                #nodes,
                16 - #array.nodes
            )
    end
    for _, n in ipairs(nodes) do
        array.nodes[#array.nodes + 1] = { address = n.address }
    end
    return true, '已绑定 ' .. #nodes .. ' 个节点；本阵列共 ' .. #array.nodes .. ' 个'
end

function C.unboundDoors(cfg, devices)
    local used = {}
    for _, a in ipairs(cfg.arrays) do
        used[a.diode] = true
    end
    local doors = {}
    for _, d in ipairs(devices) do
        if C.matches(d, 'bec_diode') and not used[d.address] then
            doors[#doors + 1] = d
        end
    end
    return doors
end

function C.connectedArrays(cfg, component, kinds)
    local arrays = {}
    for _, a in ipairs(cfg.arrays) do
        if a.enabled then
            if component and kinds[a.address] == nil then
                kinds[a.address] = component.type(a.address) or false
            end
            if not component or kinds[a.address] then
                arrays[#arrays + 1] = a
            end
        end
    end
    return arrays
end

function C.bindingIds(arrays, feeds)
    local inventoryIds, poolIds = {}, {}
    for _, a in ipairs(arrays) do
        poolIds[a.beePool] = true
        inventoryIds[a.loadPort], inventoryIds[a.unloadPort] = true, true
        for _, b in ipairs(a.beeBoxes) do
            inventoryIds[b.inventory] = true
        end
    end
    for _, f in ipairs(feeds) do
        inventoryIds[f.io] = true
        for _, c in ipairs(f.cells) do
            inventoryIds[c.inventory] = true
        end
    end
    return inventoryIds, poolIds
end

function C.activeBindings(cfg, arrays)
    return C.bindingIds(cfg.externalBees and {} or arrays, cfg.externalRefill and {} or cfg.feeds)
end

function C.validate(cfg, component, U, progress)
    if progress then
        progress('校验配置', '检查设备绑定和元件位置')
    end
    local checked = {}
    for key, value in pairs(cfg) do
        checked[key] = value
    end
    local kinds = {}
    checked.arrays = C.connectedArrays(cfg, component, kinds)
    assert(#checked.arrays > 0, '请连接并启用至少一台观测阵列')
    -- Keep the saved wiring for switching back, but run only the selected controllers.
    if cfg.externalRefill then
        checked.generators, checked.feeds, checked.bands = {}, {}, {}
    end
    local inventoryIds, poolIds = C.activeBindings(cfg, checked.arrays)
    local function referenced(records, ids)
        local result = {}
        for _, value in ipairs(records) do
            if ids[value.id] then
                result[#result + 1] = value
            end
        end
        return result
    end
    checked.inventories = referenced(cfg.inventories, inventoryIds)
    checked.beePools = cfg.externalBees and {} or referenced(cfg.beePools, poolIds)
    local devices, count = {}, 0
    local function device(f, address)
        local kind = f.source:sub(8)
        local d = devices[address]
        if not d then
            if progress then
                progress(
                    '检查设备连接',
                    f.label
                        .. ' · '
                        .. address:sub(1, 12)
                        .. '；已检查 '
                        .. count
                        .. ' 个设备'
                )
            end
            d = {
                kind = assert(
                    kinds[address] or component.type(address),
                    '组件离线：' .. f.label .. ' ' .. address
                ),
            }
            devices[address] = d
            count = count + 1
        end
        if kind == 'assembler' or kind == 'generator' then
            d.methods = d.methods or component.methods(address)
            d.name = d.name or d.methods.getName and component.invoke(address, 'getName')
        elseif kind == 'pattern' or kind == 'buffer' then
            d.methods = d.methods or component.methods(address)
        end
        assert(C.matches(d, kind), '所选组件类型不正确：' .. f.label)
    end
    local function visit(fields, value, path)
        for _, f in ipairs(fields) do
            local v = value[f.key]
            local p = path .. f.label
            if f.kind == 'list' then
                local children = cfg.externalBees and f.key == 'arrays' and externalArrayFields
                    or f.fields
                for i, x in ipairs(v) do
                    visit(children, x, p .. ' / ' .. (x.id or x.address or i) .. ' / ')
                end
            elseif f.kind == 'number' then
                if f.key ~= 'fieldLimit' or not cfg.externalRefill then
                    assert(U.integer(v, f.lo, f.hi), p .. '数值无效')
                end
            elseif f.kind == 'boolean' then
                assert(type(v) == 'boolean', p .. '未设置')
            else
                assert(type(v) == 'string' and v ~= '', p .. '未设置')
                if component and f.source and f.source:sub(1, 7) == 'device:' then
                    device(f, v)
                end
            end
        end
    end
    visit(C.schema, checked, '')
    if progress then
        progress('检查设备连接', '设备连接检查完成', count, count)
    end
    assert(#cfg.channels == 1, '请配置唯一的公共原料子网')
    local function byId(records)
        local index = {}
        for _, x in ipairs(records) do
            assert(not index[x.id], '重复名称：' .. x.id)
            index[x.id] = x
        end
        return index
    end
    local inv, feeds, pools = byId(checked.inventories), byId(checked.feeds), byId(checked.beePools)
    local nodes, ports, owners, arrays, diodes = {}, {}, {}, {}, {}
    local function face(p)
        return p.transposer .. ':' .. p.side
    end
    local function port(id)
        local p = assert(inv[id], '未配置 ME-IO 端口连接：' .. id)
        local key = face(p)
        assert(
            not ports[key],
            'ME-IO 端口重复分配，请检查转运器和端口方向：' .. id .. ' / ' .. key
        )
        ports[key] = true
        return p
    end
    local function connected(a, b)
        assert(
            a.transposer == b.transposer,
            '元件容器和 ME-IO 端口须连接同一个转运器'
        )
    end
    local boxPools = {}
    for _, p in ipairs(checked.beePools) do
        assert(#p.cells > 0, '蜂群池未登记蜂群元件：' .. p.id)
        local slots = {}
        for _, c in ipairs(p.cells) do
            local key = c.box .. ':' .. c.slot
            assert(not slots[key], '蜂群箱槽位重复：' .. p.id .. ' / ' .. key)
            slots[key] = true
        end
    end
    local channel, patterns = cfg.channels[1], {}
    assert(#channel.patterns > 0, 'AE下单至少选择一个主网样板接口')
    for _, p in ipairs(channel.patterns) do
        assert(not patterns[p.address], '样板接口重复分配：' .. p.address)
        patterns[p.address] = true
    end
    for _, a in ipairs(checked.arrays) do
        assert(not arrays[a.address], '观测阵列重复分配')
        arrays[a.address] = true
        assert(not diodes[a.diode], '每台阵列须使用独立的麦克斯韦门')
        diodes[a.diode] = true
        assert(#a.nodes >= 1 and #a.nodes <= 16, '每台阵列须选择 1–16 个节点')
        for _, n in ipairs(a.nodes) do
            assert(not nodes[n.address], '节点重复分配：' .. n.address)
            nodes[n.address] = true
        end
    end
    for _, a in ipairs(cfg.externalBees and {} or checked.arrays) do
        local pool = assert(pools[a.beePool], '请选择使用的蜂群池：' .. a.address)
        local boxes = {}
        local load, unload = port(a.loadPort), port(a.unloadPort)
        connected(load, unload)
        for _, box in ipairs(a.beeBoxes) do
            assert(
                not boxes[box.box],
                '阵列的蜂群箱编号重复：' .. a.address .. ' / ' .. box.box
            )
            boxes[box.box] = true
            local container =
                assert(inv[box.inventory], '未配置蜂群箱连接：' .. box.inventory)
            local side = face(container)
            local key = a.beePool .. ':' .. box.box
            assert(
                not boxPools[side] or boxPools[side] == key,
                '不同蜂群箱不能使用同一转运器的同一方向：' .. side
            )
            boxPools[side] = key
            connected(container, load)
            assert(not ports[side], '蜂群箱与 ME-IO 端口方向冲突：' .. side)
        end
        for _, c in ipairs(pool.cells) do
            assert(
                boxes[c.box],
                '阵列缺少蜂群箱连接：' .. a.address .. ' / 箱子 ' .. c.box
            )
        end
    end
    local band = {}
    for _, b in ipairs(checked.bands) do
        assert(
            not band[b.material] and b.high > b.low and b.high <= cfg.fieldLimit,
            '流体重复配置，或预缓存目标不满足：下限 < 目标 ≤ 场强容量'
        )
        band[b.material] = true
    end
    local gen, assigned = {}, {}
    for _, g in ipairs(checked.generators) do
        assert(
            feeds[g.feed] and not gen[g.address],
            '纠缠装置重复配置，或未配置对应的预缓存设备'
        )
        gen[g.address], assigned[g.feed] = true, true
    end
    for _, f in ipairs(checked.feeds) do
        local ioPort = port(f.io)
        local portFace = face(ioPort)
        assert(
            not boxPools[portFace],
            '主网流体转运 ME-IO 端口与蜂群箱方向冲突：' .. portFace
        )
        assert(
            assigned[f.id],
            '预缓存设备未关联纠缠装置，请在第 1 页启用纠缠装置：' .. f.id
        )
        local seen = {}
        for _, c in ipairs(f.cells) do
            assert(
                band[c.material] and not seen[c.material],
                '预缓存流体元件重复配置，或未设置对应流体的预缓存目标'
            )
            seen[c.material] = true
            local drive = assert(inv[c.inventory], '未配置流体驱动器：' .. c.inventory)
            connected(drive, ioPort)
            local side = face(drive)
            assert(not boxPools[side], '流体驱动器与蜂群箱方向冲突：' .. side)
            assert(not ports[side], '流体驱动器与 ME-IO 端口方向冲突：' .. side)
            local slot = side .. ':' .. c.slot
            assert(not owners[slot], '元件槽位重复：' .. slot)
            owners[slot] = true
        end
    end
    return true, checked, kinds
end
return C
