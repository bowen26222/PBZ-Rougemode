local Native = require('Native')
local ModeUI = {}
local hooks_installed = false
local tutorial_scope
local boot, arena_scope
local startup_widgets = {
    W_EntitlementNotify = 'Menu/EntitlementNotify/',
    W_FirstLaunchPanel = 'GameSystem/Settings/',
    W_FirstLaunchLanguage = 'GameSystem/Settings/',
    W_FirstLaunchGraphics = 'GameSystem/Settings/',
    W_GammaEditor = 'Settings/Screens/Gamma/',
    W_ChangeGamma = 'Settings/Editors/',
    W_HDRCalibration = 'Settings/Editors/',
}
local collapsed = 1
local template_flags = 0x30 -- RF_ClassDefaultObject | RF_ArchetypeObject
local prologue_flow = '/Game/PBZContent/Blueprint/FlowGraph/QuestFlowGraph/XiGu/BPF_QuestStart_1-1.BPF_QuestStart_1-1'

local function conceal_notice(widget)
    if widget:GetRenderOpacity() ~= 0 then widget:SetRenderOpacity(0) end
    if widget:GetVisibility() ~= collapsed then widget:SetVisibility(collapsed) end
end

local function watch_startup_widget(widget)
    if not boot or not Native.valid(widget) or widget:HasAnyFlags(template_flags) then return end
    local address = widget:GetAddress()
    if boot.widgets[address] then return end
    local entry = {widget = widget, opacity = widget:GetRenderOpacity(), visibility = widget:GetVisibility()}
    boot.widgets[address] = entry
    if widget:IsA('/Script/CommonUI.CommonActivatableWidget') then
        entry.set_visibility = widget.bSetVisibilityOnActivated
        entry.activated_visibility = widget.ActivatedVisibility
        widget.bSetVisibilityOnActivated, widget.ActivatedVisibility = true, collapsed
    end
    conceal_notice(widget)
    print('[PBZRogue] Concealed isolated startup UI: ' .. Native.name(widget:GetClass():GetFName()) .. '\n')
end

function ModeUI.configure_startup(controller)
    if not boot then return end
    local gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
    local instance = gameplay:GetGameInstance(controller)
    -- A pooled page may predate hook installation. Scope those existing
    -- objects to the real local game instance rather than touching CDOs.
    for asset in pairs(startup_widgets) do
        for _, widget in ipairs(FindAllOf(asset .. '_C') or {}) do
            if Native.valid(widget) and Native.same(gameplay:GetGameInstance(widget), instance) then
                watch_startup_widget(widget)
            end
        end
    end
end

function ModeUI.finish_startup()
    local scope = boot
    if not scope then return end
    boot = nil
    CancelDelayedAction(scope.timer)
    for path, ids in pairs(scope.paint_hooks) do UnregisterHook(path, ids[1], ids[2]) end
    for _, entry in pairs(scope.widgets) do
        local widget = entry.widget
        if Native.valid(widget) then
            if entry.set_visibility ~= nil then
                widget.bSetVisibilityOnActivated, widget.ActivatedVisibility =
                    entry.set_visibility, entry.activated_visibility
            end
            widget:SetRenderOpacity(entry.opacity)
            widget:SetVisibility(entry.visibility)
        end
    end
end

function ModeUI.arm_arena(instance, arena)
    local blocked = {[prologue_flow] = true}
    for _, path in ipairs(arena.cinematicFlows) do blocked[path] = true end
    arena_scope = {
        instance = instance, level = arena.map:match('([^/]+)$'), blocked = blocked,
        gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics'),
        system = Native.cdo('/Script/Engine.Default__KismetSystemLibrary'),
        component_class = Native.load_class('/Script/Flow.FlowComponent')
    }
end

function ModeUI.leave_arena()
    arena_scope = nil
    ModeUI.finish_startup()
end

local function stop_tutorial_watch()
    if tutorial_scope and tutorial_scope.timer then CancelDelayedAction(tutorial_scope.timer) end
    tutorial_scope = nil
end

