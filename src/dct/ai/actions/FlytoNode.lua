-- SPDX-License-Identifier: LGPL-3.0

--- FlytoNode action. Routes the agent to the specific node the goal
-- names via the ATNODE world state symbol and records the node fact
-- as the agent's destination. Derived from FlytoNodeType's structure;
-- exists in no attic branch.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoNode

local class   = require("dcsext.class")
local WS      = require("dct.ai.WorldState")
local goap    = require("dcsext.containers.goap")
local exec    = require("dcsext.ai.exec")
local Waypoint= require("dcsext.ai.Waypoint")
local Route   = require("dcsext.ai.Route")
local Action  = require("dct.interfaces.Action")
local utils   = require("dct.ai.utils")

local FlytoNode = class("FlytoNode", Action)

--- The goal's ATNODE value identifies a specific node fact; a
-- matching fact must still exist in memory with a known position.
local function is_desired_fact(value)
	local is_desired = function(fact)
		return (fact == value and fact.position ~= nil)
	end
	return is_desired
end

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoNode:__init(agent)
	Action.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATNODE value, the route flown is to the goal's node
		goap.Property(WS.ID.ATNODE, goap.Property.ANYHANDLE),
	}, 10)

	self.complete = Action.Result.CONTINUE
	self.airroute = agent:hasAttribute("Air")
end

--- Check that the node fact the goal names still exists in the
-- agent's memory.
-- @param goal the goal world state being planned for
-- @return true when the goal's node fact exists
function FlytoNode:checkProceduralPreconditions(goal)
	local filter_func = is_desired_fact(
		goal:get(WS.ID.ATNODE).value)
	-- TODO: check for a path
	return self.agent:hasFact(filter_func)
end

--- Route the agent to the goal's node fact; a direct route to the
-- node's position approximates path finding for now.
function FlytoNode:enter()
	self.complete = Action.Result.CONTINUE
	local plan = self.agent:getPlan()
	local node = plan:getGoal():WS():get(WS.ID.ATNODE).value

	-- find the goal's fact; best confidence wins when the value
	-- matches more than one memory entry
	local fact = utils.find_best_fact(self.agent,
					  is_desired_fact(node),
					  utils.max_obj_confidence)
	if fact == nil then
		self.complete = Action.Result.FAIL
		return
	end

	-- TODO: waypoint construction depends on if the agent is an
	--  aircraft, ground, or ship. This will need to be taken into
	--  account later.
	-- TODO: would use A* to find a path, for now go directly to
	--  point
	local wpt = Waypoint(fact.position,
			     Waypoint.wpType.TURNING_POINT,
			     Waypoint.wpAction.TURNING_POINT,
			     self.agent:getDescKey("cruisespeed"),
			     self.__clsname)
	-- TODO: dynamically select an altitude appropriate for the
	-- agent; only need to set an altitude if the route is for an
	-- aircraft. If for other types of agents other waypoint
	-- constructors will need to be used.
	wpt:setAlt(7620, AI.Task.AltitudeType.BARO)
	local route = Route(self.airroute, {wpt})
	local rtask, rtype = route:get()

	self.agent:doTasksForeachGroup({
		exec.wrapTask(rtask, rtype),
	})
	self.agent:setDescKey("destination", fact)
	self.complete = Action.Result.SUCCESS
end

function FlytoNode:isComplete()
	return self.complete
end

return FlytoNode
