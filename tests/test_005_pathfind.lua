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

		it("expands obstacles by the safety margin", function()
			-- margin 1.5 on r=2: expanded ring 3.5, corner at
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

		it("yields no path for an enclosed destination", function()
			local r = pathfind.route({x=-30, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 15)}, {margin = 0})
			assert.is_true(r == nil)
		end)

		it("relaxes rings containing the search start", function()
			-- the start's rings price as expensive terrain
			-- instead of blocking: the direct vector out wins,
			-- one leg crossing the ring - no anchors on it,
			-- no detour fabricated
			local r = pathfind.route({x=0, y=0, z=0},
						 {x=10, y=0, z=0},
						 {ob(0, 0, 5)}, {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_equal(2, #r)
			assert.is_equal(0, r[1].pos.x)
			assert.is_equal(10, r[2].pos.x)
		end)

		it("keeps blocking rings hard from an in-ring start", function()
			-- rings the start is NOT inside still block: the
			-- route crosses the relaxed ring, priced, and
			-- detours the blocking one
			local obs = { ob(0, 0, 5), ob(9, 0, 1.5), }
			local r = pathfind.route({x=0, y=0, z=0},
						 {x=18, y=0, z=0}, obs,
						 {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_true(clearance(r, {obs[2]}, 0) > -1e-6)
		end)

		it("drops blocked corners and reroutes", function()
			-- a small ring sits exactly on the upper corner X of
			-- the single-circle geometry, blocking the corner
			-- sub-segments; the lower mirror must be routed
			-- instead
			local obs = { ob(0, 0, 2), ob(0, 2.04124, 0.2), }
			local r = pathfind.route({x=-10, y=0, z=0},
						 {x=10, y=0, z=0}, obs,
						 {margin = 0})
			assert.is_true(r ~= nil)
			assert.is_true(math.abs(routelen(r) - 20.41241) <
				TOL)
			assert.is_true(clearance(r, obs, 0) > -1e-6)
		end)

		it("ranks obstacles and honors the cap", function()
			-- A at (0,2) r=2, margin 2: expanded ring 4 covers
			-- the start-goal segment (surface distance 0); with
			-- cap 1 only A is searched and the shorter lower
			-- detour wins at 40.20358
			local r = pathfind.route({x=-20, y=0, z=0},
						 {x=20, y=0, z=0},
						 {ob(0, 2, 2)},
						 {margin = 2, cap = 1})
			assert.is_true(r ~= nil)
			assert.is_true(math.abs(routelen(r) - 40.20358) <
				2*TOL)
			assert.is_true(clearance(r, {ob(0, 2, 2)}, 2) >
				-1e-6)
		end)

		it("force-includes a capped-out clipping threat", function()
			-- B at (0,-4) r=1 (expanded 2) sits just under the
			-- lower detour's corner X = (0,-2.02); with cap 1 it
			-- is excluded from the search, the found route clips
			-- it, and the verified-output escalation must
			-- include it and rerun. The returned route clears
			-- both rings and is no longer the clipped detour.
			local obs = { ob(0, 2, 2), ob(0, -4, 1), }
			local r = pathfind.route({x=-20, y=0, z=0},
						 {x=20, y=0, z=0}, obs,
						 {margin = 2, cap = 1})
			assert.is_true(r ~= nil)
			assert.is_true(routelen(r) > 40.5)
			assert.is_true(routelen(r) < 60)
			assert.is_true(clearance(r, obs, 2) > -1e-3)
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

	describe("SearchGraph", function()
		it("caches nodes across neighbors calls", function()
			local g = pathfind.SearchGraph(
				vector.Vec2.new(-10, 0),
				vector.Vec2.new(10, 0),
				{ { c = vector.Vec2.new(0, 0), r = 2, }, })
			local n1 = g:neighbors(g.startnode)
			local n2 = g:neighbors(g.startnode)
			assert.is_true(samekeys(n1, n2))

			-- start is inside no ring and the direct line clips
			-- the circle: the goal-facing anchors are not
			-- reachable from the start (their approach segments
			-- clip the circle), so exactly the two start-facing
			-- point-tangent anchors, no goal edge
			local count = 0
			for node in pairs(n1) do
				count = count + 1
				assert.are.same("tangent", node.kind)
				local m1 = g:neighbors(node)
				local m2 = g:neighbors(node)
				assert.is_true(samekeys(m1, m2))
			end
			assert.are.same(2, count)
		end)

		it("wires corners to their exit node", function()
			local g = pathfind.SearchGraph(
				vector.Vec2.new(-10, 0),
				vector.Vec2.new(10, 0),
				{ { c = vector.Vec2.new(0, 0), r = 2, }, })
			local found
			for node in pairs(g:neighbors(g.startnode)) do
				for n2 in pairs(g:neighbors(node)) do
					if n2.kind == "corner" then
						found = n2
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
end)
