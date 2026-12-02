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

--- Sets defaults for aircraft groups and monitors which airbases the
-- group will use to recover to.
local Aircraft = class("Aircraft", Sensor)

--- Constructor. The sensor runs at order 20 so it publishes its facts
-- before the Planning sensor (order 70) scores the agent's goals.
-- @param agent the Agent the sensor is attached to
function Aircraft:__init(agent)
	Sensor.__init(self, agent, 20)
	self._timer = Timer(UPDATE_TIME, timer.getTime)
	self._count = 0
end

--- Seed the agent's description with aircraft performance data.
-- This is a stub: the values are reasonable defaults, a future
-- system/database keyed on the tracked unit types will replace them.
-- @param agent the Agent to seed
local function seed_typeinfo(agent)
	-- TODO: replace the stubbed type lookup with a real
	-- system/database lookup keyed on the tracked unit types.
	local cnt = {}
	for _, unit in agent:iterateUnits() do
		local tname = unit:getTypeName()
		cnt[tname] = (cnt[tname] or 0) + 1
	end

	agent:setDescKey("unitTypeCnt", cnt)
	agent:setDescKey("cruisespeed", 200)  -- m/s, ~390 kn cruise
	-- reserve floor: 30 minutes of the acting type's non-afterburning
	-- max mass flow (Kmax), which Unit.getDescByName reports for every
	-- aircraft; fall back to 500 kg when no type description is
	-- available so the desc entry always exists
	local actype = next(cnt)
	local acdesc = actype ~= nil and Unit.getDescByName(actype) or nil
	if acdesc ~= nil and acdesc.Kmax ~= nil then
		agent:setDescKey("reservefuel", 30 * 60 * acdesc.Kmax)
	else
		agent:setDescKey("reservefuel", 500)
	end
	agent:setDescKey("refuelpct", 0.85)   -- fuel fraction to refuel to
end

--- Seed the fuel fact for the RTB/Refuel goal relevance functions.
local function seed_fuel(agent)
	agent:setFact(Fact.KEYS.FUEL, ValueFact(find_lowest_fuel(agent), 1))
end

local function sortairbases(a, b)
	return a.dist < b.dist
end

--- Seed homebase node facts. When the agent knows no homebase a last
-- resort set of the two closest airbases of the agent's coalition is
-- used. No consideration is made whether the airbase can support the
-- aircraft.
local function set_homebase_fact(agent)
	if agent:hasFact(utils.is_homebase_fact) then
		return
	end

	local agentpos = vector.Vec3(agent:getPoint())
	local airbases = {}
	for _, base in ipairs(coalition.getAirbases(agent.owner) or {}) do
		local info = {}
		info.name = base:getName()
		info.point = vector.Vec3(base:getPoint())
		info.dist = vector.distance(agentpos, info.point)
		table.insert(airbases, info)
	end
	table.sort(airbases, sortairbases)

	local i = 1
	while i <= #airbases and i <= 2 do
		local node = utils.build_homebase_fact(airbases[i].name,
						       2 - i)
		agent:setFact(nil, node)
		i = i + 1
	end
end

--- Seed the bingo fact, the fuel percentage at which the agent wants
-- to be home.
local function set_bingo_fact(agent)
	local bingo = utils.fuel_bingo(agent, agent:getPoint())
	agent:setFact(Fact.KEYS.BINGO, ValueFact(bingo, 1))
end

--- Publish the giveable fuel fact: the kilograms of fuel the agent
-- could hand over, its lowest internal fuel mass minus the bingo
-- mass and the reserve. Only agents with the DCS "Tankers"
-- attribute carry fuel others can take, and the bingo fact must
-- already be seeded (set_bingo_fact); otherwise nothing is
-- published. The raw fuel fraction fact is left untouched (the
-- tanker's own RTB relevance needs it); the FindTanker sensor's
-- usability gate reads this giveable fact instead.
local function seed_giveable(agent)
	if not agent:hasAttribute("Tankers") then
		return
	end

	local bingo = agent:getFact(Fact.KEYS.BINGO)
	if bingo == nil then
		return
	end

	local actype = next(agent:getDescKey("unitTypeCnt"))
	local fuelMassMax = Unit.getDescByName(actype).fuelMassMax
	local fuel_kg = find_lowest_fuel(agent) * fuelMassMax
	local bingo_kg = bingo.value.value * fuelMassMax
	local reserve_kg = agent:getDescKey("reservefuel")

	agent:setFact(Fact.KEYS.GIVEABLEFUEL,
		     ValueFact(fuel_kg - (bingo_kg + reserve_kg), 1))
end

--- Spawn-time initialization. Applies the default AI options, seeds
-- the stubbed performance data, seeds the fuel, homebase, bingo,
-- and (for tankers) giveable fuel facts the agent's goals read, and
-- seeds the initial INAIR state (the setup-time WorldState
-- exception). Health is not written: the agent is created
-- OPERATIONAL. Groups reporting no live units keep the world state
-- and fact defaults.
function Aircraft:setup()
	seed_typeinfo(self.agent)
	if next(self.agent:getDescKey("unitTypeCnt")) ~= nil then
		set_default_options(self.agent)
		seed_inair(self.agent)
		set_homebase_fact(self.agent)
		seed_fuel(self.agent)
		set_bingo_fact(self.agent)
		seed_giveable(self.agent)
	end
	self._timer:reset()
	self._timer:start()
end

--- Periodic update. On each expiry prune dead groups from the
-- agent's tracked set (an emptied set concludes agent death, with
-- the death notification flowing out of setHealth) and refresh the
-- fuel and giveable fuel facts; every second expiry the bingo and
-- homebase facts are refreshed as well, the 600 s cadence the attic
-- ran them at. No world state symbols are written at runtime;
-- sensors publish memory facts only.
--
-- @return boolean; true on an expiry, stopping further sensor
--     processing for this update window
function Aircraft:update()
	self._timer:update()
	if not self._timer:expired() then
		return false
	end

	self._timer:reset()
	self._timer:start()

	prune_dead_groups(self.agent)
	if self.agent:isDead() then
		return true
	end

	seed_fuel(self.agent)
	seed_giveable(self.agent)

	self._count = self._count + 1
	if self._count % 2 == 0 then
		set_homebase_fact(self.agent)
		set_bingo_fact(self.agent)
	end

	return true
end

return Aircraft
