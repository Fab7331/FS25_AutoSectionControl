--
-- AutoSectionControl
-- Automatische Teilbreitenschaltung fuer alle Feldspritzen (LS25),
-- unabhaengig vom Fuellgut (Herbizid, Fluessigduenger, Kalk, ...).
--
-- Prinzip:
--  * Die Flaeche, die eine Spritze tatsaechlich behandelt, wird in einem
--    Raster (1 m Zellen, getrennt pro Fuellgut) gespeichert.
--  * Vor jeder Teilbreite wird ein Stueck vorausgeschaut (abhaengig von der
--    Geschwindigkeit). Ist dort schon alles behandelt oder kein Feld mehr,
--    schaltet die Teilbreite ab, sonst wieder ein.
--  * Spritzen mit Teilbreiten (VariableWorkWidth): LS25 schaltet Teilbreiten
--    pro Seite von aussen nach innen (setSectionsActive(links, rechts)).
--    Genau so steuert der Mod sie an. Ist alles behandelt, wird das ganze
--    Gestaenge abgeschaltet.
--  * Spritzen ohne Teilbreiten: jede Arbeitsflaeche wird einzeln geschaltet.
--

AutoSectionControl = {}
local ASC = AutoSectionControl

---------------------------------------------------------------------------
-- Einstellungen
---------------------------------------------------------------------------
ASC.CELL_SIZE           = 1.0   -- Rastergroesse in Metern
ASC.SAMPLE_STEP         = 0.5   -- Abtastschritt beim Markieren (m)
ASC.CHECK_STEP          = 0.25  -- Abtastschritt beim Vorausschauen (m) - fein, damit keine Kleinigkeit uebersehen wird
ASC.REACTION_TIME       = 0.7   -- Vorausschau in Sekunden Fahrzeit (Ventil-Verzoegerung)
ASC.LOOKAHEAD_BASE      = 1.0   -- Zusaetzliche feste Vorausschau (m)
-- Teilbreite schaltet erst ab, wenn in ihrem Bereich NICHTS mehr zu spritzen ist,
-- und sofort wieder ein, sobald auch nur eine Kleinigkeit zu spritzen ist.
ASC.ON_THRESHOLD        = 0     -- Einschalten, wenn mehr als 0 % vor der Teilbreite unbehandelt sind
ASC.OFF_THRESHOLD       = 0     -- Ausschalten nur, wenn 0 % vor der Teilbreite unbehandelt sind
ASC.EDGE_INSET          = 0.1   -- m; Raender der Teilbreite nicht mitpruefen (gehoeren zur Nachbar-Teilbreite)
ASC.BEHIND_CHECK        = 0.5   -- m; so weit hinter der Spritzflaeche wird noch geprueft
ASC.RANGE_STEP          = 0.5   -- m; Abstand der Pruef-Linien im Streifen
ASC.MIN_SWITCH_INTERVAL = 400   -- ms zwischen zwei Schaltvorgaengen
ASC.DECISION_INTERVAL   = 100   -- ms zwischen zwei Auswertungen
ASC.MIN_SPEED           = 0.5   -- km/h, darunter wird nicht geschaltet / markiert
ASC.DEBUG               = false -- true = Vorausschau-Linien zeichnen + Log-Ausgaben

-- Ausbringmenge (Faktor auf den normalen Verbrauch des Spiels)
ASC.RATE_MIN            = 0.5
ASC.RATE_MAX            = 2.0
ASC.RATE_STEP           = 0.05

-- Name, unter dem das Spiel die Specialization fuehrt (fuer den Fahrzeug-Spielstand)
ASC.SPEC_NAME = (g_currentModName or "FS25_AutoSectionControl") .. ".autoSectionControl"

-- [fillTypeIndex] = { [cellKey] = true }
ASC.coverage = {}

---------------------------------------------------------------------------
-- Hilfsfunktionen
---------------------------------------------------------------------------
local function txt(key, fallback)
    if g_i18n ~= nil and g_i18n:hasText(key) then
        return g_i18n:getText(key)
    end
    return fallback
end

local function log(fmt, ...)
    if ASC.DEBUG then
        print(string.format("[AutoSectionControl] " .. fmt, ...))
    end
end

local function dist2D(ax, az, bx, bz)
    local dx, dz = bx - ax, bz - az
    return math.sqrt(dx * dx + dz * dz)
end

local function nodeXZ(node)
    local x, _, z = getWorldTranslation(node)
    return x, z
end

local function cellKey(x, z)
    local cs = ASC.CELL_SIZE
    return (math.floor(x / cs) + 20000) * 40000 + (math.floor(z / cs) + 20000)
end

ASC.cellKey = cellKey

-- Grober Index: welche 32x32-Zellen-Bloecke enthalten behandelte Flaeche?
-- (damit das Karten-Overlay nur dort suchen muss)
ASC.BLOCK_CELLS = 32
ASC.gridBlocks = setmetatable({}, { __mode = "k" })

local function blockKeyFromCell(ix, iz)
    return (math.floor(ix / ASC.BLOCK_CELLS) + 1000) * 4000 + (math.floor(iz / ASC.BLOCK_CELLS) + 1000)
end
ASC.blockKeyFromCell = blockKeyFromCell

function ASC.getBlocks(grid)
    local blocks = ASC.gridBlocks[grid]
    if blocks == nil then
        blocks = {}
        for key in pairs(grid) do
            local ix = math.floor(key / 40000)
            local iz = key - ix * 40000
            blocks[blockKeyFromCell(ix - 20000, iz - 20000)] = true
        end
        ASC.gridBlocks[grid] = blocks
    end
    return blocks
end

-- Multiplayer: neu markierte Zellen sammeln, damit der Server sie an alle
-- Mitspieler schicken kann (siehe AutoSectionControlSync.lua)
ASC.trackPending = false
ASC.pendingCells = {}                                   -- [fillType] = { key, key, ... }
ASC.gridFillTypes = setmetatable({}, { __mode = "k" })  -- [grid] = fillType

function ASC.getGrid(fillType)
    local grid = ASC.coverage[fillType]
    if grid == nil then
        grid = {}
        ASC.coverage[fillType] = grid
    end
    ASC.gridFillTypes[grid] = fillType
    return grid
end

local function getPendingList(grid)
    if not ASC.trackPending then
        return nil
    end
    local fillType = ASC.gridFillTypes[grid]
    if fillType == nil then
        return nil
    end
    local list = ASC.pendingCells[fillType]
    if list == nil then
        list = {}
        ASC.pendingCells[fillType] = list
    end
    return list
end

-- Viereck A-B-C-D (A-B vorne, D-C hinten) im Raster als behandelt markieren.
-- Eine Zelle zaehlt nur als behandelt, wenn ihr MITTELPUNKT im Viereck liegt -
-- so bleibt an Kanten keine halb gespritzte Zelle als "fertig" stehen.
-- (Die Vierecke aufeinanderfolgender Frames schliessen lueckenlos aneinander,
-- jeder ueberfahrene Mittelpunkt liegt also in mindestens einem davon.)
local function cross(ox, oz, px, pz, qx, qz)
    return (px - ox) * (qz - oz) - (pz - oz) * (qx - ox)
end

