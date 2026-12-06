-- SPDX-License-Identifier: LGPL-3.0

--- sensors - registry of built-in Sensor components available to Agents.
-- Loading the module auto-registers the built-in sensors with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests. FindTanker is
-- exported but not registered; AgentTracker composes it at runtime
-- for Refuelable agents (see the export comment).
-- @module dct.ai.sensors

local Registry = require("dct.ai.Registry")
local Planning = require("dct.ai.sensors.Planning")
local Aircraft = require("dct.ai.sensors.Aircraft")
local FindTanker = require("dct.ai.sensors.FindTanker")
local FlightPath = require("dct.ai.sensors.FlightPath")

--- Register the built-in sensors with the global Registry.
local function register()
	Registry.register(Registry.KIND.SENSOR, {
		name = "Planning",
		factory = Planning,
	})
	Registry.register(Registry.KIND.SENSOR, {
		name = "FlightPath",
		factory = FlightPath,
		appliesTo = function(desc)
			return desc.attributes ~= nil and
			       desc.attributes["Air"] ~= nil
		end,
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
	FlightPath = FlightPath,
	--- FindTanker is exported but NOT Registry-registered: its
	-- constructor is non-generic (it takes the agentlookup
	-- closure), so the composer (AgentTracker) constructs it via a
	-- closure spec - the same precedent as the A2ARefuel goal in
	-- dct.ai.goals.
	FindTanker = FindTanker,
}
