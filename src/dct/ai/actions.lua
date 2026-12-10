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
local Flyto         = require("dct.ai.actions.Flyto")
local FlytoNodeType = require("dct.ai.actions.FlytoNodeType")
local FlytoNode     = require("dct.ai.actions.FlytoNode")
local FlytoTarget   = require("dct.ai.actions.FlytoTarget")
local A2ARefuel    = require("dct.ai.actions.A2ARefuel")
local Bombing      = require("dct.ai.actions.Bombing")
local AttackRunway = require("dct.ai.actions.AttackRunway")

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
		name = "FlytoNodeType",
		factory = FlytoNodeType,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "FlytoNode",
		factory = FlytoNode,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "FlytoTarget",
		factory = FlytoTarget,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "A2ARefuel",
		factory = A2ARefuel,
		appliesTo = is_refuelable,
	})
	-- the strike band: alternatives for the TARGETDEAD symbol,
	-- discriminated by fact kind at plan time; the tracker
	-- composes both for aircraft agents
	Registry.register(Registry.KIND.ACTION, {
		name = "Bombing",
		factory = Bombing,
		appliesTo = is_aircraft,
	})
	Registry.register(Registry.KIND.ACTION, {
		name = "AttackRunway",
		factory = AttackRunway,
		appliesTo = is_aircraft,
	})
end

register()

return {
	register      = register,
	Idle          = Idle,
	InAir         = InAir,
	Takeoff       = Takeoff,
	Land          = Land,
	-- the abstract Flyto base is exported but never registered
	Flyto         = Flyto,
	FlytoNodeType = FlytoNodeType,
	FlytoNode     = FlytoNode,
	FlytoTarget   = FlytoTarget,
	A2ARefuel     = A2ARefuel,
	Bombing       = Bombing,
	AttackRunway  = AttackRunway,
}
