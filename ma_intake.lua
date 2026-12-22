-- Solid-only AE orders. Replenishment has its own isolated fluid network.
-- No machine may consume from the receiver until its admission gate has closed.
local I = {}
function I.key(s)
    local tag = s.hasTag and assert(s.tag, '无法读取物品 NBT，请启用 OC 的 NBT 访问')
        or ''
    return 'i:' .. #s.name .. ':' .. s.name .. ':' .. tostring(s.damage or 0) .. ':' .. tag
end

function I.inventory(items)
    local counts = {}
    for _, s in pairs(items) do
        if s.size > 0 then
            local key = I.key(s)
            counts[key] = (counts[key] or 0) + s.size
        end
    end
    return counts
end

local function subset(a, b)
    for key in pairs(a) do
        if not b[key] then
            return false
        end
    end
    return true
end

local function identity(counts)
    local keys, parts = {}, {}
    for key in pairs(counts) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
        parts[#parts + 1] = #key .. ':' .. key .. '=' .. counts[key]
    end
    return table.concat(parts, ';')
end
-- Only the fifteen BEC computation singularities; the base singularity is not included.
function I.singularity(outputs)
    local key = next(outputs)
    if not key or next(outputs, key) then
        return
    end
    for tier = 0, 14 do
        local name = tier < 10 and 'universalsingularities:universal.circuit.singularity'
            or 'universalsingularities:universal.circuit2.singularity'
        if key == I.key({ name = name, damage = tier < 10 and tier or tier - 10 }) then
            return tier + 1
        end
    end
end

local function patternItems(stacks, message, labels)
    local counts, label = {}
    for _, s in pairs(stacks) do
        if s.name and (s.amount or s.size) > 0 then
            assert(s.damage ~= nil and not s.fluidPacket, message)
            local key = I.key(s)
            counts[key] = (counts[key] or 0) + s.size
            if labels then
                labels[key] = s.label or s.name .. ':' .. s.damage
            end
            label = label or s.label or s.name
        end
    end
    return counts, label
end

function I.catalog(patterns)
    local result = { patterns = {}, labels = {} }
    for slot, p in pairs(patterns) do
        assert(p.isCraftable == false, '请将槽位 ' .. slot .. ' 中的样板设为处理样板')
        local inputs = patternItems(
            p.inputs,
            '处理样板的输入只能包含固体原料，请删除流体输入',
            result.labels
        )
        local outputs, label = patternItems(p.outputs, '处理样板的输出必须是物品')
        assert(next(inputs), '槽位 ' .. slot .. ' 中的样板未填写固体原料')
        assert(next(outputs), '处理样板未填写物品输出')
        local signature = identity(inputs)
        local entry = {
            slot = slot,
            inputs = inputs,
            label = label,
            singularity = I.singularity(outputs),
            key = #signature .. ':' .. signature .. identity(outputs),
        }
        for _, other in ipairs(result.patterns) do
            assert(
                not subset(entry.inputs, other.inputs) and not subset(other.inputs, entry.inputs),
                '无法区分槽位 '
                    .. slot
                    .. ' 与 '
                    .. other.slot
                    .. ' 的样板；公共原料子网无法区分这些原料，请删除或调整冲突样板'
            )
        end
        result.patterns[#result.patterns + 1] = entry
    end
    assert(#result.patterns > 0, '配置的样板接口中没有处理样板')
    return result
end

function I.identify(catalog, counts)
    local partial
    for _, p in ipairs(catalog.patterns) do
        if subset(counts, p.inputs) then
            if subset(p.inputs, counts) then
                return p
            end
            -- The catalog excludes nested input sets. Two candidates are ambiguous.
            if partial then
                return nil
            end
            partial = p
        end
    end
    assert(
        partial,
        '公共原料子网中有无法识别或混入其他配方的原料，已停止接单；请核对原料和处理样板'
    )
    return partial
end
-- A stopped admission gate leaves k complete vectors plus at most one partial vector.
-- The largest ceil(r_i/v_i) includes that accepted partial delivery; floor-min is ready now.
function I.receipts(pattern, counts)
    local admitted, complete = 0, math.huge
    for key, need in pairs(pattern.inputs) do
        local n = counts[key] or 0
        admitted = math.max(admitted, math.ceil(n / need))
        complete = math.min(complete, math.floor(n / need))
    end
    assert(
        complete >= admitted - 1 or not subset(pattern.inputs, counts),
        '多份配方原料未到齐，接收库存可能被提前抽取或发生混料'
    )
    return admitted, complete
end

function I.shortages(catalog, pattern, counts, admitted)
    local missing = {}
    for key, need in pairs(pattern.inputs) do
        local amount = admitted * need - (counts[key] or 0)
        if amount > 0 then
            missing[#missing + 1] = { label = catalog.labels[key], count = amount }
        end
    end
    table.sort(missing, function(a, b)
        return a.label < b.label
    end)
    return missing
end
return I
