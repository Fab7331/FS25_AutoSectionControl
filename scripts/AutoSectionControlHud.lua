--
-- AutoSectionControlHud
-- Kleines HUD im LS25-Stil, das die Teilbreiten der Spritze anzeigt.
--
--  * Erscheint, sobald man in einem Gespann mit Feldspritze sitzt.
--  * Gruen = Teilbreite spritzt, grau = abgeschaltet, gedimmt = Spritze aus.
--  * Strg + J: Verschiebe-Modus (Mauszeiger an), HUD mit linker Maustaste ziehen,
--    nochmal Strg + J beendet. Die Position wird in modSettings gespeichert.
--

AutoSectionControlHud = {}
local H = AutoSectionControlHud

H.MOD_DIRECTORY = g_currentModDirectory
H.SETTINGS_FILE = "FS25_AutoSectionControl.xml"

-- Groessen in Pixeln bei 1920x1080 und HUD-Groesse 100 % (wird mit der
-- HUD-Groesse des Spiels skaliert). Kompakt, gleiche Masse wie die Haspelautomatik.
H.WIDTH_PX        = 260
H.PADDING_PX      = 6
H.HEADER_PX       = 18   -- Kopfzeile
H.BAR_GAP_PX      = 4    -- Abstand Kopfzeile -> Balken
H.BAR_HEIGHT_PX   = 8    -- Teilbreiten-Balken
H.SEGMENT_GAP_PX  = 2
H.SEPARATOR_PX    = 9    -- Trennlinie inkl. Abstand oben/unten
H.BUTTON_PX       = 18
H.VALUE_WIDTH_PX  = 60
H.CAPTION_PX      = 10   -- kleine Beschriftung ueber den Werten
H.SET_BUTTON_W_PX = 36
H.AUTO_BUTTON_W_PX = 64
H.SOUND_BUTTON_W_PX = 36
H.TEXT_SIZE_PX    = 12
H.SMALL_SIZE_PX   = 9
H.HINT_SIZE_PX    = 12

-- Hoehe der Bloecke (ergibt die Gesamthoehe)
H.BLOCK_SECTIONS_PX = H.HEADER_PX + H.BAR_GAP_PX + H.BAR_HEIGHT_PX
H.BLOCK_RATE_PX     = H.BUTTON_PX
H.BLOCK_COLUMNS_PX  = H.CAPTION_PX + 3 + H.BUTTON_PX -- zwei Spalten: Beschriftung + Wert/Knopf

H.REFRESH_INTERVAL = 500 -- ms zwischen zwei Suchen nach der Spritze

H.posX = nil -- linke untere Ecke (Bildschirmkoordinaten 0..1)
H.posY = nil
H.editMode = false
H.dragging = false
H.vehicle = nil
H.searchTimer = 0
H.lastToggleTime = -1

---------------------------------------------------------------------------
-- Hilfsfunktionen
---------------------------------------------------------------------------

local function txt(key, fallback)
    if g_i18n ~= nil and g_i18n:hasText(key) then
        return g_i18n:getText(key)
    end
    return fallback
end

local function hudColor(name, fallback)
    if HUD ~= nil and HUD.COLOR ~= nil and HUD.COLOR[name] ~= nil then
        return HUD.COLOR[name]
    end
    return fallback
end

local COLOR_BACKGROUND = { 0, 0, 0, 0.7 }
local COLOR_ACTIVE     = { 0.42, 0.75, 0.13, 1 }
local COLOR_OFF        = { 0.22, 0.22, 0.22, 0.95 }
local COLOR_IDLE       = { 1, 1, 1, 0.38 } -- Teilbreite an, Spritze aber aus
local COLOR_TEXT_DIM   = { 1, 1, 1, 0.55 }
local COLOR_BUTTON     = { 1, 1, 1, 0.12 }
local COLOR_BUTTON_OFF = { 1, 1, 1, 0.05 }

-- HUD-Skalierung aus den Spieleinstellungen (Einstellungen > Anzeige > HUD-Groesse).
-- Mehrere Wege, weil der Wert je nach Spielversion anders abgelegt ist; gelesen
-- wird hoechstens einmal pro Sekunde, Aenderungen gelten also sofort.
H.uiScaleValue = nil
H.uiScaleTime = -100000

