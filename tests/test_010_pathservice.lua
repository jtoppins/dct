-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")

local vector      = require("dcsext.vector")
local pathfind    = require("dct.ai.pathfind")
local pathservice = require("dct.ai.pathservice")

-- mirrors the geometry module's own default buffer (1.5 NM),
-- which the service keys a nil margin under
local DEFAULT_MARGIN = 2778

--- Obstacle ring at world x/z with radius `r`. Positions are
-- Vec3 objects - the form the FlightPath sensor collects from
-- threat facts - because the fingerprint reads the position's
-- string form: a bare table's string form is its address, not
-- its geometry.
local function ob(x, z, r)
	return { position = vector.Vec3.new(x, 0, z), radius = r, }
end

--- Two rings off the start-goal line: a route between the
-- terminals bends around both, so it is never the trivial
-- two-vertex lane. The asymmetry is deliberate - rings centered
-- on the line give A* two equal-cost mirror routes, and its
-- pairs()-ordered tie-break would flip between them across
-- searches, defeating the bit-identity pin.
local function rings()
	return { ob(-5, 3, 4), ob(6, -2, 3), }
end

describe("pathservice", function()
	before_each(function()
		pathservice.reset_cache()
	end)

	describe("threat_sig", function()
		it("fingerprints the same set in any array order",
		function()
			local a = { ob(100, 200, 300), ob(-50, 75, 10),
				    ob(0, 0, 5), }
			local b = { ob(0, 0, 5), ob(100, 200, 300),
				    ob(-50, 75, 10), }
			assert.is_equal(pathservice.threat_sig(a),
					pathservice.threat_sig(b))
		end)

		it("fingerprints only position and radius", function()
			-- extra fields never enter the fingerprint: a
			-- costed, memory-keyed obstacle set and a bare
			-- one over the same geometry fingerprint
			-- identically
			local bare = { ob(100, 200, 300), ob(-50, 75, 10), }
			local priced = {
				{ position = vector.Vec3.new(100, 0, 200),
				  radius = 300, cost = 7, },
				{ position = vector.Vec3.new(-50, 0, 75),
				  radius = 10, cost = 2,
				  key = "threat:Group.SAM-1", },
			}
			assert.is_equal(pathservice.threat_sig(bare),
					pathservice.threat_sig(priced))

			-- cost present vs absent on one identical
			-- obstacle changes nothing either
			local costed = { priced[1] }
			local uncosted = { ob(100, 200, 300) }
			assert.is_equal(
				pathservice.threat_sig(costed),
				pathservice.threat_sig(uncosted))
		end)

		it("fingerprints nil and the empty array identically",
		function()
			assert.is_equal(pathservice.threat_sig(nil),
					pathservice.threat_sig({}))
		end)
	end)

	describe("lattice", function()
		it("returns the identical lattice for an unchanged key",
		function()
			local obs = rings()
			local lat = pathservice.lattice(obs, 1000)
			assert.is_not_nil(lat)
			-- same (sig, margin) hands back the same object:
			-- every search over unchanged geometry shares
			-- one build
			assert.is_equal(lat, pathservice.lattice(obs, 1000))
		end)

		it("rebuilds the lattice when geometry changes",
		function()
			local obs = rings()
			local lat = pathservice.lattice(obs, 0)

			-- either geometric change flips the fingerprint
			-- and rebuilds immediately
			local moved = { ob(-4, 3, 4), ob(6, -2, 3), }
			assert.is_not_equal(lat,
				pathservice.lattice(moved, 0))
			local wider = { ob(-5, 3, 4), ob(6, -2, 5), }
			assert.is_not_equal(lat,
				pathservice.lattice(wider, 0))
		end)

		it("rebuilds the lattice when the margin changes",
		function()
			local obs = rings()
			local lat = pathservice.lattice(obs, 0)
			assert.is_not_equal(lat,
				pathservice.lattice(obs, 1))
		end)

		it("keys a nil margin exactly like the default",
		function()
			local obs = rings()
			-- the service mirrors the geometry module's
			-- default: a nil-margin caller and one passing
			-- the default explicitly share one entry
			local lat = pathservice.lattice(obs, nil)
			assert.is_equal(lat,
				pathservice.lattice(obs, DEFAULT_MARGIN))
		end)

		it("evicts a lattice no consumer references", function()
			local obs = rings()
			local weak = setmetatable({}, { __mode = "v", })

			-- the lattice lives only inside this call: when
			-- it returns, no local, upvalue, or closure of
			-- this test holds it, so the cache's weak value
			-- is its only remaining reference
			local function build()
				weak.ref = pathservice.lattice(obs, 0)
			end
			build()
			collectgarbage("collect")

			-- the unreferenced lattice was collected and its
			-- cache entry dropped with it, so the next
			-- lookup rebuilds and re-caches a fresh instance
			assert.is_nil(weak.ref)
			local rebuilt = pathservice.lattice(obs, 0)
			assert.is_not_nil(rebuilt)
			assert.is_equal(rebuilt,
				pathservice.lattice(obs, 0))
		end)

		it("shares one lattice across separately built arrays",
		function()
			-- the cross-consumer property: two independently
			-- constructed obstacle arrays over the same
			-- geometry fingerprint identically and share
			-- one build
			local a = rings()
			local b = rings()
			assert.is_equal(pathservice.lattice(a, 1500),
				pathservice.lattice(b, 1500))
		end)
	end)

	describe("route", function()
		it("routes bit-identically to pathfind.route by hand",
		function()
			local obs = rings()
			local origin = { x = -20, y = 0, z = 0, }
			local dest = { x = 20, y = 0, z = 0, }
			local m, k = 0, 2

			local direct, drisk = pathfind.route(origin, dest,
				obs,
				{ margin = m,
				  lattice = pathservice.lattice(obs, m),
				  pathanchors = k, })
			local served, srisk = pathservice.route(origin,
				dest, obs,
				{ margin = m, pathanchors = k, })

			-- non-trivial: the route bends around both rings
			assert.is_true(#direct > 2)
			assert.is_equal(#direct, #served)
			assert.is_equal(drisk, srisk)
			for i = 1, #direct do
				assert.is_equal(direct[i].kind,
					served[i].kind)
				assert.is_equal(direct[i].pos.x,
					served[i].pos.x)
				assert.is_equal(direct[i].pos.y,
					served[i].pos.y)
			end
		end)

		it("leaves opts untouched and accepts nil opts",
		function()
			local obs = rings()
			local origin = { x = -20, y = 0, z = 0, }
			local dest = { x = 20, y = 0, z = 0, }
			local opts = { margin = 1500, pathanchors = 3, }
			local verts = pathservice.route(origin, dest, obs,
				opts)

			assert.is_not_nil(verts)
			-- the lattice defaults onto a copy: the caller's
			-- opts keeps exactly the keys it was built with
			assert.is_nil(opts.lattice)
			assert.is_equal(1500, opts.margin)
			assert.is_equal(3, opts.pathanchors)

			-- nil opts: every default resolved by the service
			local bare, risk = pathservice.route(origin, dest,
				obs)
			assert.is_not_nil(bare)
			assert.is_true(#bare >= 2)
			assert.is_true(type(risk) == "number")
		end)
	end)
end)
