-- SPDX-License-Identifier: LGPL-3.0

--- FlytoTarget action. Routes the agent toward the target the goal
-- names via the ATTARGET world state symbol, whose value is the
-- memory key the target fact is stored under; the fact is looked up
-- directly in memory under that name. Unlike FlytoNode it records no
-- destination desc key, so no terminal action inherits this route.
-- Like every FlytoX action this completes when the route has been
-- commanded, not on arrival: the in-range threshold belongs to the
-- terminal action, which varies by purpose (5NM rejoin, 40NM attack).
--
-- Two strike-support behaviors ride on the move leg. Its effects
-- carry the TARGETDEAD reset (`false`) alongside the ATTARGET
-- wildcard: re-scoping the target un-satisfies the kill symbol, so
-- the terminal action is forced into every plan and a second-target
-- strike never plans as a bare move. And on the route-command
-- success it records the runtime ATTARGET value and the reset on the
-- live world state - a mid-flight replan then no longer re-commands
-- the route (the effect is already satisfied) - and tunes the
-- group's radio to the fact's frequency when the fact carries one.
-- The tune is fact-keyed, not goal-keyed: any FlytoTarget to a fact
-- with a `radiofreq` tunes at route-command, and tanker facts carry
-- none.
-- @classmod dct.ai.actions.FlytoTarget

local class    = require("dcsext.class")
local WS       = require("dct.ai.WorldState")
local goap     = require("dcsext.containers.goap")
local exec     = require("dcsext.ai.exec")
local commands = require("dcsext.ai.commands")
local Action   = require("dct.interfaces.Action")
local Flyto    = require("dct.ai.actions.Flyto")

local FlytoTarget = class("FlytoTarget", Flyto)

--- Constructor.
-- @param agent the Agent the action is attached to
function FlytoTarget:__init(agent)
	Flyto.__init(self, agent, 3, {
		-- preconditions
		goap.Property(WS.ID.INAIR, true),
	}, {
		-- effects; the wildcard matches the goal's specific
		-- ATTARGET value, the route flown is to the goal's
		-- target. The TARGETDEAD reset is load-bearing: after
		-- a completed strike the live symbol is true, and
		-- without the reset an Attack goal for the next
		-- target would be satisfied by the move leg alone -
		-- the aircraft would fly there, declare victory and
		-- employ nothing.
		goap.Property(WS.ID.ATTARGET, goap.Property.ANYHANDLE),
		goap.Property(WS.ID.TARGETDEAD, false),
	}, 10)
end

--- The goal's ATTARGET value is the memory key the target fact is
-- stored under (its `getKey` name), so this is a direct memory-key
-- lookup rather than an identity scan of the fact set. No
-- destination desc key is recorded: the plan goal's WS is the
-- destination authority, read by the corridor check and any
-- follow-on action.
-- @param goal the goal world state being planned for
-- @return the goal's target fact, or nil when it is unknown
function FlytoTarget:resolveFact(goal)
	return self.agent:getFact(goal:get(WS.ID.ATTARGET).value)
end

--- Command the route via the base class, then on the success
-- transition record the runtime ATTARGET value and the TARGETDEAD
-- reset on the live world state (runtime writes are the action
-- bodies' job - the GOAP graph applies effects only to synthesized
-- search states), and tune the group's radio when the resolved fact
-- carries a `radiofreq`. The tune is a COMMAND-class task, so it
-- routes to controller:setCommand and never replaces the
-- just-commanded route.
function FlytoTarget:enter()
	Flyto.enter(self)
	if self.complete ~= Action.Result.SUCCESS then
		return
	end

	local goal = self.agent:getPlan():getGoal():WS()
	local key = goal:get(WS.ID.ATTARGET).value
	local ws = self.agent:WS()
	ws:get(WS.ID.ATTARGET).value = key
	ws:get(WS.ID.TARGETDEAD).value = false

	local fact = self:resolveFact(goal)
	if fact ~= nil and fact:getRadiofreq() ~= nil then
		self.agent:doTasksForeachGroup({
			exec.wrapTask(
				commands.setFrequency(fact:getRadiofreq())),
		})
	end
end

return FlytoTarget