local function readUiScale()
    local gs = g_gameSettings
    if gs == nil then
        return nil
    end
    local keys = {}
    if GameSettings ~= nil and GameSettings.SETTING ~= nil and GameSettings.SETTING.UI_SCALE ~= nil then
        keys[#keys + 1] = GameSettings.SETTING.UI_SCALE
    end
    keys[#keys + 1] = "uiScale"
    for _, key in ipairs(keys) do
        local ok, value = pcall(gs.getValue, gs, key)
        value = ok and tonumber(value) or nil
        if value ~= nil and value > 0 then
            return value
        end
    end
    local direct = tonumber(gs.uiScale)
    if direct ~= nil and direct > 0 then
        return direct
    end
    return nil
end

local function uiScale()
    local now = g_time or 0
    if H.uiScaleValue == nil or now - H.uiScaleTime > 1000 then
        H.uiScaleTime = now
        H.uiScaleValue = readUiScale() or 1
    end
    return H.uiScaleValue
end

local function px(x, y)
    local s = uiScale()
    return getNormalizedScreenValues(x * s, y * s)
end

local function getCurrentVehicle()
    if g_localPlayer ~= nil and g_localPlayer.getCurrentVehicle ~= nil then
        return g_localPlayer:getCurrentVehicle()
    end
    if g_currentMission ~= nil then
        return g_currentMission.controlledVehicle
    end
    return nil
end

local function dist2D(ax, az, bx, bz)
    local dx, dz = bx - ax, bz - az
    return math.sqrt(dx * dx + dz * dz)
end

local function lineLength(line)
    if line == nil or line[4] == nil then
        return 1
    end
    return math.max(dist2D(line[1], line[2], line[3], line[4]), 0.1)
end

-- Flaeche (m2) als Text, in der Flaecheneinheit des Spiels (ha oder acres)
local function formatArea(areaM2)
    local ha = (areaM2 or 0) / 10000
    if g_i18n ~= nil and g_i18n.formatArea ~= nil then
        local ok, result = pcall(g_i18n.formatArea, g_i18n, ha, 2)
        if ok and type(result) == "string" and result ~= "" then
            return result
        end
    end
    return string.format("%.2f ha", ha)
end

local function createOverlay(sliceId)
    if g_overlayManager ~= nil and sliceId ~= nil then
        local ok, overlay = pcall(g_overlayManager.createOverlay, g_overlayManager, sliceId, 0, 0, 0, 0)
        if ok and overlay ~= nil then
            return overlay
        end
    end
    -- Ersatz: eigenes weisses Pixel
    return Overlay.new(H.MOD_DIRECTORY .. "overlay_pixel.dds", 0, 0, 0, 0)
end

---------------------------------------------------------------------------
-- Overlays
---------------------------------------------------------------------------
function H.createOverlays()
    if H.background ~= nil then
        return
    end
    H.background = createOverlay("gui.shortcutBox2")
    H.background:setColor(unpack(hudColor("BACKGROUND", COLOR_BACKGROUND)))
    H.plain = createOverlay(g_plainColorSliceId)

    -- abgerundete Balken/Knoepfe wie die Fortschrittsbalken des Spiels
    if ThreePartOverlay ~= nil then
        local ok, bar = pcall(function()
            local b = ThreePartOverlay.new()
            b:setLeftPart("gui.progressbar_left", 0, 0)
            b:setMiddlePart("gui.progressbar_middle", 0, 0)
            b:setRightPart("gui.progressbar_right", 0, 0)
            return b
        end)
        if ok then
            H.roundBar = bar
        end
    end
end

function H.deleteOverlays()
    if H.background ~= nil then
        H.background:delete()
        H.background = nil
    end
    if H.plain ~= nil then
        H.plain:delete()
        H.plain = nil
    end
    if H.roundBar ~= nil then
        if H.roundBar.delete ~= nil then
            H.roundBar:delete()
        end
        H.roundBar = nil
    end
end

local function renderRect(x, y, w, h, color)
    local o = H.plain
    o:setPosition(x, y)
    o:setDimension(w, h)
    o:setColor(color[1], color[2], color[3], color[4])
    o:render()
end

-- Rechteck mit abgerundeten Enden (Fallback: eckig)
local function renderRounded(x, y, w, h, color)
    local bar = H.roundBar
    if bar == nil then
        renderRect(x, y, w, h, color)
        return
    end
    local capW = px(3, 0)
    local cap = math.min(w * 0.5, capW)
    local ok = pcall(function()
        bar:setLeftPart(nil, cap, h)
        bar:setMiddlePart(nil, math.max(0, w - 2 * cap), h)
        bar:setRightPart(nil, cap, h)
        bar:setColor(color[1], color[2], color[3], color[4])
        bar:setPosition(x, y)
        bar:render()
    end)
    if not ok then
        H.roundBar = nil
        renderRect(x, y, w, h, color)
    end
end

---------------------------------------------------------------------------
-- Position
---------------------------------------------------------------------------
-- Hat die aktuelle Spritze eine Gestaenge-Zeile?
local function hasBoomRow()
    local v = H.vehicle
    return v ~= nil and v.spec_ascMod ~= nil and v.spec_ascMod.boom ~= nil
end

-- Duengerstreuer / Guelle-Gestaenge (SpreaderSectionControl statt Feldspritzen-Steuerung)?
local function isSpreader(v)
    return v ~= nil and v.spec_ssc ~= nil and v.spec_ssc.isReady
        and (v.spec_ascMod == nil or v.spec_ascMod.mode == nil or v.spec_ascMod.mode == "none")
end

-- Geraet mit eigener Gestaengefuehrung (z. B. HORSCH Leeb Xeric BoomControl)?
-- Schnittstelle des Fahrzeug-Mods: vehicle:xbcGetInfo() / vehicle:xbcSetState(enabled, height)
local function getBoomControlInfo(v)
    if v == nil or v.xbcGetInfo == nil or v.xbcSetState == nil then
        return nil
    end
    local ok, info = pcall(v.xbcGetInfo, v)
    if ok and type(info) == "table" and info.isValid then
        return info
    end
    return nil
end

function H.getSize()
    local height = 2 * H.PADDING_PX + H.BLOCK_SECTIONS_PX + H.SEPARATOR_PX + H.BLOCK_COLUMNS_PX
    if getBoomControlInfo(H.vehicle) ~= nil then
        height = height + H.SEPARATOR_PX + H.BLOCK_COLUMNS_PX
    end
    if not isSpreader(H.vehicle) then
        height = height + H.SEPARATOR_PX + H.BLOCK_RATE_PX
    end
    if hasBoomRow() then
        height = height + H.SEPARATOR_PX + H.BLOCK_COLUMNS_PX
    end
    return px(H.WIDTH_PX, height)
end

-- Sicherer Bereich wie bei den Original-HUDs (Tastenhilfe, Tacho, Uhr ...):
-- das Spiel legt ihn ueber g_hudAnchorLeft/Right/Top/Bottom fest.
H.FALLBACK_MARGIN_PX = 40

function H.getSafeArea()
    local mx, my = px(H.FALLBACK_MARGIN_PX, H.FALLBACK_MARGIN_PX)
    local left   = g_hudAnchorLeft   or mx
    local right  = g_hudAnchorRight  or (1 - mx)
    local bottom = g_hudAnchorBottom or my
    local top    = g_hudAnchorTop    or (1 - my)
    return left, right, bottom, top
end

function H.clampPosition()
    local w, h = H.getSize()
    local left, right, bottom, top = H.getSafeArea()
    H.posX = math.max(left, math.min(right - w, H.posX))
    H.posY = math.max(bottom, math.min(top - h, H.posY))
end

local function getSettingsPath()
    if getUserProfileAppPath == nil then
        return nil
    end
    return getUserProfileAppPath() .. "modSettings/" .. H.SETTINGS_FILE
end

function H.loadSettings()
    local w, _ = H.getSize()
    H.posX = 0.5 - w * 0.5
    H.posY = 0.12
    H.closed = false

    local path = getSettingsPath()
    if path ~= nil and fileExists(path) then
        local xmlFile = XMLFile.load("ascHudSettings", path)
        if xmlFile ~= nil then
            H.posX = xmlFile:getFloat("autoSectionControl.hud#posX", H.posX)
            H.posY = xmlFile:getFloat("autoSectionControl.hud#posY", H.posY)
            H.soundEnabled = xmlFile:getBool("autoSectionControl.hud#sound", true)
            H.closed = xmlFile:getBool("autoSectionControl.hud#closed", false)
            xmlFile:delete()
        end
    end
    H.clampPosition()
end

function H.saveSettings()
    local path = getSettingsPath()
    if path == nil or H.posX == nil then
        return
    end
    createFolder(getUserProfileAppPath() .. "modSettings/")
    local xmlFile = XMLFile.create("ascHudSettings", path, "autoSectionControl")
    if xmlFile ~= nil then
        xmlFile:setFloat("autoSectionControl.hud#posX", H.posX)
        xmlFile:setFloat("autoSectionControl.hud#posY", H.posY)
        xmlFile:setBool("autoSectionControl.hud#sound", H.soundEnabled ~= false)
        xmlFile:setBool("autoSectionControl.hud#closed", H.closed == true)
        xmlFile:save()
        xmlFile:delete()
    end
end

---------------------------------------------------------------------------
-- Daten
---------------------------------------------------------------------------

-- Erste Spritze mit unserer Teilbreitenschaltung im aktuellen Gespann
function H.findSprayer()
    local vehicle = getCurrentVehicle()
    if vehicle == nil then
        return nil
    end
    local root = vehicle.rootVehicle or vehicle
    local vehicles = { root }
    if root.getChildVehicles ~= nil then
        vehicles = root:getChildVehicles()
    end
    for _, v in pairs(vehicles) do
        local spec = v.spec_ascMod
        if spec ~= nil and spec.mode ~= nil and spec.mode ~= "none" then
            return v
        end
    end
    -- sonst Duengerstreuer / Guelle-Gestaenge
    for _, v in pairs(vehicles) do
        if isSpreader(v) then
            return v
        end
    end
    return nil
end

-- Teilbreiten von links aussen nach rechts aussen: { {width, on}, ... }
function H.getSegments(vehicle)
    local ASC = AutoSectionControl
    local spec = vehicle.spec_ascMod
    local segments = {}

    if isSpreader(vehicle) then
        return SpreaderSectionControl.getSegments(vehicle)
    end

    if spec.mode == "section" and spec.sides ~= nil then
        local geo = nil
        local ok, result = pcall(ASC.getSectionGeometry, vehicle)
        if ok then
            geo = result
        end
        local function width(sideIndex, i)
            if geo == nil or geo.sides == nil or geo.sides[sideIndex] == nil then
                return 1
            end
            return lineLength(geo.sides[sideIndex][i])
        end

        local left = spec.sides[1] ~= nil and spec.sides[1].sections or {}
        for i = #left, 1, -1 do
            segments[#segments + 1] = { width = width(1, i), on = ASC.isSectionOn(spec, left[i]) }
        end
        segments[#segments + 1] = { width = geo ~= nil and lineLength(geo.center) or 1, on = spec.centerOn ~= false, isCenter = true }
        local right = spec.sides[2] ~= nil and spec.sides[2].sections or {}
        for i = 1, #right do
            segments[#segments + 1] = { width = width(2, i), on = ASC.isSectionOn(spec, right[i]) }
        end
    elseif spec.groups ~= nil then
        for _, group in ipairs(spec.groups) do
            segments[#segments + 1] = { width = 1, on = group.isActive ~= false }
        end
    end
    return segments
end

---------------------------------------------------------------------------
-- Verschiebe-Modus
---------------------------------------------------------------------------
function H.setEditMode(on)
    if H.editMode == on then
        return
    end
    H.editMode = on
    H.dragging = false
    if on then
        H.closed = false -- Maus-Modus blendet ein geschlossenes HUD wieder ein
    end
    if g_inputBinding ~= nil then
        if on then
            -- vorherigen Zustand merken (z. B. Mauszeiger eines anderen Mods)
            H.prevCursorState = g_inputBinding.getShowMouseCursor ~= nil and g_inputBinding:getShowMouseCursor() or false
            g_inputBinding:setShowMouseCursor(true)
        else
            g_inputBinding:setShowMouseCursor(H.prevCursorState == true)
            H.prevCursorState = nil
        end
    end
    if not on then
        H.saveSettings()
    end
end

-- Wird von der Tastenbelegung aufgerufen. Haben mehrere Fahrzeuge im Gespann die
-- Taste registriert, darf nur der erste Aufruf pro Frame zaehlen.
function H.toggleEditMode()
    if g_time ~= nil and H.lastToggleTime == g_time then
        return
    end
    H.lastToggleTime = g_time or -1
    H.setEditMode(not H.editMode)
end

local function isInside(x, y)
    local w, h = H.getSize()
    return x >= H.posX and x <= H.posX + w and y >= H.posY and y <= H.posY + h
end

local function isInRect(rect, x, y)
    return rect ~= nil and x ~= nil and x >= rect[1] and x <= rect[1] + rect[3] and y >= rect[2] and y <= rect[2] + rect[4]
end

-- Ist der Mauszeiger gerade sichtbar (Verschiebe-Modus oder z. B. ein anderer Mod)?
local function isCursorShown()
    if H.editMode then
        return true
    end
    return g_inputBinding ~= nil and g_inputBinding.getShowMouseCursor ~= nil and g_inputBinding:getShowMouseCursor() == true
end

function H.changeRate(direction)
    local vehicle = H.vehicle
    local ASC = AutoSectionControl
    if vehicle == nil or vehicle.ascSetRate == nil or not ASC.canControlRate(vehicle) then
        return
    end
    local rate = vehicle.spec_ascMod.rate or 1
    vehicle:ascSetRate(rate + direction * ASC.RATE_STEP)
end

---------------------------------------------------------------------------
-- Zeichnen
---------------------------------------------------------------------------
local function isGameUiVisible()
    if g_gui ~= nil and g_gui.getIsGuiVisible ~= nil and g_gui:getIsGuiVisible() then
        return false
    end
    local mission = g_currentMission
    if mission ~= nil and mission.hud ~= nil and mission.hud.getIsVisible ~= nil and not mission.hud:getIsVisible() then
        return false
    end
    return true
end

function H.draw()
    local vehicle = H.vehicle
    if vehicle == nil or vehicle.isDeleted or vehicle.spec_ascMod == nil then
        return
    end
    if not isGameUiVisible() then
        return
    end
    if H.posX == nil then
        H.loadSettings()
    end
    -- ausgeblendet (x in der Kopfzeile); Strg + J blendet wieder ein
    if H.closed then
        H.buttons = nil
        return
    end
    -- jedes Mal pruefen: UI-Skalierung oder Aufloesung koennen sich aendern
    H.clampPosition()
    H.createOverlays()

    local ASC = AutoSectionControl
    local spec = vehicle.spec_ascMod
    local segments = H.getSegments(vehicle)
    if #segments == 0 then
        return
    end

    -- Masse (alles skaliert mit der HUD-Groesse des Spiels)
    local w, h = H.getSize()
    local x, y = H.posX, H.posY
    local padX, padY = px(H.PADDING_PX, H.PADDING_PX)
    local _, headerH = px(0, H.HEADER_PX)
    local _, barGap = px(0, H.BAR_GAP_PX)
    local _, barH = px(0, H.BAR_HEIGHT_PX)
    local segGap = px(H.SEGMENT_GAP_PX, 0)
    local _, sepH = px(0, H.SEPARATOR_PX)
    local btnW, btnH = px(H.BUTTON_PX, H.BUTTON_PX)
    local valueW = px(H.VALUE_WIDTH_PX, 0)
    local _, captionH = px(0, H.CAPTION_PX)
    local setW = px(H.SET_BUTTON_W_PX, 0)
    local _, textSize = px(0, H.TEXT_SIZE_PX)
    local _, smallSize = px(0, H.SMALL_SIZE_PX)
    local _, hintSize = px(0, H.HINT_SIZE_PX)
    local _, onePxY = px(0, 1)
    local _, gap3 = px(0, 3)
    local gap4 = px(4, 0)
    local colGap = px(12, 0)
    local onePxX = px(1, 0)

    local active = hudColor("ACTIVE", COLOR_ACTIVE)
    local trackColor = { 1, 1, 1, 0.10 }   -- Teilbreite abgeschaltet
    local turnedOn = vehicle.getIsTurnedOn == nil or vehicle:getIsTurnedOn()
    local cursor = isCursorShown()
    local left, right = x + padX, x + w - padX
    H.buttons = {}

    -- Hintergrund
    H.background:setPosition(x, y)
    H.background:setDimension(w, h)
    H.background:render()

    -- Rahmen im Verschiebe-Modus
    if H.editMode then
        local lineW, lineH = px(2, 2)
        renderRect(x, y, w, lineH, active)
        renderRect(x, y + h - lineH, w, lineH, active)
        renderRect(x, y, lineW, h, active)
        renderRect(x + w - lineW, y, lineW, h, active)
    end

    -- Text-Helfer (vertikal mittig); maxW: Text wird verkleinert, wenn er nicht passt
    local function text(posX, midY, size, str, align, bold, color, maxW)
        setTextVerticalAlignment(RenderText.VERTICAL_ALIGN_MIDDLE)
        setTextAlignment(align or RenderText.ALIGN_LEFT)
        setTextBold(bold == true)
        if maxW ~= nil and maxW > 0 then
            local tw = getTextWidth(size, str)
            if tw > maxW then
                size = size * maxW / tw
            end
        end
        color = color or { 1, 1, 1, 1 }
        setTextColor(color[1], color[2], color[3], color[4] or 1)
        renderText(posX, midY, size, str)
    end

    -- Knopf mit abgerundeten Enden; highlight = Beschriftung in Akzentfarbe
    local function button(rect, label, enabled, size, highlight)
        local bg = COLOR_BUTTON_OFF
        local fg = { 1, 1, 1, 0.3 }
        if enabled then
            bg = COLOR_BUTTON
            fg = highlight and active or { 1, 1, 1, 1 }
            if cursor and isInRect(rect, H.mouseX, H.mouseY) then
                bg = active
                fg = { 1, 1, 1, 1 }
            end
        end
        renderRounded(rect[1], rect[2], rect[3], rect[4], bg)
        text(rect[1] + rect[3] * 0.5, rect[2] + rect[4] * 0.5, size, label, RenderText.ALIGN_CENTER, true, fg)
    end

    local function separator(topY)
        renderRect(left, topY - sepH * 0.5, right - left, onePxY, { 1, 1, 1, 0.15 })
    end

    -- zwei Spalten mit kleiner Beschriftung oben; fill(i, colX, colW, btnY) zeichnet den Inhalt
    local colW = (right - left - colGap) * 0.5
    local function columns(cy, caption1, caption2, fill)
        local captionMid = cy - captionH * 0.5
        local btnY = cy - captionH - gap3 - btnH
        for i, caption in ipairs({ caption1, caption2 }) do
            local colX = left + (i - 1) * (colW + colGap)
            text(colX, captionMid, smallSize, utf8ToUpper(caption), RenderText.ALIGN_LEFT, false, COLOR_TEXT_DIM, colW)
            fill(i, colX, btnY)
        end
        renderRect(left + colW + colGap * 0.5, btnY, onePxX, captionH + gap3 + btnH, { 1, 1, 1, 0.12 })
        return btnY
    end

    -- Von oben nach unten aufbauen
    local cy = y + h - padY

    -------------------------------------------------------------------
    -- 1) Kopfzeile: TEILBREITEN n/m | TON | AUTO AN/AUS | x
    -------------------------------------------------------------------
    local numOn = 0
    for _, seg in ipairs(segments) do
        if seg.on then
            numOn = numOn + 1
        end
    end
    local spreader = isSpreader(vehicle)
    local autoOn = spec.enabled
    if spreader then
        autoOn = vehicle.spec_ssc.enabled
    end

    local headerMid = cy - headerH * 0.5
    local closeW = px(H.HEADER_PX, 0)
    local closeRect = { right - closeW, cy - headerH, closeW, headerH }
    local autoRect = { closeRect[1] - gap4 - px(H.AUTO_BUTTON_W_PX, 0), closeRect[2], px(H.AUTO_BUTTON_W_PX, 0), headerH }
    local soundRect = { autoRect[1] - gap4 - px(H.SOUND_BUTTON_W_PX, 0), closeRect[2], px(H.SOUND_BUTTON_W_PX, 0), headerH }
    H.buttons.close, H.buttons.auto, H.buttons.sound = closeRect, autoRect, soundRect

    local title = string.format("%s  %d/%d", utf8ToUpper(txt("asc_hudTitle", "Teilbreiten")), numOn, #segments)
    text(left, headerMid, textSize, title, RenderText.ALIGN_LEFT, true, nil, soundRect[1] - left - gap4)
    button(soundRect, utf8ToUpper(txt("asc_hudSound", "Ton")), true, textSize * 0.85, H.soundEnabled)
    local stateText = utf8ToUpper(string.format("%s %s", txt("asc_hudAuto", "AUTO"),
        autoOn and txt("asc_stateOn", "AN") or txt("asc_stateOff", "AUS")))
    button(autoRect, stateText, true, textSize * 0.85, autoOn)
    button(closeRect, "x", true, textSize, false)
    cy = cy - headerH - barGap

    local barY = cy - barH
    local totalWidth = 0
    for _, seg in ipairs(segments) do
        totalWidth = totalWidth + seg.width
    end
    local usable = (right - left) - segGap * (#segments - 1)
    local segX = left
    for _, seg in ipairs(segments) do
        local segW = usable * seg.width / totalWidth
        local color
        if not seg.on then
            color = trackColor
        elseif turnedOn then
            color = active
        else
            color = COLOR_IDLE
        end
        renderRounded(segX, barY, segW, barH, color)
        -- Mitte: kleiner Strich unter dem Segment
        if seg.isCenter then
            renderRect(segX + segW * 0.3, barY - onePxY * 3, segW * 0.4, onePxY * 2, { 1, 1, 1, 0.6 })
        end
        segX = segX + segW + segGap
    end
    cy = barY

    -------------------------------------------------------------------
    -- 2) Ausbringmenge (nicht beim Streuer: dort folgt die Menge dem Tempo)
    -------------------------------------------------------------------
    if not spreader then
        separator(cy - sepH * 0.5)
        cy = cy - sepH
        local btnY = cy - btnH
        local rowMid = btnY + btnH * 0.5
        local plusX = right - btnW
        local minusX = plusX - valueW - btnW
        text(left, rowMid, smallSize, utf8ToUpper(txt("asc_hudRate", "Ausbringmenge")), RenderText.ALIGN_LEFT, false, COLOR_TEXT_DIM, minusX - left - gap4)
        if ASC.canControlRate(vehicle) then
            local rate = spec.rate or 1
            H.buttons.minus = { minusX, btnY, btnW, btnH }
            H.buttons.plus = { plusX, btnY, btnW, btnH }
            button(H.buttons.minus, "-", rate > ASC.RATE_MIN + 0.001, textSize * 1.2)
            button(H.buttons.plus, "+", rate < ASC.RATE_MAX - 0.001, textSize * 1.2)

            local valueText
            local base = ASC.getBaseLitersPerHa(vehicle)
            if base ~= nil and base > 0 then
                valueText = string.format("%d l/ha", math.floor(base * rate + 0.5))
            else
                valueText = string.format("%d %%", math.floor(rate * 100 + 0.5))
            end
            text(minusX + btnW + valueW * 0.5, rowMid, textSize, valueText, RenderText.ALIGN_CENTER, true, nil, valueW - gap4)
        else
            -- Duenger/Kalk mit Precision Farming: PF regelt die Menge selbst
            text(right, rowMid, textSize, txt("asc_hudRatePF", "Precision Farming"), RenderText.ALIGN_RIGHT, false, COLOR_TEXT_DIM)
        end
        cy = btnY
    end

    -------------------------------------------------------------------
    -- 3) BoomControl des Geraets: SOLLHOEHE [-][+] | IST  [AN/AUS]
    -------------------------------------------------------------------
    local bc = getBoomControlInfo(vehicle)
    if bc ~= nil then
        separator(cy - sepH * 0.5)
        cy = cy - sepH
        cy = columns(cy, txt("asc_hudBoomControlTarget", "BoomControl Soll"), txt("asc_hudBoomControlActual", "Ist (Sensoren)"), function(i, colX, btnY)
            local mid = btnY + btnH * 0.5
            if i == 1 then
                local target = bc.targetHeight or 0
                local plusX = colX + colW - btnW
                local minusX = plusX - btnW - gap4
                H.buttons.bcMinus = { minusX, btnY, btnW, btnH }
                H.buttons.bcPlus = { plusX, btnY, btnW, btnH }
                text(colX, mid, textSize, string.format("%.1f m", target), RenderText.ALIGN_LEFT, true, bc.enabled and active or COLOR_TEXT_DIM, minusX - colX - gap4)
                button(H.buttons.bcMinus, "-", target > (bc.minHeight or 0) + 0.001, textSize * 1.2)
                button(H.buttons.bcPlus, "+", target < (bc.maxHeight or 99) - 0.001, textSize * 1.2)
            else
                local toggleRect = { colX + colW - setW, btnY, setW, btnH }
                H.buttons.bcToggle = toggleRect
                local actual = bc.measuredHeight ~= nil and string.format("%.2f m", bc.measuredHeight) or "-"
                text(colX, mid, textSize, actual, RenderText.ALIGN_LEFT, true, bc.measuredHeight ~= nil and { 1, 1, 1, 1 } or COLOR_TEXT_DIM, colW - setW - gap4)
                button(toggleRect, utf8ToUpper(bc.enabled and txt("asc_stateOn", "AN") or txt("asc_stateOff", "AUS")), true, textSize * 0.85, bc.enabled)
            end
        end)
    end

    -------------------------------------------------------------------
    -- 4) Gestaengefuehrung: ARBEITSHOEHE (MIN) [SET] | VORGEWENDE (MAX) [SET]
    -------------------------------------------------------------------
    local boom = spec.boom
    if boom ~= nil then
        separator(cy - sepH * 0.5)
        cy = cy - sepH
        local cols = {
            { key = "boomMin", value = boom.minLabel, isSet = boom.minSet, label = txt("asc_hudSetMin", "SET") },
            { key = "boomMax", value = boom.maxLabel, isSet = boom.maxSet, label = txt("asc_hudSetMax", "SET") }
        }
        cy = columns(cy, txt("asc_hudBoomMin", "Arbeitshoehe (Min)"), txt("asc_hudBoomMax", "Vorgewende (Max)"), function(i, colX, btnY)
            local col = cols[i]
            text(colX, btnY + btnH * 0.5, textSize, col.value or "-", RenderText.ALIGN_LEFT, true, col.isSet and active or COLOR_TEXT_DIM, colW - setW - gap4)
            local rect = { colX + colW - setW, btnY, setW, btnH }
            H.buttons[col.key] = rect
            button(rect, col.label, true, textSize * 0.85, false)
        end)
    end

    -------------------------------------------------------------------
    -- 5) Hektarzaehler: HEKTAR HEUTE [RESET] | HEKTAR GESAMT (nicht ruecksetzbar)
    -------------------------------------------------------------------
    separator(cy - sepH * 0.5)
    cy = cy - sepH
    cy = columns(cy, txt("asc_hudAreaDay", "Hektar heute"), txt("asc_hudAreaTotal", "Hektar gesamt"), function(i, colX, btnY)
        local value = i == 1 and spec.areaDay or spec.areaTotal
        local textW = colW
        if i == 1 then
            local rect = { colX + colW - setW, btnY, setW, btnH }
            H.buttons.areaDay = rect
            button(rect, txt("asc_hudAreaReset", "RESET"), (value or 0) > 0, textSize * 0.75, false)
            textW = colW - setW - gap4
        end
        text(colX, btnY + btnH * 0.5, textSize, formatArea(value), RenderText.ALIGN_LEFT, true, nil, textW)
    end)

    -- Hinweis im Verschiebe-Modus
    if H.editMode then
        local _, _, _, safeTop = H.getSafeArea()
        local hintY = y + h + hintSize
        if hintY + hintSize > safeTop then
            hintY = y - hintSize
        end
        text(x + w * 0.5, hintY, hintSize, txt("asc_hudMoveHint", "Ziehen zum Verschieben, Knoepfe anklicken - Strg + J beendet"), RenderText.ALIGN_CENTER, false)
    end

    -- Textzustand zuruecksetzen
    setTextVerticalAlignment(RenderText.VERTICAL_ALIGN_BASELINE)
    setTextAlignment(RenderText.ALIGN_LEFT)
    setTextColor(1, 1, 1, 1)
    setTextBold(false)
end

---------------------------------------------------------------------------
-- Signalton beim automatischen Ab-/Einschalten
---------------------------------------------------------------------------
H.soundEnabled = true

function H.loadSounds()
    if H.soundsLoaded or g_soundManager == nil then
        return
    end
    H.soundsLoaded = true
    local path = H.MOD_DIRECTORY .. "sounds/ascSounds.xml"
    if not fileExists(path) then
        return
    end
    local xml = loadXMLFile("ascSounds", path)
    if xml == nil or xml == 0 then
        return
    end
    local group = AudioGroup ~= nil and AudioGroup.GUI or nil
    local ok, err = pcall(function()
        H.sampleOn = g_soundManager:loadSample2DFromXML(xml, "ascSounds.sounds", "sectionsOn", H.MOD_DIRECTORY, 1, group)
        H.sampleOff = g_soundManager:loadSample2DFromXML(xml, "ascSounds.sounds", "sectionsOff", H.MOD_DIRECTORY, 1, group)
    end)
    delete(xml)
    if not ok then
        Logging.warning("[AutoSectionControl] Signaltoene konnten nicht geladen werden: %s", tostring(err))
    end
end

function H.deleteSounds()
    if g_soundManager ~= nil then
        if H.sampleOn ~= nil then
            g_soundManager:deleteSample(H.sampleOn)
        end
        if H.sampleOff ~= nil then
            g_soundManager:deleteSample(H.sampleOff)
        end
    end
    H.sampleOn, H.sampleOff, H.soundsLoaded = nil, nil, false
end

function H.playBeep(on)
    if not H.soundEnabled then
        return
    end
    H.loadSounds()
    local sample = on and H.sampleOn or H.sampleOff
    if sample ~= nil then
        g_soundManager:playSample(sample)
    end
end

function H.toggleSound()
    H.soundEnabled = not H.soundEnabled
    H.saveSettings()
    if H.soundEnabled then
        H.playBeep(true) -- kurze Hoerprobe
    end
end

-- Spritzt die Spritze gerade (mindestens eine Teilbreite an)? nil = nicht bewertbar
local function getSprayState(vehicle)
    if isSpreader(vehicle) then
        if not vehicle.spec_ssc.enabled or (vehicle.getIsTurnedOn ~= nil and not vehicle:getIsTurnedOn()) then
            return nil
        end
        local vww = vehicle.spec_variableWorkWidth
        return vww == nil or (vww.leftSide or 0) > 0 or (vww.rightSide or 0) > 0
    end
    local spec = vehicle.spec_ascMod
    if spec == nil or not spec.enabled then
        return nil
    end
    if vehicle.getIsTurnedOn ~= nil and not vehicle:getIsTurnedOn() then
        return nil -- von Hand ausgeschaltet: kein Signal
    end
    if spec.mode == "section" then
        return not spec.allOff
    end
    for _, group in ipairs(spec.groups or {}) do
        if group.isActive then
            return true
        end
    end
    return #(spec.groups or {}) == 0
end

-- Wechsel "spritzt" <-> "alles aus" durch die Automatik erkennen
function H.updateBeep()
    local vehicle = H.vehicle
    if vehicle ~= H.beepVehicle then
        H.beepVehicle = vehicle
        H.lastSprayState = nil
    end
    if vehicle == nil then
        return
    end
    local state = getSprayState(vehicle)
    if state ~= nil and H.lastSprayState ~= nil and state ~= H.lastSprayState then
        -- nicht oefter als einmal pro Sekunde piepen (kurze Luecken)
        if H.lastBeepTime == nil or g_time - H.lastBeepTime > 1000 then
            H.playBeep(state)
            H.lastBeepTime = g_time
        end
    end
    H.lastSprayState = state
end

---------------------------------------------------------------------------
-- Einhaengen
---------------------------------------------------------------------------
local listener = {}

function listener:loadMap(name)
    H.vehicle = nil
    H.editMode = false
    H.dragging = false
    H.posX = nil
end

function listener:deleteMap()
    if H.editMode then
        H.setEditMode(false)
    end
    H.deleteOverlays()
    H.deleteSounds()
    H.vehicle = nil
end

function listener:update(dt)
    H.searchTimer = H.searchTimer - dt
    if H.searchTimer <= 0 then
        H.searchTimer = H.REFRESH_INTERVAL
        H.vehicle = H.findSprayer()
    end
    if H.vehicle ~= nil and (H.vehicle.isDeleted or getCurrentVehicle() == nil) then
        H.vehicle = nil
    end
    if H.posX == nil and H.vehicle ~= nil then
        H.loadSettings() -- u. a. Ton an/aus
    end
    H.updateBeep()
    -- Ausgestiegen oder Spritze abgehaengt: Verschiebe-Modus beenden
    -- (nicht, solange ein Menue offen ist - das verwaltet den Mauszeiger selbst)
    if H.editMode and H.vehicle == nil and not (g_gui ~= nil and g_gui:getIsGuiVisible()) then
        H.setEditMode(false)
    end
end

function listener:draw()
    local ok, err = pcall(H.draw)
    if not ok and not H.errorLogged then
        H.errorLogged = true
        Logging.error("[AutoSectionControl] HUD-Fehler: %s", tostring(err))
    end
end

function listener:mouseEvent(posX, posY, isDown, isUp, button)
    H.mouseX, H.mouseY = posX, posY
    if H.vehicle == nil or H.posX == nil or not isCursorShown() then
        return
    end
    if g_gui ~= nil and g_gui:getIsGuiVisible() then
        return
    end

    -- + / - fuer die Ausbringmenge (immer, wenn der Mauszeiger sichtbar ist)
    if isDown and button == Input.MOUSE_BUTTON_LEFT and H.buttons ~= nil then
        if isInRect(H.buttons.minus, posX, posY) then
            H.changeRate(-1)
            return
        elseif isInRect(H.buttons.plus, posX, posY) then
            H.changeRate(1)
            return
        elseif isInRect(H.buttons.boomMin, posX, posY) then
            H.vehicle:ascBoomSet(1)
            return
        elseif isInRect(H.buttons.boomMax, posX, posY) then
            H.vehicle:ascBoomSet(2)
            return
        elseif isInRect(H.buttons.bcToggle, posX, posY) or isInRect(H.buttons.bcMinus, posX, posY) or isInRect(H.buttons.bcPlus, posX, posY) then
            local info = getBoomControlInfo(H.vehicle)
            if info ~= nil then
                local enabled, height = info.enabled, info.targetHeight or 0
                if isInRect(H.buttons.bcToggle, posX, posY) then
                    enabled = not enabled
                elseif isInRect(H.buttons.bcMinus, posX, posY) then
                    height = height - (info.step or 0.1)
                else
                    height = height + (info.step or 0.1)
                end
                H.vehicle:xbcSetState(enabled, height)
            end
            return
        elseif isInRect(H.buttons.sound, posX, posY) then
            H.toggleSound()
            return
        elseif isInRect(H.buttons.auto, posX, posY) then
            local v = H.vehicle
            if isSpreader(v) then
                v:sscSetEnabled(not v.spec_ssc.enabled)
            else
                v:ascSetEnabled(not v.spec_ascMod.enabled)
            end
            return
        elseif isInRect(H.buttons.close, posX, posY) then
            H.closed = true
            H.buttons = nil
            if H.editMode then
                H.setEditMode(false) -- speichert auch "closed"
            else
                H.saveSettings()
            end
            return
        elseif isInRect(H.buttons.areaDay, posX, posY) then
            H.vehicle:ascResetHectares(1)
            return
        end
    end

    -- Verschieben nur im Verschiebe-Modus
    if not H.editMode then
        return
    end

    if isDown and button == Input.MOUSE_BUTTON_LEFT and isInside(posX, posY) then
        H.dragging = true
        H.dragOffsetX = posX - H.posX
        H.dragOffsetY = posY - H.posY
    elseif isUp and button == Input.MOUSE_BUTTON_LEFT and H.dragging then
        H.dragging = false
        H.saveSettings()
    end

    if H.dragging then
        H.posX = posX - H.dragOffsetX
        H.posY = posY - H.dragOffsetY
        H.clampPosition()
    end
end

addModEventListener(listener)
