-- SPDX-License-Identifier: LGPL-3.0

--- A2ARefuel action. Waits until the agent's fuel state reaches the
-- refuel target while tanking from a tanker.
-- @classmod dct.ai.actions.A2ARefuel

local class = require("dcsext.class")
local WS    = require("dct.ai.WorldState")
local goap  = require("dcsext.containers.goap")
local Action = require("dct.interfaces.Action")
local Fact  = require("dct.interfaces.Fact")

local A2ARefuel = class("A2ARefuel", Action)

--- Constructor.
-- @param agent the Agent the action is attached to
function A2ARefuel:__init(agent)
	Action.__init(self, agent, 3, {
		-- preconditions
	}, {
		-- effects
		goap.Property(WS.ID.STANCE, WS.STANCE.REFUELING),
	}, 100)

	self.complete = Action.Result.CONTINUE
	self.tgtFuelState = 0.85
end

--- Check that a tanker is available; not implemented yet, the action
-- only plans once a tanker node exists and a future change will
-- verify the tanker has fuel for the group.
-- @return false until implemented
function A2ARefuel:checkProceduralPreconditions()
	-- TODO: check that a tanker is available from our memory,
	--   verify it has enough fuel for the group
	-- if no tanker available return false
	return false
end

--- Register the group with the tanker.
-- TODO:
-- set radio to tanker freq
-- register group with tanker
-- set tasking to refuel
function A2ARefuel:enter()
	self.complete = Action.Result.CONTINUE
end

--- Tracks when the action is complete.
--
-- @return Action.Result.SUCCESS once the fuel fact reaches the
--   target state, Action.Result.CONTINUE otherwise
function A2ARefuel:isComplete()
	local fuelfact = self.agent:getFact(Fact.KEYS.FUEL)
	if fuelfact ~= nil and
	   fuelfact.value.value >= self.tgtFuelState then
		self.complete = Action.Result.SUCCESS
	end

	-- TODO: set group to fly formation on tanker while it is
	-- replanning once the action completes
	return self.complete
end

return A2ARefuel
