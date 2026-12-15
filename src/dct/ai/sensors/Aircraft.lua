-- SPDX-License-Identifier: LGPL-3.0

--- Aircraft sensor. Sets the defaults for aircraft groups, monitors
-- fuel and homebase facts of the tracked units, publishes giveable
-- fuel for tankers, and prunes dead groups from the agent's
-- tracked set.
-- @classmod dct.ai.sensors.Aircraft

local class    = require("dcsext.class")
local Timer    = require("dcsext.Timer")
local exec     = require("dcsext.ai.exec")
local options  = require("dcsext.ai.options")
local vector   = require("dcsext.vector")
local Sensor   = require("dct.interfaces.Sensor")
local Fact     = require("dct.interfaces.Fact")
local ValueFact= require("dct.objects.ValueFact")
local WS       = require("dct.ai.WorldState")
local utils    = require("dct.ai.utils")

local UPDATE_TIME = 300
-- The USAF standard reserve calculation: 20 minutes of cruise fuel
-- flow at maximum (military) power.
local RESERVETIME = 20 * 60 -- 20 minutes

--- Cruise altitude policy: the fraction of the service ceiling the
-- aircraft will be commanded to fly - a 50000 ft fighter ceiling
-- commands 40000 ft. Missing Hmax falls back to utils.FW_CRUISE_ALT
-- (non-error fallback style).
local CRUISEALT_FRACTION = 0.8

--- Afterburner climb-rate book figure in m/s (10000 ft/min) for
-- afterburning types; never planned against for those.
local AB_CLIMBRATE = 50.8

--- Share of the VyMax book figure for non-afterburning types: a
-- clean-book figure at half fuel is achievable.
local VYMAX_FRACTION = 0.6

--- Climb-rate fallback in m/s when no book figure exists; a slower
-- assumed climb means longer at Kmax burn, so the conservative end.
local CLIMBRATE_DEFAULT = 5

--- Find the lowest fuel fraction over all live units of the agent.
local function find_lowest_fuel(agent)
	local fuel = 100

	for _, unit in agent:iterateUnits() do
		if utils.is_unit_live(unit) then
			fuel = math.min(fuel, unit:getFuel())
		end
	end
	return fuel
end

--- Prune dead groups from the agent's tracked group set. A group is
-- dead when it no longer resolves via DCS or none of its units are
-- live; the agent tracks group names only, and group names are
-- globally unique. When the tracked set becomes empty the agent has
-- nothing left alive to track and concludes DEAD; the notification
-- flows out of setHealth on the event bus.
-- @param agent the Agent to prune
local function prune_dead_groups(agent)
	for name in pairs(agent:getDescKey("groups") or {}) do
		local live = 0
		local grp = Group.getByName(name)
		if grp ~= nil then
			for _, unit in ipairs(grp:getUnits() or {}) do
				if utils.is_unit_live(unit) then
					live = live + 1
				end
			end
		end
		if live == 0 then
			agent:removeGroup(name)
		end
	end

	if next(agent:getDescKey("groups") or {}) == nil then
		agent:setHealth(WS.HEALTH.DEAD)
	end
end

--- Seed the INAIR world state symbol from the live units at setup
-- time. INAIR is true only when every live unit is in air, false when
-- any live unit is on the ground; with no live units the world state
-- default stands. This is the setup-time exception to the WorldState
-- access protocol: without the seed an airborne spawn would never
-- plan Takeoff and the plan could never succeed. Runtime INAIR
-- maintenance belongs to the InAir action's event handlers.
local function seed_inair(agent)
	local inair = nil

	for _, unit in agent:iterateUnits() do
		if utils.is_unit_live(unit) then
			inair = (inair == nil or inair) and unit:inAir()
		end
	end

	if inair ~= nil then
		agent:WS():get(WS.ID.INAIR).value = inair
	end
end

