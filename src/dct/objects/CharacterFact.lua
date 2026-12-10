-- SPDX-License-Identifier: LGPL-3.0

--- CharacterFact - a fact describing a character the agent knows about.
-- The agent name and the DCS unit type are wrapped in attributes; position
-- and owner are set at fact-build time, never in the constructor.
-- The fact owns its memory name:
-- `getKey` composes `kind .. "." .. name`
-- `setFact(fact:getKey(), fact)` rather than hand-building the
-- string, and actions holding an ATTARGET value resolve the target
-- back to this fact through that name.
--
-- Strike targeting rides on two optional members set at
-- construction: `weapontype`, the mission-env `Weapon.flag` value
-- the strike tasks employ, and `radiofreq`, the tactical frequency
-- in Hz the move leg tunes (a plain number; different DCS APIs use
-- different bases and the Hz value stays fixed).
-- @classmod dct.objects.CharacterFact
local class = require("dcsext.class")
local check = require("dcsext.check")
local Fact = require("dct.interfaces.Fact")
local dcsworld = require("dcsext.world")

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
-- @param weapontype [optional] mission-env `Weapon.flag` value the
--        strike tasks against this fact employ
-- @param radiofreq [optional] tactical frequency in Hz the move leg
--        tunes when routing to this fact
function CharacterFact:__init(name, kind, importance, objtype,
			      weapontype, radiofreq)
	Fact.__init(self, Fact.TYPES.CHARACTER)
	self:setObject(name, kind, importance)
	self:setObjType(check.string(objtype or DEFAULT_TYPE))
	if weapontype ~= nil then
		self:setWeapontype(weapontype)
	end
	if radiofreq ~= nil then
		self:setRadiofreq(radiofreq)
	end
end

--- The fact's Agent-memory index name: the raw object class and the
-- object name. The fact carries the knowledge of how its name is
-- constructed so every composer indexes memory identically.
-- @treturn string the memory name
function CharacterFact:getKey()
	local name, _, kind = self:getObjectName()
	return tostring(kind) .. "." .. tostring(name)
end

--- Set the weapon type member of the Fact.
-- @param weapontype mission-env `Weapon.flag` value (a number; the
--   enumerators are never redefined locally)
function CharacterFact:setWeapontype(weapontype)
	self:_set("weapontype", check.number(weapontype))
end

--- Get the weapon type member of the Fact.
-- @treturn the `Weapon.flag` value, or nil when the fact carries
--   none
function CharacterFact:getWeapontype()
	return self:_get("weapontype")
end

--- Set the tactical frequency the move leg tunes when routing to
-- this fact.
-- @param radiofreq frequency in Hz (canonical; consumed as-is by
--   the radio command)
function CharacterFact:setRadiofreq(radiofreq)
	self.radiofreq = check.number(radiofreq)
end

--- Get the tactical frequency member of the Fact.
-- @treturn the frequency in Hz, or nil when the fact carries none
function CharacterFact:getRadiofreq()
	return self.radiofreq
end

--- Per-kind liveness predicates, dispatched by `isAlive`. AGENT
-- facts resolve through the tracker's singleton registry, UNIT and
-- GROUP through dcsext.world's liveness helpers, STATIC is an
-- exists-check, and AIRBASE has no object-level liveness in DCS
-- (runway judgment is the mission's).
local is_alive = {
	[Fact.OBJKIND.AGENT] = function(fact)
		local agent = fact:getObject()
		return agent ~= nil and not agent:isDead()
	end,
	[Fact.OBJKIND.UNIT] = function(_, name)
		return dcsworld.unit.isAlive(Unit.getByName(name))
	end,
	[Fact.OBJKIND.GROUP] = function(_, name)
		return dcsworld.group.isAlive(Group.getByName(name))
	end,
	[Fact.OBJKIND.STATIC] = function(_, name)
		local obj = StaticObject.getByName(name)
		return obj ~= nil and obj:isExist()
	end,
	[Fact.OBJKIND.AIRBASE] = function()
		return true
	end,
}

--- Is the object this fact describes still alive?
-- See the per-kind dispatch table for the semantics; a kind with no
-- predicate reports not alive.
-- @treturn bool true when the described object is alive
function CharacterFact:isAlive()
	local name, _, kind = self:getObjectName()
	local fn = is_alive[kind]
	if fn == nil then
		return false
	end
	return fn(self, name)
end

return CharacterFact
