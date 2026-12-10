-- SPDX-License-Identifier: LGPL-3.0

--- AttackRunway action. The AIRBASE-kind strike: carpet-bombs the
-- runway whose threshold the agent reaches first, with the run
-- leading away from the approach, aligned with the runway's
-- course. Band mate of Bombing - the two are alternatives for the
-- same TARGETDEAD symbol, discriminated by fact kind at plan time -
-- and inherits the band, effects, four-point Mission tasking,
-- three-phase completion machine, fuel gate and liveness polling
-- from it; only the geometry, the task and the on-task allowance
-- differ.
--
-- The ingress follows the direct agent-to-offset course unless the
-- final turn onto the carpet heading would exceed 80 degrees, in
-- which case it swings radially around the offset point onto the
-- boundary - the aircraft must never be commanded to fly twelve
-- miles along the runway heading, nor to make a hairpin onto the
-- run.
--
-- DCS's own BombingRunway task is rejected (author experience: it
-- does not work well); the strike is a carpetBombing run instead.
-- Completion is delivery-based in v1: AIRBASE liveness is true by
-- definition and no airbase agents exist on this branch to verify
-- crater damage, so a commanded run with stores released succeeds
-- at the egress point and a pre-release timeout fails into replan
-- (the ammo gate then unplans an empty-handed agent into RTB). The
-- attic RunwaySensor's impact machinery is the eventual BDA
-- authority and stays with the future airbase-agent feature.
-- @classmod dct.ai.actions.AttackRunway
local class  = require("dcsext.class")
local check  = require("dcsext.check")
local tasks  = require("dcsext.ai.tasks")
local vector = require("dcsext.vector")
local Fact   = require("dct.interfaces.Fact")
local Bombing = require("dct.ai.actions.Bombing")

--- Final-turn limit onto the carpet heading, radians: an ingress
-- whose course would demand a steeper turn onto the runway axis
-- swings radially around the offset point until it lands on the
-- boundary (turns of exactly the limit are allowed).
local FINAL_TURN_LIMIT = math.rad(80)

--- On-task allowance for the carpet run, in seconds: the runway
-- length at strike ground speed, priced as a fixed figure the way
-- Land prices its approach (a run is 2-4 km - about 15-30 seconds
-- - and the conservative end costs a fuel gate nothing honest).
local CARPET_TIME = 30

--- Runway geometry, ported from the attic RunwaySensor's Runway
-- class (the impact/health machinery is not ported - airbase agents
-- are the future authority). Builds the center, the along-runway
-- axis and the four corners from an `AirbaseRunway` table
-- (`course`, `name`, `position`, `width`, `length`), and answers
-- the dot-product containment test.
--
-- Course convention: the DCS stub documents `course` in degrees,
-- standard heading clockwise from true north; the world direction
-- is `(cos theta, sin theta)` in (x, z) - the same mapping
-- `dcsext.world.unit.getHeading` pins by composing `atan2(z, x)`.
-- The attic computed `theta = course * -1` and fed radians to
-- cos/sin; attic-or-stub is wrong and the in-game verification is
-- still outstanding - this port follows the stub's documented
-- units and the in-repo heading mapping.
local Runway = class("Runway")

--- Constructor.
-- @param rwy an AirbaseRunway table (course in degrees, position
--   Vec3, width and length in meters)
function Runway:__init(rwy)
	local theta = math.rad(check.number(rwy.course))
	local center = vector.Vec2(rwy.position)
	local axis = vector.Vec2.new(math.cos(theta), math.sin(theta))
	local perp = vector.Vec2.new(-axis.y, axis.x)

	self.center = center
	self.course = theta
	self.name   = rwy.name
	self.length = check.number(rwy.length)
	self.width  = check.number(rwy.width)
	self.v1 = axis * (self.length / 2) -- half-length axis
	self.v2 = perp * (self.width / 2)  -- half-width axis
	self.corners = {
		center + self.v1 + self.v2,
		center - self.v1 + self.v2,
		center - self.v1 - self.v2,
		center + self.v1 - self.v2,
	}
	self.AB    = self.corners[1] - self.corners[2]
	self.BC    = self.corners[2] - self.corners[3]
	self.dotAB = vector.dot(self.AB, self.AB)
	self.dotBC = vector.dot(self.BC, self.BC)
