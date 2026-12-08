-- SPDX-License-Identifier: LGPL-3.0

--- ThreatFact - a fact describing a threat the agent must route
-- around. Threats are the obstacles of the FlightPath sensor's route
-- computation: position and radius are the geometry inputs, owner
-- records the coalition for consumers that must tell friend from
-- foe. The class derives from CharacterFact for the shared
-- construction and memory-name knowledge - both are effectively
-- character facts living in different name spaces - but keeps the
-- THREAT role token: the sensor's candidate/obstacle scan keys off
-- the fact type. The `getKey` override prefixes the threat
-- namespace so the same object can also exist as a destination fact
-- later - a SAM site is both an obstacle and a potential target, and
-- the route prices the overlap instead of pruning it away.
local class = require("dcsext.class")
local check = require("dcsext.check")
local Fact = require("dct.interfaces.Fact")
local CharacterFact = require("dct.objects.CharacterFact")

--- Memory-key prefix giving threat facts their own namespace.
local KEYPREFIX = "threat:"

local ThreatFact = class("ThreatFact", CharacterFact)

--- Constructor.
-- @param name group/unit name of the threat object
-- @param kind raw DCS object class of the threat ("Group", "Unit");
--   DCS object classes are separate name spaces (a single-ship
--   group shares its name with its lead unit), so the kind
--   participates in the memory name
-- @param importance confidence for the name attribute
-- @param objtype DCS type name of the threat (e.g. "SAM SR")
-- @param position threat position, a table carrying x, y and z,
--   normalized to a Vec3
-- @param radius threat radius in meters; the literal ring size until
--   a performance database derives it from `objtype`
-- @param owner coalition owning the threat
function ThreatFact:__init(name, kind, importance, objtype, position,
			   radius, owner)
	CharacterFact.__init(self, name, kind, importance, objtype)
	self.type     = Fact.TYPES.THREAT
	self:setPosition(position)
	self:setOwner(owner)
	self.radius   = tonumber(radius)
end

--- The fact's Agent-memory index name in the threat namespace:
-- `"threat:" .. kind .. "." .. name`; a bare-name key could
-- silently drop an obstacle when a same-named threat overwrote it.
-- @treturn string the namespaced memory name
function ThreatFact:getKey()
	return KEYPREFIX .. CharacterFact.getKey(self)
end

function ThreatFact:setRadius(r)
	self.radius = check.number(tonumber(r))
end

function ThreatFact:getRadius()
	return self.radius
end

return ThreatFact
