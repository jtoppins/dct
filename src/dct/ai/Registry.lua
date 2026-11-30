-- SPDX-License-Identifier: LGPL-3.0

--- Registry - stores Action, Sensor, and Goal factories for Agents.
-- Registration happens at load time and is global to DCT. Registering a
-- factory makes a component available; it does not attach the component to
-- any Agent. Agents request components explicitly by name or by passing a
-- factory directly to their add method.
-- @classmod dct.ai.Registry

local check = require("dcsext.check")

local Registry = {}

--- Supported component kinds.
-- Use these values as the first argument to @{register} and @{resolve}.
local KIND = {
	ACTION = "action",
	SENSOR = "sensor",
	GOAL   = "goal",
}

Registry.KIND = KIND

local _entries = {
	[KIND.ACTION] = {},
	[KIND.SENSOR] = {},
	[KIND.GOAL]   = {},
}

local function is_callable(value)
	if type(value) == "function" then
		return true
	end
	if type(value) ~= "table" then
		return false
	end
	local mt = getmetatable(value)
	return mt ~= nil and type(mt.__call) == "function"
end

local function get_entries(kind)
	check.tblkey(kind, KIND, "Registry.KIND")
	return _entries[kind]
end

--- Register a component factory.
-- The entry table accepts the following fields: `name` is the lookup name
-- and defaults to the factory class's `\_\_clsname`; `factory` is a
-- function or class called with the Agent to build the component; and the
-- optional `appliesTo` is a function passed the Agent's description table
-- that returns true when the component can be used with that Agent.
-- Duplicate names are rejected within a component kind.
-- @param kind one of the values in `Registry.KIND`
-- @param entry table describing the component factory
function Registry.register(kind, entry)
	local entries = get_entries(kind)

	check.table(entry)
	assert(is_callable(entry.factory),
	       "value error: entry.factory must be callable")

	local name = entry.name
	if name == nil and type(entry.factory) == "table" then
		name = entry.factory.__clsname
	end
	check.string(name)
	if entry.appliesTo ~= nil then
		check.func(entry.appliesTo)
	end
	assert(entries[name] == nil, "duplicate component: "..name)

	entries[name] = {
		name      = name,
		factory   = entry.factory,
		appliesTo = entry.appliesTo,
	}
end

--- Look up a registered component factory.
-- @param kind one of the values in `Registry.KIND`
-- @param name the registered component name
-- @return the registration entry, or nil if the name is unknown
function Registry.resolve(kind, name)
	check.string(name)
	return get_entries(kind)[name]
end

--- Remove every registration.
-- Intended for use by tests so that suites do not share registry state.
function Registry.reset()
	for _, entries in pairs(_entries) do
		for name in pairs(entries) do
			entries[name] = nil
		end
	end
end

return Registry
