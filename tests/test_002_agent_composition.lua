-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local class = require("dcsext.class")
local Agent = require("dct.ai.Agent")
local Registry = require("dct.ai.Registry")
local WS = require("dct.ai.WorldState")
local Action = require("dct.interfaces.Action")
local Goal = require("dct.interfaces.Goal")
local Sensor = require("dct.interfaces.Sensor")
local GoalFact = require("dct.objects.GoalFact")

local TestSensor = class("TestSensor", Sensor)
function TestSensor:__init(agent, order)
	Sensor.__init(self, agent, order)
	self.setupcount = 0
end

function TestSensor:setup()
	self.setupcount = self.setupcount + 1
	return true
end

local TestAction = class("TestAction", Action)
function TestAction:__init(agent)
	Action.__init(self, agent, 1, {}, {})
end

local TestGoal = class("TestGoal", Goal)
function TestGoal:__init()
	Goal.__init(self, WS(), 1)
end

local function newagent(attributes)
	local agent = Agent("test-agent", 1)
	agent.desc = { attributes = attributes or {} }
	return agent
end

describe("Agent composition", function()
	local warnings

	before_each(function()
		Registry.reset()
		warnings = {}
		dcsem.setLogSinks({ warning = warnings })
	end)

	it("resolves registered names and direct factories", function()
		Registry.register(Registry.KIND.SENSOR, {
			name = "LateSensor",
			factory = function(agent) return TestSensor(agent, 20) end,
		})

		local agent = newagent()
		agent:addSensor(function(a) return TestSensor(a, 5) end)
		agent:addSensor("LateSensor")
		agent:setup()

		assert.are.equal(2, #agent._sensors)
		assert.are.equal(5, agent._sensors[1].order)
		assert.are.equal(20, agent._sensors[2].order)
		assert.are.equal(1, agent._sensors[1].setupcount)
		assert.are.equal(1, agent._sensors[2].setupcount)
		assert.is_not_nil(agent:graph())
	end)

	it("skips components that do not apply and logs a warning", function()
		Registry.register(Registry.KIND.ACTION, {
			name = "RefuelAction",
			factory = TestAction,
			appliesTo = function(desc)
				return desc.attributes.Refuelable == true
			end,
		})

		local agent = newagent()
		agent:addAction("RefuelAction")
		agent:setup()

		assert.are.equal(0, #agent._actions)
		assert.is_not_nil(string.find(warnings[1] or "", "not applicable",
					       1, true))
	end)

	it("builds actions after sensor setup", function()
		local SeedSensor = class("SeedSensor", Sensor)
		function SeedSensor:__init(agent)
			Sensor.__init(self, agent, 1)
		end
		function SeedSensor:setup()
			self.agent:setDescKey("refuelpct", 0.6)
			return true
		end

		require("dct.ai.actions").register()

		local agent = newagent({ Refuelable = true, })
		agent:addSensor(function(a) return SeedSensor(a) end)
		agent:addAction("A2ARefuel")
		agent:setup()

		-- the action constructor ran after the sensor seeded
		-- the desc key, so it saw 0.6 rather than the fallback
		assert.are.equal(0.6, agent._actions[1].tgtFuelState)
	end)

	it("returns false when a sensor setup fails", function()
		local FailSensor = class("FailSensor", Sensor)
		function FailSensor:setup()
			return false
		end

		local built = false
		local agent = newagent()
		agent:addSensor(function(a) return TestSensor(a, 5) end)
		agent:addSensor(function(a) return FailSensor(a, 10) end)
		agent:addAction(function(a)
			built = true
			return TestAction(a)
		end)

		assert.is_false(agent:setup())
		assert.is_false(agent._setup)
		-- actions are never built; the agent must be discarded,
		-- never retried
		assert.is_false(built)
		assert.are.equal(0, #agent._actions)
		assert.are.equal(1, agent._sensors[1].setupcount)
		assert.is_nil(agent:graph())
	end)

	it("constructs goals through their own factory", function()
		Registry.register(Registry.KIND.GOAL, {
			name = "TestGoal",
			factory = function() return TestGoal() end,
		})

		local agent = newagent()
		agent:addGoal("TestGoal")
		agent:setup()

		local goals = agent:goals()
		assert.are.equal(1, #goals)
		assert.is_true(goals[1]:isa(Goal))

		-- the composed Goal is stored in memory wrapped as a GoalFact
		local facts = {}
		for _, fact in agent:iterateFacts() do
			facts[#facts + 1] = fact
		end
		assert.are.equal(1, #facts)
		assert.is_true(facts[1]:isa(GoalFact))
		assert.is_true(facts[1].goal == goals[1])
	end)

	it("accepts runtime goals added as GoalFacts", function()
		local agent = newagent()
		agent:setup()
		assert.are.equal(0, #agent:goals())

		local goal = TestGoal()
		agent:setFact(nil, GoalFact(goal))
		local goals = agent:goals()
		assert.are.equal(1, #goals)
		assert.is_true(goals[1] == goal)
	end)

	it("handles nil and multiple instances from a factory", function()
		Registry.register(Registry.KIND.SENSOR, {
			name = "NoSensor",
			factory = function() return nil end,
		})

		local agent = newagent()
		agent:addSensor("NoSensor")
		agent:addSensor(function(a)
			return { TestSensor(a, 2), TestSensor(a, 1) }
		end)
		agent:setup()

		assert.are.equal(2, #agent._sensors)
		assert.are.equal(1, agent._sensors[1].order)
	end)

	it("rejects unknown specs and late additions", function()
		local agent = newagent()
		agent:addSensor("Missing")

		assert.has_error(function() agent:setup() end)

		local ready = newagent()
		ready:setup()
		assert.has_error(function() ready:addAction(TestAction) end)
	end)
end)
