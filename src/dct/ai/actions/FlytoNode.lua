-- SPDX-License-Identifier: LGPL-3.0

--- FlytoNode action. Routes the agent to the specific node the goal
-- names via the ATNODE world state symbol and records the node fact
-- as the agent's destination. Exists in no attic branch.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoNode

local class = require("dcsext.class")
local WS    = require("dct.ai.WorldState")
local goap  = require("dcsext.containers.goap")
local utils = require("dct.ai.utils")
local Flyto = require("dct.ai.actions.Flyto")

local FlytoNode = class("FlytoNode", Flyto)

--- The goal's ATNODE value identifies a specific node fact; a
-- matching fact must still exist in memory with a known position.
local function is_desired_fact(value)
	local is_desired = function(fact)
		return (fact == value and fact:getPosition() ~= nil)
	end
	return is_desired
end

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoNode:__init(agent)
	Flyto.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATNODE value, the route flown is to the goal's node
		goap.Property(WS.ID.ATNODE, goap.Property.ANYHANDLE),
	}, 10)
end

--- Check that the node fact the goal names still exists in the
-- agent's memory.
-- @param goal the goal world state being planned for
-- @return the goal's node fact, or nil when it is unknown
function FlytoNode:resolveFact(goal)
	return utils.find_best_fact(self.agent,
		is_desired_fact(goal:get(WS.ID.ATNODE).value),
		utils.max_obj_confidence)
end

return FlytoNode
