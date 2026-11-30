-- SPDX-License-Identifier: LGPL-3.0

--- actions - registry of built-in Action components available to Agents.
-- Loading the module auto-registers the built-in actions with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests.
-- @module dct.ai.actions

local Registry = require("dct.ai.Registry")
local Idle     = require("dct.ai.actions.Idle")

--- Register the built-in actions with the global Registry.
local function register()
	Registry.register(Registry.KIND.ACTION, {
		name = "Idle",
		factory = Idle,
	})
end

register()

return {
	register = register,
	Idle     = Idle,
}
