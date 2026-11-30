-- SPDX-License-Identifier: LGPL-3.0

require("dcsext")
require("dct")

local event = require("dct.event")

describe("dct.event", function()
	it("bases DCT event ids past the DCS event space", function()
		local base = math.ceil((world.event.S_EVENT_MAX + 2000) /
				       1000) * 1000

		assert.is_equal(base + 2, event.ID.DCT_EVENT_DEAD)
		assert.is_equal(base + 6,
			event.ID.DCT_EVENT_GOAL_COMPLETE)
	end)

	it("builds events with the requested payload", function()
		local goal = { __clsname = "RTB", }

		local e = event.build.goalComplete(goal)
		assert.is_equal(event.ID.DCT_EVENT_GOAL_COMPLETE, e.id)
		assert.is_equal(goal, e.initiator)
	end)

	it("validates builder arguments", function()
		assert.has_error(function()
			event.build.dead(nil)
		end)
	end)
end)
