-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local check = require("dcsext.check")
local vector = require("dcsext.vector")
local Attribute = require("dct.objects.Attribute")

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
-- @field path       tagged-point route to the node maintained by the
--                   avoidance-route sensor; corners are geometry-only vertices
--                   and the destination is an overfly point
local Fact = class("Fact")

--- Fact types
Fact.TYPES = {
	["GOAL"]        = 1, -- objref (Goal object)
	["NODE"]        = 2, -- <name>, <type>, [<path>]
	["VALUE"]       = 3, -- Value
	["EVENT"]       = 4,
	["CHARACTER"]   = 5, -- <position>, <obj-type>, <obj-name> (CharacterFact)
	["THREAT"]      = 6, -- <position>, <radius>, <obj-name> (ThreatFact)
}

--- Unique fact keys that represent data that should only exist
-- once in the agent's memory
Fact.KEYS = {
	["HEALTH"]        = "health",
	["FUEL"]          = "fuel",
	["BINGO"]         = "bingo",
	["GIVEABLEFUEL"]  = "giveablefuel", -- kg of fuel the agent can give (tankers)
}

Fact.OBJKIND = {
	["AGENT"]   = "Agent",
	["GROUP"]   = "Group",
	["UNIT"]    = "Unit",
	["STATIC"]  = "Static",
	["AIRBASE"] = "Airbase",
	["NODE"]    = "Node",
}

-- (factory resolved dynamically in getObject so test mocks of the
--  DCS globals take effect)

function Fact.__mt.__tostring(fact)
	return string.format("%s(%s) = %s", fact.__clsname or "Fact",
		dcsext.table.getKey(Fact.TYPES, fact.type),
		dcsext.json:encode(fact))
end

--- Constructor.
function Fact:__init(t)
	self.type = dcsext.check.tblkey(t, Fact.TYPES, "Fact.TYPES")
	self:refresh()

	self.OBJKIND = nil
	self.TYPES   = nil
	self.KEYS    = nil
end

--- Set an arbitrary member to an Attribute
function Fact:_set(member, value, confidence)
	self[member] = Attribute(value, confidence)
end

--- Get an arbitrary member.
-- @return value
-- @return confidence
function Fact:_get(member)
	local attr = self[member]

	if attr == nil then
		return nil
	end
	return attr:get()
end

--- Update the Fact's update time. The `updatetime` can be used to see
-- how old the Fact is.
function Fact:refresh()
	self.updatetime = timer.getTime()
end

--- Set the object member of the Fact.
-- @param name the name of the object
-- @param kind the kind of object from Fact.OBJKIND table
-- @param importance how important is the object - usage is
--    context dependant
function Fact:setObject(name, kind, importance)
	self.object  = Attribute(check.string(name), importance)
	self.objkind = dcsext.check.tblkey(kind, Fact.OBJKIND,
					   "Fact.OBJKIND")
end

--- Returns the object instance the fact references by name.
-- @return correctly typed object reference
function Fact:getObject()
	if self.objkind == Fact.OBJKIND.GROUP then
		return Group.getByName(self.object.value)
	elseif self.objkind == Fact.OBJKIND.UNIT then
		return Unit.getByName(self.object.value)
	elseif self.objkind == Fact.OBJKIND.STATIC then
		return StaticObject.getByName(self.object.value)
	elseif self.objkind == Fact.OBJKIND.AIRBASE then
		return Airbase.getByName(self.object.value)
	end
	error("not supported")
end

function Fact:setObjType(objtype, confidence)
	self:_set("objtype", objtype, confidence)
end

function Fact:getObjType()
	return self:_get("objtype")
end

--- Set the position member of the Fact.
-- @param pos the position in Vec3
-- @param confidence how confident the Agent is that the position is
--    accurate
function Fact:setPosition(pos, confidence)
	self:_set("position", vector.Vec3(check.table(pos)), confidence)
end

--- Get the position info from the fact.
-- @return the position table
-- @return the confidence in the position accuracy
function Fact:getPosition()
	return self:_get("position")
end

function Fact:setOwner(owner, confidence)
	self:_set("owner",
		  check.tblkey(owner, coalition.side, "coalition.side"),
		  confidence)
end

function Fact:getOwner()
	return self:_get("owner")
end

function Fact:setValue(value, confidence)
	self:_set("value", value, confidence)
end

function Fact:getValue()
	return self:_get("value")
end

return Fact
