--
-- SpreaderSectionControl
-- Automatische Teilbreitenschaltung fuer Duengerstreuer und Guelle-Gestaenge
-- (Schleppschuh/Schleppschlauch), die bereits eine manuelle Teilbreitenschaltung
-- (VariableWorkWidth) haben. Neu geschrieben, ersetzt "ExtendedSpreaderSections".
--
-- Prinzip:
--  * Geschaltet wird ueber die Teilbreitenschaltung des Spiels selbst
--    (setSectionsActive(links, rechts)) - also genau so, wie der Spieler es von
--    Hand macht. Das Spiel passt dabei Arbeitsbreite, Streubild/Effekte und
--    Verbrauch selbst an. Deshalb immer von aussen nach innen: aktiv sind pro
--    Seite die Teilbreiten von innen bis zur aeussersten, die noch etwas braucht.
--  * "Braucht noch etwas" = im Streifen der Teilbreite (hinter dem Streuer bis
--    zur Vorausschau) gibt es Feldflaeche, die noch nicht behandelt ist.
--    Die behandelte Flaeche kommt aus dem gemeinsamen Raster der
--    Auto-Teilbreitenschaltung (pro Fuellgut, gespeichert und im MP synchron).
--  * Feldgrenze: Liegt eine Teilbreite ueberwiegend ausserhalb des Feldes,
--    bleibt sie aus.
--  * Die von Hand eingestellte Arbeitsbreite ist die Obergrenze.
--  * Menge: Verbrauch passt sich der Fahrgeschwindigkeit an (konstante
--    Menge pro Hektar). Regelt Precision Farming die Menge, macht PF das.
--
-- Taste T: an/aus. Strg + L: behandelte Flaeche zuruecksetzen.
--

SpreaderSectionControl = {}
local SSC = SpreaderSectionControl

---------------------------------------------------------------------------
-- Einstellungen
---------------------------------------------------------------------------
SSC.DECISION_INTERVAL  = 100   -- ms zwischen zwei Auswertungen
SSC.MIN_OFF_INTERVAL   = 600   -- ms, so lange muss "weniger Breite" anstehen, bevor eingefahren wird
SSC.REACTION_TIME      = 1.0   -- s Fahrzeit Vorausschau (Duenger fliegt etwas)
SSC.LOOKAHEAD_BASE     = 1.0   -- m feste Vorausschau
SSC.BEHIND_CHECK       = 0.5   -- m hinter der Streuflaeche noch pruefen
SSC.FIELD_MIN_FRACTION = 0.5   -- Teilbreite nur an, wenn mindestens so viel davon auf dem Feld liegt
SSC.CHECK_STEP         = 0.25  -- m Abtastschritt quer
SSC.RANGE_STEP         = 0.5   -- m Abtastschritt laengs
SSC.MIN_SPEED          = 0.5   -- km/h

local function dist2D(ax, az, bx, bz)
    local dx, dz = bx - ax, bz - az
    return math.sqrt(dx * dx + dz * dz)
end

local function txt(key, fallback)
    if g_i18n ~= nil and g_i18n:hasText(key) then
        return g_i18n:getText(key)
    end
    return fallback
end

---------------------------------------------------------------------------
-- Netzwerk: An/Aus
---------------------------------------------------------------------------
SpreaderSectionControlEvent = {}
local SpreaderSectionControlEvent_mt = Class(SpreaderSectionControlEvent, Event)
InitEventClass(SpreaderSectionControlEvent, "SpreaderSectionControlEvent")

function SpreaderSectionControlEvent.emptyNew()
    return Event.new(SpreaderSectionControlEvent_mt)
end

function SpreaderSectionControlEvent.new(vehicle, enabled)
    local self = SpreaderSectionControlEvent.emptyNew()
    self.vehicle = vehicle
    self.enabled = enabled
    return self
end

function SpreaderSectionControlEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.readNodeObject(streamId)
    self.enabled = streamReadBool(streamId)
    self:run(connection)
end

function SpreaderSectionControlEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.vehicle)
    streamWriteBool(streamId, self.enabled == true)
end

