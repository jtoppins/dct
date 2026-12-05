-- SPDX-License-Identifier: LGPL-3.0

--- CharacterFact - a fact describing a character (an agent-managed
-- entity) the agent knows about. The agent name and the DCS unit type
-- are wrapped in attributes; position and owner are set at fact-build
-- time, never in the constructor. The agent name doubles as the
-- memory key, which is how actions holding an ATTARGET value resolve
-- the target back to this fact.
local class = require("dcsext.class")
local check = require("dcsext.check")
local Fact = require("dct.interfaces.Fact")
local Attribute = require("dct.objects.Attribute")

local CharacterFact = class("CharacterFact", Fact)

--- Constructor.
-- @param name agent name this fact describes
-- @param importance confidence for the agent-name attribute
-- @param objtype DCS unit type name (e.g. "KC-135")
function CharacterFact:__init(name, importance, objtype)
	Fact.__init(self, Fact.TYPES.CHARACTER)
	self.object  = Attribute(check.string(name), importance)
	self.objtype = Attribute(check.string(objtype))
end

return CharacterFact
