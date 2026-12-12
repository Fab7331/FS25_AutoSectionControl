--
-- AutoSectionControlBoom
-- Automatische Gestaengefuehrung: Ist die Spritze aus oder sind alle Teilbreiten
-- abgeschaltet (z. B. am Vorgewende), faehrt das Gestaenge hoch. Beim Einschalten
-- faehrt es wieder auf die Arbeitshoehe.
--
-- Zwei Wege:
--  1) Set min / Set max im HUD (empfohlen, geht bei jedem Modell):
--     Der Spieler stellt das Gestaenge von Hand ein und speichert die Stellung.
--     Gemerkt wird die Position ALLER Hydraulik-Funktionen der Spritze (Hoehe,
--     Seiten-Neigung, ...). Gefahren werden die Funktionen, die sich zwischen
--     "min" und "max" unterscheiden.
--     - Set max = Vorgewende-Stellung (angehoben)
--     - Set min = Arbeitsstellung. Ohne Set min geht es zurueck auf die Stellung
--       von vor dem Anheben.
--  2) Ohne Set max: Hoehen-Tool (Achse AXIS_SPRAYER_ARM) suchen und mit einer
--     kleinen Probebewegung herausfinden, wo "hoch" ist.
--
-- Bewegt wird ueber die Zielposition der Moving Tools - das Spiel faehrt sie
-- selbst und gleicht das im Multiplayer ab. Gesteuert wird nur auf dem Server.
--

AutoSectionControlBoom = {}
local B = AutoSectionControlBoom

B.LIFT_HEIGHT    = 1.0   -- Variante 2: so viele Meter wird angehoben (hoechstens bis zum Anschlag)
B.LIFT_DELAY     = 300   -- ms, so lange muss "alles aus" anstehen, bevor angehoben wird
B.TOLERANCE      = 0.004 -- Zielgenauigkeit (Anteil des Verstellbereichs)
B.MIN_DIFFERENCE = 0.01  -- Tools, die sich zwischen min und max weniger unterscheiden, bleiben stehen
B.PROBE_STEP     = 0.04
B.PROBE_TIMEOUT  = 2500
B.MIN_HEIGHT_CHANGE = 0.005
B.MOVE_TIMEOUT   = 20000 -- ms, laenger faehrt die Automatik nicht in eine Richtung

B.SET_MIN = 1
B.SET_MAX = 2

---------------------------------------------------------------------------
-- Tools
---------------------------------------------------------------------------
local function hasRange(tool)
    return (tool.rotMin ~= nil and tool.rotMax ~= nil and tool.rotSpeed ~= nil)
        or (tool.transMin ~= nil and tool.transMax ~= nil and tool.transSpeed ~= nil)
        or (tool.animName ~= nil and tool.animSpeed ~= nil)
end

-- vom Spieler steuerbare Hydraulik-Funktion mit festem Verstellbereich
local function isControllableTool(tool)
    return tool ~= nil and tool.node ~= nil and tool.axisActionIndex ~= nil and hasRange(tool)
end

local function isBoomHeightTool(tool)
    if not isControllableTool(tool) then
        return false
    end
    if InputAction ~= nil and InputAction.AXIS_SPRAYER_ARM ~= nil and tool.axisActionIndex == InputAction.AXIS_SPRAYER_ARM then
        return true
    end
    if tool.axis ~= nil and string.find(tool.axis, "SPRAYER_ARM") ~= nil then
        return true
    end
    return tool.axisActionIcon ~= nil and string.find(tool.axisActionIcon, "SPRAYER_ARM") ~= nil
end

local function getState(self, tool)
    return Cylindered.getMovingToolState(self, tool)
end

local function stop(tool)
    tool.curTargetPosition = nil
    tool.curTargetDirection = nil
end

-- Tool Richtung Ziel fahren lassen; true = angekommen
local function driveTo(self, tool, target)
    local state = getState(self, tool)
    local diff = target - state
    if math.abs(diff) <= B.TOLERANCE then
        stop(tool)
        return true
    end
    local speed = math.max(0.15, math.min(1, math.abs(diff) * 8))
    tool.curTargetPosition = target
    tool.curTargetDirection = diff > 0 and speed or -speed
    return false
end

-- mehrere Tools fahren; states = { [toolIndex] = Ziel }
local function driveAll(self, boom, states)
    local done = true
    for index, target in pairs(states) do
        local tool = boom.tools[index]
        if tool ~= nil then
            local isActive = self.getIsMovingToolActive == nil or self:getIsMovingToolActive(tool)
            if isActive then
                if not driveTo(self, tool, target) then
                    done = false
                end
            else
                stop(tool)
            end
        end
    end
    return done
