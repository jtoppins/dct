-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local Fact  = require("dct.interfaces.Fact")

--- Goal fact to augment the Agent's basic set of goals. These goals can
-- be used to have the Agent target a specific object.
local GoalFact = class("GoalFact", Fact)

--- Constructor.
function GoalFact:__init(goal)
	Fact.__init(self, Fact.TYPES.GOAL)
	self.goal = goal
end

return GoalFact
