-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local goap  = require("dcsext.containers.goap")
local json  = require("dcsext.json")
local NodeFact = require("dct.objects.NodeFact")

--- Represents an abstract symbol state relative to the agent
local WorldState = class("dct-worldstate", goap.WorldState)

--- Agent states
WorldState.ID = {
	["IDLE"]           = "idle",           -- <bool>
	["INAIR"]          = "inAir",          -- <bool>
	["ROE"]            = "roe",            -- <enum> AI.Option.Air.val.ROE.*
	["HEALTH"]         = "health",         -- <enum> WS.Health
	["ATNODE"]         = "atNode",         -- <node fact>
	["ATNODETYPE"]     = "atNodeType",     -- <enum>
	["ATTARGET"]       = "atTarget",       -- <agent-name>, -1 until set
	["TARGETDEAD"]     = "targetDead",     -- <bool> the target named
	                                           -- by ATTARGET is dead
	["STANCE"]         = "stance",         -- <enum>
	["REACTEDTOEVENT"] = "reactedToEvent", -- <event-id>
}

--- General health of the Agent.
WorldState.HEALTH = {
	["UNKNOWN"]       = -1,
	["DEAD"]          = 0, -- agent is dead
	["DAMAGED"]       = 1, -- combat ineffective, repairs needed
	["OPERATIONAL"]   = 2, -- agent is combat effective
}

--- Stance types the agent can have
WorldState.STANCE = {
	["UNKNOWN"]   = "unknown",    -- whatever the setting were at spawn
	["REFUELING"] = "refueling",  -- agent is A2A refueling
}

--- GOAP graph used to plan with the Actions available to an Agent.
WorldState.Graph = goap.Graph

function WorldState.__mt.__tostring(ws)
	local tbl = {}

	for _, v in ws:iterate() do
		tbl[v.id] = v.value
	end

	return json:encode(tbl)
end

function WorldState.createAll()
	local ws = WorldState()
	for _, v in pairs(WorldState.ID) do
		local val = false
		if v == WorldState.ID.STANCE then
			val = WorldState.STANCE.UNKNOWN
		elseif v == WorldState.ID.HEALTH then
			val = WorldState.HEALTH.OPERATIONAL
		elseif v == WorldState.ID.ROE then
			val = -1
		elseif v == WorldState.ID.ATNODE then
			val = NodeFact.TYPES.INVALID
		elseif v == WorldState.ID.ATNODETYPE then
			val = NodeFact.TYPES.INVALID
		elseif v == WorldState.ID.ATTARGET then
			val = -1
		end
		ws:add(goap.Property(v, val))
	end
	ws.createAll = nil
	return ws
end

function WorldState:__init(props)
	goap.WorldState.__init(self, props)
	self.ID = nil
	self.HEALTH = nil
	self.STANCE = nil
end

return WorldState
