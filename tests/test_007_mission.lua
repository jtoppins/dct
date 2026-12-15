-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local Fact          = require("dct.interfaces.Fact")
local CharacterFact = require("dct.objects.CharacterFact")
local ThreatFact    = require("dct.objects.ThreatFact")
local Goal          = require("dct.interfaces.Goal")
local Mission       = require("dct.missions.Mission")
local TargetStore   = require("dct.systems.TargetStore")
local Agent         = require("dct.ai.Agent")
local WS            = require("dct.ai.WorldState")
local event         = require("dct.event")
local class         = require("dcsext.class")

local TARGETKEY = "Static.tgt1"

-- minimal Goal subclass: the desired state demands an idle agent and
-- no assigned agent is idle (assign() replans, clearing IDLE), so a
-- mission goal stays unsatisfied until a goal-complete event arrives
local TestGoal = class("TestGoal", Goal)

function TestGoal:__init(desired, priority)
	Goal.__init(self, desired, priority)
end

local function mkgoal()
	local desired = WS.createAll()
	desired:get(WS.ID.IDLE).value = true
	return TestGoal(desired, 1)
end

local function mkfact(name)
	return CharacterFact(name, Fact.OBJKIND.STATIC, 1, "SAM")
end

-- assert the agent holds a private snapshot of `src` under the
-- fact's own key: a distinct table carrying the same identity
-- (mission facts are per-agent copies, not shared objects)
local function assertsnap(agent, src)
	local copy = agent:getFact(src:getKey())
	assert.is_not_nil(copy)
	assert.is_true(copy ~= src)
	assert.are.equal(src:getKey(), copy:getKey())
end

local function mkstore(fact)
	local store = TargetStore()
	store:add(fact)
	return store
end

-- a mission over a fresh store holding `fact` (default target
-- "tgt1"); the default policy arms a 60 s timeout
local function mkmission(id, policy, fact)
	fact = fact or mkfact("tgt1")
	return Mission(id, fact:getKey(), policy or { timeout = 60, },
		       mkstore(fact))
end

local function mkagent(name)
	return Agent(name or "a1", 2)
end

local function setinair(agent, val)
	agent:WS():get(WS.ID.INAIR).value = val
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

-- does the agent carry a GoalFact pointing at `goal`?
local function hasgoal(agent, goal)
	for _, g in ipairs(agent:goals()) do
		if g == goal then
			return true
		end
	end
	return false
end

