-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local Fact = require("dct.interfaces.Fact")

local event = require("dct.event")
local singleton = require("dcsext.singleton")

-- DCS's atmosphere API is an empty stub in the test environment, so
-- the flight-profile pricing (dcsext world's CAStoGS) has nothing to
-- convert from. The environment supplies a calm column at the
-- reference pressure and density the CAS -> TAS math is defined
-- against (the same P0/rho0 constants dcsext's world module uses):
-- the real v14 getMach/EAS/density conversion runs in every pin, and
-- a level leg's ground speed lands on the CAS to floating-point
-- rounding, so the pricing pins stay readable numbers.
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

-- fake DCS controller recording tasks handed to it
local function mkctrl()
	local ctrl = {
		settasks  = {},
		pushtasks = {},
		options   = {},
	}

	function ctrl:setTask(task)
		ctrl.settasks[#ctrl.settasks + 1] = task
	end

	function ctrl:pushTask(task)
		ctrl.pushtasks[#ctrl.pushtasks + 1] = task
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

	function u:getPoint()
		return { x = opts.x or 0, y = opts.y or 0,
			 z = opts.z or 0, }
	end

	function u:getFuel()
		return u._fuel
	end

	function u:getAmmo()
		return opts.ammo or {}
	end

	function u:isExist()
		return u._exist
	end

	function u:inAir()
		return u._inair
	end

	function u:getLife()
		return u._life
	end

	function u:getLife0()
		return u._life0
	end

	function u:getDesc()
		return u._desc
	end

	function u:getPlayerName()
		return opts.player or nil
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

	function grp:getCategory()
		return Group.Category.AIRPLANE
	end

	function grp:isExist()
		return true
	end
	return grp
end
local Agent = require("dct.ai.Agent")
local WS    = require("dct.ai.WorldState")

-- the memory name a default-kind CharacterFact composes
-- (`kind .. "." .. name`); pinned literally so a change to the
-- getName composition fails here
local function agentkey(name)
	return "Group." .. name
end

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

describe("dct.objects.CharacterFact", function()
	it("registers the CHARACTER fact type and GIVEABLEFUEL key",
	function()

		assert.is_equal("giveablefuel", Fact.KEYS.GIVEABLEFUEL)
		assert.is_not_nil(Fact.TYPES.CHARACTER)

		-- type enum values must stay unique so tblkey
		-- validation and __tostring keep resolving
		local seen = {}
		for _, v in pairs(Fact.TYPES) do
			assert.is_nil(seen[v])
			seen[v] = true
		end
	end)

	it("exports the class from the objects package", function()
		local objects = require("dct.objects")
		local CharacterFact = require("dct.objects.CharacterFact")

		assert.is_equal(CharacterFact, objects.CharacterFact)
	end)

	it("wraps the agent name and DCS type in attributes",
	function()
		local Attribute = require("dct.objects.Attribute")
		local CharacterFact = require("dct.objects.CharacterFact")

		local fact = CharacterFact("tanker-1", Fact.OBJKIND.AGENT,
					   0.8, "KC-135")

		assert.is_true(fact:isa(Fact))
		assert.is_true(fact:isa(CharacterFact))
		assert.is_equal(Fact.TYPES.CHARACTER, fact.type)
		assert.is_true(fact.object:isa(Attribute))
		assert.is_equal("tanker-1", fact.object.value)
		assert.is_equal(0.8, fact.object.confidence)
		assert.is_true(fact.objtype:isa(Attribute))
		assert.is_equal("KC-135", fact.objtype.value)
		-- the fact owns its memory name: the default kind
		-- is what FindTanker's three-arg sites compose
		assert.is_equal(Fact.OBJKIND.AGENT, fact:getObjectKind())
		assert.is_equal("Agent.tanker-1", fact:getKey())
		assert.is_equal("Agent.tanker-1 (KC-135)",
				tostring(fact))
		-- an explicit kind flows into the name and the
		-- string rendering
		local typed = CharacterFact("bandit", Fact.OBJKIND.UNIT,
					    1, "F-16")
		assert.is_equal("Unit.bandit", typed:getKey())
		assert.is_equal("Unit.bandit (F-16)",
				tostring(typed))
		-- position/owner are set at build time, never at
		-- construction (mirrors build_homebase_fact)
		assert.is_nil(fact:getPosition())
		assert.is_nil(fact:getOwner())
	end)

	it("validates its constructor arguments", function()
		local CharacterFact = require("dct.objects.CharacterFact")

		assert.has_error(function()
			CharacterFact(nil, Fact.OBJKIND.UNIT, 0.8, "KC-135")
		end)
		assert.has_error(function()
			CharacterFact("tanker-1", nil, 0.8)
		end)
	end)
end)

describe("dct.ai.WorldState", function()
	it("defines the ATTARGET symbol with an invalid default",
	function()
		assert.is_equal("atTarget", WS.ID.ATTARGET)

		local ws = WS.createAll()
		assert.is_equal(-1, ws:get(WS.ID.ATTARGET).value)
	end)
end)

describe("dct.ai.utils", function()
	local vector = require("dcsext.vector")
	local NodeFact = require("dct.objects.NodeFact")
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

		agent.attrs = {}
		function agent:hasAttribute(attr)
			return self.attrs[attr] == true
		end

		agent.desc = {}
		return agent
	end

	local function mkhomebase(name, confidence, x, y, z)
		local fact = NodeFact(name, confidence,
				      NodeFact.TYPES.HOMEBASE)
		fact:setPosition(vector.Vec3.new(x or 0, y or 0, z or 0))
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
				fact:getPosition())
		Airbase.getByName = old
	end)

	it("calculates bingo fuel from the route burn home", function()
		local agent = mkagent()
		agent.desc.reservefuel = 200
		agent.desc.cruisespeed = 100
		agent.desc.desc        = { Kmax = 2, fuelMassMax = 3000, }

		-- bingomass = 200 + 160: the route burn arrives as the
		-- flight profile's flow-weighted fuel mass, so no
		-- straight-line or no-wind pricing can reenter
		assert.is_equal(360/3000, utils.fuel_bingo(agent, 160))
		assert.is_nil(utils.fuel_bingo(agent, nil))
	end)

	describe("flightprofile", function()
		-- the environment's reference atmosphere (see the file
		-- header) drives the real CAStoGS conversion here, so
		-- these pins walk the actual v14 pricing math; a level
		-- leg's ground speed lands on the CAS to rounding and
		-- the pins compare with a tolerance

		after_each(function()
			atmosphere.getWind = calm_wind
		end)

		it("walks the polyline leg by leg", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 5000), },
				{ pos = vector.Vec3.new(0, 0, 15000),
				  alt = 9000, },
			}, }

			-- start at the policy altitude: the first leg's
			-- climb is at most the floor, no steps are
			-- synthesized, and the walk prices every leg
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = utils.FW_CRUISE_ALT, z = 0, })
			assert.is_equal(2, #prof.legs)
			-- leg altitude: policy alt for the first leg,
			-- the arriving point's hint for the second
			assert.is_equal(utils.FW_CRUISE_ALT,
					prof.legs[1].alt)
			assert.is_equal(9000, prof.legs[2].alt)
			assert.is_equal(200, prof.legs[1].cas)
			assert.is_true(math.abs(
				prof.legs[1].gs - 200) < 1e-9)
			-- 5km and 10km legs at 200 m/s
			assert.is_true(math.abs(
				prof.legs[1].time - 25) < 1e-9)
			assert.is_true(math.abs(
				prof.legs[2].time - 50) < 1e-9)
			assert.is_true(math.abs(prof.total - 75) < 1e-9)
		end)

		it("prices legs on their horizontal span", function()
			-- mid-route corners are sea-level placeholders
			-- while the origin flies at altitude: the leg time
			-- must be the horizontal ground distance over the
			-- ground speed, never the 3D span charging the
			-- altitude gap at cruise speed
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 5000), },
			}, }

			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 7620, z = 0, })
			assert.is_true(math.abs(
				prof.legs[1].time - 25) < 1e-9)
		end)

		it("floors a collapsed ground speed", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			-- a strong headwind collapsing the ground speed
			-- below the floor; the guard must hold the time
			-- math at the floor
			atmosphere.getWind = function()
				return { x = 0, y = 0, z = -160, }
			end
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 10000), },
			}, }

			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = utils.FW_CRUISE_ALT, z = 0, })
			assert.is_equal(50, prof.legs[1].gs)
			assert.is_equal(200, prof.legs[1].time)
		end)

		it("fails when performance desc data is missing",
		function()
			local agent = mkagent()
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 10000), },
			}, }

			assert.is_nil(utils.flightprofile(agent, path,
				{ x = 0, y = 0, z = 0, }))
		end)

		it("projects the flown prefix off the priced route",
		function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = {
				origin = vector.Vec3.new(0, 8000, 0),
				points = {
					{ pos = vector.Vec3.new(0, 0, 5000), },
					{ pos = vector.Vec3.new(0, 0, 15000),
					  alt = 9000, },
				},
			}

			-- the agent has flown the first leg and sits mid
			-- second: the priced route is the remaining 5 km
			-- leg only, the flown prefix dropped (the start sits
			-- within the climb floor of the commanded altitude,
			-- so no steps muddy the projection pins)
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 8000, z = 10000, })
			assert.is_equal(1, #prof.legs)
			assert.is_true(math.abs(prof.total - 25) < 1e-9)
			assert.is_equal(10000, prof.legs[1].a.z)
			assert.is_equal(15000, prof.legs[1].b.z)
			assert.is_equal(9000, prof.legs[1].alt)
			assert.is_equal(2, #prof.points)
			assert.is_equal("origin", prof.points[1].kind)
			assert.is_equal(10000, prof.points[1].pos.z)

			-- the stored head prices the full route: a
			-- fresh path projects to itself, nothing dropped
			prof = utils.flightprofile(agent, path,
				path.origin)
			assert.is_equal(2, #prof.legs)
			assert.is_true(math.abs(prof.total - 75) < 1e-9)
		end)

		it("prices a non-zero-altitude projection start", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = {
				origin = vector.Vec3.new(0, 8000, 0),
				points = {
					{ pos = vector.Vec3.new(0, 0, 5000), },
					{ pos = vector.Vec3.new(0, 0, 15000),
					  alt = 9000, },
				},
			}

			-- the projection is planar: an altitude on the
			-- pricing start neither breaks the nearest-segment
			-- search nor leaks into the horizontal time math
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 8000, z = 10000, })
			assert.is_equal(1, #prof.legs)
			assert.is_true(math.abs(prof.total - 25) < 1e-9)
			assert.is_equal(8000, prof.legs[1].a.y)
			assert.is_equal(8000, prof.points[1].pos.y)
		end)

		it("synthesizes climb steps from a low start", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 10000), },
			}, }

			-- a sea-level start climbs to the policy
			-- altitude in two equal fractions of the first
			-- leg's ground track, each step carrying its
			-- altitude as an explicit hint and turning as
			-- an ordinary corner waypoint
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 0, z = 0, })
			assert.is_equal(4, #prof.points)
			assert.is_equal(3, #prof.legs)
			assert.is_equal("origin", prof.points[1].kind)
			assert.is_equal("corner", prof.points[2].kind)
			assert.is_equal("corner", prof.points[3].kind)
			assert.is_nil(prof.points[4].kind)
			assert.is_true(math.abs(
				prof.points[2].alt - 7620/3) < 1e-9)
			assert.is_true(math.abs(
				prof.points[3].alt - 7620*2/3) < 1e-9)
			assert.is_true(math.abs(
				prof.points[2].pos.z - 10000/3) < 1e-9)
			assert.is_true(math.abs(
				prof.points[3].pos.z - 10000*2/3) < 1e-9)
			-- the stepped track prices every leg at the
			-- maximum flow rate: 10km at the CAS
			for i = 1, 3 do
				assert.is_equal(2, prof.legs[i].flow)
			end
			assert.is_true(math.abs(prof.total - 50) < 1e-9)
			assert.is_true(math.abs(prof.fuel - 100) < 1e-9)
		end)

		it("climbs without steps under the step minimum",
		function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 10000), },
			}, }

			-- a climb at or under 1000 m is not worth the
			-- step waypoints: the policy altitude holds and
			-- the route prices as one leg
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = utils.FW_CRUISE_ALT - 1000,
				  z = 0, })
			assert.is_equal(2, #prof.points)
			assert.is_equal(1, #prof.legs)

			-- one meter more to climb: the steps appear
			prof = utils.flightprofile(agent, path,
				{ x = 0, y = utils.FW_CRUISE_ALT - 1001,
				  z = 0, })
			assert.is_equal(4, #prof.points)
			assert.is_equal(3, #prof.legs)
		end)

		it("prices the residual climb overhead", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.climbrate  = 10
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			-- a 1km ground track against the 7620m climb:
			-- the leg-midpoint pricing underprices the
			-- vertical badly on a short track
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 1000), },
			}, }

			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 0, z = 0, })
			-- the stepped track takes 3 legs of 1000/3 m at
			-- the CAS: 5 s, while the derived climbrate
			-- budgets 762 s for the vertical
			local steptime = prof.legs[1].time +
					 prof.legs[2].time +
					 prof.legs[3].time
			assert.is_true(math.abs(steptime - 5) < 1e-9)
			-- the difference prices at the maximum flow
			-- rate and its time extends the total
			assert.is_true(math.abs(prof.total - 762) < 1e-9)
			assert.is_true(math.abs(prof.fuel - 2*762) < 1e-9)
		end)

		it("prices climb legs at the afterburner flow",
		function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, Kab = 1,
					    fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 10000), },
				{ pos = vector.Vec3.new(0, 0, 20000),
				  alt = 12192, },
			}, }

			-- the climb (the steps plus the tail to the
			-- first remaining fix) prices at Kab - worst
			-- case for the phase where the aircraft is
			-- heaviest - the cruise tail at the derated flow
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 0, z = 0, })
			assert.is_equal(4, #prof.legs)
			for i = 1, 3 do
				assert.is_equal(1, prof.legs[i].flow)
			end
			assert.is_true(math.abs(
				prof.legs[4].flow - 2*0.8) < 1e-9)
		end)

		it("derates the cruise flow 0.8 at 40000 ft", function()
			local agent = mkagent()
			agent.desc.reservefuel = 100
			agent.desc.cruisespeed = 200
			agent.desc.desc = { Kmax = 2, fuelMassMax = 3000, }
			local path = { points = {
				{ pos = vector.Vec3.new(0, 0, 20000),
				  alt = 12192, },
			}, }

			-- 12192 m is 40000 ft: the derate is exactly
			-- 0.8, the figure the old constant-altitude
			-- bingo fudge applied at every altitude
			local prof = utils.flightprofile(agent, path,
				{ x = 0, y = 12192, z = 0, })
			assert.is_equal(1, #prof.legs)
			assert.is_true(math.abs(
				prof.legs[1].flow - 2*0.8) < 1e-9)
			-- the flow-weighted fuel: the derated flow
			-- times the 10km traversal, not Kmax-everywhere
			assert.is_true(math.abs(prof.fuel -
				prof.legs[1].flow * prof.total) < 1e-9)
			assert.is_true(prof.fuel < 2*prof.total)
		end)
	end)

	describe("refuel_deficit", function()
		local groups_byname
		local orig_getbyname
		local orig_getdescbyname

		before_each(function()
			groups_byname = {}
			orig_getbyname = Group.getByName
			Group.getByName = function(name)
				return groups_byname[name]
			end
			orig_getdescbyname = Unit.getDescByName
			Unit.getDescByName = function(tname)
				return { Kmax = 2,
					 fuelMassMax = (tname == "F-15E")
						      and 4000 or 3000, }
			end
		end)

		after_each(function()
			Group.getByName = orig_getbyname
			Unit.getDescByName = orig_getdescbyname
		end)

		it("sums the fuel deficit over live units", function()
			local grp = mkgroup("alpha", 2, {
				mkunit("u1", { fuel = 0.5, }),
				mkunit("u2", { fuel = 0.2,
					       type = "F-15E", }),
			})
			groups_byname["alpha"] = grp
			local agent = Agent.fromGroup(grp)
			agent:setDescKey("refuelpct", 0.85)

			-- per-unit type masses: (0.85-0.5)*3000 +
			-- (0.85-0.2)*4000
			assert.is_equal((0.85-0.5)*3000 + (0.85-0.2)*4000,
				utils.refuel_deficit(agent))
		end)

		it("clamps deficits at zero and skips dead units",
		function()
			local grp = mkgroup("alpha", 2, {
				-- above refuelpct: contributes nothing
				mkunit("u1", { fuel = 0.9, }),
				-- gone from DCS: does not count
				mkunit("u2", { fuel = 0.0,
					       exist = false, }),
				mkunit("u3", { fuel = 0.5,
					       type = "F-15E", }),
			})
			groups_byname["alpha"] = grp
			local agent = Agent.fromGroup(grp)
			agent:setDescKey("refuelpct", 0.85)

			-- only u3 is short: (0.85-0.5)*4000
			assert.is_equal((0.85-0.5)*4000,
				utils.refuel_deficit(agent))
		end)

		it("is zero when every unit is at refuelpct", function()
			local grp = mkgroup("alpha", 2, {
				mkunit("u1", { fuel = 0.85, }),
			})
			groups_byname["alpha"] = grp
			local agent = Agent.fromGroup(grp)
			agent:setDescKey("refuelpct", 0.85)

			assert.is_equal(0, utils.refuel_deficit(agent))
		end)
	end)

	it("builds a tanker character fact from a service unit",
	function()
		local CharacterFact = require("dct.objects.CharacterFact")
		local grp = mkgroup("tanker-1", 2, {})
		local unit = mkunit("t1", { type = "KC-135",
					    x = 100, y = 2000,
					    z = 30000, })
		function unit:getGroup()
			return grp
		end

		local fact = utils.build_tanker_fact(unit, 2, 0.9)

		assert.is_true(fact:isa(CharacterFact))
		-- the fact is keyed by the tanker's group/agent name
		assert.is_equal("tanker-1", fact.object.value)
		assert.is_equal("KC-135", fact.objtype.value)
		assert.is_equal(0.9, fact.object.confidence)
		assert.are_same(vector.Vec3.new(100, 2000, 30000),
				fact:getPosition())
		assert.is_equal(2, fact:getOwner())
	end)
