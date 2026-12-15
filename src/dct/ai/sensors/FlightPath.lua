-- SPDX-License-Identifier: LGPL-3.0

--- FlightPath sensor. Maintains a priced avoidance route on every
-- path-marked destination fact of the agent's memory: a `path` from
-- the agent's position to the fact (a Node or Character fact is a
-- candidate exactly when its `Fact.PATH` mark is not `OFF`, Threat
-- facts are the obstacles), and - on non-homebase candidates - a
-- `retpath` from the fact to the best homebase fact, both computed
-- with the pure-geometry pathfinding module around the pre-seeded
-- threat facts. A destination is plannable only when its `path`
-- exists, so the sensor serves only the facts something has
-- explicitly marked as needing a path - missions, sensors and
-- adoption - and plan-time fuel reachability is unconditionally
-- path-based. The arm-at-end contract keeps that
-- pathing out of `setup()`: construction holds only the cache
-- fields (the constructor's), and the birth-to-plannable ramp runs
-- from the first update pass - one marked candidate per pass, the
-- pathless fast lane doing the staggering, each heavy pass
-- back-pressuring the sensors ordered after this one - so N
-- marked candidates cost N passes with no timer, cap, or scheduler,
-- and Planning first runs once the ramp completes. Every threat ring
-- is difficult terrain in the geometry module - priced, never blocking - so a
-- search always yields a route and a destination inside a ring is
-- reachable rather than refused; threats whose buffered rings touch
-- cluster into one enclosing circle per group, which is what keeps
-- the graph small, and each route records how many meters of ring it
-- flew as `path.risk`. The obstacle input is the true-radius threat
-- set; the agent's own buffer (`pathmargin`) is applied per search,
-- so the set stays agent-independent, and likewise per search the
-- anchor set is bounded to the `pathanchors` nearest circles of the
-- corridor (a performance knob that never changes pricing). The
-- terminal-independent geometry of that set is cached per (threat
-- signature, `pathmargin`) by the path service, `dct.ai.pathservice`,
-- whose weak cache every consumer over the same geometry shares: the
-- first recompute and the marked-fact refresh stream pay
-- one build, and only a threat change rebuilds. Air-only composition is
-- enforced in two layers: the registry's `appliesTo` and the
-- tracker's guard compose the sensor for Air agents only - ground
-- units and ships get their own pathfinding later.
--
-- Per tick the sensor validates cheaply and recomputes at most one
-- candidate, walking only the marked set in stable key order: first
-- any `PATH.NOW` entry needing service (pathless or stale), then
-- the pathless fast lane - a fact composed or marked later is
-- served before any staleness work - then the first stale entry.
-- Priority is mark data: the scan never resolves the plan goal or
-- compares candidate keys against the tracked destination to order
-- candidates. Staleness inputs are the destination's move, a threat
-- signature change, the best-homebase identity, and the entry's
-- age: `min(TTL, pathRevalidateSecs)` seconds since its last
-- recompute for a CONTINUOUS or NOW mark - per-entry and
-- age-respecting, so an entry recomputed seconds ago waits its
-- turn - and the TTL backstop otherwise. The
-- signature string, the sorted marked list, and the
-- best-homebase selection are cached against the fact store's
-- generation counters and rebuild only when a fact write, delete or
-- mark change bumps them, so a validation-only tick rebuilds none of
-- them. The
-- agent's
-- position is deliberately not a staleness input: measuring drift
-- from a path's origin conflates route progress with displacement
-- and at jet speeds would fire every tick, starving Planning;
-- instead an agent flying a route is watched by the corridor check,
-- which runs only against the executed route - the plan goal's
-- destination fact, resolved with the same goal-WS symbols the move
-- actions resolve. Within CORRIDOR of that route's polyline nothing
-- happens (cheap per-tick checks only, the validation-only steady
-- state of a fleet); beyond it the sensor splices a rejoin: pathfind
-- from the agent's actual position to the nearest segment's next
-- waypoint over the same obstacle set, ahead of the untouched
-- downstream, with the origin reset - no waypoint flapping, and the
-- spliced route's risk recomputed over the whole stored polyline.
-- An agent that maneuvered into a threat ring paths out through it -
-- no pilot idles inside a threat ring. The sensor publishes facts
-- only and never writes world state, and
-- stays pure geometry: ground speeds are a consumer concern (the
-- flight-profile computation), so no atmosphere calls happen here.
-- @classmod dct.ai.sensors.FlightPath

local class       = require("dcsext.class")
local vector      = require("dcsext.vector")
local Sensor      = require("dct.interfaces.Sensor")
local Fact        = require("dct.interfaces.Fact")
local NodeFact    = require("dct.objects.NodeFact")
local WS          = require("dct.ai.WorldState")
local pathfind    = require("dct.ai.pathfind")
local pathservice = require("dct.ai.pathservice")
local utils       = require("dct.ai.utils")

--- Default agent buffer in meters (1.5 NM): the radius of the
-- agent's own clearance circle, applied to the true-radius threats
-- per search and overridden through the `pathmargin` desc key (a
-- larger formation or a heavier type clears a wider ring).
local MARGIN = 2778

--- Default anchor-set bound in route circles: only the K circles
-- nearest a search's start-goal segment generate anchors, so a
-- heavily threatened agent's searches stay bounded in size.
-- Overridden through the `pathanchors` desc key (a mission trading
-- detour options for a smaller search graph); an excluded circle
-- still prices the edges crossing it, so the bound costs detour
-- options only, never correctness.
local ANCHORS = 5

--- Path entry age limit in seconds; a backstop behind the
-- invalidation inputs, catching slow drift the epsilons miss. It
-- also caps the revalidation interval below, so no entry outlives
-- the TTL however the interval is configured.
local TTL = 300

--- Default revalidation interval in seconds for `PATH.CONTINUOUS`
-- and `PATH.NOW` marks: an entry that old since its last recompute
-- is stale even when every other input is unchanged. Overridden
-- through the `pathRevalidateSecs` desc key and applied as
-- `min(TTL, pathRevalidateSecs)` per entry - age-respecting, so an
-- entry recomputed seconds ago is not swept.
local REVALIDATE = 60

--- Destination-movement epsilon in meters: a candidate fact moving
-- further than this from its path's overfly point invalidates the
-- path.
local DEST_EPS = 15

--- Executed-route corridor half-width in meters (4 NM): an
--- execution-fidelity detector, not a safety envelope - the
--- commanded waypoints are already ring-clear and the margin keeps
-- its own job as the obstacle-clearance envelope absorbing AI
-- corner-cutting. An agent beyond this distance from every segment
-- of the route its plan goal names has left the route it was
-- commanded to fly; the response is a rejoin splice, not a
-- re-dispatch. Wider than the margin on purpose: combat maneuvering
-- inside the corridor costs zero A* runs, and a fleet's steady
-- state is validation-only.
local CORRIDOR = 7408

--- Is a fact a pathing candidate? Purely mark-driven: a Node or
--- Character fact carrying a path-needed mark other than `OFF` -
--- the accessor normalizes an unset or invalid mark, so an
--- unmarked fact is never a candidate. There are no always-pathed
--- classes: homebases and adopted destinations are serviceable
--- through their markers' invariants, and Threat or Value facts are
--- never candidates whatever mark they carry.
local function is_candidate(fact)
	if fact.type ~= Fact.TYPES.NODE and
	   fact.type ~= Fact.TYPES.CHARACTER then
		return false
	end
	return fact:getPathNeeded() ~= Fact.PATH.OFF
end

local function is_threat(fact)
	return fact.type == Fact.TYPES.THREAT
end

--- Collect the threat facts as geometry-module obstacles.
-- @param agent the Agent whose memory is scanned
-- @treturn array of `{ position, radius }`
local function collect_threats(agent)
	local list = {}

	for _, fact in agent:iterateFacts(is_threat) do
		if fact:getPosition() ~= nil then
			list[#list + 1] = {
				position = fact:getPosition(),
				radius   = fact.radius,
			}
		end
	end
	return list
end

--- Fingerprint of the agent's threat facts: the path service's
--- geometric signature over the collected obstacle set - positions
--- and radii only, sorted for stability - so memory keys are
--- deliberately not part of it: two agents over the same
--- geometric threat set fingerprint identically. Any threat change
--- flips the signature and invalidates the entries priced against
--- the old obstacle set.
-- @param agent the Agent whose memory is scanned
-- @treturn string the threat signature
local function threat_sig(agent)
	return pathservice.threat_sig(collect_threats(agent))
end

--- Map a geometry-module route onto a fact's tagged-points path
--- entry: mid-route vertices become corner points and the destination
--- becomes the overfly point. Mid-route positions lift to Vec3 at sea
--- level - altitude is a renderer and flight-profile concern, resolved
--- per leg at consumption time - while the overfly point carries the
--- destination's real position so staleness checks and consumers see
--- the true goal.
-- @tparam table verts the route vertices, or nil for no path
-- @param origin [optional] the path origin as a Vec3 (the forward
--   path's agent position); the return leg's origin is implicit
-- @param sig the threat signature the route was priced against
-- @param homekey [optional] the best-homebase memory key (return
--   legs only)
-- @tparam table dest the destination's real position, Vec3
-- @param risk meters of buffered-ring penetration the route flew,
--   or nil when the route is nil
-- @treturn table [optional] the tagged-points entry, nil when the
--   route is nil
local function shape(verts, origin, sig, homekey, dest, risk)
	if verts == nil then
		return nil
	end

	local points = {}
	for i = 2, #verts - 1 do
		points[#points + 1] = {
			pos  = vector.Vec3.new(verts[i].pos.x, 0,
					       verts[i].pos.y),
			kind = "corner",
		}
	end
	points[#points + 1] = {
		pos  = dest,
		kind = "overfly",
		alt  = nil,
	}

	local p = { points = points, sig = sig, risk = risk,
		    time = timer.getTime(), }
	if origin ~= nil then
		p.origin = origin
	end
	if homekey ~= nil then
		p.home = homekey
	end
	return p
end

--- Is a candidate's forward path stale? A missing path, a foreign
--- threat signature, an expired entry, or a moved destination all
--- invalidate. The age limit is the per-entry limit from
--- `entry_age_limit`, so revalidation is age-respecting: an entry
--- recomputed seconds ago never trips the age term. The agent's
--- position is deliberately not an input:
--- inactive candidates are never agent-position-checked - route
--- progress belongs to the executed-route corridor check, and
--- consumption-time projection absorbs a stale origin at pricing
--- and render time. The distance is the scalar transcription of
--- `vector.distance` - the `b - a` component differences and the
--- magnitude walk's sum order - so the staleness threshold flips
--- at exactly the same float without the intermediate Vec3.
-- @param sig the current threat signature
-- @param fact the candidate fact
-- @param now the update pass's `timer.getTime()` snapshot
-- @param agelimit seconds since the entry's last recompute before
--   the age term trips
-- @treturn boolean
local function path_stale(sig, fact, now, agelimit)
	local p = fact.path

	if p == nil or p.sig ~= sig then
		return true
	end
	if now - p.time > agelimit then
		return true
	end

	local pos = fact:getPosition()
	local last = p.points[#p.points].pos
	local dx = pos.x - last.x
	local dy = pos.y - last.y
	local dz = pos.z - last.z
	return math.sqrt(dx^2 + dy^2 + dz^2) > DEST_EPS
end

--- Is a candidate's return leg stale? Same inputs as the forward
--- path except agent position (never an input) plus the
--- best-homebase identity: the entry records the homebase key it
--- was priced to. The age limit is the per-entry limit from
--- `entry_age_limit`, exactly as for the forward path. The distance
--- is the scalar transcription of
--- `vector.distance`, exactly as in the forward predicate above.
-- @param sig the current threat signature
-- @param fact the candidate fact
-- @param homepos the best homebase fact's position
-- @param homekey the best homebase fact's memory key
-- @param now the update pass's `timer.getTime()` snapshot
-- @param agelimit seconds since the entry's last recompute before
--   the age term trips
-- @treturn boolean
local function retpath_stale(sig, fact, homepos, homekey, now,
			     agelimit)
	local p = fact.retpath

	if p == nil or p.sig ~= sig or p.home ~= homekey then
		return true
	end
	if now - p.time > agelimit then
		return true
	end

	local last = p.points[#p.points].pos
	local dx = homepos.x - last.x
	local dy = homepos.y - last.y
	local dz = homepos.z - last.z
	return math.sqrt(dx^2 + dy^2 + dz^2) > DEST_EPS
end

--- The age limit before an entry goes stale: the revalidation
--- interval capped by the TTL for a CONTINUOUS or NOW mark, the TTL
--- for any other mark. Per-entry and age-respecting by
--- construction - there is no bulk invalidate-all sweep, so an
--- entry recomputed seconds ago (e.g. by a just-landed fact write)
--- is skipped and picked up when it reaches the interval.
-- @param fact the candidate fact
-- @param revalidate the revalidation interval in seconds
-- @treturn number the age limit in seconds
local function entry_age_limit(fact, revalidate)
	local mark = fact:getPathNeeded()

	if mark == Fact.PATH.CONTINUOUS or mark == Fact.PATH.NOW then
		return math.min(TTL, revalidate)
	end
	return TTL
end

--- Collect the marked destination candidates in stable key order:
--- Node and Character facts carrying a path-needed mark with a
--- known position; membership of the marked set is exactly the
--- mark-driven `is_candidate` predicate.
-- @param agent the Agent whose memory is scanned
-- @treturn array of `{ key, fact }` sorted by key
local function candidates(agent)
	local list = {}

	for key, fact in agent:iterateFacts(is_candidate) do
		if fact:getPosition() ~= nil then
			list[#list + 1] = { key = key, fact = fact, }
		end
	end
	table.sort(list, function(a, b)
		return tostring(a.key) < tostring(b.key)
	end)
	return list
end

--- The goal's ATNODE value identifies a specific fact; the mirror
--- of FlytoNode's identity scan, position required.
local function atnode_fact(agent, value)
	return utils.find_best_fact(agent, function(fact)
		return fact == value and fact:getPosition() ~= nil
	end, utils.max_obj_confidence)
end

--- The mirror of FlytoNodeType's node-type scan: the best node fact
--- of the requested type, position required.
local function nodetype_fact(agent, nodetype)
	return utils.find_best_fact(agent, function(fact)
		return fact.type == Fact.TYPES.NODE and
		       fact.objtype.value == nodetype and
		       fact:getPosition() ~= nil
	end, utils.max_obj_confidence)
end

--- The ATTARGET goal's destination: the fact stored under the
--- goal's memory key, beside that key; a key naming no fact
--- resolves nil, so a key is never returned without its fact.
-- @param agent the Agent whose memory is searched
-- @param key the goal's destination memory key
-- @return the destination fact, or nil
-- @return the destination fact's memory key, or nil alongside it
local function target_fact(agent, key)
	local fact = agent:getFact(key)

	if fact == nil then
		return nil
	end
	return fact, key
end

--- Resolve the destination fact of the route the agent is currently
--- executing: the plan goal's world state, read with the same
--- goal-WS symbols the move actions resolve - ATNODE by node-fact
--- identity, ATTARGET by memory key, ATNODETYPE by node-type scan
--- (FlytoNode, FlytoTarget, FlytoNodeType respectively); a goal
--- resolving differently than its paired move could watch another
--- destination's route than the one being flown. No plan under
--- execution, or a goal naming no destination, resolves nil - which
--- disables the corridor check: no executed route, no exit to
--- detect - and the memory key resolves nil alongside the fact, so
--- a key is never returned for a fact that is not in memory.
-- @param agent the Agent whose plan is executing
-- @return the destination fact, or nil
-- @return the destination fact's memory key, or nil alongside it
local function executed_destination(agent)
	local plan = agent:getPlan()
	if plan == nil then
		return nil
	end
	local goal = plan:getGoal()
	if goal == nil then
		return nil
	end
	local ws = goal:WS()

	local prop = ws:get(WS.ID.ATNODE)
	if prop ~= nil and prop.value ~= nil then
		-- FlytoNode's identity scan: a fact-handle value finds
		-- its fact, the INVALID default finds nothing - no
		-- fall-through, mirroring the move
		return atnode_fact(agent, prop.value)
	end

	prop = ws:get(WS.ID.ATTARGET)
	if prop ~= nil and type(prop.value) == "string" then
		return target_fact(agent, prop.value)
	end

	prop = ws:get(WS.ID.ATNODETYPE)
	if prop ~= nil and prop.value ~= nil and
	   prop.value ~= NodeFact.TYPES.INVALID then
		return nodetype_fact(agent, prop.value)
	end
	return nil
end

--- Index of the stored polyline's segment nearest the agent, and the
--- distance to it. The polyline is the path's origin plus its
--- tagged points; the first minimum wins ties. The rejoin fix of a
--- corridor exit is the nearest segment's next waypoint:
--- `path.points[return]`.
-- @param path a tagged-points path entry with an origin
-- @param agentpos the agent's current position, Vec3
-- @return number segment index, 1..#path.points
-- @return number distance from the agent to the segment, meters
local function nearest_segment(path, agentpos)
	local poly = { path.origin, }
	for _, p in ipairs(path.points) do
		poly[#poly + 1] = p.pos
	end

	local best, bestd = 1, math.huge
	for i = 1, #poly - 1 do
		local d = pathfind.segdist(poly[i], poly[i + 1],
					   agentpos)
		if d < bestd then
			best, bestd = i, d
		end
	end
	return best, bestd
end

--- Has the agent left the executed route's corridor? True when the
--- distance to the route's nearest segment exceeds CORRIDOR.
-- @param agentpos the agent's current position, Vec3
-- @param path the executed route's tagged-points entry
-- @treturn boolean
local function corridor_exit(agentpos, path)
	local _, d = nearest_segment(path, agentpos)
	return d > CORRIDOR
end

--- Classify what one candidate needs this pass. Return legs a
--- candidate no longer owes are dropped in passing (the owed test
--- walks over the hoisted homebase position - home cannot change
--- mid scan, so one read serves the whole walk), then the entry is
--- classified `pathless` when the forward path or an owed return
--- leg is missing - the fast-lane tier a fact composed or marked
--- later rides - `stale` when an existing entry fails its
--- staleness inputs, and nil when it is current. Facts composed
--- later are served by the pathless tier before any staleness
--- scan of the rest of the list.
-- @param fact the candidate fact
-- @tparam table homepos the best homebase fact's position, or nil
-- @param sig the current threat signature
-- @param homekey the best homebase fact's memory key
-- @param now the update pass's `timer.getTime()` snapshot
-- @param revalidate the revalidation interval in seconds
-- @return nil when the entry is current, else the string
--   `pathless` or `stale`
-- @return boolean recompute the forward path
-- @return boolean recompute the return leg
local function service_kind(fact, homepos, sig, homekey, now,
			    revalidate)
	local owed = homepos ~= nil and
		not utils.is_homebase_fact(fact)
	if not owed and fact.retpath ~= nil then
		fact.retpath = nil
	end

	local fwd = fact.path == nil
	local ret = owed and fact.retpath == nil
	if fwd or ret then
		return "pathless", fwd, ret
	end

	local limit = entry_age_limit(fact, revalidate)
	local ps = path_stale(sig, fact, now, limit)
	local rs = owed and retpath_stale(sig, fact, homepos,
					  homekey, now, limit)
	if ps or rs then
		return "stale", ps, rs
	end
	return nil
end

local FlightPath = class("FlightPath", Sensor)

--- Constructor. The sensor runs at order 40 - after the Aircraft
--- sensor (order 20) and FindTanker (order 30) publish the facts it
--- paths, before the Planning sensor (order 70) scores goals. The
--- adoption tracking fields start empty: no destination carries the
--- `PATH.NOW` mark until a plan is adopted.
-- @param agent the Agent the sensor is attached to
function FlightPath:__init(agent)
	Sensor.__init(self, agent, 40)
	self._lattice = nil
	self._sig = nil
	self._sig_gen = nil
	self._cands = nil
	self._cands_gen = nil
	self._home = nil
	self._homekey = nil
	self._home_gen = nil
	self._adoptedkey = nil
end

--- The agent's current threat signature, cached against the fact
--- store's threat generation: the signature string rebuilds only
--- when a THREAT fact write or delete bumps the generation, and
--- every other update reuses the cached string for the staleness
--- comparison - the stored `sig` on path entries is unchanged,
--- only this recomputation is gated.
-- @treturn string the threat signature
function FlightPath:_getsig()
	local gen = self.agent:getThreatGen()
	if self._sig_gen ~= gen then
		self._sig = threat_sig(self.agent)
		self._sig_gen = gen
	end
	return self._sig
end

--- The marked destination candidates in stable key order, cached
--- against the fact store's generation: any fact write, delete or
--- mark change re-derives the list, every other update reuses it -
--- the per-entry staleness checks still run on each update, only
--- this list's re-derivation is gated.
-- @treturn array of `{ key, fact }` sorted by key
function FlightPath:_getcands()
	local gen = self.agent:getFactGen()
	if self._cands_gen ~= gen then
		self._cands = candidates(self.agent)
		self._cands_gen = gen
	end
	return self._cands
end

--- The best homebase fact and its memory key, cached against the
--- fact store's generation: the selection depends on memory
--- membership and confidence - never on position - so any fact
--- write or delete re-derives the pair and every other update
--- reuses it. The pair must stay identical to a fresh selection,
--- so a cached homebase fact no longer present in memory
--- re-derives even without a generation bump.
-- @return table [optional] the best homebase fact, nil when none
-- @return [optional] the fact's memory key, nil alongside the fact
function FlightPath:_getbesthome()
	local agent = self.agent
	local gen = agent:getFactGen()

	if self._home_gen ~= gen or
	   (self._home ~= nil and
	    agent:getFact(self._homekey) ~= self._home) then
		self._home, self._homekey = utils.find_best_fact(
			agent, utils.is_homebase_fact,
			utils.max_obj_confidence)
		self._home_gen = gen
	end
	return self._home, self._homekey
end

--- Recompute the stale entries of one candidate, at most two A*
--- searches: the forward path from the agent's position to the
--- destination, and the return leg from the destination to the best
--- homebase. Every threat ring is priced terrain in the geometry
--- module, so a start inside a ring paths out through it and the
--- search always returns; the entry is nil only if the search itself
--- fails. Each route carries the meters of ring it flew as its
--- risk, and both searches run over the agent's shared lattice.
--- The return reports whether every requested route came back
--- non-nil: a `PATH_ONCE` mark is cleared only after a successful
--- recompute, while a nil route leaves the entry pathless and the
--- mark untouched for a retry next pass.
-- @param cand the candidate record `{ key, fact }`
-- @param agentpos the agent's current position, Vec3
-- @param sig the current threat signature
-- @tparam table home the best homebase fact
-- @param homekey the best homebase fact's memory key
-- @param dopath recompute the forward path
-- @param doret recompute the return leg
-- @treturn boolean true when every requested route was computed
function FlightPath:_recompute(cand, agentpos, sig, home, homekey,
			       dopath, doret)
	local agent   = self.agent
	local fact    = cand.fact
	local threats = collect_threats(agent)
	local margin  = agent:getDescKey("pathmargin") or MARGIN
	-- The service recomputes the geometric signature here (in
	-- lattice) and again inside route: two extra sig builds per
	-- stale candidate, the price of custody living content-keyed
	-- in the service instead of keyed by the agent's cached sig.
	-- Revisit when the second consumer (ground/ship pathing, or
	-- missions over the IntelStore) settles whether the service
	-- should accept a precomputed sig.
	self._lattice = pathservice.lattice(threats, margin)
	local opts    = {
		margin      = margin,
		pathanchors = agent:getDescKey("pathanchors") or ANCHORS,
	}
	local ok = true

	if dopath then
		local verts, risk = pathservice.route(agentpos,
						   fact:getPosition(),
						   threats, opts)
		fact.path = shape(verts, agentpos, sig, nil,
				  fact:getPosition(), risk)
		if fact.path == nil then
			ok = false
		end
	end

	if doret then
		local verts, risk = pathservice.route(fact:getPosition(),
						   home:getPosition(),
						   threats, opts)
		fact.retpath = shape(verts, nil, sig, homekey,
				     home:getPosition(), risk)
		if fact.retpath == nil then
			ok = false
		end
	end
	return ok
end

--- Rejoin splice after a corridor exit: the nearest route segment's
--- next waypoint is the rejoin fix (pilot semantics - vector back to
--- the next fix, never re-dispatch the whole clearance). Pathfind
--- from the agent's actual position to that waypoint only, over the
--- same obstacle set the route was priced against - so the connector
--- is deterministic from the fact and an agent that maneuvered into
--- a threat ring paths out through it, often landing the fix on a
--- ring-tangent waypoint. Splice the connector ahead of the
--- validated downstream, origin reset to the agent's position: the
--- downstream route is untouched, no waypoint flapping, and the
--- search is cheap because the heuristic pulls expansions toward the
--- nearby fix. The spliced polyline's risk is recomputed over the
--- whole entry (connector + downstream), so `path.risk` always
--- describes the stored route. A connector failure is treated like
--- any other routeless destination - the entry goes nil and the fast
--- lane re-attempts a full route.
-- @param fact the executed route's destination fact
-- @param agentpos the agent's current position, Vec3
function FlightPath:_rejoin(fact, agentpos)
	local agent  = self.agent
	local path   = fact.path
	local fixidx = nearest_segment(path, agentpos)
	local fixv   = vector.Vec2(path.points[fixidx].pos)

	local threats = collect_threats(agent)
	local margin = agent:getDescKey("pathmargin") or MARGIN
	self._lattice = pathservice.lattice(threats, margin)
	local opts = {
		margin      = margin,
		pathanchors = agent:getDescKey("pathanchors") or ANCHORS,
	}
	local verts = pathservice.route(vector.Vec2(agentpos), fixv,
				     threats, opts)
	if verts == nil then
		fact.path = nil
		return
	end

	local points = {}
	for i = 2, #verts - 1 do
		points[#points + 1] = {
			pos  = vector.Vec3.new(verts[i].pos.x, 0,
					       verts[i].pos.y),
			kind = "corner",
		}
	end
	for i = fixidx, #path.points do
		points[#points + 1] = path.points[i]
	end

	-- the stored polyline starts at the reset origin, so the
	-- risk walk starts there too; the walk takes the tagged
	-- points' positions - a wrapper table would project to the
	-- origin and price ground the route never flew
	local pts = { vector.Vec3(agentpos), }
	for _, pt in ipairs(points) do
		pts[#pts + 1] = pt.pos
	end
	fact.path = {
		points = points,
		sig    = path.sig,
		risk   = pathfind.penalty(pts, threats, opts.margin),
		time   = timer.getTime(),
		origin = vector.Vec3(agentpos),
	}
end

--- Find the candidate to recompute this tick: at most one, picked
--- from the marked set in stable key order by tier - first any
--- `PATH.NOW` entry needing service (pathless or stale), then the
--- first pathless entry (the fast lane a fact composed or marked
--- later rides), then the first stale entry. Priority is mark data:
--- the scan never resolves the plan goal or compares candidate keys
--- against the tracked destination to order candidates. The agent's
--- position is never an input - inactive candidates are not
--- agent-position-checked.
-- @param sig the current threat signature
-- @tparam table home the best homebase fact
-- @param homekey the best homebase fact's memory key
-- @treturn table [optional] the candidate record `{ key, fact }`
-- @treturn [optional] boolean recompute the forward path
-- @treturn [optional] boolean recompute the return leg
function FlightPath:_scan(sig, home, homekey)
	local cands = self:_getcands()
	local homepos
	if home ~= nil then
		homepos = home:getPosition()
	end
	-- one clock read per pass: every staleness decision in the
	-- walk is made against the same instant
	local now = timer.getTime()
	local revalidate = self.agent:getDescKey(
		"pathRevalidateSecs") or REVALIDATE

	-- tier bookkeeping: the best (lowest) tier wins, and the
	-- first entry of that tier in key order - tier 2 is the
	-- pathless fast lane, tier 3 the first stale entry; a NOW
	-- entry needing service outranks both and returns at once
	local pick
	for _, entry in ipairs(cands) do
		local kind, fwd, ret = service_kind(entry.fact,
			homepos, sig, homekey, now, revalidate)
		if kind ~= nil then
			if entry.fact:getPathNeeded() == Fact.PATH.NOW then
				return entry, fwd, ret
			end
			local tier = 2
			if kind == "stale" then
				tier = 3
			end
			if pick == nil or tier < pick[4] then
				pick = { entry, fwd, ret, tier, }
			end
		end
	end
	if pick ~= nil then
		return pick[1], pick[2], pick[3]
	end
	return nil
end

--- Adopt a destination as the agent's current objective: mark it
--- `PATH.NOW` through the Agent and demote the previously tracked
--- destination to `PATH.OFF` - the single-NOW invariant, this
--- method being the only writer of the mark. The adopted
--- destination's existing path is deliberately not cleared: a valid
--- stored route is served as-is, a stale one is recomputed by the
--- scan's staleness rules, and a replaced fact object arrives
--- pathless and takes the fast lane. A nil key clears the old mark
--- and tracks nothing. The mark is asserted on every call, not
--- only on a key change: the resolution re-resolves dynamically
--- (`ATNODETYPE` rescans) and fact objects get replaced under a
--- stable key, so re-asserting heals both on the next pass and the
--- unchanged-state no-op keeps a steady-state re-adoption free.
-- @param key the destination's memory key, or nil when the plan
--   names no destination
-- @return none
function FlightPath:_adopt(key)
	local agent = self.agent
	local prev = self._adoptedkey

	if key ~= nil then
		agent:markPath(key, Fact.PATH.NOW)
	end
	if prev ~= nil and prev ~= key then
		agent:markPath(prev, Fact.PATH.OFF)
	end
	self._adoptedkey = key
end

--- Plan adoption hook, dispatched synchronously by `Agent:replan()`
--- through the sensor list after the plan has been cleared. The
--- dispatch therefore runs plan-less: a nil resolution demotes the
--- tracked destination here, and the destination the plan names
--- next is marked `PATH.NOW` by the update pass's per-pass
--- destination tracking - one pass of latency, never a deadlock. A
--- call with a plan in hand adopts that plan's destination
--- immediately.
-- @return none
function FlightPath:onReplan()
	local _, key = executed_destination(self.agent)
	self:_adopt(key)
end

--- Periodic update: destination tracking first, every pass (the
--- NOW mark follows the plan's current resolution - a new plan's
--- destination is marked before this pass's scan, so an
--- adopted-but-unmarked fact is served within the pass), then cheap
--- validation over the marked candidates, at most one heavy
--- operation per tick - the birth ramp's pathless marked candidate
--- first (setup pathed nothing, so the first passes serve one
--- candidate each), else the first stale entry in tier order, else
--- the executed-route corridor check, whose rejoin splice is the
--- one response to a corridor exit. A successful recompute clears a
--- `PATH_ONCE` mark; a nil route keeps it for a retry next pass.
--
-- No world state symbols are written at runtime;
-- sensors publish memory facts only.
--
-- @return boolean; true when heavy work (a recompute or a splice)
--     ran this tick, stopping further sensor processing for this
--     update window
function FlightPath:update()
	-- destination tracking first, every pass: the plan's
	-- resolution is dynamic - ATNODETYPE rescans and fact
	-- objects replaced under a stable key - so the NOW mark
	-- follows what the plan names now, not the object it named
	-- at adoption; _adopt's no-ops keep a steady state free
	local _, dkey = executed_destination(self.agent)
	self:_adopt(dkey)

	local point = self.agent:getPoint()
	local sig = self:_getsig()
	local home, homekey = self:_getbesthome()

	local cand, dopath, doret = self:_scan(sig, home, homekey)
	if cand ~= nil then
		local ok = self:_recompute(cand, vector.Vec3(point),
					   sig, home, homekey, dopath,
					   doret)
		if ok and
		   cand.fact:getPathNeeded() == Fact.PATH.ONCE then
			self.agent:markPath(cand.key, Fact.PATH.OFF)
		end
		return true
	end

	local fact = executed_destination(self.agent)
	if fact ~= nil and fact:getPosition() ~= nil and fact.path ~= nil
	   and fact.path.origin ~= nil then
		-- the copy serves only the corridor walk and the
		-- rejoin splice; a validation-only tick never builds
		-- one
		local agentpos = vector.Vec3(point)
		if corridor_exit(agentpos, fact.path) then
			self:_rejoin(fact, agentpos)
			return true
		end
	end
	return false
end

return FlightPath
