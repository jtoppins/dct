-- SPDX-License-Identifier: LGPL-3.0

--- pathservice - content-keyed path service.
-- Standalone wrapper around the pure route geometry of
-- `dct.ai.pathfind`: obstacle arrays in, lattices and routes out.
-- The service owns the geometric threat fingerprint (`threat_sig`)
-- and custody of the terminal-independent lattices (`lattice`) in a
-- module-level weak cache keyed by the composite fingerprint and
-- margin string, so one obstacle-set change rebuilds once and every
-- consumer over the same geometry - agents, missions, future
-- ground pathing - shares the build. `route` is `pathfind.route`
-- with the cached lattice defaulted in, bit-identical to passing
-- that lattice by hand.
--
-- The input boundary is obstacle arrays: `{ position, radius, cost }`
-- with `cost` optional - schema now, priced later; the geometry
-- module prices every ring uniformly today, so an obstacle's cost
-- is ignored here and per-threat pricing stays a geometry change
-- with its own gate. The service never sees Agent or Fact objects,
-- memory keys, or generation counters: callers compose their own
-- obstacle set and own their own cadence and staleness policy (the
-- air policy lives in the FlightPath sensor).
-- @module dct.ai.pathservice

local pathfind  = require("dct.ai.pathfind")
local tableutil = require("dcsext.table")

--- Default safety margin in meters (1.5 NM): the geometry
-- module's own default for a nil margin, mirrored here so a
-- default-margin caller keys the cache exactly like a caller that
-- passes the default explicitly.
local DEFAULT_MARGIN = 2778

--- The lattice cache: weak-valued, keyed by the composite string
-- `threat_sig .. "#" .. margin`. Weak values, not weak keys:
-- callers hold their sig strings, so weak keys would pin dead
-- entries alive; with weak values a lattice no consumer references
-- is collectable and rebuilt on demand.
local lattice_cache = setmetatable({}, { __mode = "v", })

--- Geometric fingerprint of an obstacle array: the standard string
--- representation of each obstacle's position beside its radius,
--- one entry per obstacle, sorted so the same set in any order
--- yields the same string. Geometry only - no memory keys, no fact
--- identity, and no cost - so two consumers over the same
--- geometric obstacle set fingerprint identically and share one
--- cached lattice. The position's string form carries the
--- fingerprint, so it must be a stable geometric form -
--- `dcsext.vector.Vec3`, what the FlightPath sensor collects - not
--- a bare table, whose string form is its memory address and would
--- defeat cross-consumer reuse.
-- @tparam array obstacles array of `{ position, radius, cost }`;
--   nil fingerprints as the empty set
-- @treturn string the threat signature
local function threat_sig(obstacles)
	local parts = {}

	for _, ob in ipairs(obstacles or {}) do
		parts[#parts + 1] = string.format("%s|%g",
			tostring(ob.position), ob.radius)
	end
	table.sort(parts)
	return table.concat(parts, ";")
end

--- The terminal-independent lattice for one obstacle set and
-- buffer, cached under the composite fingerprint-and-margin key.
-- An unchanged key hands back the same object - every search over
-- the same geometry shares one build - and a changed key rebuilds
-- immediately; a lattice no consumer references is weakly held and
-- collectable. A nil margin defaults exactly as `pathfind.route`
-- defaults it, so a default-margin caller keys the same entry as a
-- caller that passes the default explicitly.
-- @tparam array obstacles array of `{ position, radius, cost }`
-- @param margin [optional] the agent's buffer in meters; defaults
--   to the geometry module's default margin
-- @treturn table the lattice for (threat_sig, margin)
local function lattice(obstacles, margin)
	margin = margin or DEFAULT_MARGIN
	local key = threat_sig(obstacles).."#"..tostring(margin)
	local lat = lattice_cache[key]

	if lat == nil then
		lat = pathfind.lattice(obstacles, margin)
		lattice_cache[key] = lat
	end
	return lat
end

--- Compute an avoidance route through `pathfind.route` with the
-- cached lattice defaulted into `opts`: given the lattice for
-- `(threat_sig(obstacles), opts.margin)`, the result is
-- bit-identical to calling `pathfind.route` with that lattice
-- passed by hand. `opts` is never mutated (nil becomes a fresh
-- table) and `opts.pathanchors` and the zero-distance fast lane
-- pass through to the geometry module untouched.
-- @param origin start position, any table with x and y or x and z
-- @param dest destination, same forms as `origin`
-- @tparam array obstacles array of `{ position, radius, cost }`
-- @param opts [optional] `{ margin, lattice, pathanchors }` as
--   `pathfind.route` takes them; `lattice` defaults to the cached
--   lattice for the obstacle set and margin
-- @usage A caller that already holds the cached lattice (e.g. via
--   `lattice()`) still pays a second `threat_sig` computation
--   inside this defaulting step; fine today, but worth revisiting
--   if a second consumer wants a precomputed-sig form.
-- @treturn array [optional] of route vertices, as `pathfind.route`
-- @treturn number the route's risk in meters, as `pathfind.route`
local function route(origin, dest, obstacles, opts)
	opts = opts or {}

	if opts.lattice == nil then
		local copy = tableutil.shallowCopy(opts)
		copy.lattice = lattice(obstacles, opts.margin)
		opts = copy
	end
	return pathfind.route(origin, dest, obstacles, opts)
end

--- Clear the lattice cache (test hook).
local function reset_cache()
	lattice_cache = setmetatable({}, { __mode = "v", })
end

local _t = {}

--- Geometric fingerprint of an obstacle array; see the function
-- definition.
-- @within dct.ai.pathservice
_t.threat_sig = threat_sig

--- Cached terminal-independent lattice for an obstacle set; see
-- the function definition.
-- @within dct.ai.pathservice
_t.lattice = lattice

--- Route with the cached lattice defaulted into opts; see the
-- function definition.
-- @within dct.ai.pathservice
_t.route = route

--- Clear the lattice cache; see the function definition.
-- @within dct.ai.pathservice
_t.reset_cache = reset_cache

return _t
