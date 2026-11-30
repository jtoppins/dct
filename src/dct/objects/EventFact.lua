-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local Fact  = require("dct.interfaces.Fact")

--- Agent received an event from the world and needs to react to it.
local EventFact = class("EventFact", Fact)

--- Constructor.
function EventFact:__init(event)
	Fact.__init(self, Fact.TYPES.EVENT)
	self.event = event
end

return EventFact
