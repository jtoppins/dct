-- SPDX-License-Identifier: LGPL-3.0

--- AgentTracker
-- Monitors DCS birth events and attaches a 'group leader' agent to groups
-- when isGrpValid method returns true. The tracker also runs tracked agents'
-- periodic update function. Agents are stored by group name.
-- @classmod dct.systems.AgentTracker

local class = require("dcsext.class")
local Command = require("dcsext.interfaces.Command")
local EventHandler = require("dcsext.interfaces.EventHandler")
local Agent = require("dct.ai.Agent")

local AgentTracker = class("AgentTracker", EventHandler)

--- Constructor.
function AgentTracker:__init(updateRate)
	Command.__init(self, updateRate)
	EventHandler.__init(self)
	self.requeueOnError = true
	self._agents = {}
	self._pending = {}

	self:_overridehandlers({
		[world.event.S_EVENT_BIRTH] = self.handleBirth,
	})
end

--- Register the tracker as an event handler and schedule its
-- periodic updates with the DCS scheduler.
function AgentTracker:register()
	EventHandler.register(self)
	Command.register(self)
end

--- Register a group leader for every AI controlled aircraft unit group.
-- This function is intended to be overridden.
-- @return boolean true if the group is valid
function AgentTracker:isGrpValid(grp)
	if grp == nil or dcsext.world.group.isPlayer(grp) then
		return false
	end
	return true
end

--- An Agent object is composed of a lot of subcomponents, this method
-- provides a custom way of constructing the Agent object.
-- @param grp the DCS group reference
-- @return an Agent instance, or nil if grp is nil
function AgentTracker:buildAgent(grp)
	local agent = Agent.fromGroup(grp)
	if agent == nil then
		return nil
	end
	agent:addSensor("Planning")
	agent:addGoal("Idle")
	agent:addAction("Idle")
	agent:setup()
	return agent
end

--- Listens for DCS Birth events, queues any group names as pending
--- to keep the event handler quick.
function AgentTracker:handleBirth(event)
	local unit = event.initiator
	local grp = (unit ~= nil and type(unit.getGroup) == "function") and
			unit:getGroup()

	if not grp then
		return
	end

	local grpname = grp:getName()

	if self._agents[grpname] ~= nil or
	   self._pending[grpname] ~= nil then
		return
	end

	self._pending[grpname] = true
end

--- Adds an Agent to the tracker.
function AgentTracker:add(agent)
	if agent == nil then
		return
	end

	local name = agent:getName()

	if self._agents[name] ~= nil then
		self._logger:error("dropping Agent(%s), already exists",
				   name)
	end
	self._agents[name] = agent
end

--- Removes an Agent from the tracker.
function AgentTracker:remove(agent)
	if agent == nil then
		return
	end
	self._agents[agent:getName()] = nil
end

--- Create any new pending Agent objects. Then run each tracked
-- Agent's update function.
function AgentTracker:run(time)
	for grpname, _ in pairs(self._pending) do
		local grp = Group.getByName(grpname)
		if grp and self:isGrpValid(grp) then
			self:add(self:buildAgent(grp))
		end
		self._pending[grpname] = nil
	end

	for _, agent in pairs(self._agents) do
		agent:update(time)
		if agent:isDead() then
			self:remove(agent)
		end
	end

	return time + self.delay
end

return AgentTracker
