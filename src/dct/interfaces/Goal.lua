-- SPDX-License-Identifier: LGPL-3.0

local class      = require("dcsext.class")
local Observable = require("dcsext.interfaces.Observable")

-- A simple Goal interface that represents a desired world state.
local Goal = class("Goal", Observable)

function Goal.__mt.__tostring(tbl)
	return tbl.__clsname or "__unknown__"
end

--- Constructor.
function Goal:__init(desiredws, weight, iaus)
	Observable.__init(self)
	self.desiredws = desiredws
	self.iaus = iaus
	self.weight = weight or 1
end

function Goal:WS()
	return self.desiredws
end

function Goal:complete()
	self:notify(dct.event.build.goalComplete(self))
end

--- Calculates the relevance of a goal for a particular agent's
-- current state.
--
-- @return number the priority at which this goal should be
--  considered, higher is more important. Zero disables the goal.
function Goal:relevance(agent)
	local score = self.weight

	if self.iaus then
		score = score * self.iaus:score(agent)
	end
	return score
end

return Goal
