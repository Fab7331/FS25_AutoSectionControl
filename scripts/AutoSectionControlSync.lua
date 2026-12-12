--
-- AutoSectionControlSync
-- Multiplayer: schickt die behandelte Flaeche vom Server an alle Mitspieler,
-- damit jeder sie auf seiner Minimap sieht.
--
--  * Neue Zellen werden gesammelt und etwa einmal pro Sekunde verschickt.
--  * Wer dem Spiel beitritt, bekommt die komplette bisherige Flaeche.
--  * Zuruecksetzen (Strg + L) loescht die Flaeche bei allen.
--
-- Format: pro Rasterzeile (z) Laeufe {startX, laenge} - wie im Spielstand.
-- x/z sind die Zellindizes inkl. Versatz (0..40000), passen also in UInt16.
--

AutoSectionControlSync = {}
local S = AutoSectionControlSync

S.SEND_INTERVAL      = 1000 -- ms zwischen zwei Paketen mit neuen Zellen
S.MAX_ROWS_PER_EVENT = 1500 -- grosse Flaechen in mehrere Pakete aufteilen
S.ROW_FACTOR         = 40000

S.timer = 0

---------------------------------------------------------------------------
-- Kodierung
---------------------------------------------------------------------------

-- Schluessel -> Zeilen { {z = z, runs = {start, len, start, len, ...}}, ... }
-- addKeys(callback) ruft callback(key) fuer jede Zelle auf
local function encodeRows(addKeys)
    local factor = S.ROW_FACTOR
    local byRow = {}
    addKeys(function(key)
        local x = math.floor(key / factor)
        local z = key - x * factor
        local row = byRow[z]
        if row == nil then
            row = {}
            byRow[z] = row
        end
        row[#row + 1] = x
    end)

    local zs = {}
    for z in pairs(byRow) do
        zs[#zs + 1] = z
    end
    table.sort(zs)

    local rows = {}
    for _, z in ipairs(zs) do
        local cols = byRow[z]
        table.sort(cols)
        local runs = {}
        local start, prev = cols[1], cols[1]
        for i = 2, #cols do
            local c = cols[i]
            if c ~= prev then -- doppelte Eintraege ueberspringen
                if c ~= prev + 1 then
                    runs[#runs + 1] = start
                    runs[#runs + 1] = prev - start + 1
                    start = c
                end
                prev = c
            end
        end
        runs[#runs + 1] = start
        runs[#runs + 1] = prev - start + 1
        rows[#rows + 1] = { z = z, runs = runs }
    end
    return rows
end

function S.encodeList(list)
    return encodeRows(function(add)
        for _, key in ipairs(list) do
            add(key)
        end
    end)
end

function S.encodeGrid(grid)
    return encodeRows(function(add)
        for key in pairs(grid) do
            add(key)
        end
    end)
end

-- Client: empfangene Zeilen ins Raster uebernehmen
function S.applyRows(fillType, clear, rows)
    local ASC = AutoSectionControl
    if ASC == nil then
        return
    end
    if clear then
        ASC.coverage[fillType] = nil
    end
    if rows == nil or #rows == 0 then
        return
    end

    local grid = ASC.getGrid(fillType)
    local blocks = ASC.getBlocks(grid)
    local factor = S.ROW_FACTOR
    for _, row in ipairs(rows) do
        local z = row.z
        local runs = row.runs
        for i = 1, #runs - 1, 2 do
            local startX, len = runs[i], runs[i + 1]
            for x = startX, startX + len - 1 do
                grid[x * factor + z] = true
                blocks[ASC.blockKeyFromCell(x - 20000, z - 20000)] = true
            end
        end
    end
end

---------------------------------------------------------------------------
-- Netzwerk-Event
---------------------------------------------------------------------------
AutoSectionControlCoverageEvent = {}
local AutoSectionControlCoverageEvent_mt = Class(AutoSectionControlCoverageEvent, Event)
InitEventClass(AutoSectionControlCoverageEvent, "AutoSectionControlCoverageEvent")

function AutoSectionControlCoverageEvent.emptyNew()
    return Event.new(AutoSectionControlCoverageEvent_mt)
end

function AutoSectionControlCoverageEvent.new(fillType, clear, rows)
    local self = AutoSectionControlCoverageEvent.emptyNew()
    self.fillType = fillType
    self.clear = clear
    self.rows = rows or {}
    return self
end

function AutoSectionControlCoverageEvent:writeStream(streamId, connection)
    streamWriteUIntN(streamId, self.fillType, FillTypeManager.SEND_NUM_BITS)
    streamWriteBool(streamId, self.clear == true)
    streamWriteUInt16(streamId, #self.rows)
    for _, row in ipairs(self.rows) do
        streamWriteUInt16(streamId, row.z)
        streamWriteUInt16(streamId, #row.runs / 2)
        for i = 1, #row.runs do
            streamWriteUInt16(streamId, row.runs[i])
        end
    end
end

function AutoSectionControlCoverageEvent:readStream(streamId, connection)
    self.fillType = streamReadUIntN(streamId, FillTypeManager.SEND_NUM_BITS)
    self.clear = streamReadBool(streamId)
    local numRows = streamReadUInt16(streamId)
    self.rows = {}
    for r = 1, numRows do
        local z = streamReadUInt16(streamId)
        local numRuns = streamReadUInt16(streamId)
        local runs = {}
        for i = 1, numRuns * 2 do
            runs[i] = streamReadUInt16(streamId)
        end
        self.rows[r] = { z = z, runs = runs }
    end
    self:run(connection)
end

function AutoSectionControlCoverageEvent:run(connection)
    -- nur Daten vom Server annehmen
    if connection:getIsServer() then
        S.applyRows(self.fillType, self.clear, self.rows)
    end
end

---------------------------------------------------------------------------
-- Senden (Server)
---------------------------------------------------------------------------

-- connection = nil -> an alle Mitspieler
function S.sendRows(fillType, clear, rows, connection)
    local function send(event)
        if connection ~= nil then
            connection:sendEvent(event)
        elseif g_server ~= nil then
            g_server:broadcastEvent(event)
        end
    end

    if #rows == 0 then
        if clear then
            send(AutoSectionControlCoverageEvent.new(fillType, true, {}))
        end
        return
    end

    local first = true
    for i = 1, #rows, S.MAX_ROWS_PER_EVENT do
        local chunk = {}
        for j = i, math.min(i + S.MAX_ROWS_PER_EVENT - 1, #rows) do
            chunk[#chunk + 1] = rows[j]
        end
        send(AutoSectionControlCoverageEvent.new(fillType, clear and first, chunk))
        first = false
    end
end

-- Neuem Mitspieler die komplette Flaeche schicken
function S.sendAll(connection)
    local ASC = AutoSectionControl
    if ASC == nil then
        return
    end
    for fillType, grid in pairs(ASC.coverage) do
        if next(grid) ~= nil then
            S.sendRows(fillType, true, S.encodeGrid(grid), connection)
        end
    end
end

-- Strg + L auf dem Server: bei allen loeschen
function S.onCoverageReset(fillType)
    local ASC = AutoSectionControl
    if ASC == nil or not ASC.trackPending then
        return
    end
    ASC.pendingCells[fillType] = nil
    S.sendRows(fillType, true, {}, nil)
end

local function isMultiplayerServer()
    return g_currentMission ~= nil and g_currentMission:getIsServer()
        and g_currentMission.missionDynamicInfo ~= nil and g_currentMission.missionDynamicInfo.isMultiplayer == true
end

---------------------------------------------------------------------------
-- Einhaengen
---------------------------------------------------------------------------
local listener = {}

function listener:loadMap(name)
    local ASC = AutoSectionControl
    if ASC ~= nil then
        ASC.pendingCells = {}
        ASC.trackPending = isMultiplayerServer()
    end
    S.timer = 0
end

function listener:deleteMap()
    local ASC = AutoSectionControl
    if ASC ~= nil then
        ASC.pendingCells = {}
        ASC.trackPending = false
    end
end

function listener:update(dt)
    local ASC = AutoSectionControl
    if ASC == nil or not ASC.trackPending then
        return
    end

    S.timer = S.timer + dt
    if S.timer < S.SEND_INTERVAL then
        return
    end
    S.timer = 0

    for fillType, list in pairs(ASC.pendingCells) do
        if #list > 0 then
            ASC.pendingCells[fillType] = {}
            local ok, err = pcall(function()
                S.sendRows(fillType, false, S.encodeList(list), nil)
            end)
            if not ok then
                Logging.error("[AutoSectionControl] Senden der Flaeche fehlgeschlagen: %s", tostring(err))
            end
        end
    end
end

addModEventListener(listener)

-- Neue Mitspieler: das Spiel ruft AISystem:onClientJoined fuer jede neue Verbindung auf
if AISystem ~= nil and AISystem.onClientJoined ~= nil then
    AISystem.onClientJoined = Utils.appendedFunction(AISystem.onClientJoined, function(aiSystem, connection)
        local ok, err = pcall(S.sendAll, connection)
        if not ok then
            Logging.error("[AutoSectionControl] Senden der Flaeche an neuen Mitspieler fehlgeschlagen: %s", tostring(err))
        end
    end)
else
    Logging.warning("[AutoSectionControl] AISystem.onClientJoined nicht gefunden - neue Mitspieler bekommen die bisherige Flaeche erst nach und nach.")
end
