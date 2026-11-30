-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local event = require("dct.event")
local Agent = require("dct.ai.Agent")
local WS    = require("dct.ai.WorldState")

describe("dct.event", function()
	it("bases DCT event ids past the DCS event space", function()
		local base = math.ceil((world.event.S_EVENT_MAX + 2000) /
				       1000) * 1000

		assert.is_equal(base + 2, event.ID.DCT_EVENT_DEAD)
		assert.is_equal(base + 6,
			event.ID.DCT_EVENT_GOAL_COMPLETE)
	end)

	it("builds events with the requested payload", function()
		local goal = { __clsname = "RTB", }

		local e = event.build.goalComplete(goal)
		assert.is_equal(event.ID.DCT_EVENT_GOAL_COMPLETE, e.id)
		assert.is_equal(goal, e.initiator)
	end)

	it("validates builder arguments", function()
		assert.has_error(function()
			event.build.dead(nil)
		end)
	end)
end)

describe("dct.ai.utils", function()
	local vector = require("dcsext.vector")
	local NodeFact = require("dct.objects.NodeFact")
	local Fact     = require("dct.interfaces.Fact")
	local utils    = require("dct.ai.utils")

	local function mkagent()
		local agent = {
			_memory   = {},
			_factcntr = 1,
		}

		function agent:setFact(key, fact)
			if key == nil then
				key = self._factcntr
				self._factcntr = self._factcntr + 1
			end
			self._memory[key] = fact
			return key
		end

		function agent:iterateFacts(filter)
			filter = filter or function() return true end
			local fnext = function(state, index)
				local idx = index
				local fact
				repeat
					idx, fact = next(state, idx)
					if fact == nil then
						return nil
					end
				until(filter(fact))
				return idx, fact
			end
			return fnext, self._memory, nil
		end

		function agent:getDescKey(key)
			return self.desc[key]
		end

		agent.desc = {}
		return agent
	end

	local function mkhomebase(name, confidence, x, y, z)
		local fact = NodeFact(name, confidence,
				      NodeFact.TYPES.HOMEBASE)
		fact.position = vector.Vec3.new(x or 0, y or 0, z or 0)
		return fact
	end

	it("compares facts by object confidence", function()
		local a = mkhomebase("a", 0.2)
		local b = mkhomebase("b", 0.9)

		assert.is_equal(b, utils.max_obj_confidence(a, b))
		assert.is_equal(b, utils.max_obj_confidence(nil, b))
		assert.is_equal(a, utils.max_obj_confidence(a, nil))
	end)

	it("finds the best fact in memory", function()
		local agent = mkagent()
		agent:setFact(nil, mkhomebase("a", 0.2))
		agent:setFact(nil, mkhomebase("b", 0.9))
		agent:setFact(nil, mkhomebase("c", 0.5))

		local best, key = utils.find_best_fact(
			agent, utils.is_homebase_fact,
			utils.max_obj_confidence)
		assert.is_equal("b", best.object.value)
		assert.is_equal(2, key)
	end)

	it("identifies homebase facts", function()
		assert.is_true(utils.is_homebase_fact(
			mkhomebase("a", 0.5)))
		assert.is_false(utils.is_homebase_fact(
			NodeFact("n", 0.5, NodeFact.TYPES.INVALID)))
		assert.is_false(utils.is_homebase_fact(
			{ type = Fact.TYPES.VALUE, }))
	end)

	it("builds a homebase fact from an airbase name", function()
		local old = Airbase.getByName
		local ab = { getPoint = function() return {
					     x = 100, y = 50, z = 200,
					     } end, }
		Airbase.getByName = function() return ab end

		local fact = utils.build_homebase_fact("Kobuleti", 0.75)

		assert.is_equal("Kobuleti", fact.object.value)
		assert.is_equal(NodeFact.TYPES.HOMEBASE,
				fact.objtype.value)
		assert.is_equal(0.75, fact.object.confidence)
		assert.are_same(vector.Vec3.new(100, 50, 200),
				fact.position)
		Airbase.getByName = old
	end)

	it("calculates bingo fuel over the top-2 homebases", function()
		local agent = mkagent()
		agent.desc.reservefuel  = 200
		agent.desc.cruisespeed  = 100
		agent.desc.unitTypeCnt  = { ["F-16C"] = 2, }
		agent:setFact(nil, mkhomebase("h1", 1, 10000, 0, 0))
		agent:setFact(nil, mkhomebase("h2", 0.5, 20000, 0, 0))

		local old = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 2, fuelMassMax = 3000, }
		end

		-- 10km to the nearest homebase, then 10km hop to the
		-- second; bingomass = 200 + 0.8*2*(20000/100) = 520
		assert.is_equal(520/3000, utils.fuel_bingo(agent, {
			x = 0, y = 0, z = 0,
		}))
		Unit.getDescByName = old
	end)
