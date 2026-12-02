-- SPDX-License-Identifier: LGPL-3.0

--- FlytoNodeType action. Routes the agent to the best node fact of the
-- goal's requested node type and records it as the agent's
-- destination, for a follow-on action (e.g. Land) to consume.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoNodeType

local class  = require("dcsext.class")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local exec   = require("dcsext.ai.exec")
local Waypoint= require("dcsext.ai.Waypoint")
local Route  = require("dcsext.ai.Route")
local Action = require("dct.interfaces.Action")
local Fact   = require("dct.interfaces.Fact")
local utils  = require("dct.ai.utils")

local function is_desired_node(nodetype)
	local is_desired_fact = function(fact)
		return (fact.type == Fact.TYPES.NODE and
			fact.objtype.value == nodetype and
			fact.position ~= nil)
	end
	return is_desired_fact
end

local FlytoNodeType = class("FlytoNodeType", Action)

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoNodeType:__init(agent)
	local precond = {}
	local effects = {
		goap.Property(WS.ID.ATNODETYPE, goap.Property.ANYHANDLE),
	}

	self.complete = Action.Result.CONTINUE
	self.airroute = agent:hasAttribute("Air")

	if self.airroute == true then
		table.insert(precond, goap.Property(WS.ID.INAIR, true))
	end

	Action.__init(self, agent, 3, precond, effects, 10)
end

--- Check for the existence of a node of the specified type in the
-- agent's memory.
-- @param goal the goal world state being planned for
-- @return true when a matching node fact exists
function FlytoNodeType:checkProceduralPreconditions(goal)
	local filter_func = is_desired_node(
		goal:get(WS.ID.ATNODETYPE).value)
	-- TODO: check for a path
	return self.agent:hasFact(filter_func)
end

--- Route the agent to the best matching node fact; a direct route to
-- the node's position approximates path finding for now.
function FlytoNodeType:enter()
	self.complete = Action.Result.CONTINUE
	local plan = self.agent:getPlan()
	local nodetype = plan:getGoal():WS():get(WS.ID.ATNODETYPE).value

	-- find fact of highest confidence
	local fact = utils.find_best_fact(self.agent,
					  is_desired_node(nodetype),
					  utils.max_obj_confidence)
	if fact == nil then
		self.complete = Action.Result.FAIL
		return
	end

	-- TODO: waypoint construction depends on if the agent is an
	--  aircraft, ground, or ship. This will need to be taken into
	--  account later.
	-- TODO: would use A* to find a path, for now go directly to
	-- point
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
	-- TODO: would set bingo, iff an aircraft agent
	self.agent:setDescKey("destination", fact)
	self.complete = Action.Result.SUCCESS
end

function FlytoNodeType:isComplete()
	return self.complete
end

return FlytoNodeType
