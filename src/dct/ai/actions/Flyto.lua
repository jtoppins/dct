-- SPDX-License-Identifier: LGPL-3.0

--- Flyto action base class. Shared behavior of the Flyto* move
-- actions: resolve the goal's destination fact in the agent's memory,
-- gate it on the FlightPath sensor's avoidance route (`fact.path ~= nil`),
-- and render that path into typed DCS waypoints - corners become
-- TURNING_POINTs (the AI anticipates and cuts, aligned with the
-- squared geometry), the destination overfly point becomes a
-- FLY_OVER_POINT (the AI must arrive before turning; in-range
-- triggers depend on it). Speeds and altitudes come straight from
-- the flight-profile computation's legs - ground speeds per DCS
-- setSpeed/Route semantics - so the renderer adds no policy of its
-- own and the planner certifies reachability for exactly the profile
-- the AI is commanded to fly. Like every Flyto action this completes
-- when the route has been commanded, not on arrival: the in-range
-- threshold belongs to the terminal action, which varies by purpose
-- (Land's approach distance, A2ARefuel's 5NM join-up).
--
-- The base class is exported but never registered in the actions
-- registry and is never added to an agent; the concrete FlytoNode,
-- FlytoNodeType, and FlytoTarget actions are the registered
-- specializations. Aircraft-only composition is enforced in two
-- layers: the registry keeps Flyto actions off non-aircraft agents
-- (appliesTo), and the procedural precondition below fails for
-- agents without the Air attribute.
-- @classmod dct.ai.actions.Flyto

local class   = require("dcsext.class")
local exec    = require("dcsext.ai.exec")
local Waypoint = require("dcsext.ai.Waypoint")
local Route   = require("dcsext.ai.Route")
local Action  = require("dct.interfaces.Action")
local Fact    = require("dct.interfaces.Fact")
local utils   = require("dct.ai.utils")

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

--- Cruise altitude and its DCS altitude reference for the route.
-- Fixed-wing aircraft cruise at the cruisealt desc key (seeded by
-- the Aircraft sensor as 80 percent of the service ceiling, with
-- the fixed-wing figure as the missing-Hmax fallback), BARO.
-- Helicopters hold 2000 ft above ground via a
-- RADIO altitude so DCS follows the terrain along the route. The
-- per-point alt hints of a path slot in inside the flight-profile
-- computation, not here.
-- @return cruise altitude in meters
-- @return the AI.Task.AltitudeType of the altitude
function Flyto:cruiseAlt()
	if self.agent:hasAttribute("Helicopters") then
		return utils.HELI_CRUISE_AGL, AI.Task.AltitudeType.RADIO
	end
	return self.agent:getDescKey("cruisealt") or utils.FW_CRUISE_ALT,
	       AI.Task.AltitudeType.BARO
end

--- Check the agent can reach the fact with the fuel it has, holding
-- the minimum reserve in kg. The outbound burn is the flight profile
-- of the destination fact's remaining path, projected from the
-- agent's current position - the exact polyline and wind-aware
-- ground speeds the renderer commands, by construction. This is the
-- move's half of the fuel split: outbound reachability plus the
-- minimum reserve only; the return leg and the on-task fuel belong
-- to the terminal action that knows its own mission semantics (see
-- `utils.mission_reachable`). Fails when the agent has no live
-- position, no FUEL fact, a pathless destination, missing
-- performance data, or insufficient fuel. The FUEL fact refreshes on
-- the Aircraft sensor's cadence, so at planning time the check reads
-- a value up to one refresh interval stale; enter() rechecks the
-- same facts at command time.
-- @param fact the destination fact
-- @return true when the destination is within fuel range
function Flyto:canReach(fact)
	local pos = self.agent:getPoint()
	if pos == nil then
		return false
	end

	local fuelfact = self.agent:getFact(Fact.KEYS.FUEL)
	if fuelfact == nil then
		return false
	end

	local reservemass, _, acdesc = utils.fuel_perf(self.agent)
	if reservemass == nil then
		return false
	end

	if fact.path == nil then
		return false
	end
	local profile = utils.flightprofile(self.agent, fact.path, pos)
	if profile == nil then
		return false
	end

	return fuelfact.value.value * acdesc.fuelMassMax >=
	       profile.fuel + reservemass
