local Native = require('Native')
local NativeInput = require('NativeInput')
local ShopPage = require('ShopPage')
local UIArt = require('UIArt')
local HudUI = require('HudUI')
local Locale = require('Locale')
local ShopUI = {}
ShopUI.__index = ShopUI
local active_ui
local overlay_ui
local function routed_ui()
    return overlay_ui or active_ui
end
local button_class_path = '/Game/PBZContent/UI/UINew/Common/W_MenuButton_V2_SelectedVersion.W_MenuButton_V2_SelectedVersion_C'
local action_bar_class = '/Game/PBZContent/UI/Foundation/Widgets/BottomBar/WB_PBZTriggerBoundAction.WB_PBZTriggerBoundAction_C'
local soul_icon = '/Game/PBZContent/UI/Texture/PauseMenu/T_Dust_V2.T_Dust_V2'
local calligraphy_path = '/Game/PBZContent/UI/Fonts/ZH_ZiKuTangKuangShanKaiShuJF_Font.ZH_ZiKuTangKuangShanKaiShuJF_Font'
local english_title_path = '/Game/PBZContent/UI/Fonts/EN_AlverataCYR_Medium_Title_Font.EN_AlverataCYR_Medium_Title_Font'
local english_body_path = '/Game/PBZContent/UI/Fonts/EN_FTThymesEXT_Regular_Body_Font.EN_FTThymesEXT_Regular_Body_Font'
local english_button_path = '/Game/PBZContent/UI/Fonts/EN_Chaco-Medium_Font.EN_Chaco-Medium_Font'
local wallet_users, wallet_decorations = 0, {}

local function owns_input(ui)
    return routed_ui() == ui and Native.valid(ui.page) and ui.page:IsActivated()
        and Native.same(ui.router:GetActiveWidget(), ui.page)
end

local function queue_action(ui, event, action)
    if not action or not ui.input_active or ui.busy or ui.pending_action or not owns_input(ui)
        or (ui.input_filter and not ui.input_filter(event)) then return end
    ui.input_active = false
    ui.pending_action = {generation = ui.generation, action = action}
end

local function queue_click(ui, widget)
    if not Native.valid(widget) or not widget:IsInteractionEnabled() then return end
    local address = widget:GetAddress()
    if address == ui.back_address then queue_action(ui, 'Back', ui.cancel)
    else queue_action(ui, 'Click', ui.actions[address]) end
end

-- The stock Return_Game action owns Escape/gamepad back and the visible hint.
-- This undisplayed keyboard alias does not consume Slate's Backspace; a
-- focused editor keeps its own deletion behavior via the page's input filter.
RegisterKeyBind(Key.BACKSPACE, function()
    local ui = routed_ui()
    if not ui or not ui.input_active or not ui.cancel then return end
    local generation = ui.generation
    ExecuteInGameThreadWithDelay(0, function()
        if generation == ui.generation then queue_action(ui, 'Back', ui.cancel) end
    end)
end)

local function enable_back(ui, enabled)
    if not ui.back_button or enabled == ui.back_enabled then return end
    ShopPage.enable_back(ui.back_button, enabled)
    ui.back_enabled = enabled
end

local function detach_input(ui, world_ended)
    if ui.unwatch then ui.unwatch() end
    if not world_ended then enable_back(ui, false) end
    ui.unwatch, ui.back_button, ui.back_address, ui.back_enabled = nil, nil, nil, nil
end

local function padding(value)
    return {Left = value, Top = value, Right = value, Bottom = value}
end

local function rect(widget, x, y, width, height)
    -- English canvas children live in DownOnly ScaleBoxes, so their native
    -- text and buttons can keep their desired size without overflowing cards.
    local parent = widget:GetParent()
    local layout = Native.valid(parent) and parent:IsA('/Script/UMG.ScaleBox') and parent or widget
    local slot = layout.Slot
    slot:SetPosition({X = x, Y = y})
    slot:SetSize({X = width, Y = height})
    return widget
end

local function align_button_label(button, alignment)
    local text = button.ButtonTextBlock
    local layers = text:GetParent():GetParent()
    local group = layers:GetParent()
    assert(group:IsA('/Script/UMG.HorizontalBox'), 'Native menu text layout changed')
    layers.Slot:SetPadding(padding(0))
    group.Slot:SetHorizontalAlignment(alignment)
    group.Slot:SetPadding(padding(0))
    text:SetJustification(alignment == 2 and 1 or 0)
end

local function money(value)
    local amount = tostring(value or 0)
    return amount:reverse():gsub('(%d%d%d)', '%1,'):reverse():gsub('^,', '')
end

function ShopUI.new(controller, world)
    local self = setmetatable({controller = controller, world = world, buttons = {}, actions = {}}, ShopUI)
    self.library = Native.cdo('/Script/UMG.Default__WidgetBlueprintLibrary')
    self.extensions = Native.cdo('/Script/CommonGame.Default__CommonUIExtensions')
    self.gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
    self.router = Native.subsystem(world, '/Script/ProjectPBZ.PBZUIActionRouterBase')
    self.button_group = Native.retain(Native.construct('/Script/ProjectPBZ.PBZButtonGroup', controller))
    self.button_group:SetSelectionRequired(false)
    self.button_class = Native.load_class(button_class_path)
    self.art = UIArt.new(world)
    return self
end

-- A GM overlay keeps the underlying page's routing alive even when an action
-- rebuilds that page. It owns a separate native layer, never the shop's tree.
function ShopUI:claim_overlay()
    assert(not overlay_ui or overlay_ui == self, 'Another native overlay is open')
    self.resume_ui, self.resume_focus = active_ui, nil
    if active_ui then
        for _, entry in ipairs(active_ui.buttons) do
            if entry.widget:HasUserFocus(self.controller) or entry.widget:HasUserFocusedDescendants(self.controller) then
                self.resume_focus = entry.widget
                break
            end
        end
    end
    overlay_ui = self
    self.preserve_pause = true
end

function ShopUI:release_overlay(world_ended)
    if overlay_ui ~= self then return end
    overlay_ui = nil
    local ui = active_ui
    if not world_ended and ui and Native.valid(ui.page) then
        ui.input_active = false
        local previous = ui == self.resume_ui and self.resume_focus or nil
        ui.pending_focus = ui.pending_focus or (Native.valid(previous) and previous)
            or (ui.buttons[1] and ui.buttons[1].widget)
    end
    self.resume_ui, self.resume_focus = nil, nil