function ASC.markQuad(grid, ax, az, bx, bz, cx, cz, dx, dz)
    local cs = ASC.CELL_SIZE
    local minX = math.min(ax, bx, cx, dx)
    local maxX = math.max(ax, bx, cx, dx)
    local minZ = math.min(az, bz, cz, dz)
    local maxZ = math.max(az, bz, cz, dz)
    local ix0, ix1 = math.floor(minX / cs - 0.5), math.floor(maxX / cs - 0.5) + 1
    local iz0, iz1 = math.floor(minZ / cs - 0.5), math.floor(maxZ / cs - 0.5) + 1
    if (ix1 - ix0) * (iz1 - iz0) > 20000 then
        return -- unplausibel gross (z. B. Teleport), nichts markieren
    end

    -- Umlaufrichtung des Vierecks
    local orient = cross(ax, az, bx, bz, cx, cz) + cross(ax, az, cx, cz, dx, dz)
    if math.abs(orient) < 1e-6 then
        return -- Flaeche null
    end
    local sign = orient > 0 and 1 or -1
    local eps = -1e-6

    local blocks = ASC.getBlocks(grid)
    local pending = getPendingList(grid)

    for ix = ix0, ix1 do
        local px = (ix + 0.5) * cs
        for iz = iz0, iz1 do
            local pz = (iz + 0.5) * cs
            if sign * cross(ax, az, bx, bz, px, pz) >= eps
                and sign * cross(bx, bz, cx, cz, px, pz) >= eps
                and sign * cross(cx, cz, dx, dz, px, pz) >= eps
                and sign * cross(dx, dz, ax, az, px, pz) >= eps then
                local key = (ix + 20000) * 40000 + (iz + 20000)
                if grid[key] == nil then
                    grid[key] = true
                    blocks[blockKeyFromCell(ix, iz)] = true
                    if pending ~= nil then
                        pending[#pending + 1] = key
                    end
                end
            end
        end
    end
end

-- Liegt die Position auf einem Feld? (Bodentyp-Densitymap)
function ASC.isOnField(x, z)
    if ASC.groundMap == nil then
        ASC.groundMap = false
        local ok, mapId, firstChannel, numChannels = pcall(function()
            return g_currentMission.fieldGroundSystem:getDensityMapData(FieldDensityMap.GROUND_TYPE)
        end)
        if ok and mapId ~= nil and firstChannel ~= nil and numChannels ~= nil then
            local map = { id = mapId, first = firstChannel, mask = bitShiftLeft(1, numChannels) - 1 }
            local testOk = pcall(getDensityAtWorldPos, map.id, 0, 0, 0)
            if testOk then
                ASC.groundMap = map
            end
        end
        if not ASC.groundMap then
            Logging.warning("[AutoSectionControl] Bodentyp-Map nicht gefunden - Feldrand-Erkennung deaktiviert (nur Ueberlappung wird erkannt).")
        end
    end

    local map = ASC.groundMap
    if not map then
        return true
    end

    local y = getTerrainHeightAtWorldPos(g_currentMission.terrainRootNode, x, 0, z)
    local bits = getDensityAtWorldPos(map.id, x, y, z)
    return bitAND(bitShiftRight(bits, map.first), map.mask) ~= 0
end

-- Anteil der unbehandelten Feldflaeche auf der Linie A-B
function ASC.sampleLine(grid, ax, az, bx, bz, isActive)
    -- Enden etwas einruecken, damit der Rand der Nachbar-Teilbreite nicht mitzaehlt
    local len = dist2D(ax, az, bx, bz)
    if len > 4 * ASC.EDGE_INSET then
        local t = ASC.EDGE_INSET / len
        local dx, dz = bx - ax, bz - az
        ax, az, bx, bz = ax + dx * t, az + dz * t, bx - dx * t, bz - dz * t
    end
    local n = math.max(2, math.ceil(dist2D(ax, az, bx, bz) / ASC.CHECK_STEP))
    local need = 0
    for i = 0, n do
        local t = i / n
        local px, pz = ax + (bx - ax) * t, az + (bz - az) * t
        if grid[cellKey(px, pz)] == nil and ASC.isOnField(px, pz) then
            need = need + 1
        end
    end

    if ASC.DEBUG and drawDebugLine ~= nil then
        local root = g_currentMission.terrainRootNode
        local ay = getTerrainHeightAtWorldPos(root, ax, 0, az) + 0.3
        local by = getTerrainHeightAtWorldPos(root, bx, 0, bz) + 0.3
        local r, g = 1, 0
        if isActive then
            r, g = 0, 1
        end
        drawDebugLine(ax, ay, az, r, g, 0, bx, by, bz, r, g, 0)
    end

    return need / (n + 1)
end

function ASC.getSprayFillType(vehicle)
    local spec = vehicle.spec_sprayer
    if spec ~= nil and spec.workAreaParameters ~= nil then
        local ft = spec.workAreaParameters.sprayFillType
        if ft ~= nil and ft ~= FillType.UNKNOWN then
            return ft
        end
    end
    if vehicle.getSprayerFillUnitIndex ~= nil then
        local idx = vehicle:getSprayerFillUnitIndex()
        if idx ~= nil then
            local ft = vehicle:getFillUnitFillType(idx)
            if ft ~= nil then
                return ft
            end
        end
    end
    return 0
end

local function isSpraying(vehicle)
    if vehicle.getIsTurnedOn ~= nil and not vehicle:getIsTurnedOn() then
        return false
    end
    local spec = vehicle.spec_sprayer
    if spec ~= nil and spec.workAreaParameters ~= nil then
        local level = spec.workAreaParameters.sprayFillLevel
        if level ~= nil and level <= 0 then
            return false
        end
    end
    return vehicle:getLastSpeed() > ASC.MIN_SPEED
end

local function getAreaPoints(workArea)
    local sx, _, sz = getWorldTranslation(workArea.start)
    local wx, _, wz = getWorldTranslation(workArea.width)
    local hx, _, hz = getWorldTranslation(workArea.height)
    return sx, sz, wx, wz, hx, hz
end

local function isValidArea(workArea)
    return workArea ~= nil and workArea.start ~= nil and workArea.width ~= nil and workArea.height ~= nil
end

---------------------------------------------------------------------------
-- Specialization
---------------------------------------------------------------------------
function ASC.initSpecialization()
    if Vehicle ~= nil and Vehicle.xmlSchemaSavegame ~= nil then
        Vehicle.xmlSchemaSavegame:register(XMLValueType.FLOAT, "vehicles.vehicle(?)." .. ASC.SPEC_NAME .. "#rate", "Ausbringmenge (Faktor)", 1)
        local base = "vehicles.vehicle(?)." .. ASC.SPEC_NAME
        Vehicle.xmlSchemaSavegame:register(XMLValueType.STRING, base .. "#boomMin", "Gestaenge: Arbeitsstellung (Set min)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.STRING, base .. "#boomMax", "Gestaenge: Vorgewende-Stellung (Set max)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.STRING, base .. "#boomSaved", "Gestaenge: Stellung vor dem Anheben")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.FLOAT, base .. "#boomMinHeight", "Gestaenge: Duesenhoehe bei Set min (Anzeige)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.FLOAT, base .. "#boomMaxHeight", "Gestaenge: Duesenhoehe bei Set max (Anzeige)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.FLOAT, base .. "#areaDay", "Hektarzaehler: Flaeche heute (m2)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.FLOAT, base .. "#areaTotal", "Hektarzaehler: Flaeche gesamt (m2)")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.INT, base .. "#areaDayStamp", "Hektarzaehler: Spieltag des Tageszaehlers")
    end
end

function ASC.prerequisitesPresent(specializations)
    return SpecializationUtil.hasSpecialization(Sprayer, specializations)
       and SpecializationUtil.hasSpecialization(WorkArea, specializations)
end

function ASC.registerFunctions(vehicleType)
    SpecializationUtil.registerFunction(vehicleType, "ascSetEnabled", ASC.ascSetEnabled)
    SpecializationUtil.registerFunction(vehicleType, "ascResetCoverage", ASC.ascResetCoverage)
    SpecializationUtil.registerFunction(vehicleType, "ascSetRate", ASC.ascSetRate)
    SpecializationUtil.registerFunction(vehicleType, "ascBoomSet", ASC.ascBoomSet)
    SpecializationUtil.registerFunction(vehicleType, "ascResetHectares", ASC.ascResetHectares)
end

function ASC.registerOverwrittenFunctions(vehicleType)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "getIsWorkAreaActive", ASC.getIsWorkAreaActive)

    -- Teilbreiten-Befehle von aussen (z.B. Precision Farming) abfangen
    if vehicleType.functions ~= nil and vehicleType.functions["setSectionsActive"] ~= nil then
        SpecializationUtil.registerOverwrittenFunction(vehicleType, "setSectionsActive", ASC.setSectionsActive)
    end

    -- Precision Farming ersetzt die Sprueheffekte durch einzelne Duesen. Die Duesen
    -- in der Mitte gehoeren zu keiner Teilbreite - die schalten wir hier selbst ab.
    -- (Wird vom Spiel uebersprungen, wenn PF fuer das Fahrzeug nicht aktiv ist.)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "updateExtendedSprayerNozzleEffectState", ASC.updateExtendedSprayerNozzleEffectState)

    -- Innen abgeschaltete Teilbreiten beim Spritzen aus der Arbeitsflaeche herausschneiden
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "processSprayerArea", ASC.processSprayerArea)

    -- Ausbringmenge: Verbrauch mit dem eingestellten Faktor skalieren
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "getSprayerUsage", ASC.getSprayerUsage)
end

