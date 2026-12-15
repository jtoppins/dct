-- SPDX-License-Identifier: LGPL-3.0

local class = require("dcsext.class")
local EventHandler = require("dcsext.interfaces.EventHandler")

--- Defines the Sensor interface.
--
-- @field agent [ref] reference to owning agent
-- @field order [int] defines the order of execution of the sensor's update
--     function, a larger number means the sensor will be updated later
--
-- List of optional functions:
-- table marshal()
--    Called when Agent:marshal() is called. Is called before the Agent's
--    data is marshalled. This gives the Sensor the opportunity to "fixup"
--    any Agent data. The Sensor can store additional data in the agent.
-- void  onEvent(event)
--    Called when the Agent receives an event
-- void  spawn()
--    Spawn any DCS object the sensor may need. The Agent's spawned flag is
--    still false and Sensor should not relying on anything external to it.
-- void  spawnPost()
--    Take any post spawning actions. The Agent's spawned flag is true and
--    Sensor can rely on data obtained from the Agent object.
-- void  despawn()
--    Same as spawn() except in reverse.
-- void  despawnPost()
--    Same as spawnPost().
-- void  onReplan()
--    Called synchronously from Agent:replan(), after the current
--    plan has been cleared and before the caller adopts a
--    replacement; sensors drop or re-key plan-scoped state here.
--    FlightPath uses it to demote the previous adoption's PATH.NOW
--    mark (see dct.ai.sensors.FlightPath:onReplan).
local Sensor = class("Sensor", EventHandler)

--- add __lt handler for Sensors so they can be ordered correctly,
-- larger numbers will cause the sensor to appear later in the list.
function Sensor.__mt.__lt(self, other)
	return self.order < other.order
end

--- Constructor.
function Sensor:__init(agent, order)
	EventHandler.__init(self)
	self.agent = agent
	self.order = order
end

--- Does any setup needed, called to finalize an Agent's construction.
-- Sensors that manage a DCS object composition seed the Agent's world
-- state symbols they own in this method. A cadence timer is left
-- un-started here; see update() for the arm-at-end contract.
-- @return boolean; false signals the sensor could not initialize the
--     Agent and finalization stops
function Sensor:setup()
	return true
end

--- Called periodically by the Agent. If the function returns true this
-- terminates further processing of sensors that have update functions.
--
-- Cadence contract for sensors that run on a timer (the arm-at-end
-- pattern): construct the cadence timer in the constructor, but do
-- not start it in setup(); the un-started timer means "due now", so
-- the first update after Agent:setup() runs the heavy pass
-- immediately; the pass resets and starts the timer at its end, so
-- each later expiry is measured pass-to-pass and updates between
-- expiries are cheap false exits. Setup keeps only
-- construction-gated work (world state seeds, description keys,
-- failed-setup finalization); periodic work belongs to the first
-- pass and is never duplicated between setup and update.
-- @return boolean; true stops further sensor processing for this update
--     window
function Sensor:update()
	return false
end

return Sensor
