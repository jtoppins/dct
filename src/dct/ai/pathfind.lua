-- SPDX-License-Identifier: LGPL-3.0

--- pathfind - threat-avoiding route geometry.
-- Computes a two-dimensional avoidance route around circular threat
-- obstacles with a tangent visibility graph, after Red Blob Games'
-- "Circular obstacle pathfinding", modified for DCS route waypoints.
-- The hugging arcs of the article are never emitted: consecutive
-- tangent points on a circle are joined by squared corners, the
-- intersection of their tangent lines, so the search cost is exactly
-- the polyline an AI flight will be commanded to fly and clearance
-- to the true (unexpanded) obstacle only improves. Overlapping threat
-- rings are the normal case: bitangent construction is domain
-- guarded, line-of-sight tests clamp the perpendicular foot into the
-- segment, and cusp paths are culled with direction-annotated nodes.
-- The search engine is the repo's generic A*,
-- `dcsext.algorithms.search_astar`, driven over lazily generated
-- edges; the start and goal points participate as degenerate
-- zero-radius circles, which also yields each circle's point-tangent
-- corner anchors. Rings containing the search start relax to
-- expensive terrain: the crossing is priced (a named constant per
-- meter of in-ring chord) instead of blocked, so a start inside a
-- threat ring paths out through it, verified against every ring it
-- is not already inside - while rings containing the goal stay
-- hard and a fully enclosed destination still yields nil. The
-- module is pure geometry - no DCS globals and no atmosphere
-- calls; ground speeds are a consumer concern.
-- @module dct.ai.pathfind

local class  = require("dcsext.class")
local vector = require("dcsext.vector")
local graph  = require("dcsext.containers.graph")
local astar  = require("dcsext.algorithms.search_astar")

--- Default nearest-N obstacle cap, sized to bound the O(N^2)
-- bitangent generation under degenerate threat spam; with realistic
-- campaign threat counts this never binds (the verified-output
-- escalation covers sizing errors).
local DEFAULT_CAP = 20

--- Default safety margin in meters (1.5 NM). Consumers pass their
-- own; generous margins also absorb the DCS AI's corner-cutting
-- toward the rounded obstacle.
local DEFAULT_MARGIN = 2778

--- Minimum segment length and minimum corner sub-segment length in
-- meters; shorter geometry is degenerate and rejected.
local LEN_EPS = 1e-6

--- Minimum |sin| between two tangent lines for a corner: as the
-- lines approach parallel their intersection runs to infinity
-- (the corner becomes a full-circle hug) and is rejected instead of
-- dividing by ~0.
local PARALLEL_EPS = 1e-6

--- Tolerance in meters for the tangent-distance comparisons: an edge
-- that is tangent to a circle by construction sits at exactly the
-- radius there and floating point must not flip it to a clip, while
-- an edge that dips into the circle is blocked well below the
-- tolerance.
local TANGENT_EPS = 1e-6

--- Price per meter flown inside a relaxed ring, in route-cost
--- meters. Rings containing the search start relax from hard
--- blockers to expensive terrain, so the cheapest way out toward
--- the goal wins: each in-threat meter prices as this many meters
--- of clear route - enough to prefer shorter exposure among
--- comparable routes, not enough to abandon the direct vector out.
local RELAXED_COST = 5

-- The visibility-graph class is defined below the module-local
-- helpers that drive it; forward-declared for `run_included`.
local SearchGraph

--- Rotation-state sign of a cross product: 1 counter-clockwise,
-- -1 clockwise.
local function rot(v)
	if v >= 0 then
		return 1
	end
	return -1
end

