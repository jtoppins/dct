-- SPDX-License-Identifier: LGPL-3.0

--- event - DCT custom event definitions.
-- DCT events are DCS event tables with ids beyond the DCS defined
-- `S_EVENT_MAX`. The id base is the next multiple of 1000 past
-- `S_EVENT_MAX + 2000`, giving DCT ids their own non-colliding range.
-- Events are plain tables built by the `event.build` factories and
-- delivered with `dcsext.world.notify`.
-- @module dct.event

local check = require("dcsext.check")

local max = world.event.S_EVENT_MAX or 1000
local eventbase = math.ceil((max + 2000) / 1000) * 1000
local function eventID(num)
	local _x = eventbase + num
	return _x
end
local _event = {}

--- DCT event ids, all past the DCS event id space. Only the ids this
-- branch uses are defined; the attic id values are kept so future
-- ports stay id-compatible.
_event.ID = {
	["DCT_EVENT_DEAD"]           = eventID(2),
	["DCT_EVENT_GOAL_COMPLETE"]  = eventID(6),
}

_event.build = {}

--- Build a dead event.
-- Used to notify the object, obj, is dead.
-- @param obj object sending the dead event
-- @return properly formatted event table
function _event.build.dead(obj)
	check.table(obj)
	local event = {}
	event.id = _event.ID.DCT_EVENT_DEAD
	event.initiator = obj
	return event
end

--- Build a goal complete event.
-- @param goal the Goal object that completed
-- @return properly formatted event table
function _event.build.goalComplete(goal)
	check.table(goal)
	local event = {}
	event.id = _event.ID.DCT_EVENT_GOAL_COMPLETE
	event.initiator = goal
	return event
end

return _event
