-- SPDX-License-Identifier: LGPL-3.0

--- A2ARefuel action. Waits for the receiver to close to join-up range
-- on the FlytoTarget route, then commands the parameterless DCS
-- Refueling task against the tanker the goal names via ATTARGET, and
-- completes once the agent's fuel fact reaches the refuel target,
-- holding formation on the tanker while the agent replans.
-- @classmod dct.ai.actions.A2ARefuel

local class  = require("dcsext.class")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local exec   = require("dcsext.ai.exec")
local tasks  = require("dcsext.ai.tasks")
local vector = require("dcsext.vector")
local Action = require("dct.interfaces.Action")
local Fact   = require("dct.interfaces.Fact")
local utils  = require("dct.ai.utils")

local A2ARefuel = class("A2ARefuel", Action)

--- Formation offset for the post-refuel hold, relative to the
-- tanker group.
local HOLD_POS = { x = 1852, y = 152.4, z = -152.4, }

-- Join-up range for the Refueling task. The in-range threshold is
-- terminal-action policy: the FlytoX move actions complete when the
-- route is commanded, so each terminal action picks its own range
-- (5NM here, a future attack action may use 40NM).
local JOINUP_DIST = 9300 -- 5NM in meters

--- On-task fuel for the join-up and formation hold, in kg: a small
-- fixed expenditure - the tanking-time estimate is deferred until a
-- tanking-rate figure exists rather than guessed. Never a gain: the
-- receiver's tanking is a fuel gain and must not price negative
-- (the A* is not negative-edge-safe).
local HOLD_OVERHEAD = 50

--- Command the post-refuel formation hold on the stashed tanker;
-- fires once, on the SUCCESS transition of isComplete(). A tanker
-- that has left the world, or whose fact left memory, is skipped and
-- the action still succeeds: the group resolves through the stashed
-- fact's object name.
-- @param action this action instance
local function hold_on_tanker(action)
	if action._tanker == nil then
		return
	end
	local fact = action.agent:getFact(action._tanker)
	if fact == nil then
		return
	end
	local grp = fact:getObject()
	if grp == nil then
		return
	end

	local task, tasktype = tasks.follow(grp, HOLD_POS)
	action.agent:doTasksForeachGroup({
		exec.wrapTask(task, tasktype),
	})
end

--- Command the DCS Refueling task once the receiver has closed to
-- the join-up range of the position snapshot taken in enter(). The
-- tanker fact must still be in memory: a fact that left memory fails
-- the action, so the plan replans instead of tasking against a
-- stale point. Nothing is commanded while the receiver has no live
-- position or is still outside the range, so the FlytoTarget route
-- keeps flying. A nil tanker (an isComplete() poll before enter())
-- is a no-op.
-- @param action this action instance
local function command_refuel(action)
	if action._tanker == nil or action._tgtpos == nil then
		return
	end

	local fact = action.agent:getFact(action._tanker)
	if fact == nil or fact:getPosition() == nil then
		action.complete = Action.Result.FAIL
		return
	end

	local pos = action.agent:getPoint()
	if pos == nil then
		return
	end
	if vector.distance(vector.Vec3(pos), action._tgtpos) >
	   JOINUP_DIST then
		return
	end

	local task, tasktype = tasks.refueling()
	action.agent:doTasksForeachGroup({
		exec.wrapTask(task, tasktype),
	})
	action._taskcmd = true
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
	self._tgtpos = nil
	self._taskcmd = false
end

--- Check the goal's tanker is still usable: its character fact
-- must exist in memory with a position and the tanker group must
-- still have a live airborne unit (plan-time freshness re-check).
-- The goal's ATTARGET value is the fact's memory name; the DCS
-- group resolves through the fact's object name.
-- Giveable-fuel freshness is FindTanker's 600 s responsibility
-- and is deliberately not re-read here. The mission fuel check
-- covers the outbound burn, this terminal's on-task cost, and the
-- minimum reserve - no return leg: the refuel plan ends at the
-- tanker and the mission's return belongs to the mission's own
-- plan (the old move-side STANCE guess, now this terminal's
-- knowledge).
-- @param goal the goal world state being planned for
-- @return true when the tanker fact and a live airborne tanker
--   group both exist and the mission is fuel-feasible
function A2ARefuel:checkProceduralPreconditions(goal)
	local key = goal:get(WS.ID.ATTARGET).value
	local fact = self.agent:getFact(key)
	if fact == nil or fact:getPosition() == nil then
		return false
	end

	local grp = fact:getObject()
	if grp == nil then
		return false
	end

	local usable = false
	for _, unit in ipairs(grp:getUnits()) do
		if utils.is_unit_live(unit) and unit:inAir() then
			usable = true
			break
		end
	end
	if not usable then
		return false
	end

	return utils.mission_reachable(self.agent, fact, self:cost(),
					false)
end

--- On-task fuel expenditure for the GOAP plan cost: the join-up and
-- formation hold overhead - fuel expended, never a gain (the
-- receiver's tanking is a fuel gain and must not price negative),
-- and agent-level context only (the A* calls cost() with no
-- arguments).
-- @return number the join-up and hold expenditure in kg
function A2ARefuel:cost()
	return HOLD_OVERHEAD
end

--- Snapshot the tanker fact position and leave the FlytoTarget route
-- in place: no tasking is commanded here. The Refueling task is
-- commanded from isComplete(), once the receiver has closed to the
-- join-up range of the snapshot, where setTask semantics replace the
-- route - the route got the group close, tanking takes over. Fails
-- when the goal's character fact has left memory or lost its
-- position; the failure is terminal, a failed entry never completes
-- and the hold is never armed.
function A2ARefuel:enter()
	self.complete = Action.Result.CONTINUE
	self._taskcmd = false
	local plan = self.agent:getPlan()
	local key = plan:getGoal():WS():get(WS.ID.ATTARGET).value

	local fact = self.agent:getFact(key)
	if fact == nil or fact:getPosition() == nil then
		self._tanker = nil
		self._tgtpos = nil
		self.complete = Action.Result.FAIL
		return
	end
	self._tanker = key
	self._tgtpos = vector.Vec3(fact:getPosition())
end

--- Tracks when the action is complete. The fuel fact is checked
-- first, so an agent already at the refuel target completes without
-- needing to close; otherwise the parameterless Refueling task is
-- commanded once, on the first poll inside the join-up range, and
-- the FlytoTarget route keeps flying until then. On the SUCCESS
-- transition only (detected against the previous result so the
-- formation hold fires exactly once) the Follow hold is commanded on
-- the tanker group, when it still exists. A FAIL from enter, or from
-- the tanker fact leaving memory before join-up, is terminal:
-- re-evaluating the fuel fact must not mask it.
-- @return Action.Result.SUCCESS once the fuel fact reaches the
--   target state, Action.Result.FAIL when the tanker fact has left
--   memory, Action.Result.CONTINUE otherwise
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

	if self.complete ~= Action.Result.SUCCESS and
	   not self._taskcmd then
		command_refuel(self)
	end

	if self.complete == Action.Result.SUCCESS and
	   prev ~= Action.Result.SUCCESS then
		hold_on_tanker(self)
	end
	return self.complete
end

return A2ARefuel