local function seed_airdata(agent, acdesc)
	local ratio = 0.525
	local speedmax = acdesc.speedMax0 or acdesc.speedMax or 200

	if acdesc.Kab == nil or acdesc.Kab == 0 then
		ratio = 0.75
	end

	-- cruisespeed remains the sea-level CAS policy input; the
	-- CAS -> TAS -> ground speed conversion happens per leg at
	-- consumption time in utils.flightprofile
	-- (dcsext.world.unit.CAStoGS), which resolves the leg
	-- altitude and winds itself
	agent:setDescKey("cruisespeed", speedmax * ratio)
	agent:setDescKey("reservefuel", RESERVETIME * acdesc.Kmax)
	agent:setDescKey("refuelpct", 0.85)   -- fuel fraction to refuel to

	-- cruise altitude: the maximum height the aircraft will be
	-- commanded to fly at the policy fraction of the service
	-- ceiling; missing Hmax falls back to the constant
	-- (non-error fallback style). Documented refinement: per-phase
	-- CAS policies slot in inside the flight-profile computation,
	-- the single point of change
	agent:setDescKey("cruisealt",
			 acdesc.Hmax and CRUISEALT_FRACTION * acdesc.Hmax
			 or utils.FW_CRUISE_ALT)

	-- climb rate policy: VyMax is a book figure, achievable clean
	-- at half fuel (F-15C: 51000 ft/min) - never plan against it
	-- for afterburning types, which get a conservative 10000
	-- ft/min instead; non-afterburning types get 60 percent of
	-- the book figure; a missing figure defaults low, since a
	-- slower assumed climb means longer at Kmax burn and more
	-- fuel reserved
	local climbrate
	if acdesc.Kab ~= nil and acdesc.Kab > 0 then
		climbrate = AB_CLIMBRATE
	elseif acdesc.VyMax ~= nil then
		climbrate = VYMAX_FRACTION * acdesc.VyMax
	else
		climbrate = CLIMBRATE_DEFAULT
	end
	agent:setDescKey("climbrate", climbrate)
end

--- Seed the agent's description with aircraft performance data.
-- The acting type's desc table and its performance data are a
-- construction requirement: an agent without them cannot plan fuel
-- or speed and must not be finalized. Missing cruise speed fields
-- are NOT an error; seed_airdata falls back for those.
-- @param agent the Agent to seed
-- @return boolean; false when the acting type desc is missing or
--     lacks the mandatory performance fields (Kmax, fuelMassMax)
local function seed_data(agent)
	local cnt = {}
	for _, unit in agent:iterateUnits() do
		local tname = unit:getTypeName()
		cnt[tname] = (cnt[tname] or 0) + 1
	end

	local actype = next(cnt)
	local acdesc = actype ~= nil and Unit.getDescByName(actype) or nil

	if actype == nil then
		agent._logger:warn(
			"invalid configuration: no units tracked; agent "..
			"cannot be constructed")
		return false
	end

	if acdesc == nil or acdesc.Kmax == nil or acdesc.fuelMassMax == nil then
		agent._logger:warn(
			"invalid configuration: acting type %s has no "..
			"desc table with Kmax and fuelMassMax; agent "..
			"cannot be constructed",
			tostring(actype))
		return false
	end

	agent:setDescKey("unitTypeCnt", cnt)
	agent:setDescKey("desc", acdesc)
	seed_airdata(agent, acdesc)
	seed_inair(agent)
	return true
end

--- Apply the default AI options for a newly composed aircraft group.
-- These are the attic defaults: fly a defensive posture, hold fire
-- until fired upon, never RTB on DCS's own account (the agent plans
-- that itself), and keep the formation tight.
local function set_default_options(agent)
	local opt = AI.Option.Air
	local val = opt.val
	local roe = val.ROE.RETURN_FIRE

	local function wrapoption(optid, value)
		local task, tasktype = options.create(optid, value)
		return exec.wrapTask(task, tasktype)
	end

	local defoptions = {
		wrapoption(opt.id.FLARE_USING,
			   val.FLARE_USING.AGAINST_FIRED_MISSILE),
		wrapoption(opt.id.ECM_USING,
			   val.ECM_USING.USE_IF_ONLY_LOCK_BY_RADAR),
		wrapoption(opt.id.REACTION_ON_THREAT,
			   val.REACTION_ON_THREAT.EVADE_FIRE),
		wrapoption(opt.id.ROE, roe),
		wrapoption(opt.id.RTB_ON_BINGO, false),
		wrapoption(opt.id.RTB_ON_OUT_OF_AMMO, 0),
		wrapoption(opt.id.PROHIBIT_AA, false),
		wrapoption(opt.id.PROHIBIT_AG, false),
		wrapoption(opt.id.PROHIBIT_JETT, true),
		wrapoption(opt.id.JETT_TANKS_IF_EMPTY, false),
		wrapoption(opt.id.PROHIBIT_AB, false),
		wrapoption(opt.id.MISSILE_ATTACK,
			   val.MISSILE_ATTACK.TARGET_THREAT_EST),
		wrapoption(opt.id.SILENCE, false),
		wrapoption(opt.id.PROHIBIT_WP_PASS_REPORT, true),
		wrapoption(opt.id.ALLOW_FORMATION_SIDE_SWAP, true),
	}

	agent:doTasksForeachGroup(defoptions)
