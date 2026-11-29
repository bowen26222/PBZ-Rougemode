local Native = require('Native')
local Locale = require('Locale')
local Progression = {}
Progression.__index = Progression

Progression.HEART_ID = 'I_060002'
local L = Locale.text
local widget_path = '/Game/PBZContent/UI/AbilityWidget/W_AbilityWidget.W_AbilityWidget_C'
local hold_widget_path = '/Game/PBZContent/UI/UINew/HUD/W_LongPressButton.W_LongPressButton_C'
local node_path = '/Script/ProjectPBZ.AbilityNodeHelpObj'
local node_data_path = '/Script/ProjectPBZ.PBZAbilityNodesManager:GetAbilityTableNodeData'
local disabled_nodes = {HeiShi8 = true, ShaChiHuPo8 = true, MemoryFlower8 = true}
local scope, hooks_installed, neutral_type, locked_state
local rongshu_types = {}

local function live_scope()
    if scope and Native.valid(scope.page) and scope.page:IsActivated()
        and Native.valid(scope.owner.component)
        and Native.same(scope.page:GetOwningPlayerPawn(), scope.owner.player) then
        return scope
    end
end

local function scoped_node(context)
    local current = live_scope()
    if not current then return end
    local node = context:get()
    if not Native.valid(node) then return end
    local entry = current.owner.skills_by_address[node:GetAddress()]
    if entry and Native.same(entry.node, node) then return current, entry end
end

local function style_node(current, widget, entry)
    -- NodeType also picks the Banyan branch background in createAbilityNodes.
    -- Recover that flag from the untouched type before the first visible frame.
    local rongshu = current.rongshu[entry.id] == true
    local changed = widget.IsRongShuNode ~= rongshu
    if changed then widget.IsRongShuNode = rongshu end
    if entry.disabled and widget['Node State'] ~= locked_state then
        widget['Node State'] = locked_state
        changed = true
    end
    if changed then widget:InitImage() end
end

