-- SPDX-License-Identifier: LGPL-3.0

--- systems - higher level systems built on library primitives.
-- Namespace aggregating the system submodules:
--
-- * `AgentTracker` - tracks Agents managing unit groups

local pkgname = "dct.systems"
local _t = {}

--- Tracks group leaders managing unit groups.
-- @see dct.systems.AgentTracker
_t.AgentTracker = require(pkgname..".AgentTracker")

--- Thin lookup store for CharacterFacts.
-- @see dct.systems.TargetStore
_t.TargetStore = require(pkgname..".TargetStore")

--- Manages Mission lifecycle and dispatches goal completion.
-- @see dct.systems.MissionStore
_t.MissionStore = require(pkgname..".MissionStore")

return _t
