-- FS25 Auto Harvest by FS Modding
-- Adds an "Auto Harvest" button to the farmland menu of the map (under "Tag Place", directly under "Auto Bale" when that mod is installed).
-- The whole field is harvested at once. Grain goes straight into your silos, what does not fit is sold.
-- On a corn field the mod asks "Make silage?": Yes puts the chopped corn into your bunker silo and
-- closes it, No harvests the grain normally. The job costs 100 per row (a strip of 12 m of the field).

AutoHarvest = {}
AutoHarvest.modName = g_currentModName

AutoHarvest.pricePerRow = 100      -- money per row (console: autoHarvestPrice)
AutoHarvest.ROW_WIDTH = 12         -- width of one row in metres
AutoHarvest.SAMPLE_STEP = 3        -- distance of the samples that look for the crop (price and crop type)
AutoHarvest.TOP_SIZE = 16          -- first blocks of the harvest in metres, split in four towards the field border
AutoHarvest.LEAF_SIZE = 1
AutoHarvest.BBOX_MARGIN = 4
AutoHarvest.MAX_CUT_CALLS = 40000  -- safety limit for harvest calls per job
AutoHarvest.TIP_CHUNK = 1000       -- litres per tip call into the bunker silo
AutoHarvest.MAX_TIP_CALLS = 4000
AutoHarvest.TIP_RADIUS = 1.0
AutoHarvest.PROBE_LITERS = 200     -- test amount that proves the bunker silo takes the chaff before the field is cut
AutoHarvest.WINDROW_SPACING = 9    -- metres between two windrows when grass is mown
AutoHarvest.WINDROW_STEP = 1       -- length in metres of one piece of a windrow
AutoHarvest.FINISH_DELAY = 1500    -- ms until the bunker silo counts as compacted (it is not closed)
AutoHarvest.DIALOG_DELAY = 150     -- ms between the two questions

AutoHarvest.STATUS = {
    OK = 1,
    NOT_OWNER = 2,
    NO_FIELD = 3,
    BAD_FARMLAND = 4,
    NO_CROP = 5,
    NOT_READY = 6,
    NO_MONEY = 7,
    NO_BUNKER = 8,
    SILAGE_FAIL = 9,
    NOTHING = 10,
    MOW_FAIL = 11,
}

local function getText(key)
    return g_i18n:getText(key, AutoHarvest.modName)
end

local function logInfo(text)
    print("[AutoHarvest] " .. text)
end

local function logWarning(text)
    if Logging ~= nil and Logging.warning ~= nil then
        Logging.warning("[AutoHarvest] " .. text)
    else
        print("[AutoHarvest] " .. text)
    end
end

local function noOwnerFarmId()
    if FarmlandManager ~= nil and FarmlandManager.NO_OWNER_FARM_ID ~= nil then
        return FarmlandManager.NO_OWNER_FARM_ID
    end
    return 0
end

local function formatMoney(value)
    if g_i18n ~= nil and g_i18n.formatMoney ~= nil then
        return g_i18n:formatMoney(value, 0, true, true)
    end
    return tostring(value)
end

function AutoHarvest.notify(text)
    if g_dedicatedServer ~= nil then
        return
    end
    local mission = g_currentMission
    if mission ~= nil and mission.addIngameNotification ~= nil then
        mission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_INFO, text)
    end
end

-- ---------------------------------------------------------------------------
-- Field and farmland
-- ---------------------------------------------------------------------------

local function pointInPolygon(x, z, pts)
    local inside = false
    local j = #pts
    for i = 1, #pts do
        local xi, zi, xj, zj = pts[i].x, pts[i].z, pts[j].x, pts[j].z
        if ((zi > z) ~= (zj > z)) and (x < (xj - xi) * (z - zi) / (zj - zi) + xi) then
            inside = not inside
        end
        j = i
    end
    return inside
end

function AutoHarvest.getFarmlandField(farmland)
    if farmland == nil then
        return nil
    end
    if farmland.field ~= nil then
        return farmland.field
    end
    if g_fieldManager ~= nil and g_fieldManager.farmlandIdFieldMapping ~= nil then
        return g_fieldManager.farmlandIdFieldMapping[farmland.id]
    end
    return nil
end

