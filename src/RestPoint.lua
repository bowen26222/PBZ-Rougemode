local Native = require('Native')
local Locale = require('Locale')
local BellMenu = require('BellMenu')
local RestPoint = {}
RestPoint.__index = RestPoint

local bell_class = '/Game/PBZContent/Blueprint/Item/BP_MelodiousBell.BP_MelodiousBell_C'
local active, interact_hook, arrival_hook, menu_notify
local page_class = BellMenu.page_class

local function is_bell_page(page)
    return Native.valid(page) and page:IsA(page_class)
end

local function menu_belongs_to(page, actor)
    -- UE4SS exposes OwnerBell as FWeakObjectPtr, not as the resolved UObject.
    return is_bell_page(page) and Native.same(page.OwnerBell:Get(), actor)
end

local function cleanup(errors, action)
    local ok, message = xpcall(action, debug.traceback)
    if not ok then errors[#errors + 1] = message end
    return ok
end

local function install_hooks()
    -- StartInteract reads CurrentInteractActor inside its native body. Suppress
    -- that one dispatch, not the overlap/prompt or any other checkpoint.
    if not interact_hook then
        interact_hook = RegisterHook('/Script/ProjectPBZ.PBZInteractComponent:StartInteract', function(ctx)
            local self, component = active, ctx:get()
            if not self or not Native.same(component, self.interact)
                or not Native.same(component.CurrentInteractActor, self.actor) then return end
            component.CurrentInteractActor = nil
            self.held = true
        end, function(ctx)
            local self, component = active, ctx:get()
            if not self or not self.held or not Native.same(component, self.interact) then return end
            self.held = nil
            if Native.valid(component.CurrentInteractActor) or not Native.valid(self.actor) then return end
            component.CurrentInteractActor = self.actor
            if not self.stage and self.callbacks.can_interact() then self.stage = 'requested' end
        end)
    end
    if not arrival_hook then
        arrival_hook = RegisterHook(bell_class .. ':AddWrapTarget', function(ctx)
            if active and active.stage == 'moving' and Native.same(ctx:get(), active.actor) then
                active.stage = 'arrived'
            end
        end)
    end
    if not menu_notify then
        NotifyOnNewObject(page_class, function(page)
            local self = active
            if not self or not self.page_gates or self.menu_error then return end
            -- The loader's game-thread construction post-hook runs before
            -- CreateWidget assigns its player or initializes/takes its Slate.
            local ok, message = xpcall(self._gate_page, debug.traceback, self, page)
            if not ok then self.menu_error = message end
        end)
        menu_notify = true
    end
end

local function destroy_after_error(self, message)
    local ok, cleanup_error = pcall(self.destroy, self)
    if not ok then message = message .. Locale.text('\n铃铛清理失败: ', '\nBell cleanup failed: ') .. tostring(cleanup_error) end
    return message
end

function RestPoint.new(player, controller, origin, callbacks)
    assert(Native.valid(player) and Native.valid(controller), Locale.text('铃铛需要有效玩家和控制器', 'The bell requires a valid player and controller'))
    assert(type(callbacks) == 'table', Locale.text('铃铛需要原生菜单回调', 'The bell requires native menu callbacks'))
    for _, name in ipairs({'entered', 'closed', 'shop', 'skills', 'next', 'restart', 'error', 'can_interact'}) do
        assert(type(callbacks[name]) == 'function', Locale.text('铃铛缺少回调: ', 'Missing bell callback: ') .. name)
    end
    return setmetatable({player = player, controller = controller, callbacks = callbacks,
        origin = {X = origin.X, Y = origin.Y, Z = origin.Z}}, RestPoint)
end

function RestPoint:_release_move()
    local move = self.move
    self.move = nil
    if not Native.valid(move) then return end
    move.OnSuccess:Remove(self.actor, FName('AddWrapTarget'))
    move:EndTask()
    Native.release(move)
end

function RestPoint:_approach()
    local bell, player = self.actor, self.player
    bell['Interact With'] = player
    bell:EnableTick(true)
    local walk, pos, face = {}, {}, {}
    bell:GetMoveToTarget({}, {}, walk, {}, {}, {})
    if not bell.InteractRegionComp:GetNearestApproachTransform(player:K2_GetActorLocation(),
        bell:GetBellTouchLocation(), pos, face) then self.stage = nil; return end
    local move = Native.cdo('/Script/ProjectPBZ.Default__GameplayTask_MoveToInteractPoint'):
        MoveToInteractPoint(player, pos, true, face, FName('Interaction'), true, false, bell,
            walk.WalkDistance, bell.ApproachStrafeDistance, bell.ApproachStopRadius,
            bell.ApproachBeforeStopDistance, bell.ApproachSpeed, bell.ArrivalSettleDelay)
    assert(Native.valid(move), 'Could not create the native bell approach task')
    self.move = Native.retain(move)
    self.stage, self.started = 'moving', self.gameplay:GetTimeSeconds(player)
    move.OnSuccess:Add(bell, FName('AddWrapTarget'))
    move:ReadyForActivation()
end

local function strike(bell)
    -- BP_MelodiousBell.AddImpulse also restores the story backpack.
    local mesh, bone = bell.BellAnimMesh, FName('Bone005')
    mesh:SetCollisionEnabled(3)
    mesh:SetSimulatePhysics(true)
    Native.cdo('/Script/ProjectPBZ.Default__PBZBlueprintFunctionLibrary'):EnableSimulatePhysicsBelowBoneIndex(mesh, 2)
    local d, force = bell:GetClampedSwingDirection(), bell.Force
    mesh:AddImpulseAtLocation({X=d.X*force, Y=d.Y*force, Z=d.Z*force}, mesh:GetSocketLocation(bone), bone)
end

function RestPoint:spawn()
    assert(not Native.valid(self.actor), Locale.text('楼层铃铛已经存在', 'A bell already exists on this floor'))
    assert(not active, 'Another run owns the native bell interaction')
    self.gameplay = Native.cdo('/Script/Engine.Default__GameplayStatics')
    self.ui_library = Native.cdo('/Script/CommonGame.Default__CommonUIExtensions')
    self.instance = self.gameplay:GetGameInstance(self.player)
    self.world = self.player:GetWorld()
    self.router = Native.subsystem(self.controller, '/Script/ProjectPBZ.PBZUIActionRouterBase')
    self.page_default = Native.load_class(page_class):GetCDO()
    self.interact = Native.cdo('/Script/ProjectPBZ.Default__PBZInteractComponent'):GetInteractComponent(self.player)
    assert(Native.valid(self.interact), Locale.text('原生玩家交互组件不可用', 'The native player interaction component is unavailable'))
    local hit, origin = {}, self.origin
    local color = {R = 0, G = 0, B = 0, A = 0}
    local found = Native.cdo('/Script/Engine.Default__KismetSystemLibrary'):LineTraceSingle(self.player,
        {X = origin.X, Y = origin.Y, Z = origin.Z + 400},
        {X = origin.X, Y = origin.Y, Z = origin.Z - 2000}, 0, false, {self.player}, 0, hit, true, color, color, 0)
    assert(found and hit.bBlockingHit, Locale.text('中央铃铛没有找到实际地面', 'No solid ground was found for the central bell'))
    self.location = {X = hit.ImpactPoint.X, Y = hit.ImpactPoint.Y, Z = hit.ImpactPoint.Z + 2}
    local transform = {Translation = self.location, Rotation = {X = 0, Y = 0, Z = 0, W = 1},
        Scale3D = {X = 1, Y = 1, Z = 1}}
    local spawn = Native.cdo('/Script/SGameAI.Default__SGameAIFunctionLibrary')
    self.actor = spawn:SpawnActorDeferred(self.player, Native.load_class(bell_class), transform, 2)
    assert(Native.valid(self.actor), Locale.text('中央原生铃铛创建失败', 'Failed to create the central native bell'))
    local ok, message = xpcall(function()
        install_hooks()
        active = self
        self.actor.bActive = true
        self.actor.BellID = FName('None')
        self.actor.bDisableTeleport = true
        self.actor.bTeleportOnBrokenBellLeave = false
        self.actor.IsFirstSave = false
        self.actor.GameplayEffect = {}
        self.actor.SaveSlotNameArray = {}
        -- Keep PBZSaveComponent alive until native actor teardown completes.
        -- AMelodiousBell::EndPlay calls GetSaveActorID; with BellID=None it
        -- dereferences this component without a null check.
        spawn:FinishActorSpawning(self.actor, transform)
        self.actor:SetActorHiddenInGame(false)
    end, debug.traceback)
    if not ok then error(destroy_after_error(self, message), 0) end
    return self.actor
end

function RestPoint:_gate_page(page)
    if not is_bell_page(page) or Native.same(page, self.page_default) or page:IsActivated() then return end
    local controller = page:GetOwningPlayer()
    if Native.valid(controller) then
        if not Native.same(controller, self.controller) then return end
    else
        -- A new widget has not received its PlayerContext yet. Scope the
        -- constructor gate to this isolated run's world or game instance.
        local outer = page:GetOuter()
        while Native.valid(outer) and not Native.same(outer, self.instance)
            and not Native.same(outer, self.world) and not Native.same(outer, self.controller) do
            outer = outer:GetOuter()
        end
        if not Native.valid(outer) then return end
    end
    local address = page:GetAddress()
    if self.page_gates[address] then return end
    self.page_gates[address] = {page = page, opacity = page:GetRenderOpacity()}
    -- A multiply on the outer widget leaves visibility, focus, and the
    -- shipped child animations alone. Input is suspended until binding.
    page:SetRenderOpacity(0)
end

function RestPoint:_restore_gates(errors, keep_hidden)
    local gates = self.page_gates
    self.page_gates = nil
    for _, gate in pairs(gates or {}) do
        if Native.valid(gate.page) and not Native.same(gate.page, keep_hidden) then
            cleanup(errors, function() gate.page:SetRenderOpacity(gate.opacity) end)
        end
    end
end

function RestPoint:_routed_page()
    if not Native.valid(self.router) then return end
    local page = self.router:GetActiveWidget()
    if is_bell_page(page) and Native.same(page:GetOwningPlayer(), self.controller) then return page end
end

function RestPoint:_menu_frame()
    if self.menu_error then
        local message = self.menu_error
        self.menu_error = nil
        error(message, 0)
    end
    if self.stage == 'menu' then
        if not menu_belongs_to(self.page, self.actor) or not self.page:IsActivated() then
            self:close_menu()
            self.callbacks.closed()
        end
        return
    end
    local page = self:_routed_page()
    if not menu_belongs_to(page, self.actor) or not page:IsActivated() then
        assert(self.gameplay:GetRealTimeSeconds(self.player) - self.started <= 10,
            'Native bell menu did not open within 10 seconds')
        return
    end
    self.page = page
    assert(self.page_gates[page:GetAddress()] and page:GetRenderOpacity() == 0,
        'Native bell menu reached activation outside its presentation gate')
    self.binding = BellMenu.mount(page, self.actor, self.controller, function(action)
        -- Several Slate clicks can arrive before the gameplay tick.
        -- Commit the first choice, not whichever callback ran last.
        if not self.action and (action == 'Closed' or self.callbacks.can_interact()) then self.action = action end
    end)
    local errors = {}
    self:_restore_gates(errors)
    if #errors > 0 then error(table.concat(errors, '\n'), 0) end
    self.stage = 'menu'
    self.callbacks.entered()
    self:_resume_input()
end

function RestPoint:_resume_input()
    if self.input_token then
        self.ui_library:ResumeInputForPlayer(self.controller, self.input_token)
        self.input_token = nil
    end
end

function RestPoint:open_menu()
    assert(active == self and Native.valid(self.actor) and not self.page
        and self.stage ~= 'opening', 'Native bell is unavailable')
    assert(self.callbacks.can_interact(), 'Bell is not available while saving')
    self.stage, self.started = 'opening', self.gameplay:GetRealTimeSeconds(self.player)
    self.input_token = self.ui_library:SuspendInputForPlayer(self.controller, FName('PBZRogueBell'))
    self.page_gates = {}
    -- CommonUI may reuse an instance without constructing a UObject. Arm
    -- only inactive candidates, before calling the native push.
    for _, page in ipairs(FindAllOf('W_BellMenu_C') or {}) do self:_gate_page(page) end
    self.actor:DoInteractNoAnim(false, true, false)
end

function RestPoint:close_menu()
    local page = self.page
    if not Native.valid(page) and self.page_gates then
        page = self:_routed_page()
        if not Native.valid(page) and Native.valid(self.actor) then page = self.actor.BellWidget:Get() end
    end
    self.stage, self.action = nil, nil
    local errors = {}
    local removed = true
    if is_bell_page(page) and Native.same(page:GetOwningPlayer(), self.controller) then
        local owner = page.OwnerBell:Get()
        local gated = self.page_gates and self.page_gates[page:GetAddress()]
        if Native.same(owner, self.actor) or (gated and not Native.valid(owner)) then
            removed = cleanup(errors, function()
                if page:IsActivated() then page:DeactivateWidget() end
                self.ui_library:PopContentFromLayer(page)
            end)
        end
    end
    self:_restore_gates(errors, not removed and page or nil)
    local binding = self.binding
    self.page, self.binding = nil, nil
    if binding then cleanup(errors, function() binding:destroy() end) end
    local montage = self.montage
    self.montage = nil
    if montage and Native.valid(self.player) then cleanup(errors, function() self.player:StopAnimMontage(montage) end) end
    if removed then cleanup(errors, function() self:_resume_input() end) end
    if self.menu_error then errors[#errors + 1] = self.menu_error; self.menu_error = nil end
    if #errors > 0 then error(table.concat(errors, '\n'), 0) end
end

function RestPoint:_tick()
    if not Native.valid(self.actor) then return end
    local stage, bell = self.stage, self.actor
    if not stage then return end
    if stage == 'requested' then
        if self.callbacks.can_interact() then self:_approach() else self.stage = nil end
    elseif stage == 'moving' then
        if self.gameplay:GetTimeSeconds(self.player) - self.started > 10 then
            self.stage = nil
            self:_release_move()
        end
    elseif stage == 'arrived' then
        self:_release_move()
        if not self.callbacks.can_interact() then self.stage = nil; return end
        assert(self.player:PlayAnimMontage(bell.CharacterInteractAnim, 1, FName('None')) > 0, 'Bell montage did not start')
        self.montage = bell.CharacterInteractAnim
        bell:PlayRingSound()
        self.stage, self.started = 'swing', self.gameplay:GetTimeSeconds(self.player)
    elseif stage == 'swing' or stage == 'struck' then
        local elapsed = self.gameplay:GetTimeSeconds(self.player) - self.started
        if stage == 'swing' and elapsed >= 1.2 then strike(bell); self.stage = 'struck' end
        if elapsed >= 3 then
            bell:PlayLoopAnim()
            if self.callbacks.can_interact() then self:open_menu() else self.stage = nil end
        end
    elseif stage == 'menu' then
        local action = self.action
        self.action = nil
        if action == 'Closed' then
            self:close_menu()
            self.callbacks.closed()
        elseif action and menu_belongs_to(self.page, bell) and self.page:IsActivated() and self.callbacks.can_interact() then
            self.callbacks[action:lower()]()
        end
    end
end

function RestPoint:tick()
    local ok, message = xpcall(function() self:_tick() end, debug.traceback)
    if not ok then
        self.callbacks.error(destroy_after_error(self, message))
    end
end

function RestPoint:destroy()
    if self.destroying then return end
    self.destroying = true
    local errors = {}
    if active == self then active = nil end
    self.held = nil
    cleanup(errors, function() self:_release_move() end)
    cleanup(errors, function() self:close_menu() end)
    cleanup(errors, function()
        -- Native deactivation normally does this itself; cover cancellation
        -- during the approach/montage too, without ending another interaction.
        if Native.valid(self.actor) and Native.valid(self.interact)
            and Native.same(self.interact.InteractingActor, self.actor) then
            self.actor:EndSwitchInteract()
        end
    end)
    cleanup(errors, function()
        if Native.valid(self.actor) then self.actor:K2_DestroyActor() end
    end)
    self.actor, self.location, self.page, self.destroying = nil, nil, nil, nil
    if #errors > 0 then error(table.concat(errors, '\n'), 0) end
end

-- EngineTick runs even when CommonUI pauses gameplay. The native push can
-- finish during any frame; the constructor/pool gate is already armed then.
LoopInGameThreadWithDelay(0, function()
    local self = active
    if not self or (self.stage ~= 'opening' and self.stage ~= 'menu') then return end
    local ok, message = xpcall(self._menu_frame, debug.traceback, self)
    if not ok then self.callbacks.error(destroy_after_error(self, message)) end
end)

return RestPoint
