--
-- Registriert die Specializations und haengt sie an die passenden Fahrzeugtypen.
--
--  * autoSectionControl        -> alle Fahrzeuge mit Sprayer + WorkArea (Feldspritzen)
--  * spreaderSectionControl    -> alle Fahrzeuge mit Sprayer + VariableWorkWidth
--    (Duengerstreuer und Guellegestaenge mit Teilbreiten; ersetzt den frueheren
--    eigenen Mod "Spreader Section Control"). Auf diesen Fahrzeugen schaltet
--    sich autoSectionControl selbst ab, damit nur EINE Steuerung arbeitet.
--

local modName = g_currentModName
local modDirectory = g_currentModDirectory

source(modDirectory .. "scripts/AutoSectionControlEvent.lua")
source(modDirectory .. "scripts/AutoSectionControlSave.lua")
source(modDirectory .. "scripts/AutoSectionControlMap.lua")
source(modDirectory .. "scripts/AutoSectionControlSync.lua")
source(modDirectory .. "scripts/AutoSectionControlHud.lua")
source(modDirectory .. "scripts/AutoSectionControlBoom.lua")

g_specializationManager:addSpecialization("autoSectionControl", "AutoSectionControl", modDirectory .. "scripts/AutoSectionControl.lua", nil)
g_specializationManager:addSpecialization("spreaderSectionControl", "SpreaderSectionControl", modDirectory .. "scripts/SpreaderSectionControl.lua", nil)

-- je nach Spielversion mit oder ohne Mod-Prefix registriert
local function getSpecName(shortName)
    local prefixed = modName .. "." .. shortName
    if g_specializationManager:getSpecializationByName(prefixed) ~= nil then
        return prefixed
    end
    return shortName
end

-- Hat der Typ schon eine Specialization mit diesem Namen (auch aus einem anderen Mod)?
local function hasSpecNamed(typeEntry, shortName)
    if typeEntry.specializationsByName == nil then
        return false
    end
    local suffix = "." .. string.lower(shortName)
    for name in pairs(typeEntry.specializationsByName) do
        local lower = string.lower(name)
        if lower == string.lower(shortName) or lower:sub(-#suffix) == suffix then
            return true
        end
    end
    return false
end

local warnedOldSpreaderMod = false

local function addToVehicleTypes(typeManager)
    if typeManager.typeName ~= "vehicle" then
        return
    end

    local ascName = getSpecName("autoSectionControl")
    local sscName = getSpecName("spreaderSectionControl")
    local ascCount, sscCount = 0, 0

    for typeName, typeEntry in pairs(typeManager:getTypes()) do
        local specs = typeEntry.specializations
        if specs ~= nil and SpecializationUtil.hasSpecialization(Sprayer, specs) then
            -- Feldspritzen-Steuerung
            if SpecializationUtil.hasSpecialization(WorkArea, specs)
                and (typeEntry.specializationsByName == nil or typeEntry.specializationsByName[ascName] == nil) then
                typeManager:addSpecialization(typeName, ascName)
                ascCount = ascCount + 1
            end

            -- Streuer-/Guellegestaenge-Steuerung. Ist der alte Einzel-Mod
            -- (extendedSpreaderSections) noch installiert, nicht doppelt anhaengen.
            if VariableWorkWidth ~= nil and SpecializationUtil.hasSpecialization(VariableWorkWidth, specs)
                and (typeEntry.specializationsByName == nil or typeEntry.specializationsByName[sscName] == nil) then
                if hasSpecNamed(typeEntry, "extendedSpreaderSections") then
                    if not warnedOldSpreaderMod then
                        warnedOldSpreaderMod = true
                        Logging.warning("[AutoSectionControl] Der alte Mod 'Spreader Section Control' ist noch installiert. SpreaderSectionControl ist jetzt in AutoSectionControl enthalten - bitte den alten Mod entfernen.")
                    end
                else
                    typeManager:addSpecialization(typeName, sscName)
                    sscCount = sscCount + 1
                end
            end
        end
    end

    print(string.format("[AutoSectionControl] an %d Fahrzeugtyp(en) angehaengt (%s), SpreaderSectionControl an %d (%s)", ascCount, ascName, sscCount, sscName))
end

if TypeManager.validateTypes ~= nil then
    TypeManager.validateTypes = Utils.prependedFunction(TypeManager.validateTypes, addToVehicleTypes)
else
    TypeManager.finalizeTypes = Utils.prependedFunction(TypeManager.finalizeTypes, addToVehicleTypes)
end
