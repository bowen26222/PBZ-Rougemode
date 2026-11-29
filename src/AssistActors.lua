local Native = require('Native')
local Battle = require('Battle')
local Rng = require('Rng')
local Fixed = require('FixedUpgrades')
local AssistActors = {}
AssistActors.__index = AssistActors

local function live(member)
    return member and not member.dead and Native.valid(member.pawn) and member.pawn:IsAlive()
end

local function hatred(pawn, target)
    local manager = pawn['Get SGame Hatred Manager Component'](pawn)
    assert(Native.valid(manager), 'Native ally hatred manager is unavailable')
    -- UE4SS writes the reflected Succeed out bool into a Lua table, not a scalar.
    -- Native admission policy still owns rejection.
    manager:AddActorToHatredList(target, {})
end

function AssistActors.new(battle)
    local self = setmetatable({battle = battle, formations = {}, groups = {}, serial = 0}, AssistActors)
    battle.assist_actors = self
    return self
end

function AssistActors:register_group(context, group)
    self.groups[group:GetAddress()] = context
end

function AssistActors:owner(pawn)
    if not Native.valid(pawn) or not Native.valid(pawn.MobGroup) then return nil end
    return self.groups[pawn.MobGroup:GetAddress()]
end

function AssistActors:pair(ally, enemy)
    if not live(ally) or not live(enemy) or not Native.valid(ally.faction) then return end
    ally.faction:SetFactionRelationOverride(enemy.pawn, 2, true)
    hatred(enemy.pawn, ally.pawn)
    hatred(ally.pawn, enemy.pawn)
end

function AssistActors:admit_enemy(enemy)
    for _, formation in ipairs(self.formations) do
        for _, ally in ipairs(formation.battle.spawned) do self:pair(ally, enemy) end
    end
end

