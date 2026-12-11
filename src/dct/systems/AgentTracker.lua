-- SPDX-License-Identifier: LGPL-3.0

--- AgentTracker
-- Monitors DCS birth events and composes aircraft agents for groups
-- after a short delay, when isGrpValid returns true. The tracker is
-- also the dispatcher: onEvent routes relevant DCS events to the
-- tracked agents (by the event's initiator/target/place objects)
-- before the tracker's own handlers process the event, and DCT death
-- events remove the dead agent. Refuelable agents additionally get
-- the A2ARefuel action and the FindTanker sensor; FindTanker
-- resolves its controlling agents back through the dcsext singleton
-- registry (the tracker opts into the class-singleton mixin below),
-- so dct.ai never requires dct.systems. Agents are stored by group
-- name; their periodic update functions are run from here.
-- @classmod dct.systems.AgentTracker

local class = require("dcsext.class")
local Command = require("dcsext.interfaces.Command")
local EventHandler = require("dcsext.interfaces.EventHandler")
local singleton = require("dcsext.singleton")
local Agent = require("dct.ai.Agent")
local utils = require("dct.ai.utils")
local dctevent = require("dct.event")

--- Seconds a birth event's group stays pending before composition;
-- gives DCS time to finish spawning the group's units.
local BIRTHDELAY = 2

--- DCS events routed to the tracked agents.
local relevents = {
	[world.event.S_EVENT_TAKEOFF]         = true,
	[world.event.S_EVENT_LAND]            = true,
	[world.event.S_EVENT_CRASH]           = true,
	[world.event.S_EVENT_DEAD]            = true,
	[world.event.S_EVENT_KILL]            = true,
	[world.event.S_EVENT_PILOT_DEAD]      = true,
	[world.event.S_EVENT_EJECTION]        = true,
	[world.event.S_EVENT_HIT]             = true,
	[world.event.S_EVENT_ENGINE_STARTUP]  = true,
	[world.event.S_EVENT_ENGINE_SHUTDOWN] = true,
	-- SHOT and SHOOTING_END are the Ammo sensor's dirty-bit
	-- invalidation events (the sensor is composed with the
	-- upstream dcsext ammo helper; TAKEOFF is routed already)
	[world.event.S_EVENT_SHOT]            = true,
	[world.event.S_EVENT_SHOOTING_END]    = true,
}

--- Events carrying a second object of interest besides the initiator;
-- the named event field is routed alongside the initiator.
local objmap = {
	[world.event.S_EVENT_HIT]     = "target",
	[world.event.S_EVENT_KILL]    = "target",
	[world.event.S_EVENT_LAND]    = "place",
	[world.event.S_EVENT_TAKEOFF] = "place",
}

--- Map a DCS object involved in an event onto a group name. Units map
-- to their owning group, groups to themselves; objects with no name
-- map to nil.
local function obj2grpname(obj)
	if type(obj) ~= "table" or type(obj.getName) ~= "function" then
		return nil
	end

	if type(obj.getGroup) == "function" then
		local grp = obj:getGroup()
		if grp ~= nil then
			return grp:getName()
		end
	end
	return obj:getName()
end

local AgentTracker = class("AgentTracker", EventHandler)

-- opt into the dcsext class-singleton mixin: the first
-- construction memoizes the tracker into the singleton registry
-- keyed by __clsname and later constructions return that instance
-- ignoring their arguments, so consumers (dct.interfaces.Fact,
-- FindTanker) resolve the one tracker without a require cycle
singleton.make_singleton(AgentTracker)

--- Constructor.
-- @param updateRate how often, in seconds, the tracked agents' update
--   functions run
function AgentTracker:__init(updateRate)
	Command.__init(self, updateRate)
	EventHandler.__init(self)
	self.requeueOnError = true
	self._agents = {}
	self._pending = {}

	local handlers = {
		[world.event.S_EVENT_BIRTH] = self.handleBirth,
		[dctevent.ID.DCT_EVENT_DEAD] = self.handleAgentDeath,
	}
	self:_overridehandlers(handlers)
end

--- Register the tracker as an event handler and schedule its
-- periodic updates with the DCS scheduler. Idempotent: the
-- _registered flag makes a second call a no-op, so the singleton
-- instance can never enroll twice with the DCS event bus (a double
-- enrollment would duplicate every event dispatch).
function AgentTracker:register()
	if self._registered then
		return
	end
	self._registered = true
	EventHandler.register(self)
	Command.register(self)
end

--- Register an agent for every AI controlled airplane or helicopter
-- group with at least one live unit. This function is intended to be
-- overridden.
-- @return boolean true if the group is valid
function AgentTracker:isGrpValid(grp)
	if grp == nil or not grp:isExist() or
	   dcsext.world.group.isPlayer(grp) then
		return false
	end

	local cat = grp:getCategory()
	if cat ~= Group.Category.AIRPLANE and
	   cat ~= Group.Category.HELICOPTER then
		return false
	end

	for _, unit in pairs(grp:getUnits()) do
		if utils.is_unit_live(unit) then
			return true
		end
	end
	return false
end

--- An Agent object is composed of a lot of subcomponents; this
-- method provides a custom way of constructing the Agent object.
-- It composes the Aircraft, Planning, and FlightPath sensors, the
-- aircraft action set (including FlytoTarget), and the Idle/RTB
-- goals; the FlightPath sensor is air-only (the registry's
-- appliesTo backs this and the guard below keeps the composition
-- quiet for ground and ship agents - they get their own
-- pathfinding later); Refuelable agents additionally get the
-- A2ARefuel action and the FindTanker sensor, resolved by its
-- registered name - FindTanker reads its controlling agents back
-- from the dcsext singleton registry, so dct.ai never requires
-- dct.systems.
-- @param grp the DCS group reference
-- @return an Agent instance, or nil if grp is nil or the Agent's
--     setup failed (the DCS group is left alive but unmanaged)
function AgentTracker:buildAgent(grp)
	local agent = Agent.fromGroup(grp)
	if agent == nil then
		return nil
	end

	agent:addSensor("Aircraft")
	agent:addSensor("Ammo")
	agent:addSensor("Planning")
	if agent:hasAttribute("Air") then
		agent:addSensor("FlightPath")
	end
	agent:addAction("Idle")
	agent:addAction("Takeoff")
	agent:addAction("Land")
	agent:addAction("FlytoNodeType")
	agent:addAction("FlytoNode")
	agent:addAction("FlytoTarget")
	-- the strike band: inert until a mission composes an Attack
	-- goal at runtime, then plannable against the composed
	-- target fact
	agent:addAction("Bombing")
	agent:addAction("AttackRunway")
	if agent:hasAttribute("Refuelable") then
		agent:addAction("A2ARefuel")
		-- FindTanker is registered like every other sensor;
		-- it resolves controlling agents through the dcsext
		-- singleton registry at usability-gate time, so a
		-- tanker spawned later is found on a later FindTanker
		-- pass
		agent:addSensor("FindTanker")
	end
	agent:addGoal("Idle")
	agent:addGoal("RTB")
	if not agent:setup() then
		self._logger:error("dropping Agent(%s): setup failed",
				   grp:getName())
		return nil
	end
	return agent
end

--- Listens for DCS Birth events, queues the group name with the
-- event's time as pending to keep the event handler quick. The first
-- birth event for a group wins; events arrive in time order so the
-- guard keeps the earliest.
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

	self._pending[grpname] = event.time
end

--- Dispatch DCS events: relevant events go to the tracked agents
-- first, then the tracker processes the event itself. The event's
-- initiator and, when present, its target/place object are mapped to
-- group names and the agents receive the event.
function AgentTracker:onEvent(event)
	if relevents[event.id] then
		local objs = { event.initiator, }
		local objkey = objmap[event.id]
		if objkey ~= nil and event[objkey] ~= nil then
			table.insert(objs, event[objkey])
		end

		for _, obj in ipairs(objs) do
			local agent = self._agents[obj2grpname(obj)]
			if agent ~= nil then
				local ok, errmsg = pcall(agent.onEvent,
							 agent, event)
				if not ok then
					dcsext.env.errhandler(errmsg,
							      self._logger)
				end
			end
		end
	end
	-- BIRTH and DCT_EVENT_DEAD are not in relevents, so the
	-- parent dispatch must always run
	return EventHandler.onEvent(self, event)
end

--- Removes the agent that sent the DCT death event.
function AgentTracker:handleAgentDeath(event)
	self:remove(event.initiator)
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

--- Resolve a tracked Agent by group name. This is the accessor
-- registry consumers use (through dcsext.singleton.getSingleton),
-- so they never touch the private agent map.
-- @param name the agent's group name
-- @return the Agent, or nil when no agent is tracked under that
--     name
function AgentTracker:getAgent(name)
	return self._agents[name]
end

--- Create any new pending Agent objects. A pending group composes at
-- the first run at least BIRTHDELAY seconds after its first birth
-- event; the entry is discarded after that single attempt whether or
-- not composition succeeded. Then run each tracked Agent's update
-- function.
function AgentTracker:run(time)
	for grpname, qtime in pairs(self._pending) do
		if time - qtime >= BIRTHDELAY then
			local grp = Group.getByName(grpname)
			if grp and self:isGrpValid(grp) then
				self:add(self:buildAgent(grp))
			end
			self._pending[grpname] = nil
		end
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
