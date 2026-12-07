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
	self.value = value == nil and 0 or value
	local c = confidence
	if c == nil then c = 1 else c = tonumber(c) end
	self.confidence = dcsext.math.clamp(
				dcsext.check.number(c), 0, 1)
end

function Attribute:get()
	return self.value, self.confidence
end

return Attribute
