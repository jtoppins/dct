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

return _t
