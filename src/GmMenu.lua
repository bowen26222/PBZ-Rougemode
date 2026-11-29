local Native = require('Native')
local Locale = require('Locale')
local Json = require('Json')
local Settings = require('GmSettings')
local MonsterTuning = require('MonsterTuning')
local SpawnCounts = require('SpawnCounts')
local Menu = {}
local current, requested
local phases = {ready = true, rest = true, bell = true, shop = true, skills = true, between = true, combat = true}

-- Hotkey callback does not touch Unreal objects or dispatch gameplay. The
-- existing synchronous GM tick owns every UI and gameplay operation.
RegisterKeyBind(Key.F6, function() requested = true end)

local function copy(value) return Json.decode(Json.encode(value)) end
local function destroy(world_ended)
    local state = current
    current = nil
    if state and state.ui then state.ui:destroy(world_ended) end
end
RegisterLoadMapPreHook(function() requested = nil; destroy(true) end)

local function enemy_catalog(config)
    local result = {mobs = {}, bosses = {}}
    local English = require('EnglishNames')
    for _, pool in ipairs({'mobs', 'bosses'}) do
        for _, enemy in ipairs(config.enemy_pools[pool]) do
            local name_en
            if enemy.nameKey then
                name_en = English.get(enemy.nameKey)
            else
                assert(enemy.catalogSource == 'asset_variant' and type(enemy.variant) == 'string',
                    'GM enemy has neither a localization key nor an asset variant: ' .. enemy.id)
                name_en = 'Asset: ' .. enemy.variant
            end
            result[pool][#result[pool] + 1] = {id = enemy.id, name = enemy.name,
                nameEn = name_en, disabled = enemy.enabled == false}
        end
    end
    return result
end
local function recent_log(run)
    local file = io.open(run.directory .. '/../../UE4SS.log', 'rb')
    if not file then return Locale.text('游戏日志暂不可读', 'Game log is unavailable') end
    local size = file:seek('end')
    file:seek('set', math.max(0, size - 65536))
    local text = file:read('*a')
    file:close()
    local lines = {}
    for line in text:gmatch('[^\r\n]+') do
        if line:find('[PBZRogue]', 1, true) then lines[#lines + 1] = line end
    end
    return table.concat(lines, '\n', math.max(1, #lines - 39))
end


local function initialize(run, gm)
    if current and current.run == run then return current end
    destroy(false)
    local store = Settings.new(run.config, gm.normalize)
    local settings = store:load()
    MonsterTuning.configure(settings.multipliers)
    SpawnCounts.configure(settings.spawnCounts)
    local state = {run = run, store = store, settings = settings}
    current = state
    return state
end

local function ensure_ui(state, gm)
    if state.ui then return state.ui end
    local function save(draft)
        local ok, value, message = pcall(state.store.save, state.store, draft)
        if not ok then return false, tostring(value) end
        state.settings = value
        MonsterTuning.configure(value.multipliers)
        local previous = SpawnCounts.version()
        SpawnCounts.configure(value.spawnCounts)
        if SpawnCounts.version() ~= previous and state.run.battle then
            -- The HUD and the next boss wave must rebuild their cached plan.
            state.run.battle.boss_plan = nil
        end
        return true, message
    end
    state.ui = require('GmUI').new(state.run, {
        model = function()
            return {draft = copy(state.settings), defaults = state.store:defaults(),
                state = gm.snapshot(state.run), log = recent_log(state.run),
                enemies = enemy_catalog(state.run.config), path = state.store.display}
        end,
        save = save,
        execute = function(action, payload, draft)
            local saved, message = save(draft)
            if not saved then return false, message end
            if action == 'multipliers' then
                return true, Locale.text('倍率已保存，仅对后续新生成的敌人生效',
                    'Multipliers saved; they affect newly spawned enemies only')
            end
            if action == 'counts' then
                if state.run.battle then state.run.battle.boss_plan = nil end
                pcall(state.run.update_hud, state.run)
                local invalid = false
                for _, pool in ipairs({'mobs', 'bosses'}) do
                    local entry = state.settings.spawnCounts[pool]
                    if entry.enabled and not SpawnCounts.valid(pool, entry) then invalid = true end
                end
                return true, invalid
                    and Locale.text('数量区间无效，后续波次将回退到表格默认',
                        'Invalid count range; future waves will use the table default')
                    or Locale.text('刷新数量已保存，仅对后续新生成的波次生效',
                        'Spawn counts saved; they affect future waves only')
            end
            return gm.execute(state.run, action, payload)
        end
    })
    return state.ui
end

function Menu.close(run)
    if current and current.run == run and current.ui and current.ui:is_open() then current.ui:close() end
end

function Menu.tick(run, gm)
    local state = initialize(run, gm)
    local ready = phases[run.phase] and Native.valid(run.player) and run.ui ~= nil
    if state.ui and state.ui:is_open() and not ready then state.ui:close() end
    if requested then
        requested = nil
        if state.ui and state.ui:is_open() then
            state.ui:close()
        elseif ready then
            local opened, message = ensure_ui(state, gm):open()
            assert(opened, message)
        else
            print('[PBZRogue] ' .. Locale.text('F6：当前阶段尚不能打开 GM 菜单',
                'F6: the GM menu is unavailable in this phase') .. '\n')
        end
    end
    if state.ui and state.ui:is_open() then state.ui:tick() end
end

return Menu
