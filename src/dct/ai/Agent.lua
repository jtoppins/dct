-- SPDX-License-Identifier: LGPL-3.0

--- Agent interface. Provides a common API for interacting with
-- underlying DCS groups.
-- @classmod dct.ai.Agent

local class      = require("dcsext.class")
local check      = require("dcsext.check")
local json       = require("dcsext.json")
local tableutil  = require("dcsext.table")
local exec      = require("dcsext.ai.exec")
local EventHandler = require("dcsext.interfaces.EventHandler")
local Observable = require("dcsext.interfaces.Observable")
local Memory     = require("dct.interfaces.Memory")
local Fact       = require("dct.interfaces.Fact")
local GoalFact   = require("dct.objects.GoalFact")
local Registry   = require("dct.ai.Registry")
local AgentLogger= require("dct.ai.AgentLogger")
local WS         = require("dct.ai.WorldState")

local function goalfacts(fact)
	if fact.type == Fact.TYPES.GOAL then
		return true
	end
	return false
end

--- runs exec.execute() on the Unit/Group passed
local function do_one_obj(obj, tasktbl, push, filter)
	if obj == nil then
		return
	end

	if type(obj.getController) ~= "function" or
	   obj:getController() == nil then
		return
	end

	if type(filter) == "function" and not filter(obj) then
		return
	end

	exec.execute(obj:getController(), tasktbl,
		     push and exec.pushTask or exec.setTask)
end

local component_kind = {
	["sensors"] = Registry.KIND.SENSOR,
	["actions"] = Registry.KIND.ACTION,
	["goals"]   = Registry.KIND.GOAL,
}

local function no_filter()
	return true
end

local function add_spec(agent, kind, spec)
	assert(not agent._setup, "cannot add components after setup")
	assert(type(spec) == "string" or type(spec) == "function" or
	       type(spec) == "table", "invalid component spec")
	table.insert(agent._specs[kind], spec)
end

--- Resolve a component spec and construct its instance.
--
-- @param agent the Agent being composed
-- @param kind component kind from `Registry.KIND`
-- @param spec a registered name or a factory
-- @return a component instance, a list of instances, or nil if skipped
local function build_component(agent, kind, spec)
	local entry

	if type(spec) == "string" then
		entry = Registry.resolve(kind, spec)
		assert(entry ~= nil, "unknown "..kind..": "..spec)
	else
		entry = { factory = spec }
	end

	if entry.appliesTo ~= nil and
	   not entry.appliesTo(agent:getDesc()) then
		agent._logger:warn("skipping %s %s: not applicable",
				   kind, entry.name or tostring(spec))
		return nil
	end

	local obj = entry.factory(agent)
	if obj == nil then
		agent._logger:debug("skipping %s %s: no instance",
				    kind, entry.name or tostring(spec))
	end
	return obj
end

local function append_components(list, obj)
	if obj == nil then
		return
	end
	assert(type(obj) == "table", "component factory must return a table")
	if obj[1] ~= nil then
		for _, component in ipairs(obj) do
			table.insert(list, component)
		end
	else
		table.insert(list, obj)
	end
end

--- Agent interface. Provides a common API for interacting with
-- underlying DCS groups.
--
-- Fields that must be set by the constructing object:
-- @field type [int] asset type
-- @field owner [int] coalition that owns the asset
-- @field name [string] name of the agent, must be globally unique
-- @field desc [table] dumping ground for invariant attributes related
--     to the Agent.
--     Key items are:
--     * groups - a table keyed by DCS group name associated with this
--         Agent; live group references are resolved fresh via
--         Group.getByName at use time and are never stored
--     * attributes - table of DCS attributes the tracked objects have
-- @field actions list of actions the agent has available to it
-- @field sensors list of sensors the agent uses
--
-- Fields touched by sensors:
-- @field memory [table] list of facts the Agent knows about; all
--     Goals the Agent wants to achieve are stored here as GoalFacts
--     (dct.objects.GoalFact)
--
-- Other fields typically managed internally:
-- @field _ws current world state for the agent
-- @field _spawned [bool] have the DCS objects associated with this been
--     spawned
-- @field _plangraph graph of actions the agent can use, is configured in
--     the setup() method.
local Agent = class("Agent", Memory, Observable, EventHandler)

