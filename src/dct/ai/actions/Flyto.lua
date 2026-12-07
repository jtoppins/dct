-- SPDX-License-Identifier: LGPL-3.0

--- Flyto action base class. Shared behavior of the Flyto* move
-- actions: resolve the goal's destination fact in the agent's memory,
-- command a direct route to its position, and record the destination
-- for a follow-on terminal action to consume. Like every Flyto
-- action this completes when the route has been commanded, not on
-- arrival: the in-range threshold belongs to the terminal action,
-- which varies by purpose (Land's approach distance, A2ARefuel's 5NM
-- join-up).
--
-- The base class is exported but never registered in the actions
-- registry and is never added to an agent; the concrete FlytoNode,
-- FlytoNodeType, and FlytoTarget actions are the registered
-- specializations. Aircraft-only composition is enforced in two
-- layers: the registry keeps Flyto actions off non-aircraft agents
-- (appliesTo), and the procedural precondition below fails for
-- agents without the Air attribute.
--
-- TODO: pathfinding. Direct routes to the destination approximate
-- path finding. The future fix is a sensor that attaches a path to
-- the destination fact (`fact.path`); it should validate cheaply
-- each tick, recompute only on invalidation or TTL expiry, return
-- back-pressure on heavy work, and invalidate when the destination
-- moves, the agent drifts off the computation origin, the fact is
-- retired, or the TTL expires. Flyto can consume `fact.path` then
-- without another rename.
-- @classmod dct.ai.actions.Flyto

local class   = require("dcsext.class")
local WS      = require("dct.ai.WorldState")
local exec    = require("dcsext.ai.exec")
local Waypoint = require("dcsext.ai.Waypoint")
local Route   = require("dcsext.ai.Route")
local Action  = require("dct.interfaces.Action")
local Fact    = require("dct.interfaces.Fact")
local NodeFact = require("dct.objects.NodeFact")
local utils   = require("dct.ai.utils")

--- Fixed-wing cruise altitude in meters (barometric).
local FW_CRUISE_ALT = 7620

--- Helicopter cruise height above ground in meters (2000 ft).
local HELI_CRUISE_AGL = 2000 * 0.3048

local Flyto = class("Flyto", Action)

--- Constructor. Concrete classes pass their GOAP cost,
-- preconditions, effects, and plan order; the shared action state
-- starts here.
-- @param agent the Agent the action is attached to
-- @param cost the GOAP cost of the action
-- @param precond the action's precondition world state properties
-- @param effects the action's effect world state properties
-- @param order the action's plan order
function Flyto:__init(agent, cost, precond, effects, order)
	Action.__init(self, agent, cost, precond, effects, order)
	self.complete = Action.Result.CONTINUE
end

--- Resolve the goal's destination fact in the agent's memory.
-- Abstract: concrete classes must override this with their lookup,
-- an identity fact scan, a node-type scan, or a direct memory-key
-- lookup. The default returns nil, which makes the action
-- unplannable rather than raising.
-- @param goal the goal world state being planned for
-- @return the destination fact, or nil when no fact qualifies
function Flyto:resolveFact(--[[goal]])
	return nil
end

--- Record the destination fact for a follow-on terminal action to
-- consume. The default records it under the agent's "destination"
-- desc key; specializations that feed no terminal action override
-- this as a no-op.
-- @param fact the destination fact
function Flyto:setDestination(fact)
	self.agent:setDescKey("destination", fact)
end

--- Cruise altitude and its DCS altitude reference for the route.
-- Fixed-wing aircraft cruise at a fixed 7620 m BARO. Helicopters
-- hold 2000 ft above ground via a RADIO altitude so DCS follows the
-- terrain along the route. Future path/route representations may
-- carry their altitude directly.
-- @return cruise altitude in meters
-- @return the AI.Task.AltitudeType of the altitude
function Flyto:cruiseAlt()
	if self.agent:hasAttribute("Helicopters") then
		return HELI_CRUISE_AGL, AI.Task.AltitudeType.RADIO
	end
	return FW_CRUISE_ALT, AI.Task.AltitudeType.BARO
end

