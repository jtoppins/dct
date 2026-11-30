-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local Fact  = require("dct.interfaces.Fact")

--- Goal fact. The Agent's entire set of Goals is stored in its memory
-- as GoalFacts, whether composed at setup or added at runtime. Runtime
-- GoalFacts can be used to have the Agent target a specific object.
local GoalFact = class("GoalFact", Fact)

--- Constructor.
function GoalFact:__init(goal)
	Fact.__init(self, Fact.TYPES.GOAL)
	self.goal = goal
end

return GoalFact
