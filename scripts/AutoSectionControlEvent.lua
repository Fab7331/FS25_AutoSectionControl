--
-- AutoSectionControlEvent
-- Synchronisiert An/Aus und Reset im Multiplayer.
--

AutoSectionControlEvent = {}
AutoSectionControlEvent.TYPE_ENABLE = 1
AutoSectionControlEvent.TYPE_RESET  = 2
AutoSectionControlEvent.TYPE_SECTIONS = 3 -- Teilbreiten-Bitmaske, nur Server -> Clients
AutoSectionControlEvent.TYPE_RATE  = 4 -- Ausbringmenge in Prozent
AutoSectionControlEvent.TYPE_BOOM_SET = 5 -- Gestaenge: 1 = Set min, 2 = Set max
AutoSectionControlEvent.TYPE_HA_RESET = 6 -- Hektarzaehler: 1 = Tageszaehler zuruecksetzen
AutoSectionControlEvent.SEND_NUM_BITS = 3

local function hasIntValue(eventType)
    return eventType == AutoSectionControlEvent.TYPE_SECTIONS or eventType == AutoSectionControlEvent.TYPE_RATE
        or eventType == AutoSectionControlEvent.TYPE_BOOM_SET or eventType == AutoSectionControlEvent.TYPE_HA_RESET
end

local AutoSectionControlEvent_mt = Class(AutoSectionControlEvent, Event)
InitEventClass(AutoSectionControlEvent, "AutoSectionControlEvent")

function AutoSectionControlEvent.emptyNew()
    return Event.new(AutoSectionControlEvent_mt)
end

function AutoSectionControlEvent.new(vehicle, eventType, value)
    local self = AutoSectionControlEvent.emptyNew()
    self.vehicle = vehicle
    self.eventType = eventType
    self.value = value
    return self
end

function AutoSectionControlEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.readNodeObject(streamId)
    self.eventType = streamReadUIntN(streamId, AutoSectionControlEvent.SEND_NUM_BITS)
    if hasIntValue(self.eventType) then
        self.value = streamReadInt32(streamId)
    else
        self.value = streamReadBool(streamId)
    end
    self:run(connection)
end

function AutoSectionControlEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.vehicle)
    streamWriteUIntN(streamId, self.eventType, AutoSectionControlEvent.SEND_NUM_BITS)
    if hasIntValue(self.eventType) then
        streamWriteInt32(streamId, self.value or 0)
    else
        streamWriteBool(streamId, self.value == true)
    end
end

function AutoSectionControlEvent:run(connection)
    if not connection:getIsServer() then
        g_server:broadcastEvent(self, false, connection, self.vehicle)
    end

    if self.vehicle ~= nil and self.vehicle:getIsSynchronized() then
        if self.eventType == AutoSectionControlEvent.TYPE_ENABLE then
            self.vehicle:ascSetEnabled(self.value, true)
        elseif self.eventType == AutoSectionControlEvent.TYPE_RESET then
            self.vehicle:ascResetCoverage(true)
        elseif self.eventType == AutoSectionControlEvent.TYPE_SECTIONS and connection:getIsServer() then
            AutoSectionControl.applyStateMaskFromServer(self.vehicle, self.value)
        elseif self.eventType == AutoSectionControlEvent.TYPE_RATE then
            self.vehicle:ascSetRate((self.value or 100) / 100, true)
        elseif self.eventType == AutoSectionControlEvent.TYPE_BOOM_SET then
            self.vehicle:ascBoomSet(self.value, true)
        elseif self.eventType == AutoSectionControlEvent.TYPE_HA_RESET then
            self.vehicle:ascResetHectares(self.value, true)
        end
    end
end

function AutoSectionControlEvent.sendEvent(vehicle, eventType, value, noEventSend)
    if noEventSend == nil or noEventSend == false then
        local event = AutoSectionControlEvent.new(vehicle, eventType, value)
        if g_server ~= nil then
            g_server:broadcastEvent(event, nil, nil, vehicle)
        else
            g_client:getServerConnection():sendEvent(event)
        end
    end
end