local function install_training_hooks()
    if hooks_installed then return end
    Native.load_class(hold_widget_path)
    local node_type = Native.load_object('/Script/ProjectPBZ.EAbilityNodeType')
    node_type:ForEachName(function(name, value)
        name = Native.name(name)
        if name:match('::TopRongShuZhixin$') or name:match('::BottomRongShuZhixin$') then
            rongshu_types[value] = true
        elseif name:match('::None$') or name:match('_MAX$') then
            neutral_type = neutral_type or value
        end
    end)
    local state_enum = Native.load_object(
        '/Game/PBZContent/UI/AbilityWidget/E_Widget_AbilityNodeState.E_Widget_AbilityNodeState')
    local names = Native.cdo('/Script/Engine.Default__KismetNodeHelperLibrary')
    state_enum:ForEachName(function(_, value)
        local name = Native.name(names:GetEnumeratorUserFriendlyName(state_enum, value))
        if name:lower():gsub('[^%w]', '') == 'notactivated' then locked_state = value; return true end
    end)
    assert(neutral_type and locked_state and next(rongshu_types),
        L('原生修行节点枚举不受支持', 'Native Training node enums are unsupported'))

    -- This reflected Blueprint call runs after activation starts, before the
    -- widget reads any rows. A CommonUI push may activate before it returns.
    RegisterHook(widget_path .. ':CreateButtonGroup', function(context)
        if not scope then return end
        local page = context:get()
        if not Native.valid(page) or not Native.same(page:GetClass(), scope.class)
            or not Native.same(page:GetOwningPlayerPawn(), scope.owner.player) then return end
        if scope.page and not Native.same(scope.page, page) then return end
        if not scope.page and not scope.pushing then return end
        scope.page, scope.building = page, true
        scope.entries_by_widget, scope.disabled_icons = nil, nil
    end)

    local function native_pre() end
    RegisterHook(node_data_path, native_pre, function(_, result, id_param)
        local current = live_scope()
        if not current then return end
        local id = Native.name(id_param:get())
        local entry = current.owner.skills_by_id[id]
        if not entry then return end
        -- The native post hook exposes the live by-value return buffer, unlike
        -- an ordinary Lua call, which converts the returned struct to a table.
        local row = result:get()
        assert(row.MaxLevel > 0, 'Native Training returned no data for ' .. id)
        local rongshu = rongshu_types[row.NodeType] == true
        row.ConsumeDust = entry.price
        if entry.disabled then
            -- IsMaxLevel supplies the native no-purchase gate. Keep the
            -- untrained artwork even though the predicate is true.
            row.AbilityNodeIcon_Activated = row.AbilityNodeIcon_NotActivate
        else
            -- Unhandled presentation type: no previous node, ownership item
            -- threshold, or Banyan prerequisites. Keep the explicit parents
            -- and the band's manager list for real edge construction.
            row.NodeType = neutral_type
        end
        local materials, remove = row.NeedMaterials, nil
        materials:ForEach(function(key)
            local material = key:get()
            if Native.name(material) ~= Progression.HEART_ID then
                remove = remove or {}
                remove[#remove + 1] = material
            end
        end)
        if remove then
            for _, material in ipairs(remove) do materials:Remove(material) end
        end
        current.rongshu[id] = rongshu
    end)
    RegisterHook(node_path .. ':GetConsumeDust', native_pre, function(context)
        local current, entry = scoped_node(context)
        if not current then return end
        current.prices_seen[entry.id] = true
        return entry.price
    end)
    RegisterHook(node_path .. ':IsMaxLevel', native_pre, function(context)
        local current, entry = scoped_node(context)
        if current and entry.disabled then
            current.disabled_seen[entry.id] = true
            return true
        end
    end)
    RegisterHook('/Script/ProjectPBZ.PBZBlueprintFunctionLibrary:GetGameCycle', native_pre,
        function(_, result, widget_param)
            local current = live_scope()
            if current and Native.same(widget_param:get(), current.page) then
                -- Skip the widget's first-cycle tutorial without changing the
                -- cycle or writing a completed tutorial tag into the save.
                current.tutorial_seen = true
                if result:get() == 0 then return 1 end
            end
        end)

    -- Puerts can invoke its Blueprint mixin directly. Watch the actual
    -- reflected paint endpoint, only for the three owned disabled icons.
    RegisterHook('/Script/UMG.Widget:SetRenderOpacity', native_pre, function(context)
        local current = scope
        if not current or not current.disabled_icons then return end
        local icon = context:get()
        local id = current.disabled_icons[icon:GetAddress()]
        local widget = id and current.widgets[id]
        if Native.valid(widget) and Native.same(widget.IconImage, icon) and live_scope() then
            -- style_node changes Node State before reapplying native styling,
            -- so the nested opacity call sees the requested state already.
            style_node(current, widget, current.owner.skills_by_id[id])
        end
    end)
    RegisterHook(hold_widget_path .. ':Init', function(context)
        local current = live_scope()
        if not current or not current.entries_by_widget then return end
        local widget, page = context:get(), current.page
        if not Native.same(page.W_LongPressButton, widget) then return end
        local selected = page['Button Group']:GetSelectedButtonBase()
        if not Native.valid(selected) then return end
        local entry = current.entries_by_widget[selected:GetAddress()]
        if not entry or not entry.disabled then return end
        page.W_Upgrade_NeedItemPanel:SetVisibility(1) -- Collapsed
        page.NotActivateEntryBox:Reset(false)
        page.BottomSwitcher:SetActiveWidgetIndex(3)
        widget.PBZCommonLocRichText_0:SetPBZFormatText(current.disabled_text)
        widget:InitTextColor(page.AbilityUIConfig.HoldButtonAbilityMaterialInsufficientColor)
    end)
    hooks_installed = true
end

local function inventory_count(backpack, id)
    local count = 0
    backpack.Inventories:ForEach(function(key, value)
        if Native.name(key:get()) == id then count = value:get().CurrentAmount end
    end)
    return count
end

function Progression.new(backpack, player, config)
    assert(Native.valid(backpack) and Native.valid(player),
        L('修行系统需要有效原生背包和玩家', 'Training requires a valid native inventory and player'))
    local self = setmetatable({backpack = backpack, player = player,
        heart_prices = config.economy.heartPrices, heart_purchases = 0}, Progression)
    self.gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
    self.library = Native.cdo('/Script/ProjectPBZ.Default__PBZBlueprintFunctionLibrary')
    self.component = self.library:GetPBZAbilityNodesComponent(player)
    assert(Native.valid(self.component), Locale.text('原生角色能力节点组件不可用', 'Native character ability-node component is unavailable'))
    self.asc = Native.cdo('/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary')
        :GetAbilitySystemComponent(player)
    assert(Native.valid(self.asc), Locale.text('原生能力系统组件不可用', 'Native ability-system component is unavailable'))
    self.ui_library = Native.cdo('/Script/CommonGame.Default__CommonUIExtensions')
    self.skills_by_id, self.skills_by_address = {}, {}
    local remaining = {}
    for id, price in pairs(config.economy.skills) do remaining[id] = price end
    self.component.AbilityNodeMap:ForEach(function(key, value)
        local id = Native.name(key:get())
        local price = remaining[id]
        if price ~= nil then
            local node = value:get()
            assert(Native.valid(node), L('人物升级价格对应节点无效: ', 'Invalid character-upgrade node for configured price: ') .. id)
            local entry = {id = id, node = node, price = price, disabled = disabled_nodes[id] == true}
            self.skills_by_id[id], self.skills_by_address[node:GetAddress()] = entry, entry
            remaining[id] = nil
        end
    end)
    assert(next(remaining) == nil, L('人物升级价格包含未知原生节点', 'Character-upgrade prices contain unknown native nodes'))
    return self
end

function Progression:_deactivate_all()
    self.component:DeactivateAllNodes(self.asc)
    self.component.AbilityNodeMap:ForEach(function(key, value)
        local node = value:get()
        if Native.valid(node) then
            assert(node.Level == 0, L('原生修行节点未重置: ', 'Native Training node did not reset: ') .. Native.name(key:get()))
        end
    end)
end

-- Deleting the save slot does not clear a pawn reused for an in-process restart.
function Progression:reset()
    assert(not self.on_close, L('必须先关闭修行界面才能重置人物升级', 'Close Training before resetting character upgrades'))
    self:_deactivate_all()
    self.heart_purchases = 0
end

function Progression:_verify_skill_policy()
    local current = live_scope()
    local detail
    if not current or current.owner ~= self or not current.building
        or not Native.same(current.page, self.page) or not current.tutorial_seen then
        detail = 'page lifecycle'
    else
        -- All native bands have finished populating NodeMap at this point;
        -- its level badges are async, but the node widgets are not.
        local native_widgets, entries_by_widget, disabled_icons = {}, {}, {}
        local graph_count, unpriced = 0, nil
        current.page.NodeMap:ForEach(function(key, value)
            local id, widget = Native.name(key:get()), value:get()
            local entry = self.skills_by_id[id]
            graph_count = graph_count + 1
            if not entry then
                if not unpriced or id < unpriced then unpriced = id end
            elseif Native.valid(widget) then
                native_widgets[id] = widget
                entries_by_widget[widget:GetAddress()] = entry
                if entry.disabled and Native.valid(widget.IconImage) then
                    disabled_icons[widget.IconImage:GetAddress()] = id
                end
            end
        end)
        local rows, widgets, prices, disabled = {0, 0}, {0, 0}, {0, 0}, {0, 0}
        local function observe(check, id, seen)
            check[2] = check[2] + 1
            if seen then
                check[1] = check[1] + 1
            elseif not check[3] or id < check[3] then
                check[3] = id
            end
        end
        for id, entry in pairs(self.skills_by_id) do
            observe(rows, id, current.rongshu[id] ~= nil)
            observe(widgets, id, Native.valid(native_widgets[id]))
            if entry.disabled then
                observe(disabled, id, current.disabled_seen[id])
            else
                observe(prices, id, current.prices_seen[id])
            end
        end
        if unpriced then
            detail = 'unpriced widget=' .. unpriced
        elseif rows[3] or widgets[3] or prices[3] or disabled[3] then
            local function describe(name, check)
                return ('%s=%d/%d%s'):format(name, check[1], check[2],
                    check[3] and (' (missing ' .. check[3] .. ')') or '')
            end
            detail = table.concat({describe('rows', rows), describe('widgets', widgets),
                describe('prices', prices), describe('disabled', disabled), 'native graph=' .. graph_count}, ', ')
        else
            current.widgets, current.entries_by_widget = native_widgets, entries_by_widget
            current.disabled_icons = disabled_icons
            for id, widget in pairs(native_widgets) do style_node(current, widget, self.skills_by_id[id]) end
        end
    end
    if detail then
        self:destroy()
        error(L('原生修行规则未生效: ', 'Native Training rules did not take effect: ') .. detail, 0)
    end
    current.building = false
end

function Progression:open(on_close)
    assert(not self.on_close and type(on_close) == 'function',
        L('修行需要独立的关闭回调，且不能重复打开', 'Training requires a close callback and cannot open twice'))
    assert(not scope, L('已有修行界面正在处理升级', 'Another Training page already owns skill rules'))
    local class = Native.load_class(widget_path)
    local controller = Native.controller(self.player)
    local local_player = self.ui_library:GetLocalPlayerFromController(controller)
    assert(Native.valid(local_player), L('原生修行界面缺少本地玩家', 'Native Training UI has no local player'))
    assert(Native.same(self.player:GetController(), controller),
        L('原生修行界面不属于当前玩家', 'Native Training UI does not belong to the current player'))
    install_training_hooks()
    local current = {owner = self, class = class, pushing = true, rongshu = {},
        prices_seen = {}, disabled_seen = {},
        disabled_text = Native.text(L('本模式禁用属性修行，请在铃铛商店购买原生升级道具',
            'Stat cultivation is disabled in this mode. Buy stat upgrade items at the bell shop.'))}
    scope = current
    local ok, page = pcall(function()
        self.previous_heart_visibility = self.component.bForceUnLockRongShuZhiXin
        self.component.bForceUnLockRongShuZhiXin = true
        return self.ui_library:PushContentToLayer_ForPlayer(local_player,
            {TagName = FName('UI.Layer.Menu')}, class)
    end)
    current.pushing = false
    if not ok or not Native.valid(page) then
        self:destroy()
        error(ok and L('原生修行界面未能进入菜单层', 'Native Training UI could not enter the menu layer') or page)
    end
    if current.page and not Native.same(current.page, page) then
        self.page = page
        self:destroy()
        error(L('原生修行界面归属不匹配', 'Native Training page ownership mismatch'), 0)
    end
    current.page, self.page, self.on_close = page, page, on_close
    self.open_started = self.gameplay:GetRealTimeSeconds(self.player)
    self.seen_active = page:IsActivated()
    if self.seen_active then self:_verify_skill_policy() end
end

function Progression:_restore_visibility()
    if self.previous_heart_visibility ~= nil and Native.valid(self.component) then
        self.component.bForceUnLockRongShuZhiXin = self.previous_heart_visibility
    end
    self.previous_heart_visibility = nil
end

function Progression:tick()
    if not self.on_close then return end
    if Native.valid(self.page) and self.page:IsActivated() then
        if not self.seen_active or (scope and scope.owner == self and scope.building) then
            self:_verify_skill_policy()
            self.seen_active = true
        end
        return
    end
    -- A CommonUI layer transition can defer activation. Use unpaused real
    -- time and only treat deactivation as back after the page was active.
    if not self.seen_active then
        if Native.valid(self.page) and self.gameplay:GetRealTimeSeconds(self.player) - self.open_started < 10 then return end
        self:destroy()
        error(L('原生修行界面未能在 10 秒内激活', 'Native Training UI did not activate within 10 seconds'))
    end
    local callback = self.on_close
    if scope and scope.owner == self then scope = nil end
    self.on_close, self.page, self.seen_active, self.open_started = nil, nil, nil, nil
    self:_restore_visibility()
    callback()
end

function Progression:destroy(world_ended)
    local page = self.page
    if scope and scope.owner == self then
        page = page or scope.page
        scope = nil
    end
    self.on_close, self.page, self.seen_active, self.open_started = nil, nil, nil, nil
    if not world_ended then
        self:_restore_visibility()
        if Native.valid(page) then self.ui_library:PopContentFromLayer(page) end
    else
        self.previous_heart_visibility = nil
    end
end

function Progression:heart_count()
    return inventory_count(self.backpack, self.HEART_ID)
end

function Progression:heart_price()
    return self.heart_prices[self.heart_purchases + 1]
end

function Progression:buy_heart()
    assert(self:heart_price() ~= nil, Locale.text('榕树之心已购满（8/8）', "The Banyan's Heart purchase limit reached (8/8)"))
    local before = self:heart_count()
    -- Price and payment belong to Run; count successful grants, not inventory.
    -- Spending or refunding native materials must not reopen a purchase tier.
    self.backpack:AddPropsToBackPack(1, FName(self.HEART_ID), false)
    local after = self:heart_count()
    assert(after == before + 1, Locale.text('原生背包未增加榕树之心（可能已到物品上限）', "The Banyan's Heart was not added to the native inventory (item limit may have been reached)"))
    self.heart_purchases = self.heart_purchases + 1
    return after
end

function Progression:award_floor(amount)
    assert(type(amount) == 'number' and amount >= 0 and amount % 1 == 0 and amount <= 2147483647,
        Locale.text('楼层奖励必须是原生 int32 范围内的非负整数', 'Floor reward must be a nonnegative integer within the native int32 range'))
    -- Run is the sole once-per-completed-floor caller. Native dust notification
    -- and persistence remain native; this does not touch health/ammo/medicine.
    self.backpack:AddDustNum(amount)
    return self.library:GetCurrentDust(self.player)
end

function Progression:snapshot()
    assert(not self.on_close, L('必须先关闭修行界面才能保存真实货币', 'Close Training before saving native currency'))
    local nodes = {}
    self.component.AbilityNodeMap:ForEach(function(key, value)
        local node = value:get()
        if Native.valid(node) and node.bActive then
            nodes[Native.name(key:get())] = {level = node.Level}
        end
    end)
    return {nodes = nodes, heart = self:heart_count(), heart_purchases = self.heart_purchases,
        dust = self.library:GetCurrentDust(self.player),
        load_key = Native.name(self.component.LoadObjectJsonKey)}
end

function Progression:restore(snapshot)
    assert(type(snapshot) == 'table' and type(snapshot.nodes) == 'table', Locale.text('修行续局状态无效', 'Invalid saved Training state'))
    assert(type(snapshot.heart_purchases) == 'number' and snapshot.heart_purchases % 1 == 0
        and snapshot.heart_purchases >= 0 and snapshot.heart_purchases <= #self.heart_prices,
        Locale.text('榕树之心购买记录无效', "Invalid purchase history for The Banyan's Heart"))
    -- Native SaveGame/LoadJson restores the effects and their levels. Replaying
    -- purchases would double-charge, grant duplicate effects, or refill stats.
    local current = self:snapshot()
    assert(current.load_key == snapshot.load_key, Locale.text('原生修行存档键不匹配', 'Native Training save key does not match'))
    assert(current.heart == snapshot.heart and current.dust == snapshot.dust, Locale.text('原生修行材料或货币未正确载入', 'Native Training materials or currency were not restored correctly'))
    for id, node in pairs(snapshot.nodes) do
        assert(current.nodes[id] and current.nodes[id].level == node.level, Locale.text('原生修行节点未正确载入: ', 'Native Training node was not restored correctly: ') .. id)
    end
    for id in pairs(current.nodes) do
        assert(snapshot.nodes[id], Locale.text('原生修行出现续局以外节点: ', 'Native Training contains a node absent from the saved run: ') .. id)
    end
    self.heart_purchases = snapshot.heart_purchases
    return true
end

return Progression
