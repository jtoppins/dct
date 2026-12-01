-- SPDX-License-Identifier: LGPL-3.0

--- Takeoff action. Waits until all units of the group have taken off.
-- @classmod dct.ai.actions.Takeoff

local class = require("dcsext.class")
local WS    = require("dct.ai.WorldState")
local goap  = require("dcsext.containers.goap")
local Action = require("dct.interfaces.Action")
local InAir = require("dct.ai.actions.InAir")

-- TODO: may need to implement a timeout and despawn the units
-- if the units don't takeoff in a reasonable amount of time.
-- Also, need to consider airbase settings, needing not to taxi
-- and takeoff from runway.

local Takeoff = class("Takeoff", InAir)

--- Constructor.
-- @param agent the Agent the action is attached to
function Takeoff:__init(agent)
	InAir.__init(self, agent, 3, {
		-- preconditions
	}, {
		-- effects
		goap.Property(WS.ID.INAIR, true),
	}, 1)
end

--- Wait until all units of the group takeoff. The group departs on
-- its own; the action simply waits for every aircraft to be airborne.
--
-- @return Action.Result.SUCCESS once the INAIR symbol is true,
--   Action.Result.CONTINUE otherwise
function Takeoff:isComplete()
	self:processChangeState()
	if self.agent:WS():get(WS.ID.INAIR).value == true then
		return Action.Result.SUCCESS
	end
	return Action.Result.CONTINUE
end

return Takeoff
