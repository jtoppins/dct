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
-- state symbols they own in this method.
-- @return boolean; false signals the sensor could not initialize the
--     Agent and finalization stops
function Sensor:setup()
	return true
end

--- Called periodically by the Agent. If the function returns true this
-- terminates further processing of sensors that have update functions.
-- @return boolean; true stops further sensor processing for this update
--     window
function Sensor:update()
	return false
end

return Sensor