function ASC:updateExtendedSprayerNozzleEffectState(superFunc, effectData, dt, isTurnedOn, lastSpeed)
    local isActive, amountScale = superFunc(self, effectData, dt, isTurnedOn, lastSpeed)
    local spec = self.spec_ascMod
    if isActive and spec ~= nil and spec.enabled and spec.mode == "section" then
        -- Duesen der Seiten folgen section.isActive (macht PF selbst),
        -- Duesen der Mitte (sectionIndex 0) schalten wir hier
        if spec.allOff or (effectData.sectionIndex == 0 and not spec.centerOn) then
            isActive = false
        end
    end
    return isActive, amountScale
end

local function isPrecisionFertilizing(self)
    local pf = self.spec_ascMod.pfSprayerSpec
    return pf ~= nil and (pf.isFertilizing == true or pf.isLiming == true)
end

-- Darf der Mod die Ausbringmenge steuern? Bei Duenger/Kalk mit Precision Farming
-- regelt PF die Menge selbst (eigene Anzeige) - da halten wir uns raus.
function ASC.canControlRate(self)
    local spec = self.spec_ascMod
    return spec ~= nil and spec.mode ~= "none" and not isPrecisionFertilizing(self)
end

function ASC:getSprayerUsage(superFunc, fillType, dt)
    local usage = superFunc(self, fillType, dt)
    local spec = self.spec_ascMod
    if spec ~= nil and spec.rate ~= nil and spec.rate ~= 1 and usage ~= nil and ASC.canControlRate(self) then
        usage = usage * spec.rate
    end
    return usage
end

-- Normale Ausbringmenge des Spiels in l/ha fuer das aktuelle Fuellgut.
-- Der Verbrauch rechnet mit der Hoechstgeschwindigkeit - Breite und Tempo kuerzen
-- sich heraus: l/ha = Skalierung * Liter pro Sekunde * 36000.
function ASC.getBaseLitersPerHa(self)
    local spec = self.spec_sprayer
    if spec == nil or spec.usageScale == nil then
        return nil
    end
    local fillType = ASC.getSprayFillType(self)
    -- leerer Tank: mit dem ersten passenden Fuellgut der Spritze rechnen
    if (fillType == nil or fillType == 0 or fillType == FillType.UNKNOWN) and self.getSprayerFillUnitIndex ~= nil then
        local idx = self:getSprayerFillUnitIndex()
        if idx ~= nil then
            if self.getFillUnitLastValidFillType ~= nil then
                fillType = self:getFillUnitLastValidFillType(idx)
            end
            if (fillType == nil or fillType == FillType.UNKNOWN) and self.getFillUnitFirstSupportedFillType ~= nil then
                fillType = self:getFillUnitFirstSupportedFillType(idx)
            end
        end
    end
    if fillType == nil or fillType == 0 or fillType == FillType.UNKNOWN then
        return nil
    end
    -- wie Sprayer:getSprayerUsage: ohne Spritztyp rechnet das Spiel mit 1 l/s
    local litersPerSecond = 1
    if g_sprayTypeManager ~= nil then
        local sprayType = g_sprayTypeManager:getSprayTypeByFillTypeIndex(fillType)
        if sprayType ~= nil and sprayType.litersPerSecond ~= nil then
            litersPerSecond = sprayType.litersPerSecond
        end
    end
    local scale = spec.usageScale.fillTypeScales ~= nil and spec.usageScale.fillTypeScales[fillType] or nil
    scale = scale or spec.usageScale.default or 1
    return scale * litersPerSecond * 36000
end

function ASC:ascSetRate(rate, noEventSend)
    local spec = self.spec_ascMod
    rate = math.max(ASC.RATE_MIN, math.min(ASC.RATE_MAX, rate))
    rate = math.floor(rate / ASC.RATE_STEP + 0.5) * ASC.RATE_STEP
    if spec.rate ~= nil and math.abs(spec.rate - rate) < 0.001 then
        return
    end
    spec.rate = rate
    AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_RATE, math.floor(rate * 100 + 0.5), noEventSend)
end

-- Gestaenge: aktuelle Stellung als Arbeits- (1) bzw. Vorgewende-Stellung (2) merken
function ASC:ascBoomSet(which, noEventSend)
    if self.spec_ascMod == nil or self.spec_ascMod.boom == nil then
        return
    end
    AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_BOOM_SET, which, noEventSend)
    AutoSectionControlBoom.set(self, which)
end

---------------------------------------------------------------------------
-- Hektarzaehler (Tag + Gesamt). Gezaehlt wird auf dem Server die wirklich
-- gespritzte Flaeche: spritzende Breite x gefahrene Strecke (Ueberlappung
-- zaehlt mit, wie bei einem echten Hektarzaehler). Der Tageszaehler beginnt
-- an jedem neuen Spieltag bei 0.
---------------------------------------------------------------------------
ASC.AREA_SYNC_INTERVAL = 1000 -- ms zwischen zwei Abgleichen mit den Clients

function ASC.getCurrentDay()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    if env == nil then
        return nil
    end
    return env.currentMonotonicDay or env.currentDay
end

