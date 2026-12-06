-- SPDX-License-Identifier: LGPL-3.0

--- Planning sensor. Periodically scores the Agent's goals by relevance
-- and, when a better goal exists, adopts a new plan for it.
-- @classmod dct.ai.sensors.Planning

local class   = require("dcsext.class")
local Queue   = require("dcsext.containers.Queue")
local Timer   = require("dcsext.Timer")
local goap    = require("dcsext.containers.goap")
local Sensor  = require("dct.interfaces.Sensor")
local Plan    = require("dct.objects.Plan")

local UPDATE_TIME = 180

local function maxorder(l, r)
	return l.score > r.score
end

--- Score the agent's goals by relevance, highest score first.
local function score_goals(agent)
	local scored = {}
	local score

	for _, goal in ipairs(agent:goals()) do
		score = goal:relevance(agent)
		if score > 0 then
			table.insert(scored, {
				["score"] = score,
				["goal"]  = goal,
			})
		end
	end
	table.sort(scored, maxorder)
	return scored
end

--- Convert a list of actions into a Queue for the Plan object.
local function list2queue(list)
	local p = Queue()

	for _, action in ipairs(list or {}) do
		p:pushtail(action)
	end
	return p
end

local Planning = class("Planning", Sensor)

--- Constructor.
-- @param agent the Agent the sensor is attached to
function Planning:__init(agent)
	Sensor.__init(self, agent, 70)
	self._timer = Timer(UPDATE_TIME, timer.getTime)
end

--- Periodic update with the back-pressure contract. Whenever a
-- goal scoring pass runs the sensor has done substantial work for
-- this tick, so the pass returns true; the timer is reset and
-- started at the end of the pass, so each later expiry is measured
-- pass-to-pass, and between expiries a plan in hand yields a cheap
-- false early exit. The planless escape is intentional aggressive
-- re-planning: a fresh agent, or one whose plan just completed or
-- failed, re-scores on the next update tick regardless of the
-- timer; the Idle goal scores unconditionally and its action always
-- plans, so a planless pass always adopts one and the planless
-- state is transient (one tick per plan death). The agent's current
-- plan is otherwise kept until the timer expires or a higher
-- scoring goal plans successfully.
--
-- @return boolean; true when a goal scoring pass ran this tick,
--     stopping further sensor processing for this update window
function Planning:update()
	self._timer:update()
	local plan = self.agent:getPlan()

	if plan ~= nil and not self._timer:expired() then
		return false
	end

	for _, entry in ipairs(score_goals(self.agent)) do
		local _, actions = goap.find_plan(self.agent:graph(),
			self.agent:WS(), entry.goal:WS(), nil, nil, true)
		if actions ~= nil then
			if plan ~= nil and plan:getGoal() == entry.goal then
				-- the current goal is still the best goal,
				-- stick with the current plan
				break
			end

			self.agent:replan()
			self.agent:setPlan(Plan(list2queue(actions),
						entry.goal))
			break
		end
	end
	self._timer:reset()
	self._timer:start()
	return true
end

return Planning
