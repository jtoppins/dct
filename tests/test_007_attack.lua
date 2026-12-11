-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local Fact   = require("dct.interfaces.Fact")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local vector = require("dcsext.vector")
local Agent  = require("dct.ai.Agent")
local Registry = require("dct.ai.Registry")
local dactions = require("dct.ai.actions")
local dgoals   = require("dct.ai.goals")
local dsensors = require("dct.ai.sensors")
local Action   = require("dct.interfaces.Action")
local CharacterFact = require("dct.objects.CharacterFact")
local ValueFact     = require("dct.objects.ValueFact")
local Waypoint = require("dcsext.ai.Waypoint")
local dcsunit  = require("dcsext.world").unit
local utils    = require("dct.ai.utils")
local singleton = require("dcsext.singleton")
local AgentTracker = require("dct.systems.AgentTracker")

-- DCS's atmosphere API is an empty stub in the test environment, so
-- the flight-profile pricing has nothing to convert from. Supply a
-- calm column at the reference pressure and density the CAS->TAS
-- math is defined against (the same constants dcsext's world module
-- uses), so reachability pricing stays readable.
local R_GAS = 287.05 -- specific gas constant, J/(kg*K), as dcsext
local RHO0  = 1.225  -- reference density, kg/m^3
local P0    = 101325 -- reference pressure, Pa
local T0    = P0/(RHO0*R_GAS)

local function calm_wind(--[[vec3]])
	return { x = 0, y = 0, z = 0, }
end

local function reference_air(--[[vec3]])
	return T0, P0
end

local orig_getwind
local orig_getair

before_each(function()
	orig_getwind = atmosphere.getWind
	orig_getair = atmosphere.getTemperatureAndPressure
	atmosphere.getWind = calm_wind
	atmosphere.getTemperatureAndPressure = reference_air
end)

after_each(function()
	atmosphere.getWind = orig_getwind
	atmosphere.getTemperatureAndPressure = orig_getair
end)

