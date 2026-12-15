-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local check = require("dcsext.check")
local vector = require("dcsext.vector")
local singleton = require("dcsext.singleton")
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
--                   FlightPath sensor; corners are geometry-only vertices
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

--- Path-needed mark states: small integers so the mark serializes
-- with the fact. `ONCE` paths the fact once, then clears the mark;
-- `CONTINUOUS` keeps a path valid across TTL expiry and
-- fact-generation bumps; `NOW` is the agent's current objective -
-- serviced before every other marked fact, and set only by
-- adoption (`FlightPath:onReplan`), which demotes the previously
-- tracked destination, so exactly one fact per agent carries it.
-- Sensors and missions must never mark `NOW`. `Fact:getPathNeeded()`
-- normalizes an unset or invalid mark to `Fact.PATH.OFF`, so an
-- unmarked fact is indistinguishable from an explicitly off one.
Fact.PATH = {
	["OFF"]        = 0, -- do not path this fact
	["ONCE"]       = 1, -- path it once, then clear the mark
	["CONTINUOUS"] = 2, -- keep a valid path, revalidate on TTL
	["NOW"]        = 3, -- current objective, serviced first
}

--- Unique fact keys that represent data that should only exist
-- once in the agent's memory
Fact.KEYS = {
	["HEALTH"]        = "health",
	["FUEL"]          = "fuel",
	["BINGO"]         = "bingo",
	["GIVEABLEFUEL"]  = "giveablefuel", -- kg of fuel the agent can give (tankers)
	["AMMO"]          = "ammo",         -- store counts (gun/aa/ag counts)
}

Fact.OBJKIND = {
	["AGENT"]   = "Agent",
	["GROUP"]   = "Group",
	["UNIT"]    = "Unit",
	["STATIC"]  = "Static",
	["AIRBASE"] = "Airbase",
	["NODE"]    = "Node",
}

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
	self.PATH    = nil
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

function Fact:lastUpdated()
	return self.updatetime
end

function Fact:getType()
	return self.type
end

--- Set the object member of the Fact.
-- @param name the name of the object
-- @param kind the kind of object from Fact.OBJKIND table
-- @param importance how important is the object - usage is
--    context dependant
function Fact:setObject(name, kind, importance)
	self:_set("object", check.string(name), importance)
	self._objkind = dcsext.check.tblkey(kind, Fact.OBJKIND,
					   "Fact.OBJKIND")
end

--- Get the object member of the Fact.
-- @return name of object
-- @return importance of object
-- @return kind of object
function Fact:getObjectName()
	local name, importance = self:_get("object")
	return name, importance, self._objkind
end

function Fact:getObjectKind()
	return self._objkind
end

--- Returns an object reference to the object referenced by name
--  in the fact.
-- (factory resolved dynamically in getObject so test mocks of the
--  DCS globals take effect)
-- AGENT names resolve through the agent tracker's singleton
-- registry, so any fact type can hold an agent member: nil until
-- a tracker is constructed, never an error.
-- @return correctly typed object reference, or nil when an AGENT
--   fact's tracker is not constructed
function Fact:getObject()
	local name, _, kind = self:getObjectName()

	if kind == Fact.OBJKIND.AGENT then
		-- AGENT names resolve through the dcsext singleton
		-- registry; nil until a tracker is constructed,
		-- never an error
		local tracker = singleton.getSingleton("AgentTracker")
		if tracker == nil then
			return nil
		end
		return tracker:getAgent(name)
	end
	if kind == Fact.OBJKIND.GROUP then
		return Group.getByName(name)
	elseif kind == Fact.OBJKIND.UNIT then
		return Unit.getByName(name)
	elseif kind == Fact.OBJKIND.STATIC then
		return StaticObject.getByName(name)
	elseif kind == Fact.OBJKIND.AIRBASE then
		return Airbase.getByName(name)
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

function Fact:setPath(p)
	if p == nil then
		self.path = nil
	else
		self.path = check.table(p)
	end
end

function Fact:getPath()
	return self.path
end

--- Set the fact's path-needed mark: the agent-relative request
-- stating whether a path to this fact should be computed. The mark
-- lives on the fact but is only ever changed through
-- `Agent:markPath`; mutating it directly is a contract violation
-- (it changes the mark without a generation bump and leaves cached
-- derivations stale with no error raised).
-- @param state one of the `Fact.PATH` states; any other value
--   (including nil) is stored as `Fact.PATH.OFF` - the setter
--   never throws, so an invalid mark cannot make an unmarked fact
--   look marked
-- @return none
function Fact:setPathNeeded(state)
	if state == Fact.PATH.ONCE or state == Fact.PATH.CONTINUOUS or
	   state == Fact.PATH.NOW then
		self.pathneeded = state
	else
		self.pathneeded = Fact.PATH.OFF
	end
end

--- Get the fact's path-needed mark. An unset or invalid mark
-- normalizes to `Fact.PATH.OFF`, so an unmarked fact is
-- indistinguishable from an explicitly off one.
-- @return one of the `Fact.PATH` states
function Fact:getPathNeeded()
	local state = self.pathneeded

	if state ~= Fact.PATH.ONCE and state ~= Fact.PATH.CONTINUOUS and
	   state ~= Fact.PATH.NOW then
		return Fact.PATH.OFF
	end
	return state
end

-- Members a fact snapshot must not carry: the agent-relative
-- route members (`path`, `retpath` and the `pathneeded` mark - a
-- fresh per-agent snapshot is unmarked and routeless until its own
-- marker recomputes them) and the class metadata constants that
-- the constructor's instance nil-out already keeps off instances,
-- skipped here as well so a subclass that forgets its own nil-out
-- cannot leak its class tables into agent memory.
local copy_skip = {
	["path"]        = true,
	["retpath"]     = true,
	["pathneeded"]  = true,
	["TYPES"]       = true,
	["KEYS"]        = true,
	["OBJKIND"]     = true,
	["PATH"]        = true,
}

--- Return a member-wise shallow copy of this fact: the private
-- per-agent snapshot `Mission:copyFacts` injects into agent memory,
-- so agent memory is what this agent knows rather than a window
-- into shared fact space. Every raw instance entry carries over -
-- including subclass extras (NodeFact, CharacterFact and ThreatFact
-- fields) and the method entries dcsext class instantiation copies
-- into each instance - except the members in `copy_skip` above.
-- Nested tables (Attribute members, Vec3 values, `_props`) are
-- shared references: writes go through the setters, which replace
-- rather than mutate, and the clone shares the source's metatable,
-- so class rendering and managed-property lookup behave
-- identically.
-- @return Fact a new fact table of the same class
function Fact:copy()
	local copy = {}
	for k, v in pairs(self) do
		if not copy_skip[k] then
			copy[k] = v
		end
	end
	return setmetatable(copy, getmetatable(self))
end

return Fact
