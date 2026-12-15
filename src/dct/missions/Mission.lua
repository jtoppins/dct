-- SPDX-License-Identifier: LGPL-3.0

--- Mission - a target plus a goal queue, assigned agents, fact
-- injection/cleanup, and lifecycle (timeout/abort/completion).
-- @classmod dct.missions.Mission

local class      = require("dcsext.class")
local check      = require("dcsext.check")
local EventHandler = require("dcsext.interfaces.EventHandler")
local Observable = require("dcsext.interfaces.Observable")
local Memory     = require("dct.interfaces.Memory")
local Fact       = require("dct.interfaces.Fact")
local GoalFact   = require("dct.objects.GoalFact")
local WorldState = require("dct.ai.WorldState")
local dctevent   = require("dct.event")

local function is_character_fact(fact)
	return fact ~= nil and fact.type == Fact.TYPES.CHARACTER
end

--- Return a fact's own memory key, validating it can supply one.
-- Mission facts are world facts (CharacterFact, ThreatFact): the
-- key is the fact's global identity, used for both injection and
-- cleanup scoping.
-- @param fact fact to key
-- @return string the fact's own key
local function fact_key(fact)
	check.table(fact)
	check.func(fact.getKey)
	return fact:getKey()
end

--- Result codes for Mission completion.
local RESULT = {
	["ABORT"]   = 0,
	["TIMEOUT"] = 1,
	["SUCCESS"] = 2,
}

local Mission = class("Mission", Observable, EventHandler, Memory)

--- Constructor.
-- @param id mission ID assigned by the caller
-- @param targetKey key into the target store identifying a
--   CharacterFact
-- @param policy mission policy table
-- @param targetStore injected dct.systems.TargetStore
function Mission:__init(id, targetKey, policy, targetStore)
	Observable.__init(self)
	EventHandler.__init(self)
	Memory.__init(self)

	self:_overridehandlers({
		[dctevent.ID.DCT_EVENT_GOAL_COMPLETE] =
			self.handleGoalComplete,
	})

	check.number(id)
	check.string(targetKey)
	check.table(targetStore)

	local fact = targetStore:get(targetKey)
	assert(fact ~= nil, "Mission: targetKey does not resolve: "..
		tostring(targetKey))

	self.id          = id
	self.targetKey   = targetKey
	self._target     = fact
	self._targetStore= targetStore
	self.policy      = policy
	self._assigned   = {}
	self._agents     = {}
	self._agentGoalKeys = {}
	self._assignedcnt= 0
	self._goals      = {}
	self._children   = {}
	self._parent     = nil
	self._retired    = false
	self._result     = nil
	self._deadline   = nil
	self._armed      = false
	self._intelFacts = {}
	self._injectedTargetKey = fact_key(fact)

	setmetatable(self._children, { __mode = "k", })

	-- instances inherit the class-level result table; do not keep
	-- their own copy
	self.RESULT = nil
end

--- Result constants.
-- @table Mission.RESULT
Mission.RESULT = RESULT

--- Return the mission ID.
-- @return number mission ID in the range 0..624
function Mission:getID()
	return self.id
end

--- Return the mission ID as a 4-digit base-5 code.
-- @return string zero-padded base-5 code
function Mission:getCode()
	local id = self.id
	local digits = {}
	for i = 3, 0, -1 do
		local base = 5 ^ i
		local d = math.floor(id / base) % 5
		table.insert(digits, tostring(d))
	end
	return table.concat(digits)
end

--- Return the mission type name.
-- @return string subclass name
function Mission:getType()
	return self.__clsname
end

--- Return the current goal.
-- @return Goal or nil
function Mission:goal()
	if self._goals == nil or #self._goals == 0 then
		return nil
	end
	return self._goals[1]
end

--- Return the target key.
-- @return string target key
function Mission:getTargetKey()
	return self.targetKey
end

--- Return the resolved target fact.
-- @return CharacterFact
function Mission:getTarget()
	return self._target
end

--- Return the mission policy.
-- @return table policy
function Mission:getPolicy()
	return self.policy
end

--- Replace the mission policy.
-- @param policy new policy table
function Mission:setPolicy(policy)
	self.policy = policy
end

--- Test whether an agent is assigned.
-- @param agent Agent to test
-- @return boolean true when assigned
function Mission:isMember(agent)
	if agent == nil then
		return false
	end
	return self._assigned[agent:getName()] ~= nil
end

--- Iterate over assigned agents.
-- @return iterator yielding agent name and assignment order
function Mission:iterateAssigned()
	return next, self._assigned, nil
end

--- Iterate over child missions.
-- @return iterator yielding child mission and true
function Mission:iterateChildren()
	return next, self._children, nil