-- fake DCS controller recording tasks and commands handed to it
local function mkctrl()
	local ctrl = {
		settasks  = {},
		pushtasks = {},
		setcmds   = {},
		options   = {},
	}

	function ctrl:setTask(task)
		ctrl.settasks[#ctrl.settasks + 1] = task
	end

	function ctrl:pushTask(task)
		ctrl.pushtasks[#ctrl.pushtasks + 1] = task
	end

	function ctrl:setCommand(task)
		ctrl.setcmds[#ctrl.setcmds + 1] = task
	end

	function ctrl:setOption(id, value)
		ctrl.options[#ctrl.options + 1] = { id = id,
						    value = value, }
	end
	return ctrl
end

-- fake DCS unit; optional fields come in the opts table
local function mkunit(name, opts)
	opts = opts or {}
	local u = {
		name   = name,
		_fuel  = opts.fuel or 1.0,
		_inair = opts.inair or false,
		_exist = opts.exist ~= false,
		_life  = opts.life or 100,
		_life0 = opts.life0 or 100,
		_pos   = { x = opts.x or 0, y = opts.y or 0,
		  z = opts.z or 0, },
		_desc  = opts.desc or
			 { attributes = { Air = true,
					  Airplanes = true, }, },
	}

	function u:getName()
		return u.name
	end

	function u:getTypeName()
		return opts.type or "F-16C"
	end

	function u:getDesc()
		return u._desc
	end

		-- the position is mutable so tests can fly the agent to
		-- the strike geometry's anchor points
		function u:getPoint()
			return u._pos
		end

	function u:isExist()
		return u._exist
	end

	function u:getLife()
		return u._life
	end

	function u:getLife0()
		return u._life0
	end

	function u:getAmmo()
		return opts.ammo or {}
	end

	function u:getID()
		return opts.id or 5
	end
	return u
end

-- fake DCS group backed by closures; the DCS stub provides no
-- factories
local function mkgroup(name, owner, units)
	local grp = {
		_name  = name,
		_owner = owner or 2,
		_units = units or {},
		_ctrl  = mkctrl(),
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

	function grp:getController()
		return grp._ctrl
	end

	function grp:getID()
		return 9
	end

	function grp:isExist()
		return true
	end
	return grp
end

-- an agent over one group, spawned so tasking works, with the
-- fuel-state desc keys seeded the way the Aircraft sensor would
local function mkflyingagent(units, fuelfrac)
	local grp = mkgroup("alpha", 2, units or {})
	local agent = Agent.fromGroup(grp)
	agent:setDescKey("cruisespeed", 200)
	agent:setDescKey("desc", { Kmax = 2, fuelMassMax = 3000, })
	agent:setDescKey("reservefuel", 200)
	agent:setDescKey("unitTypeCnt", { ["F-16C"] = #units, })
	agent:setFact(Fact.KEYS.FUEL, ValueFact(fuelfrac or 0.9, 1))
	return agent, grp
end

-- attach the tagged-points path the FlightPath sensor would: a
-- direct route whose overfly point is the fact's real position
local function seed_path(fact, origin)
	fact.path = {
		points = {
			{ pos = fact:getPosition(),
			  kind = "overfly", alt = nil, },
		},
		origin = origin or vector.Vec3.new(0, 0, 0),
		sig = "",
		time = timer.getTime(),
	}
end

-- the ammofact the Ammo sensor publishes: store counts by category
local function mkammo(ag)
	return ValueFact({ gun = 100, aa = 2, ag = ag, }, 1)
end

	-- the commanded Mission task's four route points and the
	-- strike task riding the middle waypoint's ComboTask
	local function commanded(grp)
		assert.is_equal(1, #grp._ctrl.settasks)
		local mission = grp._ctrl.settasks[1]
		assert.is_equal("Mission", mission.id)
		assert.is_true(mission.params.airborne)
		local pts = mission.params.route.points
		assert.is_equal(4, #pts)
		return pts, pts[2].task.params[1]
	end

	-- move the agent's lead unit - the agent position IS the lead
	-- unit's position
	local function move_agent(grp, x, z)
		local unit = grp:getUnits()[1]
		unit._pos.x = x
		unit._pos.z = z
	end

-- a struck unit target: live through the patched Unit.getByName
local function mkunitfact(name, weapontype)
	local fact = CharacterFact(name, Fact.OBJKIND.UNIT, 1, "F-16C")
	if weapontype ~= nil then
		fact:setWeapontype(weapontype)
	end
	fact:setPosition(vector.Vec3.new(0, 1000, 20000))
	return fact
end

describe("dct.objects.CharacterFact strike members", function()
	local orig_unit, orig_grp, orig_static, orig_ab
	local units_byname, statics_byname, airbases_byname

	before_each(function()
		Registry.reset()
		dactions.register()
		dgoals.register()

		units_byname    = {}
		statics_byname  = {}
		airbases_byname = {}
		orig_unit   = Unit.getByName
		orig_grp    = Group.getByName
		orig_static = StaticObject.getByName
		orig_ab     = Airbase.getByName
		Unit.getByName = function(name)
			return units_byname[name]
		end
		Group.getByName = function(name)
			local grp = mkgroup(name, 2, {})
			return grp
		end
		StaticObject.getByName = function(name)
			return statics_byname[name]
		end
		Airbase.getByName = function(name)
			return airbases_byname[name]
		end
	end)

	after_each(function()
		Unit.getByName = orig_unit
		Group.getByName = orig_grp
		StaticObject.getByName = orig_static
		Airbase.getByName = orig_ab
	end)

	it("carries the weapontype attribute and the plain radiofreq",
	function()
		local fact = CharacterFact("bandit-1", Fact.OBJKIND.UNIT,
					   1, "F-16C",
					   Weapon.flag.GuidedBomb,
					   251000000)

		assert.is_equal(Weapon.flag.GuidedBomb,
				fact:getWeapontype())
		assert.is_equal(251000000, fact.radiofreq)
		assert.is_equal(251000000, fact:getRadiofreq())

		-- both are optional
		local bare = CharacterFact("bandit-2", Fact.OBJKIND.UNIT,
					   1, "F-16C")
		assert.is_nil(bare:getWeapontype())
		assert.is_nil(bare.radiofreq)
	end)

	it("reports liveness per kind", function()
		local unit = mkunit("bandit-1")
		units_byname["bandit-1"] = unit

		local unitfact = CharacterFact("bandit-1",
					       Fact.OBJKIND.UNIT, 1,
					       "F-16C")
		assert.is_true(unitfact:isAlive())
		unit._life = 0
		assert.is_false(unitfact:isAlive())
		unit._life = 100
		unit._exist = false
		assert.is_false(unitfact:isAlive())

		-- a group is alive while any of its units is
		units_byname["bandit-1"] = nil
		local dead = mkunit("u1", { life = 0, })
		local live = mkunit("u2")
		local grp = mkgroup("bandit-grp", 2, { dead, live, })
		orig_grp = Group.getByName
		Group.getByName = function(name)
			return name == "bandit-grp" and grp or nil
		end
		local grpfact = CharacterFact("bandit-grp",
					      Fact.OBJKIND.GROUP, 1,
					      "F-16C")
		assert.is_true(grpfact:isAlive())
		grp._units = { dead, mkunit("u3", { life = 0, }), }
		assert.is_false(grpfact:isAlive())
		Group.getByName = function(--[[name]])
			return nil
		end
		assert.is_false(grpfact:isAlive())
	end)

	it("reports static and airbase liveness", function()
		statics_byname["hangar-1"] = { isExist = function()
			return true end, }
		local sfact = CharacterFact("hangar-1",
					    Fact.OBJKIND.STATIC, 1,
					    "Hangar")
		assert.is_true(sfact:isAlive())
		statics_byname["hangar-1"] = nil
		assert.is_false(sfact:isAlive())

		airbases_byname["Kutaisi"] = {}
		local afact = CharacterFact("Kutaisi",
					    Fact.OBJKIND.AIRBASE, 1,
					    "airbase")
		-- DCS exposes no object-level airbase liveness; the
		-- runway judgment is the mission's
		assert.is_true(afact:isAlive())
	end)

	it("dispatches getObject on the fact kind", function()
		local unit = mkunit("bandit-1")
		units_byname["bandit-1"] = unit
		local stat = { isExist = function()
			return true end, }
		statics_byname["hangar-1"] = stat
		local ab = { getID = function() return 7 end, }
		airbases_byname["Kutaisi"] = ab

		local ufact = CharacterFact("bandit-1",
					    Fact.OBJKIND.UNIT, 1, "F-16C")
		assert.is_equal(unit, ufact:getObject())

		local sfact = CharacterFact("hangar-1",
					    Fact.OBJKIND.STATIC, 1,
					    "Hangar")
		assert.is_equal(stat, sfact:getObject())

		local afact = CharacterFact("Kutaisi",
					    Fact.OBJKIND.AIRBASE, 1,
					    "airbase")
		assert.is_equal(ab, afact:getObject())

		-- an unknown name resolves nil, never an error
		local ghost = CharacterFact("ghost", Fact.OBJKIND.UNIT,
					    1, "F-16C")
		assert.is_nil(ghost:getObject())
	end)

	it("keys same-named Group and Unit facts apart in one memory",
	function()
		local agent = mkflyingagent({ mkunit("u1"), })

		local ufact = CharacterFact("strike-1", Fact.OBJKIND.UNIT,
					    1, "F-16C")
		local grpfact = CharacterFact("strike-1",
					      Fact.OBJKIND.GROUP, 1,
					      "F-16C")
		assert.is_equal("Unit.strike-1", ufact:getKey())
		assert.is_equal("Group.strike-1", grpfact:getKey())

		agent:setFact(ufact:getKey(), ufact)
		agent:setFact(grpfact:getKey(), grpfact)
		-- DCS object classes are separate name spaces: a
		-- single-ship group shares its name with its lead
		-- unit, so the composed key is the only safe memory
		-- index
		assert.is_equal(ufact, agent:getFact("Unit.strike-1"))
		assert.is_equal(grpfact,
				agent:getFact("Group.strike-1"))
	end)
end)

describe("dct.interfaces.Fact AGENT resolution", function()
	local fact

	before_each(function()
		fact = CharacterFact("tanker-1", Fact.OBJKIND.AGENT, 1,
				     "KC-135")
		-- the singleton registry is process-global across
		-- test files: clear any tracker memoized by an
		-- earlier test before asserting the unregistered
		-- state
		singleton.resetSingleton("AgentTracker")
	end)

	after_each(function()
		singleton.resetSingleton("AgentTracker")
	end)

	it("resolves nil while no tracker is registered", function()
		assert.is_nil(fact:getObject())
		assert.is_false(fact:isAlive())
	end)

	it("resolves through the registry when a tracker registered",
	function()
		local fakeagent = {
			getName = function() return "tanker-1" end,
			isDead = function() return false end,
		}
		-- construction is the sanctioned way to register:
		-- it memoizes the tracker into the singleton registry
		local tracker = AgentTracker(2)
		tracker:add(fakeagent)

		assert.is_equal(fakeagent, fact:getObject())
		assert.is_true(fact:isAlive())

		fakeagent.isDead = function() return true end
		assert.is_false(fact:isAlive())
	end)

	it("resolves agents from a bare interface Fact", function()
		-- the lookup lives on the interface, so any fact type
		-- with an AGENT object member resolves the tracker
		local bare = Fact(Fact.TYPES.CHARACTER)
		bare:setObject("tanker-1", Fact.OBJKIND.AGENT, 1)
		assert.is_nil(bare:getObject())

		local fakeagent = {
			getName = function() return "tanker-1" end,
			isDead = function() return false end,
		}
		AgentTracker(2):add(fakeagent)
		assert.is_equal(fakeagent, bare:getObject())
	end)
end)

describe("dct.ai.sensors.Ammo", function()
	local groups_byname
	local orig_getbyname

	local function findammo(agent)
		for _, s in ipairs(agent._sensors) do
			if s.__clsname == "Ammo" then
				return s
			end
		end
	end

	before_each(function()
		Registry.reset()
		dsensors.register()
		dactions.register()
		dgoals.register()
		dcsem.setTime(0)
		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
	end)

	it("does not publish during setup (arm-at-end)", function()
		local agent, grp = mkflyingagent({ mkunit("u1", {
			inair = true,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		}), })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		assert.is_nil(agent:getFact(Fact.KEYS.AMMO))
	end)

	it("publishes the AMMO fact on the first update", function()
		local agent, grp = mkflyingagent({ mkunit("u1", {
			inair = true,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		}), })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		assert.is_true(sensor:update())
		local fact = agent:getFact(Fact.KEYS.AMMO)
		assert.is_not_nil(fact)
		assert.is_equal(3, fact.value.value.ag)
		assert.is_equal(0, fact.value.value.aa)
		assert.is_equal(0, fact.value.value.gun)
	end)

	it("sets the dirty bit on SHOT/SHOOTING_END/TAKEOFF only", function()
		local agent, grp = mkflyingagent({ mkunit("u1", { inair = true, }), })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		sensor:update()
		assert.is_false(sensor._dirty)

		sensor:onEvent({ id = world.event.S_EVENT_SHOT })
		assert.is_true(sensor._dirty)
		sensor._dirty = false
		sensor:onEvent({ id = world.event.S_EVENT_SHOOTING_END })
		assert.is_true(sensor._dirty)
		sensor._dirty = false
		sensor:onEvent({ id = world.event.S_EVENT_TAKEOFF })
		assert.is_true(sensor._dirty)
		sensor._dirty = false
		sensor:onEvent({ id = world.event.S_EVENT_LAND })
		assert.is_false(sensor._dirty)
	end)

	it("re-reads within 15 s after a dirty event", function()
		local unit = mkunit("u1", {
			inair = true,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		})
		local agent, grp = mkflyingagent({ unit, })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		assert.is_true(sensor:update())

		unit.getAmmo = function()
			return { { desc = { category = Weapon.Category.BOMB, },
				   count = 1, }, }
		end
		sensor:onEvent({ id = world.event.S_EVENT_SHOT })
		dcsem.setTime(0)
		assert.is_false(sensor:update())   -- poll not expired
		dcsem.setTime(15)
		assert.is_true(sensor:update())    -- dirty re-read
		assert.is_equal(1, agent:getFact(Fact.KEYS.AMMO).value.value.ag)
	end)

	it("refreshes unconditionally after 120 s", function()
		local unit = mkunit("u1", {
			inair = true,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		})
		local agent, grp = mkflyingagent({ unit, })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		assert.is_true(sensor:update())

		unit.getAmmo = function()
			return { { desc = { category = Weapon.Category.BOMB, },
				   count = 1, }, }
		end
		dcsem.setTime(120)
		assert.is_true(sensor:update())
		assert.is_equal(1, agent:getFact(Fact.KEYS.AMMO).value.value.ag)
	end)

	it("returns true on recompute and false on the cheap exit", function()
		local agent = mkflyingagent({ mkunit("u1", {
			inair = true,
			ammo = {}, }) })
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		assert.is_true(sensor:update())
		assert.is_false(sensor:update())
	end)

	it("publishes zero counts for empty stores", function()
		local agent = mkflyingagent({ mkunit("u1", {
			inair = true,
			ammo = {}, }) })
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		sensor:update()
		local fact = agent:getFact(Fact.KEYS.AMMO)
		assert.is_not_nil(fact)
		assert.is_equal(0, fact.value.value.ag)
		assert.is_equal(0, fact.value.value.aa)
		assert.is_equal(0, fact.value.value.gun)
	end)

	it("does not overwrite the fact when ammo state is unknown", function()
		local unit = mkunit("u1", {
			inair = true,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		})
		local agent, grp = mkflyingagent({ unit, })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		assert.is_true(sensor:update())
		assert.is_equal(3, agent:getFact(Fact.KEYS.AMMO).value.value.ag)

		-- state becomes unknown: no overwrite, no publish, retry armed
		unit.getAmmo = function() return nil end
		sensor:onEvent({ id = world.event.S_EVENT_SHOT })
		dcsem.setTime(15)
		assert.is_false(sensor:update())
		assert.is_equal(3, agent:getFact(Fact.KEYS.AMMO).value.value.ag)
		assert.is_true(sensor._dirty)

		-- state known again: publishes the new count
		unit.getAmmo = function()
			return { { desc = { category = Weapon.Category.BOMB, },
				   count = 1, }, }
		end
		dcsem.setTime(30)
		assert.is_true(sensor:update())
		assert.is_equal(1, agent:getFact(Fact.KEYS.AMMO).value.value.ag)
		assert.is_false(sensor._dirty)
	end)

	it("skips dead units as no ammo without marking unknown", function()
		local agent, grp = mkflyingagent({ mkunit("u1", {
			inair = true,
			exist = false,
			ammo = { { desc = { category = Weapon.Category.BOMB, },
				   count = 3, }, },
		}), })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		-- a non-existent unit is skipped as carrying no ammo by
		-- AmmoCount:add() (via dcsext.world.unit.isAlive): the
		-- state stays known, so the fact publishes zero counts
		-- instead of retrying as unknown
		assert.is_true(sensor:update())
		local fact = agent:getFact(Fact.KEYS.AMMO)
		assert.is_not_nil(fact)
		assert.is_equal(0, fact.value.value.ag)
		assert.is_false(sensor._dirty)
	end)

	it("categorizes SHELL as GUN and AAM as AA", function()
		local agent, grp = mkflyingagent({ mkunit("u1", {
			inair = true,
			ammo = {
				{ desc = { category = Weapon.Category.SHELL, },
				  count = 7, },
				{ desc = { category = Weapon.Category.MISSILE,
					    missileCategory = Weapon.MissileCategory.AAM, },
				  count = 2, },
			}, }) })
		groups_byname[grp._name] = grp
		agent:addSensor("Ammo")
		agent:setup()
		local sensor = findammo(agent)
		dcsem.setTime(0)
		sensor:update()
		local v = agent:getFact(Fact.KEYS.AMMO).value.value
		assert.is_equal(7, v.gun)
		assert.is_equal(2, v.aa)
		assert.is_equal(0, v.ag)
	end)
end)

describe("dct.ai.WorldState TARGETDEAD", function()
	it("defines the TARGETDEAD symbol defaulting false", function()
		assert.is_equal("targetDead", WS.ID.TARGETDEAD)

		local ws = WS.createAll()
		assert.is_false(ws:get(WS.ID.TARGETDEAD).value)
	end)
end)

describe("dct.ai.goals.Attack", function()
	local Attack = dgoals.Attack
	local agent

	before_each(function()
		Registry.reset()
		dactions.register()
		dgoals.register()
		agent = mkflyingagent({ mkunit("u1", { inair = true, }), })
	end)

	it("builds the desired world state and weight", function()
		local goal = Attack("Unit.bandit-1")
		assert.is_equal("Unit.bandit-1",
				goal:WS():get(WS.ID.ATTARGET).value)
		assert.is_true(goal:WS():get(WS.ID.TARGETDEAD).value)
		-- under A2ARefuel (0.9) and RTB (1): the strike
		-- outranks Idle, yields to gas
		assert.is_equal(0.8, goal.weight)
		-- no INAIR requirement: platform-agnostic intent
		assert.is_nil(goal:WS():get(WS.ID.INAIR))
	end)

	it("validates the target key", function()
		assert.has_error(function()
			Attack(nil)
		end)
	end)

	it("does not register Attack for composition", function()
		assert.is_nil(Registry.resolve(Registry.KIND.GOAL,
					       "Attack"))
		-- the class stays exported for direct construction
		-- (mission-composed via GoalFact(Attack(key)))
		assert.is_not_nil(dgoals.Attack)
	end)

	it("scores zero when the mission retires the target fact",
	function()
		local fact = mkunitfact("bandit-1", Weapon.flag.GuidedBomb)
		agent:setFact(fact:getKey(), fact)

		local goal = Attack(fact:getKey())
		assert.is_equal(0.8, goal:relevance(agent))

		agent:deleteFacts(function(_, key)
			return key == fact:getKey()
		end)
		assert.is_equal(0, goal:relevance(agent))
	end)
end)

describe("strike planning", function()
	local Attack  = dgoals.Attack
	local groups_byname
	local units_byname
	local orig_getbyname, orig_unitbyname, orig_staticbyname

	before_each(function()
		Registry.reset()
		dactions.register()
		dgoals.register()

		groups_byname = {}
		units_byname  = {}
		orig_getbyname    = Group.getByName
		orig_unitbyname   = Unit.getByName
		orig_staticbyname = StaticObject.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		Unit.getByName = function(name)
			return units_byname[name]
		end
		StaticObject.getByName = function(--[[name]])
			return nil
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		Unit.getByName = orig_unitbyname
		StaticObject.getByName = orig_staticbyname
	end)

	-- plan for the Attack goal over the agent's live world state
	local function plan(agent, goal)
		local graph = WS.Graph(agent, {
			dactions.Takeoff(agent),
			dactions.FlytoTarget(agent),
			dactions.Bombing(agent),
		})
		return goap.find_plan(graph, agent:WS(), goal:WS(),
				      nil, nil, true)
	end

	it("forces the kill into a second-target plan", function()
		local agent, grp = mkflyingagent({ mkunit("u1", { inair = true, }), })
		groups_byname[grp:getName()] = grp
		-- the Aircraft sensor seeds INAIR at setup; the
		-- live world state carries it here
		agent:WS():get(WS.ID.INAIR).value = true
		-- post strike #1: the previous target's fact is
		-- retired and the kill symbol is still true
		agent:WS():get(WS.ID.TARGETDEAD).value = true
		agent:WS():get(WS.ID.ATTARGET).value = "Unit.strike-1"

		local fact = mkunitfact("bandit-2",
					Weapon.flag.GuidedBomb)
		units_byname["bandit-2"] = mkunit("bandit-2")
		agent:setFact(fact:getKey(), fact)
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))
		seed_path(fact)

		local goal = Attack(fact:getKey())
		local _, actions = plan(agent, goal)

		-- the reset effect is load-bearing: without it the
		-- move leg alone would satisfy the goal and the
		-- aircraft would fly there and employ nothing
		assert.is_equal(2, #actions)
		assert.is_true(actions[1]:isa(dactions.FlytoTarget))
		assert.is_true(actions[2]:isa(dactions.Bombing))
	end)

	it("plans nothing for an already-satisfied goal", function()
		local agent, grp = mkflyingagent({ mkunit("u1", { inair = true, }), })
		groups_byname[grp:getName()] = grp
		agent:WS():get(WS.ID.INAIR).value = true

		local fact = mkunitfact("bandit-2",
					Weapon.flag.GuidedBomb)
		units_byname["bandit-2"] = mkunit("bandit-2")
		agent:setFact(fact:getKey(), fact)
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))
		seed_path(fact)

		local goal = Attack(fact:getKey())
		-- the completed-but-not-yet-retired goal: the world
		-- state already carries both desired symbols (the
		-- move recorded the runtime ATTARGET value on its
		-- success), and find_plan returns nil (not an empty
		-- plan) so the planner falls through to the next goal
		agent:WS():get(WS.ID.ATTARGET).value = fact:getKey()
		agent:WS():get(WS.ID.TARGETDEAD).value = true

		local _, actions = plan(agent, goal)
		assert.is_nil(actions)
	end)

	it("plans Takeoff transitively from a ground start", function()
		local agent, grp = mkflyingagent({ mkunit("u1"), })
		groups_byname[grp:getName()] = grp

		local fact = mkunitfact("bandit-2",
					Weapon.flag.GuidedBomb)
		units_byname["bandit-2"] = mkunit("bandit-2")
		agent:setFact(fact:getKey(), fact)
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))
		seed_path(fact)

		local goal = Attack(fact:getKey())
		local _, actions = plan(agent, goal)

		-- platform needs live in action preconditions: the
		-- move leg's INAIR precondition pulls Takeoff in
		assert.is_equal(3, #actions)
		assert.is_true(actions[1]:isa(dactions.Takeoff))
		assert.is_true(actions[2]:isa(dactions.FlytoTarget))
		assert.is_true(actions[3]:isa(dactions.Bombing))
	end)
end)

describe("dct.ai.actions.Bombing", function()
	local Bombing = dactions.Bombing
	local groups_byname
	local units_byname
	local statics_byname
	local airbases_byname
	local orig_getbyname, orig_unitbyname, orig_staticbyname
	local orig_abbyname

	before_each(function()
		Registry.reset()
		dactions.register()

		groups_byname   = {}
		units_byname    = {}
		statics_byname  = {}
		airbases_byname = {}
		orig_getbyname    = Group.getByName
		orig_unitbyname   = Unit.getByName
		orig_staticbyname = StaticObject.getByName
		orig_abbyname     = Airbase.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		Unit.getByName = function(name)
			return units_byname[name]
		end
		StaticObject.getByName = function(name)
			return statics_byname[name]
		end
		Airbase.getByName = function(name)
			return airbases_byname[name]
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		Unit.getByName = orig_unitbyname
		StaticObject.getByName = orig_staticbyname
		Airbase.getByName = orig_abbyname
	end)

	-- an in-range strike setup: the agent sits at the origin, the
	-- target sits 20 km out (inside the 20 NM band), the unit
	-- behind the fact is live through the patched getByName
	local function mkstrike(kind, weapontype)
		local agent, grp = mkflyingagent({ mkunit("u1",
			{ inair = true, }), })
		agent:WS():get(WS.ID.INAIR).value = true
		groups_byname[grp:getName()] = grp

		local name, objtype
		if kind == Fact.OBJKIND.GROUP then
			name, objtype = "bandit-grp", "F-16C"
			groups_byname["bandit-grp"] = mkgroup(
				"bandit-grp", 2,
				{ mkunit("g1"), mkunit("g2"), })
		elseif kind == Fact.OBJKIND.STATIC then
			name, objtype = "hangar-1", "Hangar"
			statics_byname["hangar-1"] = { isExist =
				function() return true end, }
		else
			name, objtype = "bandit-1", "F-16C"
			units_byname["bandit-1"] = mkunit("bandit-1")
		end

		local fact = CharacterFact(name, kind, 1, objtype)
		if weapontype ~= nil then
			fact:setWeapontype(weapontype)
		end
			fact:setPosition(vector.Vec3.new(0, 1000, 20000))
			seed_path(fact)
			agent:setFact(fact:getKey(), fact)
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))

		local goal = dgoals.Attack(fact:getKey())
		agent:setPlan({ getGoal = function()
			return goal end, })

		return agent, fact, Bombing(agent)
	end

		-- mirror of the action's generic geometry from the fixture's
		-- seeded positions, so pins derive from the same sources the
		-- code reads instead of restating magic numbers
		local function strike_points(agent, fact)
			local pos = agent:getPoint()
			local alt = pos.y
			local agentpos = vector.Vec2(pos)
			local target = vector.Vec2(fact:getPosition())
			local inbound = vector.unitvec(target - agentpos)
			local cas = agent:getDescKey("cruisespeed") *
				(agent:getDescKey("attackspeedfactor") or
				 Bombing.ATTACK_SPEED_FACTOR)
			local gs = dcsunit.CAStoGS(cas,
				{ x = pos.x, y = alt, z = pos.z, },
				{ x = target.x, y = alt, z = target.y, })
			local offset = target - inbound * (gs *
				(agent:getDescKey("attacklegtime") or
				 Bombing.ATTACK_LEG_TIME))
			local ingress = offset - inbound * Bombing.INGRESS_DIST
			local egressdir = inbound:rotate(math.pi / 2)
			local egress = target + egressdir * Bombing.EGRESS_DIST
			local exit = egress + egressdir * (gs *
				Bombing.CATCHUP_LEG_TIME)
			return {
				gs = gs, alt = alt, ingress = ingress,
				offset = offset, egress = egress, exit = exit,
			}
		end


		it("orders in the terminal band and prices the on-task fuel",
		function()
			local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
					      Weapon.flag.GuidedBomb)
			assert.is_equal(100, m.order)
			-- the band and geometry defaults: desc-key policies
			-- pinned as the class constants
			assert.is_equal(37040, Bombing.ATTACK_RANGE)
			assert.is_equal(25, Bombing.ATTACK_LEG_TIME)
			assert.is_equal(1.2, Bombing.ATTACK_SPEED_FACTOR)
			assert.is_equal(22224, Bombing.INGRESS_DIST)
			assert.is_equal(12038, Bombing.EGRESS_DIST)
			assert.is_equal(60, Bombing.CATCHUP_LEG_TIME)
			assert.is_equal(1000, Bombing.ARRIVAL_RADIUS)
			assert.is_equal(1.2, Bombing.TIMEOUT_BUFFER)

			-- on-task fuel = strike flow x window, both derived
			-- from the same sources the action reads (the
			-- pricing leg runs east from the agent's position)
			local acdesc = agent:getDescKey("desc")
			local pos = agent:getPoint()
			local cas = agent:getDescKey("cruisespeed") *
				Bombing.ATTACK_SPEED_FACTOR
			local gs = dcsunit.CAStoGS(cas,
				{ x = pos.x, y = pos.y, z = pos.z, },
				{ x = pos.x + 10000, y = pos.y, z = pos.z, })
			local window = (Bombing.ATTACK_RANGE +
					Bombing.EGRESS_DIST)/gs +
				2 * Bombing.ATTACK_LEG_TIME

			-- a non-afterburning type prices at exactly Kmax
			assert.is_near(acdesc.Kmax * window, m:cost(), 0.01)

			-- afterburning types cap at min(1.3 * Kmax, Kab):
			-- above the cap the 1.3 factor rules, below it Kab
			agent:setDescKey("desc",
				{ Kmax = 2, Kab = 5, fuelMassMax = 3000, })
			assert.is_near(1.3 * acdesc.Kmax * window, m:cost(),
					0.01)
			agent:setDescKey("desc",
				{ Kmax = 2, Kab = 2, fuelMassMax = 3000, })
			assert.is_near(acdesc.Kmax * window, m:cost(), 0.01)
		end)

	it("gates on the target fact's plan-time validity", function()
		local agent, fact, m =
			mkstrike(Fact.OBJKIND.UNIT,
				 Weapon.flag.GuidedBomb)
		local goal = agent:getPlan():getGoal()
		assert.is_true(m:checkProceduralPreconditions(
			goal:WS()))

		-- no weapon type: nothing to employ
		fact.weapontype = nil
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))
		fact:setWeapontype(Weapon.flag.GuidedBomb)

		-- a dead target is unplannable
		local dead = mkunit("bandit-1", { life = 0, })
		units_byname["bandit-1"] = dead
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))
		units_byname["bandit-1"] = mkunit("bandit-1")

		-- no AG stores: the empty-handed agent is unplannable
		agent:setFact(Fact.KEYS.AMMO, mkammo(0))
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))

		-- a fact that left memory is unplannable
		agent:deleteFacts(function(_, key)
			return key == fact:getKey()
		end)
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))
	end)

		it("gates the strike on the mission's fuel", function()
			local agent, fact, m =
				mkstrike(Fact.OBJKIND.UNIT,
					 Weapon.flag.GuidedBomb)
			local goal = agent:getPlan():getGoal()
			assert.is_true(m:checkProceduralPreconditions(
				goal:WS()))

			-- no fuel aboard: even the minimum reserve is
			-- uncovered
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0, 1))
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))

			-- with a priced return leg the gate covers the whole
			-- mission: outbound + on-task + reserve + home
			fact.retpath = {
				points = {
					{ pos = vector.Vec3.new(0, 0, -50000),
					  kind = "overfly", alt = nil, },
				},
				origin = fact:getPosition(),
				sig = "",
				time = timer.getTime(),
			}
			local outbound, homeburn = utils.mission_fuel(agent,
								fact)
			assert.is_not_nil(homeburn)
			local reservemass, _, acdesc = utils.fuel_perf(agent)
			local need = outbound + m:cost() + reservemass +
				homeburn
			local kg = need / acdesc.fuelMassMax

			agent:setFact(Fact.KEYS.FUEL, ValueFact(kg - 0.001, 1))
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))
			agent:setFact(Fact.KEYS.FUEL, ValueFact(kg + 0.001, 1))
			assert.is_true(m:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("stays unplannable when the AMMO fact is absent",
		function()
			local agent, _, m =
				mkstrike(Fact.OBJKIND.UNIT,
					 Weapon.flag.GuidedBomb)
			local goal = agent:getPlan():getGoal()
			assert.is_true(m:checkProceduralPreconditions(
				goal:WS()))

			-- nothing seeds the AMMO fact until the upstream
			-- Ammo sensor lands: the gate answers the same
			-- as an empty-handed agent instead of erroring
			agent:deleteFacts(function(_, key)
				return key == Fact.KEYS.AMMO
			end)
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))
		end)

	it("rejects AIRBASE and AGENT kinds at the gate", function()
		local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
					     Weapon.flag.GuidedBomb)
		local goal = agent:getPlan():getGoal()

		local abfact = CharacterFact("Kutaisi",
					     Fact.OBJKIND.AIRBASE, 1,
					     "airbase")
		abfact:setWeapontype(Weapon.flag.GuidedBomb)
		abfact:setPosition(vector.Vec3.new(0, 0, 5000))
		agent:setFact(abfact:getKey(), abfact)
		goal:WS():get(WS.ID.ATTARGET).value = abfact:getKey()
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))

		local agfact = CharacterFact("tanker-1",
					     Fact.OBJKIND.AGENT, 1,
					     "KC-135")
		agfact:setWeapontype(Weapon.flag.GuidedBomb)
		agfact:setPosition(vector.Vec3.new(0, 0, 5000))
		agent:setFact(agfact:getKey(), agfact)
		goal:WS():get(WS.ID.ATTARGET).value = agfact:getKey()
		assert.is_false(m:checkProceduralPreconditions(
			goal:WS()))
	end)

		it("commands a four-point strike route inside the band",
		function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local grp = groups_byname["alpha"]
			local pts, strike = commanded(grp)
			assert.is_equal("AttackUnit", strike.id)
			assert.is_equal(5, strike.params.unitId)
			assert.is_equal(Weapon.flag.GuidedBomb,
					strike.params.weaponType)
			-- one pass: the agents release all stores
			assert.is_equal("All", strike.params.expend)

			-- the anchors render FLY_OVER_POINT so the polls see
			-- true arrivals and the task fires on one; the
			-- route flies one commanded ground speed at the
			-- agent's altitude, BARO
			local ref = strike_points(agent, fact)
			for i = 1, 3 do
				assert.is_equal(
					Waypoint.wpAction.FLY_OVER_POINT,
					pts[i].action)
				assert.is_equal(Waypoint.wpType.TURNING_POINT,
						pts[i].type)
				assert.is_near(ref.gs, pts[i].speed, 0.01)
				assert.is_equal(ref.alt, pts[i].alt)
				assert.is_equal(AI.Task.AltitudeType.BARO,
						pts[i].alt_type)
			end
			assert.is_equal(Waypoint.wpAction.TURNING_POINT,
					pts[4].action)
			assert.is_near(ref.gs, pts[4].speed, 0.01)

			-- the geometry derives from the fixture's positions
			assert.is_near(ref.ingress.x, pts[1].x, 0.01)
			assert.is_near(ref.ingress.y, pts[1].y, 0.01)
			assert.is_near(ref.offset.x, pts[2].x, 0.01)
			assert.is_near(ref.offset.y, pts[2].y, 0.01)
			assert.is_near(ref.egress.x, pts[3].x, 0.01)
			assert.is_near(ref.egress.y, pts[3].y, 0.01)
			assert.is_near(ref.exit.x, pts[4].x, 0.01)
			assert.is_near(ref.exit.y, pts[4].y, 0.01)

			-- a second poll is not a second command
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())
			assert.is_equal(1, #grp._ctrl.settasks)
		end)

		it("commands a group attack with the group flag", function()
			local _, _, m = mkstrike(Fact.OBJKIND.GROUP,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local _, strike = commanded(groups_byname["alpha"])
			assert.is_equal("AttackGroup", strike.id)
			assert.is_equal(9, strike.params.groupId)
			assert.is_true(strike.params.groupAttack)
			assert.is_equal("All", strike.params.expend)
		end)

		it("commands a map-object attack on the fact position",
		function()
			local _, _, m = mkstrike(Fact.OBJKIND.STATIC,
					       Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local _, strike = commanded(groups_byname["alpha"])
			assert.is_equal("AttackMapObject", strike.id)
			assert.is_same({ x = 0, y = 20000, },
				       strike.params.point)
			assert.is_equal("All", strike.params.expend)
		end)

	it("succeeds when the target dies before employment", function()
		local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
					     Weapon.flag.GuidedBomb)
		m:enter()

		units_byname["bandit-1"] = mkunit("bandit-1",
						  { life = 0, })
		assert.is_equal(Action.Result.SUCCESS, m:isComplete())
		-- the action's effect materializes on the live WS
		assert.is_true(agent:WS():get(
			WS.ID.TARGETDEAD).value)
		-- and nothing was commanded: someone else's kill
		assert.is_equal(0,
			#groups_byname["alpha"]._ctrl.settasks)
	end)

		it("holds through the egress point after weapons away",
		function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- AG below the enter-time snapshot: stores
			-- released. The delivery is confirmed, but the
			-- action holds the route so the aircraft escapes
			-- the immediate target area before the replan
			agent:setFact(Fact.KEYS.AMMO, mkammo(2))
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())
			assert.is_false(agent:WS():get(
				WS.ID.TARGETDEAD).value)

			-- at the egress point the strike succeeds
			local ref = strike_points(agent, fact)
			move_agent(groups_byname["alpha"], ref.egress.x,
				   ref.egress.y)
			assert.is_equal(Action.Result.SUCCESS, m:isComplete())
			assert.is_true(agent:WS():get(
				WS.ID.TARGETDEAD).value)
		end)

		it("fails when the transit to the ingress point times out",
		function()
			local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- the transit budget: direct distance to the
			-- commanded ingress at the cruise ground speed,
			-- buffered
			local pts = commanded(groups_byname["alpha"])
			local pos = agent:getPoint()
			local ingress = vector.Vec2({ x = pts[1].x,
						     y = pts[1].y, })
			local cruisegs = dcsunit.CAStoGS(
				agent:getDescKey("cruisespeed"),
				{ x = pos.x, y = pos.y, z = pos.z, },
				{ x = ingress.x, y = pos.y, z = ingress.y, })
			local budget = vector.distance(vector.Vec2(pos),
						       ingress) /
				cruisegs * Bombing.TIMEOUT_BUFFER

			local t0 = timer.getTime()
			dcsem.setTime(t0 + budget + 1)
			assert.is_equal(Action.Result.FAIL, m:isComplete())
			-- a FAIL is terminal: re-polling must not mask it
			assert.is_equal(Action.Result.FAIL, m:isComplete())
		end)

		it("fails when the employment window closes unreleased",
		function()
			local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- arrival at the ingress point arms the employment
			-- window: ingress to offset at the strike ground
			-- speed, plus the attack leg
			local ref = strike_points(agent,
				agent:getFact("Unit.bandit-1"))
			move_agent(groups_byname["alpha"], ref.ingress.x,
				   ref.ingress.y)
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local employ = vector.distance(ref.ingress,
							ref.offset) /
				ref.gs + Bombing.ATTACK_LEG_TIME
			local t1 = timer.getTime()
			dcsem.setTime(t1 + employ * Bombing.TIMEOUT_BUFFER + 1)
			assert.is_equal(Action.Result.FAIL, m:isComplete())
		end)

		it("succeeds when the egress hold expires", function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- delivery latched, but the AI never reaches the
			-- egress point: the escape hold is best-effort, so
			-- a delivered strike still succeeds and replans
			-- rather than hanging
			agent:setFact(Fact.KEYS.AMMO, mkammo(2))
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local ref = strike_points(agent, fact)
			local pos = agent:getPoint()
			local budget = vector.distance(vector.Vec2(pos),
						       ref.egress) /
				ref.gs * Bombing.TIMEOUT_BUFFER
			local t1 = timer.getTime()
			dcsem.setTime(t1 + budget + 1)
			assert.is_equal(Action.Result.SUCCESS, m:isComplete())
			assert.is_true(agent:WS():get(
				WS.ID.TARGETDEAD).value)
		end)

		it("holds to the egress point when the target dies inbound",
		function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- a foreign kill after the route was commanded:
			-- the delivery is confirmed, but the aircraft
			-- still flies the escape leg before the replan
			units_byname["bandit-1"] = mkunit("bandit-1",
							  { life = 0, })
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())
			assert.is_false(agent:WS():get(
				WS.ID.TARGETDEAD).value)

			local ref = strike_points(agent, fact)
			move_agent(groups_byname["alpha"], ref.egress.x,
				   ref.egress.y)
			assert.is_equal(Action.Result.SUCCESS, m:isComplete())
			assert.is_true(agent:WS():get(
				WS.ID.TARGETDEAD).value)
		end)

		it("honors the attackrange policy at the band poll",
		function()
			local agent, _, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			-- the 20 km target falls outside a 10 km band:
			-- no route commanded
			agent:setDescKey("attackrange", 10000)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())
			assert.is_equal(0,
				#groups_byname["alpha"]._ctrl.settasks)

			-- the policy reads per poll: a wider key commands
			agent:setDescKey("attackrange", 30000)
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())
			assert.is_equal(1,
				#groups_byname["alpha"]._ctrl.settasks)
		end)

		it("honors the attacklegtime policy in the offset",
		function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			agent:setDescKey("attacklegtime", 40)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- the mirror reads the same desc key, and the
			-- commanded offset sits 40 s of strike ground
			-- speed short of the target
			local ref = strike_points(agent, fact)
			local pts = commanded(groups_byname["alpha"])
			assert.is_near(ref.offset.x, pts[2].x, 0.01)
			assert.is_near(ref.offset.y, pts[2].y, 0.01)
			assert.is_near(20000 - ref.gs * 40, pts[2].y, 0.01)
		end)

		it("honors the attackspeedfactor policy in the speed",
		function()
			local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						     Weapon.flag.GuidedBomb)
			agent:setDescKey("attackspeedfactor", 1.4)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local ref = strike_points(agent, fact)
			local pos = agent:getPoint()
			local expected = dcsunit.CAStoGS(
				agent:getDescKey("cruisespeed") * 1.4,
				{ x = pos.x, y = pos.y, z = pos.z, },
				{ x = 0, y = pos.y, z = 20000, })
			assert.is_near(expected, ref.gs, 0.01)
			local pts = commanded(groups_byname["alpha"])
			for i = 1, 4 do
				assert.is_near(expected, pts[i].speed, 0.01)
			end
		end)

	it("fails when the fact leaves memory", function()
		local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						Weapon.flag.GuidedBomb)
		m:enter()
		agent:deleteFacts(function(_, key)
			return key == fact:getKey()
		end)
		assert.is_equal(Action.Result.FAIL, m:isComplete())
	end)

	it("is a no-op poll before enter", function()
		local _, _, m = mkstrike(Fact.OBJKIND.UNIT,
					 Weapon.flag.GuidedBomb)
		assert.is_equal(Action.Result.CONTINUE, m:isComplete())
	end)


	it("fails terminally when the target fact is gone at entry",
	function()
		local agent, fact, m = mkstrike(Fact.OBJKIND.UNIT,
						Weapon.flag.GuidedBomb)
		agent:deleteFacts(function(_, key)
			return key == fact:getKey()
		end)
		m:enter()
		assert.is_equal(Action.Result.FAIL, m:isComplete())
	end)
