--
-- AutoSectionControlSave
-- Speichert die behandelte Flaeche im Savegame-Ordner (autoSectionControl.xml)
-- und laedt sie beim Start wieder. Nur der Server (bzw. Einzelspieler) speichert.
--
-- Format: pro Fuellgut und Rasterzeile (z) eine Liste von Laeufen "startX:laenge".
--

AutoSectionControlSave = {}
local ASCSave = AutoSectionControlSave

ASCSave.FILENAME = "autoSectionControl.xml"
ASCSave.VERSION = 1
ASCSave.ROW_FACTOR = 40000 -- muss zu cellKey() in AutoSectionControl.lua passen

local function getPath(directory)
    if directory == nil or directory == "" then
        return nil
    end
    return directory .. "/" .. ASCSave.FILENAME
end

local function getFillTypeName(fillType)
    if fillType == 0 then
        return "UNKNOWN"
    end
    return g_fillTypeManager:getFillTypeNameByIndex(fillType)
end

local function getFillTypeIndex(name)
    if name == "UNKNOWN" then
        return 0
    end
    return g_fillTypeManager:getFillTypeIndexByName(name)
end

function ASCSave.save(directory)
    local path = getPath(directory)
    local ASC = AutoSectionControl
    if path == nil or ASC == nil then
        return
    end

    local xmlFile = XMLFile.create("ascSaveXML", path, "autoSectionControl")
    if xmlFile == nil then
        Logging.warning("[AutoSectionControl] Konnte %s nicht anlegen.", path)
        return
    end

    xmlFile:setInt("autoSectionControl#version", ASCSave.VERSION)
    xmlFile:setFloat("autoSectionControl#cellSize", ASC.CELL_SIZE)

    local factor = ASCSave.ROW_FACTOR
    local fillTypeIndex = 0
    local totalCells = 0

    for fillType, grid in pairs(ASC.coverage) do
        local name = getFillTypeName(fillType)
        if name ~= nil then
            -- Zellen nach Zeilen sortieren
            local rows = {}
            for key in pairs(grid) do
                local x = math.floor(key / factor)
                local z = key - x * factor
                local row = rows[z]
                if row == nil then
                    row = {}
                    rows[z] = row
                end
                row[#row + 1] = x
                totalCells = totalCells + 1
            end

            local zs = {}
            for z in pairs(rows) do
                zs[#zs + 1] = z
            end

            if #zs > 0 then
                table.sort(zs)
                local fillTypeKey = string.format("autoSectionControl.fillType(%d)", fillTypeIndex)
                xmlFile:setString(fillTypeKey .. "#name", name)

                for rowIndex, z in ipairs(zs) do
                    local cols = rows[z]
                    table.sort(cols)

                    local parts = {}
                    local start, prev = cols[1], cols[1]
                    for i = 2, #cols do
                        local c = cols[i]
                        if c ~= prev + 1 then
                            parts[#parts + 1] = start .. ":" .. (prev - start + 1)
                            start = c
                        end
                        prev = c
                    end
                    parts[#parts + 1] = start .. ":" .. (prev - start + 1)

                    local rowKey = string.format("%s.row(%d)", fillTypeKey, rowIndex - 1)
                    xmlFile:setInt(rowKey .. "#z", z)
                    xmlFile:setString(rowKey .. "#runs", table.concat(parts, " "))
                end

                fillTypeIndex = fillTypeIndex + 1
            end
        end
    end

    xmlFile:save()
    xmlFile:delete()
    print(string.format("[AutoSectionControl] Behandelte Flaeche gespeichert (%d Zellen)", totalCells))
end

function ASCSave.load(directory)
    local path = getPath(directory)
    local ASC = AutoSectionControl
    if path == nil or ASC == nil or not fileExists(path) then
        return
    end

    local xmlFile = XMLFile.load("ascLoadXML", path)
    if xmlFile == nil then
        return
    end

    local cellSize = xmlFile:getFloat("autoSectionControl#cellSize", ASC.CELL_SIZE)
    if math.abs(cellSize - ASC.CELL_SIZE) > 0.001 then
        Logging.warning("[AutoSectionControl] Gespeicherte Rastergroesse (%.2f) passt nicht zur aktuellen (%.2f) - behandelte Flaeche wird nicht geladen.", cellSize, ASC.CELL_SIZE)
        xmlFile:delete()
        return
    end

    local factor = ASCSave.ROW_FACTOR
    local totalCells = 0
    local i = 0
    while true do
        local fillTypeKey = string.format("autoSectionControl.fillType(%d)", i)
        if not xmlFile:hasProperty(fillTypeKey) then
            break
        end

        local fillType = getFillTypeIndex(xmlFile:getString(fillTypeKey .. "#name", ""))
        if fillType ~= nil then
            local grid = ASC.getGrid(fillType)
            local j = 0
            while true do
                local rowKey = string.format("%s.row(%d)", fillTypeKey, j)
                if not xmlFile:hasProperty(rowKey) then
                    break
                end
                local z = xmlFile:getInt(rowKey .. "#z")
                local runs = xmlFile:getString(rowKey .. "#runs", "")
                if z ~= nil then
                    for s, l in string.gmatch(runs, "(%-?%d+):(%d+)") do
                        local startX = tonumber(s)
                        for x = startX, startX + tonumber(l) - 1 do
                            grid[x * factor + z] = true
                            totalCells = totalCells + 1
                        end
                    end
                end
                j = j + 1
            end
        end
        i = i + 1
    end

    xmlFile:delete()
    print(string.format("[AutoSectionControl] Behandelte Flaeche geladen (%d Zellen)", totalCells))
end

---------------------------------------------------------------------------
-- Einhaengen ins Spiel
---------------------------------------------------------------------------
local function isServer()
    return g_currentMission ~= nil and g_currentMission.getIsServer ~= nil and g_currentMission:getIsServer()
end

-- Beim Speichern des Spielstands mitspeichern
if FSCareerMissionInfo ~= nil and FSCareerMissionInfo.saveToXMLFile ~= nil then
    FSCareerMissionInfo.saveToXMLFile = Utils.appendedFunction(FSCareerMissionInfo.saveToXMLFile, function(missionInfo)
        if isServer() then
            local ok, err = pcall(ASCSave.save, missionInfo.savegameDirectory)
            if not ok then
                Logging.error("[AutoSectionControl] Speichern fehlgeschlagen: %s", tostring(err))
            end
        end
    end)
else
    Logging.warning("[AutoSectionControl] FSCareerMissionInfo.saveToXMLFile nicht gefunden - behandelte Flaeche wird nicht gespeichert.")
end

-- Beim Laden der Karte einlesen, beim Verlassen leeren
local listener = {}

function listener:loadMap(name)
    if AutoSectionControl ~= nil then
        AutoSectionControl.coverage = {}
        AutoSectionControl.groundMap = nil
    end
    if isServer() and g_currentMission.missionInfo ~= nil then
        local ok, err = pcall(ASCSave.load, g_currentMission.missionInfo.savegameDirectory)
        if not ok then
            Logging.error("[AutoSectionControl] Laden fehlgeschlagen: %s", tostring(err))
        end
    end
end

function listener:deleteMap()
    if AutoSectionControl ~= nil then
        AutoSectionControl.coverage = {}
        AutoSectionControl.groundMap = nil
    end
end

addModEventListener(listener)
