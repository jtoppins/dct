-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")

--- A generic data-structure that represents a piece of knowledge
-- the agent has about the world.
--
-- @field type of fact object
-- @field updatetime last time the fact was updated
--
-- Attributes a fact can have:
-- @field object     reference to object, confidence is how relevant the
--                   object is to the agent
-- @field objtype    type of object being referenced
-- @field position   vector3D
-- @field direction  vector3D
-- @field owner      which coalition owns the object coalition.side
-- @field event      reference to event object
-- @field value      value representing something
-- @field path       a DCS compatible route table providing a valid path to
--                   the node
local Fact = class("Fact")

--- Fact types
Fact.TYPES = {
	["GOAL"]        = 1, -- objref (Goal object)
	["NODE"]        = 2, -- <name>, <type>, [<path>]
	["VALUE"]       = 3, -- Value
	["EVENT"]       = 4,
	["CHARACTER"]   = 5, -- <position>, <obj-type>, <obj-name> (CharacterFact)
}

--- Unique fact keys that represent data that should only exist
-- once in the agent's memory
Fact.KEYS = {
	["HEALTH"]        = "health",
	["FUEL"]          = "fuel",
	["BINGO"]         = "bingo",
	["GIVEABLEFUEL"]  = "giveablefuel", -- kg of fuel the agent can give (tankers)
}

function Fact.__mt.__tostring(fact)
	return string.format("%s(%s) = %s", fact.__clsname or "Fact",
		dcsext.table.getKey(Fact.TYPES, fact.type),
		dcsext.json:encode(fact))
end

--- Constructor.
function Fact:__init(t)
	self.type       = dcsext.check.tblkey(t, Fact.TYPES, "Fact.TYPES")
	self.updatetime = timer.getTime()
end

return Fact