function Agent.__mt.__tostring(agent)
	return string.format("N:%s, P:%s", agent.name,
			     tostring(agent:getPlan()))
end

--- Constructor.
function Agent:__init(name, owner, debug)
	Observable.__init(self, AgentLogger(self, debug))
	EventHandler.__init(self)
	Memory.__init(self)
	self.name       = name or "unknown"
	self.owner      = owner or coalition.side.NEUTRAL
	self.desc       = {}

	self._sensors   = {}
	self._actions   = {}
	self._specs     = {
		["sensors"] = {},
		["actions"] = {},
		["goals"]   = {},
	}
	self._setup     = false
	self._factcntr  = 1
	self._factgen   = 0
	self._threatgen = 0
	self._ws        = WS.createAll()
	self._spawned   = false
	self._plan      = nil
	self._intel     = 0

	if debug == true then
		self:setDescKey("debug", 120)
	end
end

--- Build the union of DCS attributes across all units in `grp`.
-- Units without a usable description table are skipped.
-- @param grp DCS group object instance
-- @return table of attribute names mapped to true
local function attributes_from_group(grp)
	local attributes = {}
	for _, unit in ipairs(grp:getUnits() or {}) do
		local udesc = unit.getDesc and unit:getDesc()
		if type(udesc) == "table" and
		   type(udesc.attributes) == "table" then
			for attr in pairs(udesc.attributes) do
				attributes[attr] = true
			end
		end
	end
	return attributes
end

--- Create an Agent object from a DCS group instance. The group's name
-- is recorded in the Agent's description table; the live group reference
-- is not kept. The Agent's description table also gains an
-- `attributes` entry holding the union of all the group's units' DCS
-- attributes.
-- @param grp DCS group object instance
-- @param debug enable debug logging for the new Agent
-- @return a new Agent instance or nil if grp is nil
function Agent.fromGroup(grp, debug)
	if grp == nil then
		return nil
	end

	local agent = Agent(grp:getName(), grp:getCoalition(), debug)
	agent:addGroup(grp)
	agent:setDescKey("attributes", attributes_from_group(grp))

	agent._spawned = true
	return agent
end

--- Add a DCS group to the Agent. Only the group's name is stored, as a
-- key of the Agent's description table; the live reference is resolved
-- fresh at use time. Adding an already tracked group is a no-op. The
-- tracked group set is frozen by @{Agent:setup}; adding a group after
-- construction is finalized is an error.
-- @param grp DCS group object instance
-- @return none
function Agent:addGroup(grp)
	assert(not self._setup, "cannot add groups after setup")
	local groups = self:getDescKey("groups")
	if groups == nil then
		groups = {}
		self:setDescKey("groups", groups)
	end
	groups[grp:getName()] = true
end

--- Remove a DCS group from the Agent by name. Unknown names are ignored.
-- @param name name of the DCS group to remove
-- @return none
function Agent:removeGroup(name)
	local groups = self:getDescKey("groups")
	if groups ~= nil then
		groups[name] = nil
	end
end

--- Format a string that contains detailed info about the Agent and its
-- attributes.
function Agent:printDetail()
	local str = tostring(self)

	str = str..string.format("\ndesc: %s",
				 json:encode_pretty(self.desc))
	for _, lst in ipairs({"sensors", "actions",}) do
		str = str..string.format("\n%s: {", lst)
		for _, obj in ipairs(self["_"..lst]) do
			str = str..string.format("\n\t%s", obj.__clsname)
		end
		str = str..string.format("\n}")
	end
	str = str..string.format("\ngoals: {")
	for _, fact in self:iterateFacts(goalfacts) do
		str = str..string.format("\n\t%s", fact.goal.__clsname)
	end
	str = str..string.format("\n}")
	return str
