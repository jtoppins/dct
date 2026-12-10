-- SPDX-License-Identifier: LGPL-3.0

--- MissionStore - manages Mission lifecycle and dispatches goal
-- completion events.
-- @classmod dct.systems.MissionStore

local class = require("dcsext.class")
local EventHandler = require("dcsext.interfaces.EventHandler")
local dctevent = require("dct.event")

local MissionStore = class("MissionStore", EventHandler)

function MissionStore:__init()
	EventHandler.__init(self)
	self._missions = {}
end

function MissionStore:add(mission)
	if mission == nil or mission._retired then
		return
	end
	local id = mission:getID()
	self._missions[id] = mission
	mission:addObserver(function(_, event)
		if type(event) == "table" and
		   event.id == dctevent.ID.DCT_EVENT_MISSION_DONE then
			self:remove(mission)
		end
	end, self, "MissionStore")
end

function MissionStore:remove(missionOrId)
	local id
	if type(missionOrId) == "table" then
		id = missionOrId:getID()
	else
		id = missionOrId
	end
	local msn = self._missions[id]
	if msn ~= nil then
		-- detach the missionDone observer: its closure captures
		-- the mission, so leaving it attached pins a removed
		-- mission for the store's lifetime
		msn:removeObserver(self)
	end
	self._missions[id] = nil
end

function MissionStore:get(id)
	return self._missions[id]
end

function MissionStore:update(time)
	local ids = {}
	for id in pairs(self._missions) do
		table.insert(ids, id)
	end
	for _, id in ipairs(ids) do
		local msn = self._missions[id]
		if msn ~= nil then
			msn:update(time)
		end
	end
end

function MissionStore:onEvent(event)
	if type(event) ~= "table" then
		return
	end
	if event.id ~= dctevent.ID.DCT_EVENT_GOAL_COMPLETE then
		return
	end
	local goal = event.initiator
	local ids = {}
	for id in pairs(self._missions) do
		table.insert(ids, id)
	end
	for _, id in ipairs(ids) do
		local msn = self._missions[id]
		if msn ~= nil and msn:goal() == goal then
			msn:onEvent(event)
		end
	end
end

function MissionStore:register()
	EventHandler.register(self)
end

function MissionStore:unregister()
	EventHandler.unregister(self)
end

return MissionStore
