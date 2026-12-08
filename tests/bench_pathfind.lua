-- SPDX-License-Identifier: LGPL-3.0

--- Benchmark harness for dct.ai.pathfind and dct.ai.sensors.FlightPath
--- (performance plan, Step 0). Driven by the `bench` and `bench-full`
--- busted tasks: quick mode runs the fast scenarios, `#full` cases
--- only in full mode. Assertions are validity-only - a route exists,
--- risk is >= 0, contested routes bill risk > 0, benign and the
--- fully anchored picket-5 bill 0, and the K-bounded picket-10/20
--- bill the chords of the on-line rings their anchor set excluded -
--- never exact vertex counts, never timing budgets.
--- Every metric prints min/avg where the plan takes passes, plus the
--- 70-agent fleet projection (per-agent number x 70), so a run
--- answers the 16 ms question directly; the numbers are compared
--- across runs in the plan's ledger. The sensor scenarios follow
--- the arm-at-end contract: setup() is the construction-gated cost
--- (no searches), the ramp metric times the birth-to-plannable ramp
--- over the 21-candidate fixture (total and per-pass - the
--- compose-cap verdict's input), and the steady and TTL scenarios
--- warm the ramp before timing.

require("dcsext")

local vector     = require("dcsext.vector")
local Fact       = require("dct.interfaces.Fact")
local pathfind   = require("dct.ai.pathfind")
local NodeFact   = require("dct.objects.NodeFact")
local CharacterFact = require("dct.objects.CharacterFact")
local ThreatFact = require("dct.objects.ThreatFact")
local FlightPath = require("dct.ai.sensors.FlightPath")

local MARGIN = 2778  -- matches the sensor's margin constant
local TTL    = 300   -- matches the sensor's TTL constant
local RADIUS = 10000 -- threat radius everywhere: 10 km
local FLEET  = 70    -- the operating point: 70 air agents
local PASSES = 50    -- steady update() passes

--- Print one metric line: the measured value and the 70-agent fleet
--- projection of the same per-agent number.
local function metric(name, ms)
	print(string.format("[bench] %-30s %9.1f ms  x70 %10.1f ms",
		name, ms, ms * FLEET))
end

--- Print a min/avg pair for a multi-pass metric.
local function metric_minavg(name, best, avg)
	metric(name .. " min", best * 1000)
	metric(name .. " avg", avg * 1000)
end

--- A 2D-plane point as a plain route input ({ x, y, z }).
local function pt(x, z)
	return { x = x, y = 0, z = z or 0, }
end

--- benign-20: 20 circles in two flanking rows off the direct line -
--- row centers x = 10 km + 26 km * i for i = 0..9, z = +16 km and
--- z = -16 km. The direct line stays clear: the answer is the
--- 2-vertex straight line at risk 0, so the cost is pure lattice
--- materialization (the floor P2 attacks).
local function benign20()
	local threats = {}

	for i = 0, 9 do
		local x = 10000 + 26000 * i
		threats[#threats + 1] = {
			position = { x = x, y = 0, z = 16000, },
			radius   = RADIUS,
		}
		threats[#threats + 1] = {
			position = { x = x, y = 0, z = -16000, },
			radius   = RADIUS,
		}
	end
	return threats
end

--- picket-N rings: ON the start-goal line at 30 km spacing - 30 km
--- exceeds 2 * (RADIUS + MARGIN) = 25.556 km, so every ring is its
--- own cluster and the route weaves the 4.4 km gaps between the
--- buffered rings.
local function picket(n)
	local threats = {}

	for i = 1, n do
		threats[#threats + 1] = {
			position = { x = 30000 * i, y = 0, z = 0, },
			radius   = RADIUS,
		}
	end
	return threats
end

--- Run one route scenario `passes` timed times with the plan's
--- route contract: pathfind.route(start, goal, obs, { margin }),
--- plain-table threats. Validity asserted on every pass (route
--- exists, risk >= 0); prints min/avg with the fleet projection
--- and returns the last pass's risk for the family assertion.
local function bench_route(name, start, goal, threats, passes)
	local opts = { margin = MARGIN, }
	local best, total, risk = math.huge, 0, 0

	for _ = 1, passes do
		local t0 = os.clock()
		local verts, r = pathfind.route(start, goal, threats, opts)
		local dt = os.clock() - t0

		assert.is_not_nil(verts)
		assert.is_true(r >= 0)
		risk = r
		best = math.min(best, dt)
		total = total + dt
	end

	metric_minavg("route " .. name, best, total / passes)
	return risk
end

-- mirrors the real Agent's fact-store threat test: the generation
-- counters only advance on THREAT-type facts for the threat counter
local function is_threat_fact(fact)
	return fact ~= nil and fact.type == Fact.TYPES.THREAT
end

--- fake agent: just the memory, its generation counters, desc-key,
--- position, and plan surface the FlightPath sensor reads
--- (test_006's memory-only stub; no world state, so the
--- facts-only contract holds by construction; the counter surface
--- mirrors the real Agent's fact store)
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

local function mkthreat(name, x, z, r)
	return ThreatFact(name, "Group", 1, "SAM SR",
			  { x = x, y = 0, z = z, }, r, 1)
end

-- the memory names the seeded facts compose (CharacterFact's default
-- kind is Agent; ThreatFact's kind here is "Group"), keyed explicitly
-- the way test_006's fixture seeds them
local function charkey(name)
	return "Agent." .. name
end

local function threatkey(name)
	return "threat:Group." .. name
end

local function is_candidate(fact)
	return fact.type == Fact.TYPES.NODE or
	       fact.type == Fact.TYPES.CHARACTER
end

--- The sensor fixture: benign-corridor placement - the agent at the
--- origin, the homebase NodeFact at (300000, 0, 0), and the 20
--- Character destination candidates ON the clear z = 0 corridor
--- between the benign-20 rows (the rows reach |z| = 3.2 km buffered,
--- so the axis has 3.2 km clearance: every ramp search, forward
--- and return leg, is a clear-line floor search), with the rows
--- seeded as ThreatFacts.
local function mkbench_agent()
	local agent = mkagent()

	agent:setFact("home-1", mkhomebase("home-1", 1, 300000, 0))
	for i = 0, 19 do
		local name = string.format("dest-%02d", i + 1)
		agent:setFact(charkey(name),
			      mkchar(name, 15000 + 15000 * i, 0))
	end
	for i, th in ipairs(benign20()) do
		local name = string.format("row-%02d", i)
		agent:setFact(threatkey(name),
			      mkthreat(name, th.position.x,
				       th.position.z, th.radius))
	end
	return agent
end

describe("dct.ai.pathfind route scenarios", function()
	it("benign-20: direct line clear, lattice floor", function()
		local risk = bench_route("benign-20", pt(0),
					pt(300000), benign20(), 1)
		-- the straight line never enters a ring: bills 0
		assert.is_true(risk < 1)
	end)

	it("picket-5: growth curve (3 passes)", function()
		local risk = bench_route("picket-5", pt(0),
					pt(30000 * (5 + 1)),
					picket(5), 3)
		-- all 5 rings stay in the default K = 5 anchor set:
		-- the gap weave stays in clear ground, bills 0
		assert.is_true(risk < 1)
	end)

	it("picket-10: growth curve", function()
		local risk = bench_route("picket-10", pt(0),
					pt(30000 * (10 + 1)),
					picket(10), 1)
		-- K = 5 anchors only rings 1-5 (all rank distance
		-- 0; the lattice index breaks the tie): the route
		-- cuts the excluded on-line rings 6-10 and bills
		-- their chords, so only universal validity is
		-- asserted - the precise pricing behavior is
		-- test_005's pin, not the bench's
		assert.is_true(risk >= 0)
	end)

	it("contested-10: terminals inside rings", function()
		-- start at ring 1's center, goal at ring N's center:
		-- both terminals inside rings, so the route pays ring
		-- exposure (one buffered radius of exit per terminal
		-- ring) and the search explores ring-interior corners
		local risk = bench_route("contested-10", pt(30000),
					pt(30000 * 10), picket(10), 1)
		assert.is_true(risk > 0)
	end)

	it("picket-20: growth curve, full mode only #full",
	function()
		local risk = bench_route("picket-20", pt(0),
					pt(30000 * (20 + 1)),
					picket(20), 1)
		-- same K-bounded construction as picket-10: rings
		-- 6-20 leave the anchor set, stay pricing members,
		-- and bill their chords when the route cuts them
		assert.is_true(risk >= 0)
	end)

	it("contested-20: terminals inside rings, full mode only #full",
	function()
		local risk = bench_route("contested-20", pt(30000),
					pt(30000 * 20), picket(20), 1)
		assert.is_true(risk > 0)
	end)

	it("benign-20 allocation growth per search (GC stopped)",
	function()
		local threats = benign20()
		local opts = { margin = MARGIN, }

		collectgarbage("collect")
		collectgarbage("stop")
		local before = collectgarbage("count")
		local verts, risk = pathfind.route(pt(0), pt(300000),
						   threats, opts)
		local growth = collectgarbage("count") - before
		collectgarbage("restart")

		assert.is_not_nil(verts)
		assert.is_true(risk >= 0)
		print(string.format(
			"[bench] benign-20 alloc growth %8.1f KB  x70 %11.1f KB",
			growth, growth * FLEET))
	end)
end)

--- Drive update() passes until the sensor goes quiet: under the
--- arm-at-end contract setup() paths nothing, so every sensor
--- scenario warms the birth-to-plannable ramp before timing.
local function warm(sensor)
	local heavy = true
	while heavy do
		heavy = sensor:update()
	end
end

describe("dct.ai.sensors.FlightPath bench", function()
	before_each(function()
		dcsem.setTime(0)
	end)

	it("setup(): construction-gated cost, no searches", function()
		local agent = mkbench_agent()
		local sensor = FlightPath(agent)

		local t0 = os.clock()
		local ok = sensor:setup()
		local dt = os.clock() - t0
		assert.is_true(ok)

		local cands = 0
		for _, fact in agent:iterateFacts(is_candidate) do
			cands = cands + 1
			assert.is_nil(fact.path)
		end
		-- 1 homebase + 20 Character candidates: the threat
		-- facts are obstacles, never candidates; the
		-- arm-at-end contract pins setup to zero searches
		assert.is_equal(21, cands)
		assert.is_nil(sensor._lattice)
		assert.is_nil(sensor._sig)
		metric("sensor setup()", dt * 1000)
	end)

	it("birth-to-plannable ramp: 21 candidates, one per pass",
	function()
		local agent = mkbench_agent()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())

		-- the whole ramp timed: heavy passes until the first
		-- light pass (which rides along in the window, sub-ms)
		local t0 = os.clock()
		local passes = 0
		local heavy = true
		while heavy do
			heavy = sensor:update()
			if heavy then
				passes = passes + 1
			end
		end
		local dt = os.clock() - t0

		-- exactly N heavy passes for N candidates: 1 homebase
		-- + 20 Characters, one search-serving candidate each
		assert.is_equal(21, passes)
		for _, fact in agent:iterateFacts(is_candidate) do
			assert.is_not_nil(fact.path)
			assert.is_true(fact.path.risk >= 0)
		end
		metric("sensor ramp total", dt * 1000)
		metric("sensor ramp per-pass", dt * 1000 / passes)
	end)

	it("steady update(): nothing stale, 50 passes", function()
		local agent = mkbench_agent()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		-- the birth ramp warms the sensor before timing
		warm(sensor)

		local best, total = math.huge, 0
		for _ = 1, PASSES do
			local t0 = os.clock()
			local heavy = sensor:update()
			local dt = os.clock() - t0

			assert.is_false(heavy)
			best = math.min(best, dt)
			total = total + dt
		end
		metric_minavg("sensor steady update", best,
			total / PASSES)
	end)

	it("one TTL recompute after the 300 s expiry", function()
		local agent = mkbench_agent()
		local sensor = FlightPath(agent)
		assert.is_true(sensor:setup())
		-- the birth ramp warms the sensor before the expiry
		warm(sensor)

		dcsem.setTime(TTL + 1)
		local t0 = os.clock()
		local heavy = sensor:update()
		local dt = os.clock() - t0
		assert.is_true(heavy)

		-- dest-01 sorts first in key order: its forward path
		-- and return leg recompute together
		local dest = agent:getFact(charkey("dest-01"))
		assert.is_not_nil(dest.path)
		assert.is_equal(TTL + 1, dest.path.time)
		assert.is_not_nil(dest.retpath)
		assert.is_equal(TTL + 1, dest.retpath.time)
		metric("sensor TTL recompute", dt * 1000)
	end)
end)
