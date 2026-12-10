-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local Fact          = require("dct.interfaces.Fact")
local CharacterFact = require("dct.objects.CharacterFact")
local Mission       = require("dct.missions.Mission")
local AttackMission = require("dct.missions.AttackMission")
local TargetStore   = require("dct.systems.TargetStore")
local Agent         = require("dct.ai.Agent")
local Attack        = require("dct.ai.goals.Attack")
local WS            = require("dct.ai.WorldState")
local event         = require("dct.event")

local TARGETKEY = "Static.tgt1"

local function mkfact(name)
	return CharacterFact(name, Fact.OBJKIND.STATIC, 1, "SAM")
end

local function mkstore(fact)
	local store = TargetStore()
	store:add(fact)
	return store
end

-- an AttackMission over a fresh store holding `fact` (default target
-- "tgt1") with a non-timeouting policy
local function mkmission(id, fact)
	fact = fact or mkfact("tgt1")
	return AttackMission(id, fact:getKey(), {}, mkstore(fact))
end

local function mkagent(name)
	return Agent(name or "a1", 2)
end

-- record every event the mission posts; the Observable keys its
-- observers weakly, so the record table doubles as the observer
-- handle
local function observe(msn)
	local rec = {}
	msn:addObserver(function(_, ev)
		rec[#rec + 1] = ev
	end, rec, "test-observer")
	return rec
end

-- the missionDone events among everything recorded, in order
local function dones(rec)
	local out = {}
	for _, ev in ipairs(rec) do
		if ev.id == event.ID.DCT_EVENT_MISSION_DONE then
			out[#out + 1] = ev
		end
	end
	return out
end

describe("dct.missions.AttackMission", function()
	describe("composition", function()
		it("builds a single Attack goal bound to the injected slot",
		function()
			local msn = mkmission(1)
			assert.is_equal("AttackMission", msn:getType())
			assert.is_true(msn:goal():isa(Attack))

			local at = msn:goal():WS():get(WS.ID.ATTARGET)
			assert.is_equal("mission_intel0", at.value)
			assert.is_false(at.value == TARGETKEY)

			assert.is_true(msn:goal():WS():get(WS.ID.TARGETDEAD).value)
		end)

		it("holds exactly one goal", function()
			local msn = mkmission(2)
			local count = 0
			for _, _ in pairs(msn._goals) do
				count = count + 1
			end
			assert.is_equal(1, count)
		end)
	end)

	describe("assign semantics", function()
		it("makes the goal relevant by injecting the fact under the slot",
		function()
			local msn = mkmission(3)
			local agent = mkagent()
			local goal = msn:goal()

			msn:assign(agent)

			assert.is_not_nil(agent:getFact("mission_intel0"))
			assert.is_nil(agent:getFact(TARGETKEY))
			assert.is_true(goal:relevance(agent) > 0)
			assert.is_false(msn._retired)
			assert.is_nil(msn._result)
		end)

		it("does not prematurely complete the strike goal", function()
			local msn = mkmission(4)
			local agent = mkagent()
			msn:assign(agent)
			-- live ATTARGET is unset and TARGETDEAD false, so the
			-- goal stays unsatisfied and the mission survives
			assert.is_false(msn._retired)
			local goal = msn:goal()
			assert.is_true(#goal:WS():unsatisfied(agent:WS()) ~= 0)
		end)
	end)

	describe("completion", function()
		it("retires SUCCESS and strips the injected facts", function()
			local msn = mkmission(5)
			local agent = mkagent()
			local goal = msn:goal()
			msn:assign(agent)
			local rec = observe(msn)

			msn:onEvent(event.build.goalComplete(goal))

			assert.is_true(msn._retired)
			assert.is_equal(Mission.RESULT.SUCCESS, msn._result)
			assert.is_nil(agent:getFact("mission_intel0"))
			assert.is_nil(agent:getFact(TARGETKEY))
			local done = dones(rec)
			assert.is_equal(1, #done)
			assert.is_equal(Mission.RESULT.SUCCESS, done[1].result)
		end)
	end)
end)