function SpreaderSectionControlEvent:run(connection)
    if not connection:getIsServer() then
        g_server:broadcastEvent(self, false, connection, self.vehicle)
    end
    if self.vehicle ~= nil and self.vehicle:getIsSynchronized() and self.vehicle.sscSetEnabled ~= nil then
        self.vehicle:sscSetEnabled(self.enabled, true)
    end
end

function SpreaderSectionControlEvent.sendEvent(vehicle, enabled, noEventSend)
    if noEventSend == true then
        return
    end
    if g_server ~= nil then
        g_server:broadcastEvent(SpreaderSectionControlEvent.new(vehicle, enabled), nil, nil, vehicle)
    else
        g_client:getServerConnection():sendEvent(SpreaderSectionControlEvent.new(vehicle, enabled))
    end
end

---------------------------------------------------------------------------
-- Specialization
---------------------------------------------------------------------------
-- Name, unter dem das Spiel die Specialization fuehrt (Fahrzeug-Spielstand)
SSC.SPEC_NAME = (g_currentModName or "FS25_AutoSectionControl") .. ".spreaderSectionControl"

function SSC.initSpecialization()
    if Vehicle ~= nil and Vehicle.xmlSchemaSavegame ~= nil then
        local base = "vehicles.vehicle(?)." .. SSC.SPEC_NAME
        Vehicle.xmlSchemaSavegame:register(XMLValueType.BOOL, base .. "#enabled", "Automatik an")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.INT, base .. "#manualLeft", "Von Hand eingestellte Teilbreiten links")
        Vehicle.xmlSchemaSavegame:register(XMLValueType.INT, base .. "#manualRight", "Von Hand eingestellte Teilbreiten rechts")
    end
end

-- Die Teilbreitenschaltung des Spiels speichert die aktuelle (automatische) Breite.
-- Damit nach dem Laden nicht diese als Obergrenze gilt, merken wir uns die von
-- Hand eingestellte Breite selbst.
function SSC:saveToXMLFile(xmlFile, key, usedModNames)
    local spec = self.spec_ssc
    if spec == nil or not spec.isReady then
        return
    end
    xmlFile:setValue(key .. "#enabled", spec.enabled)
    if spec.manualLeft ~= nil then
        xmlFile:setValue(key .. "#manualLeft", spec.manualLeft)
    end
    if spec.manualRight ~= nil then
        xmlFile:setValue(key .. "#manualRight", spec.manualRight)
    end
end

function SSC.prerequisitesPresent(specializations)
    return SpecializationUtil.hasSpecialization(Sprayer, specializations)
        and SpecializationUtil.hasSpecialization(VariableWorkWidth, specializations)
end

function SSC.registerFunctions(vehicleType)
    SpecializationUtil.registerFunction(vehicleType, "sscSetEnabled", SSC.sscSetEnabled)
end

function SSC.registerOverwrittenFunctions(vehicleType)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "setSectionsActive", SSC.setSectionsActive)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "getIsWorkAreaActive", SSC.getIsWorkAreaActive)
    SpecializationUtil.registerOverwrittenFunction(vehicleType, "getSprayerUsage", SSC.getSprayerUsage)
end

function SSC.registerEventListeners(vehicleType)
    for _, name in ipairs({ "onLoad", "onPostLoad", "onUpdate", "onRegisterActionEvents", "onReadStream", "onWriteStream" }) do
        SpecializationUtil.registerEventListener(vehicleType, name, SSC)
    end
end

function SSC:onLoad(savegame)
    self.spec_ssc = {
        isReady = false,
        enabled = true,
        isSlurry = false,
        sprayAreas = {},
        manualLeft = nil,   -- von Hand eingestellte Breite (Obergrenze)
        manualRight = nil,
        isApplying = false,
        forceApply = true,
        allOff = false,
        decisionTimer = 0,
        lastWidthChange = 0,
        actionEvents = {}
    }
end

