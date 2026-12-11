-- SPDX-License-Identifier: LGPL-3.0

--- EscortMission - concrete Mission subclass for escort missions.
-- @classmod dct.missions.EscortMission

local class = require("dcsext.class")
local Mission = require("dct.missions.Mission")

local EscortMission = class("EscortMission", Mission)

function EscortMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = {}
end

Mission.EscortMission = EscortMission

return EscortMission
