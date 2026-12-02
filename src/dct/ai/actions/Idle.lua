-- SPDX-License-Identifier: LGPL-3.0

--- Idle action. Keeps the Agent idle and never completes, forcing a
-- replan whenever a higher relevance goal appears. Terminal action
-- category: the planner sequences Start (Takeoff) and Move
-- (FlytoNode/FlytoNodeType) ahead of it.
-- @classmod dct.ai.actions.Idle

local class  = require("dcsext.class")
local goap   = require("dcsext.containers.goap")
local WS     = require("dct.ai.WorldState")
local Action = require("dct.interfaces.Action")

local Idle = class("Idle", Action)

--- Constructor.
-- @param agent the Agent the action is attached to
function Idle:__init(agent)
	Action.__init(self, agent, 1, {}, {
		goap.Property(WS.ID.IDLE, true),
	}, 100)
end

--- Set the Agent's IDLE world state symbol.
function Idle:enter()
	self.agent:WS():get(WS.ID.IDLE).value = true
end

--- Never complete; we should only ever be executing this action because
-- there is nothing else to do. This forces a higher priority goal to be
-- selected and forces replanning.
--
-- @return Action.Result.CONTINUE, always
function Idle:isComplete()
	return Action.Result.CONTINUE
end

return Idle
