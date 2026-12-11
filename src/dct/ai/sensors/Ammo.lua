-- SPDX-License-Identifier: LGPL-3.0

--- Ammo sensor. Totals the tracked agent's weapon stores by category
-- (GUN / AA / AG) across every unit in every group the agent tracks
-- and publishes them as the `AMMO` fact, so the strike band's
-- procedural gate (`ag > 0`) and the weapons-away trip-wire can read
-- honest store counts instead of live state.
--
-- Cadence is short (15 s) because stores change in bursts: a dirty
-- bit set by SHOT / SHOOTING_END / TAKEOFF events drives a re-read
-- gated by the 15 s poll timer, and a 120 s unconditional refresh
-- catches jettisoned stores no event reports. Heavy work runs only on
-- a successful recompute (back-pressure true); cheap exits return
-- false.
--
-- `Unit:getAmmo()` semantics: a table means the state is known (an
-- empty table means no stores left); `nil` means the state is unknown
-- (e.g. a networked unit whose server has not answered yet). On an
-- unknown state the sensor must NOT overwrite the current AMMO fact;
-- it re-arms the 15 s poll timer and retries later.
-- @classmod dct.ai.sensors.Ammo

local class     = require("dcsext.class")
local Timer     = require("dcsext.Timer")
local Sensor    = require("dct.interfaces.Sensor")
local Fact      = require("dct.interfaces.Fact")
local ValueFact = require("dct.objects.ValueFact")
local AmmoCount = require("dcsext.objects.AmmoCount")

local POLL_TIME    = 15
local REFRESH_TIME  = 120

local Ammo = class("Ammo", Sensor)

--- Recompute the store totals across every unit the agent tracks and
-- publish them as the AMMO fact. Returns true on success, false when
-- the helper's `known` latch reports an unknown state (`getAmmo()`
-- returned nil) — in that case the current fact is left untouched so
-- a stale/known count is never replaced by a partial or empty one.
-- A method (not a local) so subclasses can override the
-- computation.
function Ammo:recompute()
	local ammo = AmmoCount()
	for _, unit in self.agent:iterateUnits() do
		ammo:add(unit)
	end
	if not ammo.known then
		return false
	end
	local totals = ammo.totals
	self.agent:setFact(Fact.KEYS.AMMO, ValueFact({
		gun = totals[AmmoCount.GUN].count,
		aa  = totals[AmmoCount.AA].count,
		ag  = totals[AmmoCount.AG].count,
	}, 1))
	return true
end

--- Constructor. Cadence timers are constructed but never started:
-- un-started means "due now", so the first update() pass after
-- Agent:setup() runs the heavy pass immediately.
function Ammo:__init(agent)
	Sensor.__init(self, agent, 50)
	self._dirty = false
	self._poll = Timer(POLL_TIME, timer.getTime)
	self._refresh = Timer(REFRESH_TIME, timer.getTime)
end

--- Construction only: no heavy work, no fact published (arm-at-end).
-- @return boolean true
function Ammo:setup()
	self._dirty = false
	return true
end

--- Mark the store state dirty on a weapons event. Cheap handler: no
-- DCS reads, no recomputation.
function Ammo:onEvent(event)
	if event.id == world.event.S_EVENT_SHOT or
	   event.id == world.event.S_EVENT_SHOOTING_END or
	   event.id == world.event.S_EVENT_TAKEOFF then
		self._dirty = true
	end
end

--- Periodic update. Returns true (back-pressure) only when a
-- recompute ran and published; false on every cheap exit or on an
-- unknown ammo state.
function Ammo:update()
	self._poll:update()
	self._refresh:update()

	local poll_due = not self._poll:started()
	if not poll_due then
		poll_due = self._poll:expired()
	end
	local refresh_due = not self._refresh:started()
	if not refresh_due then
		refresh_due = self._refresh:expired()
	end

	if not poll_due and not refresh_due then
		return false
	end

	local need_recompute = self._dirty or refresh_due

	if poll_due and not need_recompute then
		self._poll:reset()
		self._poll:start()
		return false
	end

	local ok = self:recompute()
	if not ok then
		self._dirty = true
		self._poll:reset()
		self._poll:start()
		self._refresh:reset()
		self._refresh:start()
		return false
	end

	self._dirty = false
	self._poll:reset()
	self._poll:start()
	self._refresh:reset()
	self._refresh:start()
	return true
end

return Ammo