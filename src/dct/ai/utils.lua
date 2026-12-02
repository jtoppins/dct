-- SPDX-License-Identifier: LGPL-3.0

--- utils - utility functions relevant to agents.
-- @module dct.ai.utils

local vector = require("dcsext.vector")
local Fact    = require("dct.interfaces.Fact")
local NodeFact = require("dct.objects.NodeFact")
local CharacterFact = require("dct.objects.CharacterFact")

local utils = {}

--- A unit is live when it exists and its life is 1 or greater; a life
-- below 1 means the unit is in the process of dying and is treated as
-- dead.
-- @param unit DCS Unit object instance
-- @return boolean, true when the unit is live
function utils.is_unit_live(unit)
	return unit ~= nil and unit:isExist() and unit:getLife() >= 1
end

--- Compare two facts' confidence levels and return the fact with the
-- highest confidence.
-- @param factA first fact to compare
-- @param factB second fact to compare
-- @return the fact with the higher confidence
function utils.max_obj_confidence(factA, factB)
	if factA == nil then
		return factB
	elseif factB == nil then
		return factA
	end

	if factA.object.confidence > factB.object.confidence then
		return factA
	end
	return factB
end

--- Find the best fact the agent has in memory.
-- @param agent agent reference
-- @param filter function pointer conforming to the signature required
--   by iterateFacts
-- @param compare optional compare function which follows the
--   signature `newbest compare(bestsofar, newobj)`. The default is to
--   use math.max.
-- @return best fact or nil if no facts found
-- @return the key the best fact is stored under
function utils.find_best_fact(agent, filter, compare)
	compare = compare or math.max
	local best = nil
	local key = nil

	for fkey, fact in agent:iterateFacts(filter) do
		best = compare(best, fact)
		if best == fact then
			key = fkey
		end
	end
	return best, key
end

--- Test if the fact provided is a homebase Node fact.
-- @param fact the fact to test
-- @return true when the fact is a homebase node fact
function utils.is_homebase_fact(fact)
	return fact.type == Fact.TYPES.NODE and
	       fact.objtype.value == NodeFact.TYPES.HOMEBASE
end

--- Calculate the bingo fuel state of the agent as a percentage of
-- its maximum internal fuel.
-- @param agent agent we are interested in
-- @param curpos place to calculate the fuel requirement from
-- @return percent of internal fuel required to return home
function utils.fuel_bingo(agent, curpos)
	local bingomass = agent:getDescKey("reservefuel")
	local cruisespeed = agent:getDescKey("cruisespeed")
	local actype = next(agent:getDescKey("unitTypeCnt"))
	local acdesc = Unit.getDescByName(actype)
	local p = vector.Vec3(curpos)
	local dist = 0
	local facts = {}

	for _, fact in agent:iterateFacts(utils.is_homebase_fact) do
		table.insert(facts, fact)
	end
	-- attic passed max_obj_confidence, which returns a fact not a
	-- boolean, as the sort comparator making the sort degenerate;
	-- sort descending by confidence instead (author-approved
	-- deviation)
	table.sort(facts, function(a, b)
		return a.object.confidence > b.object.confidence
	end)

	-- only consider the top two homebase facts
	local i = 1
	while i <= #facts and i <= 2 do
		local fact = facts[i]
		dist = dist + vector.distance(p, fact.position)
		p = fact.position
		i = i + 1
	end
	bingomass = bingomass + ((0.8 * acdesc.Kmax) * (dist / cruisespeed))
	return bingomass / acdesc.fuelMassMax
end

--- Calculate the fuel mass the agent's groups need to receive to
-- bring every live unit up to the refuelpct fuel fraction; units
-- already at or above refuelpct contribute nothing and each unit
-- uses its own type's fuelMassMax. The fraction comes from the
-- agent's refuelpct desc key, seeded by the Aircraft sensor.
-- @param agent agent we are interested in
-- @return fuel mass in kg the agent's groups need to receive
function utils.refuel_deficit(agent)
	local refuelpct = agent:getDescKey("refuelpct")
	local deficit = 0

	for _, unit in agent:iterateUnits(utils.is_unit_live) do
		local short = math.max(0, refuelpct - unit:getFuel())
		local acdesc = Unit.getDescByName(unit:getTypeName())
		deficit = deficit + short * acdesc.fuelMassMax
	end
	return deficit
end

-- A homebase fact will have
--     object = airbase name
--     objtype = node type
--     path = [optional] path to node
--     position = last known location of the airbase
--- Build a homebase Node fact from a DCS airbase name.
-- @param airbase name of the DCS airbase
-- @param priority the fact's confidence
-- @return the built homebase NodeFact
function utils.build_homebase_fact(airbase, priority)
	local ab = Airbase.getByName(airbase)
	local fact = NodeFact(airbase, priority,
			      NodeFact.TYPES.HOMEBASE)
	fact.position = vector.Vec3(ab:getPoint())
	return fact
end

-- A tanker fact will have
--     object = tanker group/agent name
--     objtype = DCS unit type name
--     position = tanker position at discovery time
--     owner = coalition owning the tanker
--- Build a tanker Character fact from a DCS service-list unit.
-- @param unit DCS unit from coalition.getServiceProviders
-- @param owner coalition that owns the tanker
-- @param importance the fact's confidence
-- @return the built tanker CharacterFact
function utils.build_tanker_fact(unit, owner, importance)
	local fact = CharacterFact(unit:getGroup():getName(),
				   importance, unit:getTypeName())
	fact.position = vector.Vec3(unit:getPoint())
	fact.owner = owner
	return fact
end

return utils
