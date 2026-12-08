-- SPDX-License-Identifier: LGPL-3.0

--- Land action. Routes the group to its destination airbase and waits
-- until all units have landed.
-- @classmod dct.ai.actions.Land

local class   = require("dcsext.class")
local WS      = require("dct.ai.WorldState")
local goap    = require("dcsext.containers.goap")
local exec    = require("dcsext.ai.exec")
local options = require("dcsext.ai.options")
local Waypoint= require("dcsext.ai.Waypoint")
local Route   = require("dcsext.ai.Route")
local fenum   = require("dcsext.enum")
local vector  = require("dcsext.vector")
local Fact    = require("dct.interfaces.Fact")
local NodeFact = require("dct.objects.NodeFact")
local utils   = require("dct.ai.utils")
local Action  = require("dct.interfaces.Action")
local InAir   = require("dct.ai.actions.InAir")

local FIVENM = 9300 -- 5NM in meters

--- On-task fuel for the approach, pattern, and landing, in seconds
-- of maximum flow: the phase where the aircraft is slow and heavy
-- over the field. Land owns its flow basis - military power, no
-- afterburner in the pattern.
local APPROACH_TIME = 120

-- TODO: may need to implement a timeout and despawn the units
-- if the units don't land in a reasonable amount of time.
-- Also, need to consider airbase settings, needing not to land
-- to say the agent has recovered at the airbase.

local Land = class("Land", InAir)

--- Constructor.
-- @param agent the Agent the action is attached to
function Land:__init(agent)
	InAir.__init(self, agent, 3, {
		-- preconditions
		-- TODO: might need to set ROE to something 'safe'
	}, {
		-- effects
		goap.Property(WS.ID.INAIR, false),
	}, 100)

	self.patternalt = 915 -- 3000ft
	if agent:hasAttribute("Helicopters") then
		self.patternalt = 244 -- 800ft
	end
end

--- Resolve the destination fact the paired move resolves: the
-- goal's ATNODETYPE node-type scan (FlytoNodeType's), so plan-time
-- and enter-time reads agree by construction - if the best homebase
-- fact changed mid-flight, enter re-picks the survivor (the correct
-- behavior for a type-keyed goal).
-- @param agent the Agent whose memory is scanned
-- @param goal the goal world state
-- @return the destination fact, or nil
local function resolve_destination(agent, goal)
	local prop = goal:get(WS.ID.ATNODETYPE)
	if prop == nil or prop.value == nil or
	   prop.value == NodeFact.TYPES.INVALID then
		return nil
	end
	return utils.find_best_fact(agent, function(fact)
		return fact.type == Fact.TYPES.NODE and
		       fact.objtype.value == prop.value and
		       fact:getPosition() ~= nil
	end, utils.max_obj_confidence)
end

--- Plan-time mission fuel check: resolve the destination fact the
-- same way the paired move does (the homebase type-scan), then
-- require the fuel aboard to cover the outbound burn, this
-- terminal's on-task cost, and the minimum reserve. Land is the
-- landing site - the plan ends on the ground - so no return leg is
-- priced here.
-- @param goal the goal world state being planned for
-- @return true when the destination resolves and the mission is
--   fuel-feasible
function Land:checkProceduralPreconditions(goal)
	local fact = resolve_destination(self.agent, goal)
	if fact == nil then
		return false
	end
	return utils.mission_reachable(self.agent, fact, self:cost(),
					false)
end

--- On-task fuel expenditure for the GOAP plan cost: the approach,
-- pattern, and landing at the maximum flow rate - fuel expended,
-- never a gain, and agent-level context only (the A* calls cost()
-- with no arguments).
-- @return number the approach allowance in kg
function Land:cost()
	local acdesc = self.agent:getDescKey("desc")
	if acdesc == nil then
		return 0
	end
	return acdesc.Kmax*APPROACH_TIME
end

--- Calculate the distance from the destination at which the group is
-- considered in-range; helicopters use a fixed 5NM, airplanes scale
-- the in-range distance with their altitude following a "rule of
-- three" adjusted to a 6 degree slope (about 2.9km per 304.8m of
-- altitude).
function Land:calcInRange()
	if self.agent:hasAttribute("Helicopters") then
		-- If the helo is within 5NM then we are inrange.
		self.inrange_dist = FIVENM
	else
		local alt = self.agent:getPoint().y -
			    self.destination:getPosition().y
		self.inrange_dist = ((alt / 305) * 2908) + FIVENM
	end
end

--- Set the start waypoint 2km from the lead unit's position and in
-- the direction of the airbase.
-- @param route the Route to add the waypoint to
-- @param dist current distance from the destination
function Land:wptStart(route, dist)
	if dist < FIVENM then
		return
	end

	local pos2d   = vector.Vec2(self.agent:getPoint())
	local abpos2d = vector.Vec2(self.destination:getPosition())
	local unitvec = vector.unitvec(abpos2d - pos2d)
	local p2d     = pos2d + (2000 * unitvec)
	-- Vec3 has no two-argument height constructor; build from the
	-- 2D point and set the altitude from the lead unit's position
	local point = vector.Vec3.new(p2d.x, self.agent:getPoint().y,
				      p2d.y)
	local wpt = Waypoint(point,
			     Waypoint.wpType.TURNING_POINT,
			     nil,
			     self.agent:getDescKey("cruisespeed"),
			     "Start")
	route:addWaypoint(wpt)