end

local function stopAll(boom)
    for _, tool in pairs(boom.tools) do
        stop(tool)
    end
end

local function snapshot(self, boom)
    local states = {}
    for index, tool in pairs(boom.tools) do
        states[index] = getState(self, tool)
    end
    return states
end

-- Zeichenkette "index:wert index:wert" fuer den Spielstand
local function encodeStates(states)
    if states == nil then
        return nil
    end
    local parts = {}
    for index, value in pairs(states) do
        parts[#parts + 1] = string.format("%d:%.4f", index, value)
    end
    return table.concat(parts, " ")
end

local function decodeStates(text)
    if text == nil or text == "" then
        return nil
    end
    local states = {}
    for i, v in string.gmatch(text, "(%d+):(%-?[%d%.]+)") do
        states[tonumber(i)] = tonumber(v)
    end
    return next(states) ~= nil and states or nil
end

---------------------------------------------------------------------------
-- Laden / Speichern
---------------------------------------------------------------------------
function B.init(self, savegame)
    local spec = self.spec_ascMod
    local cyl = self.spec_cylindered
    if cyl == nil or cyl.movingTools == nil then
        return
    end

    local tools = {}
    local heightIndex = nil
    for index, tool in ipairs(cyl.movingTools) do
        if isControllableTool(tool) then
            tools[index] = tool
            if heightIndex == nil and isBoomHeightTool(tool) then
                heightIndex = index
            end
        end
    end
    if next(tools) == nil then
        return
    end

    spec.boom = {
        tools = tools,
        heightIndex = heightIndex,
        refNode = spec.sprayAreas[1] ~= nil and spec.sprayAreas[1].start or nil,
        phase = "idle",       -- idle | probe | up | down
        minStates = nil,      -- Set min (Arbeitsstellung)
        maxStates = nil,      -- Set max (Vorgewende-Stellung)
        savedStates = nil,    -- Stellung vor dem Anheben
        upSign = nil,
        heightPerState = nil,
        wantUpSince = nil,
        probeFailed = false,
        minSet = false,       -- fuer die HUD-Anzeige (auch auf Clients)
        maxSet = false
    }

    if savegame ~= nil and savegame.xmlFile ~= nil and savegame.key ~= nil then
        local key = savegame.key .. "." .. AutoSectionControl.SPEC_NAME
        local boom = spec.boom
        boom.minStates = decodeStates(savegame.xmlFile:getValue(key .. "#boomMin"))
        boom.maxStates = decodeStates(savegame.xmlFile:getValue(key .. "#boomMax"))
        boom.minSet = boom.minStates ~= nil
        boom.maxSet = boom.maxStates ~= nil
        boom.minHeight = savegame.xmlFile:getValue(key .. "#boomMinHeight")
        boom.maxHeight = savegame.xmlFile:getValue(key .. "#boomMaxHeight")
        B.updateLabels(boom)
        -- im angehobenen Zustand gespeichert: Arbeitsstellung uebernehmen
        boom.savedStates = decodeStates(savegame.xmlFile:getValue(key .. "#boomSaved"))
        if boom.savedStates ~= nil then
            boom.phase = "up"
        end
    end
end

function B.saveToXMLFile(self, xmlFile, key)
    local boom = self.spec_ascMod ~= nil and self.spec_ascMod.boom or nil
    if boom == nil then
        return
    end
    if boom.minStates ~= nil then
        xmlFile:setValue(key .. "#boomMin", encodeStates(boom.minStates))
    end
    if boom.maxStates ~= nil then
        xmlFile:setValue(key .. "#boomMax", encodeStates(boom.maxStates))
    end
    if boom.minHeight ~= nil then
        xmlFile:setValue(key .. "#boomMinHeight", boom.minHeight)
    end
    if boom.maxHeight ~= nil then
        xmlFile:setValue(key .. "#boomMaxHeight", boom.maxHeight)
    end
    if boom.savedStates ~= nil and (boom.phase == "up" or boom.phase == "probe") then
        xmlFile:setValue(key .. "#boomSaved", encodeStates(boom.savedStates))
    end
end

---------------------------------------------------------------------------
-- Set min / Set max
---------------------------------------------------------------------------
-- Hoehe der Duesen ueber dem Boden (fuer die Anzeige)
local function getHeightAboveGround(self, boom)
    if boom.refNode == nil or getTerrainHeightAtWorldPos == nil or g_terrainNode == nil then
        return nil
    end
    local x, y, z = getWorldTranslation(boom.refNode)
    return y - getTerrainHeightAtWorldPos(g_terrainNode, x, y, z)
end

-- Anzeigetexte fuer das HUD: Hoehe in m, oder - falls sich die Duesenhoehe
-- nicht aendert (Modell hebt anders) - Stellung der staerksten Funktion in %.
function B.updateLabels(boom)
    boom.minLabel, boom.maxLabel = nil, nil
    local useHeight = boom.minHeight ~= nil or boom.maxHeight ~= nil
    if boom.minHeight ~= nil and boom.maxHeight ~= nil and math.abs(boom.maxHeight - boom.minHeight) < 0.02 then
        useHeight = false
    end
    if useHeight then
        if boom.minHeight ~= nil then
            boom.minLabel = string.format("%.2f m", boom.minHeight)
        end
        if boom.maxHeight ~= nil then
            boom.maxLabel = string.format("%.2f m", boom.maxHeight)
        end
        return
    end
    -- Funktion mit dem groessten Unterschied zwischen min und max
    local minS, maxS = boom.minStates, boom.maxStates
    local bestIndex, bestDiff = nil, -1
    for index, value in pairs(maxS or minS or {}) do
        local other = (minS ~= nil and maxS ~= nil) and minS[index] or value
        local diff = math.abs(value - (other or value))
        if diff > bestDiff then
            bestIndex, bestDiff = index, diff
        end
    end
    if bestDiff <= 0.001 and boom.heightIndex ~= nil then
        bestIndex = boom.heightIndex
    end
    if bestIndex ~= nil then
        if minS ~= nil and minS[bestIndex] ~= nil then
            boom.minLabel = string.format("%d %%", math.floor(minS[bestIndex] * 100 + 0.5))
        end
        if maxS ~= nil and maxS[bestIndex] ~= nil then
            boom.maxLabel = string.format("%d %%", math.floor(maxS[bestIndex] * 100 + 0.5))
        end
    end
end

-- Aktuelle Stellung merken. Gesteuert wird nur auf dem Server; auf Clients
-- dient die (synchronisierte) Stellung nur der Anzeige.
function B.set(self, which)
    local boom = self.spec_ascMod ~= nil and self.spec_ascMod.boom or nil
    if boom == nil then
        return
    end
    local states = snapshot(self, boom)
    local height = getHeightAboveGround(self, boom)
    if which == B.SET_MIN then
        boom.minStates = states
        boom.minHeight = height
        boom.minSet = true
    else
        boom.maxStates = states
        boom.maxHeight = height
        boom.maxSet = true
    end
    B.updateLabels(boom)

    if self.isServer then
        -- laufende Bewegung abbrechen, die neue Stellung gilt ab jetzt
        stopAll(boom)
        boom.phase = "idle"
        boom.savedStates = nil
        boom.wantUpSince = nil
    end
end

---------------------------------------------------------------------------
-- Steuerung
---------------------------------------------------------------------------
local function isAllOff(spec)
    if spec.mode == "section" then
        return spec.allOff == true
    end
    if spec.mode == "workArea" and #spec.groups > 0 then
        for _, group in ipairs(spec.groups) do
            if group.isActive then
                return false
            end
        end
        return true
    end
    return false
end

local function isAIActive(self)
    local root = self.rootVehicle or self
    return root.getIsAIActive ~= nil and root:getIsAIActive()
end

local function isPlayerMoving(boom)
    for _, tool in pairs(boom.tools) do
        if tool.move ~= nil and tool.move ~= 0 then
            return true
        end
    end
    return false
end

local function getRefHeight(self, boom)
    local x, y, z = getWorldTranslation(boom.refNode)
    local _, ly, _ = worldToLocal(self.rootNode, x, y, z)
    return ly
end

-- Zielstellung oben
local function getUpStates(self, boom)
    if boom.maxStates ~= nil then
        -- nur Tools, die sich zwischen Arbeits- und Vorgewende-Stellung unterscheiden
        local reference = boom.minStates or boom.savedStates or {}
        local states = {}
        for index, value in pairs(boom.maxStates) do
            local ref = reference[index]
            if ref == nil or math.abs(value - ref) >= B.MIN_DIFFERENCE then
                states[index] = value
            end
        end
        return states
    end
    -- automatisch: Hoehen-Tool um B.LIFT_HEIGHT anheben
    if boom.heightIndex ~= nil and boom.upSign ~= nil and boom.savedStates ~= nil then
        local start = boom.savedStates[boom.heightIndex] or 0
        local step = 1
        if boom.heightPerState ~= nil and boom.heightPerState > 0.0001 then
            step = B.LIFT_HEIGHT / boom.heightPerState
        end
        return { [boom.heightIndex] = math.max(0, math.min(1, start + boom.upSign * step)) }
    end
    return nil
end

-- Zielstellung unten: Set min, sonst die Stellung von vor dem Anheben
local function getDownStates(boom)
    local states = {}
    local up = boom.maxStates or {}
    local source = boom.minStates or boom.savedStates
    if source == nil then
        return nil
    end
    for index, value in pairs(source) do
        -- bei Set min nur die Tools zuruecksetzen, die auch angehoben werden
        if boom.minStates == nil or up[index] == nil or math.abs(up[index] - value) >= B.MIN_DIFFERENCE then
            states[index] = value
        end
    end
    return states
end

local function canLiftAutomatically(boom)
    return boom.maxStates ~= nil or (boom.heightIndex ~= nil and boom.refNode ~= nil and not boom.probeFailed)
end

function B.update(self, dt)
    local spec = self.spec_ascMod
    local boom = spec.boom
    if boom == nil then
        return
    end

    -- Spieler bewegt selbst: Automatik fuer diesen Durchgang beenden
    if isPlayerMoving(boom) then
        if boom.phase ~= "idle" then
            stopAll(boom)
            boom.phase = "idle"
            boom.savedStates = nil
        end
        boom.wantUpSince = nil
        return
    end

    if isAIActive(self) then
        if boom.phase ~= "idle" then
            stopAll(boom)
        end
        boom.wantUpSince = nil
        return
    end

    local turnedOn = self.getIsTurnedOn == nil or self:getIsTurnedOn()
    local wantUp = spec.enabled and canLiftAutomatically(boom) and (not turnedOn or isAllOff(spec))
    if wantUp then
        boom.wantUpSince = boom.wantUpSince or g_time
    else
        boom.wantUpSince = nil
    end
    local liftNow = boom.wantUpSince ~= nil and g_time - boom.wantUpSince >= B.LIFT_DELAY

    if boom.phase == "idle" then
        if liftNow then
            boom.savedStates = snapshot(self, boom)
            boom.moveStart = g_time
            if boom.maxStates == nil and boom.upSign == nil then
                -- Richtung des Hoehen-Tools noch unbekannt: kleine Probebewegung
                local s = boom.savedStates[boom.heightIndex]
                boom.probeStartState = s
                boom.probeStartHeight = getRefHeight(self, boom)
                boom.probeTarget = s + ((s <= 1 - B.PROBE_STEP) and B.PROBE_STEP or -B.PROBE_STEP)
                boom.probeTime = g_time
                boom.phase = "probe"
            else
                boom.phase = "up"
                boom.upDone = false
            end
        end

    elseif boom.phase == "probe" then
        local tool = boom.tools[boom.heightIndex]
        local reached = driveTo(self, tool, boom.probeTarget)
        if reached or g_time - boom.probeTime > B.PROBE_TIMEOUT then
            stop(tool)
            local ds = getState(self, tool) - boom.probeStartState
            local dh = getRefHeight(self, boom) - boom.probeStartHeight
            if math.abs(ds) < 0.005 or math.abs(dh) < B.MIN_HEIGHT_CHANGE then
                boom.probeFailed = true
                print(string.format("[AutoSectionControl] Info: %s - Gestaengehoehe nicht automatisch erkannt, im HUD mit SET MIN / SET MAX einstellen.", tostring(self:getName())))
                boom.phase = "down"
                return
            end
            boom.upSign = (dh / ds) > 0 and 1 or -1
            boom.heightPerState = math.abs(dh / ds)
            boom.phase = wantUp and "up" or "down"
            boom.upDone = false
            boom.moveStart = g_time
        end

    elseif boom.phase == "up" then
        if not wantUp then
            boom.phase = "down"
            boom.moveStart = g_time
            boom.upDone = false
        elseif not boom.upDone then
            local states = getUpStates(self, boom)
            if states ~= nil then
                if driveAll(self, boom, states) or g_time - (boom.moveStart or g_time) > B.MOVE_TIMEOUT then
                    stopAll(boom)
                    boom.upDone = true
                end
            end
        end

    elseif boom.phase == "down" then
        if liftNow then
            boom.phase = "up"
            boom.moveStart = g_time
            boom.upDone = false
        else
            local states = getDownStates(boom)
            if states == nil or driveAll(self, boom, states) or g_time - (boom.moveStart or g_time) > B.MOVE_TIMEOUT then
                stopAll(boom)
                boom.phase = "idle"
                boom.savedStates = nil
            end
        end
    end
end

-- Automatik ausgeschaltet: zurueck auf Arbeitshoehe
function B.onDisabled(self)
    local boom = self.spec_ascMod.boom
    if boom ~= nil and boom.phase ~= "idle" then
        boom.phase = "down"
        boom.moveStart = g_time
        boom.wantUpSince = nil
    end
end
