-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local Fact  = require("dct.interfaces.Fact")
local Attribute = require("dct.objects.Attribute")

--- Value representing something.
local ValueFact = class("ValueFact", Fact)

--- Constructor.
function ValueFact:__init(val, conf)
	Fact.__init(self, Fact.TYPES.VALUE)
	self.value = Attribute(val, conf)
end

return ValueFact