end

--- Set the terminal waypoint 5NM from the airbase in the direction
-- of the unit, at the pattern altitude.
-- @param route the Route to add the waypoint to
-- @param dist current distance from the destination
function Land:wptTerminal(route, dist)
	if dist < FIVENM then
		return
	end

	local pos2d   = vector.Vec2(self.agent:getPoint())
	local abpos2d = vector.Vec2(self.destination:getPosition())
	local unitvec = vector.unitvec(pos2d - abpos2d)
	local point = vector.Vec3(self.destination:getPosition()) +
		      vector.Vec3.new(FIVENM * unitvec.x, self.patternalt,
				      FIVENM * unitvec.y)
	local wpt = Waypoint(point,
			     Waypoint.wpType.TURNING_POINT,
			     nil,
			     self.agent:getDescKey("cruisespeed"),
			     "Terminal")
	route:addWaypoint(wpt)
end

--- Set the landing waypoint for the destination airbase.
-- @param route the Route to add the waypoint to
function Land:wptLand(route)
	local ab = Airbase.getByName(self.destination.object.value)
	local wpt = Waypoint.createLandingTakeoff(
				ab,
				Waypoint.wpType.LAND,
				self.agent:getDescKey("cruisespeed"))
	route:addWaypoint(wpt)
end

--- Command the route; sets a formation appropriate for congested
-- airspace and the route to fly to the destination airbase.
function Land:setRoute()
	self.landcmd = true
	local route = Route(true)
	local distFromDest = vector.distance(
		vector.Vec3(self.agent:getPoint()),
		vector.Vec3(self.destination:getPosition()))

	self:wptStart(route, distFromDest)
	self:wptTerminal(route, distFromDest)
	self:wptLand(route)

	local formation
	if self.agent:hasAttribute("Helicopters") then
		formation = { options.createAirFormation(
			fenum.FORMATION.TYPE.HEL_COLUMN,
			fenum.FORMATION.DISTANCE.CLOSE) }
	else
		formation = { options.createAirFormation(
			fenum.FORMATION.TYPE.ECHELON_RIGHT,
			fenum.FORMATION.DISTANCE.CLOSE) }
	end

	local rtask, rtype = route:get()

	self.agent:doTasksForeachGroup({
		exec.wrapTask(formation[1], formation[2]),
		-- TODO: set group to tower frequency
		-- exec.wrapTask(commands.setFrequency(freq, mod)),
		exec.wrapTask(rtask, rtype),
	})
end

--- Snapshot the destination and in-range state. The destination is
-- the plan goal's ATNODETYPE resolution - the same resolution as
-- the plan-time mission check, so plan time and enter time agree by
-- construction (if the best homebase fact changed mid-flight, enter
-- re-picks the survivor). The desc "destination" channel is gone:
-- the plan goal's WS is the destination authority.
function Land:enter()
	InAir.enter(self)
	self.destination = resolve_destination(self.agent,
		self.agent:getPlan():getGoal():WS())
	self.destresolved = self.destination ~= nil
	if not self.destresolved then
		return
	end
	self:calcInRange()
	self.inrange = false
	self.landcmd = false
end

--- Wait until all units of the group land. First close to in-range
-- distance of the destination, then command the landing route, then
-- wait for every tracked unit to report a landing, folded from the
-- action's own per-unit state rather than the WS symbol's history
-- (under the WorldState access protocol the symbol is
-- action-maintained, but the fold stays: self-contained and immune
-- to symbol staleness). Dead units drop out via handleDead, so the
-- fold covers live tracked units only; an empty set continues - a
-- fully dead group terminates via agent death/removal, not by
-- claiming success.
--
-- @return Action.Result.CONTINUE while landing,
--   Action.Result.SUCCESS once landed
function Land:isComplete()
	if not self.destresolved then
		-- the destination fact left memory between planning
		-- and entry: the route cannot be commanded
		return Action.Result.FAIL
	end

	if self.inrange == false then
		local dist = vector.distance(
			vector.Vec3(self.destination:getPosition()),
			vector.Vec3(self.agent:getPoint()))
		self.inrange = (dist <= self.inrange_dist)
		return Action.Result.CONTINUE
	end

	if self.landcmd == false then
		self:setRoute()
		return Action.Result.CONTINUE
	end

	self:processChangeState()
	if next(self._inair) == nil then
		return Action.Result.CONTINUE
	end

	for _, inair in pairs(self._inair) do
		if inair then
			return Action.Result.CONTINUE
		end
	end

	self.destination = nil
	return Action.Result.SUCCESS
end

return Land
