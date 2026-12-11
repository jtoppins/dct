-- SPDX-License-Identifier: LGPL-3.0

--- GuardMission - concrete Mission subclass for guard/CAP/CAS missions.
-- @classmod dct.missions.GuardMission

local class = require("dcsext.class")
local Mission = require("dct.missions.Mission")

local GuardMission = class("GuardMission", Mission)

function GuardMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = {}
end

Mission.GuardMission = GuardMission

return GuardMission
