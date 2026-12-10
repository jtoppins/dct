-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local class         = require("dcsext.class")
local Fact          = require("dct.interfaces.Fact")
local Goal          = require("dct.interfaces.Goal")
local WS            = require("dct.ai.WorldState")
local Agent         = require("dct.ai.Agent")
local event         = require("dct.event")
local Mission       = require("dct.missions.Mission")
local TargetStore   = require("dct.systems.TargetStore")
local MissionStore  = require("dct.systems.MissionStore")
local CharacterFact = require("dct.objects.CharacterFact")

-- minimal Goal subclass; the store dispatches on goal identity, so
-- the concrete class only needs the Goal worldstate contract
local TestGoal = class("TestGoal", Goal)

function TestGoal:__init(desired, priority)
	Goal.__init(self, desired, priority)
end

-- an unsatisfied goal: no fixture agent ever reaches IDLE true, so
-- goals only advance through explicit goalComplete events
local function mkgoal()
	local desired = WS.createAll()
	desired:get(WS.ID.IDLE).value = true
	return TestGoal(desired, 1)
end

-- single-target store; callers get the key back from the stored
-- fact so no test pins the fact's key composition
local function mktargetstore()
	local store = TargetStore()
	local fact = CharacterFact("tgt1", Fact.OBJKIND.STATIC, 1, "SAM")
	store:add(fact)
	return store, fact:getKey()
end

local function mkagent(name)
	return Agent(name, 2)
end

local function setairborne(agent)
	agent:WS():get(WS.ID.INAIR).value = true
end