--- Goal-dependent mission fuel beyond the route burn, in kg. Every
-- goal must reserve the minimum reserve fuel: for refuel
-- (STANCE==REFUELING with ATTARGET) and homebase
-- (ATNODETYPE==HOMEBASE) goals the destination is the point of
-- intended landing and the minimum reserve alone is added; for any
-- other goal the mission must also include a return reserve
-- computed from the destination via utils.fuel_bingo.
--
-- The hook keys off the goal's world state symbols because planning
-- hands procedural preconditions a synthesized goal state (see
-- `GOAPGraph:handle_action`), not a stable goal identity; today
-- plan-time and enter-time reads agree because no action carries a
-- STANCE or ATNODETYPE precondition.
-- @param goal the goal world state being planned for
-- @param destpos the destination position
-- @param fuelMassMax the acting unit type's max internal fuel mass
-- @return reserve fuel mass in kg, or nil if it cannot be computed
function Flyto:reserveFor(goal, destpos, fuelMassMax)
	local reservemass = utils.fuel_perf(self.agent)
	if reservemass == nil then
		return nil
	end

	local stance = goal:get(WS.ID.STANCE)
	local attarget = goal:get(WS.ID.ATTARGET)
	if stance ~= nil and stance.value == WS.STANCE.REFUELING and
	   attarget ~= nil then
		return reservemass
	end

	local nodetype = goal:get(WS.ID.ATNODETYPE)
	if nodetype ~= nil and
	   nodetype.value == NodeFact.TYPES.HOMEBASE then
		return reservemass
	end

	local bingopct = utils.fuel_bingo(self.agent, destpos)
	if bingopct == nil then
		return nil
	end
	return bingopct * fuelMassMax
end

--- Check the agent can reach the fact's position with the fuel it
-- has, holding the goal-dependent reserve in kg. Every goal carries
-- at least the minimum reserve; default goals add the return-to-home
-- reserve computed from the destination (via utils.fuel_bingo).
-- Fails when the agent has no live position, no FUEL fact, missing
-- performance/homebase data, or insufficient fuel. The FUEL fact
-- refreshes on the Aircraft sensor's cadence, so at planning time
-- the check reads a value up to one refresh interval stale; enter()
-- rechecks the same facts at command time.
-- @param goal the goal world state being planned for
-- @param fact the destination fact
-- @return true when the destination is within fuel range
function Flyto:canReach(goal, fact)
	local pos = self.agent:getPoint()
	if pos == nil then
		return false
	end

	local fuelfact = self.agent:getFact(Fact.KEYS.FUEL)
	if fuelfact == nil then
		return false
	end

	local burn, fuelMassMax = utils.fuel_route_burn(self.agent,
							pos,
							fact:getPosition())
	if burn == nil then
		return false
	end

	local reserve = self:reserveFor(goal, fact.position.value, fuelMassMax)
	if reserve == nil then
		return false
	end
	return fuelfact.value.value * fuelMassMax >= burn + reserve
end

--- Common procedural guards: the agent must be an aircraft, the
-- goal's destination fact must exist in memory with a known
-- position, and the destination must be within fuel range. The fuel
-- check failing here keeps GOAP from selecting the goal at all; an
-- unplannable goal leaves the planner with the idle fallback and
-- whatever route the aircraft was last commanded.
-- @param goal the goal world state being planned for
-- @return true when the action may be planned
function Flyto:checkProceduralPreconditions(goal)
	if not self.agent:hasAttribute("Air") then
		return false
	end

	local fact = self:resolveFact(goal)
	if fact == nil or fact:getPosition() == nil then
		return false
	end

	return self:canReach(goal, fact)
end

--- Route the agent to the goal's destination fact. Re-checks the
-- destination's validity and fuel reachability so a fact or fuel
-- state change between planning and entry fails the action instead
-- of tasking a stale route. Fails without commanding anything when
-- the checks fail.
function Flyto:enter()
	self.complete = Action.Result.CONTINUE
	local goal = self.agent:getPlan():getGoal():WS()

	local fact = self:resolveFact(goal)
	if fact == nil or fact:getPosition() == nil then
		self.complete = Action.Result.FAIL
		return
	end

	if not self:canReach(goal, fact) then
		self.complete = Action.Result.FAIL
		return
	end

	local wpt = Waypoint(fact:getPosition(),
			     Waypoint.wpType.TURNING_POINT,
			     Waypoint.wpAction.TURNING_POINT,
			     self.agent:getDescKey("cruisespeed"),
			     self.__clsname)
	wpt:setAlt(self:cruiseAlt())
	local route = Route(true, {wpt})
	local rtask, rtype = route:get()

	self.agent:doTasksForeachGroup({
		exec.wrapTask(rtask, rtype),
	})
	self:setDestination(fact)
	self.complete = Action.Result.SUCCESS
end

--- Determine if the action is complete.
-- @return Action.Result.SUCCESS once the route has been commanded,
--   Action.Result.FAIL when the destination is unknown or out of
--   fuel range, Action.Result.CONTINUE otherwise
function Flyto:isComplete()
	return self.complete
end

return Flyto