end

--- Check if a point is inside the runway's boundary. A point M is
-- inside the area defined by corners A, B and C if and only if
-- 0 <= dot(AB,AM) <= dot(AB,AB) and 0 <= dot(BC,BM) <= dot(BC,BC).
-- The attic's chained comparison (`0 <= dotAM <= dotAB`) is a Lua
-- type error - booleans compare against numbers - fixed here as
-- explicit conjunctions.
-- @param p the point to test
-- @treturn bool true when the point is inside the runway bounds
function Runway:contains(p)
	local m = vector.Vec2(p)
	local dotAM = vector.dot(self.AB, self.corners[1] - m)
	local dotBM = vector.dot(self.BC, self.corners[2] - m)

	return dotAM >= 0 and dotAM <= self.dotAB and
	       dotBM >= 0 and dotBM <= self.dotBC
end

--- The threshold nearest the given point, the run direction
-- leading away from it down the runway, and that direction's angle
-- in radians for the carpet task: the approach ends at the nearer
-- threshold so the run never sweeps back toward the aircraft. The
-- direction derives from the course (never from a coordinate
-- inverse), so it stays exact at the axis tie.
-- @param from2d the approaching point (Vec2)
-- @treturn Vec2 the threshold point
-- @treturn Vec2 the run direction unit vector
-- @treturn number the run direction angle in radians, in [0, 2*pi)
function Runway:thresholdFrom(from2d)
	local a = self.center + self.v1
	local b = self.center - self.v1

	if vector.distance(from2d, a) <= vector.distance(from2d, b) then
		return a,
		       vector.Vec2.new(math.cos(self.course +
						math.pi),
				       math.sin(self.course +
						math.pi)),
		       (self.course + math.pi) % (2 * math.pi)
	end
	return b,
	       vector.Vec2.new(math.cos(self.course),
			       math.sin(self.course)),
	       self.course
end

--- Swing the inbound course onto the run heading when the final
-- turn would exceed the limit: rotate the course by the minimal
-- delta that lands the turn exactly on the boundary (turns of
-- exactly the limit are allowed). A course already inside the
-- limit passes through unchanged.
-- @param inbound the direct agent-to-offset course (Vec2, unit)
-- @param rundir the carpet run direction (Vec2, unit)
-- @treturn Vec2 the clamped course
local function clamp_inbound(inbound, rundir)
	local cross = inbound.x * rundir.y - inbound.y * rundir.x
	local dot = inbound.x * rundir.x + inbound.y * rundir.y
	dot = math.max(-1, math.min(1, dot))
	local turn = math.acos(dot)
	if turn <= FINAL_TURN_LIMIT then
		return inbound
	end
	local sgn = cross >= 0 and 1 or -1
	return inbound:rotate(sgn * (turn - FINAL_TURN_LIMIT))
end

local AttackRunway = class("AttackRunway", Bombing)

--- The geometry class is exported for tests and for the future
-- airbase-agent feature's reuse.
AttackRunway.Runway = Runway
--- The carpet run's on-task allowance in seconds.
AttackRunway.CARPET_TIME = CARPET_TIME

--- Constructor. Inherits the band, effects, four-point tasking,
-- completion machine, fuel gate and liveness polling from Bombing
-- unchanged.
-- @param agent the Agent the action is attached to
function AttackRunway:__init(agent)
	Bombing.__init(self, agent)
end

--- AIRBASE-kind facts only: the fact-kind discrimination that makes
-- this action Bombing's band alternative.
-- @param fact the goal's target fact
-- @treturn bool true only for AIRBASE-kind facts
function AttackRunway:acceptedKind(fact)
	return fact:getObjectKind() == Fact.OBJKIND.AIRBASE
end

