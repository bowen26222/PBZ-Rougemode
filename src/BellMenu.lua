local Native = require('Native')
local NativeInput = require('NativeInput')
local Locale = require('Locale')

local BellMenu = {}
local Binding = {}
Binding.__index = Binding
local mounted = {}

local page_class = '/Game/PBZContent/UI/InGame/Bell/W_BellMenu.W_BellMenu_C'
BellMenu.page_class = page_class
local router_class = '/Script/ProjectPBZ.PBZUIActionRouterBase'
local visible, collapsed, hidden, self_hit_test_invisible = 0, 1, 2, 4
local escape, explicit = 0, 3 -- EUINavigationRule
local directions = {'Left', 'Right', 'Up', 'Down', 'Next', 'Previous'}

-- Reuse the shipped slots, in screen order. Entries without an action are
-- still disconnected from their story handlers while this instance is mounted.
local slots = {
    {'TeleportBtn_BrokenBell'},
    {'TeleportBtn', 'Shop', '商店', 'Shop'},
    {'ItemUpgradeButton'},
    {'ShopButton', 'Skills', '人物升级', 'Character Upgrades'},
    {'AbilityCultivation', 'Next', '下一波', 'Next Wave'},
    {'ManualSave', 'Restart', '重开本局', 'Restart Run'},
    {'JhsyButton'},
    {'CloseBtn', 'Closed', '返回', 'Back'},
}

