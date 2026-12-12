--
-- AutoSectionControlMap
-- Zeichnet die mit Herbizid behandelte Flaeche als gelbes Overlay auf die
-- Minimap - nur solange man in einem Gespann mit Herbizid in der Spritze sitzt.
--

AutoSectionControlMap = {}
local M = AutoSectionControlMap

M.ALPHA           = 0.45  -- Deckkraft des Overlays
M.MAX_SAMPLES     = 300   -- Kacheln pro Achse im sichtbaren Bereich (hoeher = kleinere Kacheln)
M.BOUNDS_INTERVAL = 250   -- ms zwischen Neuberechnung des sichtbaren Bereichs
M.TILE_OVERLAP    = 1.0   -- Hoehe der Streifen; auf 1.01 setzen, falls feine Luecken zwischen Zeilen erscheinen
M.ROTATION_SIGN   = 1     -- auf -1 setzen, falls die Kacheln entgegen der Karte gedreht sind
M.CIRCLE_CLIP     = 0.97  -- runde Minimap: Anteil des Kreisradius, der bemalt wird (kleiner = mehr Abstand zum Rand)

local modDirectory = g_currentModDirectory

M.COLOR = { 1.0, 0.85, 0.1 } -- gelb

-- Weltposition -> Kartenkoordinate (wie IngameMap:drawHotspot)
local function worldToMap(map, wx, wz)
    local sizeX = map.worldSizeX or 2048
    local sizeZ = map.worldSizeZ or 2048
    local offX = map.worldCenterOffsetX or sizeX * 0.5
    local offZ = map.worldCenterOffsetZ or sizeZ * 0.5
    local scale = map.mapExtensionScaleFactor or 0.5
    local extX = map.mapExtensionOffsetX or 0.25
    local extZ = map.mapExtensionOffsetZ or 0.25
    return (wx + offX) / sizeX * scale + extX, (wz + offZ) / sizeZ * scale + extZ
end

local function project(map, wx, wz, w, h)
    local ox, oz = worldToMap(map, wx, wz)
    local x, y, _, visible = map.layout:getMapObjectPosition(ox, oz, w, h, 0, false)
    return x, y, visible
end

-- Minimap: groesste sichtbare Entfernung um die Kamera suchen
local function findRadius(map, cx, cz)
    local function isVisible(d)
        local _, _, v1 = project(map, cx + d, cz, 0, 0)
        local _, _, v2 = project(map, cx - d, cz, 0, 0)
        local _, _, v3 = project(map, cx, cz + d, 0, 0)
        local _, _, v4 = project(map, cx, cz - d, 0, 0)
        return v1 or v2 or v3 or v4
    end

    local lo, hi = 10, 4096
    if not isVisible(lo) then
        return nil
    end
    if isVisible(hi) then
        return hi
    end
    for _ = 1, 14 do
        local mid = (lo + hi) * 0.5
        if isVisible(mid) then
            lo = mid
        else
            hi = mid
        end
    end
    return lo * 1.45 -- Ecken einer eckigen bzw. gedrehten Karte mitnehmen
end

-- Runde Minimap: Mittelpunkt und Radius des Kreises auf dem Bildschirm (Pixel).
-- Die Sichtbarkeit des Spiels gilt dort fuer das umgebende Quadrat, darum
-- suchen wir die Grenze in 16 Richtungen und nehmen die kleinste.
local function isCircleLayout(map)
    return IngameMapLayoutCircle ~= nil and map.layout ~= nil and map.layout.isa ~= nil
        and map.layout:isa(IngameMapLayoutCircle)
end

local function getMapCenterWorld(map)
    if map.normalizedPlayerPosX ~= nil and map.normalizedPlayerPosZ ~= nil and map.worldSizeX ~= nil then
        local sizeX = map.worldSizeX
        local sizeZ = map.worldSizeZ or sizeX
        local offX = map.worldCenterOffsetX or sizeX * 0.5
        local offZ = map.worldCenterOffsetZ or sizeZ * 0.5
        return map.normalizedPlayerPosX * sizeX - offX, map.normalizedPlayerPosZ * sizeZ - offZ
    end
    local camera = getCamera()
    if camera ~= nil and camera ~= 0 then
        local x, _, z = getWorldTranslation(camera)
        return x, z
    end
    return nil
