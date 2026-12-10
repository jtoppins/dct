-- SPDX-License-Identifier: LGPL-3.0

--- pathfind - threat-avoiding route geometry.
-- Computes a two-dimensional avoidance route around circular threat
-- obstacles with a tangent visibility graph, after Red Blob Games'
-- "Circular obstacle pathfinding", modified for DCS route waypoints.
-- The hugging arcs of the article are never emitted: consecutive
-- tangent points on a circle are joined by squared corners, the
-- intersection of their tangent lines, so the search cost is exactly
-- the polyline an AI flight will be commanded to fly. Overlapping
-- threat rings are the normal case: bitangent construction is domain
-- guarded and cusp paths are culled with direction-annotated nodes.
--
-- Every threat ring is difficult terrain, never a blocker: crossing
-- one is priced (THREAT_COST per meter of in-ring chord) instead of
-- forbidden, so a route always exists - a start or destination
-- inside a ring is reachable, just priced for its exposure. There is
-- no line-of-sight blocking left to police (nothing blocks), which
-- is also why the verified-output escalation and the nearest-N cap
-- are gone: the direct start-goal edge alone guarantees a route, and
-- the threat count is bounded by what the caller composes onto the
-- agent rather than by the geometry.
--
-- Threats whose buffered rings touch are clustered into one
-- enclosing circle, and the two circle sets do different jobs:
-- cluster circles generate the graph's anchors (one detour around a
-- blob instead of weaving between its members, the smallest graph),
-- while member circles price every edge - a synthetic cluster
-- circle never invents risk over ground it swallowed, so an
-- uncovered gap is crossed on a straight line for free. Per search
-- only the `pathanchors` circles nearest the start-goal segment
-- generate anchors (default 5, ranked by expanded-surface distance
-- with lattice index breaking ties), which bounds the graph
-- however many circles the agent carries: an excluded circle costs
-- detour options, never correctness, because every circle still
-- prices every edge that crosses it. The buffer is the caller's
-- per-agent clearance (the agent's own circle), applied to
-- true-radius obstacles here, so the input obstacle set stays
-- agent-independent.
--
-- The terminal-independent geometry of that set - buffered members,
-- cluster topology, and the lazily built bitangent, tangent-point
-- and directed-node records - caches in a lattice keyed by the
-- same threat set and margin (`lattice`), so one threat-set change
-- rebuilds once and every later search over it shares the records;
-- only the per-search anchor fallback, the start and goal tangents
-- and the walk itself are recomputed.
--
-- The search engine is the repo's generic A*,
-- `dcsext.algorithms.search_astar`, driven over lazily generated
-- edges; the start and goal points participate as degenerate
-- zero-radius circles, which also yields each circle's point-tangent
-- corner anchors. The module is pure geometry - no DCS globals and
-- no atmosphere calls; ground speeds are a consumer concern.
-- @module dct.ai.pathfind

local class  = require("dcsext.class")
local vector = require("dcsext.vector")
local graph  = require("dcsext.containers.graph")
local astar  = require("dcsext.algorithms.search_astar")

--- Default safety margin in meters (1.5 NM) - the caller's default
-- agent buffer, the radius of the agent's own circle. Consumers
-- pass their own per-agent value; generous buffers also absorb the
-- DCS AI's corner-cutting toward the rounded obstacle.
local DEFAULT_MARGIN = 2778

--- Default anchor-set bound: only the K circles nearest the
-- search's start-goal segment generate anchors (see `anchors`).
-- Purely a performance knob - it never blocks and never changes
-- edge pricing.
local DEFAULT_ANCHORS = 5

--- Minimum segment length and minimum corner sub-segment length in
-- meters; shorter geometry is degenerate and rejected.
local LEN_EPS = 1e-6

--- Minimum |sin| between two tangent lines for a corner: as the
-- lines approach parallel their intersection runs to infinity
-- (the corner becomes a full-circle hug) and is rejected instead of
-- dividing by ~0.
local PARALLEL_EPS = 1e-6

--- Price per meter flown inside a threat ring, in route-cost
--- meters. Every ring is difficult terrain, so this is the whole
--- risk trade: each in-threat meter prices as this many meters of
--- clear route - enough to prefer shorter exposure among
--- comparable routes, not enough to abandon the direct vector
--- through a small ring.
local THREAT_COST = 5

-- Sign pairs walked by the bitangent solver: each tangent class
-- (internal, external) emits one normal per sign, in this order.
local TANGENT_SIGNS = { 1, -1, }

-- The visibility-graph class is defined below the module-local
-- helpers that drive it; forward-declared for `route`.
local SearchGraph

--- Rotation-state sign of a cross product: 1 counter-clockwise,
-- -1 clockwise.
local function rot(v)
	if v >= 0 then
		return 1
	end
	return -1
end

--- Distance between two points: the dcsext `vector.distance`
-- computation (`magnitude(b - a)`) transcribed onto raw `x`/`y`
-- fields, so the per-pair and per-node hot loops perform no Vec2
-- operations and allocate nothing.
-- @param a first point, table with x and y
-- @param b second point, same form as `a`
-- @return number distance in meters
local function ptdist(a, b)
	local dx = b.x - a.x
	local dy = b.y - a.y
	return math.sqrt(dx*dx + dy*dy)
end

local function _v2x(v)
	return (v and v.x) or 0
end

local function _v2y(v)
	if v and v.z then return v.z end
	return (v and v.y) or 0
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
	local ax = _v2x(a); local ay = _v2y(a)
	local bx = _v2x(b); local by = _v2y(b)
	local cx = _v2x(c); local cy = _v2y(c)

	local abx = bx - ax
	local aby = by - ay
	local len2 = abx*abx + aby*aby
	local u = 0

	if len2 > LEN_EPS*LEN_EPS then
		local cax = cx - ax
		local cay = cy - ay
		u = (cax*abx + cay*aby)/len2
		if u < 0 then
			u = 0
		elseif u > 1 then
			u = 1
		end
	end

	local px = ax + abx*u
	local py = ay + aby*u
	local ddx = px - cx
	local ddy = py - cy
	return math.sqrt(ddx*ddx + ddy*ddy)
end

--- Core of `chord` over an already-differentiated segment: the
--- segment delta `dx`, `dy` and its squared length `len2` are
--- computed once by the caller and shared by every member circle
--- priced against the same segment. The clamped-interval formula
--- is `chord`'s, evaluated on raw `x`/`y` fields so the
--- per-member walk performs no Vec2 operations.
-- @param a segment start, table with x and y
-- @param dx segment delta x, meters
-- @param dy segment delta y, meters
-- @param len2 squared segment length
-- @param c circle center, table with x and y
-- @param r circle radius
-- @return number chord length in meters
local function chord_seg(a, dx, dy, len2, c, r)
	if len2 <= LEN_EPS*LEN_EPS then
		return 0
	end

	local fx    = a.x - c.x
	local fy    = a.y - c.y
	local dotfd = fx*dx + fy*dy
	local disc  = dotfd*dotfd - len2*(fx*fx + fy*fy - r*r)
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

--- Length of the intersection of the segment `a`-`b` with the
--- circle at `c` with radius `r`: the in-threat chord the
--- threat pricing charges. Zero when the segment stays
--- clear of the circle; the interval is clamped into the segment
--- so an endpoint inside the circle pays only its portion.
-- @param a segment start, Vec2
-- @param b segment end, Vec2
-- @param c circle center, Vec2
-- @param r circle radius
-- @return number chord length in meters
local function chord(a, b, c, r)
	local dx = b.x - a.x
	local dy = b.y - a.y
	return chord_seg(a, dx, dy, dx*dx + dy*dy, c, r)
end

--- Edge cost over the graph's member circles: the segment's
--- Euclidean length plus the threat price of the distance flown
--- inside real (buffered) threat rings. Cluster circles contribute
--- nothing here - they only place anchors - so the price always
--- reflects the threats the route actually crosses.
-- @param g the search graph
-- @param a segment start, Vec2
-- @param b segment end, Vec2
-- @param dx [optional] precomputed segment delta x; recomputed
--   from `a` and `b` when omitted
-- @param dy [optional] precomputed segment delta y; recomputed
--   from `a` and `b` when omitted
-- @return number the edge cost in cost-meters
local function legcost(g, a, b, dx, dy)
	local extra = 0
	if dx == nil then
		dx = b.x - a.x
		dy = b.y - a.y
	end
	local len2 = dx*dx + dy*dy

	for _, c in ipairs(g.members) do
		extra = extra + THREAT_COST*
			chord_seg(a, dx, dy, len2, c.c, c.r)
	end
	return math.sqrt(len2) + extra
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
	local dx = B.x - A.x
	local dy = B.y - A.y
	local d = math.sqrt(dx*dx + dy*dy)
	local out = {}

	if d <= LEN_EPS then
		return out
	end
	local ex = dx / d
	local ey = dy / d
	local nx = -ey
	local ny = ex

	-- internal bitangents: normals on opposite sides
	local ci = -(ra + rb)/d
	if ci >= -1 and ci <= 1 then
		local s = math.sqrt(1 - ci*ci)
		for _, sign in ipairs(TANGENT_SIGNS) do
			local mx = ex*ci + nx*(sign*s)
			local my = ey*ci + ny*(sign*s)
			local pax = A.x - ra*mx
			local pay = A.y - ra*my
			local pbx = B.x + rb*mx
			local pby = B.y + rb*my
			out[#out + 1] = {
				pa = vector.Vec2.new(pax, pay),
				pb = vector.Vec2.new(pbx, pby),
				kind = "internal",
			}
		end
	end

	-- external bitangents: normals on the same side
	local ce = (rb - ra)/d
	if ce >= -1 and ce <= 1 then
		local s = math.sqrt(1 - ce*ce)
		for _, sign in ipairs(TANGENT_SIGNS) do
			local mx = ex*ce + nx*(sign*s)
			local my = ey*ce + ny*(sign*s)
			local pax = A.x - ra*mx
			local pay = A.y - ra*my
			local pbx = B.x - rb*mx
			local pby = B.y - rb*my
			out[#out + 1] = {
				pa = vector.Vec2.new(pax, pay),
				pb = vector.Vec2.new(pbx, pby),
				kind = "external",
			}
		end
	end

	return out
end

--- Get or build the tangent-point record for one end of a bitangent
-- record. Bitangent records live on the lattice, so the cache rides
-- on the record and every search over it shares the point. A tangent
-- point carries its departure direction along its
-- tangent line (toward its partner point) and its rotation
-- annotation `rho` - the rotation state (1 counter-clockwise, -1
-- clockwise) a path must hold to depart smoothly along the line, the
-- article's cusp-culling annotation. Both directions are stored as
-- raw unit-vector components (`dirx`/`diry` toward the partner
-- point, `rhatx`/`rhaty` from the circle center to the tangent
-- point) rather than Vec2s: the hot loops read them as scalars.
-- @tparam table rec bitangent record `{ pa, pb, ca, cb, id }`
-- @param which which end, "pa" or "pb"
-- @param circles the lattice's circle index space, the record's
--   `ca`/`cb` indexes into it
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
	local dirx    = partner.x - pos.x
	local diry    = partner.y - pos.y
	local rhatx   = pos.x - c.x
	local rhaty   = pos.y - c.y
	local dirmag  = math.sqrt(dirx*dirx + diry*diry)
	local rhatmag = math.sqrt(rhatx*rhatx + rhaty*rhaty)
	local dirmx   = dirx / dirmag
	local dirmy   = diry / dirmag
	local rhatmx  = rhatx / rhatmag
	local rhatmy  = rhaty / rhatmag

	tp = {
		id    = rec.id*2 + ((which == "pb") and 1 or 0),
		rec   = rec,
		pt    = which,
		pos   = pos,
		circ  = circ,
		rho   = rot(rhatmx*dirmy - rhatmy*dirmx),
		dirx  = dirmx,
		diry  = dirmy,
		rhatx = rhatmx,
		rhaty = rhatmy,
	}
	rec[key] = tp
	return tp
end

--- Intersection of two tangent lines, the candidate corner point of
-- tangent points `tp` and `t2`. Nil when the lines are near-parallel
-- (their intersection runs to infinity - a full-circle hug) or X
-- coincides with `t2`; the components of the vector from `tp` to X
-- are returned alongside for the caller's turn and length checks.
-- @tparam table tp tangent-point record
-- @tparam table t2 tangent-point record on the same circle
-- @treturn [optional] Vec2 the corner point X
-- @treturn [optional] number x component of the vector from `tp` to X
-- @treturn [optional] number y component of the vector from `tp` to X
local function corner_point(tp, t2)
	local crossd = tp.dirx * t2.diry - tp.diry * t2.dirx
	if math.abs(crossd) <= PARALLEL_EPS then
		return nil
	end

	local dx = t2.pos.x - tp.pos.x
	local dy = t2.pos.y - tp.pos.y
	local t1 = (dx * t2.diry - dy * t2.dirx) / crossd
	local xx = tp.pos.x + tp.dirx * t1
	local yy = tp.pos.y + tp.diry * t1
	local ex = xx - t2.pos.x
	local ey = yy - t2.pos.y
	if math.sqrt(ex*ex + ey*ey) <= LEN_EPS then
		return nil
	end
	return vector.Vec2.new(xx, yy),
		xx - tp.pos.x, yy - tp.pos.y
end

--- Is the corner edge leaving `node` toward `x` well formed?
-- Rejects the degenerate corner (X on the node's tangent point) and
-- the cusped turn at the node's tangent point. Nothing about other
-- rings: a corner dipping into one is legal terrain and its
-- sub-segments pay the threat price like any edge.
-- @param node the directed tangent node the corner leaves from
-- @param segx x component of the vector from the node's tangent
--   point to X
-- @param segy y component of the vector from the node's tangent
--   point to X
-- @return boolean
local function corner_ok(node, segx, segy)
	local tp = node.tp

	if segx*segx + segy*segy <= LEN_EPS*LEN_EPS or
	   rot(tp.rhatx * segy - tp.rhaty * segx) ~= node.sigma then
		return false
	end
	return true
end

--- Expand every obstacle by the agent's buffer (Minkowski
-- addition: a point route among expanded circles is flown by a
-- vehicle of the buffer radius with clearance to spare). The input
-- is true-radius threats, so the only caller-dependent term is
-- `margin` - the member set itself is agent-independent, so the
-- lattice shares one build of it across searches (see `lattice`).
-- @param obstacles array of `{ position, radius }` threats
-- @param margin the agent's buffer in meters
-- @treturn array of `{ c = Vec2, r = number }` buffered members
local function expand(obstacles, margin)
	local members = {}

	for i, ob in ipairs(obstacles or {}) do
		members[i] = {
			c = vector.Vec2(ob.position),
			r = ob.radius + margin,
		}
	end
	return members
end

--- Connected components of the "rings touch" relation over the
-- buffered members: single linkage, so a chain of threats merges
-- transitively. Union-find with path halving; the returned order is
-- the first-member order of each component, which keeps the cluster
-- array - and the route it yields - deterministic.
-- @tparam array members buffered `{ c = Vec2, r = number }` circles
-- @treturn table root -> array of member circles
-- @treturn array component roots in first-member order
local function components(members)
	local n = #members
	local comp = {}
	for i = 1, n do
		comp[i] = i
	end
	local function find(i)
		while comp[i] ~= i do
			comp[i] = comp[comp[i]]
			i = comp[i]
		end
		return i
	end
	for i = 1, n do
		for j = i + 1, n do
			local a, b = members[i], members[j]
			if vector.distance(a.c, b.c) <= a.r + b.r + LEN_EPS then
				local ra, rb = find(i), find(j)
				if ra ~= rb then
					comp[ra] = rb
				end
			end
		end
	end

	local groups = {}
	local order  = {}
	for i = 1, n do
		local root = find(i)
		local g = groups[root]
		if g == nil then
			g = {}
			groups[root] = g
			order[#order + 1] = root
		end
		g[#g + 1] = members[i]
	end
	return groups, order
end

--- The enclosing circle of one component: centered on the two
-- farthest member centers (exact for a lone threat or a pair) with
-- the radius grown to enclose every member, so every anchor the
-- graph derives from it sits outside the group's real rings.
-- @tparam array g the component's member circles
-- @treturn table `{ c = Vec2, r = number }`
local function enclosing(g)
	local pa, pb = g[1].c, g[1].c
	local bestd = 0
	for i = 1, #g do
		for j = i + 1, #g do
			local d = vector.distance(g[i].c, g[j].c)
			if d > bestd then
				bestd = d
				pa, pb = g[i].c, g[j].c
			end
		end
	end

	local c = (pa + pb) * 0.5
	local r = 0
	for i = 1, #g do
		r = math.max(r, vector.distance(c, g[i].c) + g[i].r)
	end
	return { c = c, r = r, }
end

--- Build a directed tangent node for one tangent point under one
-- rotation state: the immutable record shape shared by the lattice
-- bank (lattice pair records) and the per-search bank (line
-- records).
-- @tparam table tp tangent-point record
-- @param sigma rotation state, 1 or -1
-- @treturn table the directed tangent node
local function mktangent(tp, sigma)
	return { kind = "tangent", tp = tp, pos = tp.pos, sigma = sigma, }
end

--- The terminal-independent threat lattice: one build per threat
-- set and margin, shared by every search over it. Holds the
-- buffered members, the cluster topology (each group's enclosing
-- envelope plus its members - the topology depends on no
-- terminal), and the lazily built record caches: bitangent pairs
-- keyed by lattice index (both envelopes and members carry a
-- lattice index, so the same records serve either anchor set),
-- their tangent-point records, and the directed tangent and corner
-- node tables A* keys its external bookkeeping against. Pair
-- records build on first touch only, so circles no search anchors
-- never pay for their pairs. Record ids come from this lattice's
-- counter - line records ride it too - so every cached key stays
-- stable and collision-free across searches.
local Lattice = class("Lattice")

--- Constructor. Assigns every circle its lattice index, the key
-- all cached records are built under.
-- @tparam array circles the index space: the buffered members
--   followed by the cluster envelopes
-- @tparam array clusters the cluster topology in first-member
--   order, one `{ env, members }` record per group; empty for a
--   plain circle set
-- @param members [optional] the priced member circles
-- @param margin [optional] the buffer the members were expanded
--   with; the lattice's authoritative margin
function Lattice:__init(circles, clusters, members, margin)
	self.circles  = circles
	self.clusters = clusters or {}
	self.members  = members
	self.margin   = margin
	self._btid    = 0
	self._pairs   = {}  -- [lo][hi] -> bitangent records of lo, hi
	self._tn      = {}  -- [tpid][sigma] -> directed tangent node
	self._cn      = {}  -- [tpid1][tpid2] -> corner node
	for i, c in ipairs(circles) do
		c._li = i
	end
end

--- Allocate the next record id from this lattice's counter; pair
-- records and the per-search line records draw from it alike, so
-- no cached table keyed by id can collide across the two.
-- @treturn number the fresh record id
function Lattice:_nextid()
	self._btid = self._btid + 1
	return self._btid
end

--- Get or build the bitangent records between two lattice circles;
-- one record per common tangent line, ids assigned at creation
-- order - a warm lattice keeps the ids its first search gave it.
-- Records whose tangent points coincide (tangent circles) are
-- skipped as degenerate.
-- @param i first circle lattice index
-- @param j second circle lattice index
-- @treturn array of bitangent records
function Lattice:pair(i, j)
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
		if ptdist(bt.pa, bt.pb) > LEN_EPS then
			recs[#recs + 1] = {
				pa = bt.pa, pb = bt.pb,
				ca = lo,    cb = hi,
				id = self:_nextid(),
			}
		end
	end
	self._pairs[lo] = self._pairs[lo] or {}
	self._pairs[lo][hi] = recs
	return recs
end

--- Get or create the directed tangent node for a lattice tangent
-- point under rotation state `sigma`; immutable, so the node is
-- identity-stable across every search over the lattice.
-- @tparam table tp tangent-point record of a lattice pair
-- @param sigma rotation state, 1 or -1
-- @treturn table the directed tangent node
function Lattice:tnode(tp, sigma)
	local bucket = self._tn[tp.id]
	if bucket == nil then
		bucket = {}
		self._tn[tp.id] = bucket
	end

	local n = bucket[sigma]
	if n == nil then
		n = mktangent(tp, sigma)
		bucket[sigma] = n
	end
	return n
end

--- Build the terminal-independent lattice for one threat set and
-- buffer: expand the obstacles, cluster the buffered members into
-- enclosing envelopes, and index every circle (members first,
-- envelopes after) so either anchor set shares the record caches.
-- The cluster topology is fixed here; which circles act as anchors
-- for a given terminal pair is decided per search by `anchors`.
-- @param obstacles array of `{ position, radius }` threats
-- @param margin the agent's buffer in meters
-- @treturn table the lattice
local function build_lattice(obstacles, margin)
	local members = expand(obstacles, margin)
	local circles = {}
	for i, m in ipairs(members) do
		circles[i] = m
	end
	local groups, order = components(members)
	local clusters = {}

	for _, root in ipairs(order) do
		local g = groups[root]
		circles[#circles + 1] = enclosing(g)
		clusters[#clusters + 1] = {
			env     = circles[#circles],
			members = g,
		}
	end
	return Lattice(circles, clusters, members, margin)
end

--- Bound an anchor candidate set to the `k` circles nearest the
-- search's start-goal segment: rank by expanded-surface distance -
-- the distance from the segment to the ring's buffered surface,
-- zero for a ring the segment passes through - with the lattice
-- index breaking distance ties, so the bound is deterministic even
-- in the degenerate case where every on-line ring ranks zero. The
-- retained circles keep their selection order, so a set already
-- within the bound is returned untouched.
-- @tparam array candidates the anchor candidates, `{ c = Vec2,
--   r = number }` circles carrying a lattice index
-- @param startv search start, Vec2
-- @param goalv destination, Vec2
-- @param k the anchor-set bound
-- @treturn array the retained anchor circles
local function bound(candidates, startv, goalv, k)
	local ranked = {}

	for _, c in ipairs(candidates) do
		ranked[#ranked + 1] = {
			c  = c,
			d  = math.max(0, segdist(startv, goalv, c.c)
				      - c.r),
			li = c._li,
		}
	end
	table.sort(ranked, function(a, b)
		if a.d ~= b.d then
			return a.d < b.d
		end
		return a.li < b.li
	end)

	local keep = {}
	for j = 1, k do
		keep[ranked[j].c] = true
	end
	local out = {}
	for _, c in ipairs(candidates) do
		if keep[c] then
			out[#out + 1] = c
		end
	end
	return out
end

--- Per-search anchor selection: one containment test per cluster,
-- the only terminal-dependent step of the clustering. A group
-- whose envelope contains the search start or the destination
-- contributes its members as anchor circles instead of the
-- envelope: a point inside a circle has no tangents, so an
-- envelope swallowing a terminal would carry no anchors at all and
-- degrade the search to the straight line, priced through
-- everything. The members stay outside the terminal in the case
-- that matters (the terminal sits in the swallowed gap), which
-- restores their start/goal-facing anchors - and pricing was on
-- them all along. The decision is taken fresh for every search, so
-- a cached lattice never freezes one terminal's fallback onto
-- another's.
--
-- Of the selected circles only the `k` nearest the start-goal
-- segment generate anchors (see `bound`), so the bound is
-- per-search performance only: an excluded circle still prices
-- every edge crossing it (`legcost`), so it costs detour options,
-- not correctness, and nothing is ever blocked or force-included.
-- @tparam table lat the lattice
-- @param startv search start, Vec2
-- @param goalv destination, Vec2
-- @param k [optional] anchor-set bound; defaults to the module
--   default
-- @treturn array of `{ c = Vec2, r = number }` anchor circles
local function anchors(lat, startv, goalv, k)
	local out = {}

	for _, cl in ipairs(lat.clusters) do
		local clenv = cl.env
		local a = vector.distance(clenv.c, startv) < clenv.r
		local b = vector.distance(clenv.c, goalv) < clenv.r
		if a or b then
			for i = 1, #cl.members do
				out[#out + 1] = cl.members[i]
			end
		else
			out[#out + 1] = clenv
		end
	end

	k = k or DEFAULT_ANCHORS
	if #out > k then
		return bound(out, startv, goalv, k)
	end
	return out
end

--- Sum of the in-threat chord meters a polyline flies: the route's
-- risk, in meters of buffered-ring penetration. A* cost minus the
-- polyline's length is exactly THREAT_COST times this, since every
-- edge price is its length plus the same chord term. Takes the
-- true-radius obstacles and the agent's buffer - the same input
-- contract as `route` - so a caller that splices routes (the
-- sensor's rejoin) prices a stored polyline without rebuilding the
-- member set by hand. Points are normalized with the Vec2
-- constructor at this boundary, so plain `{ x, y }` tables and
-- Vec3 route points (altitude in y, horizontal in z) are accepted
-- alongside Vec2 objects.
-- @tparam array pts polyline points, Vec2 or Vec3-like
-- @param obstacles true-radius `{ position, radius }` threats
-- @param margin [optional] the agent's buffer in meters; defaults
--   to the module default, matching `route`
-- @return number penetration in meters
local function penalty(pts, obstacles, margin)
	local members = expand(obstacles, margin or DEFAULT_MARGIN)
	local total = 0

	for i = 1, #pts - 1 do
		local a = vector.Vec2(pts[i])
		local b = vector.Vec2(pts[i + 1])
		for _, m in ipairs(members) do
			total = total + chord(a, b, m.c, m.r)
		end
	end
	return total
end

--- Compute an avoidance route from `start` to `goal`.
-- Threats enter at true radius and are buffered by the caller's
-- agent buffer (`opts.margin`); the buffered rings are clustered
-- into enclosing circles for the graph's anchors and priced as
-- members. Nothing blocks: the direct start-goal edge is
-- unconditional, so a route always exists - an enclosed
-- destination or a start inside a ring is reachable, priced for
-- its exposure rather than refused. The terminal-independent
-- geometry can be supplied pre-built (`opts.lattice`), in which
-- case it owns the margin and no geometry is rebuilt. The anchor
-- set is bounded per search to the `pathanchors` circles nearest
-- the start-goal segment; every ring still prices the edges, so
-- the bound costs detour options only.
-- @param start start position, any table with x and y or x and z
-- @param goal destination, same forms as `start`
-- @param obstacles array of threats, each `{ position, radius }`
--   with a position table carrying x and z (or x and y) and a radius
--   in meters; ignored for the search when `opts.lattice` is given
--   (the lattice's members price the edges), still priced against
--   by the returned risk
-- @param opts [optional] `{ margin, lattice, pathanchors }`
--   override; `margin` is the agent's buffer, the clearance circle
--   added to every obstacle radius (meters), and `lattice` is a
--   pre-built lattice from `lattice()` for the same obstacles -
--   when given, its margin governs and the search shares its
--   cached records; `pathanchors` bounds the anchor set to the
--   nearest K circles of the start-goal segment (default 5), a
--   per-search performance knob that never changes pricing
-- @treturn array [optional] of vertices
--   `{ pos = Vec2, kind = kind }` from the start to the destination,
--   kinds "origin", "tangent", "corner" and "goal"; nil only if the
--   search itself fails, which the connected-by-construction graph
--   does not do
-- @return number the route's risk: meters flown inside buffered
--   threat rings (0 on the degenerate start ~= goal route)
local function route(start, goal, obstacles, opts)
	opts = opts or {}
	local lat = opts.lattice
	local margin = opts.margin or DEFAULT_MARGIN
	if lat ~= nil and lat.margin ~= nil then
		margin = lat.margin
	end
	local startv = vector.Vec2(start)
	local goalv  = vector.Vec2(goal)

	if vector.distance(startv, goalv) < LEN_EPS then
		return { { pos = startv, kind = "origin", },
			 { pos = goalv,  kind = "goal", }, }, 0
	end

	if lat == nil then
		lat = build_lattice(obstacles, margin)
	end
	local verts = SearchGraph(startv, goalv,
			       anchors(lat, startv, goalv,
					opts.pathanchors),
			       lat.members, lat):run()
	if verts == nil then
		return nil
	end

	local pts = {}
	for _, v in ipairs(verts) do
		pts[#pts + 1] = v.pos
	end
	return verts, penalty(pts, obstacles, margin)
end

--- Per-search visibility-graph adapter driving
--- `dcsext.algorithms.search_astar`. Nodes are plain tables (their
--- identity is the A* bookkeeping key): `start`, `goal`, directed
--- tangent points (`tangent`), and squared corner points (`corner`).
--- Edges are `graph.Edge` instances whose cost is the polyline
--- length plus the threat price of the distance flown inside the
--- member circles, so the A* metric is exactly the route the AI
--- will be commanded to fly, in-threat meters included. Two circle
--- sets ride along: `circles` (this search's anchors, drawn from
--- the lattice's index space) generate anchors, `members` (the real
--- buffered threats) price edges. Pair, tangent-point and directed
--- node records live on the lattice and are shared by every search
--- over it - identity stays stable even across graphs - while the
--- start and goal line records and the fan-out edges stay
--- per-search. Edge generation is lazy inside `neighbors()`, and
--- no edge is ever withheld for blocking - the graph is connected
--- by construction.
SearchGraph = class("SearchGraph")

--- Constructor.
-- @param start start position, Vec2
-- @param goal destination, Vec2
-- @param circles anchor circle array for this search,
--   `{ c = Vec2, r = number }`, drawn from the lattice's index
--   space; anchors are generated from these only
-- @param members buffered member array, `{ c = Vec2, r = number }`;
--   edge prices are computed against these only
-- @param lattice [optional] the threat lattice the anchors come
--   from; when nil a private one is built over `circles`, giving
--   this graph its own record space
function SearchGraph:__init(start, goal, circles, members, lattice)
	self.start    = start
	self.goal     = goal
	self.circles  = circles
	self.members  = members
	if lattice == nil then
		lattice = Lattice(circles, nil, nil, nil)
	end
	self.lattice = lattice
	self._idx    = {}  -- [position] -> lattice index snapshot
	for i, c in ipairs(circles) do
		self._idx[i] = c._li
	end
	self._points  = {}  -- [lattice index] -> tangent-point list
	self._tn      = {}  -- [tpid][sigma] -> line-record tangent node
	self._cn      = {}  -- [tpid1][tpid2] -> line-record corner node
	self.startnode = { kind = "start", pos = start, }
	self.goalnode  = {
		kind = "goal",
		pos  = goal,
		found = function(gself, node)
			return node == gself
		end,
	}
end

--- Degenerate marker records: the start and goal points join the
-- graph as zero-radius circles so each real circle also gains the
-- two point-tangent corner anchors facing them (without these a
-- lone circle would have no tangent points at all and could not be
-- rounded). Only the circle-side end of such a record becomes a
-- tangent point; the `line` field marks the record so the partner
-- edge back to the terminal point is never emitted. Ids come from
-- the lattice's counter, so line records and the lattice's pair
-- records share one collision-free key space.
-- @param line "start" or "goal", which terminal the record faces
-- @param pvec the terminal point itself, Vec2
-- @param circ the partner circle's lattice index
-- @param oncirc the tangent point on that circle, Vec2
-- @return a line record `{ pa, pb, ca, cb, id, line }`
function SearchGraph:_linerec(line, pvec, circ, oncirc)
	local id = self.lattice:_nextid()
	if line == "start" then
		-- pa is the start point itself, pb on circle `circ`
		return { pa = pvec, pb = oncirc, ca = 0, cb = circ,
			 id = id, line = line, }
	end
	-- goal line: pa on circle `circ`, pb is the goal point
	return { pa = oncirc, pb = pvec, ca = circ, cb = 0,
		 id = id, line = line, }
end

--- Add the start- and goal-facing point-tangent anchors of an
-- anchor circle to `list`: the two tangent lines from the start
-- point and the two toward the goal. A point has exactly two
-- tangents to a circle and
-- the internal and external bitangents of the degenerate zero-radius
-- pair coincide, so only the external records are used.
-- @param li the circle's lattice index
-- @tparam table ci the circle record
-- @param list tangent-point list to append to
function SearchGraph:_linepoints(li, ci, list)
	for _, rec in ipairs(bitangents(self.start, 0, ci.c, ci.r)) do
		if rec.kind == "external" and
		   ptdist(rec.pa, rec.pb) > LEN_EPS then
			list[#list + 1] = tpoint(self:_linerec("start",
				rec.pa, li, rec.pb), "pb",
				self.lattice.circles)
		end
	end
	for _, rec in ipairs(bitangents(ci.c, ci.r, self.goal, 0)) do
		if rec.kind == "external" and
		   ptdist(rec.pa, rec.pb) > LEN_EPS then
			list[#list + 1] = tpoint(self:_linerec("goal",
				rec.pb, li, rec.pa), "pa",
				self.lattice.circles)
		end
	end
end

--- Get the tangent-point records of one anchor circle of this
-- search: every tangent point it shares with any other anchor
-- (the lattice's pair records, shared across searches), plus its
-- start- and goal-facing point-tangent anchors (this search's line
-- records, rebuilt every search). Every anchor carries anchors -
-- there is no blocking ring to shy away from, so the anchors are
-- the only thing that decides where the route may turn.
-- @param li the circle's lattice index
-- @treturn array of tangent-point records
function SearchGraph:_circlepoints(li)
	local list = self._points[li]
	if list ~= nil then
		return list
	end

	local ci = self.lattice.circles[li]
	list = {}
	for p in ipairs(self.circles) do
		local lj = self._idx[p]
		if lj ~= li then
			local lo, hi = li, lj
			if lo > hi then
				lo, hi = hi, lo
			end
			for _, rec in ipairs(self.lattice:pair(lo, hi)) do
				if li == lo then
					-- pa is on the lower-indexed
					-- circle
					list[#list + 1] =
						tpoint(rec, "pa",
						       self.lattice.circles)
				else
					-- pb is on the higher-indexed
					-- circle
					list[#list + 1] =
						tpoint(rec, "pb",
						       self.lattice.circles)
				end
			end
		end
	end
	self:_linepoints(li, ci, list)
	self._points[li] = list
	return list
end

--- Get the directed tangent node for a tangent point under rotation
-- state `sigma`. Pair-record points resolve to the lattice's
-- shared immutable bank; line-record points (this search's start
-- and goal tangents) to the graph's own bank, so the two id spaces
-- can never cross.
-- @tparam table tp tangent-point record
-- @param sigma rotation state, 1 or -1
-- @treturn table the directed tangent node
function SearchGraph:_tnode(tp, sigma)
	if tp.rec.line == nil then
		return self.lattice:tnode(tp, sigma)
	end

	local bucket = self._tn[tp.id]
	if bucket == nil then
		bucket = {}
		self._tn[tp.id] = bucket
	end

	local n = bucket[sigma]
	if n == nil then
		n = mktangent(tp, sigma)
		bucket[sigma] = n
	end
	return n
end

--- Neighbors of the start node: the destination unconditionally (the
-- direct edge is what makes the graph connected by construction),
-- plus every tangent point, landing on the directed node matching
-- the rotation state of the arrival. No edge is withheld for
-- blocking - a leg that crosses a ring is emitted and priced.
-- @param node the start node
-- @treturn table neighbors keyed by node, values are `graph.Edge`
function SearchGraph:_neighbors_start(node)
	local out = {}

	out[self.goalnode] =
		graph.Edge(legcost(self, node.pos, self.goal))
	for p in ipairs(self.circles) do
		for _, tp in ipairs(self:_circlepoints(self._idx[p])) do
			local dx = tp.pos.x - node.pos.x
			local dy = tp.pos.y - node.pos.y
			local d2 = dx*dx + dy*dy
			if d2 > LEN_EPS*LEN_EPS then
				local cross = tp.rhatx * dy - tp.rhaty * dx
				local sigma = rot(cross)
				out[self:_tnode(tp, sigma)] =
					graph.Edge(legcost(self, node.pos,
							   tp.pos, dx, dy))
			end
		end
	end
	return out
end

--- Emit the squared-corner edge from one directed tangent node to
-- one other tangent point of the same circle into `out`, when well
-- formed: the two tangent lines are extended to their intersection
-- X and the corner edge `T -> X -> T2` is emitted when X is
-- non-degenerate and the turn at `T` matches the node's rotation
-- state (cusp culling). X landing inside another ring is legal
-- terrain - both sub-segments pay the threat price like any edge.
-- The arrival rotation state at T2 is recorded on the corner's exit
-- node, culling cusped continuations there.
-- @param node the directed tangent node the corner leaves from
-- @param t2 the other tangent-point record on the same circle
-- @param out neighbor table to emit into
function SearchGraph:_corner(node, t2, out)
	local tp = node.tp
	local x, segx, segy = corner_point(tp, t2)
	if x == nil or not corner_ok(node, segx, segy) then
		return
	end

	-- both ends lattice records: the corner node is pure geometry
	-- of the two points and rides the lattice's shared bank; a
	-- line record in either end makes it this search's own
	local bank = self._cn
	if tp.rec.line == nil and t2.rec.line == nil then
		bank = self.lattice._cn
	end
	local bucket = bank[tp.id]
	if bucket == nil then
		bucket = {}
		bank[tp.id] = bucket
	end
	local cn = bucket[t2.id]
	if cn == nil then
		local ex = t2.pos.x - x.x
		local ey = t2.pos.y - x.y
		local cross = t2.rhatx * ey - t2.rhaty * ex
		cn = { kind = "corner", pos = x,
		       to = self:_tnode(t2, rot(cross)), }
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
-- the rotation state permits the turn. Line of sight never gates an
-- edge - only turn smoothness does.
-- @param node the directed tangent node
-- @treturn table neighbors keyed by node, values are `graph.Edge`
function SearchGraph:_neighbors_tangent(node)
	local tp  = node.tp
	local out = {}

	if node.sigma == tp.rho and tp.rec.line == nil then
		local q = tpoint(tp.rec,
				 (tp.pt == "pa") and "pb" or "pa",
				 self.lattice.circles)
		out[self:_tnode(q, -q.rho)] =
			graph.Edge(legcost(self, tp.pos, q.pos))
	end

	self:_corners(node, out)

	local gx = self.goal.x - tp.pos.x
	local gy = self.goal.y - tp.pos.y
	local sigmadep = rot(tp.rhatx * gy - tp.rhaty * gx)
	if sigmadep == node.sigma then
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
--- length (the threat price only adds), so the estimate never
--- overestimates.
-- @treturn function heuristic over nodes
function SearchGraph:heuristic()
	local goal = self.goal
	return function(node)
		return ptdist(node.pos, goal)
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

--- Sum of the in-threat chord meters a polyline flies; see the
-- function definition.
-- @within dct.ai.pathfind
_t.penalty = penalty

--- Build the terminal-independent threat lattice; see the function
-- definition.
-- @within dct.ai.pathfind
_t.lattice = build_lattice

--- Per-search anchor selection; see the function definition.
-- @within dct.ai.pathfind
_t.anchors = anchors

--- The per-search visibility-graph adapter; see the class definition.
-- @within dct.ai.pathfind
_t.SearchGraph = SearchGraph

return _t