function AssistActors:activate_member(context, member)
    local pawn, player = member.pawn, self.battle.player
    -- Actor-only UI scope, not CharacterType.NPC/Summons gameplay tags. Set it
    -- before native faction notifications can reclassify an existing boss bar.
    local bar_tag = FName('PBZRogue.AllyHealthBar')
    if not pawn:ActorHasTag(bar_tag) then
        local tags = Native.array(pawn.Tags)
        tags[#tags + 1] = bar_tag
        pawn.Tags = tags
    end
    member.faction:SetFaction({TagName = FName('Faction.Player')})
    member.faction:SetFactionRelationOverride(player, 0, true)
    for _, formation in ipairs(self.formations) do
        for _, other in ipairs(formation.battle.spawned) do
            if other ~= member and live(other) then member.faction:SetFactionRelationOverride(other.pawn, 0, true) end
        end
    end
    assert(context.factions:GetFactionRelation(player, pawn) == 0
        and context.factions:GetFactionRelation(pawn, player) == 0, 'Native ally is not friendly to the player')
    -- Conversion clears any target chosen during native initialization. Root actors
    -- are NOT tagged CharacterType.Summons: that would disable their summon abilities.
    context.ai_library:ForceOffCombat(pawn, player)
    context.ai_library:ActivateAI(pawn, player)
    for _, enemy in ipairs(self.battle.spawned) do self:pair(member, enemy) end
    member.assist_target = nil
    -- Native creation is normally deferred until combat/damage/lock-on. Its
    -- guarded lazy-widget path owns Init and cancellation of the waiting tasks.
    -- Battle calls this admission once for roots, summons and replacement bodies;
    -- do not recreate/rebind the widget during floor-level/resource updates.
    if not member.assist_healthbar_requested then
        pawn:EnsureInitHpBar()
        member.assist_healthbar_requested = true
    end
end

function AssistActors:engage(context, member)
    if not live(member) or not member.combat_ready then return end
    if live(member.assist_target) then return end
    local nearest, best
    local location = member.pawn:K2_GetActorLocation()
    for _, enemy in ipairs(self.battle.spawned) do
        if live(enemy) then
            local point = enemy.pawn:K2_GetActorLocation()
            local distance = (point.X - location.X)^2 + (point.Y - location.Y)^2 + (point.Z - location.Z)^2
            if not best or distance < best then nearest, best = enemy, distance end
        end
    end
    if nearest then
        self:pair(member, nearest)
        context.ai_library:ForceIntoCombat(member.pawn, nearest.pawn, self.battle.player)
        member.assist_target = nearest
    elseif member.assist_target then
        context.ai_library:ForceOffCombat(member.pawn, self.battle.player)
        member.assist_target = nil
    end
end

function AssistActors:recruit(enemy, level, on_created)
    assert(not self.destroyed and type(level) == 'number' and level >= 1 and level % 1 == 0,
        'Invalid ally recruitment')
    self.serial = self.serial + 1
    local seed = (self.battle.seed % 2147483646 + self.serial * 130363) % 2147483646
    local context = Battle.new(self.battle.player, self.battle.config, Rng.new(seed), self.battle.origin,
        self.battle.seed, self)
    local formation = {enemy = enemy, level = level, battle = context}
    self.formations[#self.formations + 1] = formation
    if on_created then on_created(formation) end
    local ok, message = xpcall(function()
        context.assist_level = level
        context:preload()
        -- A one-entry custom plan reuses ALL existing native formation adapters:
        -- HuaShan troops, XiaoXue shared pools/spawner, flame-lion poles and phases.
        context:set_custom_waves({boss = {enemy}})
        context:start(1, 3)
    end, debug.traceback)
    if not ok then
        if not on_created then self:remove(formation) end
        error(message)
    end
    return formation
end

function AssistActors:rest()
    if self.destroyed then return end
    for _, formation in ipairs(self.formations) do
        local context = formation.battle
        for _, member in ipairs(context.spawned) do
            if Native.valid(member.pawn) then
                if live(member) then context.ai_library:ForceOffCombat(member.pawn, self.battle.player) end
                member.assist_target = nil
                if Native.valid(member.faction) then
                    for _, enemy in ipairs(self.battle.spawned) do
                        if Native.valid(enemy.pawn) then
                            member.faction:ClearFactionRelationOverride(enemy.pawn)
                            if Native.valid(enemy.faction) then enemy.faction:ClearFactionRelationOverride(member.pawn) end
                        end
                    end
                end
            end
        end
    end
end

function AssistActors:remove(formation, world_ended)
    local context = formation.battle
    if not world_ended then
        for _, member in ipairs(context.spawned) do
            if Native.valid(member.pawn) and Native.valid(member.faction) then
                for _, enemy in ipairs(self.battle.spawned) do
                    if Native.valid(enemy.pawn) and Native.valid(enemy.faction) then
                        enemy.faction:ClearFactionRelationOverride(member.pawn)
                        member.faction:ClearFactionRelationOverride(enemy.pawn)
                    end
                end
                for _, other in ipairs(self.formations) do
                    if other ~= formation then
                        for _, ally in ipairs(other.battle.spawned) do
                            if Native.valid(ally.pawn) and Native.valid(ally.faction) then
                                ally.faction:ClearFactionRelationOverride(member.pawn)
                                member.faction:ClearFactionRelationOverride(ally.pawn)
                            end
                        end
                    end
                end
            end
        end
    end
    for address, owner in pairs(self.groups) do if owner == context then self.groups[address] = nil end end
    context:destroy(world_ended)
    for index, candidate in ipairs(self.formations) do
        if candidate == formation then table.remove(self.formations, index); break end
    end
end

function AssistActors:update()
    if self.destroyed then return end
    for index = #self.formations, 1, -1 do
        local formation = self.formations[index]
        local context = formation.battle
        if context:update_assist() == 0 then
            self:remove(formation)
        else
            for _, member in ipairs(context.spawned) do
                if self.battle.active then self:engage(context, member) end
            end
        end
    end
end

local function surviving_root(member)
    if live(member) then return member.pawn end
    if not Native.valid(member.group) or not Native.valid(member.spawn_spawner) then return nil end
    for _, pawn in ipairs(Native.array(member.group:GetAliveMemberPawns())) do
        if Native.valid(pawn) and not Native.same(pawn, member.pawn) and pawn:IsAlive()
            and Native.same(pawn:GetAISpawner(), member.spawn_spawner) then return pawn end
    end
end

function AssistActors:snapshot()
    local result = {serial = self.serial, formations = {}}
    for _, formation in ipairs(self.formations) do
        local slots, any_alive = {}, false
        for _, member in ipairs(formation.battle.spawned) do
            if member.spawn_slot then
                local pawn = surviving_root(member)
                local alive = pawn ~= nil
                slots[member.spawn_slot] = {alive = alive,
                    health = alive and Native.health(pawn) or 0, id = member.id}
                any_alive = any_alive or alive
            end
        end
        if any_alive then
            result.formations[#result.formations + 1] = {id = formation.enemy.id, level = formation.level, slots = slots}
        end
    end
    return result
end

function AssistActors:restore(saved, catalog)
    assert(type(saved) == 'table' and type(saved.formations) == 'table'
        and type(saved.serial) == 'number' and saved.serial >= 0 and saved.serial % 1 == 0, 'Invalid saved allies')
    assert(#self.formations == 0, 'Cannot restore allies over a live formation')
    for _, entry in ipairs(saved.formations) do
        local enemy = assert(catalog[entry.id], 'Saved ally is no longer enabled')
        assert(type(entry.slots) == 'table' and #entry.slots > 0, 'Missing saved ally formation')
        local formation = self:recruit(enemy, entry.level)
        local restored = 0
        for _, member in ipairs(formation.battle.spawned) do
            if member.spawn_slot then
                local slot = assert(entry.slots[member.spawn_slot], 'Incomplete saved ally formation')
                assert(slot.id == member.id and type(slot.alive) == 'boolean' and type(slot.health) == 'number'
                    and slot.health >= 0 and slot.health < math.huge and (slot.alive or slot.health == 0),
                    'Invalid saved ally health')
                -- Native GAS modification, never raw FGameplayAttributeData writes.
                -- Zero health drives the original death/group accounting for fallen troops.
                Fixed.restore_resources(member.pawn, {{name = 'Health', current = slot.health}})
                restored = restored + 1
            end
        end
        assert(restored == #entry.slots, 'Saved ally formation changed')
    end
    self.serial = saved.serial
end

function AssistActors:destroy(world_ended)
    if self.destroyed then return end
    for index = #self.formations, 1, -1 do self:remove(self.formations[index], world_ended) end
    self.destroyed = true
    self.battle.assist_actors = nil
end

return AssistActors