end

--- Common procedural guards: the agent must be an aircraft, the
-- goal's destination fact must exist in memory with a known position
-- and a FlightPath-sensor route (`fact.path ~= nil` - a destination without
-- one is not plannable, e.g. a fully enclosed one), and the
-- destination must be within fuel range. The gate failing here keeps
-- GOAP from selecting the goal at all; an unplannable goal leaves
-- the planner with the idle fallback and whatever route the aircraft
-- was last commanded.
-- @param goal the goal world state being planned for
-- @return true when the action may be planned
function Flyto:checkProceduralPreconditions(goal)
	if not self.agent:hasAttribute("Air") then
		return false
	end

	local fact = self:resolveFact(goal)
	if fact == nil or fact:getPosition() == nil or fact.path == nil then
		return false
	end

	return self:canReach(fact)
end

--- Render the flight profile's computed legs into typed waypoints:
--- DCS I/O over the profile, no policy here. The profile's point
--- list is the priced polyline - the projected start leading, the
--- remaining fixes behind it - so the renderer and the planner
--- certify exactly the same route. Each waypoint flies its
--- departing leg; the destination has none and uses its arriving
--- leg. Corners render TURNING_POINT (the AI anticipates and cuts,
--- aligned with the squared geometry), the overfly destination
--- renders FLY_OVER_POINT (the AI must arrive before turning;
--- in-range triggers depend on it).
-- @param profile the flight-profile computation over the path
-- @param alttype the AI.Task.AltitudeType the policy altitudes fly at
-- @param name the waypoints' name
-- @treturn array of dcsext.ai.Waypoint
local function build_waypoints(profile, alttype, name)
	local wpts = {}
	for j = 1, #profile.points do
		local leg = profile.legs[j] or profile.legs[#profile.legs]
		local kind = "corner"
		if j > 1 then
			kind = profile.points[j].kind
		end
		local action = Waypoint.wpAction.TURNING_POINT
		if kind == "overfly" then
			action = Waypoint.wpAction.FLY_OVER_POINT
		end
		local wpt = Waypoint(profile.points[j].pos,
				     Waypoint.wpType.TURNING_POINT,
				     action, leg.gs, name)
		wpt:setAlt(leg.alt, alttype)
		wpts[#wpts + 1] = wpt
	end
	return wpts
end

--- Render the destination fact's path into typed waypoints and route
-- the agent along it. Re-checks the destination's validity and fuel
-- reachability so a fact or fuel state change between planning and
-- entry fails the action instead of tasking a stale route; a path
-- retired in that window fails the same way. Fails without
-- commanding anything when the checks fail.
--
-- The route is DCS I/O over the flight profile's computed legs, with
-- the projected start waypoint leading - the profile prices and
-- renders from the agent's actual position, so the commanded route
-- is always the remaining mission.
function Flyto:enter()
	self.complete = Action.Result.CONTINUE
	local goal = self.agent:getPlan():getGoal():WS()

	local fact = self:resolveFact(goal)
	if fact == nil or fact:getPosition() == nil or fact.path == nil then
		self.complete = Action.Result.FAIL
		return
	end

	if not self:canReach(fact) then
		self.complete = Action.Result.FAIL
		return
	end

	local pos = self.agent:getPoint()
	if pos == nil then
		self.complete = Action.Result.FAIL
		return
	end
	local profile = utils.flightprofile(self.agent, fact.path, pos)
	if profile == nil then
		self.complete = Action.Result.FAIL
		return
	end

	local _, alttype = self:cruiseAlt()
	local route = Route(true, build_waypoints(profile, alttype,
						  self.__clsname))
	local rtask, rtype = route:get()

	self.agent:doTasksForeachGroup({
		exec.wrapTask(rtask, rtype),
	})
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
