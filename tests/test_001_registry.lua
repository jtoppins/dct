-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local class = require("dcsext.class")
local Registry = require("dct.ai.Registry")

describe("dct.ai.Registry", function()
	before_each(function()
		Registry.reset()
	end)

	it("registers and resolves a named factory", function()
		local factory = function() return {} end

		Registry.register(Registry.KIND.ACTION, {
			name = "TestAction",
			factory = factory,
		})
		assert.is_equal(factory,
			Registry.resolve(Registry.KIND.ACTION, "TestAction").factory)
	end)

	it("derives the name from a registered class", function()
		local cls = class("TestSensor")

		Registry.register(Registry.KIND.SENSOR, { factory = cls })
		assert.is_equal(cls,
			Registry.resolve(Registry.KIND.SENSOR, "TestSensor").factory)
	end)

	it("returns nil for unknown names and other kinds", function()
		assert.is_nil(Registry.resolve(Registry.KIND.SENSOR, "Missing"))
		Registry.register(Registry.KIND.GOAL, {
			name = "SharedName",
			factory = function() return {} end,
		})
		assert.is_nil(Registry.resolve(Registry.KIND.ACTION, "SharedName"))
	end)

	it("rejects duplicate names and malformed entries", function()
		local entry = {
			name = "Dup",
			factory = function() return {} end,
		}

		Registry.register(Registry.KIND.ACTION, entry)
		assert.has_error(function()
			Registry.register(Registry.KIND.ACTION, entry)
		end)
		assert.has_error(function()
			Registry.register(Registry.KIND.ACTION, { name = "Bad" })
		end)
		assert.has_error(function()
			Registry.register("bogus", entry)
		end)
	end)

	it("clears all registrations on reset", function()
		Registry.register(Registry.KIND.GOAL, {
			name = "Goal",
			factory = function() return {} end,
		})
		Registry.reset()
		assert.is_nil(Registry.resolve(Registry.KIND.GOAL, "Goal"))
	end)
end)