-- record every event the mission posts; the Observable keys its
-- observers weakly, so the record table doubles as the observer
-- handle
local function mkrecorder(rec)
	return function(_, ev)
		rec.events[#rec.events + 1] = ev
	end
end

describe("dct.systems.TargetStore", function()
	it("round-trips facts through add and get", function()
		local store = TargetStore()
		local f1 = CharacterFact("tgt1", Fact.OBJKIND.STATIC, 1,
					 "SAM")
		local f2 = CharacterFact("tgt2", Fact.OBJKIND.STATIC, 1,
					 "AAA")

		store:add(f1)
		store:add(f2)

		assert.are.equal(f1, store:get(f1:getKey()))
		assert.are.equal(f2, store:get(f2:getKey()))
	end)

	it("returns nil for an unknown key", function()
		local store, key = mktargetstore()

		assert.is_not_nil(store:get(key))
		assert.is_nil(store:get("nope"))
	end)

	it("removes facts by key and by fact object", function()
		local store, key = mktargetstore()
		local f2 = CharacterFact("tgt2", Fact.OBJKIND.STATIC, 1,
					 "AAA")
		store:add(f2)

		store:remove(key)
		assert.is_nil(store:get(key))
		assert.is_not_nil(store:get(f2:getKey()))

		store:remove(f2)
		assert.is_nil(store:get(f2:getKey()))

		-- removing an absent key is a no-op
		store:remove("nope")
		assert.is_nil(store:get(f2:getKey()))
	end)

	it("iterates every fact and is empty after removals",
	function()
		local store, key = mktargetstore()
		local f2 = CharacterFact("tgt2", Fact.OBJKIND.STATIC, 1,
					 "AAA")
		local f3 = CharacterFact("tgt3", Fact.OBJKIND.STATIC, 1,
					 "AAA")
		store:add(f2)
		store:add(f3)

		local seen = {}
		local count = 0
		for k, fact in store:iterate() do
			seen[k] = fact
			count = count + 1
		end
		assert.are.equal(3, count)
		assert.is_not_nil(seen[key])
		assert.are.equal(f2, seen[f2:getKey()])
		assert.are.equal(f3, seen[f3:getKey()])

		store:remove(key)
		store:remove(f2)
		store:remove(f3)

		local rest = 0
		for _ in store:iterate() do
			rest = rest + 1
		end
		assert.are.equal(0, rest)
	end)
end)

describe("dct.systems.MissionStore", function()
	local tstore
	local tkey

	before_each(function()
		tstore, tkey = mktargetstore()
	end)

	it("adds, gets, and removes missions by id and instance",
	function()
		local store = MissionStore()
		local m1 = Mission(1, tkey, {}, tstore)
		local m2 = Mission(2, tkey, {}, tstore)

		store:add(m1)
		store:add(m2)
		assert.are.equal(m1, store:get(1))
		assert.are.equal(m2, store:get(2))
		assert.is_nil(store:get(3))

		store:remove(1)
		assert.is_nil(store:get(1))
		assert.are.equal(m2, store:get(2))

		store:remove(m2)
		assert.is_nil(store:get(2))
	end)

	it("detaches its observer when a mission is removed",
	function()
		local store = MissionStore()
		local msn = Mission(1, tkey, {}, tstore)

		store:add(msn)
		assert.is_not_nil(msn._observers[store])

		store:remove(1)
		assert.is_nil(msn._observers[store])
	end)

	it("skips retired missions on add", function()
		local store = MissionStore()
		local dead = Mission(1, tkey, {}, tstore)
		local live = Mission(2, tkey, {}, tstore)

		dead:abort()
		assert.is_true(dead._retired)

		store:add(dead)
		store:add(live)
		assert.is_nil(store:get(1))
		assert.are.equal(live, store:get(2))
	end)

	it("fans update out to every stored mission", function()
		local store = MissionStore()
		local m1 = Mission(1, tkey, { timeout = 100, }, tstore)
		local m2 = Mission(2, tkey, { timeout = 100, }, tstore)
		local a1 = mkagent("a1")
		local a2 = mkagent("a2")
		local rec = { events = {}, }
		local recorder = mkrecorder(rec)

		setairborne(a1)
		setairborne(a2)
		m1:assign(a1)
		m2:assign(a2)
		m1:addObserver(recorder, rec, "rec")
		m2:addObserver(recorder, rec, "rec")
		store:add(m1)
		store:add(m2)

		-- the first pass arms both deadlines and keeps both
		-- missions tracked
		store:update(0)
		assert.are.equal(m1, store:get(1))
		assert.are.equal(m2, store:get(2))
		assert.is_true(m1._armed)
		assert.is_true(m2._armed)

		-- the deadline elapses: both time out and drop out of
		-- the store through their missionDone observers
		store:update(100)
		assert.is_nil(store:get(1))
		assert.is_nil(store:get(2))
		assert.are.equal(2, #rec.events)
		for _, ev in ipairs(rec.events) do
			assert.are.equal(event.ID.DCT_EVENT_MISSION_DONE,
					ev.id)
			assert.are.equal(Mission.RESULT.TIMEOUT, ev.result)
		end
	end)

	it("dispatches goal completion only to the matching mission",
	function()
		local store = MissionStore()
		local m1 = Mission(1, tkey, {}, tstore)
		local m2 = Mission(2, tkey, {}, tstore)
		local g1 = mkgoal()
		local g1b = mkgoal()
		local g2 = mkgoal()
		m1._goals = { g1, g1b, }
		m2._goals = { g2, }
		store:add(m1)
		store:add(m2)

		-- a goal no mission owns changes nothing
		store:onEvent(event.build.goalComplete(mkgoal()))
		assert.are.equal(g1, m1:goal())
		assert.are.equal(g2, m2:goal())

		-- only the mission currently on g1 advances
		store:onEvent(event.build.goalComplete(g1))
		assert.are.equal(g1b, m1:goal())
		assert.are.equal(g2, m2:goal())
		assert.are.equal(m1, store:get(1))
		assert.are.equal(m2, store:get(2))
	end)

	it("drops a mission when goal completion retires it",
	function()
		local store = MissionStore()
		local msn = Mission(1, tkey, {}, tstore)
		local g = mkgoal()
		local rec = { events = {}, }
		msn._goals = { g, }
		msn:addObserver(mkrecorder(rec), rec, "rec")
		store:add(msn)

		store:onEvent(event.build.goalComplete(g))

		assert.is_nil(store:get(1))
		assert.are.equal(1, #rec.events)
		assert.are.equal(event.ID.DCT_EVENT_MISSION_DONE,
				rec.events[1].id)
		assert.are.equal(Mission.RESULT.SUCCESS,
				rec.events[1].result)
	end)

	it("drops a mission when it aborts", function()
		local store = MissionStore()
		local msn = Mission(1, tkey, {}, tstore)
		local rec = { events = {}, }
		msn:addObserver(mkrecorder(rec), rec, "rec")
		store:add(msn)
		assert.are.equal(msn, store:get(1))

		msn:abort()

		assert.is_nil(store:get(1))
		assert.are.equal(1, #rec.events)
		assert.are.equal(Mission.RESULT.ABORT, rec.events[1].result)
	end)

	describe("world event bus registration", function()
		local addstub
		local remstub

		before_each(function()
			addstub = stub(world, "addEventHandler")
			remstub = stub(world, "removeEventHandler")
		end)

		after_each(function()
			addstub:revert()
			remstub:revert()
		end)

		it("delegates register and unregister to the world bus",
		function()
			local store = MissionStore()

			store:register()
			assert.are.equal(1, #addstub.calls)
			assert.are.equal(store, addstub.calls[1].refs[1])

			store:unregister()
			assert.are.equal(1, #remstub.calls)
			assert.are.equal(store, remstub.calls[1].refs[1])
		end)
	end)
end)
