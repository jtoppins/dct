-- SPDX-License-Identifier: LGPL-3.0

--- goals - registry of built-in Goal components available to Agents.
-- Loading the module auto-registers the built-in goals with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests.
-- @module dct.ai.goals

local Registry = require("dct.ai.Registry")
local Idle     = require("dct.ai.goals.Idle")

--- Register the built-in goals with the global Registry.
local function register()
	Registry.register(Registry.KIND.GOAL, {
		name = "Idle",
		factory = Idle,
	})
end

register()

return {
	register = register,
	Idle     = Idle,
}
