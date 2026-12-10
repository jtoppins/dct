-- SPDX-License-Identifier: LGPL-3.0

--- goals - registry of built-in Goal components available to Agents.
-- Loading the module auto-registers the built-in goals with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests. A2ARefuel and
-- Attack are exported but not registered: the FindTanker sensor
-- composes A2ARefuel per receiver agent at runtime and the mission
-- layer composes Attack with its target key (see the register
-- comment).
-- @module dct.ai.goals

local Registry = require("dct.ai.Registry")
local Idle     = require("dct.ai.goals.Idle")
local RTB      = require("dct.ai.goals.RTB")
local A2ARefuel = require("dct.ai.goals.A2ARefuel")
local Attack   = require("dct.ai.goals.Attack")

--- Register the built-in goals with the global Registry.
-- A2ARefuel and Attack are intentionally NOT registered: their
-- constructors take the tanker agent name and the target memory
-- key, which a Registry factory invoked with only the Agent cannot
-- supply. Both stay exported for direct construction and are
-- composed at runtime - A2ARefuel, per receiver agent, by the
-- FindTanker sensor (dct.ai.sensors); Attack, by the mission layer
-- as `GoalFact(Attack(key))` - so a static load-time registration
-- remains inappropriate for either.
local function register()
	Registry.register(Registry.KIND.GOAL, {
		name = "Idle",
		factory = Idle,
	})
	Registry.register(Registry.KIND.GOAL, {
		name = "RTB",
		factory = RTB,
		appliesTo = function(desc)
			return desc.attributes ~= nil and
			       desc.attributes["Air"] ~= nil
		end,
	})
end

register()

return {
	register  = register,
	Idle      = Idle,
	RTB       = RTB,
	A2ARefuel = A2ARefuel,
	Attack    = Attack,
}
