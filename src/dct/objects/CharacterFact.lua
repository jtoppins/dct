-- SPDX-License-Identifier: LGPL-3.0

--- CharacterFact - a fact describing a character the agent knows about.
-- The agent name and the DCS unit type are wrapped in attributes; position
-- and owner are set at fact-build time, never in the constructor.
-- The fact owns its memory name:
-- `getKey` composes `kind .. "." .. name`
-- `setFact(fact:getKey(), fact)` rather than hand-building the
-- string, and actions holding an ATTARGET value resolve the target
-- back to this fact through that name.
local class = require("dcsext.class")
local check = require("dcsext.check")
local Fact = require("dct.interfaces.Fact")

local DEFAULT_TYPE = "Unknown"

local CharacterFact = class("CharacterFact", Fact)

--- renders the memory name and the DCS type (e.g.
-- `Unit.Bandit-1 (F-16)`), replacing the interface's JSON dump for
-- character facts
function CharacterFact.__mt.__tostring(fact)
	return string.format("%s (%s)", fact:getKey(), fact:getObjType())
end

--- Constructor.
-- @param name agent name this fact describes
-- @param kind one of Fact.OBJKIND used in decoding the object
--        name string to an object reference.
-- @param importance [optional] how relevant this fact is compared to
--        other facts the Agent knows about.
-- @param objtype [optional] DCS unit type name (e.g. "KC-135") the
--        Attribute confidence value maps to how confident the Agent
--        is in classifying the object of the specified type.
function CharacterFact:__init(name, kind, importance, objtype)
	Fact.__init(self, Fact.TYPES.CHARACTER)
	self:setObject(name, kind, importance)
	self:setObjType(check.string(objtype or DEFAULT_TYPE))
end

--- The fact's Agent-memory index name: the raw object class and the
-- object name. The fact carries the knowledge of how its name is
-- constructed so every composer indexes memory identically.
-- @treturn string the memory name
function CharacterFact:getKey()
	local name, _, kind = self:getObjectName()
	return tostring(kind) .. "." .. tostring(name)
end

return CharacterFact