end

--- Add a child mission.
-- @param msn child mission
function Mission:addChild(msn)
	assert(msn ~= nil, "value error: 'msn' must not be nil")
	self._children[msn] = true
	msn:setParent(self)
end

--- Remove a child mission.
-- @param msn child mission
function Mission:removeChild(msn)
	self._children[msn] = nil
	if msn ~= nil and msn:getParent() == self then
		msn:setParent(nil)
	end
end

--- Set the parent mission.
-- @param msn parent mission
function Mission:setParent(msn)
	self._parent = msn
end

--- Return the parent mission.
-- @return Mission or nil
function Mission:getParent()
	return self._parent
end

--- Add an intel fact to inject alongside the target.
-- @param fact fact to inject
function Mission:addIntelFact(fact)
	if fact ~= nil then
		table.insert(self._intelFacts, fact)
	end
end

--- Replace the intel-fact list.
-- @param list table of facts
function Mission:setIntelFacts(list)
	self._intelFacts = {}
	if type(list) == "table" then
		for _, fact in ipairs(list) do
			table.insert(self._intelFacts, fact)
		end
	end
end

--- Collect the facts this mission injects: the resolved target, the
-- intel facts in order, then character facts held in the mission's
-- own memory.
-- @param self Mission instance
-- @return array of facts in injection order
local function mission_facts(self)
	local facts = {}
	if self._target ~= nil then
		facts[#facts + 1] = self._target
	end
	for _, fact in ipairs(self._intelFacts) do
		facts[#facts + 1] = fact
	end
	for _, fact in self:iterateFacts(is_character_fact) do
		facts[#facts + 1] = fact
	end
	return facts
end

--- Copy this mission's facts into an agent's memory as private
-- per-agent snapshots, each under the fact's own key
-- (`fact:getKey()`): agent memory is what this agent knows, not a
-- window into the global fact space. Each fact is injected as a
-- `Fact:copy()` clone, and only when the key is absent -
-- first-inject-wins, so re-injection never clobbers the agent's
-- copy or the marks and routes it carries. On shared fact objects
-- two agents assigned to the same mission would overwrite each
-- other's agent-relative state (marks, paths), so that state lives
-- on the private copies instead.
-- @param agent Agent to receive the facts
function Mission:copyFacts(agent)
	for _, fact in ipairs(mission_facts(self)) do
		local key = fact_key(fact)
		if agent:getFact(key) == nil then
			agent:setFact(key, fact:copy())
		end
	end
end

--- Assign an agent to the mission. The mission marks the injected
-- target copy `Fact.PATH.CONTINUOUS` right after `copyFacts` (only
-- the target - the intel and character copies `copyFacts` injects
-- stay unmarked, keeping the bound honest). Retirement needs no
-- `Fact.PATH.OFF` call: `strip_agent` deletes this mission's key
-- set, and the copy - mark and route - dies with it.
-- @param agent Agent to assign
function Mission:assign(agent)
	if self._retired then
		return
	end
	if agent == nil then
		return
	end
	local name = agent:getName()
	if self._assigned[name] ~= nil then
		return
	end

	self._assignedcnt = self._assignedcnt + 1
	self._assigned[name] = self._assignedcnt
	self._agents[name] = agent

	self:copyFacts(agent)
	agent:markPath(self._injectedTargetKey, Fact.PATH.CONTINUOUS)

	local cur = self:goal()
	if cur ~= nil then
		local key = agent:setFact(nil, GoalFact(cur))
		self._agentGoalKeys[name] = key
	end

	agent:replan()
	self:notify(dctevent.build.missionJoin(self, agent))

	local satisfiedGoal = self:goal()
	if (not self._retired) and satisfiedGoal ~= nil and
	   self:allAgentsSatisfied(satisfiedGoal) then
		self:handleGoalComplete({ initiator = satisfiedGoal })
	end
end

--- Remove this mission's injected facts and goal fact from an agent,
-- then replan it. Shared by agent removal from a live mission and by
-- retirement, which strips every assigned agent it still holds.
-- Cleanup deletes exactly this mission's fact-key set - the target,
-- the intel facts, the mission's own character facts - so foreign
-- keys (agent-owned facts, other sources) are never touched.
-- @param self Mission instance
-- @param name agent name; keys the goal-fact bookkeeping
-- @param agent Agent to strip
local function strip_agent(self, name, agent)
	local keys = {}
	for _, fact in ipairs(mission_facts(self)) do
		keys[fact_key(fact)] = true
	end
	local gkey = self._agentGoalKeys[name]
	agent:deleteFacts(function(_, key)
		return keys[key] == true or key == gkey
	end)
	if gkey ~= nil then
		self._agentGoalKeys[name] = nil
	end
	agent:replan()
end

--- Remove an agent from the mission.
-- @param agent Agent to remove
function Mission:remove(agent)
	if agent == nil then
		return
	end
	local name = agent:getName()
	if self._assigned[name] == nil then
		return
	end

	self:notify(dctevent.build.missionLeave(self, agent))

	self._assigned[name] = nil
	self._agents[name] = nil
	self._assignedcnt = self._assignedcnt - 1

	if self._retired then
		-- retire() already stripped and replanned this agent;
		-- drop only the stale goal-key bookkeeping so a later
		-- mission's injected facts are never touched here
		self._agentGoalKeys[name] = nil
	else
		strip_agent(self, name, agent)
	end

	if (not self._retired) and self._assignedcnt <= 0 then
		self:abort()
	end
end

--- Inject the current goal into all assigned agents.
function Mission:injectCurrentGoal()
	local cur = self:goal()
	for name, agent in pairs(self._agents) do
		local old = self._agentGoalKeys[name]
		if old ~= nil then
			agent:deleteFacts(function(_, k)
				return k == old
			end)
		end
		if cur ~= nil then
			local key = agent:setFact(nil, GoalFact(cur))
			self._agentGoalKeys[name] = key
		else
			self._agentGoalKeys[name] = nil
		end
		agent:replan()
	end
end

--- Test whether all agents satisfy a goal.
-- @param goal Goal to test
-- @return boolean true when all agents satisfy it
function Mission:allAgentsSatisfied(goal)
	if goal == nil then
		return false
	end
	if next(self._agents) == nil then
		return false
	end
	for _, agent in pairs(self._agents) do
		if #goal:WS():unsatisfied(agent:WS()) ~= 0 then
			return false
		end
	end
	return true
end

--- Handle a goal-complete event.
-- @param event event table
function Mission:handleGoalComplete(event)
	if self._retired then
		return
	end
	local cur = self:goal()
	if cur == nil or event.initiator ~= cur then
		return
	end

	table.remove(self._goals, 1)

	if #self._goals == 0 then
		self:retire(Mission.RESULT.SUCCESS)
		return
	end

	self:injectCurrentGoal()

	if self:allAgentsSatisfied(self:goal()) then
		self:handleGoalComplete({ initiator = self:goal() })
	end
end

--- Retire the mission with a result.
-- @param result result code
function Mission:retire(result)
	if self._retired then
		return
	end
	self._retired = true
	self._result = result
	self:notify(dctevent.build.missionDone(self, result))

	for name, agent in pairs(self._agents) do
		strip_agent(self, name, agent)
	end
end

--- Abort the mission.
function Mission:abort()
	if not self._retired then
		self:retire(Mission.RESULT.ABORT)
	end
end

--- Test whether any assigned agent is currently airborne.
-- @param self Mission instance
-- @return true when at least one assigned agent's worldstate
--   reports it is in the air
local function mission_airborne(self)
	for _, agent in pairs(self._agents) do
		if agent ~= nil and type(agent.WS) == "function" then
			local ws = agent:WS()
			if ws ~= nil and type(ws.get) == "function" then
				local node = ws:get(WorldState.ID.INAIR)
				if node ~= nil and node.value == true then
					return true
				end
			end
		end
	end
	return false
end

--- Arm the mission once an assigned agent is airborne.
-- @param self Mission instance
-- @param time current time
local function try_arm(self, time)
	if self._armed then
		return
	end
	if not mission_airborne(self) then
		return
	end
	self._armed = true
	if type(self.policy) == "table" then
		local t = self.policy.timeout
		if type(t) == "number" then
			self._deadline = time + t
		end
	end
end

--- Decide whether the mission has timed out.
-- @param self Mission instance
-- @param time current time
-- @return true when the deadline has passed
local function timed_out(self, time)
	if not self._armed then
		return false
	end
	if self._deadline == nil then
		return false
	end
	if type(time) ~= "number" then
		return false
	end
	return time >= self._deadline
end

--- Update the mission timer.
-- @param time current time
function Mission:update(time)
	if self._retired then
		return
	end
	try_arm(self, time)
	if timed_out(self, time) then
		self:retire(Mission.RESULT.TIMEOUT)
		return
	end
	for msn, _ in pairs(self._children) do
		if type(msn.update) == "function" then
			msn:update(time)
		end
	end
end

--- Serialize the mission.
-- @return nil in v1
function Mission:marshal()
	return nil
end

--- Deserialize the mission.
-- @param _ ignored
-- @return nil in v1
function Mission:unmarshal(_)
	return nil
end

return Mission
