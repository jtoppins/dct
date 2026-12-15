-- SPDX-License-Identifier: LGPL-3.0

--- FindTanker sensor. Discovers the coalition's tanker service units,
-- gates each for usability (live, airborne, agent-controlled, and able
-- to cover the receiver's refuel deficit), and maintains a single
-- sticky A2ARefuel goal against the selected tanker. The composition
-- publishes memory facts only - the tanker's Character fact keyed
-- by the fact's own memory name (`getName`), carrying
-- `Fact.PATH.CONTINUOUS` so FlightPath keeps a route to it for
-- A2ARefuel's plannability gate, plus the A2ARefuel GoalFact - and
-- never writes world state. Cadence is 600 s
-- because tankers do not change often: the composition runs on
-- the sensor's first update pass (the arm-at-end contract leaves
-- the cadence timer un-armed until that pass ends) and again on
-- each expiry, while update() returns false between expiries as
-- back-pressure. A still-usable pinned tanker keeps its goal across
-- expiries; only its fact position is refreshed in place (the
-- refresh also re-asserts the fact's `Fact.PATH.CONTINUOUS` mark
-- idempotently, healing an adoption-cycle demotion), so a
-- marginally closer usable tanker never causes mid-run plan churn.
-- Discovery is
-- cadence-driven: a receiver whose first pass runs before its
-- tanker's first Aircraft pass seeds GIVEABLEFUEL has no goal until
-- the next 600 s expiry.
-- @classmod dct.ai.sensors.FindTanker

local class    = require("dcsext.class")
local Timer    = require("dcsext.Timer")
local vector   = require("dcsext.vector")
local singleton = require("dcsext.singleton")
local Sensor   = require("dct.interfaces.Sensor")
local Fact     = require("dct.interfaces.Fact")
local GoalFact = require("dct.objects.GoalFact")
local WS       = require("dct.ai.WorldState")
local A2ARefuel = require("dct.ai.goals.A2ARefuel")
local utils    = require("dct.ai.utils")

local UPDATE_TIME = 600
-- full confidence (the Attribute confidence scale tops out at 1): a
-- tanker fact is only composed from a usability-verified,
-- mass-balanced discovery pass
local IMPORTANCE = 1

--- Discover tanker service units for the agent's coalition, deduped
-- by tanker group/agent name; group names are keys, so the first
-- unit encountered for a name wins and a multi-ship tanker group
-- yields a single entry. A service unit whose group or group name
-- does not resolve is skipped rather than erroring the update loop.
-- @param agent the Agent whose coalition is queried
-- @return table mapping tanker group name to one service-list unit
local function discover(agent)
	local found = {}
	local units = coalition.getServiceProviders(
		agent.owner, coalition.service.TANKER) or {}

	for _, unit in ipairs(units) do
		local grp = unit:getGroup()
		local name = grp ~= nil and grp:getName()
		if name ~= nil and found[name] == nil then
			found[name] = unit
		end
	end
	return found
end

--- A tanker unit is usable when it is live and airborne, its
-- controlling agent resolves through the dcsext singleton registry
-- (a nil tracker or nil agent means no controlling agent - a
-- player-flown tanker), and that agent's GIVEABLEFUEL mass covers
-- the receiver's refuel deficit (the boundary counts: giveable
-- equal to the deficit passes).
local function is_usable(unit, name, deficit)
	if not utils.is_unit_live(unit) or not unit:inAir() then
		return false
	end

	local tracker = singleton.getSingleton("AgentTracker")
	local tanker = tracker and tracker:getAgent(name)
	if tanker == nil then
		return false
	end

	local giveable = tanker:getFact(Fact.KEYS.GIVEABLEFUEL)
	if giveable == nil then
		return false
	end
	return giveable.value.value >= deficit
end

--- Refresh the pinned tanker's character fact position in place when
-- the pin still exists in the current service list and still passes
-- the usability gate; the fact table and the goal are untouched so
-- the plan is not churned. The fact's `Fact.PATH.CONTINUOUS` mark is
-- re-asserted on the same pass - idempotent, and never over an
-- adoption-owned `Fact.PATH.NOW` - so a mark an adoption cycle
-- demoted is healed without recomposition. The paired A2ARefuel goal
-- fact is not re-checked here: retire is the sole deleter of that
-- fact and it always clears the pin with it, so a live pin implies a
-- live goal. Returns false when the pin must be reselected (no pin,
-- tanker gone, or gate failed).
local function try_refresh(self, units, deficit)
	local key = self._pin
	if key == nil then
		return false
	end

	local fact = self.agent:getFact(key)
	if fact == nil then
		return false
	end
	-- the DCS world keys off the raw group name the fact
	-- describes; the pin itself is the composed memory name
	local name = fact.object.value
	local unit = units[name]
	if unit == nil or not is_usable(unit, name, deficit) then
		return false
	end

	fact:setPosition(vector.Vec3(unit:getPoint()))
	-- re-assert the mark idempotently: an adoption cycle may
	-- have demoted the pinned fact to OFF, and NOW belongs to
	-- adoption alone
	if fact:getPathNeeded() ~= Fact.PATH.NOW then
		self.agent:markPath(key, Fact.PATH.CONTINUOUS)
	end
	return true
