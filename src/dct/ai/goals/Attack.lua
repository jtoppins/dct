-- SPDX-License-Identifier: LGPL-3.0

--- Attack goal. Desires the target the goal names via the ATTARGET
-- world state symbol dead; the value is the memory key the target
-- fact is stored under. No INAIR requirement: the goal is
-- platform-agnostic intent, and platform needs live in the action
-- preconditions (a ground-start aircraft still plans Takeoff
-- transitively through the move leg's INAIR precondition; a ground
-- composition finds no plan today and falls back to Idle, ready for
-- the surface composition).
-- @classmod dct.ai.goals.Attack
local class = require("dcsext.class")
local check = require("dcsext.check")
local goap  = require("dcsext.containers.goap")
local Goal  = require("dct.interfaces.Goal")
local WS    = require("dct.ai.WorldState")

--- Weight under A2ARefuel (0.9) and RTB (1): fuel emergency outranks
-- the strike, needing gas outranks pushing on, the strike outranks
-- Idle. The "assuming they still have the fuel" case emerges from
-- the weights, no extra machinery.
local WEIGHT = 0.8

local Attack = class("Attack", Goal)

--- Constructor.
-- @param targetkey memory key the target fact is stored under; the
--   ATTARGET value domain is the key holding the fact in agent
--   memory - `fact:getKey()` when the mission layer composes by
--   hand, the mission's injected slot when Mission-composed
function Attack:__init(targetkey)
	check.string(targetkey)
	Goal.__init(self, goap.WorldState({
		goap.Property(WS.ID.ATTARGET, targetkey),
		goap.Property(WS.ID.TARGETDEAD, true),
	}), WEIGHT)
end

--- Relevance guard: the strike is only relevant while the mission
-- layer still publishes the target fact. A fact gone from memory is
-- a retired strike order - the goal scores zero so the planner falls
-- through to the next goal instead of planning against a corpse.
-- IAUS is nil in v1; TOT urgency is the future axis.
-- @param agent the Agent the goal is scored for
-- @treturn number the relevance, zero when the target fact is gone
function Attack:relevance(agent)
	local key = self:WS():get(WS.ID.ATTARGET).value
	if agent:getFact(key) == nil then
		return 0
	end
	return self.weight
end

return Attack
