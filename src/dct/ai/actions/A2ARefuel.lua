-- SPDX-License-Identifier: LGPL-3.0

--- A2ARefuel action. Commands the parameterless DCS Refueling task
-- against the tanker the goal names via ATTARGET, then completes
-- once the agent's fuel fact reaches the refuel target and holds
-- formation on the tanker while the agent replans.
-- @classmod dct.ai.actions.A2ARefuel

local class  = require("dcsext.class")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local exec   = require("dcsext.ai.exec")
local tasks  = require("dcsext.ai.tasks")
local Action = require("dct.interfaces.Action")
local Fact   = require("dct.interfaces.Fact")
local utils  = require("dct.ai.utils")

local A2ARefuel = class("A2ARefuel", Action)

--- Formation offset for the post-refuel hold, relative to the
-- tanker group.
local HOLD_POS = { x = -500, y = 100, z = 0, }

--- Command the post-refuel formation hold on the stashed tanker;
-- fires once, on the SUCCESS transition of isComplete(). A tanker
-- that has left the world (or was never stashed) is skipped and
-- the action still succeeds.
-- @param action this action instance
local function hold_on_tanker(action)
	if action._tanker == nil then
		return
	end
	local grp = Group.getByName(action._tanker)
	if grp == nil then
		return
	end

	local task, tasktype = tasks.follow(grp, HOLD_POS)
	action.agent:doTasksForeachGroup({
		exec.wrapTask(task, tasktype),
	})
end

--- Constructor. The completion target defaults from the agent's
-- refuelpct desc key (seeded by the Aircraft sensor) so the
-- completion check never drifts from the deficit math.
-- @param agent the Agent the action is attached to
function A2ARefuel:__init(agent)
	Action.__init(self, agent, 3, {
		-- preconditions
	}, {
		-- effects
		goap.Property(WS.ID.STANCE, WS.STANCE.REFUELING),
	}, 100)

	self.complete = Action.Result.CONTINUE
	-- the refuelpct desc key is seeded by the Aircraft sensor's
	-- setup, which runs before actions are built
	self.tgtFuelState = agent:getDescKey("refuelpct") or 0.85
	self._tanker = nil
end

--- Check the goal's tanker is still usable: its character fact
-- must exist in memory with a position and the tanker group must
-- still have a live airborne unit (plan-time freshness re-check).
-- Giveable-fuel freshness is FindTanker's 600 s responsibility
-- and is deliberately not re-read here.
-- @param goal the goal world state being planned for
-- @return true when the tanker fact and a live airborne tanker
--   group both exist
function A2ARefuel:checkProceduralPreconditions(goal)
	local name = goal:get(WS.ID.ATTARGET).value
	local fact = self.agent:getFact(name)
	if fact == nil or fact.position == nil then
		return false
	end

	local grp = Group.getByName(name)
	if grp == nil then
		return false
	end

	for _, unit in ipairs(grp:getUnits()) do
		if utils.is_unit_live(unit) and unit:inAir() then
			return true
		end
	end
	return false
end

--- Command the DCS Refueling task; setTask semantics replace the
-- GotoTarget route - the route got the group close, tanking takes
-- over. Fails when the goal's character fact has left memory or
-- lost its position; the failure is terminal, a failed entry never
-- completes and the hold is never armed.
function A2ARefuel:enter()
	self.complete = Action.Result.CONTINUE
	local plan = self.agent:getPlan()
	local name = plan:getGoal():WS():get(WS.ID.ATTARGET).value

	local fact = self.agent:getFact(name)
	if fact == nil or fact.position == nil then
		self._tanker = nil
		self.complete = Action.Result.FAIL
		return
	end
	self._tanker = name

	local task, tasktype = tasks.refueling()
	self.agent:doTasksForeachGroup({
		exec.wrapTask(task, tasktype),
	})
end

--- Tracks when the action is complete. On the SUCCESS transition
-- only (detected against the previous result so the formation
-- hold fires exactly once) the Follow hold is commanded on the
-- tanker group, when it still exists. A FAIL from enter is
-- terminal: re-evaluating the fuel fact must not mask a failed
-- entry.
-- @return Action.Result.SUCCESS once the fuel fact reaches the
--   target state, Action.Result.CONTINUE otherwise
function A2ARefuel:isComplete()
	local prev = self.complete
	if prev == Action.Result.FAIL then
		return prev
	end
	local fuelfact = self.agent:getFact(Fact.KEYS.FUEL)
	if fuelfact ~= nil and
	   fuelfact.value.value >= self.tgtFuelState then
		self.complete = Action.Result.SUCCESS
	end

	if self.complete == Action.Result.SUCCESS and
	   prev ~= Action.Result.SUCCESS then
		hold_on_tanker(self)
	end
	return self.complete
end

return A2ARefuel
