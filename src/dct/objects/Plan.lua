-- SPDX-License-Identifier: LGPL-3.0

local class  = require("dcsext.class")
local Action = require("dct.interfaces.Action")

local Plan = class("Plan")

function Plan.__mt.__tostring(tbl)
	return string.format("(G:%s, A:%s, sz:%d)",
		tostring(tbl.goal), tostring(tbl.curaction),
		tbl.actionq:size())
end

--- Constructor.
--
-- @param actions a Queue of worldstate.Action objects the Agent should
--                execute.
-- @param goal worldstate.Goal that the Agent is trying to achieve
function Plan:__init(actions, goal)
	self.actionq   = actions
	self.goal      = goal
	self.curaction = nil
end

--- Return the plan Goal.
--
-- @return worldstate.Goal
function Plan:getGoal()
	return self.goal
end

function Plan:getAction()
	return self.curaction
end

--- Execute plan.
function Plan:execute(agent)
	local action = self.curaction

	if self.actionq:empty() then
		self.goal:complete()
		agent:replan()
		return
	end

	if action == nil then
		self.curaction = self.actionq:peekhead()
		action = self.curaction
		action:enter()
	end

	local rc = action:isComplete()
	if rc ~= Action.Result.CONTINUE then
		self.actionq:pophead()
		self.curaction = nil
		if rc == Action.Result.FAIL then
			agent:replan()
		end
	end
end

return Plan
