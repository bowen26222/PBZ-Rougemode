local Native = require('Native')
local ShopPage = {}
local page_path = '/Script/ProjectPBZ.PBZActivatableWidget'
local creating
local initializer_installed
local actions_path = '/Game/PBZContent/DataTable/UI/DT_PBZUniversalActions.DT_PBZUniversalActions'
local return_button_path = '/Game/PBZContent/UI/Foundation/Widgets/BottomBar/WB_TriggerBoundButton.WB_TriggerBoundButton_C'
local row_handle

function ShopPage.preload()
    local class = Native.load_class(page_path)
    if not initializer_installed then
        NotifyOnNewObject(page_path, function(page)
            -- The stock class has no designer tree. Assign it before UMG
            -- initializes the widget and builds Slate for the layer stack.
            if not creating or not Native.same(page:GetClass(), creating.class) then return end
            local ok, err = pcall(function()
                local tree = Native.construct('/Script/UMG.WidgetTree', page)
                tree.RootWidget = Native.construct('/Script/UMG.Overlay', tree)
                page.WidgetTree = tree
                page.InputConfig = 3 -- EPBZWidgetInputMode::Menu
                page.bBindDefaultBackKey = false
                page.bPauseGameWhenOpen = false
            end)
            if not ok then creating.error = err end
        end)
        initializer_installed = true
    end
    return class
end

function ShopPage.push(extensions, controller, layer)
    local class = ShopPage.preload()
    local local_player = extensions:GetLocalPlayerFromController(controller)
    assert(Native.valid(local_player), 'Native menu requires a local player')
    assert(not creating, 'Cannot nest native menu construction')
    local scope = {class = class}
    creating = scope
    local ok, page = pcall(extensions.PushContentToLayer_ForPlayer, extensions, local_player,
        {TagName = FName(layer)}, class)
    creating = nil
    if not ok then error(page, 0) end
    assert(Native.valid(page), 'Cannot push the native PBZ menu page: ' .. layer)
    local tree = page.WidgetTree
    local host = Native.valid(tree) and tree.RootWidget
    if scope.error or not (host and Native.valid(host) and host:IsA('/Script/UMG.Overlay')) then
        extensions:PopContentFromLayer(page)
        error(scope.error or 'Native mode content host is unavailable: ' .. layer, 0)
    end
    return page, tree, host
end

function ShopPage.preload_back()
    if not row_handle then
        local table_object = Native.load_object(actions_path)
        assert(table_object:FindRow('Return_Game'), 'Missing native UI action: Return_Game')
        row_handle = {DataTable = table_object, RowName = FName('Return_Game')}
    end
    return Native.load_class(return_button_path)
end

function ShopPage.back_button(library, context, controller, host, visible_host)
    local button = library:Create(context, ShopPage.preload_back(), controller)
    assert(Native.valid(button), 'Cannot create native Return_Game action')
    button:SetIsFocusable(false)
    button:SetIsSelectable(false)
    button:SetShouldUseFallbackDefaultInputAction(false)
    if visible_host then
        local slot = visible_host:AddChildToOverlay(button)
        slot:SetHorizontalAlignment(3) -- HAlign_Right
        slot:SetVerticalAlignment(3) -- VAlign_Bottom
        button:SetInputActionAndText(row_handle.RowName)
    else
        -- Keep the registered action in the active tree without adding a
        -- hit target, a focus destination, or an extra displayed glyph.
        button:SetVisibility(3)
        button:SetRenderOpacity(0)
        local slot = host:AddChildToCanvas(button)
        slot:SetSize({X = 0, Y = 0})
    end
    return button
end

function ShopPage.enable_back(button, enabled)
    if Native.valid(button) then
        button:SetTriggeringInputAction(enabled and row_handle or {RowName = FName('None')})
    end
end

return ShopPage
