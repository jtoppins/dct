-- SPDX-License-Identifier: LGPL-3.0

--- Return To Base (RTB) goal. Once a group hits bingo fuel this goal
-- should be the most desirable goal. The goal is weighted heavier
-- than all other goals.
-- @classmod dct.ai.goals.RTB

local class  = require("dcsext.class")
local goap   = require("dcsext.containers.goap")
local IAUS   = require("dcsext.utility")
local Goal   = require("dct.interfaces.Goal")
local WS     = require("dct.ai.WorldState")
local Fact   = require("dct.interfaces.Fact")
local NodeFact = require("dct.objects.NodeFact")

--- Once bingo fuel is reached return 1. If we have more than 40%
-- above bingo return 0.
local function bingo_fuel(agent)
	local bingofact = agent:getFact(Fact.KEYS.BINGO)
	local fuelfact = agent:getFact(Fact.KEYS.FUEL)
	local typename = next(agent:getDescKey("unitTypeCnt"))
	local acdesc = Unit.getDescByName(typename)
	local maxfuel = acdesc.fuelMassMax
	local bingo

	if bingofact ~= nil then
		bingo = bingofact.value.value * maxfuel
	else
		bingo = agent:getDescKey("reservefuel") * 1.2
	end

	-- a zero bingo (no computable homebase route) would make the
	-- band zero-width and the normalization divide by zero
	if bingo <= 0 then
		return 0
	end

	local min = (bingo * 1.0) / maxfuel
	local max = (bingo * 1.4) / maxfuel
	local x = dcsext.math.clamp(fuelfact.value.value, min, max)

	x = (max - x) / (max - min)
	return x
end

local iaus = IAUS.IAUS(IAUS.Axis(bingo_fuel,
				 IAUS.curveTypes.LINEAR,
				 1, 2, 0, 0))

local RTB = class("RTB", Goal)

--- Constructor.
function RTB:__init()
	Goal.__init(self, goap.WorldState({
		goap.Property(WS.ID.INAIR, false),
		goap.Property(WS.ID.ATNODETYPE,
			      NodeFact.TYPES.HOMEBASE),
	}), 1, iaus)
end

return RTB
