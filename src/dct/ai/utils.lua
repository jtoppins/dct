-- SPDX-License-Identifier: LGPL-3.0

--- utils - utility functions relevant to agents.
-- @module dct.ai.utils

local vector = require("dcsext.vector")
local dcsunit = require("dcsext.world").unit
local pathfind = require("dct.ai.pathfind")
local Fact    = require("dct.interfaces.Fact")
local NodeFact = require("dct.objects.NodeFact")
local CharacterFact = require("dct.objects.CharacterFact")

--- Intermediate step waypoints synthesized for a climb to the first
-- leg's commanded altitude, at equal fractions of the leg's
-- horizontal ground track.
local CLIMB_STEPS = 2

--- Altitude gain in meters above which the first leg is stepped: a
-- climb shorter than this stays one leg, no synthetic waypoints.
local CLIMB_STEP_MIN = 1000

--- Cruise fuel-flow derate per 1000 ft of altitude: about 0.5
-- percent per 1000 ft - at 40000 ft the derate is exactly 0.8, the
-- constant the old bingo model applied at every altitude.
local CRUISE_FLOW_DERATE = 0.005

--- Floor on the cruise derate factor so the flow cannot run away at
-- absurd altitudes.
local CRUISE_FLOW_FLOOR = 0.5

--- Cruise fuel-flow derate factor at an altitude: about 0.5 percent
-- per 1000 ft, floored - at 40000 ft exactly 0.8, the constant the
-- old bingo model applied at every altitude.
-- @param alt leg altitude in meters
-- @return number the derate factor
local function cruise_factor(alt)
	local altft = alt / 0.3048
	return math.max(CRUISE_FLOW_FLOOR,
			1 - CRUISE_FLOW_DERATE * (altft / 1000))
end

local utils = {}