end

local function findScreenCircle(map)
    local cx, cz = getMapCenterWorld(map)
    if cx == nil then
        return nil
    end
    local sx, sy, vis = project(map, cx, cz, 0, 0)
    if not vis or sx == nil then
        return nil
    end
    local W, H = g_screenWidth or 1920, g_screenHeight or 1080
    local best = nil
    for i = 0, 15 do
        local a = i * math.pi / 8
        local dx, dz = math.cos(a), math.sin(a)
        local lo, hi = 0, 4096
        local _, _, farVisible = project(map, cx + dx * hi, cz + dz * hi, 0, 0)
        if not farVisible then
            for _ = 1, 16 do
                local mid = (lo + hi) * 0.5
                local _, _, v = project(map, cx + dx * mid, cz + dz * mid, 0, 0)
                if v then
                    lo = mid
                else
                    hi = mid
                end
            end
            local bx, by = project(map, cx + dx * lo, cz + dz * lo, 0, 0)
            if bx ~= nil then
                local r = math.sqrt(((bx - sx) * W) ^ 2 + ((by - sy) * H) ^ 2)
                if best == nil or r < best then
                    best = r
                end
            end
        end
    end
    if best == nil then
        return nil
    end
    return { sx * W, sy * H, best * M.CIRCLE_CLIP }
end

local function updateBounds(map)
    M.bounds = nil
    local camera = getCamera()
    if camera == nil or camera == 0 then
        return
    end
    local cx, _, cz = getWorldTranslation(camera)
    local r = findRadius(map, cx, cz)
    if r ~= nil then
        M.bounds = { cx - r, cx + r, cz - r, cz + r }
    end
end

-- Fahrzeug, in dem der Spieler gerade sitzt (LS25 bzw. aeltere Variante)
local function getCurrentVehicle()
    if g_localPlayer ~= nil and g_localPlayer.getCurrentVehicle ~= nil then
        return g_localPlayer:getCurrentVehicle()
    end
    if g_currentMission ~= nil then
        return g_currentMission.controlledVehicle
    end
    return nil
end

local function sprayerHasHerbicide(vehicle)
    local herbicide = FillType.HERBICIDE
    -- eigener Tank der Spritze
    if vehicle.getSprayerFillUnitIndex ~= nil then
        local idx = vehicle:getSprayerFillUnitIndex()
        if idx ~= nil and vehicle:getFillUnitFillType(idx) == herbicide and vehicle:getFillUnitFillLevel(idx) > 0 then
            return true
        end
    end
    -- Versorgung aus einem anderen Tank (z.B. Fronttank), solange gespritzt wird
    local spec = vehicle.spec_sprayer
    if spec ~= nil and spec.workAreaParameters ~= nil
        and spec.workAreaParameters.sprayFillType == herbicide
        and (spec.workAreaParameters.sprayFillLevel or 0) > 0 then
        return true
    end
    return false
end

-- Sitzt der Spieler in einem Gespann mit einer Herbizid-Spritze?
function M.isHerbicideSprayerActive()
    local vehicle = getCurrentVehicle()
    if vehicle == nil then
        return false
    end
    local root = vehicle.rootVehicle or vehicle
    local vehicles = { root }
    if root.getChildVehicles ~= nil then
        vehicles = root:getChildVehicles()
    end
    for _, v in pairs(vehicles) do
        if v.spec_ascMod ~= nil and sprayerHasHerbicide(v) then
            return true
        end
    end
    return false
end

