local Json = require('Json')
local Locale = require('Locale')
local MonsterTuning = require('MonsterTuning')
local SpawnCounts = require('SpawnCounts')
local Settings = {}
Settings.__index = Settings

local function copy(value) return Json.decode(Json.encode(value)) end
local function exists(path)
    local file = io.open(path, 'rb')
    if not file then return false end
    file:close()
    return true
end
local function number(value, minimum, maximum, name, whole)
    assert(type(value) == 'number' and value >= minimum and value <= maximum
        and (not whole or value % 1 == 0), 'Invalid GM setting: ' .. name)
    return value
end
local function first_enemy(config, pool)
    for _, enemy in ipairs(config.enemy_pools[pool]) do
        if enemy.enabled ~= false and enemy.firstFloor <= 1 then return enemy.id end
    end
    error('No opening GM candidate in ' .. pool)
end

function Settings.new(config, normalize_scenario)
    local root = assert(os.getenv('LOCALAPPDATA'), 'LOCALAPPDATA is unavailable'):gsub('\\', '/')
    -- The expanded path is ANSI and cannot be shown as UTF-8 text; display the
    -- environment token so a non-ASCII account name does not render as mojibake.
    return setmetatable({path = root .. '/PBZRogue/gm-settings.json',
        display = '%LOCALAPPDATA%\\PBZRogue\\gm-settings.json', config = config,
        normalize_scenario = normalize_scenario}, Settings)
end

function Settings:defaults()
    local mob, boss = first_enemy(self.config, 'mobs'), first_enemy(self.config, 'bosses')
    local weights = copy(self.config.shop.weights)
    weights.assists = copy(self.config.assists.poolWeights)
    return {schema = 1, activePage = 1,
        scenario = {floor = 1, start = 'wave1',
            mobs = {{enemies = {{id = mob, count = 1}}}, {enemies = {{id = mob, count = 1}}}},
            boss = {enemies = {{id = boss, count = 1}}}, shop = {weights = weights}},
        controls = {}, equipment = {kind = 'weapons', item = '', slot = 1, level = 1, soul = false},
        amount = 1000, multipliers = MonsterTuning.defaults(), spawnCounts = SpawnCounts.defaults()}
end

function Settings:validate(draft)
    assert(type(draft) == 'table' and draft.schema == 1, 'Invalid GM settings schema')
    number(draft.activePage, 1, 2, 'activePage', true)
    self.normalize_scenario(self.config, draft.scenario)
    assert(type(draft.controls) == 'table', 'Missing GM character settings')
    local keys = {health = true, maxHealth = true, attack = true, shachi = true, lockHealth = true}
    for key, value in pairs(draft.controls) do
        assert(keys[key], 'Unknown GM character setting: ' .. tostring(key))
        if key == 'lockHealth' then
            assert(type(value) == 'boolean', 'lockHealth must be boolean')
        else
            number(value, key == 'shachi' and 0 or 1, 1000000, key)
        end
    end
    local equipment = draft.equipment
    assert(type(equipment) == 'table' and ({weapons = true, shadow = true, accessory = true, medicine = true})[equipment.kind],
        'Invalid GM equipment kind')
    assert(type(equipment.item) == 'string' and #equipment.item <= 256, 'Invalid GM equipment ID')
    number(equipment.slot, 1, 100, 'equipment.slot', true)
    number(equipment.level, 0, 1000000, 'equipment.level', true)
    assert(type(equipment.soul) == 'boolean', 'equipment.soul must be boolean')
    number(draft.amount, 1, 2000000000, 'amount', true)
    -- Spawn-count ranges are intentionally stored as entered: a non-numeric or
    -- out-of-range interval is allowed to save and falls back to the economy
    -- table when the next wave is generated.
    local count_defaults, counts = SpawnCounts.defaults(), {}
    for _, pool in ipairs({'mobs', 'bosses'}) do
        local entry = draft.spawnCounts and draft.spawnCounts[pool] or count_defaults[pool]
        assert(type(entry) == 'table' and type(entry.enabled) == 'boolean',
            'Invalid GM spawn-count setting: ' .. pool)
        for _, key in ipairs({'minimum', 'maximum'}) do
            local value = entry[key]
            assert(value == nil or type(value) == 'number' or type(value) == 'string',
                'Invalid GM spawn-count value: ' .. pool .. '.' .. key)
        end
        counts[pool] = {enabled = entry.enabled, minimum = entry.minimum, maximum = entry.maximum}
    end
    local normalized = copy(draft)
    normalized.multipliers = MonsterTuning.normalize(draft.multipliers)
    normalized.spawnCounts = counts
    return normalized
end

function Settings:load()
    -- Recover only our interrupted rename transaction, never a run checkpoint.
    local previous = self.path .. '.previous'
    if not exists(self.path) and exists(previous) then assert(os.rename(previous, self.path)) end
    if not exists(self.path) then return self:defaults() end
    local file = assert(io.open(self.path, 'rb'), 'Cannot open GM settings: ' .. self.path)
    local text = file:read('*a')
    file:close()
    return self:validate(Json.decode(text))
end

function Settings:save(draft)
    local normalized = self:validate(draft)
    local temporary, previous = self.path .. '.tmp', self.path .. '.previous'
    local file = assert(io.open(temporary, 'wb'), 'Cannot write GM settings: ' .. temporary)
    local ok, message = file:write(Json.encode(normalized))
    local flushed, flush_error = file:flush()
    local closed, close_error = file:close()
    assert(ok and flushed and closed, message or flush_error or close_error)
    if exists(previous) then assert(os.remove(previous)) end
    local had_file = exists(self.path)
    if had_file then assert(os.rename(self.path, previous)) end
    local replaced, replace_error = os.rename(temporary, self.path)
    if not replaced then
        if had_file then assert(os.rename(previous, self.path), 'Cannot restore previous GM settings') end
        error(replace_error)
    end
    if had_file then assert(os.remove(previous)) end
    return normalized, Locale.text('GM 设置已保存（独立配置）', 'GM settings saved to the independent configuration')
end

return Settings