end)

describe("dct.ai.Agent aircraft behaviors", function()
	local Sensor = require("dct.interfaces.Sensor")
	local class  = require("dcsext.class")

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

describe("dct.ai.sensors.Aircraft", function()
	local ValueFact = require("dct.objects.ValueFact")
	local utils     = require("dct.ai.utils")
	local vector    = require("dcsext.vector")
	local dactions  = require("dct.ai.actions")
	local dgoals    = require("dct.ai.goals")
	local dsensors  = require("dct.ai.sensors")
	local Registry  = require("dct.ai.Registry")


	local function mkairagent(grp)
		local agent = Agent.fromGroup(grp)
		agent:addSensor("Aircraft")
		agent:setup()
		return agent
	end

	local groups_byname
	local orig_getbyname
	local orig_airbases
	local orig_ab_getbyname
	local orig_getdescbyname

	before_each(function()
		Registry.reset()
		dsensors.register()
		dactions.register()
		dgoals.register()

		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end

		-- two airbases at 10km and 20km from the origin
		orig_airbases = coalition.getAirbases
		coalition.getAirbases = function(--[[side]])
			local function mkbase(name, z)
				return { getName = function()
						return name end,
					 getPoint = function()
						return { x = 0, y = 0, z = z, }
					 end, }
			end
			return {
				mkbase("far", 20000),
				mkbase("near", 10000),
			}
		end
		orig_ab_getbyname = Airbase.getByName
		Airbase.getByName = function(name)
			local z = (name == "near") and 10000 or 20000
			return { getPoint = function()
					return { x = 0, y = 0, z = z, }
				 end, }
		end

		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 0.5, speedMax0 = 400,
				 speedMax = 400, fuelMassMax = 3000, }
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		coalition.getAirbases = orig_airbases
		Airbase.getByName = orig_ab_getbyname
		Unit.getDescByName = orig_getdescbyname
	end)

	it("appliesTo rejects non-aircraft agents", function()
		local desc = { attributes = {}, }
		local entry = Registry.resolve(Registry.KIND.SENSOR,
					       "Aircraft")
		assert.is_false(entry.appliesTo(desc))
		desc.attributes = { Air = true, }
		assert.is_true(entry.appliesTo(desc))
	end)

	it("seeds world state and options at setup, facts on the first pass",
	function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = true,
				       z = 10000, }),
			mkunit("u2", { fuel = 0.6, inair = true,
				       z = 10000, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		-- stubbed type info
		assert.are_same({ ["F-16C"] = 2, },
				agent:getDescKey("unitTypeCnt"))
		-- cruise is derived from the stub desc (speedMax0 400,
		-- no Kab): 0.75 * 400; the one pin of that derivation
		assert.is_equal(300, agent:getDescKey("cruisespeed"))
		-- reserve is derived: 20 min of Kmax 0.5; the one pin
		-- of that derivation
		assert.is_equal(600, agent:getDescKey("reservefuel"))
		assert.is_equal(0.85, agent:getDescKey("refuelpct"))

		-- default AI options applied to the group controller
		assert.is_equal(15, #grp._ctrl.options)
		assert.is_equal(AI.Option.Air.id.ROE,
				grp._ctrl.options[4].id)

		-- world state seeded from the live units
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)

		-- setup runs no periodic work: the cadence timer is
		-- un-armed until the first pass ends (arm-at-end), so
		-- no facts exist yet
		assert.is_nil(agent:getFact(Fact.KEYS.FUEL))
		assert.is_nil(agent:getFact(Fact.KEYS.BINGO))
		assert.is_false(agent:hasFact(utils.is_homebase_fact))

		-- the first update pass seeds the facts
		agent:update()

		-- facts seeded
		local fuel = agent:getFact(Fact.KEYS.FUEL)
		assert.is_true(fuel:isa(ValueFact))
		assert.is_equal(0.6, fuel.value.value)

		-- the agent stands at its nearest homebase: bingo is
		-- the reserve fraction alone, no route burn remains
		-- (single-closest homebase planning)
		local bingo = agent:getFact(Fact.KEYS.BINGO)
		assert.is_true(bingo:isa(ValueFact))
		assert.is_equal(
			agent:getDescKey("reservefuel") /
			agent:getDescKey("desc").fuelMassMax,
			bingo.value.value)

		assert.is_true(agent:hasFact(utils.is_homebase_fact))
	end)

	it("raises bingo with the route to the closest homebase",
	function()
		-- the agent sits 10km from the nearest base: the
		-- reserve plus the route out is strictly larger than
		-- the reserve alone at the homebase
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = true, }),
			mkunit("u2", { fuel = 0.6, inair = true, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		-- the first pass computes the facts
		agent:update()

		local bingo = agent:getFact(Fact.KEYS.BINGO)
		assert.is_true(bingo:isa(ValueFact))
		assert.is_true(bingo.value.value >
			       agent:getDescKey("reservefuel") /
			       agent:getDescKey("desc").fuelMassMax)
	end)

	it("marks the primary homebase CONTINUOUS, the divert OFF",
	function()
		-- the harness seeds the two closest coalition
		-- airbases: the 10km base (confidence 1) is the
		-- primary, the 20km base (confidence 0) the divert
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { inair = true, }),
		})
		groups_byname["alpha"] = grp
		dcsem.setTime(0)
		local agent = mkairagent(grp)
		agent:update()

		local primary, pkey = utils.find_best_fact(agent,
			utils.is_homebase_fact, utils.max_obj_confidence)
		assert.is_not_nil(primary)
		assert.is_equal(Fact.PATH.CONTINUOUS,
				primary:getPathNeeded())
		for key, fact in agent:iterateFacts(
			utils.is_homebase_fact) do
			if key ~= pkey then
				assert.is_equal(Fact.PATH.OFF,
						fact:getPathNeeded())
			end
		end
	end)

	it("promotes the divert when the primary homebase dies",
	function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { inair = true, }),
		})
		groups_byname["alpha"] = grp
		dcsem.setTime(0)
		local agent = mkairagent(grp)
		agent:update()

		local _, pkey = utils.find_best_fact(agent,
			utils.is_homebase_fact, utils.max_obj_confidence)
		local dkey
		for key in agent:iterateFacts(utils.is_homebase_fact) do
			if key ~= pkey then
				dkey = key
			end
		end
		assert.is_not_nil(dkey)
		assert.is_equal(Fact.PATH.OFF,
				agent:getFact(dkey):getPathNeeded())

		-- the deletion path is deleteFacts: the fact - mark
		-- included - dies and the generation bump
		-- invalidates every cached derivation over memory
		local gen = agent:getFactGen()
		local deleted = agent:deleteFacts(
			function(_, key)
				return key == pkey
			end)
		assert.is_not_nil(deleted[pkey])
		assert.is_true(agent:getFactGen() > gen)

		-- the next cadence pass promotes the divert
		dcsem.setTime(300)
		agent:update()
		assert.is_equal(Fact.PATH.CONTINUOUS,
				agent:getFact(dkey):getPathNeeded())
	end)

	it("re-marks the primary idempotently with no churn",
	function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { inair = true, }),
		})
		groups_byname["alpha"] = grp
		dcsem.setTime(0)
		local agent = mkairagent(grp)
		agent:update()

		local _, pkey = utils.find_best_fact(agent,
			utils.is_homebase_fact, utils.max_obj_confidence)
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact(pkey):getPathNeeded())

		-- an idempotent re-mark of the same state bumps
		-- nothing: the no-op contract the pass relies on
		local gen = agent:getFactGen()
		agent:markPath(pkey, Fact.PATH.CONTINUOUS)
		assert.is_equal(gen, agent:getFactGen())

		-- a steady-state cadence pass re-asserts the mark
		-- with no churn: its generation delta is exactly the
		-- pass's two fact rewrites (fuel, bingo) - the
		-- homebase re-mark contributes nothing
		dcsem.setTime(300)
		agent:update()
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact(pkey):getPathNeeded())
		assert.is_equal(gen + 2, agent:getFactGen())
	end)

	it("seeds cruisealt and climbrate from the desc table", function()
		-- afterburning type: the conservative 10000 ft/min
		-- climb, never the book VyMax; the cruise altitude is
		-- the policy fraction of the service ceiling - a 16 km
		-- ceiling commands 12800 m
		Unit.getDescByName = function()
			return { Kmax = 0.5, fuelMassMax = 3000,
				 speedMax0 = 400, speedMax = 400,
				 Hmax = 16000, VyMax = 250, Kab = 1, }
		end
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = true, }),
		})
		groups_byname["alpha"] = grp
		local agent = mkairagent(grp)
		assert.is_equal(50.8, agent:getDescKey("climbrate"))
		assert.is_equal(12800, agent:getDescKey("cruisealt"))

		-- non-afterburning type: 60 percent of the book figure;
		-- a low ceiling scales the cruise altitude with it
		Unit.getDescByName = function()
			return { Kmax = 0.5, fuelMassMax = 3000,
				 speedMax0 = 400, speedMax = 400,
				 Hmax = 8000, VyMax = 250, }
		end
		grp = mkgroup("bravo", 2, {
			mkunit("u2", { fuel = 0.8, inair = true, }),
		})
		groups_byname["bravo"] = grp
		agent = mkairagent(grp)
		assert.is_equal(0.6 * 250, agent:getDescKey("climbrate"))
		assert.is_equal(6400, agent:getDescKey("cruisealt"))

		-- missing VyMax: the low default, the conservative
		-- direction for fuel planning; missing Hmax falls back
		-- to the standard cruise altitude
		Unit.getDescByName = function()
			return { Kmax = 0.5, fuelMassMax = 3000,
				 speedMax0 = 400, speedMax = 400, }
		end
		grp = mkgroup("charlie", 2, {
			mkunit("u3", { fuel = 0.8, inair = true, }),
		})
		groups_byname["charlie"] = grp
		agent = mkairagent(grp)
		assert.is_equal(5, agent:getDescKey("climbrate"))
		assert.is_equal(7620, agent:getDescKey("cruisealt"))
	end)

	it("seeds bingo from the homebase path profile", function()
		-- the agent sits at the near base; give the best
		-- homebase fact a FlightPath-sensor-style route with a
		-- long detour: the bingo must price the profile's burn,
		-- not the straight line. The units cruise at the policy
		-- altitude so no climb steps muddy the relationship
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = true,
				       y = utils.FW_CRUISE_ALT, z = 10000, }),
			mkunit("u2", { fuel = 0.6, inair = true,
				       y = utils.FW_CRUISE_ALT, z = 10000, }),
		})
		groups_byname["alpha"] = grp
		local agent = mkairagent(grp)

		-- the arm-at-end contract: setup seeds nothing, so
		-- the homebase fact the profile is installed on
		-- exists only after the first update pass
		dcsem.setTime(0)
		agent:update()

		local home = utils.find_best_fact(agent,
			utils.is_homebase_fact, utils.max_obj_confidence)
		home.path = {
			points = {
				{ pos = vector.Vec3.new(0, 0, 50000),
				  kind = "corner", },
				{ pos = home:getPosition(),
				  kind = "overfly", alt = nil, },
			},
			origin = vector.Vec3.new(0, 0, utils.FW_CRUISE_ALT),
			sig = "",
			time = timer.getTime(),
		}

		-- 80km polyline at the cruisespeed the sensor derived;
		-- both legs price at the altitude-derated cruise flow,
		-- and the relationship derives from the same sources
		-- the code reads
		dcsem.setTime(300)
		agent:update()
		local bingo = agent:getFact(Fact.KEYS.BINGO)
		local alt = agent:getDescKey("cruisealt")
		local derate = math.max(0.5,
			1 - 0.005 * ((alt / 0.3048) / 1000))
		local expect = (agent:getDescKey("reservefuel") +
			derate * agent:getDescKey("desc").Kmax *
			(80000 / agent:getDescKey("cruisespeed"))) /
			agent:getDescKey("desc").fuelMassMax
		assert.is_equal(expect, bingo.value.value)
	end)

	it("seeds INAIR false for a grounded spawn", function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = false, }),
			mkunit("u2", { fuel = 0.6, inair = true, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		assert.is_false(agent:WS():get(WS.ID.INAIR).value)
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)
	end)

	it("refreshes facts on cadence without touching world state",
	function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.8, inair = true,
				       life = 100, life0 = 100, }),
			mkunit("u2", { fuel = 0.6, inair = true,
				       life = 100, life0 = 100, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)
		local sensor = agent._sensors[1]
		assert.is_true(sensor:isa(dsensors.Aircraft))

		-- the first pass runs immediately (the cadence timer
		-- starts un-armed) and seeds the facts, arming the
		-- timer at the end of the pass
		assert.is_true(sensor:update())
		assert.is_equal(0.6, agent:getFact(Fact.KEYS.FUEL).value.value)

		-- fuel burned between updates; the timer has not expired
		-- so no fact refresh happens
		grp._units[1]._fuel = 0.2
		grp._units[2]._fuel = 0.1
		dcsem.setTime(100)
		assert.is_false(sensor:update())
		assert.is_equal(0.6, agent:getFact(Fact.KEYS.FUEL).value.value)

		-- first expiry (300 s after the first pass): the fuel
		-- fact refreshes; sensors write no world state at
		-- runtime, so the setup-seeded INAIR symbol is untouched
		dcsem.setTime(300)
		assert.is_true(sensor:update())
		assert.is_equal(0.1, agent:getFact(Fact.KEYS.FUEL).value.value)
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)

		-- second expiry (600s): the expiry pass rebuilds the
		-- bingo fact. A unit
		-- landing is runtime Action territory: the sensor must
		-- not publish it even across a full expiry cycle
		local bingo0 = agent:getFact(Fact.KEYS.BINGO)
		grp._units[2]._inair = false
		grp._units[2]._life = 50
		dcsem.setTime(600)
		assert.is_true(sensor:update())
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)
		assert.are_not_equal(bingo0, agent:getFact(Fact.KEYS.BINGO))
	end)

	it("notifies the bus when all units die", function()
		local sinks = {}
		dcsem.setEventSinks(sinks)
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { inair = true, }),
			mkunit("u2", { inair = true, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)
		local sensor = agent._sensors[1]

		-- one unit dies: the group still has a live unit so it
		-- is not pruned and the agent stays operational
		grp._units[1]._life = 0
		dcsem.setTime(300)
		sensor:update()
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)
		assert.is_equal(0, #sinks)

		-- all units dead: the group has no live units, is pruned
		-- from the tracked set, and the emptied set concludes
		-- agent death with the bus notification
		grp._units[2]._life = 0
		dcsem.setTime(600)
		sensor:update()
		assert.is_true(agent:isDead())
		assert.is_equal(1, #sinks)
		assert.is_equal(event.ID.DCT_EVENT_DEAD, sinks[1].id)
		assert.is_equal(agent, sinks[1].initiator)
		dcsem.setEventSinks({})
	end)

	it("excludes dead units from the fuel fact and INAIR seed",
	function()
		local grp = mkgroup("alpha", 2, {
			-- live unit; lowest fuel among the live units
			mkunit("u1", { fuel = 0.9, inair = true, }),
			-- dead: life below 1 means dying, treated as dead
			mkunit("u2", { fuel = 0.0, inair = false,
				       life = 0, }),
			-- dying in the process of dying
			mkunit("u3", { fuel = 0.1, inair = false,
				       life = 0.5, }),
			-- gone: no longer exists in DCS
			mkunit("u4", { fuel = 0.2, inair = false,
				       exist = false, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		-- the first pass seeds the fuel fact over the live units
		agent:update()
		assert.is_equal(0.9,
			agent:getFact(Fact.KEYS.FUEL).value.value)
		-- the INAIR seed considers live units only: the grounded
		-- dead/dying/gone units must not drag it false
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)
	end)

	it("writes no world state at runtime, facts only", function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.9, inair = true, }),
			mkunit("u2", { fuel = 0.8, inair = true, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)
		local sensor = agent._sensors[1]
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)

		-- a unit lands: runtime INAIR maintenance belongs to the
		-- InAir action's event handlers, so the sensor expiry
		-- must leave the symbol alone and refresh only facts
		grp._units[1]._inair = false
		grp._units[1]._fuel = 0.7
		dcsem.setTime(300)
		sensor:update()
		assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		assert.is_equal(0.7,
			agent:getFact(Fact.KEYS.FUEL).value.value)
	end)

	it("prunes dead groups from the tracked set", function()
		local grpA = mkgroup("alpha", 2, {
			mkunit("a1", { fuel = 0.0, inair = true, }),
		})
		local grpB = mkgroup("bravo", 2, {
			mkunit("b1", { fuel = 0.7, inair = true, }),
			mkunit("b2", { fuel = 0.5, inair = false, }),
		})
		groups_byname["alpha"] = grpA
		groups_byname["bravo"] = grpB

		dcsem.setTime(0)
		local agent = Agent.fromGroup(grpA)
		agent:addGroup(grpB)
		agent:addSensor("Aircraft")
		agent:setup()

		-- the first pass seeds facts over the live units of
		-- both groups
		agent:update()
		assert.is_equal(0.0,
			agent:getFact(Fact.KEYS.FUEL).value.value)

		-- after expiry the dead group is pruned; the live group
		-- remains and solely drives the fuel fact now
		grpA._units[1]._life = 0
		dcsem.setTime(300)
		local sensor = agent._sensors[1]
		sensor:update()
		assert.is_nil(agent:getDescKey("groups")["alpha"])
		assert.is_true(agent:getDescKey("groups")["bravo"])
		assert.is_equal(WS.HEALTH.OPERATIONAL,
				agent:WS():get(WS.ID.HEALTH).value)
		assert.is_equal(0.5,
			agent:getFact(Fact.KEYS.FUEL).value.value)
	end)

	it("publishes giveable fuel for a Tankers-attribute agent",
	function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.9, inair = true, }),
			mkunit("u2", { fuel = 0.75, inair = true, }),
		})
		for _, u in ipairs(grp._units) do
			u._desc.attributes.Tankers = true
		end
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		-- the first pass publishes the giveable fact
		agent:update()

		local giveable = agent:getFact(Fact.KEYS.GIVEABLEFUEL)
		assert.is_true(giveable:isa(ValueFact))
		-- lowest fuel 0.75 x 3000 = 2250 kg minus bingo (from
		-- seeded homebases) and the seeded reserve
		local reserve = agent:getDescKey("reservefuel")
		local bingo_kg = agent:getFact(Fact.KEYS.BINGO).value.value * 3000
		assert.is_equal(2250 - bingo_kg - reserve, giveable.value.value)

		-- the raw fuel fraction fact is unchanged; the
		-- tanker's own RTB relevance needs it
		assert.is_equal(0.75,
			agent:getFact(Fact.KEYS.FUEL).value.value)
	end)

	it("publishes no giveable fuel for non-tankers", function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.9, inair = true, }),
		})
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)

		-- the first pass publishes nothing for a non-tanker
		agent:update()
		assert.is_nil(agent:getFact(Fact.KEYS.GIVEABLEFUEL))
	end)

	it("refreshes the giveable fact on each expiry", function()
		local grp = mkgroup("alpha", 2, {
			mkunit("u1", { fuel = 0.9, inair = true, }),
		})
		grp._units[1]._desc.attributes.Tankers = true
		groups_byname["alpha"] = grp

		dcsem.setTime(0)
		local agent = mkairagent(grp)
		local sensor = agent._sensors[1]

		-- the first pass seeds the giveable fact and arms the
		-- timer at the end of the pass
		assert.is_true(sensor:update())

		-- fuel burned; the timer has not expired so the
		-- giveable fact keeps its first-pass value
		grp._units[1]._fuel = 0.5
		dcsem.setTime(100)
		assert.is_false(sensor:update())
		local reserve = agent:getDescKey("reservefuel")
		local bingo_kg = agent:getFact(Fact.KEYS.BINGO).value.value * 3000
		assert.is_equal(2700 - bingo_kg - reserve,
			agent:getFact(Fact.KEYS.GIVEABLEFUEL).value.value)

		-- first expiry (300s): the giveable fact refreshes
		-- alongside the fuel fact
		dcsem.setTime(300)
		assert.is_true(sensor:update())
		local bingo_kg2 = agent:getFact(Fact.KEYS.BINGO).value.value * 3000
		local expected = 1500 - bingo_kg2 - reserve
		assert.is_true(math.abs(expected -
			agent:getFact(Fact.KEYS.GIVEABLEFUEL).value.value) < 1e-6)
	end)
