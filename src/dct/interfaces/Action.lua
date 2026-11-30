-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local goap  = require("dcsext.containers.goap")
local EventHandler = require("dcsext.interfaces.EventHandler")

--- A simple Action interface. Represents a discrete set of tasks
-- to be done that achieve a given state.
--
-- @field agent [obj] reference to owning agent object
-- @field order [int] defines the sort order the action will appear in the
--   plan, a higher number means later in the plan. The default is 1.
--
-- lua-libs Action object for descriptions of fields cost, precond,
-- effects, and methods.
local Action = class("Action", goap.Action, EventHandler)

--- add __lt handler for Actions so they can be ordered correctly,
-- higher order numbers will cause the action to execute later in
-- the plan.
function Action.__mt.__lt(self, other)
	return self.order < other.order
end

function Action.__mt.__tostring(action)
	return string.format("%s(%d)", action.__clsname or "__unknown__",
			     action.order)
end

--- Constructor.
function Action:__init(agent, cost, precond, effects, order)
	goap.Action.__init(self, cost, precond, effects)
	EventHandler.__init(self)
	self.order = order or 1
	self.agent = agent
	self.Result = nil
end

Action.Result = {
	["SUCCESS"]  = 1,  -- action completed successfully
	["CONTINUE"] = 0,  -- action is still running
	["FAIL"]     = -1, -- action can no longer be completed
}

--- Called when this action becomes the active action
-- @return none
function Action:enter()
end

--- Determine if the action is complete.
-- @return 1 if action was completed successfully
-- @return 0 if action is still working
-- @return -1 if action can not longer be completed
function Action:isComplete()
	return Action.Result.FAIL
end

return Action
