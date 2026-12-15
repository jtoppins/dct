-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")

local vector     = require("dcsext.vector")
local goap       = require("dcsext.containers.goap")
local pathfind   = require("dct.ai.pathfind")
local Fact       = require("dct.interfaces.Fact")
local WS         = require("dct.ai.WorldState")
local NodeFact   = require("dct.objects.NodeFact")
local CharacterFact = require("dct.objects.CharacterFact")
local ThreatFact = require("dct.objects.ThreatFact")
local ValueFact  = require("dct.objects.ValueFact")
local FlightPath = require("dct.ai.sensors.FlightPath")
local pathservice = require("dct.ai.pathservice")
local Agent      = require("dct.ai.Agent")

local TTL = 300 -- matches the sensor's TTL constant
local REVALIDATE = 60 -- matches the sensor's revalidation default
local MARGIN = 2778 -- matches the sensor's margin constant

-- mirrors the real Agent's fact-store threat test: the generation
-- counters only advance on THREAT-type facts for the threat counter
local function is_threat_fact(fact)
	return fact ~= nil and fact.type == Fact.TYPES.THREAT
end

-- fake agent: just the memory, its generation counters, desc-key,
-- position, and plan surface the FlightPath sensor reads. There is
-- deliberately no world state here - if the sensor wrote world
-- state it would error, pinning the facts-only contract by
-- construction. The counter surface (fields, accessors, bumping
-- write/delete paths) mirrors the real Agent's fact store.
local function mkagent(x, z)
	local agent = {
		_memory    = {},
		_factcntr  = 1,
		_factgen   = 0,
		_threatgen = 0,
		_point     = { x = x or 0, y = 0, z = z or 0, },
		_plan      = nil,
		desc       = {},
	}

	function agent:setFact(key, fact)
		local prev
		if key ~= nil then
			prev = self._memory[key]
		end
		if key == nil then
			key = self._factcntr
			self._factcntr = self._factcntr + 1
		end
		self._memory[key] = fact
		self._factgen = self._factgen + 1
		if is_threat_fact(fact) or is_threat_fact(prev) then
			self._threatgen = self._threatgen + 1
		end
		return key
	end

	function agent:deleteFacts(test)
		local deleted = {}
		for key, fact in pairs(self._memory) do
			if test(fact, key) then
				self._memory[key] = nil
				deleted[key] = fact
			end
		end
		if next(deleted) ~= nil then
			self._factgen = self._factgen + 1
			for _, fact in pairs(deleted) do
				if is_threat_fact(fact) then
					self._threatgen =
						self._threatgen + 1
				end
			end
		end
		return deleted
	end

	function agent:deleteAllFacts()
		local hadthreat = false
		for _, fact in pairs(self._memory) do
			if is_threat_fact(fact) then
				hadthreat = true
				break
			end
		end
		self._memory = {}
		self._factgen = self._factgen + 1
		if hadthreat then
			self._threatgen = self._threatgen + 1
		end
	end

	-- mirrors the real Agent's markPath: no-op on an absent key
	-- or an unchanged mark, a fact-store generation bump on a
	-- mark change only (a mark never changes the obstacle set)
	function agent:markPath(key, state)
		local fact = self._memory[key]

		if fact == nil then
			return
		end
		local prev = fact:getPathNeeded()
		fact:setPathNeeded(state)
		if fact:getPathNeeded() ~= prev then
			self._factgen = self._factgen + 1
		end
	end

	function agent:getFactGen()
		return self._factgen
	end

	function agent:getThreatGen()
		return self._threatgen
	end

	function agent:getFact(key)
		return self._memory[key]
	end

	function agent:getPlan()
		return self._plan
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

	function agent:getPoint()
		return self._point
	end

	return agent
end

-- stub plan: the goal's WS carries the given property, the channel
-- the sensor resolves the executed route from
local function mkplan(prop)
	return {
		getGoal = function()
			return {
				WS = function()
					return goap.WorldState({ prop })
				end,
			}
		end,
	}
end

local function mkhomebase(name, conf, x, z)
	local fact = NodeFact(name, conf, NodeFact.TYPES.HOMEBASE)
	fact:setPosition(vector.Vec3.new(x, 0, z))
	return fact
end

local function mkchar(name, x, z)
	local fact = CharacterFact(name, Fact.OBJKIND.AGENT, 1, "KC-135")
	fact:setPosition(vector.Vec3.new(x, 0, z))
	fact:setOwner(2)
	return fact
end

-- the memory name mkchar's facts compose (CharacterFact's default
-- kind is Agent); pinned literally so a getName composition change
-- fails here
local function charkey(name)
	return "Agent." .. name
end

local function mkthreat(name, x, z, r)
	return ThreatFact(name, "Group", 1, "SAM SR",
			  { x = x, y = 0, z = z, }, r, 1)
end

-- the memory name mkthreat's facts compose ("threat:" .. kind ..
-- "." .. name, the fixture's kind being "Group"); pinned literally
-- so a getName composition change fails here
local function threatkey(name)
	return "threat:Group." .. name
end

local function mknode(name, x, z)
	local fact = NodeFact(name, 1, NodeFact.TYPES.INVALID)
	fact:setPosition(vector.Vec3.new(x, 0, z))
	return fact
end

-- main scenario: agent at the origin, a homebase 20 km south, a
-- tanker 20 km east, a threat ring on the outbound line and a bigger
-- one on the return line. All distances leave the default buffer
-- (1.5 NM) room to detour; each detour around a single ring yields
-- three corner points plus the overfly destination.
local function mkfixture()
	local agent = mkagent()
	agent:setFact("home-1", mkhomebase("home-1", 1, 0, -20000))
	agent:setFact(charkey("tanker-1"),
		      mkchar("tanker-1", 20000, 0))
	agent:setFact(threatkey("sam-1"),
		      mkthreat("sam-1", 7000, 0, 3000))
	agent:setFact(threatkey("sam-2"),
		      mkthreat("sam-2", 10000, -10000, 4000))
	-- the fixture's two destinations are marked candidates: the
	-- standing state the marker invariants (mission assign,
	-- sensor marks, adoption) establish in production. Threats
	-- stay unmarked - obstacles, never candidates
	agent:markPath("home-1", Fact.PATH.CONTINUOUS)
	agent:markPath(charkey("tanker-1"), Fact.PATH.CONTINUOUS)
	return agent
end

-- Forced route failures: the geometry module's graph is connected
-- by construction, so a nil route can only be induced at the service
-- seam the sensor calls. The wrapper refuses a leg whose terminal
-- sits at the blocked position, counts those attempts, and defers
-- every other search to the real service; it is restored in
-- after_each so a failure mid-test cannot leak the patch into later
-- execution.
local saved_route
local blocked_pos
local route_attempts

local function same_pos(a, b)
	return a ~= nil and b ~= nil and a.x == b.x and a.z == b.z
end

local function blockroutes(pos)
	if saved_route == nil then
		saved_route = pathservice.route
		pathservice.route = function(origin, dest, obstacles,
					     opts)
			if same_pos(dest, blocked_pos) then
				route_attempts = route_attempts + 1
				return nil
			end
			return saved_route(origin, dest, obstacles,
					   opts)
		end
	end
	blocked_pos = pos
end

local function unblockroutes()
	blocked_pos = nil
end

