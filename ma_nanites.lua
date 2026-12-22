-- Follow the lowest progress inside the reference window.
local L = {}
function L.steps(raw)
    local result = {}
    for _, s in pairs(raw) do
        result[#result + 1] = { tier = s.nanite.tier, start = s.start, finish = s['end'] }
    end
    table.sort(result, function(a, b)
        return a.start < b.start
    end)
    assert(#result > 0, '没有读取到配方步骤')
    return result
end
-- Missing tiers are transient while a node initializes its first tick.
function L.choose(workers, previous, length)
    local threshold = previous and previous - 0.3 * length or -math.huge
    local lowest, eligible
    for _, w in ipairs(workers) do
        if w.tier then
            if not lowest or w.progress < lowest.progress then
                lowest = w
            end
            if w.progress >= threshold and (not eligible or w.progress < eligible.progress) then
                eligible = w
            end
        end
    end
    return eligible or lowest
end

function L.tier(required, cells)
    for tier = required, 10 do
        if cells[tier] then
            return tier
        end
    end
    error('未配置能够满足 T' .. required .. ' 的蜂群')
end

function L.requested(steps, progress)
    for _, s in ipairs(steps) do
        if progress >= s.start and progress < s.finish then
            return s.tier, s
        end
    end
end

return L
