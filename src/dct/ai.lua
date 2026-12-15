-- SPDX-License-Identifier: LGPL-3.0

--- ai - DCS Agent API.
-- Namespace aggregating the AI submodules:
--
-- * 'Agent` - agent class for controlling AI unit groups

local pkgname = "dct.ai"
local _t = {}

--- Agent class for controlling AI unit groups.
-- @see dct.ai.Agent
_t.Agent    = require(pkgname..".Agent")

--- WorldState class for representing states.
-- @see dct.ai.WorldState
_t.WorldState = require(pkgname..".WorldState")

--- Global registry of Agent component factories.
-- @see dct.ai.Registry
_t.Registry = require(pkgname..".Registry")

--- Built-in Sensor components; auto-registers with the global Registry.
-- @see dct.ai.sensors
_t.sensors = require(pkgname..".sensors")

--- Utility functions relevant to agents.
-- @see dct.ai.utils
_t.utils = require(pkgname..".utils")

--- Threat-avoiding route geometry for the FlightPath sensor.
-- @see dct.ai.pathfind
_t.pathfind = require(pkgname..".pathfind")

--- Content-keyed path service over the route geometry.
-- @see dct.ai.pathservice
_t.pathservice = require(pkgname..".pathservice")

--- Built-in Action components; auto-registers with the global Registry.
-- @see dct.ai.actions
_t.actions = require(pkgname..".actions")

--- Built-in Goal components; auto-registers with the global Registry.
-- @see dct.ai.goals
_t.goals = require(pkgname..".goals")

return _t
