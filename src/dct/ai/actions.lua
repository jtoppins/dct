-- SPDX-License-Identifier: LGPL-3.0

--- actions - registry of built-in Action components available to Agents.
-- Loading the module auto-registers the built-in actions with the global
-- Registry. The exported `register` hook re-registers them after a
-- `Registry.reset()`; this is intended for tests.
-- @module dct.ai.actions

local Registry = require("dct.ai.Registry")
local Idle     = require("dct.ai.actions.Idle")
local InAir    = require("dct.ai.actions.InAir")
local Takeoff  = require("dct.ai.actions.Takeoff")
local Land     = require("dct.ai.actions.Land")
local GotoNodeType = require("dct.ai.actions.GotoNodeType")
local GotoNode   = require("dct.ai.actions.GotoNode")
local GotoTarget = require("dct.ai.actions.GotoTarget")
local A2ARefuel    = require("dct.ai.actions.A2ARefuel")

--- Test the description table for the DCS "Air" attribute.
local function is_aircraft(desc)
	return desc.attributes ~= nil and
	       desc.attributes["Air"] ~= nil
end

--- Test the description table for the Refuelable DCS attribute.
local function is_refuelable(desc)
	return desc.attributes ~= nil and
	       desc.attributes["Refuelable"] ~= nil
end

--- Register the built-in actions with the global Registry.
local function register()
	Registry.register(Registry.KIND.ACTION, {
		name = "Idle",
		factory = Idle,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "Takeoff",
		factory = Takeoff,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "Land",
		factory = Land,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "GotoNodeType",
		factory = GotoNodeType,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "GotoNode",
		factory = GotoNode,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "GotoTarget",
		factory = GotoTarget,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "A2ARefuel",
		factory = A2ARefuel,
		appliesTo = is_refuelable,
	})
end

register()

return {
	register     = register,
	Idle         = Idle,
	InAir        = InAir,
	Takeoff      = Takeoff,
	Land         = Land,
	GotoNodeType = GotoNodeType,
	GotoNode     = GotoNode,
	GotoTarget   = GotoTarget,
	A2ARefuel    = A2ARefuel,
}