local hint_classes = {
    'BP_TutorialHint_DoubleMedicine_C', 'BP_TutorialHint_Potion_C',
    'BP_TutorialHint_Ultimate_C', 'BP_TutorialHint_WeaponSwitch_C',
}
local tutorial_widget_classes = {
    'WB_Hud_tutorial_Complex_C',
    'WB_HudTutorialComplex_OnlyBell_C',
    'WB_HudTutorialComplex_Tutorial_GameInputMode_C',
    'WB_hud_tutorial_ForceGuide_C',
    -- RenewalPlayer.pushDoubleMedicineHint uses this Menu-layer activatable,
    -- independently of the similarly named, nonmodal tutorial hint component.
    'W_TutorialBar_Hint_DoubleMedicine_C',
}
local tutorial_widget_set = {}
for _, name in ipairs(tutorial_widget_classes) do tutorial_widget_set[name] = true end

local function dismiss_tutorial(widget)
    widget:StopAllAnimations()
    widget:DeactivateWidget()
    Native.cdo('/Script/CommonGame.Default__CommonUIExtensions'):PopContentFromLayer(widget)
end

local function isolated_mode()
    local command_line = Native.name(Native.cdo('/Script/Engine.Default__KismetSystemLibrary'):GetCommandLine())
    for token in command_line:gmatch('%S+') do
        if token:lower() == '-pbzrogue' then return true end
    end
    return false
end


-- Install before loading the arena: these native UFUNCTIONs already exist even
-- when no Blueprint tutorial widget/player has been constructed.
function ModeUI.setup()
    if hooks_installed or not isolated_mode() then return end
    local scope = {widgets = {}, paint_hooks = {}}
    boot = scope
    -- ServerCheck can produce the entitlement notice natively. Hide only
    -- known bootstrap UI at construction; never acknowledge it or clear it
    -- from CommonUI. The native ownership query and page lifecycle still run.
    for asset, folder in pairs(startup_widgets) do
        NotifyOnNewObject('/Game/PBZContent/UI/' .. folder .. asset .. '.' .. asset .. '_C', watch_startup_widget)
    end
    for method, value in pairs({SetVisibility = collapsed, SetRenderOpacity = 0}) do
        local path = '/Script/UMG.Widget:' .. method
        scope.paint_hooks[path] = {RegisterHook(path, function(context, param)
            if boot ~= scope then return end
            local widget = context:get()
            if Native.valid(widget) and scope.widgets[widget:GetAddress()] then param:set(value) end
        end)}
    end
    -- Native C++/animation writes can bypass reflected setters. Only inspect
    -- our exact tracked widgets, and only until the authored page takes over.
    scope.timer = LoopInGameThreadWithDelay(0, function()
        if boot ~= scope then return end
        for address, entry in pairs(scope.widgets) do
            if Native.valid(entry.widget) then conceal_notice(entry.widget) else scope.widgets[address] = nil end
        end
    end)
    RegisterBeginPlayPreHook(function(context)
        local scope = arena_scope
        if not scope then return end
        local actor = context:get()
        if not Native.valid(actor) or not actor:IsA(
            '/Game/PBZContent/Blueprint/FlowGraph/FlowActor/BP_FlowActor.BP_FlowActor_C') then return end
        if not Native.same(scope.gameplay:GetGameInstance(actor), scope.instance)
            or Native.name(scope.gameplay:GetCurrentLevelName(actor, true)) ~= scope.level then return end
        local component = actor:GetComponentByClass(scope.component_class)
        if not Native.valid(component) then return end
        local template = component.RootFlow
        if not Native.valid(template) then return end
        local path = Native.name(scope.system:GetPathName(template))
        if scope.blocked[path] then
            -- Actor BeginPlay precedes component BeginPlay. Stop the root at
            -- source; don't resolve its QTE or execute its reward/output pins.
            component.bAutoStartRootFlow = false
            print('[PBZRogue] Suppressed isolated arena story flow: ' .. path .. '\n')
        end
    end)
    RegisterHook('/Script/ProjectPBZ.PBZForceGuideWidget:StartForceGuide', function() end,
        function(context)
            local guide = context:get()
            if not Native.valid(guide) then return end
            -- This class is UCommonUserWidget, not an activatable/dialog:
            -- EndForceGuide owns preprocessor release; removal alone does not.
            if guide:IsGuideActive() then guide:EndForceGuide(false) end
            guide:RemoveFromParent()
            -- Hosts use the native boolean result to decide whether to attach
            -- tutorial key listeners/start steps. Report the aborted start.
            return false
        end)
    RegisterHook('/Script/Flow.FlowNode:TriggerOutputPin', function() end,
        function(context, pin)
            local node = context:get()
            if not Native.valid(node) then return end
            local class = StaticFindObject(
                '/Game/PBZContent/Blueprint/FlowGraph/FlowGraphNode/PlayTutorialUI_ForceGuide.PlayTutorialUI_ForceGuide_C')
            if not Native.same(node:GetClass(), class)
                or Native.name(pin:get().PinName) ~= '立即执行' then return end
            -- This output is emitted after the flow binds the page's close
            -- delegate. Use that lifecycle instead of replacing the graph.
            local widget = node['As WB Hud Tutorial']
            if Native.valid(widget) and widget:IsActivated() then
                dismiss_tutorial(widget)
            end
        end)
    -- The stock scripts can create these hints lazily. Wait for object
    -- initialization, then release their native listeners in the arena only.
    for _, class_name in ipairs(hint_classes) do
        local asset = class_name:sub(1, -3)
        NotifyOnNewObject('/Game/PBZContent/UI/Hud/Tutorial/' .. asset .. '.' .. class_name, function(hint)
            local scope = tutorial_scope
            if not scope then return end
            ExecuteInGameThreadWithDelay(0, function()
                if scope == tutorial_scope and Native.valid(hint)
                    and Native.same(scope.gameplay:GetGameInstance(hint), scope.instance) then hint:Cleanup() end
            end)
        end)
    end
    RegisterLoadMapPreHook(stop_tutorial_watch)
    hooks_installed = true