end

function ShopUI:preload_shop(model)
    -- Game-thread preparation only: resolve classes/CDOs (including the menu
    -- button's hard-referenced Font) without constructing or activating a page.
    if not self.shop_classes_preloaded then
        ShopPage.preload():GetCDO()
        ShopPage.preload_back():GetCDO()
        Native.load_class(action_bar_class):GetCDO()
        self.button_class:GetCDO()
        for _, class in ipairs({'WidgetTree', 'CanvasPanel', 'Overlay', 'SizeBox',
            'ScaleBox', 'Image', 'HorizontalBox', 'VerticalBox', 'TextBlock'}) do
            Native.load_class('/Script/UMG.' .. class):GetCDO()
        end
        self.shop_classes_preloaded = true
    end
    self.art:preload_shop(model)
    if Locale.is_chinese() then
        Native.load_object(calligraphy_path)
    else
        Native.load_object(english_title_path)
        Native.load_object(english_body_path)
        Native.load_object(english_button_path)
    end
    self.art:icon(soul_icon)
end

function ShopUI:widget(class)
    local widget = Native.construct('/Script/UMG.' .. class, self.tree)
    widget:SetVisibility(4) -- Layout only; native buttons remain hit-testable.
    return widget
end

function ShopUI:text(parent, value, size, wrap_width)
    local text = self:widget('TextBlock')
    text:SetText(Native.text(value or ''))
    text:SetAutoWrapText(Locale.is_chinese())
    if wrap_width and not Locale.is_chinese() then text.WrapTextAt = wrap_width end
    text:SetVisibility(3)
    text:SetShadowColorAndOpacity({R = 0, G = 0, B = 0, A = 0.85})
    text:SetShadowOffset({X = 1, Y = 2})
    text:SetColorAndOpacity({SpecifiedColor = {R = 0.92, G = 0.92, B = 0.92, A = 1}, ColorUseRule = 0})
    text:SetFont(self.button_class:GetCDO().Font)
    local font = text.Font
    if not Locale.is_chinese() then
        font.FontObject, font.TypefaceFontName = Native.load_object(english_body_path), FName('Default')
    end
    font.Size = size or 22
    font.FontMaterial = nil
    font.OutlineSettings.OutlineMaterial = nil
    font.LetterSpacing = 0
    font.bForceMonospaced = false
    text:SetFont(font)
    if not Locale.is_chinese() and parent:IsA('/Script/UMG.CanvasPanel') then
        local scale = self:widget('ScaleBox')
        scale:SetStretch(2)
        scale:SetStretchDirection(1) -- DownOnly.
        parent:AddChild(scale)
        scale:SetContent(text)
    else
        parent:AddChild(text)
    end
    return text
end

function ShopUI:button(parent, id, label, enabled, action, font_size)
    local button = self.library:Create(self.world, self.button_class, self.controller)
    assert(Native.valid(button), 'Cannot create native shop button')
    -- Keep CommonUI from restoring its hidden glyph's width on focus or input changes.
    button.InputActionWidget:SetCollapsedWhenInvisible(true)
    button:SetHideInputAction(true)
    button:SetButtonText(Native.text(label))
    local text = button.ButtonTextBlock
    assert(Native.valid(text), 'Native menu button label is unavailable')
    local font = text.Font
    if not Locale.is_chinese() then
        font.FontObject, font.TypefaceFontName = Native.load_object(english_button_path), FName('Default')
    end
    font.Size = font_size or 26
    font.FontMaterial, font.OutlineSettings.OutlineMaterial = nil, nil
    font.OutlineSettings.OutlineSize = 1
    font.OutlineSettings.OutlineColor = {R = 0, G = 0, B = 0, A = 1}
    text:SetFont(font)
    text:SetShadowOffset({X = 1, Y = 2})
    text:SetShadowColorAndOpacity({R = 0, G = 0, B = 0, A = 1})
    -- Native focus still draws its ink brush; opaque glyphs stay readable over
    -- the unmasked game scene, including pale stone and bright effects.
    button.SelectedOpacity, button.UnselectedOpacity = 1, 1
    button:SetMinDimensions(240, 34)
    -- Availability gates activation, not navigation or hover.
    button:SetIsFocusable(true)
    button:SetIsInteractableWhenSelected(true)
    button:SetIsSelected(false, false)
    button:SetIsEnabled(true)
    button:SetIsInteractionEnabled(enabled ~= false)
    button:SetVisibility(0)
    local slot
    if not Locale.is_chinese() and parent:IsA('/Script/UMG.CanvasPanel') then
        local scale = self:widget('ScaleBox')
        scale:SetStretch(2)
        scale:SetStretchDirection(1) -- Fit the full native button, including its ink ends.
        slot = parent:AddChild(scale)
        scale:SetContent(button)
    else
        slot = parent:AddChild(button)
    end
    if slot:IsA('/Script/UMG.VerticalBoxSlot') then
        slot:SetPadding(padding(5))
        slot:SetHorizontalAlignment(2)
    end
    self.button_group:AddWidget(button)
    self.buttons[#self.buttons + 1] = {id = id, widget = button}
    local address = button:GetAddress()
    self.actions[address] = enabled ~= false and action or nil
    return button, address
end

function ShopUI:wallet(visible)
    if (self.wallet_visible == true) == visible then return end
    self.wallet_visible = visible
    wallet_users = wallet_users + (visible and 1 or -1)
    -- The replacement modal and its underlying shop share the native wallet.
    if (visible and wallet_users > 1) or (not visible and wallet_users > 0) then return end
    if visible then
        local instance = self.gameplay:GetGameInstance(self.world)
        for _, wallet in ipairs(FindAllOf('W_Dust_Tips_C') or {}) do
            if Native.valid(wallet) and Native.same(self.gameplay:GetGameInstance(wallet), instance) then
                local effect = wallet.NiagaraSystemWidget_131
                assert(Native.valid(effect), 'Native wallet decoration is unavailable')
                wallet_decorations[#wallet_decorations + 1] = {widget = effect, opacity = effect.RenderOpacity}
                effect:SetRenderOpacity(0)
            end
        end
    end
    local library = Native.cdo('/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary')
    local prefix = visible and 'GameplayEvent.UI.Show' or 'GameplayEvent.UI.Hide'
    for _, name in ipairs({'DustTips', 'Rongshu'}) do
        library:SendGameplayEventToActor(self.world, {TagName = FName(prefix .. name)}, {})
    end
    if not visible then
        for _, decoration in ipairs(wallet_decorations) do
            if Native.valid(decoration.widget) then decoration.widget:SetRenderOpacity(decoration.opacity) end
        end
        wallet_decorations = {}
    end
end

function ShopUI:action_bar()
    self.show_back = true
end

local function action_bar_host(self)
    -- Preserve the authored footer inset and use its stock Return_Game button.
    local bar = self.library:Create(self.world, Native.load_class(action_bar_class), self.controller)
    assert(Native.valid(bar), 'Native return action bar is unavailable')
    local footer = self:widget('CanvasPanel')
    local host_slot = self.tree.RootWidget:AddChildToOverlay(footer)
    host_slot:SetHorizontalAlignment(0)
    host_slot:SetVerticalAlignment(0)
    local slot = footer:AddChildToCanvas(bar)
    slot:SetAnchors({Minimum = {X = 0, Y = 0}, Maximum = {X = 1, Y = 1}})
    slot:SetOffsets({Left = 30, Top = 0, Right = 100, Bottom = 38})
    local row_host = self:widget('Overlay')
    bar.ActionBarSZ:SetContent(row_host)
    return row_host
end

function ShopUI:price_label(parent, value, x, y, size)
    local row = self:widget('HorizontalBox')
    local slot = parent:AddChildToCanvas(row)
    slot:SetPosition({X = x, Y = y})
    slot:SetAlignment({X = 0.5, Y = 0})
    slot:SetAutoSize(true)
    local icon_box = self:widget('SizeBox')
    icon_box:SetWidthOverride(size)
    icon_box:SetHeightOverride(size)
    local icon = self:widget('Image')
    icon:SetBrushFromTexture(self.art:icon(soul_icon), true)
    icon_box:SetContent(icon)
    local icon_slot = row:AddChildToHorizontalBox(icon_box)
    icon_slot:SetVerticalAlignment(2)
    icon_slot:SetPadding({Left = 0, Top = 0, Right = 6, Bottom = 0})
    local amount = self:text(row, value ~= nil and money(value) or '', size)
    amount:SetAutoWrapText(false)
    amount.Slot:SetVerticalAlignment(2)
    return amount, row
end

function ShopUI:begin_page(title, subtitle, backdrop)
    if self.wallet_visible then self:wallet(false) end
    if not self.captured then
        -- A GM action can hide/rebuild this underlying shop while the modal
        -- owns pause. Keep our pre-shop state, not the modal's temporary pause.
        if not overlay_ui or overlay_ui == self or self.was_paused == nil then
            self.was_paused = self.gameplay:IsGamePaused(self.world)
        end
        self.captured = true
    end
    self.input_active = false
    self.pending_action, self.pending_focus = nil, nil
    detach_input(self)
    self.generation = (self.generation or 0) + 1
    -- Invalidate routing before deactivation broadcasts or the stack can reuse
    -- the old page. Never mutate the stack from inside a button's broadcast.
    local old_page = self.page
    self.page = nil
    self.actions, self.buttons, self.nav, self.cancel = {}, {}, nil, nil
    self.offer_views, self.section_reasons = nil, nil
    self.show_wallet, self.show_back = nil, nil
    self.hover_view = nil
    self.entrance, self.entrance_started = nil, nil
    self.button_group:DeselectAll()
    self.button_group:RemoveAll()
    if Native.valid(old_page) then self.extensions:PopContentFromLayer(old_page) end
    if not self.preserve_pause and not overlay_ui then self.gameplay:SetGamePaused(self.world, false) end
    local host
    self.page, self.tree, host = ShopPage.push(self.extensions, self.controller, self.layer or 'UI.Layer.Menu')
    host:ClearChildren()
    local layout = Native.cdo('/Script/UMG.Default__WidgetLayoutLibrary')
    local viewport, dpi = layout:GetViewportSize(self.world), layout:GetViewportScale(self.world)
    local frame = self:widget('SizeBox')
    frame:SetWidthOverride(viewport.X / dpi)
    frame:SetHeightOverride(viewport.Y / dpi)
    local host_slot = host:AddChildToOverlay(frame)
    host_slot:SetHorizontalAlignment(0)
    host_slot:SetVerticalAlignment(0)
    local scale = self:widget('ScaleBox')
    scale:SetStretch(2) -- EStretch::ScaleToFit, not Fill.
    frame:SetContent(scale)
    local size = self:widget('SizeBox')
    size:SetWidthOverride(1600)
    size:SetHeightOverride(1000)
    scale:SetContent(size)
    local layers = self:widget('Overlay')
    size:SetContent(layers)
    local modal = self.layer == 'UI.Layer.GameSystem'
    if not modal and backdrop ~= false then
        local art_scale = self:widget('ScaleBox')
        art_scale:SetStretch(2)
        local background = self:widget('Image')
        background:SetVisibility(3)
        background:SetBrushFromTexture(self.art:background(), true)
        art_scale:SetContent(background)
        local slot = layers:AddChildToOverlay(art_scale)
        slot:SetHorizontalAlignment(0)
        slot:SetVerticalAlignment(0)
    end
    local canvas = self:widget('CanvasPanel')
    local canvas_slot = layers:AddChildToOverlay(canvas)
    canvas_slot:SetHorizontalAlignment(0)
    canvas_slot:SetVerticalAlignment(0)
    self.canvas = canvas
    if modal then
        if backdrop ~= false then
            -- The modal owns its ink plate; the underlying shop stays visible.
            local panel = self:widget('Image')
            panel:SetVisibility(0)
            panel:SetBrushFromTexture(self.art:modal_background(), true)
            canvas:AddChild(panel)
            rect(panel, 240, 110, 1120, 780)
        end
        self.title_text = rect(self:text(canvas, title, 34), 320, 184, 960, 54)
        self.subtitle_text = rect(self:text(canvas, subtitle, 22, 960), 320, 250, 960, 160)
    else
        self.title_text = rect(self:text(canvas, title, 42), 80, 36, 1060, 64)
        self.subtitle_text = rect(self:text(canvas, subtitle, 23, 1100), 80, 102, 1100, 40)
    end
    local content = self:widget('VerticalBox')
    canvas:AddChild(content)
    rect(content, modal and 320 or 80, modal and 420 or 160,
        modal and 960 or 1440, modal and 360 or 790)
    self.content = content
    return content
end

function ShopUI:finish_page(focus_id)
    local modal = self.layer == 'UI.Layer.GameSystem'
    self.status = rect(self:text(self.canvas, self.status_text or '', 20),
        modal and 320 or 470, modal and 800 or 963, modal and 960 or 730, 34)
    local focus
    if self.nav then
        self:apply_grid_navigation()
    elseif not self.spatial_navigation then
        local count = #self.buttons
        for index, entry in ipairs(self.buttons) do
            local previous = self.buttons[(index - 2) % count + 1].widget
            local following = self.buttons[index % count + 1].widget
            entry.widget:SetNavigationRuleExplicit(2, previous)
            entry.widget:SetNavigationRuleExplicit(3, following)
            entry.widget:SetNavigationRuleExplicit(0, previous)
            entry.widget:SetNavigationRuleExplicit(1, following)
        end
    end
    for _, entry in ipairs(self.buttons) do
        if entry.id == focus_id then focus = entry.widget end
    end
    self.input_active = false
    focus = focus or assert(self.buttons[1], 'Mode page requires an action').widget
    self.unwatch = NativeInput.watch(self.button_group, function(button) queue_click(self, button) end)
    if self.cancel then
        local back = ShopPage.back_button(self.library, self.world, self.controller, self.canvas,
            self.show_back and action_bar_host(self))
        self.button_group:AddWidget(back)
        self.back_button, self.back_address = back, back:GetAddress()
    end
    if overlay_ui ~= self then active_ui = self end
    self.pending_focus = focus
end

-- Offer columns sit above the fixed-service row. The native footer owns
-- return input independently; it is not a fake offer in the navigation grid.
function ShopUI:apply_grid_navigation()
    local nav = self.nav
    local function link(from, direction, to)
        if from and to and from ~= to then from:SetNavigationRuleExplicit(direction, to) end
    end
    local function at(list, index)
        if list and index >= 1 and index <= #list then return list[index] end
    end
    local fixed_top = nav.fixed[1]
    for column_index, column in ipairs(nav.columns) do
        for row_index, widget in ipairs(column) do
            local service = at(nav.fixed, nav.column_fixed[column_index]) or fixed_top
            link(widget, 2, at(column, row_index - 1) or service)
            link(widget, 3, at(column, row_index + 1) or service)
            local left, right = nav.columns[column_index - 1], nav.columns[column_index + 1]
            if left then link(widget, 0, at(left, row_index) or left[#left]) end
            if right then link(widget, 1, at(right, row_index) or right[#right]) end
        end
    end
    for index, widget in ipairs(nav.fixed) do
        link(widget, 0, nav.fixed[index - 1] or nav.fixed[#nav.fixed])
        link(widget, 1, nav.fixed[index + 1] or nav.fixed[1])
        local column = nav.columns[nav.fixed_column[index]]
        if column then
            link(widget, 2, column[#column])
            link(widget, 3, column[1])
        end
    end
end

function ShopUI:dispatch_pending()
    if routed_ui() ~= self then return false end
    local pending = self.pending_action
    if not pending then return false end
    self.pending_action = nil
    if pending.generation ~= self.generation then return true end
    if not owns_input(self) then
        self.input_active = not self.pending_focus
        return true
    end
    self:animate_entrance(true)
    self.busy = true
    local ok, err = xpcall(pending.action, debug.traceback)
    self.busy = false
    if pending.generation == self.generation and owns_input(self) and not self.pending_focus then
        self.input_active = true
    end
    if not ok then
        print('[PBZRogue] UI action failed: ' .. tostring(err) .. '\n')
        if self.on_error then self.on_error(err) else self:set_status(Locale.text('操作失败：', 'Action failed: ') .. tostring(err)) end
    end
    return true
end

function ShopUI:animate_entrance(finish)
    if not self.entrance then return end
    if not finish and not owns_input(self) then return end
    local now = self.gameplay:GetRealTimeSeconds(self.world)
    self.entrance_started = self.entrance_started or now
    local progress = finish and 1 or math.min(1, math.max(0, (now - self.entrance_started) / 0.55))
    local opacity = progress * progress * (3 - 2 * progress)
    for _, view in ipairs(self.entrance) do
        view.image:SetRenderOpacity(opacity)
        view.ink:SetRenderOpacity(opacity)
    end
    if progress == 1 then self.entrance, self.entrance_started = nil, nil end
end

function ShopUI:focus_pending()
    if self.target_ui then self.target_ui:focus_pending(); return end
    if self:dispatch_pending() then return end
    if Native.valid(self.hud_page) then
        local hidden = Native.valid(self.page) or self.router:IsMenuInputModeUI()
        self.hud_page:SetVisibility(hidden and 1 or 4)
    end
    local focus = self.pending_focus
    if not Native.valid(focus) or not owns_input(self) or self.page:IsAnyAnimationPlaying() then return end
    focus:SetUserFocus(self.controller)
    focus:SetKeyboardFocus()
    if not (focus:HasUserFocus(self.controller) or focus:HasUserFocusedDescendants(self.controller)) then return end
    self.pending_focus = nil
    enable_back(self, not self.input_filter or self.input_filter('Back'))
    self.input_active = true
    if self.show_wallet then self:wallet(true) end
    -- CommonUI receives physical input while paused; PlayerController polling
    -- does not. Pause only after the native layer has acquired focus.
    self.gameplay:SetGamePaused(self.world, true)
end

function ShopUI:set_status(message)
    self.status_text = message or ''
    if not Native.valid(self.status) then return end
    -- Current stock description shells do not expose a reflected preview
    -- initializer for an arbitrary offered level and Soul Tempering state.
    -- Keep the exact card data and transactions; never fabricate preview stats.
    local display = self.status_text
    if display == '' and self.hover_view then
        display = Locale.text('当前版本无法显示原生装备详情。', 'Native equipment details are unavailable on this build.')
    end
    self.status:SetText(Native.text(display))
end

function ShopUI:buy(offer, target)
    local ok, message = self.callbacks.purchase(offer.id, target, offer)
    self.status_text = ok and '' or (message or Locale.text('购买失败；未扣费', 'Purchase failed; no Souls spent'))
    self:update(self.callbacks.refresh(), offer.id)
    self:close_target(offer.id)
end

function ShopUI:close_target(focus_id)
    local target_ui = self.target_ui
    if not target_ui then return end
    self.target_ui = nil
    active_ui = self
    self.input_active = false
    self.pending_focus = assert(self.offer_views[focus_id], 'Missing source offer').widget
    target_ui:destroy()
end

function ShopUI:select_target(offer)
    local model = self.callbacks.refresh()
    local current
    for _, section in ipairs(model.sections) do
        for _, candidate in ipairs(section.offers) do if candidate.id == offer.id then current = candidate end end
    end
    if current ~= offer or not offer.enabled or offer.sold then
        self.status_text = offer.reason or Locale.text('商品已失效；未扣费', 'Offer unavailable; no Souls spent')
        self:update(model, offer.id)
        return
    end
    self:update(model)
    if self.hover_view then
        self.hover_view = nil
        self:set_status(self.status_text)
    end
    local target_ui = ShopUI.new(self.controller, self.world)
    -- A layer reuses its active widget of the same class. Use the native modal
    -- layer so the chooser cannot overwrite the still-live shop page.
    target_ui.layer = 'UI.Layer.GameSystem'
    self.target_ui = target_ui
    target_ui.on_error = self.on_error
    local refresh = function()
        self:update(self.callbacks.refresh(), offer.id)
        self:close_target(offer.id)
    end
    -- Keep the shop underneath the chooser; returning never rebuilds its list.
    target_ui:begin_page(offer.title, '')
    target_ui.show_wallet = true
    target_ui.subtitle_text:SetVisibility(1)
    rect(target_ui.title_text, 360, 184, 620, 54)
    local title_font = target_ui.title_text.Font
    title_font.FontObject = Native.load_object(Locale.text(calligraphy_path, english_title_path))
    title_font.TypefaceFontName = FName('Default')
    target_ui.title_text:SetFont(title_font)
    local _, price_row = target_ui:price_label(target_ui.canvas, offer.price, 1240, 190, 26)
    price_row.Slot:SetAlignment({X = 1, Y = 0})
    target_ui:action_bar()
    local row_height = math.min(104, 450 / #offer.targets)
    for index, target in ipairs(offer.targets) do
        local y = 310 + (index - 1) * row_height
        local button = target_ui:button(target_ui.canvas, target.key, target.title, model.balance >= offer.price,
            function() self:buy(offer, target.key) end, 24)
        rect(button, 320, y, 960, 42)
        align_button_label(button, 0)
        button.UseScaleChangeSpacers = false
        button.Image_62:SetDesiredSizeOverride({X = 8, Y = 42})
        button.Image_105:SetDesiredSizeOverride({X = 8, Y = 42})
        local detail = rect(target_ui:text(target_ui.canvas, target.detail or '', 18), 328, y + 44, 944, 32)
        local font = detail.Font
        if Locale.is_chinese() then
            font.FontObject, font.TypefaceFontName = title_font.FontObject, FName('Default')
            detail:SetFont(font)
        end
        detail:SetJustification(0)
        detail:SetVisibility(3)
    end
    target_ui.cancel = refresh
    target_ui:finish_page()
end

local function set_offer_icon(ui, view, path)
    if view.icon_path == path then return end
    local texture, bounds = ui.art:icon(path)
    if bounds then
        -- Fit the visible artwork, not the large transparent render canvas.
        local brush = ui.library:MakeBrushFromTexture(texture, bounds[5], bounds[6])
        local uv = brush.UVRegion
        uv.min.X, uv.min.Y = bounds[1], bounds[2]
        uv.max.X, uv.max.Y = bounds[3], bounds[4]
        uv.bIsValid = true
        view.image:SetBrush(brush)
    else
        view.image:SetBrushFromTexture(texture, true)
    end
    view.icon_path = path
end

function ShopUI:update_offer(view, offer)
    view.offer = offer
    local enabled = offer.enabled ~= false and not offer.sold
    view.widget:SetButtonText(Native.text(offer.title))
    view.widget:SetIsInteractionEnabled(enabled)
    self.actions[view.address] = enabled and view.action or nil
    view.service:SetText(Native.text(offer.service or ''))
    if view.detail then view.detail:SetText(Native.text(offer.detail or '')) end
    view.price:SetText(Native.text(offer.price ~= nil and money(offer.price) or ''))
    view.reason:SetText(Native.text(offer.sold and Locale.text('已售罄', 'Sold out')
        or (not enabled and (offer.reason or Locale.text('暂不可购买', 'Unavailable')) or '')))
    set_offer_icon(self, view, offer.icon)
end

function ShopUI:offer(parent, offer, width, icon_height)
    local view = {}
    local compact = width <= 360 and icon_height <= 90
    local assist = offer.id:sub(1, 7) == 'assist:'
    view.action = function()
        local current = view.offer
        if current.targets then self:select_target(current) else self:buy(current) end
    end
    local ink = self:widget('Image')
    ink:SetVisibility(3) -- Decorative only; never intercept native input.
    ink:SetBrushFromTexture(self.art:hud_texture('shop-icon-ink.png'), true)
    view.ink = ink
    parent:AddChild(ink)
    local ink_size = icon_height * 1.35
    rect(ink, (width - ink_size) / 2, (icon_height - ink_size) / 2, ink_size, ink_size)
    local picture = self:widget('ScaleBox')
    picture:SetStretch(2)
    parent:AddChild(picture)
    rect(picture, 40, 0, width - 80, icon_height)
    view.image = self:widget('Image')
    view.image:SetVisibility(offer.tooltip and 0 or 3)
    picture:SetContent(view.image)
    local widget, address = self:button(parent, offer.id, '', true, view.action, compact and 24 or 26)
    rect(widget, 12, icon_height, width - 24, 34)
    align_button_label(widget, 2)
    -- The native menu reserves 110 px on each side for its animated ink ends.
    -- Fit those ends to cards; retain the original brush instead of clipping it.
    widget.UseScaleChangeSpacers = false
    widget.Image_62:SetDesiredSizeOverride({X = 8, Y = 34})
    widget.Image_105:SetDesiredSizeOverride({X = 8, Y = 34})
    -- SetHideInputAction owns glyph visibility across all native focus transitions.
    view.widget, view.address = widget, address
    local service_line = self:widget('ScaleBox')
    service_line:SetStretch(2)
    service_line:SetStretchDirection(1) -- DownOnly: long inherited-slot summaries stay inside their card.
    parent:AddChild(service_line)
    rect(service_line, 8, icon_height + 34, width - 16, 18)
    view.service = self:text(service_line, '', compact and 17 or (width < 400 and 19 or 17))
    local detail_height = assist and 18 or 0
    if assist then
        -- Allies use ordinary body text, never an equipment-description widget.
        local detail_line = self:widget('ScaleBox')
        detail_line:SetStretch(2)
        detail_line:SetStretchDirection(1)
        parent:AddChild(detail_line)
        rect(detail_line, 8, icon_height + 52, width - 16, detail_height)
        view.detail = self:text(detail_line, '', 16)
        view.detail:SetJustification(1)
        view.detail:SetAutoWrapText(false)
    end
    view.price = self:price_label(parent, offer.price, width / 2, icon_height + 51 + detail_height,
        compact and 24 or (width < 400 and 28 or 24))
    view.reason = rect(self:text(parent, '', 14), 8, icon_height + 82 + detail_height, width - 16, 16)
    for _, text in ipairs({view.service, view.price, view.reason}) do
        text:SetJustification(1)
        text:SetAutoWrapText(false)
    end
    view.reason:SetColorAndOpacity({SpecifiedColor = {R = 0.86, G = 0.64, B = 0.59, A = 1}, ColorUseRule = 0})
    self.offer_views[offer.id] = view
    self:update_offer(view, offer)
    view.image:SetRenderOpacity(0)
    view.ink:SetRenderOpacity(0)
    self.entrance[#self.entrance + 1] = view
    return widget
end

-- Native Slate owns hover detection, including DPI/window scaling and occlusion.
local function update_preview_status(ui)
    local view
    if ui.input_active and not ui.target_ui and owns_input(ui) then
        for _, candidate in pairs(ui.offer_views) do
            if candidate.offer.tooltip and candidate.image:IsHovered() then
                view = candidate
                break
            end
        end
    end
    if view == ui.hover_view then return end
    ui.hover_view = view
    ui:set_status(ui.status_text)
end

function ShopUI:show(model, callbacks)
    self.callbacks = callbacks
    self.status_text = ''
    self:update(model)
end

function ShopUI:update(model, focus_id)
    self.model = model
    if self.section_reasons then
        for index, section in ipairs(model.sections) do
            for _, offer in ipairs(section.offers) do
                self:update_offer(assert(self.offer_views[offer.id], 'Shop offer changed during refresh'), offer)
            end
            self.section_reasons[index]:SetText(Native.text(section.reason or ''))
        end
        for _, offer in ipairs(model.fixed) do
            self:update_offer(assert(self.offer_views[offer.id], 'Shop service changed during refresh'), offer)
        end
        self:set_status(self.status_text)
        return
    end
    self:begin_page('', '')
    self.show_wallet = true
    self.offer_views, self.section_reasons = {}, {}
    self.entrance = {}
    self.title_text:SetVisibility(1)
    self.subtitle_text:SetVisibility(1)
    local title_scale = self:widget('ScaleBox')
    title_scale:SetStretch(2)
    title_scale:SetVisibility(3)
    self.canvas:AddChild(title_scale)
    rect(title_scale, -76, 100, 288, 288)
    local title = self:widget('Image')
    title:SetVisibility(3)
    title:SetBrushFromTexture(self.art:shop_title(), true)
    title_scale:SetContent(title)
    local nav_columns = {}
    local compact = #model.sections > 3
    local column_width = compact and 360 or 480
    for column_index, section in ipairs(model.sections) do
        local x = 80 + (column_index - 1) * column_width
        local heading_scale = self:widget('ScaleBox')
        heading_scale:SetStretch(2)
        heading_scale:SetVisibility(3)
        self.canvas:AddChild(heading_scale)
        rect(heading_scale, x + (column_width - 300) / 2, 92, 300, 44)
        local heading = self:widget('Image')
        heading:SetVisibility(3)
        heading:SetBrushFromTexture(self.art:hud_texture(
            'shop-heading-' .. column_index .. Locale.text('.png', '-en.png')), true)
        heading_scale:SetContent(heading)
        local column = {}
        for row_index, offer in ipairs(section.offers) do
            local panel = self:widget('CanvasPanel')
            self.canvas:AddChild(panel)
            rect(panel, x, 132 + (row_index - 1) * 188, column_width, 188)
            local widget = self:offer(panel, offer, column_width, compact and 72 or 90)
            column[#column + 1] = widget
        end
        nav_columns[#nav_columns + 1] = column
        local reason = rect(self:text(self.canvas, section.reason or '', compact and 16 or 18),
            x + 20, 132 + #section.offers * 188, column_width - 40, compact and 18 or 28)
        reason:SetJustification(1)
        self.section_reasons[#self.section_reasons + 1] = reason
    end
    rect(self:text(self.canvas, Locale.text('固定服务', 'Fixed Services'), 23),
        80, 714, Locale.is_chinese() and 200 or 300, 34)
    local nav_fixed = {}
    for index, offer in ipairs(model.fixed) do
        local panel = self:widget('CanvasPanel')
        self.canvas:AddChild(panel)
        rect(panel, 80 + (index - 1) * 360, 748, 360, 206)
        local widget = self:offer(panel, offer, 360, 108)
        nav_fixed[#nav_fixed + 1] = widget
    end
    self:action_bar()
    self.cancel = function() self.callbacks.close() end
    if #nav_columns > 0 and #nav_fixed > 0 then
        self.nav = {columns = nav_columns, fixed = nav_fixed,
            column_fixed = compact and {1, 2, 3, 4} or {1, 2, 4},
            fixed_column = compact and {1, 2, 3, 4} or {1, 2, 2, 3}}
    end
    self:finish_page(focus_id)
end

-- Display-only slot models share the shop's native hover descriptions, but only
-- each column's Select button can dispatch an action.
function ShopUI:show_loadouts(loadouts, select, quit)
    assert(#loadouts == 3, 'Starting equipment requires three loadouts')
    self.status_text = ''
    self:begin_page(Locale.text('选择初始装备', 'Choose Starting Equipment'),
        Locale.text('选择一套装备开始修炼；悬停图标查看详情。',
            'Choose a loadout to begin training. Hover over an icon for details.'))
    self.offer_views = {}
    local columns = {}
    for column_index, loadout in ipairs(loadouts) do
        local x = 80 + (column_index - 1) * 480
        rect(self:text(self.canvas, loadout.name, 32), x + 20, 174, 440, 54):SetJustification(1)
        for row_index, kind in ipairs({'weapons', 'shadow'}) do
            local y = 280 + (row_index - 1) * 260
            local heading = kind == 'weapons' and Locale.text('武器', 'Weapons')
                or Locale.text('影之武装', 'Phantom Edges')
            rect(self:text(self.canvas, heading, 24), x + 20, y - 40, 440, 32):SetJustification(1)
            for slot_index = 1, 2 do
                local entry = loadout[kind][slot_index]
                local panel = self:widget('CanvasPanel')
                self.canvas:AddChild(panel)
                rect(panel, x + (slot_index - 1) * 240, y, 240, 204)
                local ink = self:widget('Image')
                ink:SetVisibility(3)
                ink:SetBrushFromTexture(self.art:hud_texture('shop-icon-ink.png'), true)
                panel:AddChild(ink)
                rect(ink, 19, -26, 202, 202)
                if entry then
                    local picture = self:widget('ScaleBox')
                    picture:SetStretch(2)
                    panel:AddChild(picture)
                    rect(picture, 40, 0, 160, 150)
                    local image = self:widget('Image')
                    image:SetVisibility(entry.tooltip and 0 or 3)
                    picture:SetContent(image)
                    local view = {image = image, offer = entry}
                    set_offer_icon(self, view, entry.icon)
                    self.offer_views[#self.offer_views + 1] = view
                    rect(self:text(panel, entry.title, 21, 224), 8, 154, 224, 50):SetJustification(1)
                else
                    rect(self:text(panel, Locale.text('空', 'Empty'), 25),
                        8, 54, 224, 42):SetJustification(1)
                end
            end
        end
        local id = loadout.id
        local button = self:button(self.canvas, 'loadout:' .. id, Locale.text('选择', 'Select'),
            true, function() select(id) end, 28)
        rect(button, x + 40, 828, 400, 72)
        align_button_label(button, 2)
        columns[#columns + 1] = {button}
    end
    if quit then
        local button = self:button(self.canvas, 'quit', Locale.text('退出游戏', 'Quit Game'), true, quit, 23)
        rect(button, 600, 918, 400, 40)
        align_button_label(button, 2)
        self.cancel = quit
        self.nav = {columns = columns, fixed = {button},
            column_fixed = {1, 1, 1}, fixed_column = {2}}
    end
    self:action_bar()
    self:finish_page('loadout:' .. loadouts[1].id)
end

function ShopUI:start_page(note, choices)
    self.status_text = ''
    self:begin_page('', '')
    self.title_text:SetVisibility(1)
    self.subtitle_text:SetVisibility(1)
    local title_scale = self:widget('ScaleBox')
    title_scale:SetStretch(2)
    title_scale:SetVisibility(3)
    self.canvas:AddChild(title_scale)
    rect(title_scale, 80, 28, 440, 126)
    local title = self:widget('Image')
    title:SetVisibility(3)
    title:SetBrushFromTexture(self.art:hud_texture(Locale.text('mode-title.png', 'mode-title-en.png')), true)
    title_scale:SetContent(title)
    local title_font = Native.load_object(Locale.text(calligraphy_path, english_title_path))
    local body_font = Native.load_object(Locale.text(calligraphy_path, english_body_path))
    local sections = {
        {title = Locale.text('游戏循环', 'The Trial'), body = Locale.text(
            '两波小怪 → 中场休整 → 首领战 → 层末休整，逐层挑战，永无终点。\n\n靠近中央铃铛，可进入商店或人物升级。选择「下一波」才会开战。\n\n从铃铛出战前，回满生命、药品和影之武装点数；两波小怪之间不补给。\n\n每波结束自动存档，退出后可续局。死亡结束本局，重来不继承成长。',
            'Two enemy waves, a rest, a boss fight, then another rest. Climb floor after floor with no end.\n\nVisit the central bell to shop or upgrade your character. Combat starts only when you choose “Next Wave”.\n\nLeaving the bell restores health, medicine and Phantom Edge charges. There is no refill between the two enemy waves.\n\nProgress saves after each wave, so you can quit and resume. Death ends the run; restarting resets all progress.')},
        {title = Locale.text('购买系统', 'The Shop'), body = Locale.text(
            '击败敌人获得「魂」，用于购买装备、强化和助战。\n\n武器、影之武装、饰品／药品各有三项随机商品，沿用原生升级、替换与铸魂。右侧另有三项助战：招募小怪或首领，跨波次存活直到死亡，休息不回血。\n\n下方可升级生命、攻击、杀气上限，或购买用于人物技能的榕树之心。\n\n随机商品买后售罄，重开商店不刷新。替换装备时选择目标栏位，取消不扣魂。',
            'Earn Souls from enemies to buy equipment, upgrades and allies.\n\nWeapons, Phantom Edges and accessories/medicine each have three random offers. Three more offers on the right recruit enemies or bosses as allies. They stay across waves until death; resting does not heal them.\n\nFixed services improve health, attack and max Sha-Chi, or sell The Banyan’s Heart for character skills.\n\nBought offers sell out; reopening does not reroll them. Choose a slot when replacing gear. Canceling costs no Souls.')}
    }
    for index, section in ipairs(sections) do
        local x = 100 + (index - 1) * 740
        for _, entry in ipairs({
            {text = section.title, size = 36, y = 195, height = 58, font = title_font},
            {text = section.body, size = 25, y = 270, height = 440, font = body_font}
        }) do
            local text = rect(self:text(self.canvas, entry.text, entry.size, 620), x, entry.y, 620, entry.height)
            local font = text.Font
            font.FontObject, font.TypefaceFontName = entry.font, FName('Default')
            text:SetFont(font)
            text:SetJustification(0)
        end
    end
    rect(self:text(self.canvas, note or '', 20), 100, 706, 1380, 36)
    for index, choice in ipairs(choices) do
        local button = self:button(self.canvas, choice.id, choice.label, true, choice.on_select)
        rect(button, 520, 760 + (index - 1) * 94, 560, 72)
        align_button_label(button, 2)
        if choice.id == 'quit' then self.cancel = choice.on_select end
    end
    self:finish_page()
end

function ShopUI:confirm_restart(confirm, cancel)
    assert(not self.target_ui, 'A modal is already open')
    local dialog = ShopUI.new(self.controller, self.world)
    dialog.layer = 'UI.Layer.GameSystem'
    dialog.on_error = self.on_error
    self.target_ui = dialog
    dialog:begin_page(Locale.text('重开本局？', 'Restart this run?'),
        Locale.text('当前局的装备、强化和进度将全部清除。\n确认后从第 1 层开始，无法撤销。',
            'All equipment, upgrades and progress in this run will be lost.\nYou will start again on Floor 1. This cannot be undone.'))
    dialog.title_text:SetJustification(1)
    dialog.subtitle_text:SetJustification(1)
    for index, choice in ipairs({
        {id = 'cancel', label = Locale.text('取消，返回铃铛', 'Cancel — Return to Bell'), action = cancel},
        {id = 'confirm', label = Locale.text('确认重开', 'Restart Run'), action = function()
            local ok, message = confirm()
            if ok == false then dialog:set_status(message) end
        end}
    }) do
        local button = dialog:button(dialog.canvas, choice.id, choice.label, true, choice.action)
        rect(button, 520, 460 + (index - 1) * 110, 560, 72)
        align_button_label(button, 2)
    end
    dialog.cancel = cancel
    dialog:action_bar()
    dialog:finish_page('cancel')
end

function ShopUI:death_page(choices)
    self.status_text = ''
    -- Leave the native death page on Menu; only the actions occupy GameSystem.
    self.layer = 'UI.Layer.GameSystem'
    self:begin_page('', '', false)
    self.title_text:SetVisibility(1)
    self.subtitle_text:SetVisibility(1)
    for index, choice in ipairs(choices) do
        local button = self:button(self.canvas, choice.id, choice.label, true, choice.on_select)
        rect(button, 520, 620 + (index - 1) * 100, 560, 72)
        align_button_label(button, 2)
        if choice.id == 'quit' then self.cancel = choice.on_select end
    end
    self:finish_page('restart')
end

function ShopUI:message(title, body, choices)
    self.status_text = ''
    self:begin_page(title, body)
    -- Error and end-of-run messages retain the native bounded action stack.
    rect(self.subtitle_text, 250, 170, 1100, 300)
    self.subtitle_text:SetJustification(1)
    for index, choice in ipairs(choices) do
        local button = self:button(self.canvas, choice.id, choice.label, true, choice.on_select)
        rect(button, 520, 620 + (index - 1) * 100, 560, 86)
        if choice.id == 'quit' then self.cancel = choice.on_select end
    end
    rect(self:text(self.canvas, Locale.text('上下选择    确认    返回', 'Up / Down: Select    Confirm    Back'), 20),
        560, 940, 480, 32):SetJustification(1)
    self:finish_page()
end

function ShopUI:hide(world_ended)
    if self.wallet_visible then
        if world_ended then
            wallet_users = wallet_users - 1
            if wallet_users == 0 then wallet_decorations = {} end
        else
            self:wallet(false)
        end
    end
    self.wallet_visible = false
    -- Unpublish every callback/widget before PopContent's lifecycle broadcasts.
    local page = self.page
    self.input_active = false
    detach_input(self, world_ended)
    self.generation = (self.generation or 0) + 1
    self.pending_action, self.pending_focus = nil, nil
    self.page, self.tree, self.status = nil, nil, nil
    self.buttons, self.actions, self.nav, self.cancel = {}, {}, nil, nil
    self.offer_views, self.section_reasons, self.title_text, self.subtitle_text = nil, nil, nil, nil
    self.hover_view = nil
    self.canvas, self.content, self.show_wallet, self.show_back = nil, nil, nil, nil
    self.entrance, self.entrance_started = nil, nil
    if self.target_ui then
        local target_ui = self.target_ui
        self.target_ui = nil
        target_ui:destroy(world_ended)
    end
    if active_ui == self then active_ui = nil end
    if not world_ended then
        if Native.valid(self.button_group) then self.button_group:RemoveAll() end
        if Native.valid(page) then self.extensions:PopContentFromLayer(page) end
        if self.captured and (not overlay_ui or overlay_ui == self) then
            self.gameplay:SetGamePaused(self.world, self.was_paused)
        end
    end
    self.captured = false
    self:release_overlay(world_ended)
end

function ShopUI:hud(model)
    local language = Locale.language()
    if Native.valid(self.hud_page) and self.hud_language ~= language then
        self.hud_page:RemoveFromParent()
        self.hud_page, self.hud_view = nil, nil
    end
    if not Native.valid(self.hud_page) then
        self.hud_page = self.library:Create(self.world, Native.load_class('/Script/ProjectPBZ.PBZCommonUserWidget'), self.controller)
        local tree = self.hud_page.WidgetTree
        if not Native.valid(tree) then
            tree = Native.construct('/Script/UMG.WidgetTree', self.hud_page)
            self.hud_page.WidgetTree = tree
        end
        local canvas = Native.construct('/Script/UMG.CanvasPanel', tree)
        tree.RootWidget = canvas
        self.hud_view = HudUI.new(tree, canvas, self.art, self.button_class:GetCDO().Font)
        self.hud_page:SetVisibility(Native.valid(self.page) and 1 or 4)
        self.hud_page:AddToViewport(9000)
        self.hud_language = language
    end
    self.hud_view:update(model)
end

function ShopUI:destroy(world_ended)
    self:hide(world_ended)
    if not world_ended and Native.valid(self.hud_page) then self.hud_page:RemoveFromParent() end
    self.hud_page, self.hud_view = nil, nil
    Native.release(self.button_group)
    self.button_group = nil
    if self.art then self.art:destroy(); self.art = nil end
    self.callbacks, self.model = nil, nil
end

-- Zero delay is once per EngineTick in the pinned loader, including while paused.
-- Keep visual interpolation off the 250 ms gameplay/save loop; no async Lua.
LoopInGameThreadWithDelay(0, function()
    local ui = routed_ui()
    if not ui or (not ui.input_filter and not ui.entrance and not ui.offer_views) then return end
    local ok, message = pcall(function()
        if ui.input_active and ui.input_filter and owns_input(ui) then enable_back(ui, ui.input_filter('Back')) end
        ui:animate_entrance()
        if ui.offer_views then update_preview_status(ui) end
    end)
    if not ok then
        ui.entrance, ui.entrance_started = nil, nil
        if ui.on_error then ui.on_error(message) else ui:set_status(message) end
    end
end)

return ShopUI