-- Behandelte Kacheln im sichtbaren Bereich suchen und in jeder Zeile zu
-- Streifen {xMitteErsteKachel, zMitte, anzahl} zusammenfassen.
-- Gesucht wird nur in Bloecken, die ueberhaupt behandelte Flaeche enthalten.
function M.rebuildRuns(ASC, grid)
    M.runs = {}
    if M.bounds == nil then
        return
    end

    local minX, maxX, minZ, maxZ = M.bounds[1], M.bounds[2], M.bounds[3], M.bounds[4]
    local span = math.max(maxX - minX, maxZ - minZ)
    local cs = ASC.CELL_SIZE

    -- Kachelgroesse nur in festen Stufen (1, 2, 4, 8 ... Zellen), damit das
    -- Raster nicht springt, wenn sich der sichtbare Bereich minimal aendert
    local step = cs
    while step < span / M.MAX_SAMPLES do
        step = step * 2
    end
    M.runStep = step

    local runs = M.runs
    local cellKey = ASC.cellKey
    local half = step * 0.5

    local function scanRow(z, xFrom, xTo)
        local sz = z + half
        local runStart, count = nil, 0
        for x = xFrom, xTo, step do
            local sx = x + half
            if grid[cellKey(sx, sz)] then
                if runStart == nil then
                    runStart, count = sx, 0
                end
                count = count + 1
            elseif runStart ~= nil then
                runs[#runs + 1] = { runStart, sz, count }
                runStart = nil
            end
        end
        if runStart ~= nil then
            runs[#runs + 1] = { runStart, sz, count }
        end
    end

    local blockSize = ASC.BLOCK_CELLS * cs
    if step > blockSize or ASC.getBlocks == nil then
        -- sehr weit herausgezoomt: einfach das ganze Raster abtasten
        local x0 = math.floor(minX / step) * step
        for z = math.floor(minZ / step) * step, maxZ, step do
            scanRow(z, x0, maxX)
        end
        return
    end

    local blocks = ASC.getBlocks(grid)
    local blockKeyFromCell = ASC.blockKeyFromCell
    local n = ASC.BLOCK_CELLS
    local bx0 = math.floor(math.floor(minX / cs) / n)
    local bx1 = math.floor(math.floor(maxX / cs) / n)
    local bz0 = math.floor(math.floor(minZ / cs) / n)
    local bz1 = math.floor(math.floor(maxZ / cs) / n)

    for bz = bz0, bz1 do
        for bx = bx0, bx1 do
            if blocks[blockKeyFromCell(bx * n, bz * n)] then
                local xFrom = bx * blockSize
                local zFrom = bz * blockSize
                for z = zFrom, zFrom + blockSize - step, step do
                    scanRow(z, xFrom, xFrom + blockSize - step)
                end
            end
        end
    end
end

function M.draw(map)
    local ASC = AutoSectionControl
    if ASC == nil or map == nil or map.layout == nil or map.isVisible == false then
        return
    end
    -- nur Minimap, nicht die grosse Karte im Menue
    if map.fullScreenLayout ~= nil and map.layout == map.fullScreenLayout then
        return
    end
    -- auch nicht in anderen Menues (KI-Helfer-Karte, Fahrzeuguebersicht, ...):
    -- die Minimap gibt es nur, solange kein Menue offen ist
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then
        return
    end
    if FillType == nil or FillType.HERBICIDE == nil then
        return
    end
    -- nur wenn Herbizid in der Spritze ist (gedrosselt pruefen)
    if M.vehicleCheckTime == nil or g_time - M.vehicleCheckTime > M.BOUNDS_INTERVAL then
        M.vehicleCheckTime = g_time
        M.showOverlay = M.isHerbicideSprayerActive()
    end
    if not M.showOverlay then
        return
    end
    -- nur einmal pro Frame zeichnen (draw und drawMapOnly koennen beide aufgerufen werden)
    if M.lastDrawTime == g_time then
        return
    end
    M.lastDrawTime = g_time

    local grid = ASC.coverage[FillType.HERBICIDE]
    if grid == nil or next(grid) == nil then
        return
    end

    if M.overlayId == nil then
        M.overlayId = createImageOverlay(modDirectory .. "overlay_pixel.dds")
    end
    if M.overlayId == nil or M.overlayId == 0 then
        return
    end

    -- Streifen neu aufbauen (gedrosselt, das Suchen ist der teure Teil)
    if M.boundsTime == nil or g_time - M.boundsTime > M.BOUNDS_INTERVAL or M.boundsLayout ~= map.layout then
        M.boundsTime = g_time
        M.boundsLayout = map.layout
        updateBounds(map)
        M.rebuildRuns(ASC, grid)
        M.circle = nil
        if isCircleLayout(map) then
            M.circle = findScreenCircle(map)
        end
    end
    if M.bounds == nil or M.runs == nil or #M.runs == 0 then
        return
    end

    local step = M.runStep

    -- Groesse und Drehung einer Kachel auf dem Bildschirm (in Pixeln rechnen,
    -- weil x und y in Bildschirmkoordinaten unterschiedlich skaliert sind)
    local cx, cz = (M.bounds[1] + M.bounds[2]) * 0.5, (M.bounds[3] + M.bounds[4]) * 0.5
    local px, py = project(map, cx, cz, 0, 0)
    local ax, ay = project(map, cx + step, cz, 0, 0)
    if px == nil or ax == nil then
        return
    end
    local screenW = g_screenWidth or 1920
    local screenH = g_screenHeight or 1080
    local vx = (ax - px) * screenW
    local vy = (ay - py) * screenH
    local lengthPx = math.sqrt(vx * vx + vy * vy)
    if lengthPx <= 0 then
        return
    end
    local tileW = lengthPx / screenW
    local tileH = lengthPx * M.TILE_OVERLAP / screenH
    local rotation = math.atan2(vy, vx) * M.ROTATION_SIGN
    local id = M.overlayId

    setOverlayColor(id, M.COLOR[1], M.COLOR[2], M.COLOR[3], M.ALPHA)

    -- Liegt der Kachelmittelpunkt sichtbar (und bei runder Karte ganz im Kreis)?
    local circle = M.circle
    local margin = lengthPx * 0.71 -- halbe Kachel-Diagonale in Pixeln
    local function isInside(wx, wz)
        local x, y, visible = project(map, wx, wz, 0, 0)
        if not visible then
            return false
        end
        if circle == nil then
            return true
        end
        local dx, dy = x * screenW - circle[1], y * screenH - circle[2]
        local r = circle[3] - margin
        return r > 0 and dx * dx + dy * dy <= r * r
    end

    for _, run in ipairs(M.runs) do
        local xStart, z, count = run[1], run[2], run[3]
        local xEnd = xStart + (count - 1) * step
        local startVisible = isInside(xStart, z)
        local endVisible = isInside(xEnd, z)

        if startVisible and endVisible then
            -- ganzer Streifen sichtbar: ein einziges Rechteck
            local w = tileW * count
            setOverlayRotation(id, rotation, w * 0.5, tileH * 0.5)
            local screenX, screenY = project(map, (xStart + xEnd) * 0.5, z, w, tileH)
            renderOverlay(id, screenX, screenY, w, tileH)
        elseif startVisible or endVisible then
            -- Streifen am Kartenrand: kachelweise, damit nichts ueber den Rand ragt
            setOverlayRotation(id, rotation, tileW * 0.5, tileH * 0.5)
            for i = 0, count - 1 do
                local wx = xStart + i * step
                if isInside(wx, z) then
                    local screenX, screenY = project(map, wx, z, tileW, tileH)
                    renderOverlay(id, screenX, screenY, tileW, tileH)
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Einhaengen
---------------------------------------------------------------------------
local function hook(name)
    if IngameMap == nil or IngameMap[name] == nil then
        return false
    end
    IngameMap[name] = Utils.appendedFunction(IngameMap[name], function(self, ...)
        if M.failed then
            return
        end
        local ok, err = pcall(M.draw, self)
        if not ok then
            M.failed = true
            Logging.error("[AutoSectionControl] Karten-Overlay deaktiviert: %s", tostring(err))
        end
    end)
    return true
end

local hookedMap = hook("drawMapOnly")
local hookedDraw = hook("draw")
if not hookedMap and not hookedDraw then
    Logging.warning("[AutoSectionControl] IngameMap nicht gefunden - kein Karten-Overlay.")
end