-- Ist das ein Duengerstreuer bzw. Guelle-Gestaenge? (Effekte in der Fahrzeug-XML)
local function detectSpreader(self)
    local filename = self.configFileName
    if filename == nil then
        return false, false
    end
    local xmlFile = loadXMLFile("SSCVehicleCheck", filename)
    if xmlFile == nil or xmlFile == 0 then
        return false, false
    end

    local isSpreader, isSlurry = false, false
    local function scan(baseKey)
        local i = 0
        while true do
            local key = string.format("%s.effectNode(%d)", baseKey, i)
            if not hasXMLProperty(xmlFile, key) then
                break
            end
            local effectClass = getXMLString(xmlFile, key .. "#effectClass")
            local effectType = getXMLString(xmlFile, key .. "#effectType")
            local materialType = getXMLString(xmlFile, key .. "#materialType")
            if effectClass == "FertilizerMotionPathEffect" and effectType == "FERTILIZER" then
                isSpreader = true
            end
            if materialType == "slurry" then
                isSlurry = true
            end
            i = i + 1
        end
    end

    scan("vehicle.sprayer.effects")
    local s = 0
    while true do
        local key = string.format("vehicle.sprayer.sprayTypes.sprayType(%d)", s)
        if not hasXMLProperty(xmlFile, key) then
            break
        end
        scan(key .. ".effects")
        s = s + 1
    end
    delete(xmlFile)
    return isSpreader or isSlurry, isSlurry
end

function SSC:onPostLoad(savegame)
    local spec = self.spec_ssc
    local vww = self.spec_variableWorkWidth
    if vww == nil or not vww.hasSections or vww.sectionsLeft == nil or vww.sectionsRight == nil then
        return
    end

    local ok, isTarget, isSlurry = pcall(detectSpreader, self)
    if not ok or not isTarget then
        return
    end
    spec.isSlurry = isSlurry

    -- Streu-/Spritz-Arbeitsflaechen (zum Markieren der behandelten Flaeche)
    local waSpec = self.spec_workArea
    if waSpec ~= nil and waSpec.workAreas ~= nil then
        for _, workArea in ipairs(waSpec.workAreas) do
            local isSprayArea = (WorkAreaType ~= nil and WorkAreaType.SPRAYER ~= nil and workArea.type == WorkAreaType.SPRAYER)
                or workArea.functionName == "processSprayerArea"
            if isSprayArea and workArea.start ~= nil and workArea.width ~= nil and workArea.height ~= nil then
                table.insert(spec.sprayAreas, workArea)
            end
        end
    end
    if #spec.sprayAreas == 0 then
        return
    end

    -- jede Teilbreite braucht ihren Aussen-Knoten fuer die Geometrie
    for _, list in ipairs({ vww.sectionsLeft, vww.sectionsRight }) do
        for _, section in ipairs(list) do
            if section.maxWidthNode == nil then
                return
            end
        end
    end

    -- Precision Farming (regelt bei Duenger die Menge selbst)
    for key, value in pairs(self) do
        if type(key) == "string" and type(value) == "table" and string.find(string.lower(key), "%.extendedsprayer$") then
            spec.pfSprayerSpec = value
        end
    end

    spec.manualLeft = vww.leftSide
    spec.manualRight = vww.rightSide
    if savegame ~= nil and savegame.xmlFile ~= nil and savegame.key ~= nil then
        local key = savegame.key .. "." .. SSC.SPEC_NAME
        local enabled = savegame.xmlFile:getValue(key .. "#enabled")
        if enabled ~= nil then
            spec.enabled = enabled
        end
        local ml = savegame.xmlFile:getValue(key .. "#manualLeft")
        local mr = savegame.xmlFile:getValue(key .. "#manualRight")
        if ml ~= nil then
            spec.manualLeft = math.max(0, math.min(vww.leftSideMax, ml))
        end
        if mr ~= nil then
            spec.manualRight = math.max(0, math.min(vww.rightSideMax, mr))
        end
    end
    spec.isReady = true
end

---------------------------------------------------------------------------
-- Ueberschriebene Funktionen
---------------------------------------------------------------------------

-- Breite von Hand verstellt (Taste oder anderer Mod): als Obergrenze merken.
-- Auf dem Server uebernimmt danach die Automatik.
function SSC:setSectionsActive(superFunc, leftSide, rightSide, noEventSend)
    local spec = self.spec_ssc
    if spec ~= nil and spec.isReady and spec.enabled and self.isServer and not spec.isApplying then
        local vww = self.spec_variableWorkWidth
        spec.manualLeft = math.max(0, math.min(vww.leftSideMax, leftSide))
        spec.manualRight = math.max(0, math.min(vww.rightSideMax, rightSide))
        spec.forceApply = true
        spec.forceBroadcast = true -- Client hat evtl. schon lokal umgeschaltet
        return
    end
    return superFunc(self, leftSide, rightSide, noEventSend)