--- Ground-speed floor in m/s for the time math (the profile's legs
-- and the strike's pricing): a strong headwind must not produce a
-- ~zero division.
utils.GS_FLOOR = 50

--- Maximum flow rate (kg/s) of an aircraft desc table: afterburner
-- when the type has it, military power otherwise - the phase the
-- model prices worst case (the profile's climbs and the strike's
-- on-task window both read it).
-- @tparam table acdesc the acting type desc table
-- @return number the maximum flow rate in kg/s
function utils.maxflow(acdesc)
	if acdesc.Kab ~= nil and acdesc.Kab > 0 then
		return acdesc.Kab
	end
	return acdesc.Kmax
end

--- Fixed-wing cruise altitude in meters (barometric), the fallback
-- when the Aircraft sensor has not seeded the cruisealt desc key.
utils.FW_CRUISE_ALT = 7620

--- Helicopter cruise height above ground in meters (2000 ft); the
-- renderer commands it as a RADIO altitude.
utils.HELI_CRUISE_AGL = 2000 * 0.3048

--- A unit is live when it exists and its life is 1 or greater; a life
-- below 1 means the unit is in the process of dying and is treated as
-- dead. Delegates to `dcsext.world.unit.isAlive` (byte-identical; the
-- group helper also checks existence) - `dcsext` is external, so no
-- require cycle.
-- @param unit DCS Unit object instance
-- @return boolean, true when the unit is live
function utils.is_unit_live(unit)
	return dcsunit.isAlive(unit)
end

--- Compare two facts' confidence levels and return the fact with the
-- highest confidence.
-- @param factA first fact to compare
-- @param factB second fact to compare
-- @return the fact with the higher confidence
function utils.max_obj_confidence(factA, factB)
	if factA == nil then
		return factB
	elseif factB == nil then
		return factA
	end

	if factA.object.confidence > factB.object.confidence then
		return factA
	end
	return factB
end

--- Find the best fact the agent has in memory.
-- @param agent agent reference
-- @param filter function pointer conforming to the signature required
--   by iterateFacts
-- @param compare optional compare function which follows the
--   signature `newbest compare(bestsofar, newobj)`. The first call
--   receives nil as best-so-far; the default is math.max, valid only
--   for numeric facts. Callers comparing objects must pass a
--   nil-safe compare (e.g. max_obj_confidence).
-- @return best fact or nil if no facts found
-- @return the key the best fact is stored under
function utils.find_best_fact(agent, filter, compare)
	compare = compare or math.max
	local best = nil
	local key = nil

	for fkey, fact in agent:iterateFacts(filter) do
		best = compare(best, fact)
		if best == fact then
			key = fkey
		end
	end
	return best, key
end

--- Test if the fact provided is a homebase Node fact.
-- @param fact the fact to test
-- @return true when the fact is a homebase node fact
function utils.is_homebase_fact(fact)
	return fact.type == Fact.TYPES.NODE and
	       fact.objtype.value == NodeFact.TYPES.HOMEBASE
end

--- Read the agent's fuel performance data: the minimum reserve
-- mass, cruise speed, and acting type desc table the fuel
-- calculations require. The reserve is the USAF standard 20-minute
-- reserve the Aircraft sensor seeds at construction.
-- @param agent agent we are interested in
-- @return minimum reserve fuel mass in kg, or nil when performance
--   desc data is missing or incomplete
-- @return cruise speed in m/s, or nil alongside the reserve
-- @return the acting type desc table, or nil alongside the reserve
function utils.fuel_perf(agent)
	local reservemass = agent:getDescKey("reservefuel")
	local cruisespeed = agent:getDescKey("cruisespeed")
	local acdesc      = agent:getDescKey("desc")

	if reservemass == nil or cruisespeed == nil or cruisespeed <= 0 or
	   acdesc == nil or acdesc.Kmax == nil or
	   acdesc.fuelMassMax == nil or acdesc.fuelMassMax <= 0 then
		return nil
	end
	return reservemass, cruisespeed, acdesc
end

--- Calculate the bingo fuel state of the agent as a percentage of
-- its maximum internal fuel: the minimum reserve plus the burn of
-- the route home, taken as the profile's fuel mass - the
-- phase-accurate model's flow-weighted sum - so a straight-line or
-- no-wind pricing cannot reenter. One formula, one place.
-- @param agent agent we are interested in
-- @param burnmass burn of the route home in kg, from the
--   flight-profile computation (`profile.fuel`)
-- @return percent of internal fuel required to be home, or nil when
--   performance desc data or the burn mass are missing
function utils.fuel_bingo(agent, burnmass)
	local reservemass, _, acdesc = utils.fuel_perf(agent)
	if reservemass == nil or burnmass == nil then
		return nil
	end
	return (reservemass + burnmass)/acdesc.fuelMassMax
end

--- Resolve a leg's cruise altitude: the leg's arriving point carries
-- the altitude hint when present, else the policy altitude applies -
-- the fixed-wing cruisealt desc key (BARO, seeded by the Aircraft
-- sensor from Hmax) or the helicopter AGL figure, whose MSL value
-- the atmosphere model approximates with sea-level terrain.
-- @param agent the Agent whose policy applies
-- @param point the leg's arriving tagged point
-- @return the leg altitude in meters
local function leg_alt(agent, point)
	if point ~= nil and point.alt ~= nil then
		return point.alt
	end
	if agent:hasAttribute("Helicopters") then
		return utils.HELI_CRUISE_AGL
	end
	return agent:getDescKey("cruisealt") or utils.FW_CRUISE_ALT
end

--- Insert the climb steps for a low-altitude start into the priced
-- polyline. When the start sits more than CLIMB_STEP_MIN below the
-- first leg's commanded altitude, CLIMB_STEPS step waypoints are
-- synthesized at equal fractions of the first leg's horizontal
-- ground track, altitudes interpolated linearly from the start
-- altitude to the commanded altitude. Steps carry their altitude as
-- an explicit hint so the leg walk prices them exactly, and kind
-- "corner" so the renderer turns them as ordinary waypoints - the
-- anti-afterburner property: the climb is commanded at the CAS
-- policy figure, never the wind-converted cruise speed.
-- @param agent the Agent whose policy altitude applies
-- @tparam table tagged the priced tagged points, start first
-- @treturn table the tagged points with the steps inserted
-- @return number [optional] the altitude gain the steps cover; nil
--   when no steps are needed
local function shape_climb(agent, tagged)
	if #tagged < 2 then
		return tagged, nil
	end

	local start = tagged[1].pos
	local target = leg_alt(agent, tagged[2])
	if target - start.y <= CLIMB_STEP_MIN then
		return tagged, nil
	end

	local nxt = tagged[2].pos
	local dx = nxt.x - start.x
	local dz = nxt.z - start.z
	local gain = target - start.y
	local out = { tagged[1], }

	for i = 1, CLIMB_STEPS do
		local f = i/(CLIMB_STEPS + 1)
		out[#out + 1] = {
			pos = vector.Vec3.new(start.x + dx*f,
					       start.y + gain*f,
					       start.z + dz*f),
			kind = "corner",
			alt  = start.y + gain*f,
		}
	end
	for i = 2, #tagged do
		out[#out + 1] = tagged[i]
	end
	return out, gain
end

--- Walk the priced polyline, one leg per segment: each leg resolves
-- its altitude (the arriving point's alt hint, else the policy
-- altitude) and its ground speed via `dcsext.world.unit.CAStoGS` at
-- the leg midpoint - cruise CAS in, altitude and winds resolved by
-- the helper - with a floor guard so a strong headwind cannot
-- produce a ~zero division in the time math. Fuel is flow-weighted
-- per phase: the leading climb legs (the synthesized steps plus the
-- tail that reaches the first remaining fix) price at the maximum
-- flow rate, every other leg at the altitude-derated cruise flow.
-- @param agent the Agent whose policy prices the legs
-- @tparam table tagged the priced tagged points, start first
-- @param cruisespeed cruise CAS in m/s
-- @param climb count of leading climb legs; nil when none
-- @treturn array of per-leg `{ a, b, alt, cas, gs, time, flow, fuel }`
--   tables
-- @return number the summed traversal time in seconds
-- @return number the summed fuel burn in kg
local function priced_legs(agent, tagged, cruisespeed, climb)
	local acdesc = agent:getDescKey("desc")
	local legs = {}
	local total = 0
	local fuel = 0

	for i = 1, #tagged - 1 do
		local a = tagged[i].pos
		local b = tagged[i + 1].pos
		local alt = leg_alt(agent, tagged[i + 1])
		-- CAStoGS returns a horizontal ground speed, so price
		-- the leg on its horizontal length; the 3D span would
		-- charge the end climbs/descents (against sea-level
		-- corner placeholders) at cruise speed
		local dist = vector.distance(vector.Vec2(a),
					     vector.Vec2(b))
		local gs = cruisespeed
		local time = 0
		if dist > 0 then
			gs = dcsunit.CAStoGS(cruisespeed,
				{ x = a.x, y = alt, z = a.z, },
				{ x = b.x, y = alt, z = b.z, })
			if gs == nil or gs < utils.GS_FLOOR then
				gs = utils.GS_FLOOR
			end
			time = dist/gs
		end

		local flow
		if climb ~= nil and i <= climb then
			flow = utils.maxflow(acdesc)
		else
			flow = acdesc.Kmax*cruise_factor(alt)
		end
		local legfuel = flow*time
		legs[#legs + 1] = { a = a, b = b, alt = alt,
				    cas = cruisespeed, gs = gs,
				    time = time, flow = flow,
				    fuel = legfuel, }
		total = total + time
		fuel = fuel + legfuel
	end
	return legs, total, fuel
end

--- Price the residual climb overhead: the stepped track is priced
-- at the leg-midpoint speeds, so a short ground track underprices
-- the vertical; the difference to the derived climbrate's time
-- budget prices at the maximum flow rate, and the positive residual
-- time extends the total (arrival-time honesty for the future ETA
-- gate).
-- @param agent the Agent whose climbrate policy applies
-- @tparam table legs the priced legs, climb legs first
-- @param climb count of leading climb legs
-- @param gain the altitude gain the climb covers, meters
-- @return number the residual fuel in kg
-- @return number the residual time in seconds
local function climb_residual(agent, legs, climb, gain)
	local climbrate = agent:getDescKey("climbrate")
	if climbrate == nil or climbrate <= 0 then
		return 0, 0
	end

	local steptime = 0
	for i = 1, climb do
		steptime = steptime + legs[i].time
	end
	local residual = math.max(0, gain/climbrate - steptime)
	if residual <= 0 then
		return 0, 0
	end
	return utils.maxflow(agent:getDescKey("desc"))*residual, residual
end

--- Compute the flight profile of a tagged-points path: the single
-- source of flown-profile truth, shared by the route renderer, the
-- fuel model, and the bingo seeding, so the planner certifies
-- reachability for exactly the profile the AI is commanded to fly.
-- The pricing start is projected onto the stored polyline first:
-- the nearest segment is found, the flown prefix ahead of it is
-- dropped, and the priced route is `[originpos -> remaining
-- points]` - as the agent flies, the priced burn shrinks to the
-- unflown remainder, and a stored origin tens of kilometers behind
-- the aircraft cannot dislodge a valid mid-route plan. A return leg
-- passes its own start (the destination, which does not move) and
-- projects to its own head, dropping nothing. A low-altitude start
-- gains synthesized climb steps at equal fractions of the first
-- leg's track (the DCS AI otherwise accelerates to a single high
-- waypoint's ground speed and burns afterburner the whole way up),
-- and fuel is flow-weighted per phase: climb legs at the maximum
-- flow rate, cruise legs altitude-derated.
-- @param agent the Agent whose performance data drives the profile
-- @param path a tagged-points path entry, `{ points = ... }` with
--   optional per-point `alt` hints
-- @param originpos the pricing start position, Vec3-like - the
--   agent's current position for a forward path, the destination
--   for a return leg
-- @return the profile: `legs`, an array of per-leg
--   `{ a, b, alt, cas, gs, time, flow, fuel }` tables, `total`, the
--   summed traversal time in seconds, `fuel`, the flow-weighted
--   burn in kg, and `points`, the priced polyline as tagged points
--   (the projection start leading, climb steps and the remaining
--   points' kinds preserved) for the renderer to walk; nil when
--   performance desc data is missing
function utils.flightprofile(agent, path, originpos)
	local _, cruisespeed = utils.fuel_perf(agent)
	if cruisespeed == nil then
		return nil
	end

	-- the stored polyline: the path's stored origin leads the
	-- fixes; a return leg stores none and its consumer-supplied
	-- start is its head
	local poly = { vector.Vec3(path.origin or originpos), }
	for _, p in ipairs(path.points) do
		poly[#poly + 1] = p.pos
	end

	-- project the pricing start onto the stored polyline; the
	-- nearest segment's end is the first remaining fix, the first
	-- minimum winning ties so a start at the stored head prices
	-- the full route
	local start = vector.Vec3(originpos)
	local first = 1
	local bestd = math.huge
	for i = 1, #poly - 1 do
		local d = pathfind.segdist(poly[i], poly[i + 1], start)
		if d < bestd then
			first, bestd = i, d
		end
	end

	-- the priced polyline: the start position, then the remaining
	-- tagged points
	local tagged = { { pos = start, kind = "origin", }, }
	for i = first, #path.points do
		tagged[#tagged + 1] = path.points[i]
	end

	local gain
	tagged, gain = shape_climb(agent, tagged)

	local climb
	if gain ~= nil then
		climb = CLIMB_STEPS + 1
	end
	local legs, total, fuel = priced_legs(agent, tagged, cruisespeed,
					      climb)

	-- residual climb overhead: the stepped track is priced at the
	-- leg-midpoint speeds, so a short ground track underprices the
	-- vertical; the difference to the derived climbrate's time
	-- budget prices at the maximum flow rate, and the positive
	-- residual time extends the total (arrival-time honesty for
	-- the future ETA gate)
	if gain ~= nil then
		local residfuel, residtime =
			climb_residual(agent, legs, climb, gain)
		fuel = fuel + residfuel
		total = total + residtime
	end

	return { legs = legs, total = total, fuel = fuel,
		 points = tagged, }
end

--- Mission fuel components over a destination fact's routes: the
-- outbound burn (the fact's `path`, projected from the agent's
-- current position) and the burn of the return leg (the fact's
-- `retpath`) when the fact owes one. Terminal actions combine the
-- components with their on-task `cost()` and the minimum reserve;
-- move actions price only the outbound plus the minimum reserve and
-- leave the mission split to the terminal that knows its own
-- semantics.
-- @param agent the Agent whose position projects the outbound
-- @param fact the destination fact carrying the routes
-- @return number the outbound burn in kg, or nil when the fact is
--   pathless or its profile cannot be priced
-- @return number [optional] the return-leg burn in kg; nil when the
--   fact owes no return leg or its profile cannot be priced
function utils.mission_fuel(agent, fact)
	if fact.path == nil then
		return nil, nil
	end
	local pos = agent:getPoint()
	if pos == nil then
		return nil, nil
	end

	local profile = utils.flightprofile(agent, fact.path, pos)
	if profile == nil then
		return nil, nil
	end

	local homeburn
	if fact.retpath ~= nil then
		local homeprof = utils.flightprofile(agent,
						     fact.retpath,
						     fact:getPosition())
		if homeprof ~= nil then
			homeburn = homeprof.fuel
		end
	end
	return profile.fuel, homeburn
end

--- Mission fuel gate: the fuel aboard must cover the outbound burn,
-- the terminal's on-task cost, the minimum reserve, and - when the
-- terminal prices one - the return leg. The caller composes the
-- components so the landing-site and refuel semantics stay explicit
-- at the call site; moves never call this, they price outbound plus
-- the minimum reserve only.
-- @param agent the Agent being planned
-- @param fact the destination fact carrying the routes
-- @param ontask the terminal's on-task fuel expenditure in kg
-- @param want_return price the return leg (false for landing sites
--   and refuel, whose plans end at the destination)
-- @return boolean true when the fuel aboard covers the mission
function utils.mission_reachable(agent, fact, ontask, want_return)
	local outbound, homeburn = utils.mission_fuel(agent, fact)
	if outbound == nil then
		return false
	end

	local reservemass, _, acdesc = utils.fuel_perf(agent)
	if reservemass == nil then
		return false
	end
	local fuelfact = agent:getFact(Fact.KEYS.FUEL)
	if fuelfact == nil then
		return false
	end

	local need = outbound + ontask + reservemass
	if want_return and homeburn ~= nil then
		need = need + homeburn
	end
	return fuelfact.value.value * acdesc.fuelMassMax >= need
end

--- Calculate the fuel mass the agent's groups need to receive to
-- bring every live unit up to the refuelpct fuel fraction; units
-- already at or above refuelpct contribute nothing and each unit
-- uses its own type's fuelMassMax. The fraction comes from the
-- agent's refuelpct desc key, seeded by the Aircraft sensor.
-- @param agent agent we are interested in
-- @return fuel mass in kg the agent's groups need to receive
function utils.refuel_deficit(agent)
	local refuelpct = agent:getDescKey("refuelpct")
	local deficit = 0

	for _, unit in agent:iterateUnits(utils.is_unit_live) do
		local short = math.max(0, refuelpct - unit:getFuel())
		local acdesc = Unit.getDescByName(unit:getTypeName())
		deficit = deficit + short * acdesc.fuelMassMax
	end
	return deficit
end

-- A homebase fact will have
--     object = airbase name
--     objtype = node type
--     path = [optional] path to node
--     position = last known location of the airbase
--- Build a homebase Node fact from a DCS airbase name.
-- @param airbase name of the DCS airbase
-- @param priority the fact's confidence
-- @return the built homebase NodeFact
function utils.build_homebase_fact(airbase, priority)
	local ab = Airbase.getByName(airbase)
	local fact = NodeFact(airbase, priority,
			      NodeFact.TYPES.HOMEBASE)
	fact:setPosition(vector.Vec3(ab:getPoint()))
	return fact
end

-- A tanker fact will have
--     object = tanker group/agent name
--     objtype = DCS unit type name
--     position = tanker position at discovery time
--     owner = coalition owning the tanker
--- Build a tanker Character fact from a DCS service-list unit.
-- @param unit DCS unit from coalition.getServiceProviders
-- @param owner coalition that owns the tanker
-- @param importance the fact's confidence
-- @return the built tanker CharacterFact
function utils.build_tanker_fact(unit, owner, importance)
	local fact = CharacterFact(unit:getGroup():getName(),
				   Fact.OBJKIND.GROUP,
				   importance, unit:getTypeName())
	fact:setPosition(vector.Vec3(unit:getPoint()))
	fact:setOwner(owner)
	return fact
end

return utils
