-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local check = require("dcsext.check")
local Fact  = require("dct.interfaces.Fact")
local Attribute = require("dct.objects.Attribute")

--- Represents a point/area in the world the agent knows about. Optionally
-- can have a path to the node.
local NodeFact = class("NodeFact", Fact)

NodeFact.TYPES = {
	["INVALID"]    = 0,
	["HOMEBASE"]   = 1,
}

--- Constructor.
function NodeFact:__init(node, importance, ntype, path)
	Fact.__init(self, Fact.TYPES.NODE)
	self.object  = Attribute(node, importance)
	self.objtype = Attribute(check.tblkey(ntype, NodeFact.TYPES,
				 "NodeFact.TYPES"))
	self.path    = path
	self.TYPES   = nil
end

return NodeFact