end

-- Alles aus: nichts streuen (sonst wuerde die Mitte weiterlaufen)
function SSC:getIsWorkAreaActive(superFunc, workArea)
    local spec = self.spec_ssc
    if spec ~= nil and spec.isReady and spec.enabled and spec.allOff then
        return false
    end
    return superFunc(self, workArea)
end

local function isPrecisionFertilizing(self)
    local pf = self.spec_ssc.pfSprayerSpec
    return pf ~= nil and (pf.isFertilizing == true or pf.isLiming == true)
end

-- Menge pro Hektar konstant halten: Verbrauch mit der Geschwindigkeit skalieren
-- (das Spiel rechnet sonst immer mit der Hoechstgeschwindigkeit)
function SSC:getSprayerUsage(superFunc, fillType, dt)
    local usage = superFunc(self, fillType, dt)
    local spec = self.spec_ssc
    if spec == nil or not spec.isReady or not spec.enabled or usage == nil or isPrecisionFertilizing(self) then
        return usage
    end
    if self.speedLimit ~= nil and self.speedLimit > 0 then
        local factor = math.min(1, self:getLastSpeed() / self.speedLimit)
        usage = usage * factor
        if usage == 0 and self.getIsAIActive ~= nil and self:getIsAIActive() then
            usage = 0.0001 -- Helfer bricht sonst ab
        end
    end
    return usage
end

---------------------------------------------------------------------------
-- An/Aus
---------------------------------------------------------------------------
function SSC:sscSetEnabled(enabled, noEventSend)
    local spec = self.spec_ssc
    if spec == nil or spec.enabled == enabled then
        return
    end
    SpreaderSectionControlEvent.sendEvent(self, enabled, noEventSend)
    spec.enabled = enabled

    if self.isServer then
        if enabled then
            local vww = self.spec_variableWorkWidth
            spec.manualLeft = vww.leftSide
            spec.manualRight = vww.rightSide
            spec.forceApply = true
        else
            -- zurueck auf die von Hand eingestellte Breite
            spec.allOff = false
            SSC.applyWidth(self, spec.manualLeft or 0, spec.manualRight or 0)
        end
    end

    if self.isClient and noEventSend ~= true and g_currentMission ~= nil and g_currentMission.showBlinkingWarning ~= nil then
        g_currentMission:showBlinkingWarning(enabled and txt("ssc_activated", "Streuer-Teilbreiten: Automatik an")
            or txt("ssc_deactivated", "Streuer-Teilbreiten: Automatik aus"), 2000)
    end
    SSC.updateActionText(self)
end

function SSC:onReadStream(streamId, connection)
    self.spec_ssc.enabled = streamReadBool(streamId)
end

function SSC:onWriteStream(streamId, connection)
    streamWriteBool(streamId, self.spec_ssc.enabled)
end

---------------------------------------------------------------------------
-- Breite setzen (ueber die Teilbreitenschaltung des Spiels)
---------------------------------------------------------------------------
function SSC.applyWidth(self, left, right)
    local spec = self.spec_ssc
    local vww = self.spec_variableWorkWidth
    spec.isApplying = true
    local ok, err = pcall(function()
        if vww.leftSide ~= left or vww.rightSide ~= right then
            self:setSectionsActive(left, right)
        elseif spec.forceBroadcast and VariableWorkWidthStateEvent ~= nil then
            -- Stand unveraendert, aber ein Client hat lokal umgeschaltet: neu verteilen
            VariableWorkWidthStateEvent.sendEvent(self, left, right, false)
        end
    end)
    spec.isApplying = false
    spec.forceBroadcast = false
    if not ok then
        Logging.warning("[SpreaderSectionControl] Teilbreiten setzen fehlgeschlagen: %s", tostring(err))
    end
end

---------------------------------------------------------------------------
-- Auswertung
---------------------------------------------------------------------------

