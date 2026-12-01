-- SPDX-License-Identifier: LGPL-3.0

--- InAir action. Tracks the per-unit in-air state from DCS events and
-- folds it into the agent's INAIR world state symbol.
-- @classmod dct.ai.actions.InAir

local class = require("dcsext.class")
local WS    = require("dct.ai.WorldState")
local Action = require("dct.interfaces.Action")

local InAir = class("InAir", Action)

--- Constructor.
-- @param agent the Agent the action is attached to
-- @param cost the planning cost of the action
-- @param precond the action's precondition properties
-- @param effects the action's effect properties
-- @param order the plan ordering key
function InAir:__init(agent, cost, precond, effects, order)
	Action.__init(self, agent, cost, precond, effects, order)
	self._inair = {}
	self._inairdirty = false

	self:_overridehandlers({
		[world.event.S_EVENT_DEAD]    = self.handleDead,
		[world.event.S_EVENT_CRASH]   = self.handleDead,
		[world.event.S_EVENT_LAND]    = self.handleInAirChange,
		[world.event.S_EVENT_TAKEOFF] = self.handleInAirChange,
	})
end

--- Handle a unit death; the unit drops out of the in-air tracking.
function InAir:handleDead(event)
	local unit = event.initiator

	self._inair[unit:getName()] = nil
	self._inairdirty = true
end

--- Handle a takeoff or landing event.
function InAir:handleInAirChange(event)
	local unit = event.initiator
	local inair = true

	if event.id == world.event.S_EVENT_LAND then
		inair = false
	end

	self._inair[unit:getName()] = inair
	self._inairdirty = true
end

--- Fold the tracked per-unit states into the agent's INAIR world
-- state symbol; all units in air sets true, no unit in air sets
-- false, a mixed state leaves the symbol unchanged. An empty
-- tracking set (no live tracked units) leaves the symbol unchanged.
function InAir:processChangeState()
	if self._inairdirty == false then
		return
	end

	self._inairdirty = false

	if next(self._inair) == nil then
		return
	end

	local inair = true
	local anyinair = false

	for _, v in pairs(self._inair) do
		anyinair = anyinair or v
		inair = inair and v
	end

	if inair == true then
		self.agent:WS():get(WS.ID.INAIR).value = true
	elseif anyinair == false then
		self.agent:WS():get(WS.ID.INAIR).value = false
	end
end

--- Snapshot the current per-unit in-air states from the live units.
function InAir:enter()
	self._inair = {}
	self._inairdirty = false

	for _, unit in self.agent:iterateUnits() do
		self._inair[unit:getName()] = unit:inAir()
	end
end

return InAir
