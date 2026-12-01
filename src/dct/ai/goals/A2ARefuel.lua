-- SPDX-License-Identifier: LGPL-3.0

--- A2ARefuel goal. Desires refueling at the tanker node the goal is
-- constructed with; composed only when a tanker node exists.
-- @classmod dct.ai.goals.A2ARefuel

local class  = require("dcsext.class")
local goap   = require("dcsext.containers.goap")
local IAUS   = require("dcsext.utility")
local Goal   = require("dct.interfaces.Goal")
local WS     = require("dct.ai.WorldState")
local Fact   = require("dct.interfaces.Fact")

--- Score the utility of refueling by the fuel state; the closer the
-- fuel fact is to the bingo state the higher the score.
local function low_fuel(agent)
	local bingofact = agent:getFact(Fact.KEYS.BINGO)
	local fuelfact = agent:getFact(Fact.KEYS.FUEL)
	local typename = next(agent:getDescKey("unitTypeCnt"))
	local acdesc = Unit.getDescByName(typename)
	local maxfuel = acdesc.fuelMassMax
	local refuel = agent:getDescKey("refuelpct")
	local bingo

	if bingofact ~= nil then
		bingo = bingofact.value.value * maxfuel
	else
		bingo = agent:getDescKey("reservefuel") * 1.2
	end

	if refuel == nil then
		refuel = (bingo * 1.5) / maxfuel
	end

	local x = dcsext.math.clamp(fuelfact.value.value,
				    bingo / maxfuel, refuel)
	x = (refuel - x) / (refuel - (bingo / maxfuel))
	return x
end

local iaus = IAUS.IAUS(IAUS.Axis(low_fuel,
				 IAUS.curveTypes.LINEAR,
				 1, 0.5, 0, 0))

local A2ARefuel = class("A2ARefuel", Goal)

--- Constructor.
-- @param node the tanker node fact the agent should refuel at
function A2ARefuel:__init(node)
	Goal.__init(self, goap.WorldState({
		goap.Property(WS.ID.INAIR, true),
		goap.Property(WS.ID.ATNODE, node),
		goap.Property(WS.ID.STANCE, WS.STANCE.REFUELING),
	}), 0.9, iaus)
end

return A2ARefuel