end)

describe("dct.ai.Agent aircraft behaviors", function()
	local Sensor = require("dct.interfaces.Sensor")
	local class  = require("dcsext.class")

	-- fake DCS group backed by closures; the DCS stub provides no
	-- factories
	local function mkgroup(name, owner, units)
		local grp = {
			_name  = name,
			_owner = owner or 2,
			_units = units or {},
		}

		function grp:getName()
			return grp._name
		end

		function grp:getCoalition()
			return grp._owner
		end

		function grp:getUnits()
			return grp._units
		end
		return grp
	end

	describe("fromGroup", function()
		it("builds desc.attributes as the units' union", function()
			local grp = mkgroup("alpha", 2, {
				{ name = "u1",
				  getDesc = function()
					return { attributes =
					{ ["Refuelable"] = true,
					  ["Air"] = true, } }
				  end, },
				{ name = "u2",
				  getDesc = function()
					return { attributes =
					{ ["Air"] = true,
					  ["Ground"] = true, } }
				  end, },
			})

			local agent = Agent.fromGroup(grp)
			assert.are_same(
				{ Refuelable = true, Air = true,
				  Ground = true, },
				agent:getDescKey("attributes"))
		end)

		it("tolerates units without a desc", function()
			local grp = mkgroup("alpha", 2, {
				{ name = "u1", },
				{ name = "u2",
				  getDesc = function()
					return { attributes =
						 { ["Air"] = true, } }
				  end, },
			})

			local agent = Agent.fromGroup(grp)
			assert.are_same({ Air = true, },
					agent:getDescKey("attributes"))
		end)
	end)

	describe("getPoint", function()
		local groups_byname
		local orig_getbyname

		before_each(function()
			groups_byname = {}
			orig_getbyname = Group.getByName
			Group.getByName = function(name)
				return groups_byname[name]
			end
		end)

		after_each(function()
			Group.getByName = orig_getbyname
		end)

		it("live-resolves the first tracked unit's position",
		function()
			local grp = mkgroup("alpha", 2, {
				{ name = "u1",
				  getPoint = function()
					return { x = 1, y = 2, z = 3, }
				  end, },
				{ name = "u2",
				  getPoint = function()
					return { x = 9, y = 9, z = 9, }
				  end, },
			})
			groups_byname["alpha"] = grp

			local agent = Agent.fromGroup(grp)
			assert.are_same({ x = 1, y = 2, z = 3, },
					agent:getPoint())
		end)

		it("returns nil when no live units exist", function()
			local agent = Agent("test", 2)
			assert.is_nil(agent:getPoint())
		end)
	end)

	describe("setHealth death notification", function()
		it("posts a DCT_EVENT_DEAD on the world bus", function()
			local sinks = {}
			dcsem.setEventSinks(sinks)
			local agent = Agent("alpha", 2)

			agent:setHealth(WS.HEALTH.DEAD)

			assert.is_equal(1, #sinks)
			assert.is_equal(event.ID.DCT_EVENT_DEAD,
					sinks[1].id)
			assert.is_equal(agent, sinks[1].initiator)
			dcsem.setEventSinks({})
		end)

		it("honors donotify=false and unchanged values",
		function()
			local sinks = {}
			dcsem.setEventSinks(sinks)
			local agent = Agent("alpha", 2)

			agent:setHealth(WS.HEALTH.DEAD, false)
			assert.is_equal(0, #sinks)

			-- re-setting the same value must not re-notify
			agent:setHealth(WS.HEALTH.DEAD)
			assert.is_equal(0, #sinks)

			-- but a change to dead does notify
			agent:setHealth(WS.HEALTH.OPERATIONAL)
			agent:setHealth(WS.HEALTH.DEAD)
			assert.is_equal(1, #sinks)
			dcsem.setEventSinks({})
		end)
	end)

	describe("onEvent self filter", function()
		local FakeSensor = class("FakeSensor", Sensor)

		local function mkrecorded()
			local rec = { events = {}, }

			function FakeSensor:__init(agent)
				Sensor.__init(self, agent, 10)
			end

			function FakeSensor:onEvent(evt)
				rec.events[#rec.events + 1] = evt
			end
			return rec
		end

		it("ignores self-originated events", function()
			local rec = mkrecorded()
			local grp = mkgroup("alpha", 2)
			local agent = Agent.fromGroup(grp)
			agent:addSensor(function(a)
				return FakeSensor(a)
			end)
			agent:setup()

			agent:onEvent({ id = world.event.S_EVENT_HIT,
					initiator = "someone-else", })
			assert.is_equal(1, #rec.events)

			agent:onEvent({ id = world.event.S_EVENT_HIT,
					initiator = agent, })
			assert.is_equal(1, #rec.events)
		end)
	end)
end)
