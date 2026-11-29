local Native = require('Native')
local Tuning = {}
local names = {'health', 'shachi', 'attack', 'shachiDepletion'}
local selected = false
local bindings = {}
local depletionNames = {
    'TakenReductionMultiplier_ImpactShachi',
    'TakenReductionMultiplier_ReflectShachi',
    'TakenReductionMultiplier_DefenceShachi',
}

function Tuning.defaults()
    return {health = 1, shachi = 1, attack = 1, shachiDepletion = 1}
end

function Tuning.normalize(values)
    assert(values == nil or type(values) == 'table', 'Monster multipliers must be an object')
    local result = Tuning.defaults()
    for _, name in ipairs(names) do
        local value = values and values[name]
        if value ~= nil then
            assert(type(value) == 'number' and value == value and value >= 0.01 and value <= 100,
                'Monster multiplier ' .. name .. ' must be a finite number from 0.01 to 100')
            result[name] = value
        end
    end
    return result
end

function Tuning.configure(values)
    local normalized = Tuning.normalize(values)
    selected = normalized.health ~= 1 or normalized.shachi ~= 1 or normalized.attack ~= 1
        or normalized.shachiDepletion ~= 1
    selected = selected and normalized or false
end

function Tuning.current()
    if not selected then return Tuning.defaults() end
    return {health = selected.health, shachi = selected.shachi, attack = selected.attack,
        shachiDepletion = selected.shachiDepletion}
end

function Tuning.capture(battle, member)
    if member.monster_tuning ~= nil then return end
    -- configure replaces (never mutates) this private table. The false sentinel
    -- also freezes a default spawn without allocating a per-actor settings table.
    member.monster_tuning = not battle.assist_owner and selected or false
end

function Tuning.reserve_pool(battle, group)
    if battle.assist_owner then return end
    battle.monster_pool_tuning = battle.monster_pool_tuning or {}
    local address = group:GetAddress()
    if battle.monster_pool_tuning[address] == nil then
        battle.monster_pool_tuning[address] = selected
    end
end

-- PDA_ActorConfig.GetDefaultAttributes computes a FRESH map from GetCombatLevel,
-- actor curves, global modifiers and difficulty. Its post-hook is the final
-- initialization boundary, before native GAS installs the values. In particular,
-- AIScript_PBZSharedHealthPool reads this same map (not the pawn's current GAS
-- values), then derives/caches member health from pool max * SelfHealthRatio.
-- Scaling that native map preserves the pool's own initialization and respawn
-- machinery; scaling the later bodies would multiply inherited health twice.
function Tuning.initialize(battle, member, nativeMap)
    if battle.assist_owner then return end
    Tuning.capture(battle, member)
    local snapshot = member.monster_tuning
    local resources = snapshot
    local pools = battle.monster_pool_tuning
    if pools and Native.valid(member.group) and pools[member.group:GetAddress()] ~= nil then
        resources = pools[member.group:GetAddress()]
    end
    local health, shachi = resources and resources.health or 1, resources and resources.shachi or 1
    local attack = snapshot and snapshot.attack or 1
    if health == 1 and shachi == 1 and attack == 1 then return end
    local foundHealth, foundShachi, foundAttack = health == 1, shachi == 1, attack == 1
    nativeMap:ForEach(function(key, value)
        local name = Native.name(key:get().AttributeName)
        local multiplier
        if name == 'Health' or name == 'Health_Max' then multiplier = health
        elseif name == 'Shachi' or name == 'Shachi_Max' then multiplier = shachi
        elseif name == 'Attack' then multiplier = attack end
        if multiplier and multiplier ~= 1 then
            local before = value:get()
            assert(type(before) == 'number' and before == before and math.abs(before) < math.huge,
                'Native monster attribute is not finite: ' .. name)
            -- Retain the real FGameplayAttribute key. Only this native call's
            -- float output changes, never the config object or its CDO.
            local target = before * multiplier
            value:set(target)
            assert(math.abs(value:get() - target) <= math.max(0.001, math.abs(target) * 0.00001),
                'Native monster attribute output map was not writable: ' .. name)
        end
        foundHealth = foundHealth or name == 'Health_Max'
        foundShachi = foundShachi or name == 'Shachi_Max'
        foundAttack = foundAttack or name == 'Attack'
    end)
    assert(foundHealth and foundShachi and foundAttack,
        'Native monster initialization map is missing Health_Max, Shachi_Max or Attack')
end

local function attribute(name)
    local binding = bindings[name]
    if binding then return binding.attribute end
    local asset = 'GE_MA_' .. name .. '_1_Override'
    local effect = Native.load_object('/PBZCombatAsset/Config/AttributesModifyEffect/' .. asset .. '.' .. asset)
    local modifiers = Native.array(effect.Modifiers)
    assert(effect.DurationPolicy == 0 and #modifiers == 1,
        'Monster tuning requires a single-attribute instant native effect: ' .. name)
    local modifier = modifiers[1]
    local field = modifier.Attribute
    assert(type(field) == 'userdata' and field:type() == 'UScriptStruct' and field:IsValid()
        and Native.name(field.AttributeName) == name and modifier.ModifierOp == 3,
        'Monster tuning attribute must retain its native FieldPath: ' .. name)
    bindings[name] = {effect = effect, attribute = field}
    return field
end

function Tuning.apply(battle, member)
    if battle.assist_owner or member.monster_tuning_applied then return end
    Tuning.capture(battle, member)
    local snapshot = member.monster_tuning
    if not snapshot or snapshot.shachiDepletion == 1 then
        member.monster_tuning_applied = true
        return
    end
    -- These are TARGET-side received-damage coefficients, not ShachiAttack
    -- (outgoing attack power). Native MoYuan/LongZhu resistance effects multiply
    -- these same fields. Multiplying the base through an instant GAS effect
    -- preserves active reductions, zero/immunity and later phase-effect removal.
    local library = Native.cdo('/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary')
    local component = library:GetAbilitySystemComponent(member.pawn)
    assert(Native.valid(component), 'Monster tuning requires initialized native GAS')
    local utils = Native.cdo('/Script/SGameAttributes.Default__AttributeUtils')
    for _, name in ipairs(depletionNames) do
        local field = attribute(name)
        assert(Native.valid(component:GetAttributeSet(field.AttributeOwner)),
            'Monster tuning requires initialized native attributes: ' .. name)
        utils:ModifyCharacterAttributeValue(member.pawn, field, 1, snapshot.shachiDepletion)
    end
    member.monster_tuning_applied = true
end

return Tuning