-- Streifen einer Teilbreite (Linie A-B quer) von fromD bis toD in Fahrtrichtung:
-- gibt es dort noch unbehandelte Feldflaeche, und wie viel der Linie liegt auf dem Feld?
local function evaluateBand(grid, ax, az, bx, bz, dirX, dirZ, fromD, toD)
    local ASC = AutoSectionControl
    local len = dist2D(ax, az, bx, bz)
    local n = math.max(2, math.ceil(len / SSC.CHECK_STEP))

    -- Feldanteil auf der Linie selbst
    local onField = 0
    for i = 0, n do
        local t = i / n
        if ASC.isOnField(ax + (bx - ax) * t, az + (bz - az) * t) then
            onField = onField + 1
        end
    end
    local fieldFraction = onField / (n + 1)
    if fieldFraction < SSC.FIELD_MIN_FRACTION then
        return false, fieldFraction
    end

    -- noch etwas zu tun im Streifen? (vorne zuerst, dort findet sich am ehesten etwas)
    local steps = math.max(1, math.ceil((toD - fromD) / SSC.RANGE_STEP))
    local cellKey = ASC.cellKey
    for k = steps, 0, -1 do
        local d = fromD + (toD - fromD) * k / steps
        local ox, oz = dirX * d, dirZ * d
        for i = 0, n do
            local t = i / n
            local px, pz = ax + (bx - ax) * t + ox, az + (bz - az) * t + oz
            if grid[cellKey(px, pz)] == nil and ASC.isOnField(px, pz) then
                return true, fieldFraction
            end
        end
    end
    return false, fieldFraction
end

