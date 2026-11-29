local Native = require('Native')
local Locale = require('Locale')
local English = require('EnglishNames')
local Economy = require('Economy')
local Battle = require('Battle')
local Assists = {}
Assists.__index = Assists

function Assists.new(player, config, rng, actors)
    local catalog = {}
    for _, pool in ipairs({'mobs', 'bosses'}) do
        for _, enemy in ipairs(config.enemy_pools[pool]) do
            if enemy.enabled ~= false then catalog[enemy.id] = enemy end
        end
    end
    return setmetatable({player = player, config = config, rng = rng, actors = actors,
        catalog = catalog, offers = {}, serial = 0}, Assists)
end

-- Explicit GM application invalidates stock, including a same-floor preview.
-- Ordinary reopen only calls prepare_shop and keeps the existing sold state.
function Assists:set_shop_override(shop)
    assert(not self.busy, 'Cannot change ally pools during a transaction')
    local weights = shop and shop.weights.assists
    self.pool_override = weights and {mobs = weights.mobs, bosses = weights.bosses} or nil
    self.floor, self.wave, self.offers = nil, nil, {}
end

function Assists:prepare_shop(floor, wave)
    if self.floor == floor and self.wave == wave then return end
    assert((floor == 1 and wave == 0) or wave == 2 or wave == 3, 'Invalid assist shop boundary')
    local pools = {}
    for _, pool in ipairs({'mobs', 'bosses'}) do
        -- Both zero deliberately produces no offers; never substitute recruits
        -- from a disabled/empty pool or bypass individual eligibility.
        local weight = (self.pool_override or self.config.assists.poolWeights)[pool]
        if weight > 0 then
            local rows = {}
            -- Preserve catalog order; JSON object iteration must not affect seeded draws.
            for _, enemy in ipairs(self.config.enemy_pools[pool]) do
                local entry = self.config.assists.entries[enemy.id]
                if enemy.enabled ~= false and enemy.firstFloor <= math.max(1, floor)
                    and entry and entry.weight > 0 then
                    rows[#rows + 1] = {weight = entry.weight, enemy = enemy}
                end
            end
            if #rows > 0 then pools[#pools + 1] = {weight = weight, rows = rows} end
        end
    end
    self.floor, self.wave, self.offers = floor, wave, {}
    self.serial = self.serial + 1
    for index = 1, 3 do
        if #pools == 0 then break end
        local pool = self.rng:weighted(pools)
        local selected = self.rng:weighted(pool.rows)
        for i, row in ipairs(pool.rows) do
            if row == selected then table.remove(pool.rows, i); break end
        end
        if #pool.rows == 0 then
            for i, row in ipairs(pools) do if row == pool then table.remove(pools, i); break end end
        end
        local enemy = selected.enemy
        self.offers[#self.offers + 1] = {id = 'assist:' .. self.serial .. ':' .. index,
            item = enemy.id, price = self.config.assists.entries[enemy.id].price,
            floor = floor, wave = wave, sold = false}
    end
end

local function recruitment_level(shop)
    -- Only a completed boss wave advances the next fight to another floor.
    local floor = shop.floor + (shop.wave == 3 and 1 or 0)
    return Battle.level_for_floor(shop.config, floor)
end

function Assists:model()
    local balance = Economy.balance(self.player)
    local level = recruitment_level(self)
    for _, offer in ipairs(self.offers) do
        local enemy = assert(self.catalog[offer.item], 'Unknown assist offer')
        offer.title = Locale.is_chinese() and Native.name(
            Native.cdo('/Script/Engine.Default__KismetTextLibrary'):Conv_TextToString(
                Native.cdo('/Script/ProjectPBZ.Default__PBZBlueprintFunctionLibrary'):MakeTextByKey(enemy.nameKey)))
            or English.get(enemy.nameKey)
        offer.icon = assert(self.config.assists.entries[offer.item].icon, 'Missing native assist portrait')
        offer.action = 'recruit'
        offer.service = string.format(Locale.text('助战 · %d级', 'Ally · Lv.%d'), level)
        offer.detail = Locale.text('按即将战斗的楼层等级招募，此后固定；存活至死亡，不自动回血',
            'Recruited at the upcoming battle floor level, then fixed; no automatic healing.')
        offer.enabled = not offer.sold and balance >= offer.price and not self.busy
        offer.reason = offer.sold and Locale.text('已招募', 'Recruited')
            or (balance < offer.price and Locale.text('金钱不足', 'Not enough money') or nil)
    end
    return {id = 'assists', title = Locale.text('助战', 'Allies'), offers = self.offers,
        reason = #self.offers < 3 and Locale.text('可用助战不足三个', 'Fewer than three eligible allies') or nil}
end

function Assists:purchase(id, expected)
    if self.busy then return false, Locale.text('助战交易正在处理', 'An ally transaction is in progress') end
    local offer
    for _, candidate in ipairs(self.offers) do if candidate.id == id then offer = candidate; break end end
    if not offer or (expected and expected ~= offer) then
        return false, Locale.text('助战商品已刷新；未扣费', 'Ally offers have changed; no charge')
    end
    if offer.sold then return false, Locale.text('已招募该商品', 'This offer was already recruited') end
    local wallet = Economy.balance(self.player)
    if wallet < offer.price then return false, Locale.text('金钱不足', 'Not enough money') end
    local level = recruitment_level(self)
    self.busy = true
    local recruit
    local ok, message = xpcall(function()
        -- Publish ownership before spawning so rollback also covers partial native creation.
        recruit = self.actors:recruit(self.catalog[offer.item], level, function(value) recruit = value end)
        local charged, reason = Economy.charge(self.player, offer.price)
        assert(charged, reason)
    end, debug.traceback)
    if not ok then
        local restored, failure = pcall(function()
            if recruit then self.actors:remove(recruit) end
            Economy.set_balance(self.player, wallet)
        end)
        self.busy = false
        if not restored then error('Ally transaction rollback failed: ' .. tostring(failure)) end
        return false, Locale.text('助战购买失败，未扣费：', 'Ally recruitment failed; no charge: ') .. tostring(message)
    end
    offer.sold, self.busy = true, false
    return true, Locale.text('助战已加入，存活期间持续作战', 'Ally recruited; remains until death')
end

function Assists:snapshot()
    local offers = {}
    for _, offer in ipairs(self.offers) do
        offers[#offers + 1] = {id = offer.id, item = offer.item, sold = offer.sold}
    end
    return {floor = self.floor, wave = self.wave, serial = self.serial,
        offers = offers, roster = self.actors:snapshot()}
end

function Assists:restore(saved)
    assert(type(saved) == 'table' and type(saved.offers) == 'table' and type(saved.roster) == 'table',
        'Missing assist checkpoint')
    assert(type(saved.serial) == 'number' and saved.serial >= 0 and saved.serial % 1 == 0,
        'Invalid assist shop serial')
    self.floor, self.wave, self.serial = saved.floor, saved.wave, saved.serial
    self.offers = {}
    local seen = {}
    assert(#saved.offers <= 3, 'Too many saved assist offers')
    for index, offer in ipairs(saved.offers) do
        assert(self.catalog[offer.item] and not seen[offer.item] and type(offer.sold) == 'boolean'
            and offer.id == 'assist:' .. saved.serial .. ':' .. index, 'Invalid saved assist offer')
        seen[offer.item] = true
        self.offers[#self.offers + 1] = {id = offer.id, item = offer.item, sold = offer.sold,
            price = self.config.assists.entries[offer.item].price, floor = saved.floor, wave = saved.wave}
    end
    self.actors:restore(saved.roster, self.catalog)
end

return Assists
