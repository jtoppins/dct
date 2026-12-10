-- SPDX-License-Identifier: LGPL-3.0

--- SearchMission - concrete Mission subclass for search missions.
-- @classmod dct.missions.SearchMission

local class = require("dcsext.class")
local Mission = require("dct.missions.Mission")

local SearchMission = class("SearchMission", Mission)

function SearchMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = {}
end

Mission.SearchMission = SearchMission

return SearchMission
