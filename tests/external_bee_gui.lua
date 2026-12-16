local C = dofile(ROOT .. 'ma_config.lua')
local U = dofile(ROOT .. 'ma_util.lua')
local M = dofile(ROOT .. 'ma_materials.lua')
local G = dofile(ROOT .. 'ma_gui.lua')
local F = dofile(ROOT .. 'ma_editor.lua')
local unicode = { len = utf_len, sub = utf_sub, wlen = utf_width, char = utf_char }

for _, size in ipairs({ { 80, 25 }, { 120, 38 }, { 160, 50 } }) do
    local ui = G.new({
        getResolution = function()
            return size[1], size[2]
        end,
        setForeground = function() end,
        setBackground = function() end,
        set = function(x, y, text)
            assert(x >= 1 and y >= 1 and y <= size[2] and x + utf_width(text) - 1 <= size[1])
        end,
    }, {}, unicode, C, M)
    local function shows(text)
        for _, row in ipairs(ui.rows) do
            for _, span in ipairs(row) do
                if span[2]:find(text, 1, true) then
                    return true
                end
            end
        end
    end
    local ex = dofile(ROOT .. 'examples/two-arrays.lua')
    local cfg = ex.cfg
    -- The fluid drive uses slot 1. Different slots still require separate faces.
    cfg.beePools[1].cells[1].slot, cfg.beePools[1].cells[2].slot = 2, 3
    local original = U.copy(cfg)
    local drafts = 0
    local editor = F.new(ui, cfg, ex.component, {
        U = U,
        draft = function()
            drafts = drafts + 1
        end,
        write = function() end,
    })
    local function click(id)
        editor:draw()
        for _, hit in ipairs(ui.hits) do
            if hit.id == id then
                editor:event('touch', 'screen', hit.x + hit.w - 1, hit.y, 0)
                editor:draw()
                return
            end
        end
        error('missing control ' .. id)
    end
    click('tab:2')
    assert(shows('蜂群切换方式') and shows('[OC 控制]') and shows('[外部控制]'))
    assert(shows('新增蜂群池') and not cfg.externalBees)
    click('bees:external')
    click('bees:external')
    assert(cfg.externalBees and drafts == 1 and shows('约束场设备'))
    assert(not shows('蜂群池') and not shows('箱子') and #editor:objects() == 1)
    assert(not shows('左键下一项'))
    editor:event('key_down', 'keyboard', 97)
    assert(#cfg.beePools == #original.beePools and drafts == 1)
    click('tab:3')
    for i in ipairs(cfg.arrays) do
        click('select:' .. i)
        for _, row in ipairs(editor:form()) do
            assert(not row.label:find('蜂群') and not row.label:find('箱子'))
            assert(not row.label:find('ME-IO'))
        end
        assert(shows('绑定未分配节点') and shows('麦克斯韦门'))
        assert(not shows('左键下一项'))
    end
    click('tab:2')
    click('bees:oc')
    assert(drafts == 2 and shows('新增蜂群池') and U.equal(cfg, original))
    click('bees:external')
    click('tab:1')
    click('select:2')
    assert(shows('流体转运器'))
    -- Reuse TA for fluids without linking the fluid drive to an inactive bee inventory.
    for _, row in ipairs(editor:form()) do
        if row.label == '流体转运器' then
            row.set('TA')
        elseif row.label == '主网流体转运 ME-IO 端口方向' then
            row.set(5)
        end
    end
    click('save')
    assert(editor.saved, editor.message)
    assert(cfg.feeds[1].cells[1].inventory == 'raw' and editor:inventory('raw').transposer == 'TA')
    assert(U.equal(cfg.beePools, original.beePools) and U.equal(cfg.arrays, original.arrays))

    editor = F.new(ui, cfg, ex.component, editor.save)
    click('tab:2')
    click('bees:oc')
    click('save')
    assert(not editor.saved and editor.message:find('流体驱动器与蜂群箱', 1, true))
    assert(cfg.feeds[1].cells[1].inventory == 'raw')
    click('tab:1')
    click('select:2')
    for _, row in ipairs(editor:form()) do
        if row.label == '流体转运器' then
            row.set('TF')
        end
    end
    click('save')
    assert(editor.saved, editor.message)
    assert(editor:inventory('bees-A').transposer == 'TA')
    assert(editor:inventory('raw').transposer == 'TF')

    local demo = dofile(ROOT .. 'tests/gui_fixture.lua')
    local e = demo.engine
    e.cfg.externalBees, e.provided, e.stopping = true, nil, true
    ui.tab = 2
    ui:runtime(e, demo.refill)
    assert(shows('蜂群由外部控制') and not shows('回收蜂群') and not shows('未借用'))
    if size[1] == 80 then
        ui.nodeOnly = true
        ui:runtime(e, demo.refill)
    end
    assert(shows('蜂群由外部控制') and shows('并行 T2') and shows('76.0%'))
    assert(not shows('未装载') and not shows('等蜂群') and not shows('等T'))
    if size[1] == 160 then
        assert(ui.nodePages == 1 and shows('#16  '))
    end
end
print('  PASS OC/external mode switching, hidden bee bindings, fluid setup and node progress')