end)

describe("dct.ai.sensors.FindTanker", function()
	local ValueFact     = require("dct.objects.ValueFact")
	local A2ARefuelGoal = require("dct.ai.goals.A2ARefuel")
	local vector        = require("dcsext.vector")
	local AgentTracker  = require("dct.systems.AgentTracker")
	local Registry      = require("dct.ai.Registry")
	local dsensors      = require("dct.ai.sensors")

	local groups_byname
	local orig_getbyname
	local orig_getdescbyname
	local orig_serviceproviders
	local providers
	local servicecalls
	local tankeragents
	local tracker

	before_each(function()
		Registry.reset()
		dsensors.register()

		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 0.5, fuelMassMax = 3000, }
		end
		providers = {}
		servicecalls = {}
		orig_serviceproviders = coalition.getServiceProviders
		coalition.getServiceProviders = function(side, service)
			servicecalls[#servicecalls + 1] = {
				side, service, }
			return providers
		end
		tankeragents = {}
		-- FindTanker resolves controlling agents through the
		-- singleton registry: clear any tracker memoized by an
		-- earlier test, then give this test its own tracker to
		-- register tanker agents with
		singleton.resetSingleton("AgentTracker")
		tracker = AgentTracker(2)
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		Unit.getDescByName = orig_getdescbyname
		coalition.getServiceProviders = orig_serviceproviders
		singleton.resetSingleton("AgentTracker")
	end)

	-- a fake controlling agent for a tanker; carries only the
	-- giveable-fuel fact the mass-balance gate reads, and is
	-- registered with the test's tracker so FindTanker's
	-- singleton-registry lookup resolves it
	local function mktankeragent(name, giveable)
		local agent = Agent(name, 2)
		agent:setFact(Fact.KEYS.GIVEABLEFUEL,
			      ValueFact(giveable, 1))
		tankeragents[name] = agent
		tracker:add(agent)
		return agent
	end

	-- fake service-list unit backed by a fake tanker group;
	-- mutating _opts moves the unit, the _ fields toggle its
	-- state exactly like mkunit fakes elsewhere in this file
	local function mkserviceunit(grpname, opts)
		opts = opts or {}
		local grp = { _name = grpname, }
		function grp:getName()
			return grp._name
		end
		local uopts = {
			type  = opts.type or "KC-135",
			x     = opts.x,
			y     = opts.y,
			z     = opts.z,
			inair = opts.inair,
			exist = opts.exist,
			life  = opts.life,
		}
		local u = mkunit(grpname.."-1", uopts)
		u._opts = uopts
		function u:getGroup()
			return grp
		end
		return u
	end

	-- receiver agent composed the way the AgentTracker will:
	-- the FindTanker sensor by its registered name (the sensor
	-- resolves controlling agents through the singleton
	-- registry)
	local function mkreceiver(units)
		local grp = mkgroup("receiver", 2, units)
		groups_byname["receiver"] = grp
		local agent = Agent.fromGroup(grp)
		agent:setDescKey("refuelpct", 0.85)
		agent:addSensor("FindTanker")
		agent:setup()
		return agent
	end

	-- the receiver's single A2ARefuel goal, when one is composed
	local function refuelgoal(agent)
		for _, goal in ipairs(agent:goals()) do
			if goal:isa(A2ARefuelGoal) then
				return goal
			end
		end
		return nil
	end

	-- receiver with one live unit short of the refuel target;
	-- its deficit is (0.85-0.5)*3000 = 1050 kg; the first update
	-- pass runs the composition (arm-at-end contract), so callers
	-- get an already-composed receiver
	local function mkrefuelreceiver()
		local agent = mkreceiver({
			mkunit("r1", { fuel = 0.5, inair = true, }),
		})
		agent:update()
		return agent
	end

	it("composes on the first update pass, not at setup", function()
		mktankeragent("tanker-1", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkreceiver({
			mkunit("r1", { fuel = 0.5, inair = true, }),
		})

		-- setup runs no composition: the cadence timer starts
		-- un-armed, so no discovery has run yet
		assert.is_nil(agent:getFact(agentkey("tanker-1")))
		assert.is_nil(refuelgoal(agent))

		-- the un-armed timer is due immediately: the first
		-- update, well before the 600 s cadence, runs the pass
		-- and arms the timer at its end
		dcsem.setTime(100)
		assert.is_true(agent._sensors[1]:update())
		assert.is_not_nil(agent:getFact(agentkey("tanker-1")))
		assert.is_not_nil(refuelgoal(agent))

		-- armed at t=100: between expiries the update is a
		-- cheap exit, so the next expiry measures pass-to-pass
		-- (only 550 of the 600 s have elapsed at t=650)
		dcsem.setTime(650)
		assert.is_false(agent._sensors[1]:update())
	end)

	it("composes one fact and goal for the nearest usable tanker",
	function()
		mktankeragent("tanker-far", 5000)
		mktankeragent("tanker-near", 5000)

		-- a multi-ship tanker group yields one fact
		local grp = { _name = "tanker-near", }
		function grp:getName()
			return grp._name
		end
		local function mkship(uopts)
			local u = mkunit("tanker-near-ship", uopts)
			function u:getGroup()
				return grp
			end
			return u
		end
		providers = {
			mkserviceunit("tanker-far", {
				z = 50000, inair = true, }),
			mkship({ type = "KC-135", x = 0, y = 5000,
				 z = 10000, inair = true, }),
			mkship({ type = "KC-135", z = 10000,
				 inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()

		-- discovery queried the receiver's coalition for
		-- tanker services
		assert.is_equal(1, #servicecalls)
		assert.is_equal(2, servicecalls[1][1])
		assert.is_equal(coalition.service.TANKER,
				servicecalls[1][2])

		-- one character fact keyed by the fact's own memory
		-- name; the first unit of the group supplies the
		-- position
		local fact = agent:getFact(agentkey("tanker-near"))
		assert.is_not_nil(fact)
		assert.is_equal("tanker-near", fact.object.value)
		assert.is_equal("KC-135", fact.objtype.value)
		assert.are_same(vector.Vec3.new(0, 5000, 10000),
				fact:getPosition())
		assert.is_nil(agent:getFact(agentkey("tanker-far")))

		-- exactly one A2ARefuel goal, targeting the near
		-- tanker
		local goals = {}
		for _, g in ipairs(agent:goals()) do
			if g:isa(A2ARefuelGoal) then
				goals[#goals + 1] = g
			end
		end
		assert.is_equal(1, #goals)
		assert.is_equal(agentkey("tanker-near"),
			goals[1]:WS():get(WS.ID.ATTARGET).value)
	end)

	it("marks the composed tanker fact CONTINUOUS", function()
		mktankeragent("tanker-1", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkreceiver({
			mkunit("r1", { fuel = 0.5, inair = true, }),
		})
		-- a foreign mark of the shape Mission:assign leaves
		-- on its target clone must survive composition
		-- untouched - the mission's target marking (Wave 1)
		-- is unaffected by the sensor's own mark
		agent:setFact("msn.target", Fact(Fact.TYPES.CHARACTER))
		agent:markPath("msn.target", Fact.PATH.CONTINUOUS)

		agent:update()

		local fact = agent:getFact(agentkey("tanker-1"))
		assert.is_not_nil(fact)
		assert.is_equal(Fact.PATH.CONTINUOUS,
				fact:getPathNeeded())
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact("msn.target"):getPathNeeded())
	end)

	it("retires the marked tanker fact when the pin changes",
	function()
		mktankeragent("tanker-1", 5000)
		mktankeragent("tanker-2", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
			mkserviceunit("tanker-2", {
				z = 50000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		local oldkey = agentkey("tanker-1")
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact(oldkey):getPathNeeded())

		-- the pinned tanker leaves the service list: retire
		-- deletes its character fact - mark included - before
		-- the replacement composes, so there is no demotion
		-- call to write and no stale mark outlives the fact
		providers = {
			mkserviceunit("tanker-2", {
				z = 50000, inair = true, }),
		}
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_nil(agent:getFact(oldkey))
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact(agentkey("tanker-2"))
				:getPathNeeded())
	end)

	it("re-asserts the pinned tanker's mark on each expiry",
	function()
		mktankeragent("tanker-1", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		local key = agentkey("tanker-1")

		-- an adoption cycle demoted the pinned fact (the
		-- escape hatch clears the old mark on plan change);
		-- the next expiry restores the invariant
		agent:markPath(key, Fact.PATH.OFF)
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact(key):getPathNeeded())
	end)

	it("skips dry, grounded, dead, and player tankers", function()
		-- dry: giveable below the receiver's 1050 kg deficit
		mktankeragent("tanker-dry", 500)
		mktankeragent("tanker-ground", 5000)
		mktankeragent("tanker-dead", 5000)
		-- player-flown: no controlling agent in the lookup
		providers = {
			mkserviceunit("tanker-dry", {
				z = 10000, inair = true, }),
			mkserviceunit("tanker-ground", {
				z = 10000, inair = false, }),
			mkserviceunit("tanker-dead", {
				z = 10000, inair = true, life = 0, }),
			mkserviceunit("tanker-player", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()

		assert.is_nil(agent:getFact(agentkey("tanker-dry")))
		assert.is_nil(agent:getFact(agentkey("tanker-ground")))
		assert.is_nil(agent:getFact(agentkey("tanker-dead")))
		assert.is_nil(agent:getFact(agentkey("tanker-player")))
		assert.is_nil(refuelgoal(agent))
	end)

	it("accepts a tanker at the giveable boundary", function()
		-- giveable exactly equals the receiver's deficit
		mktankeragent("tanker-1", 1050)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()

		assert.is_not_nil(agent:getFact(agentkey("tanker-1")))
		assert.is_not_nil(refuelgoal(agent))
	end)

	it("stays pinned across expiries refreshing position in place",
	function()
		mktankeragent("tanker-1", 5000)
		local unit = mkserviceunit("tanker-1", {
			z = 10000, inair = true, })
		providers = { unit, }

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		local fact = agent:getFact(agentkey("tanker-1"))
		local goal = refuelgoal(agent)
		assert.is_not_nil(fact)
		assert.is_not_nil(goal)

		-- the tanker moved on; next expiry refreshes the
		-- pinned fact's position in place and does not
		-- recompose the goal
		unit._opts.z = 60000
		dcsem.setTime(600)
		assert.is_true(agent._sensors[1]:update())

		assert.is_equal(fact, agent:getFact(agentkey("tanker-1")))
		assert.are_same(vector.Vec3.new(0, 0, 60000),
				fact:getPosition())
		assert.is_equal(goal, refuelgoal(agent))
	end)

	it("ignores a closer tanker while the pin stays usable",
	function()
		mktankeragent("tanker-1", 5000)
		mktankeragent("tanker-closer", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 20000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		local goal = refuelgoal(agent)
		assert.is_equal(agentkey("tanker-1"),
			goal:WS():get(WS.ID.ATTARGET).value)

		-- a marginally closer usable tanker appears: the pin
		-- holds, preventing mid-run plan churn
		providers = {
			mkserviceunit("tanker-1", {
				z = 20000, inair = true, }),
			mkserviceunit("tanker-closer", {
				z = 1000, inair = true, }),
		}
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_equal(goal, refuelgoal(agent))
		assert.is_nil(agent:getFact(agentkey("tanker-closer")))
	end)

	it("reselects when the pinned tanker dries up", function()
		mktankeragent("tanker-near", 5000)
		mktankeragent("tanker-far", 5000)
		providers = {
			mkserviceunit("tanker-near", {
				z = 10000, inair = true, }),
			mkserviceunit("tanker-far", {
				z = 50000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		assert.is_equal(agentkey("tanker-near"),
			refuelgoal(agent):WS():get(WS.ID.ATTARGET).value)

		-- the pinned tanker goes dry: reselect the far
		-- tanker, retiring the old fact and goal
		tankeragents["tanker-near"]:setFact(
			Fact.KEYS.GIVEABLEFUEL, ValueFact(500, 1))
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_nil(agent:getFact(agentkey("tanker-near")))
		assert.is_not_nil(agent:getFact(agentkey("tanker-far")))
		assert.is_equal(agentkey("tanker-far"),
			refuelgoal(agent):WS():get(WS.ID.ATTARGET).value)
	end)

	it("reselects when the pinned tanker lands", function()
		mktankeragent("tanker-near", 5000)
		mktankeragent("tanker-far", 5000)
		local nearunit = mkserviceunit("tanker-near", {
			z = 10000, inair = true, })
		providers = {
			nearunit,
			mkserviceunit("tanker-far", {
				z = 50000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		assert.is_equal(agentkey("tanker-near"),
			refuelgoal(agent):WS():get(WS.ID.ATTARGET).value)

		-- the pinned tanker lands: no longer usable
		nearunit._inair = false
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_nil(agent:getFact(agentkey("tanker-near")))
		assert.is_equal(agentkey("tanker-far"),
			refuelgoal(agent):WS():get(WS.ID.ATTARGET).value)
	end)

	it("retires the fact and goal when no tankers remain",
	function()
		mktankeragent("tanker-1", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		assert.is_not_nil(agent:getFact(agentkey("tanker-1")))
		assert.is_not_nil(refuelgoal(agent))

		providers = {}
		dcsem.setTime(600)
		agent._sensors[1]:update()

		assert.is_nil(agent:getFact(agentkey("tanker-1")))
		assert.is_nil(refuelgoal(agent))
	end)

	it("back-pressures between expiries", function()
		mktankeragent("tanker-1", 5000)
		providers = {
			mkserviceunit("tanker-1", {
				z = 10000, inair = true, }),
		}

		dcsem.setTime(0)
		local agent = mkrefuelreceiver()
		local sensor = agent._sensors[1]

		-- between expiries the update is a cheap no-op
		dcsem.setTime(100)
		assert.is_false(sensor:update())

		-- on the expiry the heavy composition work runs
		dcsem.setTime(600)
		assert.is_true(sensor:update())

		dcsem.setTime(700)
		assert.is_false(sensor:update())
	end)

	it("runs at order 30, between Aircraft and Planning",
	function()
		local FindTanker = require("dct.ai.sensors.FindTanker")
		local grp = mkgroup("receiver", 2, {})
		groups_byname["receiver"] = grp
		local agent = Agent.fromGroup(grp)
		local s = FindTanker(agent)
		assert.is_equal(30, s.order)
	end)
end)

describe("dct.ai.actions aircraft", function()
	local Action   = require("dct.interfaces.Action")
	local Goal     = require("dct.interfaces.Goal")
	local NodeFact = require("dct.objects.NodeFact")
	local ValueFact = require("dct.objects.ValueFact")
	local goap     = require("dcsext.containers.goap")
	local vector   = require("dcsext.vector")
	local utils    = require("dct.ai.utils")
	local dactions = require("dct.ai.actions")
	local dsensors = require("dct.ai.sensors")
	local Registry = require("dct.ai.Registry")
	local InAir    = dactions.InAir
	local Takeoff  = dactions.Takeoff
	local Land     = dactions.Land
	local FlytoNodeType = dactions.FlytoNodeType
	local FlytoNode   = dactions.FlytoNode
	local FlytoTarget = dactions.FlytoTarget
	local A2ARefuel    = dactions.A2ARefuel
	local Idle       = dactions.Idle

	local groups_byname
	local orig_getbyname
	local orig_ab_getbyname
	local orig_airbases
	local orig_getdescbyname

	before_each(function()
		Registry.reset()
		dactions.register()
		dsensors.register()

		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		orig_ab_getbyname = Airbase.getByName
		Airbase.getByName = function(--[[name]])
			return {
				getID = function() return 7 end,
				getDesc = function()
					return { category =
						Airbase.Category.AIRDROME, }
				end,
				getPoint = function()
					return { x = 0, y = 0, z = 15000, }
				end,
			}
		end
		-- two airbases at 10km and 20km from the origin, for
		-- agents that compose the Aircraft sensor
		orig_airbases = coalition.getAirbases
		coalition.getAirbases = function(--[[side]])
			local function mkbase(name, z)
				return { getName = function()
						return name end,
					 getPoint = function()
						return { x = 0, y = 0, z = z, }
					 end, }
			end
			return {
				mkbase("far", 20000),
				mkbase("near", 10000),
			}
		end
		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 0.5, fuelMassMax = 3000, }
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		Airbase.getByName = orig_ab_getbyname
		coalition.getAirbases = orig_airbases
		Unit.getDescByName = orig_getdescbyname
	end)

	local function mksimpleagent(grp, units)
		grp = grp or mkgroup("alpha", 2, units or {})
		groups_byname["alpha"] = grp
		local agent = Agent.fromGroup(grp)
		return agent, grp
	end

	-- an aircraft agent with the fuel-state desc keys seeded the
	-- way the Aircraft sensor would, so Flyto reachability has
	-- data to work with; the fuel fact is set directly since no
	-- sensor composes one
	local function mkflyingagent(units, fuelfrac)
		local agent = mksimpleagent(nil, units)
		agent:setDescKey("cruisespeed", 200)
		agent:setDescKey("desc", { Kmax = 2, fuelMassMax = 3000, })
		agent:setDescKey("reservefuel", 200)
		agent:setDescKey("refuelpct", 0.85)
		agent:setDescKey("unitTypeCnt", { ["F-16C"] = #units, })
		agent:setFact(Fact.KEYS.FUEL,
			      ValueFact(fuelfrac or 0.9, 1))
		return agent
	end

	-- attach the tagged-points path the FlightPath sensor would: a
	-- direct route whose overfly point is the fact's real position;
	-- tests needing a detour shape their own points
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

	-- attach the retpath the FlightPath sensor would: a direct leg home
	-- to the best homebase fact, origin implicit at the fact
	local function seed_retpath(fact, home)
		fact.retpath = {
			points = {
				{ pos = home:getPosition(),
				  kind = "overfly", alt = nil, },
			},
			sig = "",
			time = timer.getTime(),
		}
	end

	it("orders follow the category bands", function()
		local agent = mksimpleagent()

		-- Start (Takeoff) < Move (FlytoNode, FlytoNodeType,
		-- FlytoTarget) < Terminal (A2ARefuel, Idle, Land); the
		-- planner sequences categories by order and chooses
		-- within a category by preconditions and cost, so band
		-- mates share one value
		assert.is_equal(1, Takeoff(agent).order)
		assert.is_equal(10, FlytoNodeType(agent).order)
		assert.is_equal(10, FlytoNode(agent).order)
		assert.is_equal(10, FlytoTarget(agent).order)
		assert.is_equal(100, A2ARefuel(agent).order)
		assert.is_equal(100, Idle(agent).order)
		assert.is_equal(100, Land(agent).order)
	end)

	it("carries the TARGETDEAD reset with the ATTARGET wildcard",
	function()
		local agent = mksimpleagent()
		local m = FlytoTarget(agent)

		-- the wildcard matches the goal's specific target
		-- key; the reset re-scopes the kill symbol so a
		-- second-target plan always prices the terminal
		-- action (without it the move leg alone would
		-- satisfy the Attack goal after a completed strike)
		assert.is_equal(goap.Property.ANYHANDLE,
				m.effects:get(WS.ID.ATTARGET).value)
		assert.is_false(
			m.effects:get(WS.ID.TARGETDEAD).value)
	end)

	it("records the runtime target and reset on the move success",
	function()
		local CharacterFact =
			require("dct.objects.CharacterFact")
		local agent = mkflyingagent({
			mkunit("u1", { inair = true,
				       y = utils.FW_CRUISE_ALT, }), })
		local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
		hb:setPosition(vector.Vec3.new(0, 0, 100000))
		agent:setFact(nil, hb)
		local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP,
					   1, "KC-135")
		fact:setPosition(vector.Vec3.new(100, 5000, 20000))
		agent:setFact("tanker-1", fact)
		seed_path(fact)
		seed_retpath(fact, hb)

		local goal = Goal(goap.WorldState({
			goap.Property(WS.ID.ATTARGET, "tanker-1"),
		}))
		agent:setPlan({ getGoal = function()
			return goal end, })

		-- the runtime writes are the action bodies' job: the
		-- planner's synthesized states never touch the live
		-- world state
		assert.is_equal(-1,
			agent:WS():get(WS.ID.ATTARGET).value)

		local m = FlytoTarget(agent)
		m:enter()
		assert.is_equal(Action.Result.SUCCESS,
				m:isComplete())

		assert.is_equal("tanker-1",
				agent:WS():get(WS.ID.ATTARGET).value)
		assert.is_false(
			agent:WS():get(WS.ID.TARGETDEAD).value)
	end)

	it("does not re-plan the move leg once the target is recorded",
	function()
		local agent = mkflyingagent({
			mkunit("u1", { inair = true, }), })
		agent:WS():get(WS.ID.INAIR).value = true

		-- planner-mechanics pin: the gates are stubbed so the
		-- plan shape is the only thing under test
		local ft, ar = FlytoTarget(agent), A2ARefuel(agent)
		ft.checkProceduralPreconditions =
			function() return true end
		ar.checkProceduralPreconditions =
			function() return true end
		local graph = WS.Graph(agent, {
			Takeoff(agent), ft, ar,
		})
		local refuelgoal = Goal(goap.WorldState({
			goap.Property(WS.ID.INAIR, true),
			goap.Property(WS.ID.ATTARGET,
				      "Group.tanker-1"),
			goap.Property(WS.ID.STANCE,
				      WS.STANCE.REFUELING),
		}))

		-- with the runtime ATTARGET value recorded (the
		-- move's success wrote it), the refuel goal prices
		-- the terminal action alone - a mid-refuel replan no
		-- longer re-commands the route
		agent:WS():get(WS.ID.ATTARGET).value = "Group.tanker-1"
		local _, actions = goap.find_plan(graph, agent:WS(),
			refuelgoal:WS(), nil, nil, true)
		assert.is_equal(1, #actions)
		assert.is_true(actions[1]:isa(A2ARefuel))

		-- before the move's success the symbol is unset and
		-- the replan re-commands the route (the old behavior)
		agent:WS():get(WS.ID.ATTARGET).value = -1
		local _, replan = goap.find_plan(graph, agent:WS(),
			refuelgoal:WS(), nil, nil, true)
		assert.is_equal(2, #replan)
		assert.is_true(replan[1]:isa(FlytoTarget))
		assert.is_true(replan[2]:isa(A2ARefuel))
	end)

	describe("Idle", function()
		it("dispatches orbit for an in-air aircraft", function()
			local agent = mksimpleagent(nil, {
				mkunit("u1", { inair = true, }), })
			agent:setDescKey("cruisespeed", 200)

			Idle(agent):enter()

			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)
			assert.is_equal("Orbit",
				grp._ctrl.settasks[1].id)
			assert.is_true(agent:WS():get(WS.ID.IDLE).value)
		end)

		it("commands hold for a ground unit", function()
			local agent = mksimpleagent(nil, {
				mkunit("g1", {
					desc = { attributes =
					{ ["Ground Units"] = true, }, }, }),
			})

			Idle(agent):enter()

			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)
			assert.is_equal("Hold",
				grp._ctrl.settasks[1].id)
			assert.is_true(agent:WS():get(WS.ID.IDLE).value)
		end)

		it("sets only the symbol for agents of neither category",
		function()
			-- no units, no category attributes: no task is
			-- dispatched and the IDLE symbol still stands
			local agent = mksimpleagent(nil, {})

			Idle(agent):enter()

			assert.is_equal(0,
				#groups_byname["alpha"]._ctrl.settasks)
			assert.is_true(agent:WS():get(WS.ID.IDLE).value)
		end)
	end)

	describe("InAir", function()
		it("folds mixed unit states into INAIR", function()
			local u1 = mkunit("u1", { inair = false, })
			local u2 = mkunit("u2", { inair = false, })
			local agent = mksimpleagent(nil, { u1, u2, })
			local a = InAir(agent, 1, {}, {}, 1)
			a:enter()

			-- no unit in air: false
			a:processChangeState()
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)

			-- mixed state leaves the symbol unchanged
			u1._inair = true
			a:enter()
			a:processChangeState()
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)

			-- all units in air: true
			a:onEvent({ id = world.event.S_EVENT_TAKEOFF,
				    initiator = u2, })
			a:processChangeState()
			assert.is_true(agent:WS():get(WS.ID.INAIR).value)

			-- mixed again: unchanged (still true)
			a:onEvent({ id = world.event.S_EVENT_LAND,
				    initiator = u1, })
			a:processChangeState()
			assert.is_true(agent:WS():get(WS.ID.INAIR).value)

			-- none in air: false
			a:onEvent({ id = world.event.S_EVENT_LAND,
				    initiator = u2, })
			a:processChangeState()
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)

			-- a dead unit drops out of the tracking; the
			-- remaining unit is in air
			a:onEvent({ id = world.event.S_EVENT_TAKEOFF,
				    initiator = u2, })
			a:onEvent({ id = world.event.S_EVENT_DEAD,
				    initiator = u1, })
			a:processChangeState()
			assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		end)

		it("an empty tracked set leaves INAIR unchanged", function()
			local u1 = mkunit("u1", { inair = false, })
			local u2 = mkunit("u2", { inair = false, })
			local agent = mksimpleagent(nil, { u1, u2, })
			local t = Takeoff(agent)
			t:enter()
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)

			-- all units die: the tracking set empties and the
			-- fold must leave the symbol unchanged; reading an
			-- empty set as "all airborne" would let a dead
			-- group complete takeoff
			t:onEvent({ id = world.event.S_EVENT_DEAD,
				    initiator = u1, })
			t:onEvent({ id = world.event.S_EVENT_DEAD,
				    initiator = u2, })
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)
			assert.is_equal(Action.Result.CONTINUE,
					t:isComplete())
		end)
	end)

	describe("Takeoff", function()
		it("waits for all units to be airborne", function()
			local u1 = mkunit("u1", { inair = false, })
			local u2 = mkunit("u2", { inair = false, })
			local agent = mksimpleagent(nil, { u1, u2, })
			local t = Takeoff(agent)
			t:enter()

			assert.is_equal(Action.Result.CONTINUE,
					t:isComplete())

			-- mixed: still waiting
			u1._inair = true
			t:enter()
			assert.is_equal(Action.Result.CONTINUE,
					t:isComplete())

			-- all airborne: complete
			t:onEvent({ id = world.event.S_EVENT_TAKEOFF,
				    initiator = u2, })
			assert.is_equal(Action.Result.SUCCESS,
					t:isComplete())
			assert.is_true(agent:WS():get(WS.ID.INAIR).value)
		end)
	end)

	describe("Land", function()
		it("captures the landing route on the controller",
		function()
			local u1 = mkunit("u1", { inair = true, y = 3000, })
			local u2 = mkunit("u2", { inair = true, y = 3000, })
			local agent = mksimpleagent(nil, { u1, u2, })
			agent:setDescKey("cruisespeed", 200)

			-- destination airbase 15km away at sea level;
			-- in-range distance at 3000m altitude is
			-- (3000/305)*2908 + 9300 ~= 37905 so the group
			-- is in-range immediately. The destination
			-- authority is the plan goal's ATNODETYPE - the
			-- same resolution the plan-time mission check
			-- performs - never the desc table
			local dest = NodeFact("Kobuleti", 1,
					      NodeFact.TYPES.HOMEBASE)
			dest:setPosition(vector.Vec3.new(0, 0, 15000))
			agent:setFact(nil, dest)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })
			assert.is_nil(agent:getDescKey("destination"))

			local land = Land(agent)
			land:enter()
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())

			-- formation option + mission route on the
			-- group controller
			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.options)
			assert.is_equal(1, #grp._ctrl.settasks)

			local task = grp._ctrl.settasks[1]
			assert.is_equal("Mission", task.id)
			assert.is_true(task.params.airborne)
			local points = task.params.route.points
			assert.is_equal(3, #points)
			assert.is_equal("Start", points[1].name)
			assert.is_equal("Terminal", points[2].name)
			assert.is_equal("Land", points[3].name)
			assert.is_equal(7, points[3].airdromeId)

			-- units land: the action completes and clears
			-- the destination
			land:onEvent({ id = world.event.S_EVENT_LAND,
				       initiator = u1, })
			land:onEvent({ id = world.event.S_EVENT_LAND,
				       initiator = u2, })
			assert.is_equal(Action.Result.SUCCESS,
					land:isComplete())
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)
			-- the action drops its destination reference;
			-- the plan goal stays the destination authority
			-- and the desc channel remains empty
			assert.is_nil(land.destination)
			assert.is_nil(agent:getDescKey("destination"))
		end)

		it("completes on its own per-unit fold, not the symbol",
		function()
			local u1 = mkunit("u1", { inair = true,
						  y = 3000, })
			-- landed before the action ever ran; the mixed
			-- spawn seeds WS INAIR false at setup
			local u2 = mkunit("u2", { inair = false, y = 0, })
			local agent = mksimpleagent(nil, { u1, u2, })
			agent:addSensor("Aircraft")
			agent:setup()
			agent:setDescKey("cruisespeed", 200)

			local dest = NodeFact("Kobuleti", 2,
					      NodeFact.TYPES.HOMEBASE)
			dest:setPosition(vector.Vec3.new(0, 0, 15000))
			agent:setFact(nil, dest)
			-- the plan goal's ATNODETYPE names the
			-- recovery; the confidence outranks the
			-- sensor-seeded airbase facts so the type
			-- scan deterministically resolves this one
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
					return goal end,
				execute = function(--[[self]]) end, })

			local land = Land(agent)
			land:enter()
			-- reach the fold: in-range, route commanded
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())

			-- the WS symbol is false but a unit is still
			-- airborne: trusting the symbol would claim
			-- success here (the review's blocker probe)
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())

			-- a sensor expiry writes no world state, so the
			-- completion state is unchanged across it
			u1._fuel = 0.5
			dcsem.setTime(310)
			agent:update()
			assert.is_equal(Action.Result.CONTINUE,
					land:isComplete())

			-- the last airborne unit lands: the fold
			-- completes and the exit state leaves INAIR
			-- false (Plan:execute applies no effects on pop,
			-- so the action must leave the symbol right)
			land:onEvent({ id = world.event.S_EVENT_LAND,
				       initiator = u1, })
			assert.is_equal(Action.Result.SUCCESS,
					land:isComplete())
			assert.is_false(agent:WS():get(WS.ID.INAIR).value)
			assert.is_nil(land.destination)
		end)

		it("gates the recovery on outbound, approach, reserve",
		function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.9)
			-- a distant homebase the landing site owes a
			-- return leg to: the landing site prices none,
			-- the plan ends on the ground
			local hb = NodeFact("far", 1,
					    NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = NodeFact("Kobuleti", 2,
					      NodeFact.TYPES.HOMEBASE)
			fact:setPosition(vector.Vec3.new(0, 0, 10000))
			seed_path(fact)
			seed_retpath(fact, hb)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))

			local land = Land(agent)
			-- the approach allowance: 120 s of maximum flow
			-- at the acting type's Kmax, fuel expended
			-- never a gain, agent-level context only
			assert.is_equal(2*120, land:cost())

			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly outbound + approach + reserve: the
			-- mission is feasible even though the 100km leg
			-- home is not
			agent:setFact(Fact.KEYS.FUEL,
				ValueFact((prof.fuel + land:cost() +
					   reserve)/massmax, 1))
			assert.is_true(land:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unplannable
			agent:setFact(Fact.KEYS.FUEL,
				ValueFact((prof.fuel + land:cost() +
					   reserve - 1)/massmax, 1))
			assert.is_false(land:checkProceduralPreconditions(
				goal:WS()))
		end)
	end)

	describe("FlytoNodeType", function()
		local function mkgoal(nodetype)
			return Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE, nodetype),
			}))
		end

		it("checks node-type facts procedurally", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local g = FlytoNodeType(agent)
			local goal = mkgoal(NodeFact.TYPES.HOMEBASE)

			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))

			local fact = NodeFact("Kobuleti", 1,
					      NodeFact.TYPES.HOMEBASE)
			fact:setPosition(vector.Vec3.new(0, 0, 15000))
			agent:setFact(nil, fact)

			-- a positioned fact without a Path-sensor route
			-- is not a plannable destination: the gate
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))

			seed_path(fact)
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- facts without a position do not count: a
			-- fresh agent holding ONLY the positionless
			-- fact must be rejected
			local agent2 = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local g2 = FlytoNodeType(agent2)
			local nopos = NodeFact("Tbilisi", 1,
					       NodeFact.TYPES.HOMEBASE)
			agent2:setFact(nil, nopos)
			assert.is_false(g2:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("routes to the best matching fact", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true,
					       y = utils.FW_CRUISE_ALT, }), })
			local fact = NodeFact("Kobuleti", 1,
					      NodeFact.TYPES.HOMEBASE)
			fact:setPosition(vector.Vec3.new(100, 500, 15000))
			seed_path(fact)
			agent:setFact(nil, fact)

			local goal = mkgoal(NodeFact.TYPES.HOMEBASE)
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			g:enter()
			assert.is_equal(Action.Result.SUCCESS,
					g:isComplete())
			-- the destination authority is the plan goal;
			-- the desc "destination" channel is gone
			assert.is_nil(agent:getDescKey("destination"))

			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)
			local task = grp._ctrl.settasks[1]
			assert.is_equal("Mission", task.id)
			local points = task.params.route.points
			-- the origin leads, the overfly destination
			-- closes the route
			assert.is_equal(2, #points)
			assert.is_equal(0, points[1].x)
			assert.is_equal(100, points[2].x)
			assert.is_equal(
				AI.Task.WaypointType.TURNING_POINT,
				points[1].action)
			assert.is_equal(
				AI.Task.TurnMethod.FLY_OVER_POINT,
				points[2].action)
			-- speeds and altitudes come from the computed
			-- legs: the reference atmosphere lands the level
			-- leg's ground speed on the 200 CAS cruisespeed
			assert.is_true(math.abs(points[1].speed -
				200) < 1e-9)
			assert.is_true(math.abs(points[2].speed -
				200) < 1e-9)
			assert.is_equal(7620, points[2].alt)
			assert.is_equal(AI.Task.AltitudeType.BARO,
					points[1].alt_type)
		end)

		it("fails when the plan goal has no matching fact",
		function()
			-- live position and fuel so the missing fact is
			-- the only reason the check can fail
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local goal = mkgoal(NodeFact.TYPES.HOMEBASE)
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			g:enter()
			assert.is_equal(Action.Result.FAIL, g:isComplete())
		end)

		it("renders the climb steps as waypoints", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local fact = NodeFact("Kobuleti", 1,
					      NodeFact.TYPES.HOMEBASE)
			fact:setPosition(vector.Vec3.new(0, 0, 10000))
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = mkgoal(NodeFact.TYPES.HOMEBASE)
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			g:enter()
			assert.is_equal(Action.Result.SUCCESS,
					g:isComplete())

			-- the profile's step points fly as ordinary
			-- TURNING_POINT waypoints, each at its departing
			-- leg's commanded altitude; the destination
			-- overflies
			local points = groups_byname["alpha"]
				._ctrl.settasks[1].params.route.points
			assert.is_equal(4, #points)
			assert.is_true(math.abs(points[1].alt -
				7620/3) < 1e-9)
			assert.is_true(math.abs(points[2].alt -
				7620*2/3) < 1e-9)
			assert.is_equal(7620, points[3].alt)
			assert.is_equal(7620, points[4].alt)
			assert.is_equal(
				AI.Task.WaypointType.TURNING_POINT,
				points[2].action)
			assert.is_equal(
				AI.Task.TurnMethod.FLY_OVER_POINT,
				points[4].action)
		end)
	end)

	describe("FlytoNode", function()
		it("checks the goal's node fact procedurally", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = NodeFact("tanker-1", 1,
					      NodeFact.TYPES.INVALID)
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, fact),
			}))

			local m = FlytoNode(agent)
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))

			agent:setFact(nil, fact)
			-- positioned but pathless is still unplannable
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))
			seed_path(fact)
			-- the move prices outbound plus the minimum
			-- reserve only: no return leg is needed to
			-- plan the move itself - the mission split
			-- belongs to the terminal action
			assert.is_true(m:checkProceduralPreconditions(
				goal:WS()))

			-- facts without a position do not count
			local nopos = NodeFact("tanker-2", 1,
					       NodeFact.TYPES.INVALID)
			local goal2 = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, nopos),
			}))
			agent:setFact(nil, nopos)
			assert.is_false(m:checkProceduralPreconditions(
				goal2:WS()))
		end)

		it("routes to the goal's node fact", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true,
					       y = utils.FW_CRUISE_ALT, }), })
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = NodeFact("tanker-1", 1,
					      NodeFact.TYPES.INVALID)
			fact:setPosition(vector.Vec3.new(100, 5000, 20000))
			agent:setFact(nil, fact)

			seed_path(fact)
			seed_retpath(fact, hb)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, fact),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local m = FlytoNode(agent)
			m:enter()
			assert.is_equal(Action.Result.SUCCESS,
					m:isComplete())
			-- the destination authority is the plan goal;
			-- the desc "destination" channel is gone
			assert.is_nil(agent:getDescKey("destination"))

			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)
			local points =
				grp._ctrl.settasks[1].params.route.points
			assert.is_equal(2, #points)
			assert.is_equal(7620, points[2].alt)
		end)

		it("fails when the goal's fact left memory", function()
			-- live position and fuel so the missing fact is
			-- the only reason the check can fail
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local fact = NodeFact("tanker-1", 1,
					      NodeFact.TYPES.INVALID)
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, fact),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local m = FlytoNode(agent)
			m:enter()
			assert.is_equal(Action.Result.FAIL, m:isComplete())
		end)
	end)

	describe("FlytoTarget", function()
		local CharacterFact = require("dct.objects.CharacterFact")

		it("checks the goal's character fact procedurally",
		function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))

			local m = FlytoTarget(agent)
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))

			agent:setFact("tanker-1", fact)
			-- positioned but pathless is still unplannable
			assert.is_false(m:checkProceduralPreconditions(
				goal:WS()))
			seed_path(fact)
			-- the move prices outbound plus the minimum
			-- reserve only: no return leg is needed to
			-- plan the move itself - the mission split
			-- belongs to the terminal action
			assert.is_true(m:checkProceduralPreconditions(
				goal:WS()))

			-- facts without a position do not count
			local nopos = CharacterFact("tanker-2", Fact.OBJKIND.GROUP, 1,
						     "KC-135")
			local goal2 = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-2"),
			}))
			agent:setFact("tanker-2", nopos)
			assert.is_false(m:checkProceduralPreconditions(
				goal2:WS()))
		end)

		it("routes to the goal's character fact", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true,
					       y = utils.FW_CRUISE_ALT, }), })
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(100, 5000, 20000))
			agent:setFact("tanker-1", fact)
			seed_path(fact)
			seed_retpath(fact, hb)

			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local m = FlytoTarget(agent)
			m:enter()
			assert.is_equal(Action.Result.SUCCESS,
					m:isComplete())

			-- FlytoTarget feeds no terminal action; the
			-- destination desc key must stay untouched
			assert.is_nil(agent:getDescKey("destination"))

			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)
			local task = grp._ctrl.settasks[1]
			assert.is_equal("Mission", task.id)
			local points = task.params.route.points
			assert.is_equal(2, #points)
			assert.is_equal(7620, points[2].alt)
		end)

		it("fails when the goal's fact left memory", function()
			-- live position and fuel so the missing fact is
			-- the only reason the check can fail
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local m = FlytoTarget(agent)
			m:enter()
			assert.is_equal(Action.Result.FAIL, m:isComplete())
		end)
	end)

	describe("A2ARefuel", function()
		local CharacterFact = require("dct.objects.CharacterFact")

		it("gates on the Refuelable attribute", function()
			local entry = Registry.resolve(
				Registry.KIND.ACTION, "A2ARefuel")
			assert.is_false(entry.appliesTo({ }))
			assert.is_false(entry.appliesTo(
				{ attributes = { Air = true, }, }))
			assert.is_true(entry.appliesTo(
				{ attributes = { Refuelable = true, }, }))
		end)

		it("completes when the fuel fact reaches the target",
		function()
			local agent = mksimpleagent()

			local r = A2ARefuel(agent)
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())

			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))
			assert.is_equal(Action.Result.SUCCESS,
					r:isComplete())
		end)

		it("checks the goal's tanker procedurally", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			-- the mission fuel gate prices the route the
			-- FlightPath sensor seeded
			seed_path(fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))

			local r = A2ARefuel(agent)

			-- the character fact is missing from memory
			assert.is_false(r:checkProceduralPreconditions(
				goal:WS()))

			-- the fact is known but the tanker group is gone
			agent:setFact("tanker-1", fact)
			assert.is_false(r:checkProceduralPreconditions(
				goal:WS()))

			-- the tanker is alive but grounded
			local tgrp = mkgroup("tanker-1", 2, {
				mkunit("t1", { inair = false, }),
			})
			groups_byname["tanker-1"] = tgrp
			assert.is_false(r:checkProceduralPreconditions(
				goal:WS()))

			-- the tanker is live and airborne
			tgrp._units[1]._inair = true
			assert.is_true(r:checkProceduralPreconditions(
				goal:WS()))

			-- facts without a position do not count
			fact.position = nil
			assert.is_false(r:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("prices the join-up hold as its on-task cost",
		function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.9)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 0, 10000))
			seed_path(fact)
			agent:setFact("tanker-1", fact)
			groups_byname["tanker-1"] = mkgroup("tanker-1",
				2, { mkunit("t1", { inair = true, }), })
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))

			local r = A2ARefuel(agent)
			-- the join-up and formation hold: a fixed
			-- expenditure, never a gain (the receiver's
			-- tanking must not price negative) and
			-- agent-level context only
			assert.is_equal(50, r:cost())

			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly outbound + hold + reserve: the refuel
			-- plan ends at the tanker, no return leg priced
			agent:setFact(Fact.KEYS.FUEL,
				ValueFact((prof.fuel + r:cost() +
					   reserve)/massmax, 1))
			assert.is_true(r:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unplannable
			agent:setFact(Fact.KEYS.FUEL,
				ValueFact((prof.fuel + r:cost() +
					   reserve - 1)/massmax, 1))
			assert.is_false(r:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("waits for join-up before commanding Refueling",
		function()
			local z = 0
			local recv = mkunit("r1", { inair = true, })
			function recv:getPoint()
				return { x = 0, y = 5000, z = z, }
			end
			local agent = mksimpleagent(nil, { recv, })
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			agent:setFact("tanker-1", fact)
			local tgrp = mkgroup("tanker-1", 2, {
				mkunit("t1", { inair = true, }),
			})
			groups_byname["tanker-1"] = tgrp

			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local r = A2ARefuel(agent)
			r:enter()

			-- outside the 5NM join-up range: no task is
			-- commanded, the FlytoTarget route keeps flying
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			local grp = groups_byname["alpha"]
			assert.is_equal(0, #grp._ctrl.settasks)

			-- the receiver closes: the Refueling task replaces
			-- the route on the receiver's controller
			z = 19000
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			assert.is_equal(1, #grp._ctrl.settasks)
			assert.is_equal("Refueling",
				grp._ctrl.settasks[1].id)
			-- the tanker's controller is untouched
			assert.is_equal(0, #tgrp._ctrl.settasks)

			-- the task is commanded exactly once
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			assert.is_equal(1, #grp._ctrl.settasks)
		end)

		it("fails on enter when the tanker fact is missing",
		function()
			local agent = mksimpleagent()
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local r = A2ARefuel(agent)
			r:enter()
			assert.is_equal(Action.Result.FAIL, r:isComplete())

			-- FAIL is final even when the fuel fact is high,
			-- and no hold is commanded
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))
			assert.is_equal(Action.Result.FAIL, r:isComplete())
			local grp = groups_byname["alpha"]
			assert.is_equal(0, #grp._ctrl.settasks)
		end)

		it("defaults the target fuel state from refuelpct",
		function()
			local agent = mksimpleagent()
			agent:setDescKey("refuelpct", 0.8)
			assert.is_equal(0.8, A2ARefuel(agent).tgtFuelState)
		end)

		it("follows the tanker once on the success transition",
		function()
			local z = 0
			local recv = mkunit("r1", { inair = true, })
			function recv:getPoint()
				return { x = 0, y = 5000, z = z, }
			end
			local agent = mksimpleagent(nil, { recv, })
			agent:setDescKey("refuelpct", 0.85)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			agent:setFact("tanker-1", fact)
			local tgrp = mkgroup("tanker-1", 2, {
				mkunit("t1", { inair = true, }),
			})
			groups_byname["tanker-1"] = tgrp
			function tgrp:getID()
				return 42
			end

			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local r = A2ARefuel(agent)
			r:enter()
			local grp = groups_byname["alpha"]

			-- outside the join-up range and below target:
			-- CONTINUE and the FlytoTarget route keeps flying
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.5, 1))
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			assert.is_equal(0, #grp._ctrl.settasks)

			-- the receiver closes: Refueling replaces the route
			z = 19000
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			assert.is_equal(1, #grp._ctrl.settasks)

			-- fuel reaches refuelpct: SUCCESS and the Follow
			-- hold commanded exactly once, on the receiver's
			-- controller, referencing the tanker group
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))
			assert.is_equal(Action.Result.SUCCESS,
					r:isComplete())
			assert.is_equal(2, #grp._ctrl.settasks)
			assert.is_equal("Follow",
				grp._ctrl.settasks[2].id)
			assert.is_equal(42,
				grp._ctrl.settasks[2].params.groupId)

			-- the success transition fires once; repeat
			-- polls do not re-command the hold
			assert.is_equal(Action.Result.SUCCESS,
					r:isComplete())
			assert.is_equal(2, #grp._ctrl.settasks)
		end)

		it("succeeds without the hold when the tanker is gone",
		function()
			local z = 0
			local recv = mkunit("r1", { inair = true, })
			function recv:getPoint()
				return { x = 0, y = 5000, z = z, }
			end
			local agent = mksimpleagent(nil, { recv, })
			agent:setDescKey("refuelpct", 0.85)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			agent:setFact("tanker-1", fact)
			local tgrp = mkgroup("tanker-1", 2, {
				mkunit("t1", { inair = true, }),
			})
			groups_byname["tanker-1"] = tgrp

			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local r = A2ARefuel(agent)
			r:enter()

			-- close with the tanker so Refueling is commanded
			z = 19000
			assert.is_equal(Action.Result.CONTINUE,
					r:isComplete())
			local grp = groups_byname["alpha"]
			assert.is_equal(1, #grp._ctrl.settasks)

			-- the tanker leaves the world before the
			-- action completes: skip the hold, still succeed
			groups_byname["tanker-1"] = nil
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))
			assert.is_equal(Action.Result.SUCCESS,
					r:isComplete())
			assert.is_equal(1, #grp._ctrl.settasks)
		end)

		it("fails when the tanker fact leaves memory before join-up",
		function()
			local recv = mkunit("r1", { inair = true, })
			local agent = mksimpleagent(nil, { recv, })
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 5000, 20000))
			agent:setFact("tanker-1", fact)

			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local r = A2ARefuel(agent)
			r:enter()

			-- the tanker fact retires while the receiver is
			-- still closing: fail instead of tasking against
			-- a stale point
			agent:deleteFacts(function(f, key)
				return f == fact and key == "tanker-1"
			end)
			assert.is_equal(Action.Result.FAIL, r:isComplete())

			-- FAIL is final even when the fuel fact is high
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.9, 1))
			assert.is_equal(Action.Result.FAIL, r:isComplete())
		end)
	end)

	describe("Flyto", function()
		local CharacterFact =
			require("dct.objects.CharacterFact")

		-- burn and reserve figures assume the mkflyingagent
		-- desc seeds: Kmax 2, fuelMassMax 3000, cruisespeed
		-- 200 m/s, reservefuel 200
		local function mkhomebase(z)
			local fact = NodeFact("Kobuleti", 1,
					      NodeFact.TYPES.HOMEBASE)
			fact:setPosition(vector.Vec3.new(0, 0, z))
			return fact
		end

		it("exports the Flyto base without registering it",
		function()
			assert.is_not_nil(dactions.Flyto)
			assert.is_true(dactions.Flyto:isa(Action))
			assert.is_nil(Registry.resolve(
				Registry.KIND.ACTION, "Flyto"))
			-- the desc "destination" channel is deleted:
			-- the plan goal's WS symbols are the destination
			-- authority, so the base writer and the
			-- no-op override are gone (the enter()-time
			-- pins assert the channel stays empty)
			assert.is_nil(dactions.Flyto.setDestination)
			assert.is_nil(dactions.FlytoTarget.setDestination)
			-- the concrete specializations stay registered
			assert.is_not_nil(Registry.resolve(
				Registry.KIND.ACTION, "FlytoNode"))
		end)

		it("keeps Flyto actions off non-aircraft agents",
		function()
			local entry = Registry.resolve(
				Registry.KIND.ACTION, "FlytoNode")
			assert.is_false(entry.appliesTo(
				{ attributes = {}, }))
			assert.is_true(entry.appliesTo(
				{ attributes = { Air = true, }, }))
		end)

		it("fails procedural checks for non-aircraft agents",
		function()
			local agent = Agent("test", 2)
			local g = FlytoNode(agent)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE,
					      NodeFact.TYPES.INVALID),
			}))

			assert.is_false(
				g:checkProceduralPreconditions(
					goal:WS()))
		end)

		it("fails procedurally without a live position",
		function()
			local agent = mkflyingagent({})
			local fact = mkhomebase(10000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					NodeFact.TYPES.HOMEBASE),
			}))

			local g = FlytoNodeType(agent)
			assert.is_false(
				g:checkProceduralPreconditions(
					goal:WS()))
		end)

		it("fails procedurally without a fuel fact", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			agent:setFact(Fact.KEYS.FUEL, nil)
			local fact = mkhomebase(10000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					NodeFact.TYPES.HOMEBASE),
			}))

			local g = FlytoNodeType(agent)
			assert.is_false(
				g:checkProceduralPreconditions(
					goal:WS()))
		end)

		it("fails procedurally when out of fuel range",
		function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.01)
			local fact = mkhomebase(200000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			-- burn 2*200km/200 = 2000 kg against ~30 kg fuel
			local g = FlytoNodeType(agent)
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))
			g:enter()
			assert.is_equal(Action.Result.FAIL,
					g:isComplete())
			assert.is_equal(0,
				#groups_byname["alpha"]._ctrl.settasks)
			assert.is_nil(agent:getDescKey("destination"))
		end)

		it("fails on enter when fuel changed after planning",
		function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local fact = mkhomebase(15000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- the fuel fact changed between planning and
			-- entry: the recheck fails the action without
			-- commanding a route
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.01, 1))
			g:enter()
			assert.is_equal(Action.Result.FAIL,
					g:isComplete())
			assert.is_equal(0,
				#groups_byname["alpha"]._ctrl.settasks)
			assert.is_nil(agent:getDescKey("destination"))
		end)

		it("ignores the destination's stored return leg",
		function()
			-- the destination carries a retpath100km out to
			-- a far homebase: the move prices outbound plus
			-- the minimum reserve only, so fuel covering
			-- exactly that plans even though the leg home
			-- from the destination would not be affordable
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.9)
			-- a homebase 100km from the destination area: the
			-- return leg it would price is deliberately far
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = mkhomebase(10000)
			seed_path(fact)
			seed_retpath(fact, hb)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, fact),
			}))

			local g = FlytoNode(agent)
			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local burn = prof.fuel
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly fuel = outbound + reserve: reachable
			-- even with the far return leg unpriced
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve)/massmax, 1))
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unreachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve - 1)/massmax,
						1))
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("adds the minimum reserve for refuel goals", function()
			-- the distant homebase is ignored: the refuel
			-- branch adds no return reserve
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.1)
			local hb = NodeFact("near", 1, NodeFact.TYPES.HOMEBASE)
			hb:setPosition(vector.Vec3.new(0, 0, 100000))
			agent:setFact(nil, hb)
			local fact = CharacterFact("tanker-1", Fact.OBJKIND.GROUP, 1, "KC-135")
			fact:setPosition(vector.Vec3.new(0, 0, 10000))
			agent:setFact("tanker-1", fact)
			seed_path(fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATTARGET, "tanker-1"),
				goap.Property(WS.ID.STANCE,
					      WS.STANCE.REFUELING),
			}))

			local g = FlytoTarget(agent)
			-- the outbound burn prices the path's flight
			-- profile; the reference atmosphere lands the
			-- ground speed on the 200 CAS
			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local burn = agent:getDescKey("desc").Kmax *
				     prof.total
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly fuel = burn + reserve: reachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve)/massmax, 1))
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unreachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve - 1)/massmax,
						1))
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("adds the minimum reserve for homebase goals", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.1)
			local fact = mkhomebase(10000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))

			local g = FlytoNodeType(agent)
			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local burn = agent:getDescKey("desc").Kmax *
				     prof.total
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly fuel = burn + reserve: reachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve)/massmax, 1))
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unreachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve - 1)/massmax,
						1))
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("prices outbound and reserve only for default goals",
		function()
			-- the destination is not a homebase and no
			-- homebase fact exists: the move still plans,
			-- because the return leg belongs to the terminal
			-- action that knows its own mission semantics -
			-- the move's gate prices outbound plus the
			-- minimum reserve only
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.9)
			local fact = NodeFact("tanker-1", 1,
					      NodeFact.TYPES.INVALID)
			fact:setPosition(vector.Vec3.new(0, 0, 10000))
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODE, fact),
			}))

			local g = FlytoNode(agent)
			local prof = utils.flightprofile(agent, fact.path,
							 fact.path.origin)
			local burn = prof.fuel
			local massmax = agent:getDescKey("desc").fuelMassMax
			local reserve = agent:getDescKey("reservefuel")

			-- exactly outbound + reserve: reachable with no
			-- return leg priced at all
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve)/massmax, 1))
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- one kg less: unreachable
			agent:setFact(Fact.KEYS.FUEL,
				      ValueFact((burn + reserve - 1)/massmax,
						1))
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("cruises fixed-wing at the seeded 7620 m BARO", function()
			-- a live unit's altitude is deliberately not
			-- used: a just-airborne aircraft must not have
			-- its recovery leg planned at wheels-up height;
			-- mkflyingagent seeds no cruisealt key, so the
			-- fallback constant stands
			local agent = mkflyingagent({
				mkunit("u1", { inair = true,
					       y = 5000, }), })

			local alt, alttype = FlytoNode(agent):cruiseAlt()
			assert.is_equal(utils.FW_CRUISE_ALT, alt)
			assert.is_equal(AI.Task.AltitudeType.BARO, alttype)
		end)

		it("cruises fixed-wing at the Hmax-derived key", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			agent:setDescKey("cruisealt", 7000)

			local alt, alttype = FlytoNode(agent):cruiseAlt()
			assert.is_equal(7000, alt)
			assert.is_equal(AI.Task.AltitudeType.BARO, alttype)
		end)

		it("fails on enter when the path was retired", function()
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), })
			local fact = mkhomebase(15000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))

			-- the FlightPath sensor retired the route between
			-- planning and entry: the recheck fails without
			-- commanding anything
			fact.path = nil
			g:enter()
			assert.is_equal(Action.Result.FAIL,
					g:isComplete())
			assert.is_equal(0,
				#groups_byname["alpha"]._ctrl.settasks)
		end)

		it("prices canReach on the path profile", function()
			-- the route detours 5x the straight distance:
			-- the fuel gate must price the polyline, so fuel
			-- covering the straight-line burn still fails
			local agent = mkflyingagent({
				mkunit("u1", { inair = true, }), }, 0.2)
			local fact = mkhomebase(10000)
			fact.path = {
				points = {
					{ pos = vector.Vec3.new(
						  0, 0, -20000),
					  kind = "corner", },
					{ pos = fact:getPosition(),
					  kind = "overfly", alt = nil, },
				},
				origin = vector.Vec3.new(0, 0, 0),
				sig = "",
				time = timer.getTime(),
			}
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))

			local g = FlytoNodeType(agent)
			-- straight-line burn 2*10km/200 = 100 kg plus
			-- the 200 kg homebase reserve fits 0.2*3000 =
			-- 600; the 50km detour burns 2*50km/200 = 500,
			-- total 700: unreachable on the polyline
			assert.is_false(g:checkProceduralPreconditions(
				goal:WS()))

			-- one fill higher covers the detour and the
			-- mission plans
			agent:setFact(Fact.KEYS.FUEL, ValueFact(0.3, 1))
			assert.is_true(g:checkProceduralPreconditions(
				goal:WS()))
		end)

		it("cruises helicopters at 2000 ft AGL", function()
			local agent = mksimpleagent(nil, {
				mkunit("h1", {
					desc = { attributes =
					{ Air = true,
					  Helicopters = true, }, }, }),
			})

			local alt, alttype = FlytoNode(agent):cruiseAlt()
			assert.is_equal(2000 * 0.3048, alt)
			assert.is_equal(AI.Task.AltitudeType.RADIO, alttype)
		end)

		it("commands helicopter routes as RADIO waypoints",
		function()
			local agent = mkflyingagent({
				mkunit("h1", { inair = true,
					       desc = { attributes =
					       { Air = true,
						 Helicopters = true, }, },
					       }), })
			local fact = mkhomebase(15000)
			seed_path(fact)
			agent:setFact(nil, fact)
			local goal = Goal(goap.WorldState({
				goap.Property(WS.ID.ATNODETYPE,
					      NodeFact.TYPES.HOMEBASE),
			}))
			agent:setPlan({ getGoal = function()
				return goal end, })

			local g = FlytoNodeType(agent)
			g:enter()
			assert.is_equal(Action.Result.SUCCESS,
					g:isComplete())
			local points =
				groups_byname["alpha"]._ctrl.settasks[1]
				.params.route.points
			assert.is_equal(2, #points)
			assert.is_equal(2000 * 0.3048, points[1].alt)
			assert.is_equal(2000 * 0.3048, points[2].alt)
			assert.is_equal(AI.Task.AltitudeType.RADIO,
					points[1].alt_type)
			assert.is_equal(AI.Task.AltitudeType.RADIO,
					points[2].alt_type)
		end)
	end)