-- Wie viele Teilbreiten (von innen) braucht eine Seite?
local function neededCount(self, grid, sections, sideSign, maxCount, dirX, dirZ, fromD, toD)
    local root = self.rootNode
    local needed = 0
    local innerOffset = 0
    for i = 1, math.min(#sections, maxCount) do
        local node = sections[i].maxWidthNode
        local wx, wy, wz = getWorldTranslation(node)
        local lx, _, lz = worldToLocal(root, wx, wy, wz)
        local outerOffset = math.abs(lx)
        local ax, _, az = localToWorld(root, sideSign * innerOffset, 0, lz)
        local bx, _, bz = localToWorld(root, sideSign * outerOffset, 0, lz)
        if evaluateBand(grid, ax, az, bx, bz, dirX, dirZ, fromD, toD) then
            needed = i -- aeusserste Teilbreite mit Bedarf
        end
        innerOffset = outerOffset
    end
    return needed
end

-- Aktuelle Arbeitsbreite (m) aus den aktiven Teilbreiten: Abstand der aeussersten
-- aktiven Teilbreite links + rechts zur Fahrzeugmitte
function SSC.getActiveWidth(self)
    local vww = self.spec_variableWorkWidth
    local root = self.rootNode
    local left, right = vww.leftSide or 0, vww.rightSide or 0
    if vww.isActive == false then
        left, right = #vww.sectionsLeft, #vww.sectionsRight
    end
    local function outer(sections, count)
        local section = sections[math.min(count, #sections)]
        if count <= 0 or section == nil or section.maxWidthNode == nil then
            return 0
        end
        local wx, wy, wz = getWorldTranslation(section.maxWidthNode)
        local lx = worldToLocal(root, wx, wy, wz)
        return math.abs(lx)
    end
    return outer(vww.sectionsLeft, left) + outer(vww.sectionsRight, right)
end

-- Fuer das HUD: Teilbreiten von links aussen nach rechts aussen { {width, on}, ... }
function SSC.getSegments(self)
    local vww = self.spec_variableWorkWidth
    local root = self.rootNode
    local segments = {}
    local function widths(sections)
        local result, inner = {}, 0
        for i, section in ipairs(sections) do
            local w = 1
            if section.maxWidthNode ~= nil then
                local wx, wy, wz = getWorldTranslation(section.maxWidthNode)
                local lx = worldToLocal(root, wx, wy, wz)
                w = math.max(0.1, math.abs(lx) - inner)
                inner = math.abs(lx)
            end
            result[i] = w
        end
        return result
    end
    local leftOn, rightOn = vww.leftSide or 0, vww.rightSide or 0
    if vww.isActive == false then
        leftOn, rightOn = #vww.sectionsLeft, #vww.sectionsRight
    end
    local lw = widths(vww.sectionsLeft)
    for i = #vww.sectionsLeft, 1, -1 do
        segments[#segments + 1] = { width = lw[i], on = i <= leftOn }
    end
    local rw = widths(vww.sectionsRight)
    for i = 1, #vww.sectionsRight do
        segments[#segments + 1] = { width = rw[i], on = i <= rightOn }
    end
    return segments
end

local function getAreaPoints(workArea)
    local sx, _, sz = getWorldTranslation(workArea.start)
    local wx, _, wz = getWorldTranslation(workArea.width)
    local hx, _, hz = getWorldTranslation(workArea.height)
    return sx, sz, wx, wz, hx, hz
end

function SSC:onUpdate(dt, isActiveForInput, isActiveForInputIgnoreSelection, isSelected)
    local spec = self.spec_ssc
    if spec == nil or not spec.isReady or not self.isServer then
        return
    end
    local ASC = AutoSectionControl
    if ASC == nil then
        return
    end
    local vww = self.spec_variableWorkWidth

    -- Hektarzaehler (liegt in der Spec der Auto-Teilbreitenschaltung: Speichern,
    -- Multiplayer-Abgleich und Reset laufen dort)
    local hasCounter = self.spec_ascMod ~= nil and self.spec_ascMod.areaTotal ~= nil
    if hasCounter then
        ASC.checkAreaDay(self)
        ASC.syncArea(self, dt)
    end

    local turnedOn = self.getIsTurnedOn == nil or self:getIsTurnedOn()
    if not turnedOn then
        for _, workArea in ipairs(spec.sprayAreas) do
            workArea.sscLast = nil
        end
        spec.lastCountPos = nil
        return
    end

    local grid = ASC.getGrid(ASC.getSprayFillType(self))
    local speedKmh = self:getLastSpeed()
    local fillLevel = self.spec_sprayer ~= nil and self.spec_sprayer.workAreaParameters ~= nil and self.spec_sprayer.workAreaParameters.sprayFillLevel or 1
    local spreading = speedKmh > SSC.MIN_SPEED and (fillLevel == nil or fillLevel > 0)

    -- 1) behandelte Flaeche markieren (tatsaechlich aktive Streuflaeche, jedes Frame)
    local maxDepth = 0
    local anyActive = false
    for _, workArea in ipairs(spec.sprayAreas) do
        local sx, sz, wx, wz, hx, hz = getAreaPoints(workArea)
        maxDepth = math.max(maxDepth, dist2D(sx, sz, hx, hz))
        if spreading and self:getIsWorkAreaActive(workArea) and dist2D(sx, sz, wx, wz) > 0.05 then
            anyActive = true
            ASC.markQuad(grid, sx, sz, wx, wz, wx + (hx - sx), wz + (hz - sz), hx, hz)
            local last = workArea.sscLast
            if last ~= nil and dist2D(last[1], last[2], sx, sz) < 10 then
                ASC.markQuad(grid, last[1], last[2], last[3], last[4], wx, wz, sx, sz)
            end
        end
        workArea.sscLast = workArea.sscLast or {}
        workArea.sscLast[1], workArea.sscLast[2], workArea.sscLast[3], workArea.sscLast[4] = sx, sz, wx, wz
    end

    -- Hektarzaehler: aktive Arbeitsbreite x gefahrene Strecke
    if hasCounter then
        local px, _, pz = getWorldTranslation(self.rootNode)
        local last = spec.lastCountPos
        if anyActive and last ~= nil then
            local moved = dist2D(last[1], last[2], px, pz)
            if moved < 10 then
                ASC.addArea(self, SSC.getActiveWidth(self) * moved)
            end
        end
        spec.lastCountPos = spec.lastCountPos or {}
        spec.lastCountPos[1], spec.lastCountPos[2] = px, pz
    end

    if not spec.enabled or not vww.isActive then
        return
    end

    -- 2) Entscheidung (gedrosselt)
    spec.decisionTimer = spec.decisionTimer - dt
    if spec.decisionTimer > 0 and not spec.forceApply then
        return
    end
    spec.decisionTimer = SSC.DECISION_INTERVAL
    if speedKmh < SSC.MIN_SPEED and not spec.forceApply then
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
    local lookahead = SSC.LOOKAHEAD_BASE + (speedKmh / 3.6) * SSC.REACTION_TIME
    local fromD, toD = -(maxDepth + SSC.BEHIND_CHECK), lookahead + maxDepth

    -- links = +x im Fahrzeug, rechts = -x
    local left = neededCount(self, grid, vww.sectionsLeft, 1, spec.manualLeft or vww.leftSideMax, dirX, dirZ, fromD, toD)
    local right = neededCount(self, grid, vww.sectionsRight, -1, spec.manualRight or vww.rightSideMax, dirX, dirZ, fromD, toD)

    -- Einfahren erst, wenn es eine Weile ansteht (Ausfahren sofort)
    local now = g_time
    local shrinking = left < vww.leftSide or right < vww.rightSide
    if shrinking and not spec.forceApply then
        spec.shrinkSince = spec.shrinkSince or now
        if now - spec.shrinkSince < SSC.MIN_OFF_INTERVAL then
            -- nur die Seite(n) ausfahren lassen, die mehr brauchen
            left = math.max(left, vww.leftSide)
            right = math.max(right, vww.rightSide)
        end
    else
        spec.shrinkSince = nil
    end

    spec.forceApply = false
    spec.allOff = left == 0 and right == 0
    SSC.applyWidth(self, left, right)
end

---------------------------------------------------------------------------
-- Tasten
---------------------------------------------------------------------------
function SSC:onRegisterActionEvents(isActiveForInput, isActiveForInputIgnoreSelection)
    if not self.isClient then
        return
    end
    local spec = self.spec_ssc
    if spec == nil then
        return
    end
    self:clearActionEventsTable(spec.actionEvents)
    spec.toggleEventId = nil

    if isActiveForInputIgnoreSelection and spec.isReady then
        local _, toggleId = self:addActionEvent(spec.actionEvents, InputAction.SSC_TOGGLE, self, SSC.actionEventToggle, false, true, false, true, nil)
        if toggleId ~= nil then
            spec.toggleEventId = toggleId
            g_inputBinding:setActionEventTextPriority(toggleId, GS_PRIO_NORMAL)
        end
        -- behandelte Flaeche zuruecksetzen (gleiche Taste wie bei der Feldspritze)
        if self.ascResetCoverage ~= nil then
            local _, resetId = self:addActionEvent(spec.actionEvents, InputAction.ASC_RESET, self, SSC.actionEventReset, false, true, false, true, nil)
            if resetId ~= nil then
                g_inputBinding:setActionEventTextPriority(resetId, GS_PRIO_LOW)
            end
        end
        -- HUD-Maus-Modus (verschieben, Tageszaehler zuruecksetzen)
        if InputAction.ASC_HUD_MOVE ~= nil and AutoSectionControlHud ~= nil then
            local _, hudId = self:addActionEvent(spec.actionEvents, InputAction.ASC_HUD_MOVE, self, SSC.actionEventHudMove, false, true, false, true, nil)
            if hudId ~= nil then
                g_inputBinding:setActionEventTextPriority(hudId, GS_PRIO_LOW)
            end
        end
        SSC.updateActionText(self)
    end
end

function SSC.actionEventToggle(self, actionName, inputValue, callbackState, isAnalog)
    self:sscSetEnabled(not self.spec_ssc.enabled)
end

function SSC.actionEventReset(self, actionName, inputValue, callbackState, isAnalog)
    self:ascResetCoverage()
end

function SSC.actionEventHudMove(self, actionName, inputValue, callbackState, isAnalog)
    AutoSectionControlHud.toggleEditMode()
end

function SSC.updateActionText(self)
    local spec = self.spec_ssc
    if spec ~= nil and spec.toggleEventId ~= nil then
        local state = spec.enabled and txt("asc_stateOn", "AN") or txt("asc_stateOff", "AUS")
        g_inputBinding:setActionEventText(spec.toggleEventId, string.format("%s: %s", txt("ssc_name", "Streuer-Teilbreiten"), state))
    end
end
