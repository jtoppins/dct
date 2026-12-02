-- SPDX-License-Identifier: LGPL-3.0

--- FlytoTarget action. Routes the agent toward the target the goal
-- names via the ATTARGET world state symbol, whose value is an agent
-- name; the target's character fact is looked up directly in memory
-- under that name. Unlike FlytoNode it records no destination desc
-- key, so no terminal action inherits this route.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoTarget

local class   = require("dcsext.class")
local WS      = require("dct.ai.WorldState")
local goap    = require("dcsext.containers.goap")
local exec    = require("dcsext.ai.exec")
local Waypoint= require("dcsext.ai.Waypoint")
local Route   = require("dcsext.ai.Route")
local Action  = require("dct.interfaces.Action")

local FlytoTarget = class("FlytoTarget", Action)

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoTarget:__init(agent)
	Action.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATTARGET value, the route flown is to the goal's
		-- target
		goap.Property(WS.ID.ATTARGET, goap.Property.ANYHANDLE),
	}, 10)

	self.complete = Action.Result.CONTINUE
	self.airroute = agent:hasAttribute("Air")
end

--- Check that the character fact the goal names still exists in the
-- agent's memory with a known position. The goal's ATTARGET value is
-- an agent name and facts are keyed by that name, so this is a
-- direct memory-key lookup rather than an identity scan of the
-- fact set.
-- @param goal the goal world state being planned for
-- @return true when the goal's target fact exists with a position
function FlytoTarget:checkProceduralPreconditions(goal)
	local name = goal:get(WS.ID.ATTARGET).value
	local fact = self.agent:getFact(name)
	return fact ~= nil and fact.position ~= nil
end

--- Route the agent to the goal's target fact; a direct route to the
-- target's position approximates path finding for now. Fails when
-- the fact has left memory or lost its position.
function FlytoTarget:enter()
	self.complete = Action.Result.CONTINUE
	local plan = self.agent:getPlan()
	local name = plan:getGoal():WS():get(WS.ID.ATTARGET).value
	local fact = self.agent:getFact(name)
	if fact == nil or fact.position == nil then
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
	self.complete = Action.Result.SUCCESS
end

function FlytoTarget:isComplete()
	return self.complete
end

return FlytoTarget
