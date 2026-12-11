-- SPDX-License-Identifier: LGPL-3.0

--- missions - Missions API.
-- Namespace aggregating the missions submodules:
--
-- * 'Mission` - base class from which other concrete classes derive

local pkgname = "dct.missions"
local _t = {}

--- Mission class for coordinating assigned agents.
-- @see dct.missions.Mission
_t.Mission = require(pkgname..".Mission")

--- AttackMission concrete Mission subclass.
-- @see dct.missions.AttackMission
_t.AttackMission = require(pkgname..".AttackMission")

--- GuardMission concrete Mission subclass.
-- @see dct.missions.GuardMission
_t.GuardMission = require(pkgname..".GuardMission")

--- SearchMission concrete Mission subclass.
-- @see dct.missions.SearchMission
_t.SearchMission = require(pkgname..".SearchMission")

--- EscortMission concrete Mission subclass.
-- @see dct.missions.EscortMission
_t.EscortMission = require(pkgname..".EscortMission")

--- TransportMission concrete Mission subclass.
-- @see dct.missions.TransportMission
_t.TransportMission = require(pkgname..".TransportMission")

return _t