end

--- Seed the fuel fact for the RTB/Refuel goal relevance functions.
local function set_fuel_fact(agent)
	agent:setFact(Fact.KEYS.FUEL, ValueFact(find_lowest_fuel(agent), 1))
end

--- Publish the giveable fuel fact: the kilograms of fuel the agent
-- could hand over, its lowest internal fuel mass minus the bingo
-- mass and the reserve. Only agents with the DCS "Tankers"
-- attribute carry fuel others can take, and the bingo fact must
-- already be seeded (set_bingo_fact); otherwise nothing is
-- published. The raw fuel fraction fact is left untouched (the
-- tanker's own RTB relevance needs it); the FindTanker sensor's
-- usability gate reads this giveable fact instead.
local function set_giveable_fact(agent)
	if not agent:hasAttribute("Tankers") then
		return
	end

	local bingo = agent:getFact(Fact.KEYS.BINGO)
	if bingo == nil then
		return
	end

	local fuelMassMax = agent:getDescKey("desc").fuelMassMax
	local fuel_kg = find_lowest_fuel(agent) * fuelMassMax
	local bingo_kg = bingo.value.value * fuelMassMax
	local reserve_kg = agent:getDescKey("reservefuel")

	agent:setFact(Fact.KEYS.GIVEABLEFUEL,
		     ValueFact(fuel_kg - (bingo_kg + reserve_kg), 1))
end

local function sortairbases(a, b)
	return a.dist < b.dist
end

--- Seed homebase node facts. When the agent knows no homebase a last
-- resort set of the two closest airbases of the agent's coalition is
-- used. No consideration is made whether the airbase can support the
-- aircraft. Seeding is spawn-only: the hasFact guard stands until a
-- pass finds no homebase fact at all.
local function set_homebase_fact(agent)
	if not agent:hasFact(utils.is_homebase_fact) then
		local agentpos = vector.Vec3(agent:getPoint())
		local airbases = {}
		for _, base in ipairs(coalition.getAirbases(agent.owner)
				     or {}) do
			local info = {}
			info.name = base:getName()
			info.point = vector.Vec3(base:getPoint())
			info.dist = vector.distance(agentpos, info.point)
			table.insert(airbases, info)
		end
		table.sort(airbases, sortairbases)

		local i = 1
		while i <= #airbases and i <= 2 do
			local node = utils.build_homebase_fact(
				airbases[i].name, 2 - i)
			agent:setFact(nil, node)
			i = i + 1
		end
	end
end

--- Maintain the homebase mark invariant, on every pass: the best
-- homebase fact - the one the fuel/RTB model's `home.path` read and
-- FlytoNodeType's plannability gate resolve - carries
-- `Fact.PATH.CONTINUOUS`, and every other homebase fact carries
-- `Fact.PATH.OFF`, so a divert base promoted over a dead primary
-- takes the mark on the next pass. A best fact already carrying
-- `Fact.PATH.NOW` (the adopted RTB destination; adoption owns that
-- mark) is left alone, and an idempotent re-mark is a no-op through
-- `Agent:markPath`, so a steady-state pass bumps no generation.
local function mark_homebase_facts(agent)
	local home, homekey = utils.find_best_fact(agent,
		utils.is_homebase_fact, utils.max_obj_confidence)
	if homekey == nil then
		return
	end
	if home:getPathNeeded() ~= Fact.PATH.NOW then
		agent:markPath(homekey, Fact.PATH.CONTINUOUS)
	end
	for key, fact in agent:iterateFacts(utils.is_homebase_fact) do
		if key ~= homekey and
		   fact:getPathNeeded() ~= Fact.PATH.OFF then
			agent:markPath(key, Fact.PATH.OFF)
		end
	end
end

--- Seed the bingo fact, the fuel percentage at which the agent wants
-- to be home: the minimum reserve plus the burn of the leg home.
-- The leg home is the best homebase fact's remaining path burn from
-- the agent's current position (wind-aware, flow-weighted, via the
-- flight profile's progress projection) once the FlightPath sensor
-- has seeded the fact's path; inside the pre-setup seed window the
-- burn is the straight line at sea-level flow, no derate -
-- conservative, and negligible in practice, since a freshly spawned
-- agent sits near its homebase.
local function set_bingo_fact(agent)
	local home = utils.find_best_fact(agent, utils.is_homebase_fact,
					  utils.max_obj_confidence)
	local burnmass

	if home ~= nil and home:getPosition() ~= nil then
		local point = agent:getPoint()
		if home.path ~= nil and point ~= nil then
			local profile = utils.flightprofile(agent,
							    home.path,
							    point)
			if profile ~= nil then
				burnmass = profile.fuel
			end
		end
		if burnmass == nil then
			local routetime = vector.distance(
				vector.Vec2(point),
				vector.Vec2(home:getPosition())) /
				     agent:getDescKey("cruisespeed")
			burnmass = agent:getDescKey("desc").Kmax *
				   routetime
		end
	end

	local bingo = utils.fuel_bingo(agent, burnmass)
	agent:setFact(Fact.KEYS.BINGO, ValueFact(bingo, 1))
end

--- Sets defaults for aircraft groups and monitors which airbases the
-- group will use to recover to.
local Aircraft = class("Aircraft", Sensor)

--- Constructor. The sensor runs at order 20 so it publishes its facts
-- before the Planning sensor (order 70) scores the agent's goals.
-- @param agent the Agent the sensor is attached to
function Aircraft:__init(agent)
	Sensor.__init(self, agent, 20)
	self._timer = Timer(UPDATE_TIME, timer.getTime)
end

--- Spawn-time initialization. Applies the default AI options and
-- seeds the performance data from the acting type desc table plus
-- the initial INAIR state (the setup-time WorldState exception).
-- The runtime facts the agent's goals read - fuel, homebase,
-- bingo, and (for tankers) giveable fuel - are seeded by the
-- sensor's first update pass under the arm-at-end contract, not
-- here. Health is not written: the agent is created OPERATIONAL.
-- A group with no unit objects has no acting type and fails the
-- construction gate; dead-but-present units still supply the
-- acting type.
-- @return boolean; false when the agent's acting type desc table is
--     missing or incomplete, stopping Agent finalization
function Aircraft:setup()
	if not seed_data(self.agent) then
		return false
	end
	set_default_options(self.agent)
	return true
end

--- Periodic update with the back-pressure contract. The cadence
-- timer is constructed un-armed, so the first update after setup
-- runs the pass immediately; the timer is reset and started at the
-- end of each pass and later updates are cheap exits until the next
-- expiry. On each pass prune dead groups from the agent's tracked
-- set (an emptied set concludes agent death, with the death
-- notification flowing out of setHealth) and refresh the fuel,
-- homebase (spawn-only seeding; the best-homebase mark invariant
-- runs each pass), bingo, and giveable facts, in that order: the
-- bingo computation needs the homebase facts, the giveable
-- computation the bingo fact.
--
-- No world state symbols are written at runtime;
-- sensors publish memory facts only.
--
-- @return boolean; true when the pass ran (first update after
--     setup, or a cadence expiry), stopping further sensor
--     processing for this update window
function Aircraft:update()
	self._timer:update()
	if self._timer:started() and not self._timer:expired() then
		return false
	end

	prune_dead_groups(self.agent)
	if not self.agent:isDead() then
		set_fuel_fact(self.agent)
		-- homebase facts exist before the bingo fact is
		-- computed: fuel_bingo needs a homebase to plan the
		-- route to; the mark pass beside it keeps FlightPath
		-- serving the best homebase's route
		set_homebase_fact(self.agent)
		mark_homebase_facts(self.agent)
		set_bingo_fact(self.agent)
		set_giveable_fact(self.agent)
	end

	self._timer:reset()
	self._timer:start()
	return true
end

return Aircraft
