-- SPDX-License-Identifier: LGPL-3.0

--- AttackMission - concrete Mission subclass for strike missions.
-- @classmod dct.missions.AttackMission

local class = require("dcsext.class")
local Mission = require("dct.missions.Mission")

local AttackMission = class("AttackMission", Mission)

function AttackMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = {}
end

Mission.AttackMission = AttackMission

return AttackMission
