-- SPDX-License-Identifier: LGPL-3.0

--- FlytoNodeType action. Routes the agent to the best node fact of
-- the goal's requested node type and records it as the agent's
-- destination, for a follow-on action (e.g. Land) to consume.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
-- @classmod dct.ai.actions.FlytoNodeType

local class  = require("dcsext.class")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local Fact   = require("dct.interfaces.Fact")
local utils  = require("dct.ai.utils")
local Flyto  = require("dct.ai.actions.Flyto")

local function is_desired_node(nodetype)
	local is_desired_fact = function(fact)
		return (fact.type == Fact.TYPES.NODE and
			fact.objtype.value == nodetype and
			fact:getPosition() ~= nil)
	end
	return is_desired_fact
end

local FlytoNodeType = class("FlytoNodeType", Flyto)

--- Constructor. The INAIR precondition is unconditional: the base
-- class's Air procedural guard and the registry's appliesTo keep
-- this action off non-aircraft agents.
-- @param agent the Agent the action is attached to
function FlytoNodeType:__init(agent)
	Flyto.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATNODETYPE value, the route flown is to the goal's
		-- node type
		goap.Property(WS.ID.ATNODETYPE, goap.Property.ANYHANDLE),
	}, 10)
end

--- Check for the existence of a node of the specified type in the
-- agent's memory.
-- @param goal the goal world state being planned for
-- @return the best matching node fact, or nil when none is known
function FlytoNodeType:resolveFact(goal)
	return utils.find_best_fact(self.agent,
		is_desired_node(goal:get(WS.ID.ATNODETYPE).value),
		utils.max_obj_confidence)
end

return FlytoNodeType
