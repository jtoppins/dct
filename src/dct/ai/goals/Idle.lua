-- SPDX-License-Identifier: LGPL-3.0

--- Idle goal in case nothing else is applicable. Its weight is low
-- enough that it only wins when no other goal scores.
-- @classmod dct.ai.goals.Idle

local class = require("dcsext.class")
local goap  = require("dcsext.containers.goap")
local WS    = require("dct.ai.WorldState")
local Goal  = require("dct.interfaces.Goal")

local Idle = class("Idle", Goal)

--- Constructor. The desired world state is IDLE set to true with a
-- weight of 0.001 so the goal is selected only when nothing else scores.
function Idle:__init()
	Goal.__init(self, goap.WorldState({
		goap.Property(WS.ID.IDLE, true),
	}), 0.001)
end

return Idle
