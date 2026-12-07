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
local Action  = require("dct.interfaces.Action")
local InAir   = require("dct.ai.actions.InAir")

local FIVENM = 9300 -- 5NM in meters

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

--- Snapshot the destination and in-range state.
function Land:enter()
	InAir.enter(self)
	self.destination = self.agent:getDescKey("destination")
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
