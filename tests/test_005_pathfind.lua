-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")

local vector     = require("dcsext.vector")
local pathfind   = require("dct.ai.pathfind")
local ThreatFact = require("dct.objects.ThreatFact")
local Fact       = require("dct.interfaces.Fact")

local TOL = 1e-3

-- obstacle list helpers; positions are world {x, y=alt, z} tables
local function ob(x, z, r)
	return { position = { x = x, y = 0, z = z, }, radius = r, }
end

--- Total polyline length of a route.
local function routelen(verts)
	local len = 0
	for i = 1, #verts - 1 do
		len = len + vector.distance(verts[i].pos, verts[i + 1].pos)
	end
	return len
end

--- Worst clearance of a route against an obstacle list: the minimum
-- over all segments of (segment distance - expanded radius). Negative
-- values mean a clipped ring.
local function clearance(verts, obstacles, margin)
	local pts = {}
	for _, v in ipairs(verts) do
	 pts[#pts + 1] = v.pos
	end
	local worst = math.huge
	for i = 1, #pts - 1 do
		for _, o in ipairs(obstacles) do
			local d = pathfind.segdist(pts[i], pts[i + 1],
						   vector.Vec2(o.position)) -
				   (o.radius + margin)
			if d < worst then
				worst = d
			end
		end
	end
	return worst
end

--- Do two neighbor tables hold the same node identities? Node
-- identity is table identity, so this checks the lazy-generation
-- caches: repeated neighbors() calls must hand back the same nodes.
local function samekeys(a, b)
	local na, nb = 0, 0
	for _ in pairs(a) do na = na + 1 end
	for _ in pairs(b) do nb = nb + 1 end
	if na ~= nb then
		return false
	end
	for k in pairs(a) do
		local found = false
		for k2 in pairs(b) do
			if rawequal(k, k2) then
				found = true
				break
			end
		end
		if not found then
			return false
		end
	end
	return true
end

describe("pathfind", function()

	describe("segdist", function()
		it("measures point to segment", function()
			-- perpendicular foot inside the segment
			assert.is_true(math.abs(pathfind.segdist(
				{x=0, y=0}, {x=10, y=0}, {x=5, y=1}) - 1) < TOL)
			-- foot clamped to the ends
			assert.is_true(math.abs(pathfind.segdist(
				{x=0, y=0}, {x=10, y=0}, {x=-3, y=4}) - 5) < TOL)
			assert.is_true(math.abs(pathfind.segdist(
				{x=0, y=0}, {x=10, y=0}, {x=13, y=0}) - 3) < TOL)
		end)

		it("clamps the foot for off-end overlap", function()
			-- the article's overlap case: a circle beyond the
			-- segment's end covering the endpoint must count by
			-- its clamped distance; an equally near line-distance
			-- circle that does not cover the endpoint must not
			-- block
			local a, b = {x=0, y=0}, {x=10, y=0}
			-- foot beyond the end, endpoint covered
			assert.is_true(pathfind.segdist(a, b, {x=11, y=0.5}) <
				2)
			-- foot beyond the end, endpoint not covered
			assert.is_true(pathfind.segdist(a, b, {x=12, y=1.5}) >
				2)
			-- tangency is not a clip
			assert.is_true(math.abs(pathfind.segdist(a, b,
				{x=5, y=2}) - 2) < 1e-9)
		end)
	end)

	describe("bitangents", function()
		it("finds internal and external tangent points", function()
			local recs = pathfind.bitangents(
				vector.Vec2.new(0, 0), 2,
				vector.Vec2.new(10, 0), 2)
			assert.are.same(4, #recs)

			-- external bitangents of equal circles: y = +-2
			local ext = 0
			for _, rec in ipairs(recs) do
				if math.abs(rec.pa.y) > 1.9 then
					ext = ext + 1
					assert.is_true(math.abs(rec.pa.y - 2)
						< TOL or
						math.abs(rec.pa.y + 2) < TOL)
					assert.is_true(math.abs(rec.pa.x) <
						TOL)
					assert.is_true(math.abs(rec.pb.x - 10)
						< TOL)
					assert.is_true(math.abs(math.abs(
						rec.pb.y) - 2) < TOL)
				end
			end
			assert.are.same(2, ext)

			-- every tangent point sits at radius distance from
			-- its circle and its segment is tangent to both
			for _, rec in ipairs(recs) do
				assert.is_true(math.abs(
					vector.distance(rec.pa,
						vector.Vec2.new(0, 0)) - 2)
					< 1e-6)
				assert.is_true(math.abs(
					vector.distance(rec.pb,
						vector.Vec2.new(10, 0)) - 2)
					< 1e-6)
				assert.is_true(math.abs(pathfind.segdist(
					rec.pa, rec.pb,
					vector.Vec2.new(0, 0)) - 2) < 1e-6)
				assert.is_true(math.abs(pathfind.segdist(
					rec.pa, rec.pb,
					vector.Vec2.new(10, 0)) - 2) < 1e-6)
			end

			-- internal bitangents cross between the circles
			local internal = 0
			for _, rec in ipairs(recs) do
				if math.abs(rec.pa.y) < 1.9 then
					internal = internal + 1
					-- hand-computed: pa = (0.8, -+1.83303)
					assert.is_true(math.abs(rec.pa.x -
						0.8) < 1e-4)
					assert.is_true(math.abs(math.abs(
						rec.pa.y) - 1.83303) < 1e-4)
					assert.is_true(math.abs(rec.pb.x -
						9.2) < 1e-4)
				end
			end
			assert.are.same(2, internal)
		end)

		it("guards the arccosine domain", function()
			-- overlapping circles: no internal bitangents
			local recs = pathfind.bitangents(
				vector.Vec2.new(0, 0), 3,
				vector.Vec2.new(2, 0), 3)
			assert.are.same(2, #recs)

			-- enclosed circle: no bitangents at all
			recs = pathfind.bitangents(
				vector.Vec2.new(0, 0), 5,
				vector.Vec2.new(1, 0), 1)
			assert.are.same(0, #recs)

			-- coincident centers: no bitangents
			recs = pathfind.bitangents(
				vector.Vec2.new(0, 0), 2,
				vector.Vec2.new(0, 0), 2)
			assert.are.same(0, #recs)
		end)
	end)

	describe("route", function()
		it("takes the direct line when it is clear", function()
			local r = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0}, nil,
						 {margin = 0})
			assert.are.same(2, #r)
			assert.are.same("origin", r[1].kind)
			assert.are.same("goal", r[2].kind)

			-- obstacle well off the line
			r = pathfind.route({x=-10, y=0, z=0},
					   {x=10, y=0, z=0},
					   {ob(0, 50, 2)}, {margin = 0})
			assert.are.same(2, #r)
		end)

		it("returns the endpoints for a degenerate query", function()
			local r = pathfind.route({x=1, y=0, z=2},
						 {x=1, y=0, z=2}, nil, {})
			assert.are.same(2, #r)
		end)

		it("squares corners around a single circle", function()
			-- start (-10,0), goal (10,0), circle r=2 at origin:
			-- tangent points (+-0.4, +-1.95959), corner
			-- X = (0, +-2.04124), total 20.41241
			local r = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 2)}, {margin = 0})
			assert.is_true(r ~= nil)
			assert.are.same(5, #r)
			assert.are.same("origin", r[1].kind)
			assert.are.same("tangent", r[2].kind)
			assert.are.same("corner", r[3].kind)
			assert.are.same("tangent", r[4].kind)
			assert.are.same("goal", r[5].kind)

			assert.is_true(math.abs(math.abs(r[3].pos.y) -
				2.04124) < TOL)
			assert.is_true(math.abs(r[3].pos.x) < TOL)
			assert.is_true(math.abs(math.abs(r[2].pos.x) -
				0.4) < TOL)
			assert.is_true(math.abs(math.abs(r[2].pos.y) -
				1.95959) < TOL)
			assert.is_true(math.abs(routelen(r) - 20.41241) <
				TOL)

			-- clearance to the unexpanded circle is preserved:
			-- every segment stays outside the expanded ring
			assert.is_true(clearance(r, {ob(0, 0, 2)}, 0) >
				-1e-6)
		end)

		it("expands obstacles by the agent's buffer", function()
			-- buffer 1.5 on r=2: expanded ring 3.5, corner at
			-- (0, +-3.73632), total 21.35043
			local r = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 2)},
						 {margin = 1.5})
			assert.is_true(r ~= nil)
			assert.are.same(5, #r)
			assert.is_true(math.abs(math.abs(r[3].pos.y) -
				3.73632) < TOL)
			assert.is_true(math.abs(routelen(r) - 21.35043) <
				TOL)
			-- the route clears the expanded ring, so clearance
			-- to the true obstacle is at least the margin
			assert.is_true(clearance(r, {ob(0, 0, 2)}, 1.5) >
				-1e-6)
		end)

		it("returns a priced path for an enclosed destination",
		function()
			-- nothing blocks: the destination inside the ring is
			-- reachable. The route rounds the ring and pays only
			-- for the leg it must still fly inside - less
			-- exposure than the 25m straight-through chord
			local r, risk = pathfind.route({x=-30, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 15)}, {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_equal(3, #r)
			assert.is_true(risk > 0)
			assert.is_true(risk < 25)
		end)

		it("takes the direct vector out of an in-ring start",
		function()
			-- a point inside a ring has no tangents to it, so a
			-- lone ring the start sits in offers no anchors: the
			-- direct vector out is the route, priced for the
			-- meters flown inside - no detour fabricated, no
			-- refusal
			local r, risk = pathfind.route({x=0, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 5)}, {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_equal(2, #r)
			assert.is_equal(0, r[1].pos.x)
			assert.is_equal(10, r[2].pos.x)
			-- center to edge: 5m of exposure
			assert.is_true(math.abs(risk - 5) < TOL)
		end)

		it("clears a second ring while exiting the first",
		function()
			-- the start sits inside the first ring and the
			-- second sits on the straight line out: cutting the
			-- second costs more than the detour, so the route
			-- clears it (tangency allowed) while still paying
			-- for the ring it is inside
			local obs = { ob(0, 0, 5), ob(9, 0, 1.5), }
			local r, risk = pathfind.route({x=0, y=0, z=0},
						 {x=18, y=0, z=0}, obs,
						 {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_true(clearance(r, {obs[2]}, 0) > -1e-6)
			assert.is_true(risk > 0)
		end)

		it("rounds a clustered corner without entering it",
		function()
			-- the small ring overlaps the main one, so the two
			-- cluster into a single envelope: the route rounds
			-- the envelope (its anchors) and enters neither
			-- member, so the risk stays zero - the synthetic
			-- circle never bills the ground it swallowed, and
			-- the corner the small ring used to block is simply
			-- not part of the anchor set anymore
			local obs = { ob(0, 0, 2), ob(0, 2.04124, 0.2), }
			local r, risk = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0}, obs,
						 {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_true(risk < TOL)
			assert.is_true(clearance(r, obs, 0) > -1e-6)
			assert.is_true(math.abs(routelen(r) - 20.42142) <
				TOL)
		end)

		it("sums in-threat chord meters as the route risk",
		function()
			-- the risk helper takes the same input contract as
			-- route() - true-radius obstacles plus the agent's
			-- buffer - so a spliced polyline prices without
			-- rebuilding anything: a leg through a ring pays its
			-- chord, a wider buffer a wider chord, a clear leg
			-- nothing
			local obs = { ob(0, 0, 5), }
			local pts = { { x = -10, y = 0, },
				     { x = 10, y = 0, }, }
			assert.is_true(math.abs(pathfind.penalty(pts, obs,
				0) - 10) < TOL)
			assert.is_true(math.abs(pathfind.penalty(pts, obs,
				3) - 16) < TOL)
			local clear = { { x = -10, y = 30, },
					{ x = 10, y = 30, }, }
			assert.is_true(pathfind.penalty(clear, obs, 0) <
				TOL)

			-- route() reports exactly the penalty of its own
			-- polyline, so A* cost - distance is THREAT_COST
			-- times the reported risk
			local r, risk = pathfind.route({x=-30, y=0, z=0},
						 {x=10, y=0, z=0},
						 { ob(0, 0, 15) },
						 {margin = 0})
			local pts2 = {}
			for _, v in ipairs(r) do
				pts2[#pts2 + 1] = v.pos
			end
			assert.is_true(math.abs(pathfind.penalty(pts2,
					{ ob(0, 0, 15) }, 0) - risk) < TOL)
		end)

		it("stays finite on near-parallel tangents", function()
			-- three equal collinear circles share tangent points
			-- (the middle circle's two horizontal bitangent
			-- points coincide, their lines are parallel) and the
			-- start is far: corner candidates must be rejected
			-- by the parallel and degenerate guards, never
			-- producing infinite or nan vertices
			local obs = { ob(-5, 0, 2), ob(0, 0, 2), ob(5, 0, 2), }
			local r = pathfind.route({x=-15, y=0, z=0},
						 {x=15, y=0, z=0}, obs,
						 {margin = 0})
			assert.is_true(r ~= nil)
			for _, v in ipairs(r) do
				assert.is_true(v.pos.x == v.pos.x)
				assert.is_true(v.pos.y == v.pos.y)
				assert.is_true(math.abs(v.pos.x) < 100)
				assert.is_true(math.abs(v.pos.y) < 100)
			end
			assert.is_true(clearance(r, obs, 0) > -1e-3)
			assert.is_true(routelen(r) < 40)
		end)

		it("never emits a cusped reversal", function()
			local r = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 2)}, {margin = 0})
			for i = 2, #r - 1 do
				local dx1 = r[i].pos.x - r[i-1].pos.x
				local dy1 = r[i].pos.y - r[i-1].pos.y
				local dx2 = r[i+1].pos.x - r[i].pos.x
				local dy2 = r[i+1].pos.y - r[i].pos.y
				-- no consecutive segments oppose each other
				assert.is_true(dx1*dx2 + dy1*dy2 > -TOL)
			end
		end)
	end)

	describe("anchors", function()
		--- Six disjoint rings: three on the start-goal line
		-- (each ranks distance 0) and three off it at growing
		-- distances, so K = 4 keeps the on-line three plus the
		-- nearest off-line ring with no tie deciding it.
		local function fixture()
			local obs = {
				ob(50000, 0, 5000),
				ob(100000, 0, 5000),
				ob(150000, 0, 5000),
				ob(200000, 20000, 5000),
				ob(250000, 35000, 5000),
				ob(280000, 50000, 5000),
			}
			return obs, pathfind.lattice(obs, 0)
		end

		--- The lattice indexes every built bitangent pair record
		-- touches: exactly the circles that generated anchors
		-- during a search over it.
		local function paired(lat)
			local seen = {}
			for lo, row in pairs(lat._pairs) do
				seen[lo] = true
				for hi in pairs(row) do
					seen[hi] = true
				end
			end
			local list = {}
			for li in pairs(seen) do
				list[#list + 1] = li
			end
			table.sort(list)
			return list
		end

		--- Six on-line rings: the degenerate picket where every
		-- candidate ranks distance 0.
		local function picket()
			local obs = {}
			for i = 1, 6 do
				obs[i] = ob(30000 * i, 0, 5000)
			end
			return obs
		end

		it("bounds the anchor set to the K nearest circles",
		function()
			local obs, lat = fixture()
			local startv = vector.Vec2.new(0, 0)
			local goalv = vector.Vec2.new(300000, 0)
			local out = pathfind.anchors(lat, startv, goalv, 4)
			assert.are.same(4, #out)
			-- the three on-line envelopes (lattice indexes
			-- 7-9) plus the nearest off-line ring (index 10),
			-- in selection order; indexes 11-12 rank further
			-- off the line and are dropped
			local lis = {}
			for _, c in ipairs(out) do
				lis[#lis + 1] = c._li
			end
			assert.are.same({ 7, 8, 9, 10, }, lis)

			-- the module default bound is K = 5
			out = pathfind.anchors(lat, startv, goalv)
			assert.are.same(5, #out)
			assert.are.same(11, out[5]._li)

			-- more K than circles retains everything
			out = pathfind.anchors(lat, startv, goalv, 10)
			assert.are.same(6, #out)

			-- the search itself generates anchors from the
			-- retained circles only: pair records exist for
			-- their lattice indexes and no others
			pathfind.route(startv, goalv, obs,
				       { lattice = lat, pathanchors = 4, })
			assert.are.same({ 7, 8, 9, 10, }, paired(lat))
		end)

		it("breaks distance ties by lattice index", function()
			local lat = pathfind.lattice(picket(), 0)
			local startv = vector.Vec2.new(0, 0)
			local goalv = vector.Vec2.new(300000, 0)
			local out = pathfind.anchors(lat, startv, goalv, 3)
			assert.are.same(3, #out)
			-- every ring ranks 0, so the lattice index alone
			-- keeps the envelopes of rings 1-3
			local lis = {}
			for _, c in ipairs(out) do
				lis[#lis + 1] = c._li
			end
			assert.are.same({ 7, 8, 9, }, lis)
		end)

		it("prices rings excluded from the anchor set", function()
			local obs = picket()
			local start = { x = 0, y = 0, z = 0, }
			local goal = { x = 30000 * 7, y = 0, z = 0, }

			-- every ring retained: the weave rounds them
			-- all and bills nothing
			local _, risk1 = pathfind.route(start, goal, obs,
				{ margin = 0, pathanchors = 10, })
			assert.is_true(risk1 < 1)

			-- K = 3 retains rings 1-3; rings 4-6 leave the
			-- anchor set but stay pricing members: the
			-- route cuts them and bills their chords
			local lat = pathfind.lattice(obs, 0)
			local r2, risk2 = pathfind.route(start, goal, obs,
				{ lattice = lat, pathanchors = 3, })
			assert.is_true(risk2 > 0)
			assert.is_true(clearance(r2, { obs[4], obs[5],
						   obs[6], }, 0) < 0)
		end)

		it("keeps tangent clearance from every retained anchor",
		function()
			local obs = picket()
			local start = { x = 0, y = 0, z = 0, }
			local goal = { x = 30000 * 7, y = 0, z = 0, }
			local lat = pathfind.lattice(obs, 0)
			local r = pathfind.route(start, goal, obs,
				{ lattice = lat, pathanchors = 3, })

			-- the retained anchors' buffered rings, taken
			-- from the selection itself: the route rounds
			-- each of them, tangency allowed
			local kept = {}
			for _, c in ipairs(pathfind.anchors(lat,
					vector.Vec2.new(0, 0),
					vector.Vec2.new(210000, 0), 3)) do
				kept[#kept + 1] = { position = c.c,
						   radius = c.r, }
			end
			assert.are.same(3, #kept)
			assert.is_true(clearance(r, kept, 0) > -1e-6)
		end)
	end)

	describe("SearchGraph", function()
		it("caches nodes across neighbors calls", function()
			local circles = {
				{ c = vector.Vec2.new(0, 0), r = 2, }, }
			local g = pathfind.SearchGraph(
				vector.Vec2.new(-10, 0),
				vector.Vec2.new(10, 0), circles, circles)
			local n1 = g:neighbors(g.startnode)
			local n2 = g:neighbors(g.startnode)
			assert.is_true(samekeys(n1, n2))

			-- nothing blocks, so the direct goal edge is always
			-- emitted alongside all four point-tangent anchors
			-- of the ring: two facing the start, two the goal
			local count, goaled = 0, false
			for node in pairs(n1) do
				if node.kind == "goal" then
					goaled = true
				else
					count = count + 1
					assert.are.same("tangent", node.kind)
					local m1 = g:neighbors(node)
					local m2 = g:neighbors(node)
					assert.is_true(samekeys(m1, m2))
				end
			end
			assert.is_true(goaled)
			assert.are.same(4, count)
		end)

		it("wires corners to their exit node", function()
			local circles = {
				{ c = vector.Vec2.new(0, 0), r = 2, }, }
			local g = pathfind.SearchGraph(
				vector.Vec2.new(-10, 0),
				vector.Vec2.new(10, 0), circles, circles)
			local found
			for node in pairs(g:neighbors(g.startnode)) do
				-- the goal node has no neighbors of its own
				if node.kind ~= "goal" then
					for n2 in pairs(g:neighbors(node)) do
						if n2.kind == "corner" then
							found = n2
						end
					end
				end
			end
			assert.is_true(found ~= nil)
			local out = g:neighbors(found)
			local count = 0
			for node in pairs(out) do
				count = count + 1
				assert.is_true(rawequal(node, found.to))
			end
			assert.are.same(1, count)
		end)
	end)

	describe("ThreatFact", function()
		it("constructs with typed fields", function()
			local f = ThreatFact("SAM-1", Fact.OBJKIND.GROUP, 1,
				"SAM SR",
				{x = 100, y = 0, z = 200}, 3000, 1)
			assert.is_true(f:isa(Fact))
			assert.are.same(Fact.TYPES.THREAT, f.type)
			assert.are.same("SAM-1", f.object.value)
			assert.are.same(1, f.object.confidence)
			assert.are.same("SAM SR", f.objtype.value)
			assert.are.same(3000, f.radius)
			assert.are.same(1, f:getOwner())
			assert.are.same(100, f:getPosition().x)
			assert.are.same(200, f:getPosition().z)
		end)

		it("namespaces memory keys", function()
			local f = ThreatFact("SAM-1", Fact.OBJKIND.GROUP, 1,
				"SAM SR",
				{x = 0, y = 0, z = 0}, 3000, 1)
			-- the fact owns its key: the threat namespace,
			-- then kind and name (a bare-name key could drop
			-- an obstacle to a same-named overwrite)
			assert.are.same("threat:Group.SAM-1", f:getKey())
			-- the inherited __tostring renders the namespaced
			-- name and the DCS type through the override
			assert.are.same("threat:Group.SAM-1 (SAM SR)",
				tostring(f))
			-- position normalized to a Vec3 in the constructor
			assert.are.same(vector.Vec3.new(0, 0, 0),
				f:getPosition())
		end)
	end)

	describe("Fact.TYPES", function()
		it("registers the threat type", function()
			assert.are.same(6, Fact.TYPES.THREAT)
		end)
	end)

	describe("Fact.PATH", function()
		it("registers the mark-state constants", function()
			-- small integers: the mark must serialize
			-- with the fact
			assert.are.same(0, Fact.PATH.OFF)
			assert.are.same(1, Fact.PATH.ONCE)
			assert.are.same(2, Fact.PATH.CONTINUOUS)
			assert.are.same(3, Fact.PATH.NOW)
		end)

		it("normalizes an unset mark to OFF and round-trips",
		function()
			local f = Fact(Fact.TYPES.VALUE)

			-- unset reads as OFF: an unmarked fact is
			-- indistinguishable from an explicitly off one
			assert.are.same(Fact.PATH.OFF, f:getPathNeeded())

			f:setPathNeeded(Fact.PATH.ONCE)
			assert.are.same(Fact.PATH.ONCE,
					f:getPathNeeded())
			f:setPathNeeded(Fact.PATH.CONTINUOUS)
			assert.are.same(Fact.PATH.CONTINUOUS,
					f:getPathNeeded())
			f:setPathNeeded(Fact.PATH.NOW)
			assert.are.same(Fact.PATH.NOW,
					f:getPathNeeded())
			f:setPathNeeded(Fact.PATH.OFF)
			assert.are.same(Fact.PATH.OFF,
					f:getPathNeeded())

			-- an invalid state is stored as OFF, never thrown
			f:setPathNeeded(99)
			assert.are.same(Fact.PATH.OFF, f:getPathNeeded())
		end)
	end)
end)
