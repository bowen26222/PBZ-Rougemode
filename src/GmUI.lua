local Native = require('Native')
local Locale = require('Locale')
local ShopUI = require('ShopUI')
local GmUI = {}
GmUI.__index = GmUI
local L = Locale.text

local function copy(value)
    if type(value) ~= 'table' then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = copy(item) end
    return result
end

local function rect(widget, x, y, width, height)
    local parent = widget:GetParent()
    local layout = Native.valid(parent) and parent:IsA('/Script/UMG.ScaleBox') and parent or widget
    layout.Slot:SetPosition({X = x, Y = y})
    layout.Slot:SetSize({X = width, Y = height})
    return widget
end

local function finite(value)
    return type(value) == 'number' and value == value and value > -math.huge and value < math.huge
end

local function label(entry)
    local name = Locale.is_chinese() and entry.name or (entry.nameEn or entry.name)
    return (name or entry.id) .. ' [' .. entry.id .. ']'
        .. (entry.disabled and L('（未启用）', ' (disabled)') or '')
end

local function choice(value, text)
    return {value = value, text = text}
end

function GmUI.new(run, handlers)
    return setmetatable({run = run, handlers = handlers, fields = {}, result = ''}, GmUI)
end

function GmUI:is_open()
    return self.opened == true
end

function GmUI:collect()
    for _, field in ipairs(self.fields) do field.collect() end
end

function GmUI:message(message)
    self.result = tostring(message or '')
    if self.ui then self.ui:set_status(self.result) end
end

function GmUI:text(value, x, y, width, height, size)
    return rect(self.ui:text(self.form, value, size or 22, width), x, y, width, height or 40)
end

function GmUI:button(id, text, x, y, width, action, enabled, parent)
    local button = self.ui:button(parent or self.form, id, text, enabled, action, 22)
    button:SetMinDimensions(100, 36)
    return rect(button, x, y, width, 44)
end

function GmUI:field(target, key, text, x, y, width, numeric)
    self:text(text, x, y, width, 32, 20)
    local box = self.ui:widget('EditableTextBox')
    box:SetVisibility(0)
    box:SetText(Native.text(tostring(target[key] == nil and '' or target[key])))
    box:SetIsReadOnly(false)
    local font = self.ui.button_class:GetCDO().Font
    font.Size = 22
    box.WidgetStyle.Textstyle.Font = font
    self.form:AddChild(box)
    rect(box, x, y + 34, width, 44)
    self.fields[#self.fields + 1] = {widget = box, collect = function()
        local value = Native.name(box:GetText())
        target[key] = numeric and (tonumber(value) or value) or value
    end}
    return box
end

function GmUI:combo(target, key, text, options, x, y, width)
    self:text(text, x, y, width, 32, 20)
    local box = self.ui:widget('ComboBoxString')
    box:SetVisibility(0)
    box.MaxListHeight = 360
    local font = self.ui.button_class:GetCDO().Font
    font.Size = 22
    box.Font = font
    local values, selected = {}, nil
    for _, option in ipairs(options) do
        box:AddOption(option.text)
        values[option.text] = option.value
        if option.value == target[key] then selected = option.text end
    end
    if selected then box:SetSelectedOption(selected) end
    self.form:AddChild(box)
    rect(box, x, y + 34, width, 44)
    self.fields[#self.fields + 1] = {widget = box, collect = function()
        local value = values[Native.name(box:GetSelectedOption())]
        if value ~= nil then target[key] = value end
    end}
    return box
end

function GmUI:section(title, y)
    self:text(title, 8, y, 1400, 42, 28)
    return y + 52
end

function GmUI:execute(action, payload)
    local ok, message = self.handlers.execute(action, payload, copy(self.draft))
    self:message(message or (ok and L('操作成功', 'Action completed') or L('操作失败', 'Action failed')))
    if self.opened then self.model = self.handlers.model(); self:update_status() end
end

function GmUI:save()
    self:collect()
    local ok, message = self.handlers.save(copy(self.draft))
    self:message(message or (ok and L('两页设置已保存；场景与角色操作未执行', 'Both pages saved; no scenario or character actions executed')
        or L('保存失败', 'Save failed')))
end