end

--- Destroys the Agent without emitting a death event to listeners.
-- The DCS objects associated with the Agent are left untouched; only
-- the Agent's internal state is torn down.
function Agent:destroy()
	self:setHealth(WS.HEALTH.DEAD, false)
	self:setPlan(nil)
	self:deleteAllFacts()
	self._actions = {}
	self._sensors = {}
end

--- Add a Sensor to be built by @{Agent:setup}.
-- @param spec a registered Sensor name or a factory
function Agent:addSensor(spec)
	add_spec(self, "sensors", spec)
end

--- Add an Action to be built by @{Agent:setup}.
-- @param spec a registered Action name or a factory
function Agent:addAction(spec)
	add_spec(self, "actions", spec)
end

--- Add a Goal to be built by @{Agent:setup}.
-- @param spec a registered Goal name or a factory
function Agent:addGoal(spec)
	add_spec(self, "goals", spec)
end

--- Finalize the Agent by building its components and planning graph.
-- All components must be added before this method is called. Components
-- whose `appliesTo` function rejects the Agent's description are skipped.
-- Goal components are stored in the Agent's memory as GoalFacts. This
-- call also freezes the Agent's tracked group set; Sensors seed the
-- Agent's world state from the DCS objects they manage in their
-- `setup()` hooks. Actions are constructed only after sensor setup so
-- their constructors read the description keys the sensors seed, and
-- the plan graph is always built last.
-- @return boolean; true when the Agent finalized, false when a sensor
--     setup failed. A false return leaves the Agent un-finalized and
--     it must be discarded, never retried: setup is not re-entrant
--     and a retry would double-append sensors and goal facts.
function Agent:setup()
	assert(not self._setup, "Agent already setup")

	for _, spec in ipairs(self._specs.sensors) do
		append_components(self._sensors,
			build_component(self, component_kind.sensors, spec))
	end

	local kind = component_kind.goals
	local goals = {}
	for _, spec in ipairs(self._specs.goals) do
		append_components(goals, build_component(self, kind, spec))
	end
	for _, goal in ipairs(goals) do
		self:setFact(nil, GoalFact(goal))
	end
	table.sort(self._sensors)
	-- back-pressure loop: a sensor that fails its setup stops
	-- finalization immediately. foreachCall cannot be used here
	-- since it discards the setup functions' return values.
	for _, sensor in ipairs(self._sensors) do
		if not sensor:setup() then
			return false
		end
	end

	-- built after sensor setup: constructors read description keys
	-- seeded there (e.g. refuelpct)
	for _, spec in ipairs(self._specs.actions) do
		append_components(self._actions,
			build_component(self, component_kind.actions, spec))
	end
	table.sort(self._actions)
	self._plangraph = WS.Graph(self, self._actions)
	self._setup = true
	self._specs = nil
	return true
end

--- get the world state of the Agent
--
-- @return WorldState object
function Agent:WS()
	return self._ws
end

--- get the Action graph for the Agent
--
-- @return worldstate.Graph
function Agent:graph()
	return self._plangraph
end

--- get the list of Goals the Agent wants to achieve, it includes
-- the current goal desired by the assigned Mission as well. All
-- Goals, whether composed at setup or added at runtime, are stored
-- in the Agent's memory as GoalFacts.
--
-- @return list of worldstate.Goal objects
function Agent:goals()
	local goals = {}

	for _, fact in self:iterateFacts(goalfacts) do
		table.insert(goals, fact.goal)
	end
	return goals
end

--- Trigger the Agent to replan, set the idle state to false as
-- we are doing something.
function Agent:replan()
	self:WS():get(WS.ID.IDLE).value = false
	self:setPlan(nil)
	tableutil.foreachCall(self._sensors, ipairs, "onReplan")
end

