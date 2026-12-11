-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local enum        = require("dcsext.enum")
local exec        = require("dcsext.ai.exec")
local Agent       = require("dct.ai.Agent")
local Registry    = require("dct.ai.Registry")
local WS          = require("dct.ai.WorldState")
local dsensors    = require("dct.ai.sensors")
local dactions    = require("dct.ai.actions")
local dgoals      = require("dct.ai.goals")
local AgentTracker= require("dct.systems.AgentTracker")
local singleton   = require("dcsext.singleton")

-- fake DCS controller recording tasks handed to it
local function mkctrl()
	local ctrl = {
		settasks  = {},
		pushtasks = {},
		options   = {},
	}

	function ctrl:setTask(task)
		self.settasks[#self.settasks + 1] = task
	end

	function ctrl:pushTask(task)
		self.pushtasks[#self.pushtasks + 1] = task
	end

	function ctrl:setOption(id, value)
		self.options[#self.options + 1] = { id = id,
						    value = value, }
	end
	return ctrl
end

-- fake DCS group backed by closures; the DCS stub provides no factories
local function mkgroup(name, owner, units)
	local grp = {
		_name  = name,
		_owner = owner or 2,
		_units = units or {},
	}

	grp._ctrl = mkctrl()

	function grp:getName()
		return grp._name
	end

	function grp:getCoalition()
		return grp._owner
	end

	function grp:getUnits()
		return grp._units
	end

	function grp:getController()
		return grp._ctrl
	end

	function grp:getCategory()
		return Group.Category.AIRPLANE
	end

	function grp:isExist()
		return true
	end
	return grp
end

-- minimal fake aircraft unit; desc carries the DCS attributes the
-- registries gate on
local function mkairunit(name)
	local u = {
		name = name or "u1",
	}

	function u:getName()
		return u.name
	end

	function u:getPlayerName()
		return nil
	end

	function u:getTypeName()
		return "F-16C"
	end

	function u:getPoint()
		return { x = 0, y = 0, z = 0, }
	end

	function u:getFuel()
		return 1.0
	end

	function u:getAmmo()
		return {}
	end

	function u:isAlive()
		return true
	end

	function u:isExist()
		return true
	end

	function u:inAir()
		return false
	end

	function u:getLife()
		return 100
	end

	function u:getLife0()
		return 100
	end

	function u:getDesc()
		return { attributes = { Air = true,
					Airplanes = true, }, }
	end
	return u
end

-- minimal fake ground unit: no Air attribute, so every aircraft-only
-- component skips it
local function mkgroundunit(name)
	local u = mkairunit(name)

	function u:getDesc()
		return { attributes = { ["Ground vehicles"] = true, }, }
	end
	return u
end

local function mkplannedagent(grp)
	local agent = Agent.fromGroup(grp)
	agent:addSensor("Planning")
	agent:addGoal("Idle")
	agent:addAction("Idle")
	agent:setup()
	return agent
end

describe("Agent group management", function()
	local groups_byname
	local orig_getbyname
	local orig_airbases
	local orig_getdescbyname

	before_each(function()
		singleton.resetSingleton("AgentTracker")
		Registry.reset()
		dsensors.register()
		dactions.register()
		dgoals.register()
		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name) return groups_byname[name] end
		orig_airbases = coalition.getAirbases
		coalition.getAirbases = function(--[[side]]) return {} end
		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 2, speedMax0 = 400, speedMax = 400,
				 fuelMassMax = 3000, }
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		coalition.getAirbases = orig_airbases
		Unit.getDescByName = orig_getdescbyname
	end)

	it("creates an Agent from a DCS group", function()
		assert.is_nil(Agent.fromGroup(nil))

		local grp = mkgroup("alpha", 2)
		local agent = Agent.fromGroup(grp)
		assert.are.equal("alpha", agent:getName())
		assert.are.equal(2, agent:getOwner())
		assert.are.same({ alpha = true, }, agent:getDescKey("groups"))
		assert.is_true(agent:isSpawned())
		assert.are.equal(WS.HEALTH.OPERATIONAL,
			agent:WS():get(WS.ID.HEALTH).value)
	end)

	it("adds and removes groups, keys enforce uniqueness", function()
		local agent = Agent("test", 1)

		agent:addGroup(mkgroup("g1", 2))
		agent:addGroup(mkgroup("g2", 2))
		assert.are.same({ g1 = true, g2 = true, },
				agent:getDescKey("groups"))
		agent:removeGroup("g1")
		assert.are.same({ g2 = true, }, agent:getDescKey("groups"))
		agent:removeGroup("missing")
		assert.are.same({ g2 = true, }, agent:getDescKey("groups"))
	end)

	it("freezes the tracked group set after setup", function()
		local agent = Agent("test", 2)
		agent:addGroup(mkgroup("g1", 2))
		agent:setup()

		-- removal is bookkeeping, still allowed after setup
		agent:removeGroup("g1")
		assert.is_nil(agent:getDescKey("groups")["g1"])

		assert.has_error(function()
			agent:addGroup(mkgroup("g2", 2))
		end)
	end)

	it("iterates groups resolving names fresh in sorted order", function()
		local agent = Agent("test", 2)
		local grp2 = mkgroup("g2", 2)
		local grp1 = mkgroup("g1", 2)
		local grp3 = mkgroup("g3", 2)
		groups_byname["g1"] = grp1
		groups_byname["g2"] = grp2
		groups_byname["g3"] = grp3
		-- added out of order to check stable traversal
		agent:addGroup(grp2)
		agent:addGroup(grp1)
		agent:addGroup(grp3)

		local seen = {}
		for _, grp in agent:iterateGroups() do
			seen[#seen + 1] = grp:getName()
		end
		assert.are.same({ "g1", "g2", "g3" }, seen)

		-- names that no longer resolve are skipped silently
		groups_byname["g2"] = nil
		seen = {}
		for _, grp in agent:iterateGroups() do
			seen[#seen + 1] = grp:getName()
		end
		assert.are.same({ "g1", "g3" }, seen)

		seen = {}
		for _, grp in agent:iterateGroups(function(g)
			return g:getName() == "g2"
		end) do
			seen[#seen + 1] = grp:getName()
		end
		assert.are.same({}, seen)
	end)

	it("applies tasks to groups with live controllers", function()
		local grp = mkgroup("g1", 2)
		groups_byname["g1"] = grp
		local agent = Agent.fromGroup(grp)

		local tasktbl = {
			exec.wrapTask(exec.createTaskTbl("mission", {}),
				      enum.TASKTYPE.TASK),
		}

		agent:doTasksForeachGroup(tasktbl, false)
		assert.are.equal(1, #grp._ctrl.settasks)
		assert.are.equal("mission", grp._ctrl.settasks[1].id)
		assert.are.equal(0, #grp._ctrl.pushtasks)

		agent:doTasksForeachGroup(tasktbl, true)
		assert.are.equal(1, #grp._ctrl.pushtasks)

		-- groups that no longer exist are skipped silently
		local dead = mkgroup("g2", 2)
		groups_byname["g2"] = dead
		agent:addGroup(dead)

		agent:doTasksForeachGroup(tasktbl, false)
		local before = #dead._ctrl.settasks
		groups_byname["g2"] = nil
		agent:doTasksForeachGroup(tasktbl, false)
		assert.are.equal(before, #dead._ctrl.settasks)
	end)

	it("iterates units of live groups", function()
		local grp = mkgroup("g1", 2, { { name = "u1", },
					       { name = "u2", }, })
		groups_byname["g1"] = grp
		local agent = Agent.fromGroup(grp)

		local seen = {}
		for _, unit in agent:iterateUnits() do
			seen[#seen + 1] = unit.name
		end
		assert.are.same({ "u1", "u2" }, seen)

		groups_byname["g1"] = nil
		seen = {}
		for _, unit in agent:iterateUnits() do
			seen[#seen + 1] = unit.name
		end
		assert.are.same({}, seen)
	end)

	it("adopts a plan for the idle goal", function()
		local grp = mkgroup("alpha", 2)
		local agent = mkplannedagent(grp)

		dcsem.setTime(0)
		agent:update()

		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(dgoals.Idle))
		assert.is_true(plan.actionq:peekhead():isa(dactions.Idle))
		assert.is_true(agent:WS():get(WS.ID.IDLE).value)
	end)

	it("keeps the plan until the timer expires", function()
		local grp = mkgroup("alpha", 2)
		local agent = mkplannedagent(grp)

		dcsem.setTime(0)
		agent:update()
		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		local sensor = agent._sensors[1]

		-- timer not expired, no re-score, same plan object; no
		-- scoring pass ran so later sensors still get their tick
		dcsem.setTime(100)
		assert.is_false(sensor:update())
		assert.is_true(plan == agent:getPlan())

		-- timer expired, goals re-scored, idle goal still best so the
		-- plan is kept; a scoring pass ran so the sensor reports the
		-- tick as busy and the timer is reset
		dcsem.setTime(200)
		assert.is_true(sensor:update())
		assert.is_true(plan == agent:getPlan())
		assert.is_true(sensor._timer:remain() > 0)
	end)

	it("destroys the Agent without notifying listeners", function()
		local grp = mkgroup("alpha", 2)
		local agent = mkplannedagent(grp)

		dcsem.setTime(0)
		agent:update()
		assert.is_not_nil(agent:getPlan())

		agent:destroy()
		assert.is_true(agent:isDead())
		assert.are.equal(0, #agent._sensors)
		assert.are.equal(0, #agent:goals())
		assert.is_false(agent:hasFact(function() return true end))
		assert.are.equal(0, #agent._actions)
		assert.is_nil(agent:getPlan())

		agent:update()
		assert.is_nil(agent:getPlan())
	end)

	it("builds a composed agent via the tracker", function()
		local tracker = AgentTracker(2)
		local u1 = mkairunit()
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp

		local agent = tracker:buildAgent(grp)
		assert.is_not_nil(agent)
		assert.is_true(agent._setup)
		local sensornames = {}
		for _, sensor in ipairs(agent._sensors) do
			sensornames[sensor.__clsname] = true
		end
		assert.is_true(sensornames.Planning)
		assert.is_true(sensornames.Aircraft)
		assert.is_true(sensornames.FlightPath)
		assert.is_true(agent:goals()[1]:isa(dgoals.Idle))
		local actionnames = {}
		for _, action in ipairs(agent._actions) do
			actionnames[action.__clsname] = true
		end
		assert.is_true(actionnames.Idle)
		assert.is_true(actionnames.FlytoNode)
		assert.is_nil(actionnames.InAir)
		assert.is_nil(tracker:buildAgent(nil))
	end)

	it("keeps the FlightPath sensor off ground agents", function()
		-- the registry's appliesTo backs the tracker guard; both
		-- keep the route sensor air-only
		local entry = Registry.resolve(Registry.KIND.SENSOR,
					       "FlightPath")
		assert.is_not_nil(entry)
		assert.is_false(entry.appliesTo({}))
		assert.is_false(entry.appliesTo({ attributes = {}, }))
		assert.is_true(entry.appliesTo(
			{ attributes = { Air = true, }, }))

		local tracker = AgentTracker(2)
		local grp = mkgroup("bravo", 2, { mkgroundunit(), })
		groups_byname["bravo"] = grp

		local agent = tracker:buildAgent(grp)
		assert.is_not_nil(agent)
		assert.is_true(agent._setup)
		local sensornames = {}
		for _, sensor in ipairs(agent._sensors) do
			sensornames[sensor.__clsname] = true
		end
		assert.is_nil(sensornames.FlightPath)
		assert.is_nil(sensornames.Aircraft)
		assert.is_true(sensornames.Planning)
	end)
end)