--- The airbase must expose runways to strike; without one the
-- carpet run has nothing to align with and the gate failing here
-- keeps the action from failing into a replan loop.
-- @param _ the goal's target fact (unused)
-- @param obj the resolved Airbase object
-- @treturn bool true when the airbase exposes at least one runway
function AttackRunway:validateTarget(_ --[[fact]], obj)
	local runways = obj:getRunways()
	return runways ~= nil and #runways > 0
end

--- Build the four-point strike geometry along the runway: the
-- runway whose threshold the agent reaches first (the run leads
-- away from the approach), the offset one attack leg short of that
-- threshold on the run axis, the ingress on the direct
-- agent-to-offset course clamped to a final turn of at most
-- FINAL_TURN_LIMIT onto the carpet heading, and the egress and
-- catch-up points off the inbound radial as in the generic case.
-- @param _ the target fact (unused here; the object carries the
--   runways)
-- @param obj the fact's resolved Airbase object
-- @treturn table the geometry `{ ingress, offset, egress, exit,
--   threshold, carpetlen, runangle }` as Vec2 points plus the `gs`
--   and `alt` scalars, or nil without a live agent position or a
--   usable runway
function AttackRunway:strikeGeometry(_, obj)
	local pos = self.agent:getPoint()
	if pos == nil then
		return nil
	end
	local alt = pos.y
	local agentpos = vector.Vec2(pos)

	local runways = obj:getRunways()
	if runways == nil or #runways == 0 then
		return nil
	end

	local bestth, bestrun, bestlen, bestangle, bestdist
	for _, rwy in ipairs(runways) do
		local r = Runway(rwy)
		local th, rundir, runangle = r:thresholdFrom(agentpos)
		local d = vector.distance(agentpos, th)
		if bestdist == nil or d < bestdist then
			bestth, bestrun, bestlen, bestangle, bestdist =
				th, rundir, r.length, runangle, d
		end
	end

	local gs = self:strikeGS(agentpos, bestth, alt)
	local offset = bestth - bestrun * (gs * self:legTime())

	-- the aircraft flies the direct course to the offset point
	-- unless the final turn onto the carpet heading would
	-- exceed the limit; then the ingress swings radially
	-- around the offset point onto the boundary (the degenerate
	-- agent-at-offset case falls back to the run direction)
	local inbound = clamp_inbound(
		vector.unitvec(offset - agentpos) or bestrun, bestrun)

	local ingress = offset - inbound * Bombing.INGRESS_DIST
	local egressdir = inbound:rotate(math.pi / 2)
	local egress = bestth + egressdir * Bombing.EGRESS_DIST
	local exit = egress + egressdir * (gs *
					   Bombing.CATCHUP_LEG_TIME)

	return {
		ingress = ingress, offset = offset,
		egress = egress, exit = exit,
		gs = gs, alt = alt,
		threshold = bestth, carpetlen = bestlen,
		runangle = bestangle,
	}
end

--- Carpet-bomb the runway threshold the geometry picked: the run
-- starts at that threshold and leads away from the approach, at
-- the one-pass expenditure policy.
-- @param fact the target fact
-- @param _ the fact's resolved DCS object (the geometry resolved
--   the runway)
-- @param geo the geometry table carrying the threshold, carpet
--   length and run angle
-- @return the task table, or nil when the geometry carried no
--   threshold
-- @return the task type classification
function AttackRunway:strikeTask(fact, _, geo)
	if geo.threshold == nil then
		return nil
	end
	return tasks.carpetBombing(geo.threshold, geo.carpetlen, {
		weaponType = fact:getWeapontype(),
		expend = AI.Task.WeaponExpend.ALL,
		direction = geo.runangle,
	})
end

--- The carpet run joins the on-task window (the fixed allowance
-- rides both the phase-2 budget and the fuel cost through this
-- hook).
-- @return number the carpet allowance in seconds
function AttackRunway:employExtraTime()
	return CARPET_TIME
end

--- On-task window including the carpet run.
-- @return number the on-task time in seconds
function AttackRunway:onTaskTime()
	return Bombing.onTaskTime(self) + CARPET_TIME
end

return AttackRunway