function ASC.checkAreaDay(self)
    local spec = self.spec_ascMod
    local day = ASC.getCurrentDay()
    if day == nil then
        return
    end
    if spec.areaDayStamp == nil then
        spec.areaDayStamp = day
    elseif spec.areaDayStamp ~= day then
        spec.areaDayStamp = day
        spec.areaDay = 0
        spec.areaDirty = true
    end
end

function ASC.addArea(self, area)
    local spec = self.spec_ascMod
    if area > 0 then
        spec.areaDay = spec.areaDay + area
        spec.areaTotal = spec.areaTotal + area
        spec.areaDirty = true
    end
end

function ASC.syncArea(self, dt)
    local spec = self.spec_ascMod
    spec.areaSyncTimer = (spec.areaSyncTimer or 0) - dt
    if spec.areaDirty and spec.areaSyncTimer <= 0 and spec.areaDirtyFlag ~= nil then
        spec.areaSyncTimer = ASC.AREA_SYNC_INTERVAL
        spec.areaDirty = false
        self:raiseDirtyFlags(spec.areaDirtyFlag)
    end
end

-- which: 1 = Tageszaehler. Der Gesamtzaehler laesst sich absichtlich nicht zuruecksetzen.
function ASC:ascResetHectares(which, noEventSend)
    local spec = self.spec_ascMod
    if spec == nil or which ~= 1 then
        return
    end
    AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_HA_RESET, which, noEventSend)
    spec.areaDay = 0
    if self.isServer then
        spec.areaDirty = true
        spec.areaSyncTimer = 0
    end
end

function ASC:onWriteUpdateStream(streamId, connection, dirtyMask)
    local spec = self.spec_ascMod
    if spec == nil or spec.areaDirtyFlag == nil or connection:getIsServer() then
        return
    end
    if streamWriteBool(streamId, bitAND(dirtyMask, spec.areaDirtyFlag) ~= 0) then
        streamWriteFloat32(streamId, spec.areaDay)
        streamWriteFloat32(streamId, spec.areaTotal)
    end
end

function ASC:onReadUpdateStream(streamId, timestamp, connection)
    local spec = self.spec_ascMod
    if spec == nil or spec.areaDirtyFlag == nil or not connection:getIsServer() then
        return
    end
    if streamReadBool(streamId) then
        spec.areaDay = streamReadFloat32(streamId)
        spec.areaTotal = streamReadFloat32(streamId)
    end
end

function ASC:saveToXMLFile(xmlFile, key, usedModNames)
    local spec = self.spec_ascMod
    if spec ~= nil and spec.rate ~= nil then
        xmlFile:setValue(key .. "#rate", spec.rate)
    end
    if spec ~= nil and spec.areaTotal ~= nil then
        xmlFile:setValue(key .. "#areaDay", spec.areaDay)
        xmlFile:setValue(key .. "#areaTotal", spec.areaTotal)
        if spec.areaDayStamp ~= nil then
            xmlFile:setValue(key .. "#areaDayStamp", spec.areaDayStamp)
        end
    end
    if spec ~= nil and AutoSectionControlBoom ~= nil then
        AutoSectionControlBoom.saveToXMLFile(self, xmlFile, key)
    end
end

-- Hilfs-Arbeitsflaeche mit eigenen Nodes, alle anderen Felder vom Original
function ASC.getTempArea(workArea)
    local tmp = workArea.ascTempArea
    if tmp == nil then
        tmp = setmetatable({}, { __index = workArea })
        local root = getRootNode()
        tmp.start = createTransformGroup("ascTmpStart")
        tmp.width = createTransformGroup("ascTmpWidth")
        tmp.height = createTransformGroup("ascTmpHeight")
        link(root, tmp.start)
        link(root, tmp.width)
        link(root, tmp.height)
        workArea.ascTempArea = tmp
    end
    return tmp
end

function ASC:processSprayerArea(superFunc, workArea, dt)
    local spec = self.spec_ascMod
    if spec == nil or not spec.enabled or spec.mode ~= "section" or not spec.anyOff or isPrecisionFertilizing(self) then
        return superFunc(self, workArea, dt)
    end

    local sx, sy, sz = getWorldTranslation(workArea.start)
    local wx, wy, wz = getWorldTranslation(workArea.width)
    local hx, hy, hz = getWorldTranslation(workArea.height)

    local intervals = ASC.getActiveIntervals(self, sx, sz, wx, wz)
    if intervals == nil then
        return superFunc(self, workArea, dt)
    end

    -- jeden aktiven Abschnitt als eigene kleine Arbeitsflaeche spritzen
    local tmp = ASC.getTempArea(workArea)
    local ux, uy, uz = wx - sx, wy - sy, wz - sz
    local changedSum, totalSum = 0, 0
    for _, interval in ipairs(intervals) do
        local a, b = interval[1], interval[2]
        setWorldTranslation(tmp.start, sx + ux * a, sy + uy * a, sz + uz * a)
        setWorldTranslation(tmp.width, sx + ux * b, sy + uy * b, sz + uz * b)
        setWorldTranslation(tmp.height, hx + ux * a, hy + uy * a, hz + uz * a)
        local changed, total = superFunc(self, tmp, dt)
        changedSum = changedSum + (changed or 0)
        totalSum = totalSum + (total or 0)
    end
    return changedSum, totalSum
end

function ASC.registerEventListeners(vehicleType)
    for _, name in ipairs({ "onLoad", "onPostLoad", "onDelete", "onUpdate", "onRegisterActionEvents", "onReadStream", "onWriteStream", "onReadUpdateStream", "onWriteUpdateStream" }) do
        SpecializationUtil.registerEventListener(vehicleType, name, ASC)
    end
end

function ASC:onLoad(savegame)
    self.spec_ascMod = {
        enabled = true,
        mode = "none",       -- "section" | "workArea" | "none"
        sprayAreas = {},     -- alle Spritz-Arbeitsflaechen (zum Markieren)
        groups = {},         -- nur Modus "workArea"
        sides = {},          -- nur Modus "section"
        secStates = {},      -- [VWW-Teilbreiten-Index] = an/aus (Seiten)
        secLastSwitch = {},
        centerOn = true,     -- Mitte an/aus
        centerLastSwitch = 0,
        anyOff = false,      -- irgendeine Teilbreite aus
        allOff = false,      -- alles aus (Mitte + Seiten)
        actionEvents = {},
        decisionTimer = 0,
        forceApply = true,
        isApplying = false,
        rate = 1.0,          -- Ausbringmenge als Faktor
        areaDay = 0,         -- Hektarzaehler heute (m2)
        areaTotal = 0,       -- Hektarzaehler gesamt (m2)
        areaDayStamp = nil   -- Spieltag des Tageszaehlers
    }
    self.spec_ascMod.areaDirtyFlag = self:getNextDirtyFlag()

    if savegame ~= nil and savegame.xmlFile ~= nil and savegame.key ~= nil then
        local base = savegame.key .. "." .. ASC.SPEC_NAME
        local rate = savegame.xmlFile:getValue(base .. "#rate")
        if rate ~= nil then
            self.spec_ascMod.rate = math.max(ASC.RATE_MIN, math.min(ASC.RATE_MAX, rate))
        end
        self.spec_ascMod.areaDay = math.max(0, savegame.xmlFile:getValue(base .. "#areaDay", 0) or 0)
        self.spec_ascMod.areaTotal = math.max(0, savegame.xmlFile:getValue(base .. "#areaTotal", 0) or 0)
        self.spec_ascMod.areaDayStamp = savegame.xmlFile:getValue(base .. "#areaDayStamp")
    end