end)

describe("dct.ai.goals RTB/A2ARefuel", function()
	local RTB     = require("dct.ai.goals.RTB")
	local A2ARefuel = require("dct.ai.goals.A2ARefuel")
	local dactions = require("dct.ai.actions")
	local dgoals   = require("dct.ai.goals")
	local dsensors = require("dct.ai.sensors")
	local Registry = require("dct.ai.Registry")

	local groups_byname
	local orig_getbyname
	local orig_airbases
	local orig_ab_getbyname
	local orig_getdescbyname

	before_each(function()
		Registry.reset()
		dsensors.register()
		dactions.register()
		dgoals.register()

		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		orig_airbases = coalition.getAirbases
		coalition.getAirbases = function(--[[side]])
			local function mkbase(name, z)
				return { getName = function()
						return name end,
					 getPoint = function()
						return { x = 0, y = 0, z = z, }
					 end, }
			end
			return { mkbase("near", 10000), }
		end
		orig_ab_getbyname = Airbase.getByName
		Airbase.getByName = function(--[[name]])
			return { getPoint = function()
					return { x = 0, y = 0, z = 10000, }
				 end, }
		end
		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 0.5, speedMax0 = 400,
				 speedMax = 400, fuelMassMax = 3000, }
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		coalition.getAirbases = orig_airbases
		Airbase.getByName = orig_ab_getbyname
		Unit.getDescByName = orig_getdescbyname
	end)

	-- manually composed agent: aircraft sensors, actions, and goals
	local function mkcomposedagent(units)
		local grp = mkgroup("alpha", 2, units)
		groups_byname["alpha"] = grp
		local agent = Agent.fromGroup(grp)
		agent:addSensor("Aircraft")
		agent:addSensor("Planning")
		agent:addSensor("FlightPath")
		agent:addAction("Idle")
		agent:addAction("Takeoff")
		agent:addAction("Land")
		agent:addAction("FlytoNodeType")
		agent:addAction("FlytoNode")
		agent:addGoal("Idle")
		agent:addGoal("RTB")
		agent:setup()
		-- back-pressure staggers the un-armed first passes:
		-- tick 1 runs Aircraft's fact pass, tick 2 runs
		-- Planning's planless scoring pass and adopts a plan
		agent:update()
		agent:update()
		return agent, grp
	end

	it("plans idle when no homebase is known", function()
		-- no coalition airbases -> no homebase facts -> the RTB
		-- plan cannot be found and the idle goal wins
		coalition.getAirbases = function(--[[side]])
			return {}
		end

		dcsem.setTime(0)
		local agent = mkcomposedagent({
			mkunit("u1", { inair = true, fuel = 0.9, }),
			mkunit("u2", { inair = true, fuel = 0.8, }),
		})

		agent:update()
		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(dgoals.Idle))

		-- rescore past the planning timer: still idle
		dcsem.setTime(200)
		agent:update()
		assert.is_true(agent:getPlan():getGoal():isa(dgoals.Idle))
	end)

	it("plans takeoff ahead of idle for grounded aircraft", function()
		dcsem.setTime(0)
		local agent = mkcomposedagent({
			mkunit("u1", { inair = false, fuel = 0.9, }),
			mkunit("u2", { inair = false, fuel = 0.8, }),
		})

		agent:update()
		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(dgoals.Idle))
		-- the INAIR precondition sequences the start ahead of
		-- the idle orbit: the agent takes off into it
		assert.is_true(plan.actionq:peekhead():isa(
			dactions.Takeoff))
		assert.is_true(plan.actionq:peektail():isa(
			dactions.Idle))
	end)

	it("keeps Idle when the recovery is out of fuel range",
	function()
		-- the reachability gate exists so GOAP cannot select a
		-- goal the agent cannot complete: with fuel below the
		-- route burn plus the minimum reserve (0.005 * 3000 =
		-- 15 kg against a ~16.7 kg burn for 10 km at Kmax 0.5,
		-- cruisespeed 300, plus the 600 kg minimum reserve)
		-- the RTB plan is unplannable and Idle is adopted
		-- instead
		dcsem.setTime(0)
		local agent = mkcomposedagent({
			mkunit("u1", { inair = true, fuel = 0.005, }),
			mkunit("u2", { inair = true, fuel = 0.005, }),
		})

		agent:update()
		assert.is_not_nil(agent:getPlan())
		assert.is_true(agent:getPlan():getGoal():isa(dgoals.Idle))
	end)

	it("scores RTB relevance from the fuel fact", function()
		dcsem.setTime(0)
		local agent, grp = mkcomposedagent({
			mkunit("u1", { inair = true, fuel = 0.9, }),
			mkunit("u2", { inair = true, fuel = 0.8, }),
		})
		local rtb = RTB()
		assert.is_equal(0, rtb:relevance(agent))

		-- burn below bingo; the sensor refreshes the fuel fact
		-- at its 300s expiry and the goal scores >=1
		grp._units[1]._fuel = 0.01
		grp._units[2]._fuel = 0.01
		dcsem.setTime(310)
		agent:update()
		assert.is_true(rtb:relevance(agent) >= 1)
	end)

	it("holds Idle at high fuel and plans RTB near bingo", function()
		dcsem.setTime(0)
		local agent, grp = mkcomposedagent({
			mkunit("u1", { inair = true, fuel = 0.9, }),
			mkunit("u2", { inair = true, fuel = 0.8, }),
		})

		agent:update()
		assert.is_true(
			agent:getPlan():getGoal():isa(dgoals.Idle))

		-- burn the fuel into the band below 1.4x bingo where
		-- the RTB goal outscores Idle AND the recovery stays
		-- reachable with the minimum reserve (0.55 sits
		-- between the reachability threshold ~0.474 and
		-- 1.4*bingo ~0.636); the sensor refreshes the fuel
		-- fact at its 300s expiry and the planning sensor's
		-- rescore adopts the RTB plan
		grp._units[1]._fuel = 0.55
		grp._units[2]._fuel = 0.55
		dcsem.setTime(310)
		agent:update()
		dcsem.setTime(320)
		agent:update()
		-- the FlightPath sensor's TTL recompute back-pressures the
		-- 320 tick; one more tick brings the Planning pass
		dcsem.setTime(330)
		agent:update()

		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(RTB))
		assert.is_true(plan.actionq:peekhead():isa(
			dactions.Land))
		-- the run-time destination resolves from the plan
		-- goal's world state; the desc "destination" channel
		-- is deleted
		assert.is_nil(agent:getDescKey("destination"))
	end)

	it("does not register A2ARefuel for composition", function()
		assert.is_nil(Registry.resolve(Registry.KIND.GOAL,
					       "A2ARefuel"))
		-- the class stays exported for direct construction
		assert.is_not_nil(dgoals.A2ARefuel)
	end)

	it("constructs the A2ARefuel goal against a tanker name",
	function()
		assert.has_error(function()
			A2ARefuel(nil)
		end)

		local goal = A2ARefuel("tanker-1")

		assert.is_equal("tanker-1",
			goal:WS():get(WS.ID.ATTARGET).value)
		assert.is_true(goal:WS():get(WS.ID.INAIR).value)
		assert.is_equal(WS.STANCE.REFUELING,
				goal:WS():get(WS.ID.STANCE).value)
		assert.is_equal(0.9, goal.weight)
	end)
