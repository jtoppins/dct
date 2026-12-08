-- SPDX-License-Identifier: LGPL-3.0

--- FlytoTarget action. Routes the agent toward the target the goal
-- names via the ATTARGET world state symbol, whose value is the
-- target fact's memory name; the fact is looked up directly in
-- memory under that name. Unlike FlytoNode it records no destination
-- desc key, so no terminal action inherits this route.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoTarget

local class = require("dcsext.class")
local WS    = require("dct.ai.WorldState")
local goap  = require("dcsext.containers.goap")
local Flyto = require("dct.ai.actions.Flyto")

local FlytoTarget = class("FlytoTarget", Flyto)

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoTarget:__init(agent)
	Flyto.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATTARGET value, the route flown is to the goal's
		-- target
		goap.Property(WS.ID.ATTARGET, goap.Property.ANYHANDLE),
	}, 10)
end

--- The goal's ATTARGET value is the target fact's memory name
-- (its `getName` key), so this is a direct memory-key lookup
-- rather than an identity scan of the fact set. No destination
-- desc key is recorded: the plan goal's WS is the destination
-- authority, read by the corridor check and any follow-on action.
-- @param goal the goal world state being planned for
-- @return the goal's target fact, or nil when it is unknown
function FlytoTarget:resolveFact(goal)
	return self.agent:getFact(goal:get(WS.ID.ATTARGET).value)
end

return FlytoTarget