--- Set the current plan the Agent needs to execute.
--
-- @param plan the plan to execute.
function Agent:setPlan(plan)
	self._plan = plan
end

--- Get the plan the agent is currently attempting to execute.
--
-- @return worldstate.Plan
function Agent:getPlan()
	return self._plan
end

--- Get the Agent's position. The position is live-resolved as the
-- position of the first tracked unit; there is no cached location.
-- @return the DCS point (x, y, z table) of the first tracked unit,
--   or nil when the Agent has no live units
function Agent:getPoint()
	local fnext, state, ctrl = self:iterateUnits()
	local _, unit = fnext(state, ctrl)

	if unit ~= nil then
		return unit:getPoint()
	end
	return nil
end

--- Get access to the Agent's description table.
function Agent:getDesc()
	return self.desc
end

--- Get the Agent's name.
-- @return the name of the Agent
function Agent:getName()
	return self.name
end

--- Get the coalition that owns the Agent.
-- @return the owner (coalition) of the Agent
function Agent:getOwner()
	return self.owner
end

--- Get the entry defined by key in the description table for this Agent.
--
-- @return value in the Agent's desc table
function Agent:getDescKey(key)
	return self.desc[key]
end

--- Set a description table entry in the Agent's entry. This key will be
-- persisted.
function Agent:setDescKey(key, val)
	self.desc[key] = val
end

--- Is the fact a THREAT obstacle the threat signature fingerprints?
local function is_threat_fact(fact)
	return fact ~= nil and fact.type == Fact.TYPES.THREAT
end

--- Add or overwrite a fact in the Agent's memory, bumping the
--- fact-store generation counters synchronously with the write:
--- every write advances the fact-store counter, and a write of (or
--- over) a THREAT fact advances the threat counter too. Sensors
--- cache derived views - the threat signature, the sorted candidate
--- list - against these counters and rebuild only on a bump, so an
--- external writer invalidates the cache on the very next read.
---
--- This is one of the Agent's four fact write paths - `setFact`,
--- `deleteFacts`, `deleteAllFacts` and `touchFact` - with
--- `markPath` covering mark-only changes; they are the only
--- sanctioned way to mutate facts held in memory. Mutating a fact
--- directly (e.g. a mark written through `fact:setPathNeeded`)
--- without going through these methods is a contract violation:
--- it changes the fact without the generation bump, leaving every
--- cached derivation stale with no error raised.
-- @param key [any] value, if nil a key is generated
-- @param fact [table] the fact object to store
-- @return [any] the key where the fact was stored
function Agent:setFact(key, fact)
	local prev
	if key ~= nil then
		prev = self._memory[key]
	end
	local stored = Memory.setFact(self, key, fact)

	self._factgen = self._factgen + 1
	if is_threat_fact(fact) or is_threat_fact(prev) then
		self._threatgen = self._threatgen + 1
	end
	return stored
end

--- Deletes all facts where test returns true, bumping the
--- fact-store generation counters when anything was deleted: a
--- THREAT fact among the deletions bumps the threat counter as
--- surely as a write - a deleted obstacle changes the signature.
-- @param test a test function of the form, `bool test(fact, key)`,
--   where a true result causes the fact to be deleted
-- @return table of deleted facts
function Agent:deleteFacts(test)
	local deleted = Memory.deleteFacts(self, test)

	if next(deleted) ~= nil then
		self._factgen = self._factgen + 1
		for _, fact in pairs(deleted) do
			if is_threat_fact(fact) then
				self._threatgen = self._threatgen + 1
			end
		end
	end
	return deleted
end

--- Delete all facts in memory, advancing the fact-store generation
--- counter and - when any threat was present - the threat counter.
function Agent:deleteAllFacts()
	local hadthreat = false
	for _, fact in pairs(self._memory) do
		if is_threat_fact(fact) then
			hadthreat = true
			break
		end
	end
	Memory.deleteAllFacts(self)

	self._factgen = self._factgen + 1
	if hadthreat then
		self._threatgen = self._threatgen + 1
	end