end)

describe("dct.systems.AgentTracker", function()
	local AgentTracker = require("dct.systems.AgentTracker")
	local dactions = require("dct.ai.actions")
	local dgoals   = require("dct.ai.goals")
	local dsensors = require("dct.ai.sensors")
	local Registry = require("dct.ai.Registry")

	local groups_byname
	local orig_getbyname
	local orig_airbases
	local orig_ab_getbyname
	local orig_getdescbyname
	local orig_serviceproviders

	before_each(function()
		-- every construction memoizes into the singleton
		-- registry, so clear it before each test builds its
		-- own tracker
		singleton.resetSingleton("AgentTracker")
		Registry.reset()
		dsensors.register()
		dactions.register()
		dgoals.register()

		groups_byname = {}
		orig_getbyname = Group.getByName
		Group.getByName = function(name)
			return groups_byname[name]
		end
		orig_airbases = coalition.getAirbases
		coalition.getAirbases = function(--[[side]])
			return {}
		end
		orig_ab_getbyname = Airbase.getByName
		Airbase.getByName = function(--[[name]])
			return { getPoint = function()
					return { x = 0, y = 0, z = 0, }
				 end, }
		end
		orig_getdescbyname = Unit.getDescByName
		Unit.getDescByName = function()
			return { Kmax = 0.5, speedMax0 = 400,
				 speedMax = 400, fuelMassMax = 3000, }
		end
		-- no tanker services unless a test overrides this
		orig_serviceproviders = coalition.getServiceProviders
		coalition.getServiceProviders = function()
			return {}
		end
	end)

	after_each(function()
		Group.getByName = orig_getbyname
		coalition.getAirbases = orig_airbases
		Airbase.getByName = orig_ab_getbyname
		Unit.getDescByName = orig_getdescbyname
		coalition.getServiceProviders = orig_serviceproviders
	end)

	-- fake unit that routes events to its owning group, as DCS
	-- units do
	local function mkgrpunit(name, grp, opts)
		local u = mkunit(name, opts)
		function u:getGroup()
			return grp
		end
		return u
	end

	-- luacheck: push ignore 122
	it("registers with the DCS bus only once", function()
		local tracker = AgentTracker(2)
		local handlers = 0
		local schedules = 0
		local orig_add = world.addEventHandler
		local orig_sched = timer.scheduleFunction
		world.addEventHandler = function(--[[handler]])
			handlers = handlers + 1
		end
		timer.scheduleFunction = function(--[[fn, arg, time]])
			schedules = schedules + 1
			return 1
		end

		tracker:register()
		tracker:register()

		world.addEventHandler = orig_add
		timer.scheduleFunction = orig_sched

		-- a second register() is a no-op: one enrollment with
		-- the event bus, one scheduler entry
		assert.is_equal(1, handlers)
		assert.is_equal(1, schedules)
	end)
	-- luacheck: pop

	it("validates airplane/helicopter non-player groups", function()
		local tracker = AgentTracker(2)
		local grp = mkgroup("alpha", 2, { mkunit("u1", {}), })
		groups_byname["alpha"] = grp

		assert.is_true(tracker:isGrpValid(grp))

		grp.getCategory = function()
			return Group.Category.GROUND
		end
		assert.is_false(tracker:isGrpValid(grp))

		grp.getCategory = function()
			return Group.Category.HELICOPTER
		end
		assert.is_true(tracker:isGrpValid(grp))

		-- a destroyed group is rejected without touching its
		-- units
		grp.getCategory = function()
			return Group.Category.AIRPLANE
		end
		grp.isExist = function()
			return false
		end
		assert.is_false(tracker:isGrpValid(grp))

		assert.is_false(tracker:isGrpValid(nil))
	end)

	it("rejects groups with no live units", function()
		local tracker = AgentTracker(2)
		local grp = mkgroup("alpha", 2, {
			-- dead (life 0) and gone (isExist false) units
			-- do not count
			mkunit("u1", { life = 0, }),
			mkunit("u2", { exist = false, }),
		})
		groups_byname["alpha"] = grp

		assert.is_false(tracker:isGrpValid(grp))

		-- all units dying (life below 1) is dead by the same
		-- shared live test
		local grp2 = mkgroup("bravo", 2, {
			mkunit("b1", { life = 0.5, }),
			mkunit("b2", { life = 0.5, }),
		})
		groups_byname["bravo"] = grp2
		assert.is_false(tracker:isGrpValid(grp2))

		-- one survivor is enough
		grp._units[1]._life = 100
		assert.is_true(tracker:isGrpValid(grp))
	end)

	it("composes a full aircraft agent", function()
		local tracker = AgentTracker(2)
		local u1 = mkunit("u1", {})
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp

		local agent = tracker:buildAgent(grp)
		assert.is_true(agent._setup)
		assert.is_true(agent:hasAttribute("Air"))

		local sensornames = {}
		for _, s in ipairs(agent._sensors) do
			sensornames[s.__clsname] = true
		end
		assert.is_true(sensornames.Aircraft)
		assert.is_true(sensornames.Planning)
		-- FindTanker composes only for Refuelable agents
		assert.is_nil(sensornames.FindTanker)

		local actionnames = {}
		for _, a in ipairs(agent._actions) do
			actionnames[a.__clsname] = true
		end
		assert.is_true(actionnames.Idle)
		assert.is_true(actionnames.Takeoff)
		assert.is_true(actionnames.Land)
		assert.is_true(actionnames.FlytoNodeType)
		assert.is_true(actionnames.FlytoNode)
		assert.is_true(actionnames.FlytoTarget)
		-- the strike band: inert until a mission composes an
		-- Attack goal at runtime
		assert.is_true(actionnames.Bombing)
		assert.is_true(actionnames.AttackRunway)
		assert.is_nil(actionnames.InAir)
		assert.is_nil(actionnames.A2ARefuel)

		local goalnames = {}
		for _, g in ipairs(agent:goals()) do
			goalnames[g.__clsname] = true
		end
		assert.is_true(goalnames.Idle)
		assert.is_true(goalnames.RTB)
		assert.is_nil(goalnames.A2ARefuel)
	end)

	it("composes the A2ARefuel action for refuelable aircraft",
	function()
		local tracker = AgentTracker(2)
		local u1 = mkunit("u1", {})
		u1._desc.attributes.Refuelable = true
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp

		local agent = tracker:buildAgent(grp)
		local actionnames = {}
		for _, a in ipairs(agent._actions) do
			actionnames[a.__clsname] = true
		end
		assert.is_true(actionnames.A2ARefuel)

		-- the refuelable agent also gets the FindTanker
		-- sensor, composed by its registered name
		local sensornames = {}
		for _, s in ipairs(agent._sensors) do
			sensornames[s.__clsname] = true
		end
		assert.is_true(sensornames.FindTanker)
	end)

	it("routes DCS events by initiator, target, and place",
	function()
		local tracker = AgentTracker(2)
		local grp = mkgroup("alpha", 2, { mkunit("u1", {}), })
		groups_byname["alpha"] = grp
		local agent = tracker:buildAgent(grp)
		tracker:add(agent)

		local s = spy.on(agent, "onEvent")

		-- initiator routes to the owning group
		local unit = mkgrpunit("u1", grp, {})
		tracker:onEvent({ id = world.event.S_EVENT_TAKEOFF,
				  initiator = unit, })
		assert.spy(s).was_called(1)

		-- KILL routes both initiator and target
		local other = mkgrpunit("u2", grp, {})
		tracker:onEvent({ id = world.event.S_EVENT_KILL,
				  initiator = unit, target = other, })
		assert.spy(s).was_called(3)

		-- unknown groups are ignored, but the KILL/HIT target
		-- still routes to its own group
		tracker:onEvent({ id = world.event.S_EVENT_HIT,
				  initiator = mkgrpunit("ghost",
					mkgroup("ghost", 2), {}),
				  target = unit, })
		assert.spy(s).was_called(4)

		-- SHOT and SHOOTING_END are routed: the Ammo
		-- sensor's dirty-bit invalidation events
		tracker:onEvent({ id = world.event.S_EVENT_SHOT,
				  initiator = unit, })
		assert.spy(s).was_called(5)

		tracker:onEvent({ id = world.event.S_EVENT_SHOOTING_END,
				  initiator = unit, })
		assert.spy(s).was_called(6)
	end)

	it("removes agents on DCT death events", function()
		local tracker = AgentTracker(2)
		local grp = mkgroup("alpha", 2, { mkunit("u1", {}), })
		groups_byname["alpha"] = grp
		local agent = tracker:buildAgent(grp)
		tracker:add(agent)
		assert.is_not_nil(tracker._agents["alpha"])

		tracker:onEvent({ id = event.ID.DCT_EVENT_DEAD,
				  initiator = agent, })
		assert.is_nil(tracker._agents["alpha"])
	end)

	it("composes agents from birth events through run", function()
		local tracker = AgentTracker(2)
		local u1 = mkgrpunit("u1", nil, { inair = true, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0,
				  initiator = u1, })
		assert.is_nil(tracker._agents["alpha"])
		assert.is_not_nil(tracker._pending["alpha"])

		-- inside the delay window: still pending
		tracker:run(1)
		assert.is_nil(tracker._agents["alpha"])
		assert.is_not_nil(tracker._pending["alpha"])

		tracker:run(2)
		assert.is_not_nil(tracker._agents["alpha"])
		assert.is_nil(tracker._pending["alpha"])
	end)

	it("honors the birth composition delay", function()
		local tracker = AgentTracker(2)
		local u1 = mkgrpunit("u1", nil, { inair = true, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 100,
				  initiator = u1, })

		tracker:run(101.99)
		assert.is_nil(tracker._agents["alpha"])
		assert.is_not_nil(tracker._pending["alpha"])

		tracker:run(102)
		assert.is_not_nil(tracker._agents["alpha"])
	end)

	it("discards pending groups with no live units", function()
		local tracker = AgentTracker(2)
		local u1 = mkgrpunit("u1", nil, { life = 0, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0,
				  initiator = u1, })

		tracker:run(2)
		assert.is_nil(tracker._agents["alpha"])
		assert.is_nil(tracker._pending["alpha"])
	end)

	it("discards pending groups destroyed before composition",
	function()
		local tracker = AgentTracker(2)
		local u1 = mkgrpunit("u1", nil, { inair = true, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0,
				  initiator = u1, })
		grp.isExist = function()
			return false
		end

		tracker:run(2)
		assert.is_nil(tracker._agents["alpha"])
		assert.is_nil(tracker._pending["alpha"])
	end)

	it("does not register an agent whose setup failed", function()
		local tracker = AgentTracker(2)
		local u1 = mkgrpunit("u1", nil, { inair = true, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		-- no desc table for the acting type: the Aircraft
		-- sensor fails its setup, the agent is discarded
		-- wholesale and the DCS group stays alive unmanaged
		local errors = {}
		dcsem.setLogSinks({ error = errors })
		Unit.getDescByName = function()
			return nil
		end

		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0,
				  initiator = u1, })
		tracker:run(2)
		assert.is_nil(tracker._agents["alpha"])
		assert.is_nil(tracker._pending["alpha"])
		assert.is_nil(tracker:buildAgent(grp))
		assert.is_true(string.find(errors[1] or "", "setup failed",
					   1, true) ~= nil)
		dcsem.setLogSinks({})
	end)

	it("runs the full birth-to-RTB cycle", function()
		-- one coalition airbase 10km out for the homebase fact
		coalition.getAirbases = function(--[[side]])
			return { { getName = function()
					return "near" end,
				  getPoint = function()
					return { x = 0, y = 0, z = 10000, }
				  end, }, }
		end
		Airbase.getByName = function(--[[name]])
			return { getPoint = function()
					return { x = 0, y = 0, z = 10000, }
				 end, }
		end

		local tracker = AgentTracker(2)
		local u1 = mkunit("u1", { inair = true, fuel = 0.9, })
		local grp = mkgroup("alpha", 2, { u1, })
		groups_byname["alpha"] = grp
		u1.getGroup = function()
			return grp
		end

		-- reset the clock before composition so the sensors'
		-- timers start at t=0; the fuel fact must actually
		-- refresh at the 300s expiry for the RTB transition
		-- to be real
		dcsem.setTime(0)
		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0,
				  initiator = u1, })
		tracker:run(2)
		local agent = tracker._agents["alpha"]
		assert.is_not_nil(agent)

		-- burn into the RTB band below 1.4x bingo but above
		-- the reachability threshold (burn + Land's approach
		-- cost + minimum reserve) -> fast-forward -> RTB plan.
		-- The first update past 300 s is the FlightPath sensor's TTL
		-- recompute (back-pressure stops further sensors that
		-- tick), so one more tick brings the Planning pass
		agent:update()
		u1._fuel = 0.55
		dcsem.setTime(310)
		agent:update()
		dcsem.setTime(320)
		agent:update()
		dcsem.setTime(330)
		agent:update()
		dcsem.setTime(340)
		agent:update()

		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(dgoals.RTB))
	end)

	it("runs the full refuel cycle from birth to follow", function()

		-- the tanker: a Tankers-attribute group whose own
		-- Aircraft sensor publishes the giveable-fuel fact
		local tgrp
		local t1 = mkunit("t1", {
			fuel = 0.9, inair = true, type = "KC-135",
			desc = { attributes = { Air = true,
					       Airplanes = true,
					       Tankers = true, }, }, })
		function t1:getGroup()
			return tgrp
		end
		tgrp = mkgroup("tanker-1", 2, { t1, })
		groups_byname["tanker-1"] = tgrp
		function tgrp:getID()
			return 42
		end

		-- the service-list view of the tanker's unit
		local svc = mkunit("t1", {
			fuel = 0.9, inair = true, type = "KC-135",
			x = 0, y = 5000, z = 30000, })
		function svc:getGroup()
			return tgrp
		end
		coalition.getServiceProviders =
			function(--[[side, service]])
				return { svc, }
			end

		-- the receiver: a low-fuel Refuelable group; rz
		-- tracks the receiver's position so the test can
		-- close the distance to the tanker mid-run
		local rgrp
		local rz = 0
		local r1 = mkunit("r1", {
			fuel = 0.5, inair = true,
			desc = { attributes = { Air = true,
					       Airplanes = true,
					       Refuelable = true, }, }, })
		function r1:getGroup()
			return rgrp
		end
		function r1:getPoint()
			return { x = 0, y = 5000, z = rz, }
		end
		rgrp = mkgroup("receiver", 2, { r1, })
		groups_byname["receiver"] = rgrp

		local tracker = AgentTracker(2)

		-- compose the tanker first so the receiver's FindTanker
		-- setup pass sees it in the tracker's agent set
		dcsem.setTime(0)
		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 0, initiator = t1, })
		tracker:run(2)
		local tanker = tracker._agents["tanker-1"]
		assert.is_not_nil(tanker)
		-- giveable = the 2700 kg aboard minus the bingo mass
		-- and the seeded reserve (both read dynamically)
		local reserve = tanker:getDescKey("reservefuel")
		local bingo_kg = tanker:getFact(Fact.KEYS.BINGO).value.value * 3000
		assert.is_equal(2700 - bingo_kg - reserve, tanker:getFact(
			Fact.KEYS.GIVEABLEFUEL).value.value)

		dcsem.setTime(2)
		tracker:onEvent({ id = world.event.S_EVENT_BIRTH,
				  time = 2, initiator = r1, })
		tracker:run(4)
		local agent = tracker._agents["receiver"]
		assert.is_not_nil(agent)

		-- the tracker's run composed the receiver and ticked it
		-- once (Aircraft's first pass seeds its facts);
		-- back-pressure staggers the remaining un-armed first
		-- passes, so the next update window runs FindTanker's
		-- composition - the tanker's 1700 kg giveable covers
		-- the receiver's 1050 kg deficit, giving one character
		-- fact keyed by the fact's memory name and one A2ARefuel
		-- goal - the one after it is FlightPath's first pass
		-- (a recompute for the fresh goal), and the third runs
		-- Planning's scoring pass
		agent:update()
		agent:update()
		agent:update()
		agent:update()

		assert.is_not_nil(agent:getFact(agentkey("tanker-1")))
		local refuel = nil
		for _, goal in ipairs(agent:goals()) do
			if goal:isa(dgoals.A2ARefuel) then
				refuel = goal
			end
		end
		assert.is_not_nil(refuel)

		-- Planning's planless escape adopts the A2ARefuel plan
		-- immediately (a fresh agent has no plan, so the
		-- scoring pass runs on the next tick it gets); the
		-- adoption entered FlytoTarget, the route is on the
		-- controller, and the terminal action is queued behind
		-- it
		local plan = agent:getPlan()
		assert.is_not_nil(plan)
		assert.is_true(plan:getGoal():isa(dgoals.A2ARefuel))
		assert.is_equal(1, #rgrp._ctrl.settasks)
		assert.is_equal("Mission", rgrp._ctrl.settasks[1].id)
		assert.is_true(plan.actionq:peekhead():isa(
			dactions.A2ARefuel))

		-- the next tick enters A2ARefuel, but the receiver
		-- is still 30km from the tanker: the route must keep
		-- flying and no Refueling task is commanded
		dcsem.setTime(190)
		agent:update()
		assert.is_equal(1, #rgrp._ctrl.settasks)
		assert.is_equal("Mission", rgrp._ctrl.settasks[1].id)

		-- an expiry with fuel still low and the receiver
		-- still outside the join-up range: the action keeps
		-- waiting, commanding nothing new
		dcsem.setTime(400)
		agent:update()
		assert.is_equal(1, #rgrp._ctrl.settasks)

		-- the receiver closes to within 5NM of the tanker:
		-- only now does the Refueling task replace the route
		rz = 29000
		dcsem.setTime(410)
		agent:update()
		assert.is_equal(2, #rgrp._ctrl.settasks)
		assert.is_equal("Refueling", rgrp._ctrl.settasks[2].id)

		-- the receiver tanks up; the fuel fact refreshes at
		-- the Aircraft expiry and the action completes with
		-- the Follow hold on the tanker group
		r1._fuel = 0.9
		dcsem.setTime(700)
		agent:update()
		assert.is_equal(3, #rgrp._ctrl.settasks)
		assert.is_equal("Follow", rgrp._ctrl.settasks[3].id)
		assert.is_equal(42,
			rgrp._ctrl.settasks[3].params.groupId)

		-- the drained queue completes the goal and clears the
		-- plan on the next tick
		dcsem.setTime(710)
		agent:update()
		assert.is_nil(agent:getPlan())
	end)
end)