end

--- Select the usable tanker nearest to the agent's position.
-- @return the nearest usable unit and its group name, or nil when no
--     tanker passes the usability gate
local function nearest(self, units, deficit)
	local pos = vector.Vec3(self.agent:getPoint())
	local best, bestname, bestdist

	for name, unit in pairs(units) do
		if is_usable(unit, name, deficit) then
			local dist = vector.distance(pos,
				vector.Vec3(unit:getPoint()))
			if bestdist == nil or dist < bestdist then
				best, bestname, bestdist = unit, name, dist
			end
		end
	end
	return best, bestname
end

--- Test whether a memory fact is the A2ARefuel goal fact composed
-- for the named tanker key.
local function is_pin_goal(fact, key)
	return fact.type == Fact.TYPES.GOAL and
	       fact.goal ~= nil and fact.goal:isa(A2ARefuel) and
	       fact.goal:WS():get(WS.ID.ATTARGET).value == key
end

--- Retire the character fact and the A2ARefuel goal fact the sensor
-- previously composed for the named tanker; a nil key is a no-op.
-- The character fact is deleted by the pin, which is the composed
-- memory name the sensor stored it under (CharacterFact composition
-- is tanker-exclusive today). The path mark lives on the fact, so
-- the retirement removes the mark with it - no `Fact.PATH.OFF`
-- demotion call is needed and no stale mark outlives the fact.
local function retire(agent, key)
	if key == nil then
		return
	end

	agent:deleteFacts(function(fact, fkey)
		if fkey == key and fact.type == Fact.TYPES.CHARACTER then
			return true
		end
		return is_pin_goal(fact, key)
	end)
end

--- One discovery/gate/select pass, run identically on the first
-- update pass and on each expiry: refresh the pinned tanker's fact
-- position in place when it
-- is still usable; otherwise retire the previous character fact and
-- goal fact and compose a character fact (keyed by the fact's
-- memory name) plus an A2ARefuel GoalFact carrying the same name as
-- the nearest usable tanker. The composed fact is marked
-- `Fact.PATH.CONTINUOUS` the moment it lands - CONTINUOUS rather
-- than ONCE because the tanker is mobile and a once-computed path
-- strands stale; A2ARefuel's adoption re-marks it `Fact.PATH.NOW`
-- on top. With no usable tankers everything is retired and nothing
-- is composed.
local function compose(self)
	local agent = self.agent
	local units = discover(agent)
	local deficit = utils.refuel_deficit(agent)

	if try_refresh(self, units, deficit) then
		return
	end

	retire(agent, self._pin)
	self._pin = nil

	local unit = nearest(self, units, deficit)
	if unit == nil then
		return
	end

	local fact = utils.build_tanker_fact(unit, agent.owner,
					    IMPORTANCE)
	local key = fact:getKey()
	agent:setFact(key, fact)
	agent:markPath(key, Fact.PATH.CONTINUOUS)
	agent:setFact(nil, GoalFact(A2ARefuel(key)))
	self._pin = key
end

local FindTanker = class("FindTanker", Sensor)

--- Constructor. Runs at order 30 - after the Aircraft sensor (order
-- 20) publishes the fuel facts and before the Planning sensor (order
-- 70) scores goals - on a 600 s cadence, since tankers do not change
-- often. The controlling-agent lookup happens through the dcsext
-- singleton registry at usability-gate time, so the constructor
-- takes no lookup argument.
-- @param agent the Agent the sensor is attached to
function FindTanker:__init(agent)
	Sensor.__init(self, agent, 30)
	self._pin = nil
	self._timer = Timer(UPDATE_TIME, timer.getTime)
end

--- Periodic update with the back-pressure contract: the cadence
-- timer starts un-armed, so the first update after setup runs the
-- composition immediately; between expiries the timer only ticks
-- and this returns false as a cheap early exit; on an expiry the
-- composition runs and the timer is re-armed at the end of the
-- pass, so each expiry is measured pass-to-pass.
--
-- @return boolean; true when the composition ran (first update
--     after setup, or a cadence expiry), stopping further sensor
--     processing for this update window
function FindTanker:update()
	self._timer:update()
	if self._timer:started() and not self._timer:expired() then
		return false
	end

	compose(self)
	self._timer:reset()
	self._timer:start()
	return true
end

return FindTanker