end)

describe("dct.ai.actions.AttackRunway", function()
	local AttackRunway = dactions.AttackRunway
	local Bombing = dactions.Bombing
	local Runway = AttackRunway.Runway
	local groups_byname
	local airbases_byname
	local orig_getbyname, orig_abbyname

	before_each(function()
		Registry.reset()
		dactions.register()

		groups_byname   = {}
		airbases_byname = {}
		orig_getbyname  = Group.getByName
		orig_abbyname   = Airbase.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		Airbase.getByName = function(name)
			return airbases_byname[name]
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		Airbase.getByName = orig_abbyname
	end)

	local function mkabstrike(runways, x, z)
			-- the agent sits north of the field by default (the
			-- run then leads south, away from the approach)
			local agent, grp = mkflyingagent({ mkunit("u1",
				{ inair = true, x = x or 0, z = z or -20000, }), })
		agent:WS():get(WS.ID.INAIR).value = true
		groups_byname[grp:getName()] = grp

		local ab = { getRunways = function()
			return runways end, }
		airbases_byname["Kutaisi"] = ab

		local fact = CharacterFact("Kutaisi",
					   Fact.OBJKIND.AIRBASE, 1,
					   "airbase")
		fact:setWeapontype(Weapon.flag.AnyBomb)
			fact:setPosition(vector.Vec3.new(0, 0, 5000))
			seed_path(fact)
			agent:setFact(fact:getKey(), fact)
		agent:setFact(Fact.KEYS.AMMO, mkammo(4))

		local goal = dgoals.Attack(fact:getKey())
		agent:setPlan({ getGoal = function()
			return goal end, })

		return agent, fact, AttackRunway(agent)
	end

	it("builds the geometry along the course and contains points",
	function()
		local r = Runway({ course = 0, name = "RWY-01",
				   position = { x = 0, y = 0, z = 0, },
				   width = 40, length = 2000, })
		-- course 0 (north) maps the along-runway axis onto
		-- +x with the heading-to-direction mapping the repo
		-- pins (dcsext world's atan2(z, x) heading)
		assert.is_same({ x = 1000, y = 20, },
			       r.corners[1]:get())
		assert.is_same({ x = -1000, y = -20, },
			       r.corners[3]:get())
		assert.is_true(r:contains({ x = 0, y = 0, z = 0, }))
		assert.is_true(r:contains({ x = -900, y = 0, z = 10, }))
		-- outside the width or past the threshold
		assert.is_false(r:contains({ x = 0, y = 0, z = 2000, }))
		assert.is_false(r:contains({ x = 2000, y = 0, z = 0, }))
	end)

		it("picks the threshold nearest the approach", function()
			local r = Runway({ course = 90, name = "RWY-09",
					   position = { x = 0, y = 0, z = 0, },
					   width = 45, length = 3000, })
			-- north of the field: the north threshold and a
			-- run leading south (course in [0, 2*pi))
			local th, dir, ang = r:thresholdFrom(
				vector.Vec2.new(0, -20000))
			assert.is_near(0, th.x, 1e-9)
			assert.is_near(-1500, th.y, 1e-9)
			assert.is_near(0, dir.x, 1e-9)
			assert.is_near(1, dir.y, 1e-9)
			assert.is_near(math.rad(90), ang, 1e-9)

			-- south of the field: the south threshold and a
			-- run leading north (course + pi, normalized)
			th, dir, ang = r:thresholdFrom(vector.Vec2.new(0,
								  20000))
			assert.is_near(0, th.x, 1e-9)
			assert.is_near(1500, th.y, 1e-9)
			assert.is_near(0, dir.x, 1e-9)
			assert.is_near(-1, dir.y, 1e-9)
			assert.is_near((math.rad(90) + math.pi) %
				       (2 * math.pi), ang, 1e-9)
		end)

	it("gates on AIRBASE-kind facts with runways", function()
		local agent, _, m = mkabstrike({})

		local fact = agent:getFact("Airbase.Kutaisi")
		assert.is_true(m:acceptedKind(fact))
		assert.is_false(m:checkProceduralPreconditions(
			agent:getPlan():getGoal():WS()))

		-- with runways exposed the gate passes
		airbases_byname["Kutaisi"] = { getRunways = function()
			return { { course = 90, name = "RWY-09",
				   position = { x = 0, y = 0, z = 0, },
				   width = 45, length = 3000, }, }
		end, }
		assert.is_true(m:checkProceduralPreconditions(
			agent:getPlan():getGoal():WS()))
	end)

		it("carpet-bombs the near threshold along the runway",
		function()
			local _, _, m = mkabstrike({ { course = 90,
				name = "RWY-09",
				position = { x = 0, y = 0, z = 0, },
				width = 45, length = 3000, }, })
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local pts, strike = commanded(groups_byname["alpha"])
			assert.is_equal("CarpetBombing", strike.id)
			assert.is_equal("Carpet", strike.params.attackType)
			-- the agent sits north of the field: the north
			-- threshold is picked and the run leads south
			-- (course 90 maps the axis onto +z in the repo's
			-- heading convention; the x component rides on the
			-- cos(pi/2) rounding, compared near zero)
			assert.is_near(0, strike.params.point.x, 1e-9)
			assert.is_near(-1500, strike.params.point.y, 1e-9)
			assert.is_equal(3000, strike.params.carpetLength)
			assert.is_near(math.rad(90), strike.params.direction,
				       1e-9)
			assert.is_equal(Weapon.flag.AnyBomb,
					strike.params.weaponType)
			assert.is_equal("All", strike.params.expend)

			-- the ingress sits on the run axis, north of the
			-- offset: an on-axis approach needs no clamp
			assert.is_near(0, pts[1].x, 0.01)
			assert.is_near(-7500 - Bombing.INGRESS_DIST,
				       pts[1].y, 0.01)
			-- the egress exits west of the threshold
			assert.is_near(-Bombing.EGRESS_DIST, pts[3].x, 0.01)
			assert.is_near(-1500, pts[3].y, 0.01)
		end)

		it("picks the runway nearest the agent", function()
			local far = { course = 90, name = "RWY-far",
				      position = { x = 0, y = 0, z = 50000, },
				      width = 45, length = 3000, }
			local near = { course = 90, name = "RWY-near",
				       position = { x = 0, y = 0, z = 0, },
				       width = 45, length = 3000, }
			local _, _, m = mkabstrike({ far, near, })
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local _, strike = commanded(groups_byname["alpha"])
			-- the near runway's north threshold sits at
			-- z = -1500 (the x component rides on the
			-- cos(pi/2) rounding)
			assert.is_near(0, strike.params.point.x, 1e-9)
			assert.is_near(-1500, strike.params.point.y, 1e-9)
		end)

		it("swings the ingress when the final turn exceeds 80",
		function()
			-- the agent sits east of the field: the direct
			-- course to the offset point demands about 110
			-- degrees onto the run, so the ingress rotates
			-- radially onto the 80 degree boundary instead
			local _, _, m = mkabstrike({ { course = 90,
				name = "RWY-09",
				position = { x = 0, y = 0, z = 0, },
				width = 45, length = 3000, }, }, 20000, 0)
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local pts = commanded(groups_byname["alpha"])
			local offset = vector.Vec2({ x = pts[2].x,
						     y = pts[2].y, })
			local ingress = vector.Vec2({ x = pts[1].x,
						     y = pts[1].y, })
			assert.is_near(Bombing.INGRESS_DIST,
				       vector.distance(ingress, offset),
				       0.01)

			-- the run leads away from the east-side approach:
			-- north, on the -z axis in this fixture
			local rundir = vector.Vec2.new(0, -1)
			local inbound = vector.unitvec(offset - ingress)
			local dot = inbound.x * rundir.x +
				inbound.y * rundir.y
			assert.is_near(80, math.deg(math.acos(dot)), 0.01)
		end)

		it("succeeds on delivery at the egress point", function()
			local agent, _, m = mkabstrike({ { course = 90,
				name = "RWY-09",
				position = { x = 0, y = 0, z = 0, },
				width = 45, length = 3000, }, })
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- AG below the enter-time snapshot: stores away
			agent:setFact(Fact.KEYS.AMMO, mkammo(2))
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			-- the exit runs west of the threshold (the inbound
			-- heads south on this north-side approach)
			move_agent(groups_byname["alpha"],
				   -Bombing.EGRESS_DIST, -1500)
			assert.is_equal(Action.Result.SUCCESS, m:isComplete())
			assert.is_true(agent:WS():get(
				WS.ID.TARGETDEAD).value)
		end)

		it("fails when the transit to the ingress point times out",
		function()
			local agent, _, m = mkabstrike({ { course = 90,
				name = "RWY-09",
				position = { x = 0, y = 0, z = 0, },
				width = 45, length = 3000, }, })
			m:enter()
			assert.is_equal(Action.Result.CONTINUE, m:isComplete())

			local pts = commanded(groups_byname["alpha"])
			local pos = agent:getPoint()
			local ingress = vector.Vec2({ x = pts[1].x,
						     y = pts[1].y, })
			local cruisegs = dcsunit.CAStoGS(
				agent:getDescKey("cruisespeed"),
				{ x = pos.x, y = pos.y, z = pos.z, },
				{ x = ingress.x, y = pos.y, z = ingress.y, })
			local budget = vector.distance(vector.Vec2(pos),
						       ingress) /
				cruisegs * Bombing.TIMEOUT_BUFFER

			local t0 = timer.getTime()
			dcsem.setTime(t0 + budget + 1)
			assert.is_equal(Action.Result.FAIL, m:isComplete())
		end)
		it("prices the carpet run into the on-task fuel",
		function()
			local agent, _, m = mkabstrike({ { course = 90,
				name = "RWY-09",
				position = { x = 0, y = 0, z = 0, },
				width = 45, length = 3000, }, })
			assert.is_equal(30, AttackRunway.CARPET_TIME)

			local acdesc = agent:getDescKey("desc")
			local pos = agent:getPoint()
			local cas = agent:getDescKey("cruisespeed") *
				Bombing.ATTACK_SPEED_FACTOR
			local gs = dcsunit.CAStoGS(cas,
				{ x = pos.x, y = pos.y, z = pos.z, },
				{ x = pos.x + 10000, y = pos.y, z = pos.z, })
			local window = (Bombing.ATTACK_RANGE +
					Bombing.EGRESS_DIST)/gs +
				2 * Bombing.ATTACK_LEG_TIME +
				AttackRunway.CARPET_TIME
			assert.is_near(acdesc.Kmax * window, m:cost(), 0.01)
		end)

end)

describe("dct.ai.actions.FlytoTarget radio", function()
	local groups_byname
	local orig_getbyname
	local orig_radio

	before_each(function()
		Registry.reset()
		dactions.register()

		groups_byname  = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		-- the test stub defines no radio global; the
		-- setFrequency command defaults to AM modulation.
		-- A brand-new global must be set through _G for the
		-- production modules to see it
		orig_radio = _G.radio
		_G.radio = { modulation = { AM = 0, }, }
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		_G.radio = orig_radio
	end)

	local function mkmovefact(radiofreq)
		local agent, grp = mkflyingagent({ mkunit("u1",
			{ inair = true, y = 2000, }), })
		agent:WS():get(WS.ID.INAIR).value = true
		groups_byname[grp:getName()] = grp

		local fact = CharacterFact("strike-1",
					   Fact.OBJKIND.GROUP, 1,
					   "F-16C")
		if radiofreq ~= nil then
			fact:setRadiofreq(radiofreq)
		end
		fact:setPosition(vector.Vec3.new(0, 1000, 20000))
		agent:setFact(fact:getKey(), fact)
		seed_path(fact)

		local goal = dgoals.Attack(fact:getKey())
		agent:setPlan({ getGoal = function()
			return goal end, })

		return agent, fact, dactions.FlytoTarget(agent)
	end

	it("tunes a fact-carried radio at route command, in Hz",
	function()
		local _, _, m = mkmovefact(251000000)
		m:enter()
		assert.is_equal(Action.Result.SUCCESS, m:isComplete())

		local grp = groups_byname["alpha"]
		assert.is_equal(1, #grp._ctrl.setcmds)
		local cmd = grp._ctrl.setcmds[1]
		assert.is_equal("SetFrequency", cmd.id)
		assert.is_equal(251000000, cmd.params.frequency)
	end)

	it("issues no radio command when the fact carries none",
	function()
		local _, _, m = mkmovefact(nil)
		m:enter()
		assert.is_equal(Action.Result.SUCCESS, m:isComplete())
		assert.is_equal(0,
			#groups_byname["alpha"]._ctrl.setcmds)
	end)
end)