function AutoHarvest.getFieldPolygon(field)
    local pts = {}
    if field == nil or field.polygonPoints == nil then
        return pts
    end
    for _, node in ipairs(field.polygonPoints) do
        local x, _, z = getWorldTranslation(node)
        pts[#pts + 1] = { x = x, z = z }
    end
    return pts
end

local function getBounds(pts)
    local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
    for _, p in ipairs(pts) do
        minX, maxX = math.min(minX, p.x), math.max(maxX, p.x)
        minZ, maxZ = math.min(minZ, p.z), math.max(maxZ, p.z)
    end
    return minX, maxX, minZ, maxZ
end

-- a row is a strip of ROW_WIDTH across the longest edge of the field
local function makeRowIndex(pts)
    local best, a, b = -1, nil, nil
    local n = #pts
    for i = 1, n do
        local p, q = pts[i], pts[i % n + 1]
        local len = (q.x - p.x) ^ 2 + (q.z - p.z) ^ 2
        if len > best then
            best, a, b = len, p, q
        end
    end
    local len = math.sqrt(best)
    local nx, nz = -(b.z - a.z) / len, (b.x - a.x) / len
    local minProj = math.huge
    for _, p in ipairs(pts) do
        minProj = math.min(minProj, (p.x - a.x) * nx + (p.z - a.z) * nz)
    end
    return function(x, z)
        return math.floor(((x - a.x) * nx + (z - a.z) * nz - minProj) / AutoHarvest.ROW_WIDTH)
    end
end

-- ---------------------------------------------------------------------------
-- Crop detection (no changes, also used on the client for the question "Make silage?")
-- ---------------------------------------------------------------------------

-- true when the mower turns this fruit into a windrow of its own (grass, meadow, alfalfa, clover ...).
-- Cereals do not count: the mower leaves straw, the grain is harvested.
local function isMowedIntoWindrow(fruitTypeIndex)
    local mgr = g_fruitTypeManager
    if mgr == nil or mgr.getConverterDataByName == nil or g_fillTypeManager == nil then
        return false
    end
    local ok, data = pcall(mgr.getConverterDataByName, mgr, "MOWER")
    if not ok or type(data) ~= "table" or data[fruitTypeIndex] == nil then
        return false
    end
    local fillTypeIndex = data[fruitTypeIndex].fillTypeIndex
    if fillTypeIndex == nil then
        return false
    end
    local name = g_fillTypeManager:getFillTypeNameByIndex(fillTypeIndex)
    return name ~= nil and string.find(string.upper(name), "WINDROW", 1, true) ~= nil
end

local function isExcludedFruit(fruitTypeIndex)
    -- grass, meadow, alfalfa and the like are mown, not harvested
    return fruitTypeIndex == FruitType.GRASS or fruitTypeIndex == FruitType.MEADOW or isMowedIntoWindrow(fruitTypeIndex)
end

function AutoHarvest.isHarvestable(fruitTypeIndex, growthState, forage)
    if fruitTypeIndex == nil or fruitTypeIndex == FruitType.UNKNOWN or isExcludedFruit(fruitTypeIndex) then
        return false
    end
    local desc = g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if desc == nil then
        return false
    end
    local minState = desc.minHarvestingGrowthState
    if forage and desc.minForageGrowthState ~= nil then
        minState = desc.minForageGrowthState
    end
    local maxState = desc.maxHarvestingGrowthState
    return minState ~= nil and maxState ~= nil and growthState ~= nil and growthState >= minState and growthState <= maxState
end

-- grass (and meadow) that is long enough to be mown
function AutoHarvest.isMowable(fruitTypeIndex, growthState)
    if fruitTypeIndex == nil or not isExcludedFruit(fruitTypeIndex) then
        return false
    end
    local desc = g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    if desc == nil or growthState == nil then
        return false
    end
    local minState = desc.minHarvestingGrowthState
    local maxState = desc.maxHarvestingGrowthState
    return minState ~= nil and maxState ~= nil and growthState >= minState and growthState <= maxState
end

-- Looks at the field every `step` metres. Returns { fruit, hits, rows, growing } or nil when the state of the
-- field cannot be read. fruit is nil when nothing can be harvested.
function AutoHarvest.detect(farmlandId, pts, forage, step, grassMode)
    step = step or AutoHarvest.SAMPLE_STEP
    local ok, fieldState = pcall(FieldState.new)
    if not ok or fieldState == nil then
        return nil
    end

    local minX, maxX, minZ, maxZ = getBounds(pts)
    local hits, growing = {}, 0
    local rowOf = makeRowIndex(pts)

    local x = minX
    while x <= maxX do
        local z = minZ
        while z <= maxZ do
            if pointInPolygon(x, z, pts) and g_farmlandManager:getFarmlandIdAtWorldPosition(x, z) == farmlandId then
                local okUpdate = pcall(fieldState.update, fieldState, x, z)
                if not okUpdate then
                    return nil
                end
                local fruit = fieldState.fruitTypeIndex
                if fruit ~= nil and fruit ~= FruitType.UNKNOWN and isExcludedFruit(fruit) == (grassMode == true) then
                    local ready
                    if grassMode then
                        ready = AutoHarvest.isMowable(fruit, fieldState.growthState)
                    else
                        ready = AutoHarvest.isHarvestable(fruit, fieldState.growthState, forage)
                    end
                    if ready then
                        local entry = hits[fruit]
                        if entry == nil then
                            entry = { count = 0, rows = {} }
                            hits[fruit] = entry
                        end
                        entry.count = entry.count + 1
                        entry.rows[rowOf(x, z)] = true
                    else
                        growing = growing + 1
                    end
                end
            end
            z = z + step
        end
        x = x + step
    end

    local bestFruit, bestCount = nil, 0
    for fruit, entry in pairs(hits) do
        if entry.count > bestCount or (entry.count == bestCount and bestFruit ~= nil and fruit < bestFruit) then
            bestFruit, bestCount = fruit, entry.count
        end
    end
    if bestFruit == nil then
        return { fruit = nil, hits = 0, rows = 0, growing = growing }
    end
    local rows = 0
    for _ in pairs(hits[bestFruit].rows) do
        rows = rows + 1
    end
    return { fruit = bestFruit, hits = bestCount, rows = rows, growing = growing }
end

function AutoHarvest.isCorn(fruitTypeIndex)
    return FruitType.MAIZE ~= nil and fruitTypeIndex == FruitType.MAIZE
end

-- ---------------------------------------------------------------------------
-- Price
-- ---------------------------------------------------------------------------

local function getBalance(farmId)
    local farm = g_farmManager ~= nil and g_farmManager:getFarmById(farmId) or nil
    if farm == nil then
        return nil
    end
    if farm.getBalance ~= nil then
        return farm:getBalance()
    end
    return farm.money
end

function AutoHarvest.canPay(farmId, cost)
    if cost <= 0 then
        return true
    end
    local balance = getBalance(farmId)
    return balance == nil or balance >= cost
end

function AutoHarvest.charge(farmId, cost)
    if cost > 0 then
        local moneyType = MoneyType ~= nil and (MoneyType.AI or MoneyType.OTHER) or nil
        g_currentMission:addMoney(-cost, farmId, moneyType, true, true)
    end
end

-- ---------------------------------------------------------------------------
-- Harvest (server): the whole field in blocks, only the land of the farmland
-- ---------------------------------------------------------------------------

function AutoHarvest.cutField(farmlandId, pts, fruitTypeIndex, forage, mow)
    local desc = g_fruitTypeManager:getFruitTypeByIndex(fruitTypeIndex)
    local excluded = nil
    local mission = g_currentMission
    if desc ~= nil and desc.chopperType ~= nil and mission.fieldGroundSystem ~= nil and mission.fieldGroundSystem.getChopperTypeValue ~= nil then
        local ok, value = pcall(mission.fieldGroundSystem.getChopperTypeValue, mission.fieldGroundSystem, desc.chopperType)
        if ok then
            excluded = value
        end
    end

    local areaSum, multiplierSum, calls = 0, 0, 0
    local limitReached = false

    local function cut(x0, z0, size)
        calls = calls + 1
        local area, _, sprayFactor, plowFactor, limeFactor, weedFactor, stubbleFactor, rollerFactor, beeYieldBonusPerc
        if mow then
            -- grass: the same call as the mower
            area, _, sprayFactor, plowFactor, limeFactor, weedFactor, stubbleFactor, rollerFactor, beeYieldBonusPerc =
                FSDensityMapUtil.updateMowerArea(fruitTypeIndex, x0, z0, x0 + size, z0, x0, z0 + size, true)
        else
            area, _, sprayFactor, plowFactor, limeFactor, weedFactor, stubbleFactor, rollerFactor, beeYieldBonusPerc =
                FSDensityMapUtil.cutFruitArea(fruitTypeIndex, x0, z0, x0 + size, z0, x0, z0 + size, true, forage, excluded)
        end
        if area ~= nil and area > 0 then
            local multiplier = mission:getHarvestScaleMultiplier(fruitTypeIndex, sprayFactor, plowFactor, limeFactor, weedFactor, stubbleFactor, rollerFactor, beeYieldBonusPerc)
            areaSum = areaSum + area
            multiplierSum = multiplierSum + area * (multiplier or 1)
        end
    end

    local function farmlandAt(x, z)
        return g_farmlandManager:getFarmlandIdAtWorldPosition(x, z) == farmlandId
    end

    local function block(x0, z0, size)
        if calls >= AutoHarvest.MAX_CUT_CALLS then
            limitReached = true
            return
        end
        local inside = 0
        for _, fx in ipairs({ 0, 0.5, 1 }) do
            for _, fz in ipairs({ 0, 0.5, 1 }) do
                if farmlandAt(x0 + size * fx, z0 + size * fz) then
                    inside = inside + 1
                end
            end
        end
        if inside == 9 then
            cut(x0, z0, size)
        elseif size <= AutoHarvest.LEAF_SIZE then
            if farmlandAt(x0 + size * 0.5, z0 + size * 0.5) then
                cut(x0, z0, size)
            end
        elseif inside == 0 and size <= AutoHarvest.TOP_SIZE * 0.5 then
            return
        else
            local h = size * 0.5
            block(x0, z0, h)
            block(x0 + h, z0, h)
            block(x0, z0 + h, h)
            block(x0 + h, z0 + h, h)
        end
    end

    local minX, maxX, minZ, maxZ = getBounds(pts)
    minX, maxX = minX - AutoHarvest.BBOX_MARGIN, maxX + AutoHarvest.BBOX_MARGIN
    minZ, maxZ = minZ - AutoHarvest.BBOX_MARGIN, maxZ + AutoHarvest.BBOX_MARGIN
    local top = AutoHarvest.TOP_SIZE
    local x = math.floor(minX / top) * top
    while x < maxX do
        local z = math.floor(minZ / top) * top
        while z < maxZ do
            block(x, z, top)
            z = z + top
        end
        x = x + top
    end

    if limitReached then
        logWarning("harvest limit reached, a part of the field may be left")
    end
    return areaSum, multiplierSum, calls
end

-- litres of the harvested area (same calculation as the combine)
function AutoHarvest.getLiters(fruitTypeIndex, multiplierArea)
    if multiplierArea <= 0 then
        return 0
    end
    local mgr = g_fruitTypeManager
    if mgr.getFruitTypeAreaLiters ~= nil then
        return mgr:getFruitTypeAreaLiters(fruitTypeIndex, multiplierArea, false) or 0
    end
    local desc = mgr:getFruitTypeByIndex(fruitTypeIndex)
    return multiplierArea * g_currentMission:getFruitPixelsToSqm() * (desc.literPerSqm or 1)
end

-- the chopped corn: fill type and litres per litre of grain (the same table the forage cutters use)
function AutoHarvest.getForageConversion(fruitTypeIndex)
    local converters = g_fruitTypeManager.nameToConverter
    if converters ~= nil then
        local names = {}
        for name in pairs(converters) do
            names[#names + 1] = name
        end
        table.sort(names)
        for _, name in ipairs(names) do
            local entry = converters[name][fruitTypeIndex]
            if entry ~= nil and entry.fillTypeIndex == FillType.CHAFF then
                return FillType.CHAFF, entry.conversionFactor or 1, name
            end
        end
    end
    return FillType.CHAFF, 1, nil
end

-- ---------------------------------------------------------------------------
-- Silos (grain) and selling
-- ---------------------------------------------------------------------------

function AutoHarvest.getOwnedPlaceables(farmId, spec)
    local list = {}
    local system = g_currentMission ~= nil and g_currentMission.placeableSystem or nil
    if system == nil or system.placeables == nil then
        return list
    end
    for _, placeable in ipairs(system.placeables) do
        if placeable[spec] ~= nil and placeable.getOwnerFarmId ~= nil and placeable:getOwnerFarmId() == farmId then
            list[#list + 1] = placeable
        end
    end
    return list
end

-- puts the litres into the silos of the farm (and their extensions), returns how many fit
function AutoHarvest.storeInSilos(farmId, fillTypeIndex, liters)
    local stored = 0
    for _, placeable in ipairs(AutoHarvest.getOwnedPlaceables(farmId, "spec_silo")) do
        if liters - stored <= 0.001 then
            break
        end
        local spec = placeable.spec_silo
        local station = spec.unloadingStation
        local moved = 0
        if station ~= nil and station.getFreeCapacity ~= nil and station.addFillLevelFromTool ~= nil then
            local free = station:getFreeCapacity(fillTypeIndex, farmId) or 0
            if free > 0 then
                local want = math.min(liters - stored, free)
                local ok, applied = pcall(station.addFillLevelFromTool, station, farmId, want, fillTypeIndex, nil, ToolType.UNDEFINED)
                if ok and type(applied) == "number" then
                    moved = applied
                end
            end
        end
        if moved <= 0 and spec.storages ~= nil then
            -- fallback: fill the storages one by one
            for _, storage in ipairs(spec.storages) do
                local free = storage:getFreeCapacity(fillTypeIndex)
                if free > 0 then
                    local part = math.min(liters - stored - moved, free)
                    storage:setFillLevel(storage:getFillLevel(fillTypeIndex) + part, fillTypeIndex)
                    moved = moved + part
                end
                if liters - stored - moved <= 0.001 then
                    break
                end
            end
        end
        stored = stored + moved
    end
    return math.min(stored, liters)
end

function AutoHarvest.sell(farmId, fillTypeIndex, liters)
    if liters <= 0 then
        return 0
    end
    local mission = g_currentMission
    local price = mission.economyManager:getPricePerLiter(fillTypeIndex) or 0
    local income = math.floor(price * liters)
    if income > 0 then
        local moneyType = MoneyType ~= nil and MoneyType.HARVEST_INCOME or nil
        mission:addMoney(income, farmId, moneyType, true, true)
    end
    return income
end

-- ---------------------------------------------------------------------------
-- Mowing grass into windrows
-- ---------------------------------------------------------------------------

-- fill type and litres per litre for mown grass (the converter of the mowers)
function AutoHarvest.getMowConversion(fruitTypeIndex)
    local mgr = g_fruitTypeManager
    if mgr ~= nil and mgr.getConverterDataByName ~= nil then
        local ok, data = pcall(mgr.getConverterDataByName, mgr, "MOWER")
        if ok and type(data) == "table" and data[fruitTypeIndex] ~= nil then
            local entry = data[fruitTypeIndex]
            return entry.fillTypeIndex or FillType.GRASS_WINDROW, entry.conversionFactor or 1
        end
    end
    return FillType.GRASS_WINDROW, 1
end

-- one piece of a windrow; returns litres that were put down (counted in the area when the call does not report them)
local function tipWindrowPiece(vehicle, liters, fillTypeIndex, piece)
    local x0, z0, x1, z1 = piece[1], piece[2], piece[3], piece[4]
    local y0 = getTerrainHeightAtWorldPos(g_terrainNode, x0, 0, z0) + 0.1
    local y1 = getTerrainHeightAtWorldPos(g_terrainNode, x1, 0, z1) + 0.1
    local before
    if DensityMapHeightUtil.getFillLevelAtArea ~= nil then
        local okLevel, level = pcall(DensityMapHeightUtil.getFillLevelAtArea, fillTypeIndex, x0 - 2, z0 - 2, x1 + 2, z0 - 2, x0 - 2, z1 + 2)
        before = okLevel and type(level) == "number" and level or nil
    end
    local ok, dropped = pcall(DensityMapHeightUtil.tipToGroundAroundLine, vehicle or nil, liters, fillTypeIndex, x0, y0, z0, x1, y1, z1, 0, nil, nil, false, nil, false)
    if not ok then
        logWarning("tipToGroundAroundLine failed: " .. tostring(dropped))
        return 0
    end
    dropped = type(dropped) == "number" and dropped or 0
    if dropped <= 0 and before ~= nil then
        local okLevel, level = pcall(DensityMapHeightUtil.getFillLevelAtArea, fillTypeIndex, x0 - 2, z0 - 2, x1 + 2, z0 - 2, x0 - 2, z1 + 2)
        if okLevel and type(level) == "number" and level - before > 0.5 then
            dropped = level - before
        end
    end
    return dropped
end

-- the pieces of the windrows: straight rows over the longer side of the field, one every WINDROW_SPACING metres
function AutoHarvest.planWindrows(farmlandId, pts)
    local minX, maxX, minZ, maxZ = getBounds(pts)
    local alongX = (maxX - minX) >= (maxZ - minZ)
    local spacing, step = AutoHarvest.WINDROW_SPACING, AutoHarvest.WINDROW_STEP
    local lo, hi = alongX and minZ or minX, alongX and maxZ or maxX
    local t0, t1 = alongX and minX or minZ, alongX and maxX or maxZ

    local function rowAt(c)
        local pieces = {}
        local t = t0
        while t < t1 do
            local x0, z0, x1, z1
            if alongX then
                x0, z0, x1, z1 = t, c, t + step, c
            else
                x0, z0, x1, z1 = c, t, c, t + step
            end
            local mx, mz = (x0 + x1) * 0.5, (z0 + z1) * 0.5
            if pointInPolygon(mx, mz, pts) and g_farmlandManager:getFarmlandIdAtWorldPosition(mx, mz) == farmlandId then
                pieces[#pieces + 1] = { x0, z0, x1, z1 }
            end
            t = t + step
        end
        return pieces
    end

    local pieces, rows = {}, 0
    local c = lo + spacing * 0.5
    while c < hi + spacing * 0.5 do
        local row = rowAt(math.min(c, hi))
        if #row > 0 then
            rows = rows + 1
            for _, piece in ipairs(row) do
                pieces[#pieces + 1] = piece
            end
        end
        c = c + spacing
    end
    if #pieces == 0 then
        local row = rowAt((lo + hi) * 0.5)
        if #row > 0 then
            rows = 1
            pieces = row
        end
    end
    return pieces, rows
end

-- a small test amount on the first piece: does the ground take the windrow? Tries a real vehicle first, then none.
function AutoHarvest.probeWindrow(pieces, fillTypeIndex)
    for _, vehicle in ipairs(AutoHarvest.getTipVehicles()) do
        local dropped = tipWindrowPiece(vehicle, AutoHarvest.PROBE_LITERS, fillTypeIndex, pieces[1])
        if dropped > 0 then
            AutoHarvest.tipVehicle = vehicle
            return dropped
        end
    end
    return 0
end

-- puts `liters` along the pieces (the same amount on every metre). `alreadyPlaced` litres of the test lie there
-- already and count. Returns the litres that lie in the windrows.
function AutoHarvest.layWindrows(pieces, liters, fillTypeIndex, alreadyPlaced)
    local placed = alreadyPlaced or 0
    local perPiece = liters / math.max(#pieces, 1)
    local owed = -(alreadyPlaced or 0)      -- what the pieces before could not take is added to the next ones
    for _, piece in ipairs(pieces) do
        local amount = perPiece + owed
        local dropped = 0
        if amount > 0.5 then
            dropped = tipWindrowPiece(AutoHarvest.tipVehicle or nil, amount, fillTypeIndex, piece)
            placed = placed + dropped
        end
        owed = amount - dropped
    end
    return placed
end

-- ---------------------------------------------------------------------------
-- Bunker silo (silage)
-- ---------------------------------------------------------------------------

function AutoHarvest.getBunkers(farmId)
    local bunkers = {}
    for _, placeable in ipairs(AutoHarvest.getOwnedPlaceables(farmId, "spec_bunkerSilo")) do
        local bunker = placeable.spec_bunkerSilo.bunkerSilo
        if bunker ~= nil then
            bunkers[#bunkers + 1] = bunker
        end
    end
    for _, placeable in ipairs(AutoHarvest.getOwnedPlaceables(farmId, "spec_multiBunkerSilo")) do
        for _, bunker in ipairs(placeable.spec_multiBunkerSilo.bunkerSilos or {}) do
            bunkers[#bunkers + 1] = bunker
        end
    end
    -- only bunkers that are open for filling
    local open = {}
    for _, bunker in ipairs(bunkers) do
        if bunker.state == BunkerSilo.STATE_FILL then
            if bunker.updateFillLevel ~= nil then
                pcall(bunker.updateFillLevel, bunker)
            end
            open[#open + 1] = bunker
        end
    end
    -- the emptiest bunker first: when one is full, the next empty one is used
    table.sort(open, function(p, q)
        return (p.fillLevel or 0) < (q.fillLevel or 0)
    end)
    return open
end

local function bunkerGeometry(bunker)
    local area = bunker.bunkerSiloArea
    if area == nil then
        return nil
    end
    local a = area.inner or area
    if a.sx == nil or a.wx == nil or a.hx == nil then
        return nil
    end
    local dwx, dwz = a.wx - a.sx, a.wz - a.sz
    local dhx, dhz = a.hx - a.sx, a.hz - a.sz
    local sy = a.sy or 0
    return {
        sx = a.sx, sy = sy, sz = a.sz, dwx = dwx, dwz = dwz, dhx = dhx, dhz = dhz,
        dwy = (a.wy or sy) - sy, dhy = (a.hy or sy) - sy,
        length = math.sqrt(dhx * dhx + dhz * dhz), width = math.sqrt(dwx * dwx + dwz * dwz),
    }
end

-- The height of the tip line decides if the chaff stays in the bunker: the floor of a bunker silo can lie above the
-- terrain, and with "limit to line height" the pile only grows up to the line. The variants are tried one after the other
-- (probe); the first that takes the chaff is used for the whole job.
-- The engine function takes a vehicle as its first argument (every game script passes one). A real vehicle of the
-- game is tried first, then none.
function AutoHarvest.getTipVehicles()
    local list = {}
    local mission = g_currentMission
    local vehicles = nil
    if mission ~= nil then
        vehicles = (mission.vehicleSystem ~= nil and mission.vehicleSystem.vehicles) or mission.vehicles
    end
    if type(vehicles) == "table" then
        for _, vehicle in pairs(vehicles) do
            if type(vehicle) == "table" and vehicle.getIsActive ~= nil or (type(vehicle) == "table" and vehicle.rootNode ~= nil) then
                list[#list + 1] = vehicle
                break
            end
        end
    end
    list[#list + 1] = false     -- false = no vehicle (nil)
    return list
end
AutoHarvest.tipVehicle = false
AutoHarvest.tipVariantMeasured = false    -- true when the litres have to be counted in the bunker area

AutoHarvest.TIP_VARIANTS = {
    { name = "floor + 2.5 m, limited", up = 2.5, limit = true, useFloor = true },
    { name = "floor + 2.5 m, limited, 2 m pieces", up = 2.5, limit = true, useFloor = true, span = 2 },
    { name = "floor + 0.1 m, free", up = 0.1, limit = false, useFloor = true },
    { name = "floor + 0.1 m, free, 2 m pieces", up = 0.1, limit = false, useFloor = true, span = 2 },
    { name = "terrain + 0.1 m, limited", up = 0.1, limit = true, useFloor = false },
    { name = "terrain + 0.1 m, free, 2 m pieces", up = 0.1, limit = false, useFloor = false, span = 2 },
}
AutoHarvest.tipVariant = 1

-- number of pieces the width of the bunker is divided into (1 = one line over the whole width)
local function pieceCount(g, variant)
    if variant.span == nil or g.width <= variant.span then
        return 1
    end
    return math.ceil(g.width / variant.span)
end

-- one tip call over the bunker width (or one piece of it) at the position t (0..1) along its length; returns litres put down
local function tipLine(g, t, liters, fillTypeIndex, variantIndex, piece)
    local variant = AutoHarvest.TIP_VARIANTS[variantIndex or AutoHarvest.tipVariant] or AutoHarvest.TIP_VARIANTS[1]
    local count = pieceCount(g, variant)
    local from, to = ((piece or 1) - 1) / count, (piece or 1) / count
    local x0, z0 = g.sx + g.dhx * t + g.dwx * from, g.sz + g.dhz * t + g.dwz * from
    local x1, z1 = g.sx + g.dhx * t + g.dwx * to, g.sz + g.dhz * t + g.dwz * to
    local y0 = getTerrainHeightAtWorldPos(g_terrainNode, x0, 0, z0)
    local y1 = getTerrainHeightAtWorldPos(g_terrainNode, x1, 0, z1)
    if variant.useFloor then
        y0 = math.max(y0, g.sy + g.dhy * t + g.dwy * from)
        y1 = math.max(y1, g.sy + g.dhy * t + g.dwy * to)
    end
    y0, y1 = y0 + variant.up, y1 + variant.up
    local ok, dropped, second = pcall(DensityMapHeightUtil.tipToGroundAroundLine, AutoHarvest.tipVehicle or nil, liters, fillTypeIndex, x0, y0, z0, x1, y1, z1, AutoHarvest.TIP_RADIUS, nil, nil, variant.limit, nil, true)
    if not ok then
        logWarning("tipToGroundAroundLine failed: " .. tostring(dropped))
        return 0, "error"
    end
    return type(dropped) == "number" and dropped or 0, tostring(dropped) .. "/" .. tostring(second)
end

-- litres of this fill type that lie in the bunker area (nil when the game gives no answer)
local function areaLevel(g, fillTypeIndex)
    if DensityMapHeightUtil.getFillLevelAtArea == nil then
        return nil
    end
    local ok, level = pcall(DensityMapHeightUtil.getFillLevelAtArea, fillTypeIndex, g.sx, g.sz, g.sx + g.dwx, g.sz + g.dwz, g.sx + g.dhx, g.sz + g.dhz)
    if ok and type(level) == "number" then
        return level
    end
    return nil
end

-- one tip call, counted by the bunker area when the tip function does not report the litres it put down
local function tipMeasured(g, t, liters, fillTypeIndex, variantIndex, piece)
    local before = areaLevel(g, fillTypeIndex)
    local dropped, raw = tipLine(g, t, liters, fillTypeIndex, variantIndex, piece)
    if dropped <= 0 and before ~= nil then
        local after = areaLevel(g, fillTypeIndex)
        if after ~= nil and after - before > 0.5 then
            dropped = after - before
        end
    end
    return dropped, raw
end

-- puts litres of chaff into the bunker, row after row along its length, until it is full. Returns the litres placed.
function AutoHarvest.fillBunker(bunker, liters, fillTypeIndex)
    local g = bunkerGeometry(bunker)
    if g == nil or g.length < 1 then
        return 0
    end
    local variant = AutoHarvest.TIP_VARIANTS[AutoHarvest.tipVariant] or AutoHarvest.TIP_VARIANTS[1]
    local pieces = pieceCount(g, variant)
    local steps = math.max(1, math.floor(g.length))
    local remaining, calls, idle = liters, 0, 0
    while remaining > 0.5 and calls < AutoHarvest.MAX_TIP_CALLS and idle < 2 do
        local sweep = 0
        for i = 0, steps - 1 do
            for piece = 1, pieces do
                if remaining <= 0.5 or calls >= AutoHarvest.MAX_TIP_CALLS then
                    break
                end
                local dropped = AutoHarvest.tipVariantMeasured and tipMeasured(g, (i + 0.5) / steps, math.min(remaining, AutoHarvest.TIP_CHUNK), fillTypeIndex, nil, piece) or tipLine(g, (i + 0.5) / steps, math.min(remaining, AutoHarvest.TIP_CHUNK), fillTypeIndex, nil, piece)
                calls = calls + 1
                if dropped > 0 then
                    remaining = remaining - dropped
                    sweep = sweep + dropped
                end
            end
            if remaining <= 0.5 or calls >= AutoHarvest.MAX_TIP_CALLS then
                break
            end
        end
        idle = sweep < 1 and idle + 1 or 0
    end
    return liters - math.max(remaining, 0)
end

-- a small test amount: does the bunker take the chaff at all? Tries the tip variants, keeps the first that works.
function AutoHarvest.probeBunker(bunker, fillTypeIndex)
    local g = bunkerGeometry(bunker)
    if g == nil then
        logWarning("bunker silo without a usable area")
        return 0
    end
    -- the test amount must be well above the smallest amount the height map can hold
    local probeLiters = AutoHarvest.PROBE_LITERS
    local manager = g_densityMapHeightManager
    if manager ~= nil and manager.getMinValidLiterValue ~= nil then
        local ok, minValid = pcall(manager.getMinValidLiterValue, manager, fillTypeIndex)
        if ok and type(minValid) == "number" then
            probeLiters = math.max(probeLiters, minValid * 4)
        end
    end
    local vehicles = AutoHarvest.getTipVehicles()
    local tried = 0
    local raws = {}
    for vehicleIndex, vehicle in ipairs(vehicles) do
        AutoHarvest.tipVehicle = vehicle
        for index, variant in ipairs(AutoHarvest.TIP_VARIANTS) do
            tried = tried + 1
            local before = areaLevel(g, fillTypeIndex)
            local dropped, raw = tipLine(g, 0.5, probeLiters, fillTypeIndex, index)
            if #raws < 4 then
                raws[#raws + 1] = tostring(raw)
            end
            local measured = false
            if dropped <= 0 and before ~= nil then
                -- the function may put the chaff down and still report nothing: look at the bunker itself
                local after = areaLevel(g, fillTypeIndex)
                if after ~= nil and after - before > 0.5 then
                    dropped = after - before
                    measured = true
                end
            end
            if dropped > 0 then
                AutoHarvest.tipVariant = index
                AutoHarvest.tipVariantMeasured = measured
                logInfo(string.format("bunker silo takes the chaff (%s, %s%s)", variant.name, vehicle and "with a vehicle" or "without a vehicle", measured and ", counted in the bunker" or ""))
                return dropped
            end
        end
    end
    AutoHarvest.tipVehicle = false
    local accepted = {}
    if type(bunker.acceptedFillTypes) == "table" and g_fillTypeManager ~= nil and g_fillTypeManager.getFillTypeNameByIndex ~= nil then
        for index, yes in pairs(bunker.acceptedFillTypes) do
            if yes then
                accepted[#accepted + 1] = tostring(g_fillTypeManager:getFillTypeNameByIndex(index))
            end
        end
    end
    local canTip = "?"
    if DensityMapHeightUtil.getCanTipToGround ~= nil then
        local ok, can = pcall(DensityMapHeightUtil.getCanTipToGround, fillTypeIndex)
        canTip = ok and tostring(can) or "error"
    end
    logWarning(string.format("bunker silo did not take the chaff: area start %.1f / %.1f / %.1f, length %.1f m, width %.1f m, state %s, fill level %s, accepts [%s], canTipToGround(chaff) %s, %d tries, vehicles tried %d, answers [%s], min litres %s",
        g.sx, g.sy, g.sz, g.length, g.width, tostring(bunker.state), tostring(bunker.fillLevel), table.concat(accepted, " "), canTip, tried, #vehicles, table.concat(raws, " "), tostring(manager ~= nil and manager.getMinValidLiterValue ~= nil and manager:getMinValidLiterValue(fillTypeIndex) or "?")))
    return 0
end

-- the farmer would drive over the silage: the bunker counts as compacted. It is NOT closed: the player covers it himself.
function AutoHarvest.compactAndClose(bunker)
    pcall(bunker.updateFillLevel, bunker)
    if bunker.state ~= BunkerSilo.STATE_FILL or (bunker.fillLevel or 0) <= 0 then
        return false
    end
    bunker.compactedFillLevel = bunker.fillLevel
    if bunker.updateCompacting ~= nil then
        pcall(bunker.updateCompacting, bunker, bunker.compactedFillLevel)
    end
    if (bunker.compactedPercent or 0) < 100 then
        bunker.compactedPercent = 100
    end
    return false
end

AutoHarvest.pendingBunkers = {}
AutoHarvest.dialogTimer = nil

function AutoHarvest:update(dt)
    if #AutoHarvest.pendingBunkers > 0 then
        local keep = {}
        for _, entry in ipairs(AutoHarvest.pendingBunkers) do
            entry.timer = entry.timer - dt
            if entry.timer <= 0 then
                local ok, closed = pcall(AutoHarvest.compactAndClose, entry.bunker)
                if not ok then
                    logWarning("closing the bunker silo failed: " .. tostring(closed))
                elseif not closed then
                    logInfo("the bunker silo was left open (empty or not ready)")
                end
            else
                keep[#keep + 1] = entry
            end
        end
        AutoHarvest.pendingBunkers = keep
    end

    if AutoHarvest.dialogTimer ~= nil then
        AutoHarvest.dialogTimer = AutoHarvest.dialogTimer - dt
        if AutoHarvest.dialogTimer <= 0 then
            AutoHarvest.dialogTimer = nil
            AutoHarvest.showSilageQuestion()
        end
    end
end

-- ---------------------------------------------------------------------------
-- Main job (runs on the server)
-- ---------------------------------------------------------------------------

-- grass, alfalfa, clover as silage: cut it and put the cut crop straight into the bunker silo (like a forage wagon)
function AutoHarvest.runMowSilage(result, farmlandId, farmId, pts, found, fillType, factor)
    local S = AutoHarvest.STATUS
    local fruit = found.fruit
    local bunkers = AutoHarvest.getBunkers(farmId)
    if #bunkers == 0 then
        result.status = S.NO_BUNKER
        return result
    end
    if result.dryRun then
        return result
    end
    if not AutoHarvest.canPay(farmId, result.cost) then
        result.status = S.NO_MONEY
        return result
    end
    -- the bunker silo takes grass windrows and chaff, but not every windrow type (alfalfa, for example): the types are tried one after the other
    local candidates = { fillType }
    for _, other in ipairs({ FillType.GRASS_WINDROW, FillType.CHAFF }) do
        if other ~= nil and other ~= fillType then
            candidates[#candidates + 1] = other
        end
    end
    local usable, probed = {}, 0
    for _, candidate in ipairs(candidates) do
        for _, bunker in ipairs(bunkers) do
            local dropped = AutoHarvest.probeBunker(bunker, candidate)
            if dropped > 0 then
                probed = dropped
                usable[1] = bunker
                fillType = candidate
                result.fillType = candidate
                break
            end
        end
        if #usable > 0 then
            break
        end
    end
    if #usable == 0 then
        result.status = S.SILAGE_FAIL
        return result
    end
    for _, bunker in ipairs(bunkers) do
        if bunker ~= usable[1] then
            usable[#usable + 1] = bunker
        end
    end

    AutoHarvest.charge(farmId, result.cost)
    local areaSum, multiplierSum = AutoHarvest.cutField(farmlandId, pts, fruit, false, true)
    local liters = 0
    if g_fruitTypeManager.getFruitTypeAreaLiters ~= nil then
        liters = (g_fruitTypeManager:getFruitTypeAreaLiters(fruit, multiplierSum, true) or 0) * factor
    end
    result.liters = math.floor(liters)
    if liters <= 0 or areaSum <= 0 then
        result.status = S.NOTHING
        return result
    end
    local remaining = math.max(liters - probed, 0)
    local placed = probed
    for _, bunker in ipairs(usable) do
        if remaining <= 0.5 then
            break
        end
        local part = AutoHarvest.fillBunker(bunker, remaining, fillType)
        remaining = remaining - part
        placed = placed + part
        AutoHarvest.pendingBunkers[#AutoHarvest.pendingBunkers + 1] = { bunker = bunker, timer = AutoHarvest.FINISH_DELAY }
    end
    local known = false
    for _, entry in ipairs(AutoHarvest.pendingBunkers) do
        known = known or entry.bunker == usable[1]
    end
    if not known then
        AutoHarvest.pendingBunkers[#AutoHarvest.pendingBunkers + 1] = { bunker = usable[1], timer = AutoHarvest.FINISH_DELAY }
    end
    result.stored = math.floor(placed)
    result.sold = 0
    AutoHarvest.totalJobs = (AutoHarvest.totalJobs or 0) + 1
    return result
end

-- grass: cut it and lay the windrows on the ground (the same as a mower)
function AutoHarvest.runMow(result, farmlandId, farmId, pts, found, silage)
    local S = AutoHarvest.STATUS
    local fruit = found.fruit
    local fillType, factor = AutoHarvest.getMowConversion(fruit)
    result.mowed = silage ~= true
    result.silage = silage == true
    result.fillType = fillType
    result.rows = found.rows
    result.cost = found.rows * AutoHarvest.pricePerRow

    if silage == true then
        return AutoHarvest.runMowSilage(result, farmlandId, farmId, pts, found, fillType, factor)
    end
    if result.dryRun then
        return result
    end
    if not AutoHarvest.canPay(farmId, result.cost) then
        result.status = S.NO_MONEY
        return result
    end

    local pieces, windrows = AutoHarvest.planWindrows(farmlandId, pts)
    if #pieces == 0 then
        result.status = S.NOTHING
        return result
    end
    -- before anything is cut: does the ground take the windrow?
    local probed = AutoHarvest.probeWindrow(pieces, fillType)
    if probed <= 0 then
        logWarning(string.format("the ground did not take the grass windrow (fill type %s, %d pieces)", tostring(fillType), #pieces))
        result.status = S.MOW_FAIL
        return result
    end

    AutoHarvest.charge(farmId, result.cost)
    local areaSum, multiplierSum = AutoHarvest.cutField(farmlandId, pts, fruit, false, true)
    local liters = 0
    if g_fruitTypeManager.getFruitTypeAreaLiters ~= nil then
        liters = (g_fruitTypeManager:getFruitTypeAreaLiters(fruit, multiplierSum, true) or 0) * factor
    end
    result.liters = math.floor(liters)
    if liters <= 0 or areaSum <= 0 then
        result.status = S.NOTHING
        return result
    end
    local placed = AutoHarvest.layWindrows(pieces, liters, fillType, probed)
    result.stored = math.floor(placed)
    result.windrows = windrows
    AutoHarvest.totalJobs = (AutoHarvest.totalJobs or 0) + 1
    return result
end

-- cereals: the combine leaves the straw in windrows, so does the harvest (best effort, never stops the harvest)
function AutoHarvest.layStraw(farmlandId, pts, desc, areaSum)
    if desc == nil or not desc.hasWindrow or desc.windrowFillType == nil then
        return 0
    end
    local strawType = desc.windrowFillType.index
    local name = tostring(desc.windrowFillType.name or "")
    if strawType == nil or not string.find(string.upper(name), "STRAW", 1, true) then
        return 0
    end
    local perSqm = desc.windrowLiterPerSqm or 0
    local liters = perSqm * (areaSum or 0)
    if liters <= 1 then
        return 0
    end
    local pieces = AutoHarvest.planWindrows(farmlandId, pts)
    if #pieces == 0 then
        return 0
    end
    local probed = AutoHarvest.probeWindrow(pieces, strawType)
    if probed <= 0 then
        logWarning(string.format("the ground did not take the straw windrow (fill type %s, %d pieces)", tostring(strawType), #pieces))
        return 0
    end
    local placed = AutoHarvest.layWindrows(pieces, liters, strawType, probed)
    logInfo(string.format("straw windrow laid: %d of %d litres", math.floor(placed), math.floor(liters)))
    return placed
end

function AutoHarvest.run(farmlandId, farmId, silage, dryRun)
    local S = AutoHarvest.STATUS
    local result = {
        status = S.OK, farmlandId = farmlandId or 0, fillType = 0, liters = 0, stored = 0, sold = 0, income = 0,
        rows = 0, cost = 0, silage = false, dryRun = dryRun == true,
    }

    local farmland = g_farmlandManager:getFarmlandById(farmlandId)
    if farmland == nil then
        result.status = S.BAD_FARMLAND
        return result
    end
    if farmId == nil or farmId == noOwnerFarmId() or g_farmlandManager:getFarmlandOwner(farmlandId) ~= farmId then
        result.status = S.NOT_OWNER
        return result
    end
    local pts = AutoHarvest.getFieldPolygon(AutoHarvest.getFarmlandField(farmland))
    if #pts < 3 then
        result.status = S.NO_FIELD
        return result
    end

    -- corn is cut earlier for silage, so the crop is looked for with the forage growth states
    local wantSilage = silage == true
    local mowSilage = wantSilage
    local found = AutoHarvest.detect(farmlandId, pts, wantSilage)
    if found ~= nil and wantSilage and (found.fruit == nil or not AutoHarvest.isCorn(found.fruit)) then
        -- silage from the harvester only exists for corn: grass and alfalfa go to the bunker as cut crop, the rest is harvested normally
        wantSilage = false
        found = AutoHarvest.detect(farmlandId, pts, false)
    end
    if found == nil then
        result.status = S.NO_CROP
        return result
    end
    if found.fruit == nil then
        -- no crop to harvest: is there grass to mow?
        local grass = AutoHarvest.detect(farmlandId, pts, false, nil, true)
        if grass ~= nil and grass.fruit ~= nil then
            return AutoHarvest.runMow(result, farmlandId, farmId, pts, grass, mowSilage)
        end
        result.status = (found.growing > 0 or (grass ~= nil and grass.growing > 0)) and S.NOT_READY or S.NO_CROP
        return result
    end

    local fruit = found.fruit
    local desc = g_fruitTypeManager:getFruitTypeByIndex(fruit)
    local grainType = g_fruitTypeManager:getFillTypeIndexByFruitTypeIndex(fruit)
    result.fillType = grainType
    result.rows = found.rows
    result.cost = found.rows * AutoHarvest.pricePerRow
    result.silage = wantSilage

    local bunkers = {}
    if wantSilage then
        bunkers = AutoHarvest.getBunkers(farmId)
        if #bunkers == 0 then
            result.status = S.NO_BUNKER
            return result
        end
        local fillType = AutoHarvest.getForageConversion(fruit)
        result.fillType = fillType
    end

    if result.dryRun then
        return result
    end
    if not AutoHarvest.canPay(farmId, result.cost) then
        result.status = S.NO_MONEY
        return result
    end

    -- before anything is cut: does the bunker silo take the chaff?
    local chaffType, factor = grainType, 1
    local usable = {}
    local probed = 0
    if wantSilage then
        chaffType, factor = AutoHarvest.getForageConversion(fruit)
        for _, bunker in ipairs(bunkers) do
            local dropped = AutoHarvest.probeBunker(bunker, chaffType)
            if dropped > 0 then
                probed = probed + dropped
                usable[#usable + 1] = bunker
                break
            end
        end
        if #usable == 0 then
            result.status = S.SILAGE_FAIL
            return result
        end
        for _, bunker in ipairs(bunkers) do
            if bunker ~= usable[1] then
                usable[#usable + 1] = bunker
            end
        end
    end

    AutoHarvest.charge(farmId, result.cost)
    local areaSum, multiplierSum = AutoHarvest.cutField(farmlandId, pts, fruit, wantSilage)
    if not wantSilage then
        local okStraw, errStraw = pcall(AutoHarvest.layStraw, farmlandId, pts, desc, areaSum)
        if not okStraw then
            logWarning("straw: " .. tostring(errStraw))
        end
    end
    local liters = AutoHarvest.getLiters(fruit, multiplierSum) * factor
    result.liters = math.floor(liters)
    if liters <= 0 or areaSum <= 0 then
        result.status = S.NOTHING
        return result
    end

    if wantSilage then
        local remaining = math.max(liters - probed, 0)      -- the test amount lies in the bunker already
        local placed = probed
        for _, bunker in ipairs(usable) do
            if remaining <= 0.5 then
                break
            end
            local part = AutoHarvest.fillBunker(bunker, remaining, chaffType)
            remaining = remaining - part
            placed = placed + part
            AutoHarvest.pendingBunkers[#AutoHarvest.pendingBunkers + 1] = { bunker = bunker, timer = AutoHarvest.FINISH_DELAY }
        end
        if probed > 0 and usable[1] ~= nil then
            local known = false
            for _, entry in ipairs(AutoHarvest.pendingBunkers) do
                known = known or entry.bunker == usable[1]
            end
            if not known then
                AutoHarvest.pendingBunkers[#AutoHarvest.pendingBunkers + 1] = { bunker = usable[1], timer = AutoHarvest.FINISH_DELAY }
            end
        end
        result.stored = math.floor(placed)
        result.sold = math.floor(math.max(remaining, 0))
        result.income = AutoHarvest.sell(farmId, chaffType, math.max(remaining, 0))
    else
        local stored = AutoHarvest.storeInSilos(farmId, grainType, liters)
        local rest = liters - stored
        result.stored = math.floor(stored)
        result.sold = math.floor(math.max(rest, 0))
        result.income = AutoHarvest.sell(farmId, grainType, math.max(rest, 0))
    end

    AutoHarvest.totalJobs = (AutoHarvest.totalJobs or 0) + 1
    return result
end

-- ---------------------------------------------------------------------------
-- Result message
-- ---------------------------------------------------------------------------

local function fillTypeTitle(fillTypeIndex)
    if g_fillTypeManager ~= nil and g_fillTypeManager.getFillTypeTitleByIndex ~= nil then
        return g_fillTypeManager:getFillTypeTitleByIndex(fillTypeIndex) or "?"
    end
    return tostring(fillTypeIndex)
end

function AutoHarvest.formatResult(r)
    local S = AutoHarvest.STATUS
    local id = tostring(r.farmlandId)
    if r.status == S.OK and r.mowed then
        if r.dryRun then
            return string.format(getText("autoharvest_previewMow"), id, r.rows, formatMoney(r.cost))
        end
        local text = string.format(getText("autoharvest_doneMow"), id, r.liters, r.windrows or 0)
        if r.cost > 0 then
            text = text .. " " .. string.format(getText("autoharvest_paid"), formatMoney(r.cost))
        end
        return text
    elseif r.status == S.OK then
        if r.dryRun then
            local key = r.silage and "autoharvest_previewSilage" or "autoharvest_preview"
            return string.format(getText(key), id, fillTypeTitle(r.fillType), r.rows, formatMoney(r.cost))
        end
        local text = string.format(getText(r.silage and "autoharvest_doneSilage" or "autoharvest_done"), id, r.liters, fillTypeTitle(r.fillType))
        if r.silage then
            text = text .. " " .. string.format(getText("autoharvest_inBunker"), r.stored)
        elseif r.stored > 0 then
            text = text .. " " .. string.format(getText("autoharvest_stored"), r.stored)
        end
        -- a small rest that did not fit into the bunker silo is not worth a remark
        if r.sold > 0 and not (r.silage and r.sold < 1000) then
            text = text .. " " .. string.format(getText("autoharvest_sold"), r.sold, formatMoney(r.income))
        end
        if r.cost > 0 then
            text = text .. " " .. string.format(getText("autoharvest_cost"), formatMoney(r.cost), r.rows)
        end
        return text
    elseif r.status == S.NOT_OWNER then
        return getText("autoharvest_notOwner")
    elseif r.status == S.NO_FIELD then
        return string.format(getText("autoharvest_noField"), id)
    elseif r.status == S.NO_CROP then
        return string.format(getText("autoharvest_noCrop"), id)
    elseif r.status == S.NOT_READY then
        return string.format(getText("autoharvest_notReady"), id)
    elseif r.status == S.NO_MONEY then
        return string.format(getText("autoharvest_noMoney"), id, formatMoney(r.cost), r.rows)
    elseif r.status == S.NO_BUNKER then
        return string.format(getText("autoharvest_noBunker"), id)
    elseif r.status == S.SILAGE_FAIL then
        return string.format(getText("autoharvest_silageFail"), id)
    elseif r.status == S.NOTHING then
        return string.format(getText("autoharvest_nothing"), id)
    elseif r.status == S.MOW_FAIL then
        return string.format(getText("autoharvest_mowFail"), id)
    end
    return getText("autoharvest_badFarmland")
end

function AutoHarvest.showResult(r)
    AutoHarvest.notify(AutoHarvest.formatResult(r))
end

-- ---------------------------------------------------------------------------
-- Network events
-- ---------------------------------------------------------------------------

-- client -> server
AutoHarvestRequestEvent = {}
local AutoHarvestRequestEvent_mt = Class(AutoHarvestRequestEvent, Event)
InitEventClass(AutoHarvestRequestEvent, "AutoHarvestRequestEvent")

function AutoHarvestRequestEvent.emptyNew()
    return Event.new(AutoHarvestRequestEvent_mt)
end

function AutoHarvestRequestEvent.new(farmlandId, silage, dryRun)
    local self = AutoHarvestRequestEvent.emptyNew()
    self.farmlandId = farmlandId
    self.silage = silage == true
    self.dryRun = dryRun == true
    return self
end

function AutoHarvestRequestEvent:readStream(streamId, connection)
    self.farmlandId = streamReadInt32(streamId)
    self.silage = streamReadBool(streamId)
    self.dryRun = streamReadBool(streamId)
    self:run(connection)
end

function AutoHarvestRequestEvent:writeStream(streamId, connection)
    streamWriteInt32(streamId, self.farmlandId)
    streamWriteBool(streamId, self.silage)
    streamWriteBool(streamId, self.dryRun)
end

function AutoHarvestRequestEvent:run(connection)
    if connection:getIsServer() then
        return
    end
    -- the farm comes from the connection, never from the client
    local farmId = nil
    local userId = g_currentMission.userManager:getUserIdByConnection(connection)
    if userId ~= nil then
        local farm = g_farmManager:getFarmByUserId(userId)
        if farm ~= nil then
            farmId = farm.farmId
        end
    end
    local result = AutoHarvest.run(self.farmlandId, farmId, self.silage, self.dryRun)
    connection:sendEvent(AutoHarvestResultEvent.new(result))
end

-- server -> the client that asked
AutoHarvestResultEvent = {}
local AutoHarvestResultEvent_mt = Class(AutoHarvestResultEvent, Event)
InitEventClass(AutoHarvestResultEvent, "AutoHarvestResultEvent")

function AutoHarvestResultEvent.emptyNew()
    return Event.new(AutoHarvestResultEvent_mt)
end

function AutoHarvestResultEvent.new(r)
    local self = AutoHarvestResultEvent.emptyNew()
    self.r = r
    return self
end

function AutoHarvestResultEvent:readStream(streamId, connection)
    self.r = {
        status = streamReadUInt8(streamId),
        farmlandId = streamReadInt32(streamId),
        fillType = streamReadInt32(streamId),
        liters = streamReadInt32(streamId),
        stored = streamReadInt32(streamId),
        sold = streamReadInt32(streamId),
        income = streamReadInt32(streamId),
        rows = streamReadInt32(streamId),
        cost = streamReadInt32(streamId),
        silage = streamReadBool(streamId),
        dryRun = streamReadBool(streamId),
        mowed = streamReadBool(streamId),
        windrows = streamReadInt32(streamId),
    }
    self:run(connection)
end

function AutoHarvestResultEvent:writeStream(streamId, connection)
    local r = self.r
    streamWriteUInt8(streamId, r.status)
    streamWriteInt32(streamId, r.farmlandId)
    streamWriteInt32(streamId, r.fillType or 0)
    streamWriteInt32(streamId, r.liters or 0)
    streamWriteInt32(streamId, r.stored or 0)
    streamWriteInt32(streamId, r.sold or 0)
    streamWriteInt32(streamId, r.income or 0)
    streamWriteInt32(streamId, r.rows or 0)
    streamWriteInt32(streamId, r.cost or 0)
    streamWriteBool(streamId, r.silage == true)
    streamWriteBool(streamId, r.dryRun == true)
    streamWriteBool(streamId, r.mowed == true)
    streamWriteInt32(streamId, r.windrows or 0)
end

function AutoHarvestResultEvent:run(connection)
    if connection:getIsServer() then
        AutoHarvest.showResult(self.r)
    end
end

-- entry point for the dialogs and the console
function AutoHarvest.request(farmlandId, silage, dryRun)
    local mission = g_currentMission
    if mission == nil or farmlandId == nil then
        return false
    end
    if mission:getIsServer() then
        local result = AutoHarvest.run(farmlandId, mission:getFarmId(), silage, dryRun)
        AutoHarvest.showResult(result)
    elseif g_client ~= nil then
        g_client:getServerConnection():sendEvent(AutoHarvestRequestEvent.new(farmlandId, silage, dryRun))
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Map menu: "Auto Harvest" under "Tag Place", with the questions
-- ---------------------------------------------------------------------------

function AutoHarvest.isOwnFarmland(farmland)
    if farmland == nil or g_currentMission == nil or g_farmlandManager == nil then
        return false
    end
    local farmId = g_currentMission:getFarmId()
    if farmId == nil or farmId == noOwnerFarmId() then
        return false
    end
    return g_farmlandManager:getFarmlandOwner(farmland.id) == farmId
end

-- moves every button with an id >= fromId one place down (ids and entries), to make room at fromId
local function makeRoomAt(actions, contextActions, fromId)
    for name, id in pairs(actions) do
        if type(id) == "number" and id >= fromId then
            actions[name] = id + 1
        end
    end
    local ids = {}
    for id in pairs(contextActions) do
        if type(id) == "number" and id >= fromId then
            ids[#ids + 1] = id
        end
    end
    table.sort(ids, function(a, b)
        return a > b
    end)
    for _, id in ipairs(ids) do
        contextActions[id + 1] = contextActions[id]
        contextActions[id] = nil
    end
end

function AutoHarvest.onLoadMapFinished(self, superFunc)
    superFunc(self)

    local actions = InGameMenuMapFrame.ACTIONS
    if actions == nil or self.contextActions == nil then
        logWarning("map menu has another layout, the Auto Harvest button is not available (console: autoHarvest)")
        return
    end

    if actions.AUTO_HARVEST == nil then
        if actions.AUTO_BALE ~= nil then
            -- Auto Bale is installed: the Auto Harvest button sits directly under the Auto Bale button
            local id = (actions.AUTO_BALE_SELL or actions.AUTO_BALE) + 1
            makeRoomAt(actions, self.contextActions, id)
            actions.AUTO_HARVEST = id
        else
            -- the id is appended at the end, so the ids of the base game buttons stay as they are
            -- (when Auto Bale is loaded later, it takes this place and moves Auto Harvest directly under itself)
            local count = 0
            for _ in pairs(actions) do
                count = count + 1
            end
            actions.AUTO_HARVEST = count + 1
        end
    end

    self.contextActions[actions.AUTO_HARVEST] = {
        title = getText("autoharvest_button"),
        callback = AutoHarvest.onButton,
        isActive = false,
    }
end

-- true when the field has a crop that can be harvested (cereals, corn for silage ...) or grass that can be mown.
-- The button is only shown then. The answer is kept for a second, the menu asks again and again.
local workCache = {}
function AutoHarvest.fieldHasWork(farmland)
    local now = g_time
    local cached = workCache[farmland.id]
    if cached ~= nil and now ~= nil and cached.time ~= nil and now - cached.time < 1000 then
        return cached.value
    end
    local value = false
    local ok = pcall(function()
        local pts = AutoHarvest.getFieldPolygon(AutoHarvest.getFarmlandField(farmland))
        if #pts < 3 then
            return
        end
        local step = AutoHarvest.SAMPLE_STEP * 3
        local crop = AutoHarvest.detect(farmland.id, pts, true, step)
        if crop ~= nil and crop.fruit ~= nil then
            value = true
            return
        end
        local grass = AutoHarvest.detect(farmland.id, pts, false, step, true)
        value = grass ~= nil and grass.fruit ~= nil
    end)
    if not ok then
        value = true        -- when the field cannot be read the button stays available
    end
    workCache[farmland.id] = { value = value, time = now }
    return value
end

function AutoHarvest.setMapInputContext(self, superFunc, ...)
    superFunc(self, ...)

    local actions = InGameMenuMapFrame.ACTIONS
    if actions == nil or actions.AUTO_HARVEST == nil or self.contextActions == nil then
        return
    end
    local action = self.contextActions[actions.AUTO_HARVEST]
    if action == nil then
        return
    end

    local farmland = self.selectedFarmland
    action.isActive = farmland ~= nil
        and AutoHarvest.isOwnFarmland(farmland)
        and AutoHarvest.getFarmlandField(farmland) ~= nil
        and AutoHarvest.fieldHasWork(farmland)
end

-- 1st question: "Are you sure?" (callback(target, yes) or callback(yes))
function AutoHarvest.onConfirm(first, second)
    local yes = second
    if second == nil then
        yes = first
    end
    local farmlandId = AutoHarvest.pendingFarmlandId
    if yes ~= true or farmlandId == nil then
        AutoHarvest.pendingFarmlandId = nil
        return
    end

    -- corn: the 2nd question follows. The crop is read here on the client, only to decide the question.
    local isCorn = false
    local farmland = g_farmlandManager:getFarmlandById(farmlandId)
    local pts = AutoHarvest.getFieldPolygon(AutoHarvest.getFarmlandField(farmland))
    if #pts >= 3 then
        local ok, found = pcall(AutoHarvest.detect, farmlandId, pts, true, AutoHarvest.SAMPLE_STEP * 3)
        isCorn = ok and found ~= nil and found.fruit ~= nil and AutoHarvest.isCorn(found.fruit)
    end

    -- grass, alfalfa and clover (nothing else to harvest on the field): silage is possible, too
    local isGrass = false
    if not isCorn and #pts >= 3 then
        local okCrop, crop = pcall(AutoHarvest.detect, farmlandId, pts, true, AutoHarvest.SAMPLE_STEP * 3)
        if okCrop and crop ~= nil and crop.fruit == nil then
            local okGrass, grass = pcall(AutoHarvest.detect, farmlandId, pts, false, AutoHarvest.SAMPLE_STEP * 3, true)
            isGrass = okGrass and grass ~= nil and grass.fruit ~= nil
        end
    end
    AutoHarvest.pendingGrassQuestion = isGrass

    if isCorn or isGrass then
        -- the first dialog closes after this callback, so the next one opens a moment later
        AutoHarvest.dialogTimer = AutoHarvest.DIALOG_DELAY
        if addModEventListener == nil then
            AutoHarvest.dialogTimer = nil
            AutoHarvest.showSilageQuestion()
        end
    else
        AutoHarvest.pendingFarmlandId = nil
        AutoHarvest.request(farmlandId, false, false)
    end
end

function AutoHarvest.showSilageQuestion()
    local farmlandId = AutoHarvest.pendingFarmlandId
    if farmlandId == nil then
        return
    end
    if YesNoDialog ~= nil and YesNoDialog.show ~= nil then
        local key = AutoHarvest.pendingGrassQuestion and "autoharvest_silageQuestionGrass" or "autoharvest_silageQuestion"
        YesNoDialog.show(AutoHarvest.onSilage, AutoHarvest, string.format(getText(key), tostring(farmlandId)), getText("autoharvest_button"))
    else
        AutoHarvest.onSilage(false)
    end
end

-- 2nd question: "Make silage?"
function AutoHarvest.onSilage(first, second)
    local yes = second
    if second == nil then
        yes = first
    end
    local farmlandId = AutoHarvest.pendingFarmlandId
    AutoHarvest.pendingFarmlandId = nil
    if farmlandId ~= nil then
        AutoHarvest.request(farmlandId, yes == true, false)
    end
end

function AutoHarvest.onButton(frame, element)
    local farmland = frame.selectedFarmland

    -- the Auto Harvest menu is closed in every case
    if InGameMenuMapUtil ~= nil and InGameMenuMapUtil.hideContextBox ~= nil then
        InGameMenuMapUtil.hideContextBox(frame.contextBox)
        InGameMenuMapUtil.hideContextBox(frame.contextBoxPlayer)
        InGameMenuMapUtil.hideContextBox(frame.contextBoxFarmland)
    end

    if farmland ~= nil then
        if YesNoDialog ~= nil and YesNoDialog.show ~= nil then
            AutoHarvest.pendingFarmlandId = farmland.id
            YesNoDialog.show(AutoHarvest.onConfirm, AutoHarvest, string.format(getText("autoharvest_confirm"), tostring(farmland.id), formatMoney(AutoHarvest.pricePerRow)), getText("autoharvest_button"))
        else
            AutoHarvest.request(farmland.id, false, false)
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Console
-- ---------------------------------------------------------------------------

local function getPlayerFarmlandId()
    local x, z
    if g_localPlayer ~= nil and g_localPlayer.getPosition ~= nil then
        local px, _, pz = g_localPlayer:getPosition()
        x, z = px, pz
    end
    local vehicle = g_currentMission ~= nil and g_currentMission.controlledVehicle or nil
    if vehicle ~= nil and vehicle.rootNode ~= nil then
        local vx, _, vz = getWorldTranslation(vehicle.rootNode)
        x, z = vx, vz
    end
    if x == nil then
        return nil
    end
    return g_farmlandManager:getFarmlandIdAtWorldPosition(x, z)
end

local function parseArgs(...)
    local id, silage
    for _, a in ipairs({ ... }) do
        if tonumber(a) ~= nil then
            id = tonumber(a)
        elseif tostring(a):lower() == "silage" then
            silage = true
        end
    end
    return id or getPlayerFarmlandId(), silage == true
end

-- autoHarvest [farmlandId] [silage]: same as the button, without the questions
function AutoHarvest:consoleRun(...)
    local id, silage = parseArgs(...)
    if id == nil or id == 0 then
        return "Usage: autoHarvest [farmlandId] [silage] (stand on your field or give the farmland number)"
    end
    AutoHarvest.request(id, silage, false)
    return "Auto Harvest started for farmland " .. tostring(id) .. (silage and " (silage)" or "")
end

-- autoHarvestScan [farmlandId] [silage]: only looks, changes nothing
function AutoHarvest:consoleScan(...)
    local id, silage = parseArgs(...)
    if id == nil or id == 0 then
        return "Usage: autoHarvestScan [farmlandId] [silage]"
    end
    AutoHarvest.request(id, silage, true)
    return "Auto Harvest scan (no changes) for farmland " .. tostring(id)
end

function AutoHarvest:consolePrice(value)
    if value ~= nil then
        local price = tonumber(value)
        if price == nil or price < 0 then
            return "Usage: autoHarvestPrice [money per row]"
        end
        AutoHarvest.pricePerRow = math.floor(price)
    end
    return "Auto Harvest costs " .. formatMoney(AutoHarvest.pricePerRow) .. " per row of " .. tostring(AutoHarvest.ROW_WIDTH) .. " m. Usage: autoHarvestPrice [amount]"
end

function AutoHarvest:consoleInfo()
    local lines = {}
    local actions = InGameMenuMapFrame ~= nil and InGameMenuMapFrame.ACTIONS or nil
    lines[#lines + 1] = "AutoHarvest | map button id: " .. tostring(actions ~= nil and actions.AUTO_HARVEST or "NOT REGISTERED")
        .. " | price per row: " .. tostring(AutoHarvest.pricePerRow) .. " | jobs: " .. tostring(AutoHarvest.totalJobs or 0)
    local farmId = g_currentMission ~= nil and g_currentMission:getFarmId() or nil
    if farmId ~= nil and g_currentMission.placeableSystem ~= nil then
        local silos = #AutoHarvest.getOwnedPlaceables(farmId, "spec_silo")
        local bunkers = #AutoHarvest.getBunkers(farmId)
        lines[#lines + 1] = string.format("your farm: %d silos, %d bunker silos open for filling", silos, bunkers)
    end
    if FruitType ~= nil and FruitType.MAIZE ~= nil then
        local fillType, factor, name = AutoHarvest.getForageConversion(FruitType.MAIZE)
        lines[#lines + 1] = string.format("corn to chaff: factor %s (converter %s)", tostring(factor), tostring(name or "NOT FOUND, factor 1 is used"))
    end
    return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- Hooks (installed once when the mod is loaded)
-- ---------------------------------------------------------------------------

if InGameMenuMapFrame ~= nil and InGameMenuMapFrame.onLoadMapFinished ~= nil and InGameMenuMapFrame.setMapInputContext ~= nil then
    InGameMenuMapFrame.onLoadMapFinished = Utils.overwrittenFunction(InGameMenuMapFrame.onLoadMapFinished, AutoHarvest.onLoadMapFinished)
    InGameMenuMapFrame.setMapInputContext = Utils.overwrittenFunction(InGameMenuMapFrame.setMapInputContext, AutoHarvest.setMapInputContext)
else
    logWarning("InGameMenuMapFrame not found, the Auto Harvest button is not available (console: autoHarvest)")
end

if addModEventListener ~= nil then
    addModEventListener(AutoHarvest)
end

addConsoleCommand("autoHarvest", "Harvest the field into the silos: autoHarvest [farmlandId] [silage]", "consoleRun", AutoHarvest)
addConsoleCommand("autoHarvestScan", "Look at the field and the price, changes nothing: autoHarvestScan [farmlandId] [silage]", "consoleScan", AutoHarvest)
addConsoleCommand("autoHarvestPrice", "Money per row: autoHarvestPrice [amount]", "consolePrice", AutoHarvest)
addConsoleCommand("autoHarvestInfo", "Show the Auto Harvest status", "consoleInfo", AutoHarvest)