describe("dct.missions.Mission", function()
	describe("contract", function()
		it("resolves its target and exposes identity accessors",
		function()
			local fact = mkfact("tgt1")
			local policy = { timeout = 60, }
			local msn = mkmission(42, policy, fact)

			assert.are.equal(42, msn:getID())
			-- 42 = 0132 base 5, zero padded to 4 digits
			assert.are.equal("0132", msn:getCode())
			assert.are.equal("Mission", msn:getType())
			assert.are.equal(TARGETKEY, msn:getTargetKey())
			assert.are.equal(fact, msn:getTarget())
			assert.are.equal(policy, msn:getPolicy())

			local newpolicy = { timeout = 5, }
			msn:setPolicy(newpolicy)
			assert.are.equal(newpolicy, msn:getPolicy())

			-- result codes are the public contract every
			-- missionDone consumer switches on
			assert.are.equal(0, Mission.RESULT.ABORT)
			assert.are.equal(1, Mission.RESULT.TIMEOUT)
			assert.are.equal(2, Mission.RESULT.SUCCESS)
		end)

		it("rejects a target key the store cannot resolve",
		function()
			local store = mkstore(mkfact("tgt1"))
			assert.has_error(function()
				Mission(1, "Static.missing",
					{ timeout = 60, }, store)
			end)
		end)

		it("assigns an agent, injecting facts and the goal",
		function()
			local fact = mkfact("tgt1")
			local msn = mkmission(1, nil, fact)
			local g1 = mkgoal()
			msn._goals = { g1, }
			local agent = mkagent("a1")
			local rec = observe(msn)

			msn:assign(agent)

			assert.is_true(msn:isMember(agent))
			local seen = {}
			for name, order in msn:iterateAssigned() do
				seen[name] = order
			end
			assert.are.same({ a1 = 1, }, seen)
			-- the injected target is the agent's private
			-- snapshot, not the mission's fact table
			assertsnap(agent, fact)
			assert.is_true(hasgoal(agent, g1))
			assert.are.equal(g1, msn:goal())
			-- the join notification reached the observer
			assert.are.equal(event.ID.DCT_EVENT_MISSION_JOIN,
					 rec[1].id)
			assert.are.equal(agent, rec[1].member)
			assert.are.same({}, dones(rec))

			-- assigning the same agent again is a no-op
			msn:assign(agent)
			assert.are.equal(1, #rec)
			local cnt = 0
			for _ in msn:iterateAssigned() do
				cnt = cnt + 1
			end
			assert.are.equal(1, cnt)
		end)

		it("aborts and clears facts when the last agent leaves",
		function()
			local msn = mkmission(1)
			local g1 = mkgoal()
			msn._goals = { g1, }
			local a1 = mkagent("a1")
			local a2 = mkagent("a2")
			local rec = observe(msn)
			msn:assign(a1)
			msn:assign(a2)

			-- one agent leaves: the mission keeps running and
			-- only that agent loses the injected facts
			msn:remove(a1)
			assert.is_false(msn:isMember(a1))
			assert.is_nil(a1:getFact(TARGETKEY))
			assert.is_false(hasgoal(a1, g1))
			assert.is_false(msn._retired)
			assert.are.same({}, dones(rec))

			-- the last agent leaves: abort retires the mission
			msn:remove(a2)
			assert.is_false(msn:isMember(a2))
			assert.is_nil(a2:getFact(TARGETKEY))
			assert.is_false(hasgoal(a2, g1))
			local d = dones(rec)
			assert.are.equal(1, #d)
			assert.are.equal(Mission.RESULT.ABORT, d[1].result)
			assert.are.equal(msn, d[1].initiator)
		end)

		it("advances the goal queue on goal-complete events",
		function()
			local msn = mkmission(1)
			local g1 = mkgoal()
			local g2 = mkgoal()
			msn._goals = { g1, g2, }
			local agent = mkagent("a1")
			local rec = observe(msn)
			msn:assign(agent)

			-- a completion for a goal that is not current is
			-- ignored
			msn:onEvent(event.build.goalComplete(g2))
			assert.are.equal(g1, msn:goal())
			assert.is_true(hasgoal(agent, g1))

			msn:onEvent(event.build.goalComplete(g1))
			assert.are.equal(g2, msn:goal())
			assert.is_false(hasgoal(agent, g1))
			assert.is_true(hasgoal(agent, g2))
			-- one goal remains, so the mission is still live
			assert.are.same({}, dones(rec))
		end)

		it("retires with SUCCESS when the last goal completes",
		function()
			local msn = mkmission(1)
			local g1 = mkgoal()
			msn._goals = { g1, }
			local agent = mkagent("a1")
			local rec = observe(msn)
			msn:assign(agent)

			msn:onEvent(event.build.goalComplete(g1))

			assert.is_true(msn._retired)
			local d = dones(rec)
			assert.are.equal(1, #d)
			assert.are.equal(Mission.RESULT.SUCCESS, d[1].result)
			assert.are.equal(msn, d[1].initiator)
			-- retirement strips the mission facts and goal
			assert.is_nil(agent:getFact(TARGETKEY))
			assert.is_false(hasgoal(agent, g1))
		end)

		it("arms on an airborne agent and times out at the deadline",
		function()
			local msn = mkmission(1, { timeout = 60, })
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")
			local rec = observe(msn)
			msn:assign(agent)

			-- grounded: the mission never arms, so no deadline
			-- exists and elapsed time cannot retire it
			msn:update(100)
			assert.is_false(msn._armed)
			assert.is_nil(msn._deadline)
			msn:update(10000)
			assert.is_false(msn._retired)

			-- airborne: armed at the first update with
			-- deadline = time + policy.timeout
			setinair(agent, true)
			msn:update(10000)
			assert.is_true(msn._armed)
			assert.are.equal(10060, msn._deadline)
			msn:update(10059)
			assert.is_false(msn._retired)
			msn:update(10060)
			assert.is_true(msn._retired)
			local d = dones(rec)
			assert.are.equal(1, #d)
			assert.are.equal(Mission.RESULT.TIMEOUT, d[1].result)
		end)

		it("never times out on a non-numeric policy timeout",
		function()
			local msn = mkmission(1,
				{ timeout = "soon", })
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")
			local rec = observe(msn)
			msn:assign(agent)

			-- arming happens, but without a numeric timeout
			-- no deadline is set
			setinair(agent, true)
			msn:update(0)
			assert.is_true(msn._armed)
			assert.is_nil(msn._deadline)
			msn:update(1000000)
			assert.is_false(msn._retired)
			assert.are.same({}, dones(rec))
		end)

		it("ignores assignment after retirement", function()
			local msn = mkmission(1)
			msn._goals = { mkgoal(), }
			local a1 = mkagent("a1")
			local rec = observe(msn)
			msn:assign(a1)
			msn:abort()
			assert.is_true(msn._retired)
			assert.are.equal(2, #rec)

			local a2 = mkagent("a2")
			msn:assign(a2)
			assert.is_false(msn:isMember(a2))
			assert.is_nil(a2:getFact(TARGETKEY))
			assert.are.equal(2, #rec)
		end)

		it("does not re-strip an agent removed after retirement",
		function()
			local msn = mkmission(1)
			msn._goals = { mkgoal(), }
			local a1 = mkagent("a1")
			msn:assign(a1)
			msn:abort()
			assert.is_true(msn._retired)

			-- retire() already stripped and replanned the agent;
			-- removal after retirement must not touch it again
			-- (another mission may have injected its own facts)
			local df = stub(a1, "deleteFacts")
			local rp = stub(a1, "replan")
			msn:remove(a1)

			assert.are.equal(0, #df.calls)
			assert.are.equal(0, #rp.calls)
			assert.is_false(msn:isMember(a1))
			assert.is_nil(msn._agentGoalKeys["a1"])
		end)
	end)

	describe("fact injection and cleanup", function()
		it("injects the target then intel under their own keys",
		function()
			local msn = mkmission(1)
			local f1 = mkfact("i1")
			local f2 = mkfact("i2")
			msn:addIntelFact(f1)
			msn:addIntelFact(f2)
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")

			msn:assign(agent)

			-- every fact lands under its own global identity
			-- as the agent's private snapshot
			assertsnap(agent, msn:getTarget())
			assertsnap(agent, f1)
			assertsnap(agent, f2)
		end)

		it("replaces the intel list through setIntelFacts",
		function()
			local msn = mkmission(1)
			local old1 = mkfact("old1")
			local old2 = mkfact("old2")
			msn:addIntelFact(old1)
			msn:addIntelFact(old2)
			local new1 = mkfact("new1")
			local new2 = mkfact("new2")
			msn:setIntelFacts({ new1, new2, })
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")

			msn:assign(agent)

			assertsnap(agent, new1)
			assert.is_not_nil(agent:getFact(new2:getKey()))
			-- the replaced facts are not injected
			assert.is_nil(agent:getFact(old1:getKey()))
			assert.is_nil(agent:getFact(old2:getKey()))

			-- a non-table clears the list entirely
			msn:setIntelFacts(nil)
			local bare = mkagent("a2")
			msn:assign(bare)
			assert.is_not_nil(bare:getFact(TARGETKEY))
			assert.is_nil(bare:getFact(new1:getKey()))
		end)

		it("deletes only mission-injected facts on removal",
		function()
			local msn = mkmission(1)
			local intel = mkfact("i1")
			msn:addIntelFact(intel)
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")
			-- an agent-owned fact under a non-mission key,
			-- seeded before the mission ever sees the agent
			local own = CharacterFact("own", Fact.OBJKIND.AGENT,
						  1, "F-16")
			agent:setFact("ownkey", own)
			msn:assign(agent)

			assert.is_not_nil(agent:getFact(TARGETKEY))
			assert.is_not_nil(agent:getFact(intel:getKey()))

			msn:remove(agent)

			assert.is_nil(agent:getFact(TARGETKEY))
			assert.is_nil(agent:getFact(intel:getKey()))
			assert.are.equal(own, agent:getFact("ownkey"))
		end)

		it("keeps the agent's copy on re-injection", function()
			local msn = mkmission(1)
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")
			msn:assign(agent)

			local first = agent:getFact(TARGETKEY)
			assert.is_not_nil(first)
			-- a mark and a sensor refinement land on the
			-- agent's copy
			agent:markPath(TARGETKEY, Fact.PATH.ONCE)
			first:setPosition({ x = 1, y = 2, z = 3, }, 0.5)
			agent:touchFact(TARGETKEY)
			local gen = agent:getFactGen()

			msn:copyFacts(agent)

			-- first-inject-wins: the same table survives, the
			-- mark and refinement with it, and re-injection
			-- does not churn the generation
			assert.are.equal(first, agent:getFact(TARGETKEY))
			assert.are.equal(Fact.PATH.ONCE,
				first:getPathNeeded())
			local pos, conf = first:getPosition()
			assert.are.equal(1, pos.x)
			assert.are.equal(0.5, conf)
			assert.are.equal(gen, agent:getFactGen())
			-- the refinement never leaked back to the mission's
			-- own fact (the clobber the snapshot kills)
			assert.is_nil(msn:getTarget():getPosition())
		end)

		it("gives two assigned agents independent fact copies",
		function()
			local msn = mkmission(1)
			msn._goals = { mkgoal(), }
			local a1 = mkagent("a1")
			local a2 = mkagent("a2")
			msn:assign(a1)
			msn:assign(a2)

			local f1 = a1:getFact(TARGETKEY)
			local f2 = a2:getFact(TARGETKEY)
			assert.is_not_nil(f1)
			assert.is_not_nil(f2)
			-- different tables under the same key, neither
			-- shared with the mission's own fact
			assert.is_true(f1 ~= f2)
			assert.is_true(f1 ~= msn:getTarget())
			assert.is_true(f2 ~= msn:getTarget())

			-- marks and routes on one agent's copy never
			-- appear on the other's
			local before = f2:getPathNeeded()
			a1:markPath(TARGETKEY, Fact.PATH.ONCE)
			f1:setPath({ origin = { x = 0, y = 0, z = 0, },
				points = {}, })
			assert.are.equal(Fact.PATH.ONCE, f1:getPathNeeded())
			assert.is_not_nil(f1:getPath())
			assert.are.equal(before, f2:getPathNeeded())
			assert.is_nil(f2:getPath())
		end)

		it("marks only the target copy CONTINUOUS at assign",
		function()
			local msn = mkmission(1)
			local intel = mkfact("i1")
			msn:addIntelFact(intel)
			msn._goals = { mkgoal(), }
			local agent = mkagent("a1")
			msn:assign(agent)

			-- the target clone is marked through the agent's
			-- accessor: a route is owed for this agent
			local target = agent:getFact(TARGETKEY)
			assert.is_not_nil(target)
			assert.are.equal(Fact.PATH.CONTINUOUS,
				target:getPathNeeded())
			-- the intel copy copyFacts injects stays unmarked:
			-- only the target is pathed, keeping the bound honest
			local intelcopy = agent:getFact(intel:getKey())
			assert.is_not_nil(intelcopy)
			assert.are.equal(Fact.PATH.OFF,
				intelcopy:getPathNeeded())
			-- the mark lives on the agent's copy; the mission's
			-- own fact is untouched
			assert.are.equal(Fact.PATH.OFF,
				msn:getTarget():getPathNeeded())
			assert.is_nil(target:getPath())
		end)

		it("copies fact fields into an unmarked, pathless snapshot",
		function()
			local fact = mkfact("tgt1")
			fact:setPosition({ x = 100, y = 200, z = 300, }, 0.75)
			fact:setWeapontype(32)
			fact:setRadiofreq(243000000)

			local copy = fact:copy()

			-- a distinct table carrying the same identity and
			-- thin fields
			assert.is_true(copy ~= fact)
			assert.are.equal(fact:getKey(), copy:getKey())
			assert.are.equal(fact:getType(), copy:getType())
			local name, importance = copy:getObjectName()
			assert.are.equal("tgt1", name)
			assert.are.equal(1, importance)
			assert.are.equal("SAM", copy:getObjType())
			assert.are.equal(32, copy:getWeapontype())
			assert.are.equal(243000000, copy:getRadiofreq())
			local pos, conf = copy:getPosition()
			assert.are.equal(100, pos.x)
			assert.are.equal(200, pos.y)
			assert.are.equal(300, pos.z)
			assert.are.equal(0.75, conf)
			-- a fresh snapshot starts unmarked with no route
			assert.are.equal(Fact.PATH.OFF, copy:getPathNeeded())
			assert.is_nil(copy:getPath())
			-- class metadata does not ride along
			assert.is_nil(copy.TYPES)
			assert.is_nil(copy.PATH)

			-- subclass extras (ThreatFact radius, owner and
			-- position) are carried too
			local threat = ThreatFact("SAM-1", Fact.OBJKIND.GROUP,
				1, "SAM SR", { x = 1, y = 0, z = 2, }, 3000, 1)
			local tcopy = threat:copy()
			assert.is_true(tcopy ~= threat)
			assert.are.equal(threat:getKey(), tcopy:getKey())
			assert.are.equal(3000, tcopy:getRadius())
			assert.are.equal(1, tcopy:getOwner())
			local tpos = tcopy:getPosition()
			assert.are.equal(1, tpos.x)
			assert.are.equal(2, tpos.z)
			assert.are.equal(Fact.PATH.OFF, tcopy:getPathNeeded())
			assert.is_nil(tcopy:getPath())
		end)
	end)

	describe("children", function()
		it("addChild links the missions in both directions",
		function()
			local parent = mkmission(1)
			local child = mkmission(2)

			parent:addChild(child)

			assert.are.equal(parent, child:getParent())
			local seen = {}
			for msn in parent:iterateChildren() do
				seen[msn] = true
			end
			assert.is_true(seen[child])

			assert.has_error(function()
				parent:addChild(nil)
			end)
		end)

		it("removeChild clears the linkage", function()
			local parent = mkmission(1)
			local child = mkmission(2)
			parent:addChild(child)

			parent:removeChild(child)

			assert.is_nil(child:getParent())
			local seen = {}
			for msn in parent:iterateChildren() do
				seen[msn] = true
			end
			assert.are.same({}, seen)
		end)

		it("propagates update to child missions", function()
			local parent = mkmission(1, { timeout = 300, })
			local child = mkmission(2, { timeout = 60, })
			local agent = mkagent("c1")
			child._goals = { mkgoal(), }
			child:assign(agent)
			setinair(agent, true)
			parent:addChild(child)

			-- the parent has no agents of its own, so it never
			-- arms; the tick still reaches the child, which
			-- arms from its own airborne agent
			parent:update(1000)
			assert.is_false(parent._armed)
			assert.is_false(parent._retired)
			assert.is_true(child._armed)
			assert.are.equal(1060, child._deadline)
		end)
	end)
end)
