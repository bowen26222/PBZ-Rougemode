-- GM-only spawn-count overrides. A range is applied only when it is a valid
-- integer interval for its pool; otherwise the economy table's default range is
-- used. The module is configured from the independent GM settings on every run.
local Rng = require('Rng')
local SpawnCounts = {}
local pools = {'mobs', 'bosses'}
local selected, version, warned = nil, 0, {}

local function copy_entry(value)
    if type(value) ~= 'table' then return {enabled = false} end
    return {enabled = value.enabled == true, minimum = value.minimum, maximum = value.maximum}
end

local function same(left, right)
    for _, pool in ipairs(pools) do
        local a, b = left[pool], right[pool]
        if type(a) ~= 'table' or type(b) ~= 'table'
            or a.enabled ~= b.enabled or a.minimum ~= b.minimum or a.maximum ~= b.maximum then
            return false
        end
    end
    return true
end

local function valid(pool, value)
    assert(pool == 'mobs' or pool == 'bosses', 'Unknown spawn-count pool: ' .. tostring(pool))
    if type(value) ~= 'table' or value.enabled ~= true then return false end
    local minimum, maximum = value.minimum, value.maximum
    -- No artificial upper bound: the GM tool may deliberately stress-test
    -- larger waves. Only a positive, ordered integer interval is accepted.
    return type(minimum) == 'number' and type(maximum) == 'number'
        and minimum % 1 == 0 and maximum % 1 == 0
        and minimum >= 1 and maximum >= minimum
end

function SpawnCounts.defaults()
    return {mobs = {enabled = false, minimum = 1, maximum = 8},
        bosses = {enabled = false, minimum = 1, maximum = 1}}
end

function SpawnCounts.configure(values)
    local normalized = {}
    for _, pool in ipairs(pools) do normalized[pool] = copy_entry(values and values[pool]) end
    if selected and same(selected, normalized) then return end
    selected, version, warned = normalized, version + 1, {}
end

function SpawnCounts.version() return version end

function SpawnCounts.valid(pool, value) return valid(pool, value) end

function SpawnCounts.range(pool, default_minimum, default_maximum)
    local value = selected and selected[pool]
    if value and value.enabled then
        if valid(pool, value) then return value.minimum, value.maximum end
        if not warned[pool] then
            warned[pool] = true
            print(string.format('[PBZRogue] Invalid %s spawn count range; using the economy default\n', pool))
        end
    end
    return default_minimum, default_maximum
end

function SpawnCounts.draw(pool, default_minimum, default_maximum, rng)
    local minimum, maximum = SpawnCounts.range(pool, default_minimum, default_maximum)
    local value = selected and selected[pool]
    if value and value.enabled and valid(pool, value) then
        -- Nearby run seeds must still roll differently; do not seed the count
        -- RNG directly from the caller's first, nearly linear draw.
        local unit = Rng.new(Rng.mixed_seed(rng.state)):unit()
        return minimum + math.floor(unit * (maximum - minimum + 1))
    end
    return minimum + rng:integer(maximum - minimum + 1) - 1
end

return SpawnCounts
