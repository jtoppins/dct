-- SPDX-License-Identifier: LGPL-3.0

--- TransportMission - concrete Mission subclass for transport missions.
-- @classmod dct.missions.TransportMission

local class = require("dcsext.class")
local Mission = require("dct.missions.Mission")

local TransportMission = class("TransportMission", Mission)

function TransportMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = {}
end

Mission.TransportMission = TransportMission

return TransportMission