end

-- Clear stock tutorial ownership once the arena's local player is ready.
-- This does not change story tutorial scripts or grant upgrades.
function ModeUI.cleanup(context)
    if not isolated_mode() then return end
    ModeUI.setup()
    local gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
    local instance = gameplay:GetGameInstance(context)
    assert(Native.valid(instance), 'Tutorial cleanup requires a live game instance')
    for _, class_name in ipairs(hint_classes) do
        for _, hint in ipairs(FindAllOf(class_name) or {}) do
            if Native.valid(hint) and Native.same(gameplay:GetGameInstance(hint), instance) then
                hint:Cleanup()
            end
        end
    end
    -- Close tutorial-only activatables through their native lifecycle. That
    -- releases their menu input/pause ownership and runs the flow close delegates;
    -- removing visuals or setting GameOnly would leave those owners alive.
    stop_tutorial_watch()
    for _, class_name in ipairs(tutorial_widget_classes) do
        for _, widget in ipairs(FindAllOf(class_name) or {}) do
            if Native.valid(widget) and Native.same(gameplay:GetGameInstance(widget), instance)
                and widget:IsActivated() then
                dismiss_tutorial(widget)
            end
        end
    end
    for _, guide in ipairs(FindAllOf('PBZForceGuideWidget') or {}) do
        if Native.valid(guide) and Native.same(gameplay:GetGameInstance(guide), instance)
            and guide:IsGuideActive() then
            guide:EndForceGuide(false)
            guide:RemoveFromParent()
        end
    end
    instance:EndTutorial()
    local router = Native.subsystem(context, '/Script/ProjectPBZ.PBZUIActionRouterBase')
    router:CompleteTutorialInputPreProcesser()
    local scope = {gameplay = gameplay, instance = instance}
    tutorial_scope = scope
    -- Pooled CommonUI pages may activate long after creation. Inspect the
    -- router, not all UObjects, and never dismiss a non-tutorial page.
    scope.timer = LoopInGameThreadWithDelay(50, function()
        if not Native.valid(router) then stop_tutorial_watch(); return end
        local widget = router:GetActiveWidget()
        if Native.valid(widget) and tutorial_widget_set[Native.name(widget:GetClass():GetFName())]
            and widget:IsActivated() then dismiss_tutorial(widget) end
    end)
end

return ModeUI