end

--- Set the path-needed mark on the fact stored under `key`,
--- bumping the fact-store generation counter only when the mark
--- changes. A mark never changes the obstacle set, so the threat
--- generation is never touched here. Two cases are no-ops with no
--- generation bump at all: an absent key, and a state equal to the
--- mark the fact already carries - idempotent re-marking by
--- periodic sensors never churns the candidate-list cache. `state`
--- follows `Fact:setPathNeeded`: any value outside the
--- `Fact.PATH` group counts as `Fact.PATH.OFF`.
-- @param key [any] key of the fact to mark
-- @param state [int] desired mark state from the Fact.PATH group
-- @return none
function Agent:markPath(key, state)
	local fact = self:getFact(key)

	if fact == nil then
		return
	end
	local prev = fact:getPathNeeded()
	fact:setPathNeeded(state)
	if fact:getPathNeeded() ~= prev then
		self._factgen = self._factgen + 1
	end
end

--- Bump the generation counters for an in-place update of the
--- fact stored under `key` - the general invalidator for a fact
--- mutated without being replaced through `setFact`: the
--- fact-store counter always, the threat counter only when the
--- touched fact is a THREAT, since only a threat changes the
--- obstacle signature. An absent key is a no-op that bumps
--- nothing - consistent with `deleteFacts` matching nothing - and
--- never creates a fact (`setFact` does that).
-- @param key [any] key of the fact updated in place
-- @return none
function Agent:touchFact(key)
	local fact = self:getFact(key)

	if fact == nil then
		return
	end
	self._factgen = self._factgen + 1
	if is_threat_fact(fact) then
		self._threatgen = self._threatgen + 1
	end
end

--- The fact-store generation counter: advances on every fact write
-- and deletion, whatever the fact type. Cached derivations that
-- must re-run on any memory change - the FlightPath sensor's
-- candidate list - key on this value.
-- @return number the current fact-store generation
function Agent:getFactGen()
	return self._factgen
end

--- The threat generation counter: advances only on THREAT-type
-- fact writes and deletions, so a non-threat write (a fuel
-- refresh) never rebuilds the threat signature. Cached derivations
-- over the threat set - the FlightPath sensor's signature string -
-- key on this value.
-- @return number the current threat generation
function Agent:getThreatGen()
	return self._threatgen
end

--- Is the Agent considered dead yet?
-- @return boolean
function Agent:isDead()
	return self:WS():get(WS.ID.HEALTH).value == WS.HEALTH.DEAD
end

--- Sets the health state of the Agent.
-- Will call any Sensor objects that define an `onHealthChange` function
-- providing the previous and current health states.
--
-- @return none
function Agent:setHealth(val, donotify)
	check.tblkey(val, WS.HEALTH, "WS.HEALTH")
	if donotify == nil then
		donotify = true
	end
	local prev = self:WS():get(WS.ID.HEALTH).value

	self:WS():get(WS.ID.HEALTH).value = val

	if prev ~= val then
		tableutil.foreachCall(self._sensors, ipairs, "onHealthChange",
			prev, val)
		if donotify and val == WS.HEALTH.DEAD then
			self._logger:debug("notifying asset death for "..
					   self.name)
			dcsext.world.notify(dct.event.build.dead(self))
		end
	end
end

--- Handle events sent to the Agent. Self-originated events are
-- ignored; agents post their own death notification on the DCS event
-- bus and must not consume it again.
-- @param event the event to dispatch
function Agent:onEvent(event)
	if event.initiator == self then
		return
	end
	tableutil.foreachCall(self._sensors, ipairs, "onEvent", event)
	local plan = self:getPlan()
	if plan ~= nil then
		local curaction = plan:getAction()
		if curaction ~= nil then
			curaction:onEvent(event)
		end
	end
end

