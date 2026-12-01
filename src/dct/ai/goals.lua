-- SPDX-License-Identifier: LGPL-3.0

--- goals - registry of built-in Goal components available to Agents.
-- Loading the module auto-registers the built-in goals with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests. A2ARefuel is
-- exported but not registered (see the register comment).
-- @module dct.ai.goals

local Registry = require("dct.ai.Registry")
local Idle     = require("dct.ai.goals.Idle")
local RTB      = require("dct.ai.goals.RTB")
local A2ARefuel = require("dct.ai.goals.A2ARefuel")

--- Register the built-in goals with the global Registry.
-- A2ARefuel is intentionally NOT registered: its factory would be
-- invoked with the Agent bound as the tanker `node` (nothing produces
-- tanker nodes yet). It stays exported for direct construction;
-- registration returns together with tanker-node composition and an
-- agent-compatible factory.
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
}