--- Distance from point `c` to the segment `a`-`b`, with the
-- perpendicular foot clamped into the segment (the clamped-u form
-- the article uses once circles may touch or overlap: a circle off
-- the segment's end can still cover the endpoint). Arguments are
-- normalized with the Vec2 constructor at this boundary, so plain
-- `{ x, y }` tables are accepted alongside Vec2 objects.
-- @param a segment start, table with x and y
-- @param b segment end, same form as `a`
-- @param c the point, same form as `a`
-- @return number distance in meters
local function segdist(a, b, c)
	a = vector.Vec2(a)
	b = vector.Vec2(b)
	c = vector.Vec2(c)
	local ab = b - a
	local len2 = vector.dot(ab, ab)
	local u = 0

	if len2 > LEN_EPS*LEN_EPS then
		u = vector.dot(c - a, ab)/len2
		if u < 0 then
			u = 0
		elseif u > 1 then
			u = 1
		end
	end

	return vector.distance(a + ab*u, c)
end

--- Would the segment from `a` to `b` clip the circle at `c` with
-- radius `r`? Tangency (distance exactly `r`) is not a clip.
-- @param a segment start, table with x and y
-- @param b segment end, same form as `a`
-- @param c circle center, same form as `a`
-- @param r circle radius
-- @return boolean true when the segment clips the circle
local function segblocked(a, b, c, r)
	return segdist(a, b, c) < r
end

--- Length of the intersection of the segment `a`-`b` with the
--- circle at `c` with radius `r`: the in-threat chord the
--- relaxed-ring pricing charges. Zero when the segment stays
--- clear of the circle; the interval is clamped into the segment
--- so an endpoint inside the circle pays only its portion.
-- @param a segment start, Vec2
-- @param b segment end, Vec2
-- @param c circle center, Vec2
-- @param r circle radius
-- @return number chord length in meters
local function chord(a, b, c, r)
	local d   = b - a
	local len2 = vector.dot(d, d)
	if len2 <= LEN_EPS*LEN_EPS then
		return 0
	end

	local f     = a - c
	local dotfd = vector.dot(f, d)
	local disc  = dotfd*dotfd - len2*(vector.dot(f, f) - r*r)
	if disc <= 0 then
		return 0
	end

	local sq = math.sqrt(disc)
	local t1 = (-dotfd - sq)/len2
	local t2 = (-dotfd + sq)/len2
	if t1 < 0 then
		t1 = 0
	end
	if t2 > 1 then
		t2 = 1
	end
	if t2 <= t1 then
		return 0
	end
	return (t2 - t1)*math.sqrt(len2)
end

--- Edge cost over the graph's circles: the segment's Euclidean
--- length plus the relaxed-ring price of the distance flown inside
--- rings the search start already sits in - the egress semantics.
--- Blocking circles never contribute here: an edge clipping one is
--- not emitted at all.
-- @param g the search graph
-- @param a segment start, Vec2
-- @param b segment end, Vec2
-- @return number the edge cost in cost-meters
local function legcost(g, a, b)
	local extra = 0

	for _, c in ipairs(g.circles) do
		if c.relaxed then
			extra = extra + RELAXED_COST*chord(a, b, c.c, c.r)
		end
	end
	return vector.distance(a, b) + extra
end

--- Common tangent lines between two circles, as tangent-point pairs.
-- Solved in line-normal form: a common tangent with unit normal `m`
-- touches A at `A - ra*m` and B at `B -+ rb*m` (plus for internal
-- bitangents, whose normals face opposite sides, minus for external
-- ones). The normal's component along the center line is fixed by
-- the radii, the perpendicular component is the square root, and its
-- domain guard is exactly the article's arccosine domain guard:
-- overlapping circles have no internal bitangents, an enclosed
-- circle no external ones.
-- @param A first circle center, Vec2
-- @param ra first circle radius
-- @param B second circle center, Vec2
-- @param rb second circle radius
-- @return array of records `{ pa, pb, kind }` with the tangent
--   points as Vec2 (`pa` on circle A, `pb` on circle B) and the
--   bitangent class as `kind`; for a zero-radius circle the internal
--   and external bitangents coincide pairwise (a point has exactly
--   two tangents to a circle)
local function bitangents(A, ra, B, rb)
	local diff = B - A
	local d = diff:magnitude()
	local out = {}

	if d <= LEN_EPS then
		return out
	end
	local e = diff / d
	local n = vector.Vec2.new(-e.y, e.x)

	-- internal bitangents: normals on opposite sides
	local ci = -(ra + rb)/d
	if ci >= -1 and ci <= 1 then
		local s = math.sqrt(1 - ci*ci)
		for _, sign in ipairs({1, -1}) do
			local m = e*ci + n*(sign*s)
			out[#out + 1] = {
				pa = A - ra*m,
				pb = B + rb*m,
				kind = "internal",
			}
		end
	end

	-- external bitangents: normals on the same side
	local ce = (rb - ra)/d
	if ce >= -1 and ce <= 1 then
		local s = math.sqrt(1 - ce*ce)
		for _, sign in ipairs({1, -1}) do
			local m = e*ce + n*(sign*s)
			out[#out + 1] = {
				pa = A - ra*m,
				pb = B - rb*m,
				kind = "external",
			}
		end
	end

	return out
end

--- Get or build the tangent-point record for one end of a bitangent
-- record. Bitangent records are per-graph, so the cache rides on the
-- record. A tangent point carries its departure direction along its
-- tangent line (toward its partner point) and its rotation
-- annotation `rho` - the rotation state (1 counter-clockwise, -1
-- clockwise) a path must hold to depart smoothly along the line, the
-- article's cusp-culling annotation.
-- @tparam table rec bitangent record `{ pa, pb, ca, cb, id }`
-- @param which which end, "pa" or "pb"
-- @param circles the graph's circle array, `{ c = Vec2, r = number }`
-- @treturn table the tangent-point record
local function tpoint(rec, which, circles)
	local key = which.."tp"
	local tp = rec[key]
	if tp ~= nil then
		return tp
	end

	local pos     = rec[which]
	local partner = rec[(which == "pa") and "pb" or "pa"]
	local circ    = (which == "pa") and rec.ca or rec.cb
	local c       = circles[circ].c
	local dir     = partner - pos
	local rhat    = pos - c
	local dirm    = dir / dir:magnitude()
	local rhatm   = rhat / rhat:magnitude()

	tp = {
		id   = rec.id*2 + ((which == "pb") and 1 or 0),
		rec  = rec,
		pt   = which,
		pos  = pos,
		circ = circ,
		rho  = rot(rhatm ^ dirm),
		dir  = dirm,
		rhat = rhatm,
	}
	rec[key] = tp
	return tp
end

--- Intersection of two tangent lines, the candidate corner point of
-- tangent points `tp` and `t2`. Nil when the lines are near-parallel
-- (their intersection runs to infinity - a full-circle hug) or X
-- coincides with `t2`; the vector from `tp` to X is returned alongside
-- for the caller's turn and length checks.
-- @tparam table tp tangent-point record
-- @tparam table t2 tangent-point record on the same circle
-- @treturn [optional] Vec2 the corner point X
-- @treturn [optional] Vec2 vector from `tp` to X
local function corner_point(tp, t2)
	local crossd = tp.dir ^ t2.dir
	if math.abs(crossd) <= PARALLEL_EPS then
		return nil
	end

	local t1 = ((t2.pos - tp.pos) ^ t2.dir) / crossd
	local x = tp.pos + tp.dir * t1
	if vector.distance(t2.pos, x) <= LEN_EPS then
		return nil
	end
	return x, x - tp.pos
end

--- Is the corner edge from `node` through corner point `x` to `t2`
-- flyable? Rejects the degenerate corner (X on the node's tangent
-- point), the cusped turn at the node's tangent point, and either
-- sub-segment clipping another circle.
-- @param g the search graph
-- @param node the directed tangent node the corner leaves from
-- @param x the corner point
-- @param seg the vector from the node's tangent point to `x`
-- @param t2 the other tangent-point record
-- @return boolean
local function corner_ok(g, node, x, seg, t2)
	local tp = node.tp

	if vector.dot(seg, seg) <= LEN_EPS*LEN_EPS or
	   rot(tp.rhat ^ seg) ~= node.sigma or
	   not g:_los(tp.pos, x, tp.circ) or
	   not g:_los(x, t2.pos, tp.circ) then
		return false
	end
	return true
end

--- Expand every obstacle by the safety margin (Minkowski addition: a
-- point route among expanded circles is flown by a vehicle of the
-- margin radius with clearance to spare) and rank the circles by
-- expanded surface distance to the start-goal segment, nearest
-- first. Rings the start already sits inside are marked relaxed:
-- they price as expensive terrain instead of blocking, so the
-- search can always leave (the egress semantics). A ring the start
-- is exactly tangent to is not relaxed - the point-tangent anchors
-- already land there.
-- @param startv start position, Vec2
-- @param goalv destination, Vec2
-- @param obstacles array of `{ position, radius }` threats
-- @param margin safety distance added to every radius, in meters
-- @treturn array of `{ c = Vec2, r = number, relaxed = bool }`
--   expanded circles
-- @treturn array of `{ idx, d }` ranked records
local function expand_rank(startv, goalv, obstacles, margin)
	local circles = {}
	local ranked  = {}

	for i, ob in ipairs(obstacles or {}) do
		local c = vector.Vec2(ob.position)
		local r = ob.radius + margin
		circles[i] = { c = c, r = r, }
		if vector.distance(startv, c) < r then
			circles[i].relaxed = true
		end
		ranked[i] = {
			idx = i,
			d = math.max(0, segdist(startv, goalv, c) - r),
		}
	end
	table.sort(ranked, function(a, b) return a.d < b.d end)
	return circles, ranked
end

--- Run the A* search over the currently included circles.
-- @param startv start position, Vec2
-- @param goalv destination, Vec2
-- @param circles the full expanded circle array
-- @param included set of included circle indices
-- @treturn array [optional] of route vertices, nil when no route
--   exists
local function run_included(startv, goalv, circles, included)
	local subset = {}

	for idx = 1, #circles do
		if included[idx] then
			subset[#subset + 1] = circles[idx]
		end
	end
	return SearchGraph(startv, goalv, subset):run()
end

--- Verify a polyline against every circle not in the included set
-- (the ones the search saw are respected by construction). Any
-- clipped circle is force-included so the caller reruns the search;
-- the escalation is monotone and terminates at the uncapped worst
-- case.
-- @param pts polyline points, tables with x and y
-- @param circles the full expanded circle array
-- @param included set of included circle indices, updated in place
-- @treturn boolean true when the polyline clears every excluded
--   circle
local function verify(pts, circles, included)
	local clean = true

	for i = 1, #pts - 1 do
		local a, b = pts[i], pts[i + 1]
		for idx = 1, #circles do
			if not included[idx] and
			   segblocked(a, b, circles[idx].c, circles[idx].r) then
				included[idx] = true
				clean = false
			end
		end
	end
	return clean
end

--- Compute an avoidance route from `start` to `goal`.
-- Threats are expanded by the safety margin, ranked by expanded
-- surface distance to the start-goal segment, and only the nearest
-- `cap` take part in the search; the found polyline is then verified
-- against every threat that was left out and any clipped threat is
-- force-included for a rerun. Rings containing the start relax to
-- expensive terrain - no caller flag, the start is the trigger - so
-- a start inside a threat ring paths out through it, priced per
-- in-ring meter, while every other ring keeps blocking. "No path"
-- remains a valid outcome: a fully enclosed destination yields nil,
-- not an error.
-- @param start start position, any table with x and y or x and z
-- @param goal destination, same forms as `start`
-- @param obstacles array of threats, each `{ position, radius }`
--   with a position table carrying x and z (or x and y) and a radius
--   in meters
-- @param opts [optional] `{ margin, cap }` overrides; `margin` is
--   the safety distance added to every obstacle radius (meters),
--   `cap` the nearest-N obstacle bound
-- @treturn array [optional] of vertices
--   `{ pos = Vec2, kind = kind }` from the start to the destination,
--   kinds "origin", "tangent", "corner" and "goal"; nil when no
--   route exists
local function route(start, goal, obstacles, opts)
	opts = opts or {}
	local margin = opts.margin or DEFAULT_MARGIN
	local cap    = opts.cap or DEFAULT_CAP
	local startv = vector.Vec2(start)
	local goalv  = vector.Vec2(goal)

	if vector.distance(startv, goalv) < LEN_EPS then
		return { { pos = startv, kind = "origin", },
			 { pos = goalv,  kind = "goal", }, }
	end

	local circles, ranked = expand_rank(startv, goalv, obstacles, margin)
	local included = {}
	for k = 1, math.min(cap, #ranked) do
		included[ranked[k].idx] = true
	end

	while true do
		local verts = run_included(startv, goalv, circles, included)
		if verts == nil then
			return nil
		end

		-- the vertex list already leads with the origin node
		local pts = {}
		for _, v in ipairs(verts) do
			pts[#pts + 1] = v.pos
		end
		if verify(pts, circles, included) then
			return verts
		end
	end
end

--- Per-search visibility-graph adapter driving
--- `dcsext.algorithms.search_astar`. Nodes are plain tables (their
--- identity is the A* bookkeeping key): `start`, `goal`, directed
--- tangent points (`tangent`), and squared corner points (`corner`).
--- Edges are `graph.Edge` instances whose cost is the polyline
--- length plus the relaxed-ring price of the distance flown inside
--- rings the start sits in, so the A* metric is exactly the route
--- the AI will be commanded to fly, in-threat meters included. Edge
--- generation is lazy inside `neighbors()`, with tangent-point and
--- corner caches keeping node identity stable across calls.
SearchGraph = class("SearchGraph")

--- Constructor.
-- @param start start position, Vec2
-- @param goal destination, Vec2
-- @param circles obstacle array, `{ c = Vec2, r = number }` with
--   radii already expanded by the safety margin
function SearchGraph:__init(start, goal, circles)
	self.start    = start
	self.goal     = goal
	self.circles  = circles
	self._btid    = 0
	self._pairs   = {}  -- [i][j] -> bitangent records of circles i, j
	self._points  = {}  -- [i] -> tangent-point records of circle i
	self._tn      = {}  -- [tpid][sigma] -> directed tangent node
	self._cn      = {}  -- [tpid1][tpid2] -> corner node
	self.startnode = { kind = "start", pos = start, }
	self.goalnode  = {
		kind = "goal",
		pos  = goal,
		found = function(gself, node)
			return node == gself
		end,
	}
end

--- Get or create the bitangent records between two included circles;
-- one record per common tangent line, ids assigned at creation.
-- Records whose tangent points coincide (tangent circles) are
-- skipped as degenerate.
-- @param i first circle index
-- @param j second circle index
-- @treturn array of bitangent records
function SearchGraph:_pair(i, j)
	local lo, hi = i, j
	if lo > hi then
		lo, hi = hi, lo
	end
	local row = self._pairs[lo]
	if row ~= nil and row[hi] ~= nil then
		return row[hi]
	end

	local ci = self.circles[lo]
	local cj = self.circles[hi]
	local recs = {}
	for _, bt in ipairs(bitangents(ci.c, ci.r, cj.c, cj.r)) do
		if vector.distance(bt.pa, bt.pb) > LEN_EPS then
			self._btid = self._btid + 1
			recs[#recs + 1] = {
				pa = bt.pa, pb = bt.pb,
				ca = lo,    cb = hi,
				id = self._btid,
			}
		end
	end
	self._pairs[lo] = self._pairs[lo] or {}
	self._pairs[lo][hi] = recs
	return recs
end

--- Degenerate marker records: the start and goal points join the
-- graph as zero-radius circles so each real circle also gains the
-- two point-tangent corner anchors facing them (without these a
-- lone circle would have no tangent points at all and could not be
-- rounded). Only the circle-side end of such a record becomes a
-- tangent point; the `line` field marks the record so the partner
-- edge back to the terminal point is never emitted.
-- @return a line record `{ pa, pb, ca, cb, id, line }`
function SearchGraph:_linerec(line, pvec, circ, oncirc)
	self._btid = self._btid + 1
	if line == "start" then
		-- pa is the start point itself, pb on circle `circ`
		return { pa = pvec, pb = oncirc, ca = 0, cb = circ,
			 id = self._btid, line = line, }
	end
	-- goal line: pa on circle `circ`, pb is the goal point
	return { pa = oncirc, pb = pvec, ca = circ, cb = 0,
		 id = self._btid, line = line, }
end

--- Add the start- and goal-facing point-tangent anchors of circle i
-- to `list`: the two tangent lines from the start point and the two
-- toward the goal. A point has exactly two tangents to a circle and
-- the internal and external bitangents of the degenerate zero-radius
-- pair coincide, so only the external records are used.
-- @param i circle index
-- @tparam table ci the circle record
-- @param list tangent-point list to append to
function SearchGraph:_linepoints(i, ci, list)
	for _, rec in ipairs(bitangents(self.start, 0, ci.c, ci.r)) do
		if rec.kind == "external" and
		   vector.distance(rec.pa, rec.pb) > LEN_EPS then
			list[#list + 1] = tpoint(self:_linerec("start",
				rec.pa, i, rec.pb), "pb", self.circles)
		end
	end
	for _, rec in ipairs(bitangents(ci.c, ci.r, self.goal, 0)) do
		if rec.kind == "external" and
		   vector.distance(rec.pa, rec.pb) > LEN_EPS then
			list[#list + 1] = tpoint(self:_linerec("goal",
				rec.pb, i, rec.pa), "pa", self.circles)
		end
	end
end

--- Get or build the tangent-point records of one circle: every
--- tangent point it shares with any other included circle, plus its
--- start- and goal-facing point-tangent anchors. Relaxed circles
--- carry none - the route crosses a ring the start sits inside
--- wherever the pricing prefers, and dogleg anchors on it would only
--- distort that - and blocking circles share no anchors with them.
-- @param i circle index
-- @treturn array of tangent-point records
function SearchGraph:_circlepoints(i)
	local list = self._points[i]
	if list ~= nil then
		return list
	end

	local ci = self.circles[i]
	list = {}
	if not ci.relaxed then
		for j, cj in ipairs(self.circles) do
			if j ~= i and not cj.relaxed then
				local lo, hi = i, j
				if lo > hi then
					lo, hi = hi, lo
				end
				for _, rec in ipairs(self:_pair(lo, hi)) do
					if i == lo then
						-- pa is on the lower-indexed
						-- circle
						list[#list + 1] =
							tpoint(rec, "pa", self.circles)
					else
						-- pb is on the higher-indexed
						-- circle
						list[#list + 1] =
							tpoint(rec, "pb", self.circles)
					end
				end
			end
		end
		self:_linepoints(i, ci, list)
	end
	self._points[i] = list
	return list
end

--- Get or create the directed tangent node for a tangent point under
-- rotation state `sigma`.
-- @tparam table tp tangent-point record
-- @param sigma rotation state, 1 or -1
-- @treturn table the directed tangent node
function SearchGraph:_tnode(tp, sigma)
	local bucket = self._tn[tp.id]
	if bucket == nil then
		bucket = {}
		self._tn[tp.id] = bucket
	end

	local n = bucket[sigma]
	if n == nil then
		n = { kind = "tangent", tp = tp, pos = tp.pos,
		      sigma = sigma, }
		bucket[sigma] = n
	end
	return n
end

--- Line of sight between two points against the included circles,
--- skipping the given circle indices and every relaxed circle: a
--- circle an edge is tangent to is excluded from its own edge's
--- check (the clamped distance sits exactly at the radius there),
--- and a relaxed ring is passable by construction (its crossing is
--- priced, not blocked).
-- @param a start point, table with x and y
-- @param b end point, same form as `a`
-- @param ex1 [optional] circle index to skip
-- @param ex2 [optional] second circle index to skip
-- @treturn boolean true when no included circle blocks the segment
function SearchGraph:_los(a, b, ex1, ex2)
	for i, c in ipairs(self.circles) do
		if i ~= ex1 and i ~= ex2 and not c.relaxed and
		   segblocked(a, b, c.c, c.r) then
			return false
		end
	end
	return true
end

--- Line of sight for an edge with one endpoint tangent to circle
--- `circ` (a start or goal leg touching one of its tangent points):
--- every other circle is checked strictly, while `circ` itself is
--- checked with a tolerance - the edge may be exactly tangent to it
--- by construction but must not dip inside. Relaxed circles never
--- block (priced, not blocking); `circ` itself is never relaxed, as
--- relaxed circles carry no tangent anchors.
-- @param a start point, table with x and y
-- @param b end point, same form as `a`
-- @param circ index of the circle the endpoint is tangent to
-- @treturn boolean true when the segment is flyable
function SearchGraph:_los_from(a, b, circ)
	for i, c in ipairs(self.circles) do
		if not c.relaxed then
			if i == circ then
				if segdist(a, b, c.c) < c.r - TANGENT_EPS then
					return false
				end
			elseif segblocked(a, b, c.c, c.r) then
				return false
			end
		end
	end
	return true
end

--- Neighbors of the start node: the destination when line of sight
-- is clear (the no-obstacle fast path, tried first by the A* ordering),
-- plus every reachable tangent point, landing on the directed node
-- matching the rotation state of the arrival.
-- @param node the start node
-- @treturn table neighbors keyed by node, values are `graph.Edge`
function SearchGraph:_neighbors_start(node)
	local out = {}

	if self:_los(node.pos, self.goal) then
		out[self.goalnode] =
			graph.Edge(legcost(self, node.pos, self.goal))
	end
	for i in ipairs(self.circles) do
		for _, tp in ipairs(self:_circlepoints(i)) do
			local d = tp.pos - node.pos
			local d2 = vector.dot(d, d)
			if d2 > LEN_EPS*LEN_EPS and
			   self:_los_from(node.pos, tp.pos, i) then
				local sigma = rot(tp.rhat ^ d)
				out[self:_tnode(tp, sigma)] =
					graph.Edge(legcost(self, node.pos,
							   tp.pos))
			end
		end
	end
	return out
end

--- Emit the squared-corner edge from one directed tangent node to
-- one other tangent point of the same circle into `out`, when valid:
-- the two tangent lines are extended to their intersection X and the
-- corner edge `T -> X -> T2` is emitted when the corner point is
-- well-formed, the turn at `T` matches the node's rotation state
-- (cusp culling), and both corner sub-segments have line of sight
-- against every other circle - this also catches X landing inside
-- another ring. The arrival rotation state at T2 is recorded on the
-- corner's exit node, culling cusped continuations there.
-- @param node the directed tangent node the corner leaves from
-- @param t2 the other tangent-point record on the same circle
-- @param out neighbor table to emit into
function SearchGraph:_corner(node, t2, out)
	local tp = node.tp
	local x, seg = corner_point(tp, t2)
	if x == nil or not corner_ok(self, node, x, seg, t2) then
		return
	end

	local bucket = self._cn[tp.id]
	if bucket == nil then
		bucket = {}
		self._cn[tp.id] = bucket
	end
	local cn = bucket[t2.id]
	if cn == nil then
		cn = { kind = "corner", pos = x,
		       to = self:_tnode(t2, rot(t2.rhat ^ (t2.pos - x))), }
		bucket[t2.id] = cn
	end
	out[cn] = graph.Edge(legcost(self, tp.pos, x))
end

--- Emit the squared-corner edges leaving one directed tangent node.
-- The replaced hugging arcs are never emitted: the corner polyline
-- stays tangent to (outside) the expanded circle, so clearance to
-- the true obstacle improves, and the A* cost is exactly the
-- polyline the AI will be commanded to fly.
-- @param node the directed tangent node the corners leave from
-- @param out neighbor table to emit into
function SearchGraph:_corners(node, out)
	local tp = node.tp

	for _, t2 in ipairs(self:_circlepoints(tp.circ)) do
		if t2.id ~= tp.id then
			self:_corner(node, t2, out)
		end
	end
end

--- Neighbors of a directed tangent node: the node's own bitangent
-- segment (only from the rotation state that departs smoothly along
-- its tangent line; the far end arrives in the opposite state),
-- squared corners around the node's circle, and the destination when
-- line of sight and the rotation state permit the turn.
-- @param node the directed tangent node
-- @treturn table neighbors keyed by node, values are `graph.Edge`
function SearchGraph:_neighbors_tangent(node)
	local tp  = node.tp
	local out = {}

	if node.sigma == tp.rho and tp.rec.line == nil then
		local q = tpoint(tp.rec,
				 (tp.pt == "pa") and "pb" or "pa",
				 self.circles)
		if self:_los(tp.pos, q.pos, tp.circ, q.circ) then
			out[self:_tnode(q, -q.rho)] =
				graph.Edge(legcost(self, tp.pos, q.pos))
		end
	end

	self:_corners(node, out)

	local togoal = self.goal - tp.pos
	local sigmadep = rot(tp.rhat ^ togoal)
	if sigmadep == node.sigma and
	   self:_los_from(tp.pos, self.goal, tp.circ) then
		out[self.goalnode] =
			graph.Edge(legcost(self, tp.pos, self.goal))
	end
	return out
end

--- Get the neighbors of a node (the `search_astar` graph interface).
-- @param node a node previously returned as a neighbor, or the
--   graph's start node
-- @treturn table [optional] neighbors keyed by node, values are
--   `graph.Edge`; nil for the terminal goal node
function SearchGraph:neighbors(node)
	if node.kind == "start" then
		return self:_neighbors_start(node)
	elseif node.kind == "tangent" then
		return self:_neighbors_tangent(node)
	elseif node.kind == "corner" then
		return { [node.to] =
			graph.Edge(legcost(self, node.pos, node.to.pos)), }
	end
	return nil
end

--- Admissible A* heuristic: straight-line distance to the
--- destination; every edge cost is at least the Euclidean segment
--- length (the relaxed-ring price only adds), so the estimate never
--- overestimates.
-- @treturn function heuristic over nodes
function SearchGraph:heuristic()
	local goal = self.goal
	return function(node)
		return vector.distance(node.pos, goal)
	end
end

--- Run the A* search and recover the route vertices. The returned
-- queue includes the start node (the search's root sentinel), which
-- becomes the route's "origin" vertex.
-- @treturn array [optional] of vertices `{ pos = Vec2, kind = kind }`
--   from the start to the destination, kinds "origin", "tangent",
--   "corner" and "goal"; nil when no route exists
function SearchGraph:run()
	local path = astar(self, self.startnode, self.goalnode,
			   self:heuristic())
	local verts = {}

	for _, node in path:iterate() do
		local kind = node.kind
		if kind == "start" then
			kind = "origin"
		end
		verts[#verts + 1] = { pos = node.pos, kind = kind, }
	end
	if #verts == 0 then
		return nil
	end
	return verts
end

local _t = {}

--- Compute an avoidance route; see the function definition.
-- @within dct.ai.pathfind
_t.route = route

--- Common tangent lines between two circles; see the function
-- definition.
-- @within dct.ai.pathfind
_t.bitangents = bitangents

--- Clamped point-to-segment distance; see the function definition.
-- @within dct.ai.pathfind
_t.segdist = segdist

--- The per-search visibility-graph adapter; see the class definition.
-- @within dct.ai.pathfind
_t.SearchGraph = SearchGraph

return _t
