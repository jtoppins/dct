-- SPDX-License-Identifier: LGPL-3.0

--- sensors - registry of built-in Sensor components available to Agents.
-- Loading the module auto-registers the built-in sensors with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests.
-- @module dct.ai.sensors

local Registry = require("dct.ai.Registry")
local Planning = require("dct.ai.sensors.Planning")
local Aircraft = require("dct.ai.sensors.Aircraft")

--- Register the built-in sensors with the global Registry.
local function register()
	Registry.register(Registry.KIND.SENSOR, {
		name = "Planning",
		factory = Planning,
	})
	Registry.register(Registry.KIND.SENSOR, {
		name = "Aircraft",
		factory = Aircraft,
		appliesTo = function(desc)
			return desc.attributes ~= nil and
			       desc.attributes["Air"] ~= nil
		end,
	})
end

register()

return {
	register = register,
	Planning = Planning,
	Aircraft = Aircraft,
}