--- Update function is run periodically.
function Agent:update()
	if not self:isSpawned() or self:isDead() then
		return
	end

	for _, sensor in ipairs(self._sensors) do
		if type(sensor.update) == "function" and
		   sensor:update() then
			break
		end
	end

	if self:getPlan() ~= nil then
		self:getPlan():execute(self)
	end
end

--- Have the DCS objects associated with this asset been spawned?
-- @return true if DCS objects spawned
function Agent:isSpawned()
	return self._spawned
end

--- Like DCS Unit.hasAttribute, returns true if attr is contained by
-- any DCS object tracked by the agent.
--
-- @param attr the attribute to test for
-- @return bool, true the attribute exists
function Agent:hasAttribute(attr)
	local attrs = self:getDescKey("attributes")
	if attrs == nil or next(attrs) == nil then
		return false
	end
	return attrs[attr] ~= nil
end

--- Iterate over DCS groups associated with this agent. Group names are
-- resolved fresh on each iteration in stable, name-sorted order; names
-- that no longer resolve to a live DCS group are silently skipped.
--
-- @param filter a function of the form, <bool> func(obj), used to filter
--   groups returned by the iterator, filter must return true to include
--   the group in the iteration.
-- @return an iterator to be used in a for loop
function Agent:iterateGroups(filter)
	filter = filter or no_filter
	local sorted = tableutil.iterators.sortedPairs(
		self:getDescKey("groups") or {})
	local function fnext()
		while true do
			local name = sorted()
			if name == nil then
				return nil
			end
			local grp = Group.getByName(name)
			if grp ~= nil and filter(grp) then
				return name, grp
			end
		end
	end
	return fnext, nil, nil
end

--- Iterate over DCS units associated with this agent. The units of each
-- live group are gathered fresh on each call; groups that no longer
-- resolve are silently skipped.
--
-- @param filter a function of the form, <bool> func(obj), used to filter
--   units returned by the iterator, filter must return true to include
--   the unit in the iteration.
-- @return an iterator to be used in a for loop
function Agent:iterateUnits(filter)
	filter = filter or no_filter
	local units = {}
	local function fnext(state, index)
		local idx = index
		local unit
		repeat
			idx, unit = next(state, idx)
			if unit == nil then
				return nil
			end
		until(filter(unit))
		return idx, unit
	end

	for _, grp in self:iterateGroups() do
		for _, unit in ipairs(grp:getUnits() or {}) do
			table.insert(units, unit)
		end
	end
	return fnext, units, nil
end

--- Use the Controller object and for each DCS group apply tasktbl
-- to the group. If a group no longer exists it will be silently
-- skipped.
--
-- @param tasktbl list of tasks needing to be passed to the Controller
-- @param push bool, when true will push additional tasks instead of
--  overwriting.
-- @param filter a filter function of the form <bool> func(obj) where
--  obj is a DCS Object, return true for each obj you wish to have the
--  tasktbl applied.
function Agent:doTasksForeachGroup(tasktbl, push, filter)
	if not self:isSpawned() then
		return
	end

	self._logger:debug("applying tasktbl to groups: %s",
		json:encode_pretty(tasktbl))
	for _, grp in self:iterateGroups() do
		do_one_obj(grp, tasktbl, push, filter)
	end
end

--- Use the Controller object and for each DCS unit apply tasktbl
-- to the unit. If a unit no longer exists it will be silenty
-- skipped.
--
-- @param tasktbl list of tasks needing to be passed to the Controller
-- @param push bool, when true will push additional tasks instead of
--  overwriting.
-- @param filter a filter function of the form <bool> func(obj) where
--  obj is a DCS Object, return true for each obj you wish to have to
--  tasktbl applied.
function Agent:doTasksForeachUnit(tasktbl, push, filter)
	if not self:isSpawned() then
		return
	end

	self._logger:debug("applying tasktbl to units: %s",
		json:encode_pretty(tasktbl))
	for _, unit in self:iterateUnits() do
		do_one_obj(unit, tasktbl, push, filter)
	end
end

return Agent