end

function ASC:onDelete()
    local spec = self.spec_ascMod
    if spec == nil then
        return
    end
    for _, workArea in ipairs(spec.sprayAreas) do
        local tmp = rawget(workArea, "ascTempArea")
        if tmp ~= nil then
            delete(rawget(tmp, "start"))
            delete(rawget(tmp, "width"))
            delete(rawget(tmp, "height"))
            workArea.ascTempArea = nil
        end
    end
end

function ASC:onPostLoad(savegame)
    local spec = self.spec_ascMod

    local waSpec = self.spec_workArea
    if waSpec ~= nil and waSpec.workAreas ~= nil then
        for _, workArea in ipairs(waSpec.workAreas) do
            local isSprayArea = (WorkAreaType ~= nil and WorkAreaType.SPRAYER ~= nil and workArea.type == WorkAreaType.SPRAYER)
                             or workArea.functionName == "processSprayerArea"
            if isSprayArea and isValidArea(workArea) then
                table.insert(spec.sprayAreas, workArea)
            end
        end
    end

    if #spec.sprayAreas == 0 then
        return
    end

    -- 1) Teilbreiten der Spritze (VariableWorkWidth): links/rechts von aussen nach innen
    local vww = self.spec_variableWorkWidth
    if vww ~= nil and vww.hasSections and self.setSectionsActive ~= nil
        and vww.sectionsLeft ~= nil and vww.sectionsRight ~= nil
        and (#vww.sectionsLeft + #vww.sectionsRight) > 0 then

        local ok = true
        for _, list in ipairs({ vww.sectionsLeft, vww.sectionsRight }) do
            for _, section in ipairs(list) do
                if section.maxWidthNode == nil then
                    ok = false
                end
            end
        end

        if ok then
            spec.sides = {
                { name = "links",  sections = vww.sectionsLeft },
                { name = "rechts", sections = vww.sectionsRight }
            }
            for _, side in ipairs(spec.sides) do
                for _, section in ipairs(side.sections) do
                    spec.secStates[section.index] = true
                end
            end
            spec.mode = "section"
        end
    end

    -- Precision-Farming-Spritzen-Spezialisierung suchen (fuer Duenger/Kalk mit PF)
    for key, value in pairs(self) do
        if type(key) == "string" and type(value) == "table" and string.find(string.lower(key), "%.extendedsprayer$") then
            spec.pfSprayerSpec = value
        end
    end

    -- 2) Sonst: jede Spritz-Arbeitsflaeche einzeln schalten
    if spec.mode == "none" then
        for _, workArea in ipairs(spec.sprayAreas) do
            local group = { areas = { workArea }, isActive = true, lastSwitch = 0 }
            workArea.ascGroup = group
            table.insert(spec.groups, group)
        end
        spec.mode = "workArea"
    end

    -- Automatische Gestaengefuehrung (nur wenn das Modell ein Hoehen-Tool hat)
    if AutoSectionControlBoom ~= nil then
        AutoSectionControlBoom.init(self, savegame)
    end

    -- Duengerstreuer/Guellegestaenge? Dann uebernimmt die Streuer-Steuerung
    -- (falls deren onPostLoad schon gelaufen ist; sonst im ersten onUpdate)
    if ASC.checkSpreaderHandover(self) then
        spec.spreaderChecked = true
        return
    end

    log("%s: Modus '%s', %d Arbeitsflaeche(n), Teilbreiten links %d / rechts %d",
        tostring(self:getName()), spec.mode, #spec.sprayAreas,
        spec.sides[1] and #spec.sides[1].sections or 0, spec.sides[2] and #spec.sides[2].sections or 0)
end

function ASC:getIsWorkAreaActive(superFunc, workArea)
    local spec = self.spec_ascMod
    if spec ~= nil and spec.enabled then
        if spec.mode == "section" and spec.allOff then
            return false
        end
        if spec.mode == "workArea" and workArea.ascGroup ~= nil and not workArea.ascGroup.isActive then
            return false
        end
    end
    return superFunc(self, workArea)
end

-- Solange die Automatik an ist, hat nur dieser Mod das Sagen ueber die Teilbreiten.
-- Fremde Aufrufe (Precision Farming, manuelles Schalten, KI-Start) werden auf dem
-- Server ignoriert und der eigene Zustand wird danach erneut an alle verteilt.
function ASC:setSectionsActive(superFunc, leftSide, rightSide, noEventSend)
    local spec = self.spec_ascMod
    if spec ~= nil and spec.enabled and spec.mode ~= "none" and self.isServer and not spec.isApplying then
        spec.forceApply = true
        return
    end
    return superFunc(self, leftSide, rightSide, noEventSend)
end

function ASC.callSetSections(self, left, right)
    local spec = self.spec_ascMod
    if self.setSectionsActive == nil or spec.noSectionApi then
        return
    end
    spec.isApplying = true
    local ok, err = pcall(self.setSectionsActive, self, left, right)
    spec.isApplying = false
    if not ok then
        Logging.warning("[AutoSectionControl] setSectionsActive fehlgeschlagen (%s).", tostring(err))
        spec.noSectionApi = true
    end
end

---------------------------------------------------------------------------
-- Teilbreiten: Geometrie und Zustaende
---------------------------------------------------------------------------

-- Halbe Breite des Mittelteils (wie Precision Farming: Startposition der Teilbreiten-Nodes)
local function getCenterHalfWidth(self)
    local vww = self.spec_variableWorkWidth
    if vww ~= nil and vww.sectionNodes ~= nil and #vww.sectionNodes > 0 then
        local sectionNode = vww.sectionNodes[1]
        local x = sectionNode.startTransX or (sectionNode.startTrans ~= nil and sectionNode.startTrans[1])
        if x ~= nil then
            return math.max(math.abs(x), 0.5)
        end
    end
    return 1
end

-- Lage aller Teilbreiten in Weltkoordinaten als Linien {innenX, innenZ, aussenX, aussenZ}.
-- Mitte: von -halbeBreite bis +halbeBreite um die Gestaengemitte.
-- Seite: Abschnitt i reicht von maxWidthNode(i-1) (bzw. Rand der Mitte) bis maxWidthNode(i).
function ASC.getSectionGeometry(self)
    local spec = self.spec_ascMod
    local left, right = spec.sides[1], spec.sides[2]

    local cx, cz
    if #left.sections > 0 and #right.sections > 0 then
        local lx, lz = nodeXZ(left.sections[#left.sections].maxWidthNode)
        local rx, rz = nodeXZ(right.sections[#right.sections].maxWidthNode)
        cx, cz = (lx + rx) * 0.5, (lz + rz) * 0.5
    else
        cx, cz = nodeXZ(self.rootNode)
    end

    -- Querrichtung nach links (lokale +x-Achse, wie bei Precision Farming)
    local latX, _, latZ = localDirectionToWorld(self.rootNode, 1, 0, 0)
    local latLen = math.sqrt(latX * latX + latZ * latZ)
    if latLen > 0.0001 then
        latX, latZ = latX / latLen, latZ / latLen
    end
    local half = getCenterHalfWidth(self)

    local geo = {
        center = { cx + latX * half, cz + latZ * half, cx - latX * half, cz - latZ * half },
        sides = {}
    }
    for sideIndex, side in ipairs(spec.sides) do
        local lines = {}
        local ix, iz = geo.center[1], geo.center[2]
        if sideIndex == 2 then
            ix, iz = geo.center[3], geo.center[4]
        end
        for i, section in ipairs(side.sections) do
            local ox, oz = nodeXZ(section.maxWidthNode)
            lines[i] = { ix, iz, ox, oz }
            ix, iz = ox, oz
        end
        geo.sides[sideIndex] = lines
    end
    return geo
end

function ASC.isSectionOn(spec, section)
    return spec.secStates[section.index] ~= false
end

function ASC.updateDerivedStates(spec)
    local anyOn, anyOff = false, not spec.centerOn
    for _, side in ipairs(spec.sides) do
        for _, section in ipairs(side.sections) do
            if ASC.isSectionOn(spec, section) then
                anyOn = true
            else
                anyOff = true
            end
        end
    end
    spec.anyOff = anyOff
    spec.allOff = not spec.centerOn and not anyOn
end

-- Aktive Abschnitte einer Arbeitsflaeche als Liste {tVon, tBis} entlang Start->Breite.
-- nil = ganze Flaeche aktiv, leere Liste = nichts aktiv.
function ASC.getActiveIntervals(self, sx, sz, wx, wz)
    local spec = self.spec_ascMod
    if not spec.anyOff then
        return nil
    end
    local ux, uz = wx - sx, wz - sz
    local len2 = ux * ux + uz * uz
    if len2 < 0.0001 then
        return nil
    end

    local geo = ASC.getSectionGeometry(self)
    local offs = {}
    local function addOff(line)
        local t1 = ((line[1] - sx) * ux + (line[2] - sz) * uz) / len2
        local t2 = ((line[3] - sx) * ux + (line[4] - sz) * uz) / len2
        local lo, hi = math.min(t1, t2), math.max(t1, t2)
        if hi > 0 and lo < 1 then
            offs[#offs + 1] = { math.max(lo, 0), math.min(hi, 1) }
        end
    end

    if not spec.centerOn then
        addOff(geo.center)
    end
    for sideIndex, side in ipairs(spec.sides) do
        for i, section in ipairs(side.sections) do
            if not ASC.isSectionOn(spec, section) then
                addOff(geo.sides[sideIndex][i])
            end
        end
    end
    if #offs == 0 then
        return nil
    end

    table.sort(offs, function(a, b) return a[1] < b[1] end)
    local minT = 0.1 / math.sqrt(len2) -- Reststuecke unter 10 cm weglassen
    local result = {}
    local pos = 0
    for _, off in ipairs(offs) do
        if off[1] - pos > minT then
            result[#result + 1] = { pos, off[1] }
        end
        pos = math.max(pos, off[2])
    end
    if 1 - pos > minT then
        result[#result + 1] = { pos, 1 }
    end
    return result
end

-- Unsere Zustaende auf die Teilbreiten des Spiels uebertragen (Server und Clients).
-- Das Spiel kennt nur "von aussen nach innen" - innen abgeschaltete Teilbreiten
-- setzen wir deshalb direkt und stoppen ihre Effekte.
function ASC.enforceSectionStates(self)
    local spec = self.spec_ascMod
    local vww = self.spec_variableWorkWidth
    if vww == nil or vww.sections == nil then
        return
    end

    local turnedOn = false
    for _, section in ipairs(vww.sections) do
        local want
        if section.isCenter then
            want = spec.centerOn
        else
            want = ASC.isSectionOn(spec, section)
        end
        if section.isActive ~= want then
            section.isActive = want
            if want then
                turnedOn = true
            elseif section.effects ~= nil then
                for _, effect in ipairs(section.effects) do
                    if effect.isRunning ~= nil and effect:isRunning() then
                        effect:stop()
                    end
                end
            end
        end
    end

    if turnedOn and self.updateSprayerEffects ~= nil then
        self:updateSprayerEffects(true)
    end
end

-- Zustaende als Bitmaske (Bit 0 = Mitte, Bit i = Teilbreite mit Index i)
function ASC.getStateMask(spec)
    local mask = spec.centerOn and 1 or 0
    for index, on in pairs(spec.secStates) do
        if on and index <= 30 then
            mask = mask + 2 ^ index
        end
    end
    return mask
end

function ASC.setStateMask(spec, mask)
    spec.centerOn = mask % 2 == 1
    for index in pairs(spec.secStates) do
        if index <= 30 then
            spec.secStates[index] = math.floor(mask / 2 ^ index) % 2 == 1
        end
    end
end

-- Server: Zustaende anwenden und an Clients verteilen
function ASC.applyStates(self)
    local spec = self.spec_ascMod
    local vww = self.spec_variableWorkWidth

    if spec.mode ~= "section" then
        -- Arbeitsflaechen-Modus: alle Teilbreiten des Spiels offen halten
        if vww ~= nil and vww.hasSections then
            ASC.callSetSections(self, vww.leftSideMax or 0, vww.rightSideMax or 0)
        end
        return
    end

    ASC.updateDerivedStates(spec)

    -- Dem Spiel "bis wohin aussen" melden: aeusserste aktive Teilbreite je Seite
    local counts = { 0, 0 }
    for sideIndex, side in ipairs(spec.sides) do
        for i, section in ipairs(side.sections) do
            if ASC.isSectionOn(spec, section) then
                counts[sideIndex] = i
            end
        end
    end
    ASC.callSetSections(self, counts[1], counts[2])
    ASC.enforceSectionStates(self)

    local mask = ASC.getStateMask(spec)
    if self.isServer and mask ~= spec.lastSentMask then
        spec.lastSentMask = mask
        AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_SECTIONS, mask, false)
    end
end

-- Client: Zustaende vom Server uebernehmen
function ASC.applyStateMaskFromServer(self, mask)
    local spec = self.spec_ascMod
    if spec == nil or spec.mode ~= "section" then
        return
    end
    ASC.setStateMask(spec, mask)
    ASC.updateDerivedStates(spec)
    ASC.enforceSectionStates(self)
end

function ASC.setAllActive(self)
    local spec = self.spec_ascMod
    for _, group in ipairs(spec.groups) do
        group.isActive = true
    end
    for index in pairs(spec.secStates) do
        spec.secStates[index] = true
    end
    spec.centerOn = true
    ASC.applyStates(self)
end

---------------------------------------------------------------------------
-- Update
---------------------------------------------------------------------------
-- Duengerstreuer / Guellegestaenge werden von der Streuer-Steuerung
-- (SpreaderSectionControl) gesteuert. Dort schaltet sich
-- diese Feldspritzen-Steuerung ab, damit sich beide nicht gegenseitig stoeren.
function ASC.checkSpreaderHandover(self)
    local spec = self.spec_ascMod
    if spec == nil or spec.mode == "none" then
        return true
    end
    -- SpreaderSectionControl (neu) oder der alte Einzel-Mod
    local ssc = self.spec_ssc or self.spec_extendedSpreaderSections
    if ssc ~= nil and ssc.isReady then
        spec.mode = "none"
        spec.boom = nil
        print(string.format("[AutoSectionControl] %s: Streuer/Guellegestaenge - SpreaderSectionControl uebernimmt (Taste T).", tostring(self:getName())))
        if self.requestActionEventUpdate ~= nil then
            self:requestActionEventUpdate()
        end
        return true
    end
    return false
end

function ASC:onUpdate(dt, isActiveForInput, isActiveForInputIgnoreSelection, isSelected)
    local spec = self.spec_ascMod
    if spec == nil or spec.mode == "none" then
        return
    end
    -- einmalig pruefen (die Streuer-Steuerung entscheidet erst in ihrem onPostLoad)
    if not spec.spreaderChecked then
        spec.spreaderChecked = true
        if ASC.checkSpreaderHandover(self) then
            return
        end
    end

    -- Spiel-Teilbreiten auf unseren Stand halten (auch auf Clients)
    if spec.enabled and spec.mode == "section" then
        ASC.enforceSectionStates(self)
    end

    if not self.isServer then
        return
    end

    -- Gestaenge heben/senken (laeuft auch bei ausgeschalteter Spritze)
    if spec.boom ~= nil then
        AutoSectionControlBoom.update(self, dt)
    end

    -- Hektarzaehler: neuer Spieltag? Stand an die Clients schicken
    ASC.checkAreaDay(self)
    ASC.syncArea(self, dt)

    if self.getIsTurnedOn ~= nil and not self:getIsTurnedOn() then
        for _, workArea in ipairs(spec.sprayAreas) do
            workArea.ascLast = nil
        end
        return
    end

    -- Zustand erneut durchsetzen (nach Einschalten oder fremdem Schaltbefehl)
    if spec.enabled and spec.forceApply then
        spec.forceApply = false
        ASC.applyStates(self)
    end

    local grid = ASC.getGrid(ASC.getSprayFillType(self))
    local speedKmh = self:getLastSpeed()
    local spraying = isSpraying(self)
    local maxDepth = 0

    -- 1) Tatsaechlich behandelte Flaeche markieren (jedes Frame)
    for _, workArea in ipairs(spec.sprayAreas) do
        local sx, sz, wx, wz, hx, hz = getAreaPoints(workArea)
        maxDepth = math.max(maxDepth, dist2D(sx, sz, hx, hz))

        if spraying and self:getIsWorkAreaActive(workArea) then
            local intervals = nil
            if spec.mode == "section" and not isPrecisionFertilizing(self) then
                intervals = ASC.getActiveIntervals(self, sx, sz, wx, wz)
            end

            -- Hektarzaehler: spritzende Breite x Strecke seit dem letzten Frame
            local last = workArea.ascLast
            if last ~= nil then
                local moved = dist2D((last[1] + last[3]) * 0.5, (last[2] + last[4]) * 0.5, (sx + wx) * 0.5, (sz + wz) * 0.5)
                if moved < 10 then
                    local fraction = 1
                    if intervals ~= nil then
                        fraction = 0
                        for _, interval in ipairs(intervals) do
                            fraction = fraction + (interval[2] - interval[1])
                        end
                    end
                    ASC.addArea(self, dist2D(sx, sz, wx, wz) * fraction * moved)
                end
            end

            if intervals == nil then
                ASC.markQuad(grid, sx, sz, wx, wz, wx + (hx - sx), wz + (hz - sz), hx, hz)
                local last = workArea.ascLast
                if last ~= nil and dist2D(last[1], last[2], sx, sz) < 10 then
                    ASC.markQuad(grid, last[1], last[2], last[3], last[4], wx, wz, sx, sz)
                end
            else
                -- nur die Abschnitte markieren, die wirklich spritzen
                local ux, uz = wx - sx, wz - sz
                local vx, vz = hx - sx, hz - sz
                for _, interval in ipairs(intervals) do
                    local ax, az = sx + ux * interval[1], sz + uz * interval[1]
                    local bx, bz = sx + ux * interval[2], sz + uz * interval[2]
                    ASC.markQuad(grid, ax, az, bx, bz, bx + vx, bz + vz, ax + vx, az + vz)
                end
            end
        end
        workArea.ascLast = workArea.ascLast or {}
        workArea.ascLast[1], workArea.ascLast[2], workArea.ascLast[3], workArea.ascLast[4] = sx, sz, wx, wz
    end

    -- 2) Schaltentscheidung (gedrosselt) - nur wenn die Automatik an ist.
    --    Die behandelte Flaeche oben wird immer markiert.
    if not spec.enabled then
        return
    end
    spec.decisionTimer = spec.decisionTimer - dt
    if spec.decisionTimer > 0 and not ASC.DEBUG then
        return
    end
    spec.decisionTimer = ASC.DECISION_INTERVAL

    if speedKmh < ASC.MIN_SPEED then
        return
    end

    local dirX, _, dirZ = localDirectionToWorld(self.rootNode, 0, 0, 1)
    local dirLen = math.sqrt(dirX * dirX + dirZ * dirZ)
    if dirLen < 0.0001 then
        return
    end
    dirX, dirZ = dirX / dirLen, dirZ / dirLen
    if self.movingDirection ~= nil and self.movingDirection < 0 then
        dirX, dirZ = -dirX, -dirZ
    end

    local lookahead = ASC.LOOKAHEAD_BASE + (speedKmh / 3.6) * ASC.REACTION_TIME
    local now = g_time

    if spec.mode == "section" then
        ASC.updateSectionMode(self, spec, grid, dirX, dirZ, -(maxDepth + ASC.BEHIND_CHECK), lookahead + maxDepth, now)
    else
        ASC.updateWorkAreaMode(self, spec, grid, dirX, dirZ, lookahead, now)
    end
end

-- Jede Teilbreite (und die Mitte) einzeln entscheiden - unabhaengig davon,
-- ob innen oder aussen. Einschalten sofort, Ausschalten mit Mindestabstand.
-- Gibt es im Streifen vor/unter einer Teilbreite noch etwas zu spritzen?
-- Geprueft werden Linien parallel zur Teilbreite von "fromD" (hinter dem
-- Gestaenge) bis "toD" (Vorausschau) Meter in Fahrtrichtung.
function ASC.needInRange(grid, line, dirX, dirZ, fromD, toD, isOn)
    local steps = math.max(1, math.ceil((toD - fromD) / ASC.RANGE_STEP))
    -- von vorne nach hinten: vorne findet sich am haeufigsten etwas
    for i = steps, 0, -1 do
        local d = fromD + (toD - fromD) * i / steps
        local fx, fz = dirX * d, dirZ * d
        if ASC.sampleLine(grid, line[1] + fx, line[2] + fz, line[3] + fx, line[4] + fz, isOn) > ASC.ON_THRESHOLD then
            return true
        end
    end
    return false
end

-- Teilbreite AUS erst, wenn im ganzen Streifen (hinter dem Gestaenge bis zur
-- Vorausschau) nichts mehr zu spritzen ist. AN sobald dort irgendwo etwas ist -
-- dank Vorausschau schon bevor das Gestaenge die Stelle erreicht.
function ASC.updateSectionMode(self, spec, grid, dirX, dirZ, fromD, toD, now)
    local geo = ASC.getSectionGeometry(self)
    local changed = false

    local function decide(isOn, line, lastSwitch)
        local need = ASC.needInRange(grid, line, dirX, dirZ, fromD, toD, isOn)
        if isOn and not need and now - lastSwitch >= ASC.MIN_SWITCH_INTERVAL then
            return false
        elseif not isOn and need then
            return true
        end
        return isOn
    end

    for sideIndex, side in ipairs(spec.sides) do
        for i, section in ipairs(side.sections) do
            local isOn = ASC.isSectionOn(spec, section)
            local want = decide(isOn, geo.sides[sideIndex][i], spec.secLastSwitch[section.index] or 0)
            if want ~= isOn then
                spec.secStates[section.index] = want
                spec.secLastSwitch[section.index] = now
                changed = true
            end
        end
    end

    local centerWant = decide(spec.centerOn, geo.center, spec.centerLastSwitch)
    if centerWant ~= spec.centerOn then
        spec.centerOn = centerWant
        spec.centerLastSwitch = now
        changed = true
    end

    if changed then
        ASC.applyStates(self)
    end
end

-- Spritzen ohne Teilbreiten: jede Arbeitsflaeche einzeln
function ASC.updateWorkAreaMode(self, spec, grid, dirX, dirZ, lookahead, now)
    for _, group in ipairs(spec.groups) do
        local need = false
        for _, workArea in ipairs(group.areas) do
            local sx, sz, wx, wz, hx, hz = getAreaPoints(workArea)
            local depth = dist2D(sx, sz, hx, hz)
            -- vordere Kante der Arbeitsflaeche als Linie, Streifen von hinter der
            -- Flaeche bis zur Vorausschau pruefen
            local line = { sx, sz, wx, wz }
            if ASC.needInRange(grid, line, dirX, dirZ, -(depth + ASC.BEHIND_CHECK), depth + lookahead, group.isActive) then
                need = true
                break
            end
        end

        local wantActive = group.isActive
        if group.isActive and not need then
            wantActive = false
        elseif not group.isActive and need then
            wantActive = true
        end

        if wantActive ~= group.isActive and now - group.lastSwitch >= ASC.MIN_SWITCH_INTERVAL then
            group.isActive = wantActive
            group.lastSwitch = now
        end
    end
end

---------------------------------------------------------------------------
-- An/Aus + Reset (mit Multiplayer-Event)
---------------------------------------------------------------------------
function ASC:ascSetEnabled(enabled, noEventSend)
    local spec = self.spec_ascMod
    if spec.enabled == enabled then
        return
    end

    AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_ENABLE, enabled, noEventSend)

    spec.enabled = enabled
    if self.isServer then
        if enabled then
            spec.forceApply = true
        else
            ASC.setAllActive(self)
            if spec.boom ~= nil then
                AutoSectionControlBoom.onDisabled(self)
            end
        end
    end
    ASC.updateActionText(self)
end

function ASC:ascResetCoverage(noEventSend)
    AutoSectionControlEvent.sendEvent(self, AutoSectionControlEvent.TYPE_RESET, false, noEventSend)

    if self.isServer then
        local fillType = ASC.getSprayFillType(self)
        ASC.coverage[fillType] = nil
        -- Multiplayer: auch bei allen Mitspielern loeschen
        if AutoSectionControlSync ~= nil then
            AutoSectionControlSync.onCoverageReset(fillType)
        end
    end

    if self.isClient and noEventSend ~= true and g_currentMission ~= nil and g_currentMission.showBlinkingWarning ~= nil then
        g_currentMission:showBlinkingWarning(txt("asc_resetDone", "Behandelte Flaeche zurueckgesetzt"), 2000)
    end
end

function ASC:onReadStream(streamId, connection)
    self.spec_ascMod.enabled = streamReadBool(streamId)
    local mask = streamReadInt32(streamId)
    self.spec_ascMod.rate = streamReadUInt16(streamId) / 100
    if streamReadBool(streamId) then
        local minSet = streamReadBool(streamId)
        local maxSet = streamReadBool(streamId)
        local minLabel = streamReadString(streamId)
        local maxLabel = streamReadString(streamId)
        local boom = self.spec_ascMod.boom
        if boom ~= nil then
            boom.minSet, boom.maxSet = minSet, maxSet
            boom.minLabel = minLabel ~= "" and minLabel or nil
            boom.maxLabel = maxLabel ~= "" and maxLabel or nil
        end
    end
    self.spec_ascMod.areaDay = streamReadFloat32(streamId)
    self.spec_ascMod.areaTotal = streamReadFloat32(streamId)
    ASC.applyStateMaskFromServer(self, mask)
end

function ASC:onWriteStream(streamId, connection)
    streamWriteBool(streamId, self.spec_ascMod.enabled)
    streamWriteInt32(streamId, ASC.getStateMask(self.spec_ascMod))
    streamWriteUInt16(streamId, math.floor((self.spec_ascMod.rate or 1) * 100 + 0.5))
    local boom = self.spec_ascMod.boom
    if streamWriteBool(streamId, boom ~= nil) then
        streamWriteBool(streamId, boom.minSet == true)
        streamWriteBool(streamId, boom.maxSet == true)
        streamWriteString(streamId, boom.minLabel or "")
        streamWriteString(streamId, boom.maxLabel or "")
    end
    streamWriteFloat32(streamId, self.spec_ascMod.areaDay or 0)
    streamWriteFloat32(streamId, self.spec_ascMod.areaTotal or 0)
end

---------------------------------------------------------------------------
-- Tastenbelegung
---------------------------------------------------------------------------
function ASC:onRegisterActionEvents(isActiveForInput, isActiveForInputIgnoreSelection)
    if not self.isClient then
        return
    end

    local spec = self.spec_ascMod
    if spec == nil then
        return
    end

    self:clearActionEventsTable(spec.actionEvents)
    spec.toggleEventId = nil

    if isActiveForInputIgnoreSelection and spec.mode ~= "none" then
        local _, toggleId = self:addActionEvent(spec.actionEvents, InputAction.ASC_TOGGLE, self, ASC.actionEventToggle, false, true, false, true, nil)
        if toggleId ~= nil then
            spec.toggleEventId = toggleId
            g_inputBinding:setActionEventTextPriority(toggleId, GS_PRIO_NORMAL)
        end

        local _, resetId = self:addActionEvent(spec.actionEvents, InputAction.ASC_RESET, self, ASC.actionEventReset, false, true, false, true, nil)
        if resetId ~= nil then
            g_inputBinding:setActionEventTextPriority(resetId, GS_PRIO_LOW)
        end

        if InputAction.ASC_HUD_MOVE ~= nil then
            local _, hudId = self:addActionEvent(spec.actionEvents, InputAction.ASC_HUD_MOVE, self, ASC.actionEventHudMove, false, true, false, true, nil)
            if hudId ~= nil then
                g_inputBinding:setActionEventTextPriority(hudId, GS_PRIO_LOW)
            end
        end

        ASC.updateActionText(self)
    end
end

function ASC.actionEventToggle(self, actionName, inputValue, callbackState, isAnalog)
    self:ascSetEnabled(not self.spec_ascMod.enabled)
end

function ASC.actionEventReset(self, actionName, inputValue, callbackState, isAnalog)
    self:ascResetCoverage()
end

function ASC.actionEventHudMove(self, actionName, inputValue, callbackState, isAnalog)
    if AutoSectionControlHud ~= nil then
        AutoSectionControlHud.toggleEditMode()
    end
end

function ASC.updateActionText(self)
    local spec = self.spec_ascMod
    if spec.toggleEventId ~= nil then
        local state = spec.enabled and txt("asc_stateOn", "AN") or txt("asc_stateOff", "AUS")
        g_inputBinding:setActionEventText(spec.toggleEventId, string.format("%s: %s", txt("asc_name", "Auto-Teilbreiten"), state))
    end
end
