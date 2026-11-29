local Native = require('Native')
-- Observe the native vanish sequence; never drive it or assume a compiled
-- Blueprint entry offset. LatentActionInfo names the continuation at runtime.
local DeathPresentation = {}
DeathPresentation.__index = DeathPresentation
local active, hooks_installed
local npc_path = '/Game/RenewalContent/Prototypes/Character/BP_RenewalNPC.BP_RenewalNPC_C'

function DeathPresentation.new(battle)
    local self = setmetatable({battle = battle, waiting = {}, effects = {},
        mesh_class = Native.load_class('/Script/Engine.SkeletalMeshComponent'),
        socket_interface = Native.load_class('/Script/SGameUtils.SocketComponentHolder'),
        system = Native.cdo('/Script/Engine.Default__KismetSystemLibrary'),
        weapons = Native.cdo('/Script/SGameCombatSystem.Default__WeaponUtils'),
        main_slot = {TagName = FName('Weapon.Slot.Main')}}, DeathPresentation)
    active = self
    if not hooks_installed then
        RegisterHook(npc_path .. ':SetRayTracingOnDied', function(context)
            local owner, pawn = active, context:get()
            local member = owner and Native.valid(pawn) and owner.battle.members[pawn:GetAddress()]
            if member then owner:arm(member); member.await_vanish_delay = not pawn.DisableDeathDissol end
        end)
        RegisterHook('/Script/Engine.KismetSystemLibrary:Delay', function(_, world, _, latent)
            local owner, pawn = active, world:get()
            local member = owner and Native.valid(pawn) and owner.battle.members[pawn:GetAddress()]
            if not member or not member.await_vanish_delay then return end
            local info = latent:get()
            if Native.name(info.ExecutionFunction) == 'ExecuteUbergraph_BP_RenewalNPC' then
                member.vanish_continuation = info.Linkage
                member.await_vanish_delay = nil
            end
        end)
        RegisterHook(npc_path .. ':ExecuteUbergraph_BP_RenewalNPC', function(context, entry)
            local owner, pawn = active, context:get()
            if not owner or not Native.valid(pawn) then return end
            local member = owner.battle.members[pawn:GetAddress()]
            if member and member.vanish_continuation == entry:get() then
                member.vanish_continuation = nil
                local ok, message = xpcall(function() owner:spawn_complete(member) end, debug.traceback)
                if not ok then owner.error = message end
            end
        end)
        hooks_installed = true
    end
    return self
end

function DeathPresentation:arm(member)
    if member.presentation_started then return end
    member.presentation_started = true
    if Native.valid(member.pawn) and not member.pawn.DisableDeathDissol then
        self.waiting[member] = true
    end
end

function DeathPresentation:cancel(member)
    self.waiting[member] = nil
    member.presentation_started, member.await_vanish_delay, member.vanish_continuation = nil, nil, nil
end

function DeathPresentation:watch(component)
    self.effects[component:GetAddress()] = {component = component, asset = component:GetAsset(),
        parent = component:GetAttachParent()}
end

function DeathPresentation:scan(target, asset)
    if not Native.valid(target) or not Native.valid(asset) then return end
    local children = {}
    target:GetChildrenComponents(true, children)
    for _, component in ipairs(Native.array(children)) do
        if Native.valid(component) and component:IsA('/Script/Niagara.NiagaraComponent')
            and Native.same(component:GetAsset(), asset) then
            self:watch(component)
        end
    end
end

function DeathPresentation:spawn_complete(member)
    local pawn = member.pawn
    self:arm(member)
    for _, mesh in ipairs(Native.array(pawn:K2_GetComponentsByClass(self.mesh_class))) do
        self:scan(mesh, pawn.VanishParticle)
    end
    -- Match the native pass, including weapon actors detached from the pawn.
    local weapons = pawn['Character Weapons Component']
    if Native.valid(weapons) then
        for index = 0, weapons:GetSlotWeapons(self.main_slot) - 1 do
            local actors = {}
            self.weapons:GetWeaponActorsByWeaponIndexAndDisplayIndex(pawn, self.main_slot, index, -1, actors)
            for _, actor in ipairs(Native.array(actors)) do
                if Native.valid(actor) and self.system:DoesImplementInterface(actor, self.socket_interface) then
                    self:scan(actor:GetSocketComponent(), pawn.VanishParticleWeapon)
                end
            end
        end
    end
    -- A completed pre-culled/empty spawn pass is valid. An empty scan BEFORE
    -- this callback is not completion: native death/vanish delays still own it.
    self.waiting[member] = nil
end

function DeathPresentation:complete()
    assert(not self.error, self.error)
    for member in pairs(self.waiting) do
        if not Native.valid(member.pawn) then self.waiting[member] = nil end
    end
    for address, effect in pairs(self.effects) do
        local component = effect.component
        if not Native.valid(component) or not component:IsActive()
            or not Native.same(component:GetAsset(), effect.asset)
            or not Native.same(component:GetAttachParent(), effect.parent) then self.effects[address] = nil end
    end
    return next(self.waiting) == nil and next(self.effects) == nil
end

function DeathPresentation:clear()
    self.error = nil
    self.effects, self.waiting = {}, {}
end

function DeathPresentation:destroy()
    self:clear()
    if active == self then active = nil end
end

return DeathPresentation
