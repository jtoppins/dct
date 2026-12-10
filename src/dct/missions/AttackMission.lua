-- SPDX-License-Identifier: LGPL-3.0

--- AttackMission - concrete Mission subclass for strike missions.
-- The strike is one goal: Attack binds ATTARGET to this mission's
-- injected slot (mission_intel0) and desires TARGETDEAD, and the
-- planner composes the rest - FlytoTarget's move leg, then the
-- terminal employ, Bombing or AttackRunway, band-mates for the same
-- TARGETDEAD symbol discriminated by fact kind at plan time. The
-- mission owns only the goal binding; the fact's own key is never
-- used as the ATTARGET value, keeping the injected-slot contract.
-- @classmod dct.missions.AttackMission

local class   = require("dcsext.class")
local Mission = require("dct.missions.Mission")
local Attack  = require("dct.ai.goals.Attack")

local AttackMission = class("AttackMission", Mission)

--- Constructor.
-- @param id mission ID assigned by the caller
-- @param targetKey key into the target store identifying a
--   CharacterFact
-- @param policy mission policy table
-- @param targetStore injected dct.systems.TargetStore
function AttackMission:__init(id, targetKey, policy, targetStore)
	Mission.__init(self, id, targetKey, policy, targetStore)
	self._goals = { Attack(self._injectedTargetKey) }
end

Mission.AttackMission = AttackMission

return AttackMission
