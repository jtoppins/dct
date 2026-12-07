-- SPDX-License-Identifier: LGPL-3.0

--- objects - DCT Object classes.
-- Namespace aggregating the objects submodules:
--
-- * `Attribute` - associates a value with a confidence factor
-- * `CharacterFact` - represents a character memory fact
-- * `EventFact` - represents an event memory fact
-- * `GoalFact` - represents a goal memory fact
-- * `NodeFact` - represents a location (aka node) memory fact
-- * `Plan` - represents an action plan
-- * `ThreatFact` - represents a threat memory fact
-- * `ValueFact` - represents a value memory fact

local pkgname = "dct.objects"
local _t = {}

--- A value associated with a confidence factor.
_t.Attribute = require(pkgname..".Attribute")

--- A fact describing a known character (agent name and DCS type).
_t.CharacterFact = require(pkgname..".CharacterFact")

--- A fact recording a DCT event.
_t.EventFact = require(pkgname..".EventFact")

--- A fact carrying a Goal for the Agent to consider.
_t.GoalFact = require(pkgname..".GoalFact")

--- A fact describing a named location node.
_t.NodeFact = require(pkgname..".NodeFact")

--- An ordered queue of Actions working toward a Goal.
_t.Plan = require(pkgname..".Plan")

--- A fact describing a known threat the agent routes around.
_t.ThreatFact = require(pkgname..".ThreatFact")

--- A fact carrying an arbitrary value.
_t.ValueFact = require(pkgname..".ValueFact")

return _t
