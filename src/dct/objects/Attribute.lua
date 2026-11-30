-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")

--- An abstract container generalizing a property of a fact.
local Attribute = class("Attribute")

function Attribute.__mt.__tostring(attr)
	return string.format("%s = %s",
			     attr.__clsname or "Attribute",
			     dcsext.json:encode(attr))
end

--- Constructor.
function Attribute:__init(value, confidence)
	self.value = value or 0
	self.confidence = dcsext.math.clamp(
				dcsext.check.number(confidence or 1), 0, 1)
end

return Attribute