local function restore_with(self, restore)
    self.restore[#self.restore + 1] = restore
end

local function visibility(self, widget, value)
    local original = widget:GetVisibility()
    restore_with(self, function()
        if Native.valid(widget) then widget:SetVisibility(original) end
    end)
    widget:SetVisibility(value)
end

local function mute_stock_click(self, button)
    local delegate = button.OnButtonBaseClicked
    local original = delegate:GetBindings()
    if not original or #original == 0 then return end
    restore_with(self, function()
        if not Native.valid(button) then return end
        local clicks = button.OnButtonBaseClicked
        local current = clicks:GetBindings() or {}
        for _, saved in ipairs(original) do
            if Native.valid(saved.Object) then
                local name = Native.name(saved.FunctionName)
                local present = false
                for _, bound in ipairs(current) do
                    if Native.same(saved.Object, bound.Object) and name == Native.name(bound.FunctionName) then
                        present = true
                        break
                    end
                end
                if not present then clicks:Add(saved.Object, saved.FunctionName) end
            end
        end
    end)
    delegate:Clear()
end

local function set_navigation(self, button, previous, following)
    local original = button.Navigation
    if Native.valid(original) then
        -- Keep the original navigation object intact, including any native
        -- custom delegate. A public base-rule setter rebuilds Slate metadata
        -- from the whole restored object without marshaling a delegate.
        local refresh, rule
        for index = #directions, 1, -1 do
            local candidate = original[directions[index]].Rule
            if candidate < explicit then
                refresh, rule = index - 1, candidate
                break
            end
        end
        assert(refresh, 'Native bell button has no base navigation rule to refresh')
        Native.retain(original)
        restore_with(self, function() Native.release(original) end)
        local navigation = Native.construct('/Script/UMG.WidgetNavigation', button)
        restore_with(self, function()
            if not Native.valid(button) then return end
            button.Navigation = original
            button:SetNavigationRuleBase(refresh, rule)
        end)
        button.Navigation = navigation
    else
        restore_with(self, function()
            if not Native.valid(button) then return end
            for direction = 0, 3 do button:SetNavigationRuleBase(direction, escape) end
        end)
    end
    button:SetNavigationRuleExplicit(0, previous)
    button:SetNavigationRuleExplicit(1, following)
    button:SetNavigationRuleExplicit(2, previous)
    button:SetNavigationRuleExplicit(3, following)
end

local function owns_page(page, bell, controller)
    return Native.valid(page) and Native.valid(controller)
        and Native.same(page.OwnerBell:Get(), bell)
        and Native.same(page:GetOwningPlayer(), controller)
end

local function accepts_input(self)
    return not self.destroyed and owns_page(self.page, self.bell, self.controller)
        and self.page:IsActivated() and Native.valid(self.router)
        and Native.same(self.router:GetActiveWidget(), self.page)
end

function Binding:destroy()
    if self.destroyed then return end
    self.destroyed = true
    mounted[self.address] = nil
    local errors = {}
    local function cleanup(action, arg)
        local ok, message = pcall(action, arg)
        if not ok then errors[#errors + 1] = tostring(message) end
    end
    if self.action_timer then cleanup(CancelDelayedAction, self.action_timer) end
    if self.focus_timer then cleanup(CancelDelayedAction, self.focus_timer) end
    if self.unwatch then cleanup(self.unwatch) end
    if Native.valid(self.group) then
        cleanup(function() self.group:RemoveAll() end)
        cleanup(Native.release, self.group)
    end
    for index = #self.restore, 1, -1 do cleanup(self.restore[index]) end
    self.page, self.bell, self.controller, self.router, self.on_action = nil, nil, nil, nil, nil
    self.group, self.unwatch, self.restore, self.action_timer, self.focus_timer = nil, nil, nil, nil, nil
    if #errors > 0 then error(table.concat(errors, '\n'), 0) end
end

local function apply(self)
    local page = self.page
    local chinese = Locale.is_chinese()
    local title = page.CurrentBellNameText
    local old_title = title:GetText()
    restore_with(self, function()
        if Native.valid(title) then title:SetText(old_title) end
    end)
    title:SetText(Native.text(chinese and '无间试炼' or 'Endless Trials'))
    visibility(self, page.Text, hidden)
    -- The old page suppressed both story illustrations. Keep their layout
    -- slots intact and restore the pooled widget's original brush opacity.
    for _, art in ipairs({page.Image_102, page.Image_50}) do
        local opacity = art:GetRenderOpacity()
        restore_with(self, function()
            if Native.valid(art) then art:SetRenderOpacity(opacity) end
        end)
        art:SetRenderOpacity(0)
    end

    -- This border reasserts its visibility on story-tag changes. Preserve
    -- both outcomes and leave the story tag itself untouched.
    local border = page.ShopButton:GetParent()
    assert(Native.valid(border) and border:IsA('/Script/ProjectPBZ.PBZVisibilityBorder'),
        'Native bell shop visibility border is unavailable')
    local visible_type, hidden_type, original = border.VisibleType, border.HiddenType, border:GetVisibility()
    restore_with(self, function()
        if not Native.valid(border) then return end
        border.VisibleType, border.HiddenType = visible_type, hidden_type
        border:SetVisibility(original)
    end)
    border.VisibleType, border.HiddenType = self_hit_test_invisible, self_hit_test_invisible
    border:SetVisibility(self_hit_test_invisible)

    -- This group is not in the page's stock group tree; retain a real GC
    -- reference for the lifetime of the click route, not just a Lua wrapper.
    self.group = Native.retain(Native.construct('/Script/ProjectPBZ.PBZButtonGroup', self.controller))
    self.group:SetSelectionRequired(false)
    local buttons, actions = {}, {}
    for _, slot in ipairs(slots) do
        local name, action, zh, en = table.unpack(slot)
        local button = page[name]
        assert(Native.valid(button), 'Native bell slot is unavailable: ' .. name)
        mute_stock_click(self, button)
        local interaction = button:IsInteractionEnabled()
        restore_with(self, function()
            if Native.valid(button) then button:SetIsInteractionEnabled(interaction) end
        end)
        visibility(self, button, action and visible or collapsed)
        button:SetIsInteractionEnabled(action ~= nil)
        if Native.valid(button.RedPointBox) then visibility(self, button.RedPointBox, collapsed) end
        if action then
            local old_text = button.ButtonText
            restore_with(self, function()
                if Native.valid(button) then button:SetButtonText(old_text) end
            end)
            button:SetButtonText(Native.text(chinese and zh or en))
            button:DoSelectedAppearance(button:GetSelected())
            self.group:AddWidget(button)
            buttons[#buttons + 1] = button
            actions[button:GetAddress()] = action
        end
    end
    for index, button in ipairs(buttons) do
        set_navigation(self, button, buttons[(index - 2) % #buttons + 1], buttons[index % #buttons + 1])
    end
    self.unwatch = NativeInput.watch(self.group, function(button)
        if self.action_timer or not Native.valid(button) or not accepts_input(self) then return end
        local action = actions[button:GetAddress()]
        if not action then return end
        -- The owner may close the page and restore these delegates. Do not
        -- let that happen inside the multicast invocation currently in flight.
        self.action_timer = ExecuteInGameThreadWithDelay(0, function()
            self.action_timer = nil
            if not accepts_input(self) then return end
            local receive = self.on_action
            if action == 'Closed' then self.page:ClickCloseButton() end
            receive(action)
        end)
    end)
    self.focus_timer = ExecuteInGameThreadWithDelay(60, function()
        self.focus_timer = nil
        if accepts_input(self) and not self.action_timer then buttons[1]:SetUserFocus(self.controller) end
    end)
end

-- Mount synchronously after native activation and owner initialization, before
-- the presentation gate is released. Keep the native open/close animation and
-- hardware back path; only replace the menu's content and click routes.
function BellMenu.mount(page, bell, controller, on_action)
    assert(Native.valid(page) and page:IsA(page_class) and page:IsActivated()
        and owns_page(page, bell, controller), 'Expected the active native page for the owned run bell')
    assert(type(on_action) == 'function', 'Native bell requires an action receiver')
    local address = page:GetAddress()
    assert(not mounted[address], 'Native bell page already has an action binding')
    local self = setmetatable({page = page, bell = bell, controller = controller,
        router = Native.subsystem(page, router_class), on_action = on_action,
        address = address, restore = {}}, Binding)
    mounted[address] = self
    local ok, message = xpcall(apply, debug.traceback, self)
    if not ok then
        local clean, failure = pcall(self.destroy, self)
        if not clean then message = message .. '\nBell menu restore failed: ' .. tostring(failure) end
        error(message, 0)
    end
    return self
end

return BellMenu