--- Count the facts carrying the PATH.NOW mark: the single-NOW
--- invariant asserts exactly one after an adoption.
local function count_now(agent)
	local n = 0

	for _, fact in agent:iterateFacts() do
		if fact:getPathNeeded() == Fact.PATH.NOW then
			n = n + 1
		end
	end
	return n
end

--- Minimum clearance of a tagged-points polyline against a threat
--- ring expanded by the margin; negative means clipped. Points are
--- Vec3 and project to the 2D route plane (world x/z) first.
local function clearance(points, threat, margin)
	local worst = math.huge
	for i = 1, #points - 1 do
		local d = pathfind.segdist(vector.Vec2(points[i].pos),
					   vector.Vec2(points[i + 1].pos),
					   vector.Vec2(threat:getPosition())) -
			  margin
		if d < worst then
			worst = d
		end
	end
	return worst
end

--- The full stored polyline of a path entry - the origin leading
--- the tagged points - for clearance checks.
local function fullpoly(path)
	local pts = { { pos = path.origin, }, }
	for _, p in ipairs(path.points) do
		pts[#pts + 1] = p
	end
	return pts
end

--- Drive update() passes until the sensor goes quiet. Under the
-- arm-at-end contract setup() paths nothing: the
-- birth-to-plannable ramp serves one candidate per pass, so a
-- test observing pathed candidates drives the ramp first. Bounded
-- so a sensor that never goes quiet fails instead of hanging.
local function ramp(sensor)
	for _ = 1, 64 do
		if not sensor:update() then
			return
		end
	end
	error("FlightPath never went quiet")
end

describe("dct.ai.sensors.FlightPath", function()

	before_each(function()
		dcsem.setTime(0)
		saved_route = nil
		blocked_pos = nil
		route_attempts = 0
	end)

	after_each(function()
		if saved_route ~= nil then
			pathservice.route = saved_route
			saved_route = nil
		end
		blocked_pos = nil
	end)

	it("runs at order 40", function()
		local sensor = FlightPath(mkagent())
		assert.is_equal(40, sensor.order)
	end)

	it("is pure geometry - no atmosphere calls", function()
		stub(atmosphere, "getWind")
		stub(atmosphere, "getTemperatureAndPressure")

		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		assert.is_false(sensor:update())

		assert.spy(atmosphere.getWind).was_not.called()
		assert.spy(atmosphere.getTemperatureAndPressure).
			was_not.called()
	end)

	it("performs no searches at setup", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())

		-- the arm-at-end contract: setup holds construction-
		-- gated work only - no candidate has a path, no
		-- lattice was built, no signature string was built
		assert.is_nil(agent:getFact(charkey("tanker-1")).path)
		assert.is_nil(agent:getFact(charkey("tanker-1")).retpath)
		assert.is_nil(agent:getFact("home-1").path)
		assert.is_nil(sensor._lattice)
		assert.is_nil(sensor._sig)
	end)

	it("ramps birth-to-plannable over N passes for N candidates",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())

		-- two candidates (the tanker sorts first in key
		-- order): pass 1 serves it - both its searches in
		-- the one heavy pass - pass 2 the homebase, and the
		-- third pass is light
		assert.is_true(sensor:update())
		local tanker = agent:getFact(charkey("tanker-1"))
		assert.is_not_nil(tanker.path)
		assert.is_not_nil(tanker.retpath)
		assert.is_nil(agent:getFact("home-1").path)

		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("home-1").path)

		assert.is_false(sensor:update())
	end)

	it("paths every candidate with detour-clear routes", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		local tanker = agent:getFact(charkey("tanker-1"))
		assert.is_not_nil(tanker.path)
		-- detour around the outbound threat: three corners and
		-- the overfly destination
		assert.is_equal(4, #tanker.path.points)
		assert.is_equal("corner", tanker.path.points[1].kind)
		assert.is_equal("corner", tanker.path.points[2].kind)
		assert.is_equal("corner", tanker.path.points[3].kind)
		assert.is_equal("overfly", tanker.path.points[4].kind)
		assert.is_equal(20000, tanker.path.points[4].pos.x)
		assert.is_not_nil(tanker.path.origin)
		assert.is_equal(0, tanker.path.origin.x)
		assert.is_not_nil(tanker.path.sig)
		assert.is_equal(0, tanker.path.time)

		-- the homebase is a candidate too; its direct route is a
		-- bare overfly point and it owes no return leg
		local home = agent:getFact("home-1")
		assert.is_not_nil(home.path)
		assert.is_equal(1, #home.path.points)
		assert.is_equal("overfly", home.path.points[1].kind)
		assert.is_nil(home.retpath)

		-- obstacle clearance of the outbound detour against the
		-- expanded ring (tangency allowed)
		local t1 = agent:getFact(threatkey("sam-1"))
		assert.is_true(clearance(fullpoly(tanker.path), t1,
					 MARGIN) > -1e-3)
		-- it never enters a ring, so the entry records no
		-- exposure
		assert.is_true(tanker.path.risk < 1)
	end)

	it("scans Node and Character candidates, excludes the rest",
	function()
		local agent = mkfixture()
		agent:setFact(Fact.KEYS.FUEL, ValueFact(50, 1))
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		assert.is_nil(agent:getFact(Fact.KEYS.FUEL).path)
		assert.is_nil(agent:getFact(
			threatkey("sam-1")).path)
		assert.is_not_nil(agent:getFact(charkey("tanker-1")).path)
		assert.is_not_nil(agent:getFact("home-1").path)
	end)

	it("keeps threats in their own key namespace", function()
		local agent = mkagent()
		agent:setFact(charkey("tanker-1"),
			      mkchar("tanker-1", 20000, 0))
		agent:setFact(threatkey("sam-1"),
			      mkthreat("sam-1", 10000, 0, 3000))
		agent:markPath(charkey("tanker-1"), Fact.PATH.CONTINUOUS)

		-- the threat fact is an obstacle, not a candidate: the
		-- path runs to the tanker and avoids the ring
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		assert.is_nil(agent:getFact(
			threatkey("sam-1")).path)
		assert.is_not_nil(agent:getFact(charkey("tanker-1")).path)
	end)

	it("fingerprints threats by position and radius", function()
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		agent:setFact(threatkey("dup"),
			      mkthreat("dup", 10000, 0, 3000))
		agent:setFact("threat:Unit.dup",
			      ThreatFact("dup", "Unit", 1, "SAM SR",
					  { x = 12000, y = 0, z = 4000, },
					  2000, 1))

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local sig = agent:getFact("dest-1").path.sig

		-- the geometric fingerprint: the position's standard
		-- representation beside the radius leads each entry;
		-- memory keys are deliberately not part of it, so a
		-- same-named Group and Unit threat coexist as two
		-- geometry entries
		assert.is_not_nil(string.find(sig,
			"(10000, 0, 0)|3000", 1, true))
		assert.is_not_nil(string.find(sig,
			"(12000, 0, 4000)|2000", 1, true))
	end)

	it("serves pathless candidates one per tick", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		agent:setFact(charkey("tanker-2"),
			      mkchar("tanker-2", 25000, 5000))
		agent:setFact(charkey("tanker-3"),
			      mkchar("tanker-3", 22000, -8000))
		agent:markPath(charkey("tanker-2"),
			       Fact.PATH.CONTINUOUS)
		agent:markPath(charkey("tanker-3"),
			       Fact.PATH.CONTINUOUS)

		-- one recompute per tick: tanker-2 first in key order
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact(charkey("tanker-2")).path)
		assert.is_nil(agent:getFact(charkey("tanker-3")).path)

		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact(charkey("tanker-3")).path)

		-- nothing stale: back-pressure off
		assert.is_false(sensor:update())
	end)

	it("never agent-position-checks without an executed route",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- the agent displaces far past any historical drift
		-- epsilon with no plan under execution: nothing is
		-- stale, no corridor exists, the entries keep their
		-- origins - route progress is not displacement, and
		-- inactive candidates absorb staleness at pricing time
		agent._point = { x = 0, y = 0, z = 40000, }
		assert.is_false(sensor:update())
		assert.is_equal(0,
			agent:getFact(charkey("tanker-1")).path.origin.z)
		assert.is_equal(0,
			agent:getFact("home-1").path.origin.z)
	end)

	it("holds within the executed route's corridor", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))

		-- three kilometers off the outbound leg is maneuvering
		-- room, not an exit: cheap checks only, zero A* runs
		agent._point = { x = 0, y = 0, z = 3000, }
		assert.is_false(sensor:update())
		assert.is_equal(0,
			agent:getFact(charkey("tanker-1")).path.origin.z)
		assert.is_false(sensor:update())
	end)

	it("splices a rejoin on a corridor exit; inactive candidates untouched",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		dcsem.setTime(50)

		-- well beyond the corridor of the executed route
		agent._point = { x = 0, y = 0, z = 20000, }
		assert.is_true(sensor:update())
		local path = agent:getFact(charkey("tanker-1")).path
		assert.is_equal(20000, path.origin.z)
		assert.is_equal(50, path.time)

		-- the downstream is untouched: the overfly destination
		-- still terminates the route
		assert.is_equal("overfly", path.points[#path.points].kind)
		assert.is_equal(20000, path.points[#path.points].pos.x)
		assert.is_equal(0, path.points[#path.points].pos.z)

		-- the inactive homebase never fired an agent-position
		-- trigger
		assert.is_equal(0,
			agent:getFact("home-1").path.origin.z)

		-- the splice re-keyed the route to the agent: back
		-- within corridor, nothing more to do
		assert.is_false(sensor:update())
	end)

	it("rejoins from outside the corridor onto the ring-tangent fix",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local tanker = agent:getFact(charkey("tanker-1"))
		local t1 = agent:getFact(threatkey("sam-1"))
		local center = vector.Vec2(t1:getPosition())
		local ring = t1.radius + MARGIN

		-- the route's last fix tangent to the threat ring is
		-- the rejoin fix this scenario aims the agent at
		local fix
		for _, p in ipairs(tanker.path.points) do
			if math.abs(vector.distance(vector.Vec2(p.pos),
				center) - ring) < 1 then
				fix = p
			end
		end
		assert.is_not_nil(fix)

		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		dcsem.setTime(50)
		-- leave the corridor radially outward from the fix: the
		-- nearest segment ends at the fix itself
		local out = (vector.Vec2(fix.pos) - center) / ring
		local pos = vector.Vec2(fix.pos) + out * 9000
		agent._point = { x = pos.x, y = 0, z = pos.y, }

		assert.is_true(sensor:update())
		local path = tanker.path
		-- the connector is the direct radial vector, so the
		-- splice is the tangent fix plus the untouched
		-- downstream
		assert.is_equal(pos.x, path.origin.x)
		assert.is_equal(pos.y, path.origin.z)
		assert.is_equal(50, path.time)
		assert.is_equal(2, #path.points)
		assert.is_equal(fix.pos.x, path.points[1].pos.x)
		assert.is_equal(fix.pos.z, path.points[1].pos.z)
		assert.is_equal("overfly", path.points[2].kind)
		assert.is_equal(20000, path.points[2].pos.x)

		-- the radial approach and the preserved downstream are
		-- tangent to the ring: tangency is not a clip, a
		-- supported landing for the rejoin fix
		assert.is_true(clearance(fullpoly(path), t1,
					MARGIN) > -1e-3)
		assert.is_false(sensor:update())
	end)

	it("prices a rejoin out of a ring the agent moved into",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		dcsem.setTime(50)

		-- the agent sits at the return leg threat's buffered
		-- ring center (radius 4000 + the 2778 buffer) and well
		-- beyond every segment of the executed route, so the
		-- rejoin connector runs from inside the ring: any
		-- minimum-cost exit pays exactly the radius in chord,
		-- and the untouched downstream is ring-clear
		agent._point = { x = 10000, y = 0, z = -10000, }
		assert.is_true(sensor:update())
		local path = agent:getFact(charkey("tanker-1")).path
		assert.is_equal(10000, path.origin.x)
		assert.is_equal(-10000, path.origin.z)
		assert.is_equal("overfly",
			path.points[#path.points].kind)
		assert.is_equal(20000,
			path.points[#path.points].pos.x)
		-- the risk is recomputed over the stored polyline:
		-- the connector's exit pays sam-2's buffered radius,
		-- flown once, and nothing else bills
		assert.is_true(math.abs(path.risk - 6778) < 1e-6)
	end)

	it("invalidates on a threat signature change", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		local oldsig =
			agent:getFact(charkey("tanker-1")).path.sig
		local t1 = agent:getFact(threatkey("sam-1"))
		t1.radius = 3500
		-- the mutation goes through the fact store: the
		-- synchronous generation bump is what invalidates
		-- the sensor's cached signature
		agent:setFact(threatkey("sam-1"), t1)

		-- the tanker sorts first in key order: its entries
		-- re-key to the new signature, one candidate per tick
		assert.is_true(sensor:update())
		assert.is_not_equal(oldsig,
			agent:getFact(charkey("tanker-1")).path.sig)

		assert.is_true(sensor:update())
		assert.is_equal(agent:getFact(charkey("tanker-1")).path.sig,
			agent:getFact("home-1").path.sig)
		assert.is_false(sensor:update())
	end)

	it("invalidates on a best-homebase identity change", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- a new, farther homebase composed (pathless, fast lane
		-- first), then the old one is lost: the best homebase
		-- identity flips
		agent:setFact("home-2", mkhomebase("home-2", 1,
						   40000, -20000))
		agent:markPath("home-2", Fact.PATH.CONTINUOUS)
		assert.is_true(sensor:update())
		agent._memory["home-1"] = nil

		dcsem.setTime(30)
		assert.is_true(sensor:update())
		local tanker = agent:getFact(charkey("tanker-1"))
		assert.is_equal("home-2", tanker.retpath.home)
		assert.is_equal(30, tanker.retpath.time)
		-- the forward path was not stale and is untouched
		assert.is_equal(0, tanker.path.time)
		assert.is_false(sensor:update())
	end)

	it("invalidates on TTL expiry, one candidate per tick", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		dcsem.setTime(TTL + 1)
		assert.is_true(sensor:update())
		-- the tanker sorts first in key order: its forward path
		-- and return leg recompute together; the homebase is
		-- still stale but waits its turn
		assert.is_equal(TTL + 1,
			agent:getFact(charkey("tanker-1")).path.time)
		assert.is_equal(TTL + 1,
			agent:getFact(charkey("tanker-1")).retpath.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)

		assert.is_true(sensor:update())
		assert.is_equal(TTL + 1,
			agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())
	end)

	it("prices out of a ring the agent maneuvers into", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- the agent ends up inside the outbound threat's
		-- expanded ring (the planning envelope: 3000 m of
		-- threat plus the 2778 m margin)
		agent._point = { x = 7000, y = 0, z = 3000, }
		dcsem.setTime(TTL + 1)

		-- the TTL recompute paths out of the ring instead of
		-- going routeless: nothing blocks, and the exit leaves
		-- on a tangent anchor of the ring the agent sits in,
		-- paying for the meters flown inside it
		assert.is_true(sensor:update())
		local path = agent:getFact(charkey("tanker-1")).path
		assert.is_not_nil(path)
		assert.is_equal(7000, path.origin.x)
		assert.is_equal(3000, path.origin.z)
		assert.is_equal(2, #path.points)
		assert.is_equal("corner", path.points[1].kind)
		assert.is_equal("overfly", path.points[2].kind)
		assert.is_equal(20000, path.points[2].pos.x)
		-- most of the exit is inside the ring it starts in
		assert.is_true(path.risk > 3000)

		-- the priced crossing still clears every other ring
		local t2 = agent:getFact(threatkey("sam-2"))
		assert.is_true(clearance(fullpoly(path), t2,
					MARGIN) > -1e-3)

		-- the homebase is stale too but waits its turn
		assert.is_equal(0, agent:getFact("home-1").path.time)
	end)

	it("prices an exit from rings the agent is inside of",
	function()
		-- two overlapping rings both contain the agent: the
		-- exit is priced through them and leaves on a tangent
		-- anchor - no routeless outcome, no free egress
		local agent = mkagent(2500, 0)
		agent:setFact("dest-1", mknode("dest-1", 30000, 0))
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		agent:setFact(threatkey("pa"), mkthreat("pa", 0, 0, 3000))
		agent:setFact(threatkey("pb"),
			      mkthreat("pb", 6000, 0, 3000))

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local path = agent:getFact("dest-1").path
		assert.is_not_nil(path)
		assert.is_equal(2500, path.origin.x)
		assert.is_equal(4, #path.points)
		assert.is_true(path.risk > 3000)
	end)

	it("always routes out of a pocket of rings", function()
		-- three overlapping rings box the agent in without any
		-- of them containing it: nothing blocks, so the
		-- destination still routes - the pocket costs exposure
		-- rather than feasibility
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 30000, 0))
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		agent:setFact(threatkey("pa"),
			      mkthreat("pa", 7000, 0, 3422))
		agent:setFact(threatkey("pb"),
			      mkthreat("pb", -3500, 6062, 3422))
		agent:setFact(threatkey("pc"),
			      mkthreat("pc", -3500, -6062, 3422))

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local path = agent:getFact("dest-1").path
		assert.is_not_nil(path)
		assert.is_true(path.risk > 0)

		-- moving the agent changes nothing: position is not a
		-- staleness input, so the stored pocket route stands
		agent._point = { x = 15000, y = 0, z = 0, }
		assert.is_false(sensor:update())
		assert.is_equal(path, agent:getFact("dest-1").path)
	end)

	it("routes to a destination inside a threat ring", function()
		-- destination-pruning is gone: a strike target inside
		-- an IADS ring is reachable by construction, routed
		-- around the ring with the final approach priced
		-- inside it - and the retired pathrdest override
		-- changes nothing, because the rule it tuned is gone
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		agent:setFact(threatkey("sam-9"),
			      mkthreat("sam-9", 13000, 0, 6000))

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local dest = agent:getFact("dest-1")
		assert.is_not_nil(dest.path)
		assert.is_equal(2, #dest.path.points)
		assert.is_true(dest.path.risk > 0)

		agent.desc.pathrdest = 100
		dcsem.setTime(TTL + 1)
		assert.is_true(sensor:update())
		assert.is_not_nil(dest.path)
		assert.is_equal(2, #dest.path.points)
		assert.is_true(dest.path.risk > 0)
	end)

	it("keeps a return leg priced through its own obstacles",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		local tanker = agent:getFact(charkey("tanker-1"))
		assert.is_not_nil(tanker.retpath)
		-- the leg home detours the return-line threat: three
		-- corners and the overfly homebase, kept as a polyline
		assert.is_equal(4, #tanker.retpath.points)
		assert.is_equal("corner", tanker.retpath.points[1].kind)
		assert.is_equal("overfly",
			tanker.retpath.points[4].kind)
		assert.is_equal(0, tanker.retpath.points[4].pos.x)
		assert.is_equal(-20000, tanker.retpath.points[4].pos.z)
		assert.is_equal("home-1", tanker.retpath.home)
		assert.is_nil(tanker.retpath.origin)

		local t2 = agent:getFact(threatkey("sam-2"))
		assert.is_true(clearance(fullpoly({
			points = tanker.retpath.points,
			origin = tanker:getPosition(),
		}), t2, MARGIN) > -1e-3)
	end)

	it("prices a ring near the forward destination", function()
		-- the old R_dest rule dropped this ring from the
		-- forward path only; with pruning gone it is part of
		-- the obstacle set for both routes, so the leg out
		-- rounds it instead of flying through it
		local agent = mkfixture()
		agent:setFact(threatkey("sam-3"),
			      mkthreat("sam-3", 14000, 0, 2000))
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		local tanker = agent:getFact(charkey("tanker-1"))
		local t3 = agent:getFact(threatkey("sam-3"))
		assert.is_not_nil(tanker.path)
		assert.is_true(clearance(fullpoly(tanker.path), t3,
					MARGIN) > -1e-3)
		assert.is_true(tanker.path.risk < 1)

		assert.is_not_nil(tanker.retpath)
		assert.is_true(clearance(fullpoly({
			points = tanker.retpath.points,
			origin = tanker:getPosition(),
		}), t3, MARGIN) > -1e-3)
	end)

	it("reuses the threat lattice until the signature changes",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local lat = sensor._lattice
		assert.is_not_nil(lat)

		-- an unchanged (sig, margin) TTL refresh reuses the
		-- same lattice object: both routes walk, nothing
		-- rebuilds
		dcsem.setTime(TTL + 1)
		assert.is_true(sensor:update())
		assert.is_equal(lat, sensor._lattice)
		assert.is_true(sensor:update())
		assert.is_equal(lat, sensor._lattice)
		assert.is_false(sensor:update())

		-- a threat write flips the signature: the next
		-- recompute rebuilds immediately and reprices the
		-- route against the new threat set
		local oldsig =
			agent:getFact(charkey("tanker-1")).path.sig
		local t1 = agent:getFact(threatkey("sam-1"))
		t1.radius = 3500
		agent:setFact(threatkey("sam-1"), t1)
		assert.is_true(sensor:update())
		assert.is_not_equal(lat, sensor._lattice)
		assert.is_not_equal(oldsig,
			agent:getFact(charkey("tanker-1")).path.sig)
	end)

	it("routes identically with a reused lattice as statelessly",
	function()
		-- the cache must not change a route: same vertices,
		-- same risk, whether the lattice is fresh or shared
		local obs = {
			{ position = { x = 7000, y = 0, z = 0, },
			  radius = 3000, },
			{ position = { x = 10000, y = 0, z = -10000, },
			  radius = 4000, },
		}
		local start = { x = 0, y = 0, z = 0, }
		local goal = { x = 20000, y = 0, z = 0, }

		local function same(a, b, ka, kb)
			assert.is_equal(ka, kb)
			assert.is_equal(#a, #b)
			for i = 1, #a do
				assert.is_equal(a[i].kind, b[i].kind)
				assert.is_equal(a[i].pos.x, b[i].pos.x)
				assert.is_equal(a[i].pos.y, b[i].pos.y)
			end
		end

		local v1, r1 = pathfind.route(start, goal, obs,
					      { margin = MARGIN, })
		local lat = pathfind.lattice(obs, MARGIN)
		local v2, r2 = pathfind.route(start, goal, obs,
					      { margin = MARGIN,
						lattice = lat, })
		same(v1, v2, r1, r2)

		-- a second search on the warm lattice still matches
		-- a fresh stateless run
		local v3, r3 = pathfind.route(start, goal, obs,
					      { margin = MARGIN,
						lattice = lat, })
		same(v1, v3, r1, r3)
	end)

	it("keeps the envelope-contains-terminal fallback per-search",
	function()
		-- two overlapping rings cluster into one envelope;
		-- a start inside the envelope must fall back to the
		-- member anchors for its own search only - a cached
		-- lattice must not freeze that decision onto the
		-- next terminal pair
		local obs = {
			{ position = { x = 0, y = 0, z = 0, },
			  radius = 3000, },
			{ position = { x = 5000, y = 0, z = 0, },
			  radius = 3000, },
		}
		-- the pair's envelope: center (2500, 0), radius
		-- half the center distance plus one member radius
		local envc, envr = 2500, 5500
		local goal = { x = 2500, y = 0, z = -20000, }
		local start_in = { x = 2500, y = 0, z = 4800, }
		local start_out = { x = -5000, y = 0, z = 8000, }

		local function vertex_on(verts, cx, cz, r)
			for _, v in ipairs(verts) do
				local dx = v.pos.x - cx
				local dy = v.pos.y - cz
				if math.abs(math.sqrt(dx*dx + dy*dy)
					    - r) < 1e-6 then
					return true
				end
			end
			return false
		end

		local lat = pathfind.lattice(obs, 0)
		-- laziness: no pair is built before a search
		-- touches one
		assert.is_nil(next(lat._pairs))

		-- the start inside the envelope: members as
		-- anchors, so the route rounds a member ring and
		-- never the envelope
		local r_in = pathfind.route(start_in, goal, obs,
					    { margin = 0,
					      lattice = lat, })
		assert.is_true(vertex_on(r_in, 0, 0, 3000) or
			vertex_on(r_in, 5000, 0, 3000))
		assert.is_false(vertex_on(r_in, envc, 0, envr))

		-- the member pair records the fallback built are
		-- on the lattice, keyed under the members' indices
		local pair = lat._pairs[1][2]
		assert.is_not_nil(pair)

		-- the same lattice with a start outside: the
		-- envelope stays the anchor - the fallback did not
		-- freeze onto this search
		local r_out = pathfind.route(start_out, goal, obs,
					     { margin = 0,
					       lattice = lat, })
		assert.is_true(vertex_on(r_out, envc, 0, envr))
		assert.is_false(vertex_on(r_out, 0, 0, 3000) or
			vertex_on(r_out, 5000, 0, 3000))

		-- the fallback rerun on the warm lattice
		-- reproduces its route exactly and reuses the
		-- pair records instead of rebuilding them
		local r_in2 = pathfind.route(start_in, goal, obs,
					     { margin = 0,
					       lattice = lat, })
		assert.is_equal(#r_in, #r_in2)
		for i = 1, #r_in do
			assert.is_equal(r_in[i].pos.x, r_in2[i].pos.x)
			assert.is_equal(r_in[i].pos.y, r_in2[i].pos.y)
		end
		assert.is_equal(pair, lat._pairs[1][2])
	end)

	it("bumps the fact-store generation counters on writes and deletes",
	function()
		local agent = Agent("test", 2)

		assert.is_equal(0, agent:getFactGen())
		assert.is_equal(0, agent:getThreatGen())

		-- any fact write advances the fact-store counter
		agent:setFact("home-1",
			      mkhomebase("home-1", 1, 0, -20000))
		assert.is_equal(1, agent:getFactGen())
		assert.is_equal(0, agent:getThreatGen())

		-- a THREAT write advances both
		agent:setFact(threatkey("sam-1"),
			      mkthreat("sam-1", 7000, 0, 3000))
		assert.is_equal(2, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- a non-threat deletion leaves the threat counter
		-- alone
		agent:deleteFacts(function(_, key)
			return key == "home-1"
		end)
		assert.is_equal(3, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- a THREAT deletion bumps too: a deleted obstacle
		-- changes the signature as surely as a written one
		agent:deleteFacts(function(_, key)
			return key == threatkey("sam-1")
		end)
		assert.is_equal(4, agent:getFactGen())
		assert.is_equal(2, agent:getThreatGen())

		-- clearing a threat through the write path counts
		-- as a deletion as well
		agent:setFact(threatkey("sam-2"),
			      mkthreat("sam-2", 10000, -10000, 4000))
		assert.is_equal(5, agent:getFactGen())
		assert.is_equal(3, agent:getThreatGen())
		agent:setFact(threatkey("sam-2"), nil)
		assert.is_equal(6, agent:getFactGen())
		assert.is_equal(4, agent:getThreatGen())

		-- a wipe with a threat present bumps both; wiping a
		-- threat-free store leaves the threat counter alone
		agent:setFact(threatkey("sam-3"),
			      mkthreat("sam-3", 14000, 0, 2000))
		agent:deleteAllFacts()
		assert.is_equal(8, agent:getFactGen())
		assert.is_equal(6, agent:getThreatGen())
		agent:deleteAllFacts()
		assert.is_equal(9, agent:getFactGen())
		assert.is_equal(6, agent:getThreatGen())
	end)

	it("bumps only the fact-store generation on a mark change",
	function()
		local agent = Agent("test", 2)

		-- an absent key is a no-op: nothing to mark, no
		-- generation bump either
		agent:markPath("missing", Fact.PATH.ONCE)
		assert.is_equal(0, agent:getFactGen())
		assert.is_equal(0, agent:getThreatGen())

		agent:setFact("home-1",
			      mkhomebase("home-1", 1, 0, -20000))
		agent:setFact(threatkey("sam-1"),
			      mkthreat("sam-1", 7000, 0, 3000))
		assert.is_equal(2, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- a changed mark bumps the fact-store counter only:
		-- a mark never changes the obstacle set
		agent:markPath("home-1", Fact.PATH.ONCE)
		assert.is_equal(3, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- the candidate-list cache keys on that generation:
		-- re-marking the unchanged state must hand back the
		-- cached list - no rebuild, no cache churn
		local sensor = FlightPath(agent)
		local cands = sensor:_getcands()
		agent:markPath("home-1", Fact.PATH.ONCE)
		assert.is_equal(3, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())
		assert.is_true(cands == sensor:_getcands())

		-- marking an unmarked fact OFF reads as unchanged
		-- (unset normalizes to OFF): also a no-op
		agent:markPath(threatkey("sam-1"), Fact.PATH.OFF)
		assert.is_equal(3, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- a mark change on a THREAT fact still leaves the
		-- threat counter alone: the obstacle set is intact,
		-- so the candidate list rebuilds on the fact
		-- generation without repricing the lattice
		agent:markPath(threatkey("sam-1"),
			       Fact.PATH.CONTINUOUS)
		assert.is_equal(4, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())
		assert.is_true(cands ~= sensor:_getcands())
	end)

	it("invalidates caches through touchFact", function()
		local agent = Agent("test", 2)
		agent:setFact("home-1",
			      mkhomebase("home-1", 1, 0, -20000))
		agent:setFact(threatkey("sam-1"),
			      mkthreat("sam-1", 7000, 0, 3000))
		assert.is_equal(2, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- an absent key is a no-op, like a deleteFacts
		-- match that deletes nothing
		agent:touchFact("missing")
		assert.is_equal(2, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- an in-place update of a non-threat bumps the
		-- fact-store counter only
		agent:touchFact("home-1")
		assert.is_equal(3, agent:getFactGen())
		assert.is_equal(1, agent:getThreatGen())

		-- a THREAT fact's in-place update bumps both: the
		-- obstacle set changed shape
		agent:touchFact(threatkey("sam-1"))
		assert.is_equal(4, agent:getFactGen())
		assert.is_equal(2, agent:getThreatGen())
	end)

	it("rebuilds the threat signature only on a threat write",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local sig = sensor._sig
		local siggen = sensor._sig_gen
		local lat = sensor._lattice
		assert.is_not_nil(sig)
		assert.is_equal(agent:getThreatGen(), sensor._sig_gen)

		-- no writes: the cached signature and the lattice
		-- stand unchanged across updates
		assert.is_false(sensor:update())
		assert.is_equal(siggen, sensor._sig_gen)
		assert.is_equal(sig, sensor._sig)
		assert.is_equal(lat, sensor._lattice)
		assert.is_false(sensor:update())
		assert.is_equal(siggen, sensor._sig_gen)
		assert.is_equal(lat, sensor._lattice)

		-- a non-threat write bumps the fact-store counter
		-- only: the signature is not rebuilt
		agent:setFact(Fact.KEYS.FUEL, ValueFact(50, 1))
		assert.is_equal(siggen, agent:getThreatGen())
		assert.is_false(sensor:update())
		assert.is_equal(siggen, sensor._sig_gen)
		assert.is_equal(sig, sensor._sig)
		assert.is_equal(lat, sensor._lattice)

		-- a THREAT write bumps the threat generation: the
		-- next update rebuilds the signature, reprices the
		-- stale routes against it, and rebuilds the lattice
		-- on the new key
		local t1 = agent:getFact(threatkey("sam-1"))
		t1.radius = 3500
		agent:setFact(threatkey("sam-1"), t1)
		assert.is_equal(siggen + 1, agent:getThreatGen())
		assert.is_true(sensor:update())
		assert.is_equal(agent:getThreatGen(), sensor._sig_gen)
		assert.is_not_equal(sig, sensor._sig)
		assert.is_not_equal(lat, sensor._lattice)
		assert.is_not_equal(sig,
			agent:getFact(charkey("tanker-1")).path.sig)
	end)

	it("bumps the threat generation on a threat delete", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local sig = sensor._sig
		local siggen = sensor._sig_gen
		local lat = sensor._lattice

		agent:deleteFacts(function(_, key)
			return key == threatkey("sam-1")
		end)
		assert.is_equal(siggen + 1, agent:getThreatGen())

		-- the deleted obstacle changes the signature: the
		-- next update rebuilds it and reprices the stale
		-- routes against the smaller obstacle set
		assert.is_true(sensor:update())
		assert.is_equal(agent:getThreatGen(), sensor._sig_gen)
		assert.is_not_equal(sig, sensor._sig)
		assert.is_not_equal(lat, sensor._lattice)
	end)

	it("reuses the candidate list until any fact write", function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local cands = sensor._cands
		local gen = agent:getFactGen()
		assert.is_not_nil(cands)

		-- nothing written: the sorted list is reused as-is
		assert.is_false(sensor:update())
		assert.is_equal(cands, sensor._cands)
		assert.is_false(sensor:update())
		assert.is_equal(cands, sensor._cands)
		assert.is_equal(gen, agent:getFactGen())

		-- any fact write re-derives it: a fresh list with
		-- the same candidates in the same key order
		agent:setFact(Fact.KEYS.FUEL, ValueFact(50, 1))
		assert.is_equal(gen + 1, agent:getFactGen())
		assert.is_false(sensor:update())
		assert.is_not_equal(cands, sensor._cands)
		assert.is_equal(#cands, #sensor._cands)
		for i = 1, #cands do
			assert.is_equal(cands[i].key,
				sensor._cands[i].key)
		end

		-- a deletion re-derives it too: the dropped
		-- candidate leaves the list
		cands = sensor._cands
		agent:deleteFacts(function(_, key)
			return key == charkey("tanker-1")
		end)
		assert.is_false(sensor:update())
		assert.is_not_equal(cands, sensor._cands)
		assert.is_equal(#cands - 1, #sensor._cands)
	end)

	it("reuses the homebase selection until any fact write",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local home, homekey = sensor:_getbesthome()
		local hgen = sensor._home_gen
		assert.is_equal("home-1", homekey)
		assert.is_equal(agent:getFactGen(), hgen)

		-- nothing written: the same pair is returned and the
		-- selection generation does not move
		local home2, homekey2 = sensor:_getbesthome()
		assert.is_equal(home, home2)
		assert.is_equal(homekey, homekey2)
		assert.is_false(sensor:update())
		assert.is_equal(hgen, sensor._home_gen)

		-- any fact write re-derives the selection on the new
		-- generation; no homebase fact changed, so the pair
		-- comes back identical
		agent:setFact(Fact.KEYS.FUEL, ValueFact(50, 1))
		assert.is_false(sensor:update())
		assert.is_equal(hgen + 1, sensor._home_gen)
		local home3, homekey3 = sensor:_getbesthome()
		assert.is_equal(home, home3)
		assert.is_equal(homekey, homekey3)

		-- a homebase lost outside the write path still
		-- invalidates the cached pair: selection must stay
		-- identical to a fresh one
		agent._memory["home-1"] = nil
		local home4, homekey4 = sensor:_getbesthome()
		assert.is_nil(home4)
		assert.is_nil(homekey4)
	end)

	it("never paths an unmarked fact - the predicate is mark-driven",
	function()
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:setFact(charkey("tanker-1"),
			      mkchar("tanker-1", 15000, 5000))
		agent:setFact(threatkey("sam-1"),
			      mkthreat("sam-1", 7000, 0, 3000))
		agent:setFact(Fact.KEYS.FUEL, ValueFact(50, 1))

		-- the accessor normalizes an unset mark to OFF, and
		-- the predicate reads only that: no class exception
		-- makes an unmarked fact a candidate
		assert.is_equal(Fact.PATH.OFF,
			agent:getFact("dest-1"):getPathNeeded())
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		assert.is_false(sensor:update())
		assert.is_nil(agent:getFact("dest-1").path)
		assert.is_nil(agent:getFact(charkey("tanker-1")).path)

		-- a mark on an obstacle or a value fact stays inert:
		-- type membership gates candidacy, never the mark alone
		agent:markPath(threatkey("sam-1"),
			       Fact.PATH.CONTINUOUS)
		agent:markPath(Fact.KEYS.FUEL, Fact.PATH.CONTINUOUS)
		assert.is_false(sensor:update())
		assert.is_nil(agent:getFact(threatkey("sam-1")).path)
		assert.is_nil(agent:getFact(Fact.KEYS.FUEL).path)

		-- marking a Node fact makes it a candidate on the
		-- very next pass; the unmarked character fact stays
		-- pathless forever
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("dest-1").path)
		assert.is_nil(agent:getFact(charkey("tanker-1")).path)
	end)

	it("paths a PATH_ONCE fact exactly once, then clears the mark",
	function()
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:markPath("dest-1", Fact.PATH.ONCE)

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		-- the fast lane serves it and the successful
		-- recompute clears the mark through the Agent
		assert.is_true(sensor:update())
		local dest = agent:getFact("dest-1")
		assert.is_not_nil(dest.path)
		assert.is_equal(Fact.PATH.OFF, dest:getPathNeeded())

		-- nothing left to serve: the cleared mark does not
		-- re-request the fact
		assert.is_false(sensor:update())
	end)

	it("keeps a PATH_ONCE mark on a nil recompute and retries it",
	function()
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:markPath("dest-1", Fact.PATH.ONCE)
		blockroutes(agent:getFact("dest-1"):getPosition())

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		-- the search fails: the entry stays pathless and the
		-- mark - the pending request - survives it
		assert.is_true(sensor:update())
		assert.is_nil(agent:getFact("dest-1").path)
		assert.is_equal(Fact.PATH.ONCE,
			agent:getFact("dest-1"):getPathNeeded())
		assert.is_equal(1, route_attempts)

		-- retried on the very next pass, no backoff: once the
		-- search succeeds the mark clears
		unblockroutes()
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("dest-1").path)
		assert.is_equal(Fact.PATH.OFF,
			agent:getFact("dest-1"):getPathNeeded())
	end)

	it("revalidates a CONTINUOUS entry on the revalidation interval",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- within the interval the age term has not tripped
		dcsem.setTime(30)
		assert.is_false(sensor:update())
		assert.is_equal(0,
			agent:getFact(charkey("tanker-1")).path.time)

		-- past min(TTL, 60) every aged entry revalidates, one
		-- per pass in key order
		dcsem.setTime(REVALIDATE + 1)
		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 1,
			agent:getFact(charkey("tanker-1")).path.time)
		assert.is_equal(REVALIDATE + 1,
			agent:getFact(charkey("tanker-1")).retpath.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)

		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 1,
			agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())
	end)

	it("honors the pathRevalidateSecs desc key, capped by the TTL",
	function()
		local agent = mkfixture()
		agent.desc.pathRevalidateSecs = 10
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- well inside the TTL but past the configured
		-- interval: the entry revalidates, one per pass
		dcsem.setTime(11)
		assert.is_true(sensor:update())
		assert.is_equal(11,
			agent:getFact(charkey("tanker-1")).path.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)
		assert.is_true(sensor:update())
		assert.is_equal(11, agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())

		-- an oversized override never outlives the TTL: the
		-- backstop still caps the interval at 300 s
		agent.desc.pathRevalidateSecs = 1000
		dcsem.setTime(11 + TTL + 1)
		assert.is_true(sensor:update())
		assert.is_equal(11 + TTL + 1,
			agent:getFact(charkey("tanker-1")).path.time)
		assert.is_equal(11, agent:getFact("home-1").path.time)
		assert.is_true(sensor:update())
		assert.is_equal(11 + TTL + 1,
			agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())
	end)

	it("revalidates a CONTINUOUS entry when a fact write moves it",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- a write through the fact store bumps the generation
		-- and moves the destination past the movement
		-- epsilon: the entry revalidates even though its age
		-- is inside the interval
		local tanker = agent:getFact(charkey("tanker-1"))
		tanker:setPosition(vector.Vec3.new(21000, 0, 0))
		agent:setFact(charkey("tanker-1"), tanker)

		dcsem.setTime(30)
		assert.is_true(sensor:update())
		assert.is_equal(21000,
			tanker.path.points[#tanker.path.points].pos.x)
		assert.is_equal(30, tanker.path.time)

		-- only the entry whose staleness inputs changed was
		-- revalidated: the untouched entry waits its turn
		assert.is_false(sensor:update())
		assert.is_equal(0, agent:getFact("home-1").path.time)
	end)

	it("skips an entry recomputed within the revalidation interval",
	function()
		-- one destination, no homebase: the entry itself is
		-- the only revalidation candidate
		local agent = mkagent()
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		agent:markPath("dest-1", Fact.PATH.CONTINUOUS)
		agent.desc.pathRevalidateSecs = 10

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		assert.is_true(sensor:update())
		assert.is_equal(0, agent:getFact("dest-1").path.time)

		-- a just-landed fact write reprices the entry at
		-- t=5: a bulk sweep keyed on the sweep time would
		-- service it again at t=11, but the age term reads
		-- the entry's own last recompute
		local dest = agent:getFact("dest-1")
		dest:setPosition(vector.Vec3.new(20500, 0, 0))
		agent:setFact("dest-1", dest)
		dcsem.setTime(5)
		assert.is_true(sensor:update())
		assert.is_equal(5, dest.path.time)

		dcsem.setTime(11)
		assert.is_false(sensor:update())
		assert.is_equal(5, dest.path.time)

		-- ... and picks it up when it reaches the interval
		dcsem.setTime(16)
		assert.is_true(sensor:update())
		assert.is_equal(16, dest.path.time)
		assert.is_false(sensor:update())
	end)

	it("marks the adopted destination NOW and demotes the previous",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local tanker = agent:getFact(charkey("tanker-1"))
		local route = tanker.path

		-- adopting the tanker marks it NOW without touching
		-- its valid stored route: served as-is, no wasted
		-- search
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW, tanker:getPathNeeded())
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact("home-1"):getPathNeeded())
		assert.is_equal(1, count_now(agent))
		assert.is_equal(route, tanker.path)

		-- adopting a second destination demotes the first:
		-- exactly one NOW per agent after onReplan
		agent._plan = mkplan(goap.Property(WS.ID.ATNODETYPE,
				NodeFact.TYPES.HOMEBASE))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.OFF, tanker:getPathNeeded())
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("home-1"):getPathNeeded())
		assert.is_equal(1, count_now(agent))
		assert.is_equal(route, tanker.path)

		-- an adopted pathless destination is served on the
		-- next pass - one pass of latency, never a deadlock
		agent:setFact("dest-1", mknode("dest-1", 25000, 0))
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   "dest-1"))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("dest-1"):getPathNeeded())
		assert.is_equal(Fact.PATH.OFF,
			agent:getFact("home-1"):getPathNeeded())
		assert.is_equal(1, count_now(agent))
		assert.is_nil(agent:getFact("dest-1").path)
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("dest-1").path)
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("dest-1"):getPathNeeded())
	end)

	it("Agent:replan() dispatches onReplan synchronously",
	function()
		local agent = Agent("test", 2)
		agent:addSensor(function(a) return FlightPath(a) end)
		assert.is_true(agent:setup())
		agent:setFact("dest-1", mknode("dest-1", 20000, 0))
		local sensor = agent._sensors[1]

		-- a plan in hand adopts its destination immediately
		agent:setPlan(mkplan(goap.Property(WS.ID.ATTARGET,
						   "dest-1")))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("dest-1"):getPathNeeded())
		assert.is_equal(1, count_now(agent))

		-- the production hook: replan clears the plan and
		-- dispatches onReplan to every sensor - the nil
		-- resolution demotes the tracked destination
		agent:replan()
		assert.is_nil(agent:getPlan())
		assert.is_equal(Fact.PATH.OFF,
			agent:getFact("dest-1"):getPathNeeded())
		assert.is_equal(0, count_now(agent))
	end)

	it("marks a plan adopted after onReplan on the next pass",
	function()
		local agent = mkfixture()
		agent:setFact("dest-1", mknode("dest-1", 25000, 0))
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- adopt the tanker through the hook
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact(charkey("tanker-1"))
				:getPathNeeded())
		assert.is_equal(1, count_now(agent))

		-- plan death: Agent:replan clears the plan before it
		-- dispatches, so the hook runs plan-less and demotes
		agent._plan = nil
		sensor:onReplan()
		assert.is_equal(Fact.PATH.OFF,
			agent:getFact(charkey("tanker-1"))
				:getPathNeeded())
		assert.is_equal(0, count_now(agent))

		-- Planning adopts the replacement plan after replan
		-- returns: the next pass marks its destination NOW
		-- and serves it within that same pass
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   "dest-1"))
		assert.is_true(sensor:update())
		local dest = agent:getFact("dest-1")
		assert.is_equal(Fact.PATH.NOW, dest:getPathNeeded())
		assert.is_not_nil(dest.path)
		assert.is_equal(1, count_now(agent))
	end)

	it("re-adopts a dynamically re-resolved destination",
	function()
		local agent = mkfixture()
		-- a second homebase for the promotion: unmarked,
		-- the divert state while the primary lives
		agent:setFact("home-2", mkhomebase("home-2", 0,
						   1000, -21000))
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- the RTB plan resolves the best homebase
		-- dynamically: adoption marks the resolution of
		-- record
		agent._plan = mkplan(goap.Property(WS.ID.ATNODETYPE,
				NodeFact.TYPES.HOMEBASE))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("home-1"):getPathNeeded())
		assert.is_equal(1, count_now(agent))

		-- the best homebase dies; the SAME plan object now
		-- resolves the promoted divert - the next pass
		-- re-adopts it: NOW moves to home-2, and the dead
		-- fact's key demotes through the absent-key no-op
		agent:deleteFacts(function(_, key)
			return key == "home-1"
		end)
		assert.is_true(sensor:update())
		assert.is_equal(Fact.PATH.NOW,
			agent:getFact("home-2"):getPathNeeded())
		assert.is_equal(1, count_now(agent))
		assert.is_not_nil(agent:getFact("home-2").path)
	end)

	it("heals a replaced destination fact on the next pass",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)
		local tanker = agent:getFact(charkey("tanker-1"))
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		sensor:onReplan()
		assert.is_equal(Fact.PATH.NOW, tanker:getPathNeeded())

		-- the composer replaces the fact object under the
		-- same key: the fresh snapshot is unmarked and
		-- routeless, but the plan still names the key - the
		-- next pass re-asserts NOW on the new object and
		-- serves it, with no second NOW anywhere
		local fresh = tanker:copy()
		agent:setFact(charkey("tanker-1"), fresh)
		assert.is_equal(Fact.PATH.OFF, fresh:getPathNeeded())
		assert.is_true(sensor:update())
		assert.is_equal(Fact.PATH.NOW, fresh:getPathNeeded())
		assert.is_not_nil(fresh.path)
		assert.is_equal(1, count_now(agent))
	end)

	it("serves a late-marked fact the pass after the mark",
	function()
		local agent = mkfixture()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- composed but unmarked: invisible to the scan
		agent:setFact(charkey("tanker-2"),
			      mkchar("tanker-2", 25000, 5000))
		assert.is_false(sensor:update())
		assert.is_nil(agent:getFact(charkey("tanker-2")).path)

		-- the mark lands: the very next pass rescans and
		-- serves it - bounded at one pass of latency
		agent:markPath(charkey("tanker-2"), Fact.PATH.ONCE)
		assert.is_true(sensor:update())
		assert.is_not_nil(
			agent:getFact(charkey("tanker-2")).path)
		assert.is_false(sensor:update())
	end)

	it("serves a NOW entry before pathless and stale entries",
	function()
		local agent = mkfixture()
		agent:setFact("b-bg", mknode("b-bg", 22000, -8000))
		agent:markPath("b-bg", Fact.PATH.CONTINUOUS)
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- a late-composed pathless entry whose key sorts
		-- before every other candidate
		agent:setFact("a-late", mknode("a-late", 18000, 6000))
		agent:markPath("a-late", Fact.PATH.CONTINUOUS)

		-- adopt the tanker, then age everything past the
		-- revalidation interval
		agent._plan = mkplan(goap.Property(WS.ID.ATTARGET,
						   charkey("tanker-1")))
		sensor:onReplan()
		dcsem.setTime(REVALIDATE + 1)

		-- tier 1: the NOW entry is stale and served first,
		-- though a pathless entry sorts earlier by key
		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 1,
			agent:getFact(charkey("tanker-1")).path.time)
		assert.is_nil(agent:getFact("a-late").path)
		assert.is_equal(0, agent:getFact("b-bg").path.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)

		-- tier 2: the pathless entry outranks every stale
		-- one, whatever their key order
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("a-late").path)
		assert.is_equal(0, agent:getFact("b-bg").path.time)

		-- tier 3: the first stale entry in key order
		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 1,
			agent:getFact("b-bg").path.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)

		-- the rest drains in key order, then quiet
		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 1,
			agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())
	end)

	it("retries a nil-recomputed CONTINUOUS entry on the next pass",
	function()
		local agent = mkagent()
		agent:setFact("home-1",
			      mkhomebase("home-1", 1, 0, -20000))
		agent:setFact("a-fail", mknode("a-fail", 30000, 0))
		agent:setFact("b-bg", mknode("b-bg", 22000, -8000))
		agent:markPath("home-1", Fact.PATH.CONTINUOUS)
		agent:markPath("a-fail", Fact.PATH.CONTINUOUS)
		agent:markPath("b-bg", Fact.PATH.CONTINUOUS)

		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		ramp(sensor)

		-- every entry pathed; now the forward search to
		-- a-fail starts failing
		blockroutes(agent:getFact("a-fail"):getPosition())

		-- all three are stale past the interval and the
		-- first stale key is a-fail: the nil route leaves it
		-- pathless and clears no mark
		dcsem.setTime(REVALIDATE + 1)
		assert.is_true(sensor:update())
		assert.is_nil(agent:getFact("a-fail").path)
		assert.is_equal(Fact.PATH.CONTINUOUS,
			agent:getFact("a-fail"):getPathNeeded())
		assert.is_equal(1, route_attempts)
		assert.is_equal(0, agent:getFact("b-bg").path.time)

		-- one second later the pathless tier retries
		-- immediately - no waiting out the revalidation
		-- interval - and outranks the stale background entry
		dcsem.setTime(REVALIDATE + 2)
		assert.is_true(sensor:update())
		assert.is_equal(2, route_attempts)
		assert.is_nil(agent:getFact("a-fail").path)
		assert.is_equal(0, agent:getFact("b-bg").path.time)

		-- once the search succeeds the entry heals...
		unblockroutes()
		assert.is_true(sensor:update())
		assert.is_not_nil(agent:getFact("a-fail").path)

		-- ... and the background stream resumes behind it
		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 2,
			agent:getFact("b-bg").path.time)
		assert.is_equal(0, agent:getFact("home-1").path.time)

		assert.is_true(sensor:update())
		assert.is_equal(REVALIDATE + 2,
			agent:getFact("home-1").path.time)
		assert.is_false(sensor:update())
	end)
end)
