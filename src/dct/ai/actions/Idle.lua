-- SPDX-License-Identifier: LGPL-3.0

--- Idle action. Keeps the Agent idle and never completes, forcing a
-- replan whenever a higher relevance goal appears. Terminal action
-- category: the planner sequences Start (Takeoff) and Move
-- (FlytoNode/FlytoNodeType) ahead of it.
-- @classmod dct.ai.actions.Idle

local class  = require("dcsext.class")
local goap   = require("dcsext.containers.goap")
local exec   = require("dcsext.ai.exec")
local tasks  = require("dcsext.ai.tasks")
local enum   = require("dcsext.enum")
local WS     = require("dct.ai.WorldState")
local Action = require("dct.interfaces.Action")

local Idle = class("Idle", Action)

--- Constructor. Aircraft hold in air: the INAIR precondition matches
-- every other aircraft move action, so with Takeoff composed for
-- every aircraft agent a grounded aircraft plans [Takeoff, Idle] and
-- orbits after takeoff. Agents without the Air attribute plan Idle
-- directly.
-- @param agent the Agent the action is attached to
function Idle:__init(agent)
	local precond = {}
	if agent:hasAttribute("Air") then
		precond = { goap.Property(WS.ID.INAIR, true), }
	end
	Action.__init(self, agent, 1, precond, {
		goap.Property(WS.ID.IDLE, true),
	}, 100)
end

--- Set the Agent's IDLE world state symbol and command the idle
-- task for the agent's category: aircraft orbit at their current
-- position, ground units hold, agents of neither category only set
-- the symbol. Agents without a live position have no point to
-- orbit; the task dispatch is skipped and only the symbol is set.
function Idle:enter()
	local p = self.agent:getPoint()
	if self.agent:hasAttribute("Air") then
		if p ~= nil then
			local s = self.agent:getDescKey("cruisespeed")
			self.agent:doTasksForeachGroup({
				exec.wrapTask(
					tasks.orbit(
					    enum.ORBITPATTERN.CIRCLE,
					    { point = p, altitude = p.y,
					      speed = s })),
			})
		end
	elseif self.agent:hasAttribute("Ground Units") then
		self.agent:doTasksForeachGroup({
			exec.wrapTask(tasks.hold()),
		})
	end

	self.agent:WS():get(WS.ID.IDLE).value = true
end

--- Never complete; we should only ever be executing this action because
-- there is nothing else to do. This forces a higher priority goal to be
-- selected and forces replanning.
--
-- @return Action.Result.CONTINUE, always
function Idle:isComplete()
	return Action.Result.CONTINUE
end

return Idle