function GmUI:wave(title, rows, pool, maximum, y, prefix)
    y = self:section(title .. L('（总计）', ' (total)'), y)
    local options = {}
    for _, entry in ipairs(pool) do options[#options + 1] = choice(entry.id, label(entry)) end
    for index, row in ipairs(rows) do
        self:combo(row, 'id', L('敌人', 'Enemy'), options, 8, y, 880)
        self:field(row, 'count', L('数量', 'Count'), 910, y, 180, true)
        self:button(prefix .. '_remove_' .. index, L('删除', 'Remove'), 1130, y + 34, 250, function()
            self:collect()
            table.remove(rows, index)
            self:build(true)
        end, #rows > 1)
        y = y + 90
    end
    self:button(prefix .. '_add', L('添加敌人行', 'Add enemy row'), 8, y, 300, function()
        self:collect()
        local total = 0
        for _, row in ipairs(rows) do
            if not finite(row.count) or row.count % 1 ~= 0 or row.count < 1 or row.count > 8 then
                self:message(L('请先为每行填写正整数数量', 'Enter a positive integer count in every row first'))
                return
            end
            total = total + row.count
        end
        if total >= maximum then self:message(L('已达到本波敌人总数上限', 'This wave has reached its enemy limit')); return end
        rows[#rows + 1] = {id = assert(pool[1], 'Enemy catalog is empty').id, count = 1}
        self:build(true)
    end, #rows < maximum and #pool > 0)
    return y + 62
end

function GmUI:scenario(y)
    local scenario = self.draft.scenario
    y = self:section(L('楼层与起始阶段', 'Floor and starting stage'), y)
    self:field(scenario, 'floor', L('层数 1–999', 'Floor 1–999'), 8, y, 260, true)
    self:combo(scenario, 'start', L('起始阶段', 'Starting stage'), {
        choice('wave1', L('第 1 波', 'Wave 1')), choice('wave2', L('第 2 波', 'Wave 2')),
        choice('boss', L('Boss 波', 'Boss wave')), choice('shop', L('直接打开商店', 'Open shop')),
    }, 300, y, 480)
    self:button('current_floor', L('使用当前楼层', 'Use current floor'), 840, y + 34, 540, function()
        self:collect()
        self.model = self.handlers.model()
        scenario.floor = self.model.state.floor or scenario.floor
        self:build(true)
    end)
    y = y + 96
    y = self:wave(L('小怪第 1 波', 'Mob wave 1'), scenario.mobs[1].enemies, self.model.enemies.mobs, 12, y, 'wave1')
    y = self:wave(L('小怪第 2 波', 'Mob wave 2'), scenario.mobs[2].enemies, self.model.enemies.mobs, 12, y, 'wave2')
    y = self:wave(L('Boss 波', 'Boss wave'), scenario.boss.enemies, self.model.enemies.bosses, 3, y, 'boss')
    y = self:section(L('商店权重（0 = 不出现；固定服务不受影响）', 'Shop weights (0 = excluded; fixed services unchanged)'), y)
    local sections = {
        {'weapons', L('武器', 'Weapons'), {{'upgrade', L('升级', 'Upgrade')}, {'replace', L('替换', 'Replace')}, {'soul', L('铸魂', 'Soul')}}},
        {'shadow', L('影之武装', 'Phantom Edges'), {{'upgrade', L('升级', 'Upgrade')}, {'replace', L('替换', 'Replace')}, {'soul', L('铸魂', 'Soul')}}},
        {'supplies', L('补给', 'Supplies'), {{'accessory_replace', L('饰品替换', 'Accessory replace')}, {'medicine_replace', L('药品替换', 'Medicine replace')},
            {'accessory_upgrade', L('饰品升级', 'Accessory upgrade')}, {'medicine_upgrade', L('药品升级', 'Medicine upgrade')}}},
        {'assists', L('助战（允许小数）', 'Allies (decimals allowed)'), {{'mobs', L('小怪', 'Mobs')}, {'bosses', L('Boss', 'Bosses')}}},
    }
    for _, section in ipairs(sections) do
        self:text(section[2], 8, y, 1380, 32, 22)
        for index, entry in ipairs(section[3]) do
            self:field(scenario.shop.weights[section[1]], entry[1], entry[2] .. ' 0–100', 8 + (index - 1) * 350, y + 34, 320, true)
        end
        y = y + 130
    end
    self:button('apply_scenario', L('加载场景 / 替换当前波次', 'Load scenario / replace wave'), 8, y, 550, function()
        self:collect()
        self:execute('apply', copy(scenario))
    end)
    self:text(L('立即替换当前波次或重抽本层商店；不重置角色。', 'Replaces this wave or rerolls this floor shop; does not reset the player.'), 580, y, 810, 54, 20)
    return y + 74
end

function GmUI:controls(y)
    y = self:section(L('角色参数（逐项应用；不加载波次）', 'Character controls (apply individually; no wave reload)'), y)
    local controls = self.draft.controls
    local fields = {
        {'health', L('当前生命（1 至有效上限）', 'Current HP (1 to effective max)')},
        {'maxHealth', L('基础生命上限（1–1000000）', 'Base max HP (1–1000000)')},
        {'attack', L('基础攻击（1–1000000）', 'Base attack (1–1000000)')},
        {'shachi', L('当前杀气（0 至有效上限）', 'Current Sha-Chi (0 to effective max)')},
    }
    for _, entry in ipairs(fields) do
        local key = entry[1]
        self:field(controls, key, entry[2], 8, y, 840, true)
        self:button('control_' .. key, L('应用此项', 'Apply this value'), 920, y + 34, 400, function()
            self:collect()
            self:execute('controls', {[key] = controls[key]})
        end)
        y = y + 90
    end
    self:combo(controls, 'lockHealth', L('独立伤害免疫（锁血）', 'Independent damage immunity'), {
        choice(false, L('关闭', 'Off')), choice(true, L('开启', 'On')),
    }, 8, y, 500)
    self:button('control_lock', L('应用伤害免疫', 'Apply immunity'), 560, y + 34, 380, function()
        self:collect()
        self:execute('controls', {lockHealth = controls.lockHealth})
    end)
    self:button('control_million', L('攻击设为 1,000,000', 'Attack = 1,000,000'), 980, y + 34, 400, function()
        self:collect()
        controls.attack = 1000000
        self:execute('controls', {attack = 1000000})
        self:build(true)
    end)
    return y + 108
end

function GmUI:equipment(y)
    y = self:section(L('精确替换装备（不扣钱、不补充资源）', 'Exact equipment replacement (free; no resource refill)'), y)
    local request = self.draft.equipment
    local equipment = self.model.state.equipment or {}
    local catalog = equipment.catalog or {}
    local kinds = {choice('weapons', L('武器', 'Weapons')), choice('shadow', L('影之武装', 'Phantom Edges')),
        choice('accessory', L('饰品', 'Accessories')), choice('medicine', L('药品', 'Medicines'))}
    self:combo(request, 'kind', L('种类（更改后点更新目录）', 'Kind (then update catalog)'), kinds, 8, y, 400)
    self:field(self, 'search', L('搜索名称或 ID（更改后点更新目录）', 'Search name or ID (then update catalog)'), 440, y, 560, false)
    self:button('equipment_search', L('更新目录', 'Update catalog'), 1040, y + 34, 340, function()
        self:collect()
        self.model = self.handlers.model()
        self:build(true)
    end)
    y = y + 94
    local options, selected, first = {}, nil, nil
    local query = (self.search or ''):lower()
    for _, item in ipairs(catalog[request.kind] or {}) do
        if query == '' or item.id:lower():find(query, 1, true)
            or (item.name or ''):lower():find(query, 1, true) then
            options[#options + 1] = choice(item.id, label(item))
            first = first or item
            if request.item == item.id then selected = item end
        end
    end
    if not selected and first then
        selected, request.item, request.level, request.soul = first, first.id, first.minLevel, false
    end
    local slots, valid_slot = {}, false
    for _, slot in ipairs(equipment.slots or {}) do
        if slot.kind == request.kind then
            slots[#slots + 1] = choice(slot.slot, tostring(slot.slot) .. ': ' .. (slot.name ~= '' and slot.name or L('空栏', 'Empty')))
            if slot.slot == request.slot then valid_slot = true end
        end
    end
    if not valid_slot and slots[1] then request.slot = slots[1].value end
    self:combo(request, 'item', L('物品（更新目录可查看新选择的等级范围）', 'Item (update catalog to see selected level range)'), options, 8, y, 880)
    self:combo(request, 'slot', L('已解锁目标栏位', 'Unlocked target slot'), slots, 920, y, 460)
    y = y + 94
    self:field(request, 'level', L('精确原生等级', 'Exact native level'), 8, y, 400, true)
    self:combo(request, 'soul', L('铸魂（不支持的物品请选择关闭）', 'Soul (Off for unsupported items)'), {
        choice(false, L('关闭', 'Off')), choice(true, L('开启', 'On')),
    }, 440, y, 560)
    self:button('equipment_apply', L('替换装备', 'Replace equipment'), 1040, y + 34, 340, function()
        self:collect()
        -- The displayed catalog belongs to the selected kind at build time.
        -- Resolve the final item against the live model in the service as well.
        self:execute('equipment', copy(request))
    end, equipment.canReplace == true and #options > 0 and #slots > 0)
    y = y + 94
    self:text(selected and string.format(L('所选目录范围：%d–%d；支持铸魂：%s', 'Selected catalog range: %d–%d; soul supported: %s'),
        selected.minLevel, selected.maxLevel, selected.soulSupported and L('是', 'Yes') or L('否', 'No'))
        or L('没有匹配的原生装备；修改搜索并更新目录。', 'No matching native equipment; change the search and update catalog.'), 8, y, 1380, 44, 20)
    y = y + 48
    if equipment.reason then self:text(tostring(equipment.reason), 8, y, 1380, 54, 20); y = y + 60 end
    self:text(L('同物品可升降级/取消铸魂；已在其他同类槽位的物品不能复制。', 'Supports exact level changes and removing soul; cannot duplicate an item in another same-kind slot.'), 8, y, 1380, 50, 20)
    return y + 64
end

function GmUI:page_one()
    local y = self:scenario(4)
    y = self:controls(y)
    y = self:equipment(y)
    y = self:section(L('直接加钱', 'Add money'), y)
    self:field(self.draft, 'amount', L('增加数量（1–2000000000 整数）', 'Amount to add (integer 1–2000000000)'), 8, y, 880, true)
    self:button('money_apply', L('增加钱包余额', 'Add to wallet'), 960, y + 34, 420, function()
        self:collect()
        self:execute('money', self.draft.amount)
    end, self.model.state.canAddMoney == true)
    y = self:section(L('最近的 PBZRogue 日志（点击刷新状态更新）', 'Recent PBZRogue log (use Refresh state to update)'), y + 112)
    local log = self.model.log or ''
    if type(log) == 'table' then log = table.concat(log, '\n') end
    local lines, height = {}, 0
    for line in tostring(log):gmatch('[^\r\n]+') do lines[#lines + 1] = line end
    local visible = {}
    for index = math.max(1, #lines - 23), #lines do
        visible[#visible + 1] = lines[index]
        height = height + 26 * math.max(1, math.ceil(#lines[index] / 110))
    end
    if #visible == 0 then visible[1], height = L('暂无日志', 'No recent log entries'), 40 end
    self:text(table.concat(visible, '\n'), 8, y, 1380, height, 18)
    return y + height + 24
end

function GmUI:page_two()
    local y = self:section(L('未来新生成敌人的属性倍率', 'Multipliers for newly generated hostile monsters'), 4)
    self:text(L('仅作用于之后新生成的敌对怪物。当前场上怪物、玩家、友方/助战不变。',
        'Only future hostile spawns are affected. Existing monsters, the player, and friendly allies are unchanged.'), 8, y, 1380, 74, 24)
    y = y + 88
    self:text(L('有限数值范围 0.01–100；1 = 原始数值。保存设置后仅影响未来新生成的敌人。',
        'Finite range: 0.01–100; 1 = original value. Saved settings affect future hostile spawns only.'), 8, y, 1380, 64, 22)
    y = y + 78
    for _, entry in ipairs({{'health', L('生命倍率', 'Health multiplier')}, {'shachi', L('杀气倍率', 'Sha-Chi multiplier')},
        {'attack', L('攻击倍率', 'Attack multiplier')}, {'shachiDepletion', L('杀气削减效率倍率', 'Sha-Chi depletion efficiency multiplier')}}) do
        self:field(self.draft.multipliers, entry[1], entry[2], 8, y, 900, true)
        y = y + 100
    end
    self:button('multipliers_apply', L('应用并保存倍率', 'Apply and save multipliers'), 8, y, 600, function()
        self:collect()
        for _, value in pairs(self.draft.multipliers) do
            if not finite(value) or value < 0.01 or value > 100 then
                self:message(L('每项倍率必须是 0.01–100 的有限数值', 'Each multiplier must be a finite number from 0.01 to 100'))
                return
            end
        end
        self:execute('multipliers', copy(self.draft.multipliers))
    end)
    self:button('multipliers_reset', L('全部恢复 1 并应用', 'Reset all to 1 and apply'), 700, y, 680, function()
        self:collect()
        self.draft.multipliers = {health = 1, shachi = 1, attack = 1, shachiDepletion = 1}
        self:build(true)
        self:execute('multipliers', copy(self.draft.multipliers))
    end)
    y = self:section(L('刷新数量（仅后续新生成的波次）', 'Spawn counts (future waves only)'), y + 34)
    self:text(L('启用后在该区间内随机刷新。数量为正整数，无上限；非法区间回退到当前楼层默认。',
        'When enabled, each future wave rolls inside the range. Counts are positive integers with no upper bound; invalid ranges fall back to the floor default.'), 8, y, 1380, 64, 22)
    y = y + 76
    for _, entry in ipairs({
        {'mobs', L('启用小怪数量区间', 'Enable mob count range'), L('小怪最少', 'Mob min'), L('小怪最多', 'Mob max')},
        {'bosses', L('启用 Boss 数量区间', 'Enable boss count range'), L('Boss 最少', 'Boss min'), L('Boss 最多', 'Boss max')},
    }) do
        local values = self.draft.spawnCounts[entry[1]]
        self:combo(values, 'enabled', entry[2], {
            choice(false, L('关闭', 'Off')), choice(true, L('开启', 'On')),
        }, 8, y, 520)
        self:field(values, 'minimum', entry[3], 540, y, 220, true)
        self:field(values, 'maximum', entry[4], 780, y, 220, true)
        y = y + 90
    end
    self:button('spawn_counts_apply', L('应用并保存数量', 'Apply and save spawn counts'), 8, y, 600, function()
        self:collect()
        self:execute('counts', copy(self.draft.spawnCounts))
    end)
    self:button('spawn_counts_defaults', L('恢复默认区间（关闭）', 'Reset ranges (off)'), 640, y, 600, function()
        self:collect()
        self.draft.spawnCounts = copy(self.model.defaults.spawnCounts)
        self:build(true)
    end)
    return y + 70
end

function GmUI:update_status()
    if not self.opened or not Native.valid(self.current_status) then return end
    local state = self.model.state or {}
    local function value(key) return tostring(state[key] == nil and '—' or state[key]) end
    local text = string.format(L('阶段 %s | 层 %s 波 %s | 魂 %s | HP %s/%s（基础 %s） | 攻击 %s（基础 %s） | 杀气 %s/%s | 免疫 %s',
        'Phase %s | Floor %s wave %s | Money %s | HP %s/%s (base %s) | ATK %s (base %s) | Sha-Chi %s/%s | Immunity %s'),
        value('phase'), value('floor'), value('wave'), value('balance'), value('health'), value('maxHealth'), value('maxHealthBase'),
        value('attack'), value('attackBase'), value('shachi'), value('shachiMax'), state.lockHealth and L('开', 'On') or L('关', 'Off'))
    self.current_status:SetText(Native.text(text))
end

function GmUI:defaults()
    self:collect()
    local defaults, state = self.model.defaults, self.model.state
    self.draft.scenario = copy(defaults.scenario)
    self.draft.equipment = copy(defaults.equipment)
    self.draft.amount = defaults.amount
    self.draft.controls = {health = state.health, maxHealth = state.maxHealthBase,
        attack = state.attackBase, shachi = state.shachi, lockHealth = false}
    self.search = ''
    self:message(L('第 1 页已恢复草稿默认值；尚未保存或执行', 'Page 1 draft defaults restored; not saved or executed'))
    self:build(false)
end

function GmUI:build(preserve_scroll)
    local offset = preserve_scroll and self.scroll and self.scroll:GetScrollOffset() or 0
    self.fields = {}
    local ui = self.ui
    ui:begin_page(L('GM 调试菜单', 'GM Debug Menu'), '', false)
    -- An opaque, hit-testable backdrop prevents clicks reaching the preserved page.
    local background = ui:widget('Image')
    background:SetVisibility(0)
    background:SetColorAndOpacity({R = 0.025, G = 0.035, B = 0.045, A = 0.98})
    ui.canvas:AddChild(background)
    rect(background, 0, 0, 1600, 1000)
    background.Slot:SetZOrder(-1)
    rect(ui.title_text, 64, 20, 1472, 60)
    ui.subtitle_text:SetVisibility(1)
    ui.content:SetVisibility(1)
    self.current_status = rect(ui:text(ui.canvas, '', 20, 1472), 64, 80, 1472, 66)
    self:update_status()
    for page = 1, 2 do
        local title = page == 1 and L('1 · 场景与角色', '1 · Scenario & character') or L('2 · 怪物倍率', '2 · Monster multipliers')
        self:button('tab_' .. page, (self.draft.activePage == page and '[ ' .. title .. ' ]' or title), 64 + (page - 1) * 580, 152, 540, function()
            self:collect()
            self.draft.activePage = page
            self:build(false)
        end, true, ui.canvas)
    end
    self:button('refresh', L('刷新状态', 'Refresh state'), 1220, 152, 316, function()
        self:collect()
        self.model = self.handlers.model()
        self:build(true)
    end, true, ui.canvas)
    local scroll = ui:widget('ScrollBox')
    scroll:SetVisibility(0)
    scroll.ScrollWhenFocusChanges = 1
    ui.canvas:AddChild(scroll)
    rect(scroll, 64, 214, 1472, 610)
    local size = ui:widget('SizeBox')
    size:SetWidthOverride(1420)
    scroll:AddChild(size)
    self.form = ui:widget('CanvasPanel')
    size:SetContent(self.form)
    local height = self.draft.activePage == 2 and self:page_two() or self:page_one()
    size:SetHeightOverride(height)
    self.scroll = scroll
    scroll:SetScrollOffset(offset)
    self:button('save_draft', L('保存两页草稿', 'Save both page drafts'), 64, 844, 440, function() self:save() end, true, ui.canvas)
    self:button('defaults', L('第 1 页草稿默认值', 'Page 1 draft defaults'), 540, 844, 480, function() self:defaults() end,
        self.draft.activePage == 1, ui.canvas)
    self:button('close', L('关闭 / F6（不执行）', 'Close / F6 (no execution)'), 1060, 844, 476, function() self:close() end, true, ui.canvas)
    rect(ui:text(ui.canvas, L('切页保留输入；关闭丢弃未保存修改；输入框聚焦时返回键不执行动作。独立配置：',
        'Tabs retain input; closing discards unsaved edits; Back is ignored in inputs. Independent settings: ')
        .. tostring(self.model.path or ''), 16, 1472), 64, 896, 1472, 40)
    ui.cancel = function() self:close() end
    ui.status_text = self.result
    ui:finish_page('tab_' .. self.draft.activePage)
    rect(ui.status, 64, 940, 1472, 52)
end

function GmUI:open()
    if self.opened then return true end
    self.model = self.handlers.model()
    self.draft = copy(self.model.draft)
    self.draft.activePage = self.draft.activePage == 2 and 2 or 1
    local state = self.model.state
    local defaults = {health = state.health, maxHealth = state.maxHealthBase, attack = state.attackBase,
        shachi = state.shachi, lockHealth = state.lockHealth == true}
    for key, value in pairs(defaults) do
        if self.draft.controls[key] == nil then self.draft.controls[key] = value end
    end
    self.search, self.result = '', ''
    self.ui = ShopUI.new(self.run.controller, self.run.player)
    self.ui.layer = 'Ui.Layer.Modal'
    self.ui.on_error = function(message) self:message(message) end
    self.ui.spatial_navigation = true
    self.ui.input_filter = function(event)
        if event ~= 'Back' and event ~= 'Confirm' then return true end
        for _, field in ipairs(self.fields) do
            local widget = field.widget
            if Native.valid(widget) and (widget:HasUserFocus(self.run.controller)
                or widget:HasUserFocusedDescendants(self.run.controller)) then return false end
        end
        return true
    end
    self.ui:claim_overlay()
    self.opened = true
    local ok, message = xpcall(function() self:build(false) end, debug.traceback)
    if not ok then self:close(); return false, message end
    return true
end

function GmUI:tick()
    if not self.opened then return end
    self.ui:focus_pending()
    if not self.opened then return end
    local now = os.time()
    if self.updated ~= now then
        self.updated = now
        self.model = self.handlers.model()
        self:update_status()
    end
end

function GmUI:close(world_ended)
    if not self.opened then return end
    self.opened = false
    local ui = self.ui
    self.ui, self.fields, self.scroll, self.form, self.current_status = nil, {}, nil, nil, nil
    self.draft, self.model = nil, nil
    ui:destroy(world_ended)
    if self.handlers.closed then self.handlers.closed() end
end

function GmUI:destroy(world_ended)
    self:close(world_ended)
end

return GmUI
