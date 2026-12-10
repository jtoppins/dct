-- SPDX-License-Identifier: LGPL-3.0

--- Bombing action. The terminal strike against a UNIT, GROUP or
-- STATIC target the goal names via the ATTARGET world state symbol
-- (the memory key the target fact is stored under). Band mate of
-- AttackRunway - the two are alternatives for the same TARGETDEAD
-- symbol, discriminated by fact kind at plan time, never sequence
-- steps - and AIRBASE-kind facts are rejected here in favor of it.
-- Radio tuning is NOT here; it moved to FlytoTarget so the whole
-- ride is on the tactical channel.
--
-- Plan-time gate: the fact must be in memory with a position and a
-- weapon type, its object must resolve and be alive, the ammofact
-- must show AG stores, and the fuel aboard must cover the outbound
-- burn, this action's on-task cost, the minimum reserve and the
-- return leg (`utils.mission_reachable`) - an empty-handed or
-- out-of-fuel agent is unplannable and the planner falls to
-- RTB/Idle. Employment rides a four-point Mission tasking (ingress,
-- offset with the strike task attached, egress, and an unpriced
-- catch-up leg that holds course while the planner catches up),
-- commanded once inside the attack band - setTask semantics replace
-- the FlytoTarget route, exactly as Refueling does. Completion is a
-- three-phase machine: transit to the ingress point (command
-- anchored), employment to weapons release (ingress anchored), and
-- an egress hold so the aircraft leaves the immediate target area
-- before the replan prices the return. Success is the target's
-- death (v1 BDA authority for UNIT/GROUP/STATIC) or weapons away
-- confirmed at the egress point (a strike succeeds once weapons
-- are released; a kill is not guaranteed); a kill before any
-- tasking satisfies the goal outright. FAIL covers the fact leaving
-- memory and the transit or employment windows expiring with no
-- expenditure; a timed-out strike replans, and the ammo gate keeps
-- it plannable while stores remain.
-- @classmod dct.ai.actions.Bombing
local class  = require("dcsext.class")
local WS     = require("dct.ai.WorldState")
local goap   = require("dcsext.containers.goap")
local exec   = require("dcsext.ai.exec")
local tasks  = require("dcsext.ai.tasks")
local Timer  = require("dcsext.Timer")
local vector = require("dcsext.vector")
local Waypoint = require("dcsext.ai.Waypoint")
local Route  = require("dcsext.ai.Route")
local dcsunit = require("dcsext.world").unit
local Action = require("dct.interfaces.Action")
local Fact   = require("dct.interfaces.Fact")
local utils  = require("dct.ai.utils")

--- The in-range threshold is terminal-action policy: the FlytoX
-- move actions complete when the route is commanded, so each
-- terminal action picks its own range (5NM rejoin, 20NM strike).
-- Read per poll as the `attackrange` desc key; inside the threat
-- ring by design, matching the historical R_dest attack prune
-- distance.
local ATTACK_RANGE = 37040 -- 20 NM in meters

--- The strike geometry's fixed legs, in meters: the ingress sits
-- this far back from the offset point, and the egress this far off
-- the inbound radial - 90 degrees right, mid-band of the 60-120
-- degree exit doctrine ("you don't want to fly out the way you flew
-- in"). Doctrine constants, not policies.
local INGRESS_DIST = 22224 -- 12 NM in meters
local EGRESS_DIST  = 12038 -- 6.5 NM in meters

--- The unpriced catch-up leg: the egress course extended by this
-- many seconds of flight, so the DCS AI holds course outbound while
-- the planner catches up after the egress poll succeeds. Reaching
-- it is never required - it exists so a stalled or planless replan
-- cannot leave the aircraft orbiting at the egress point, inside
-- the threat's reach.
local CATCHUP_LEG_TIME = 60 -- seconds of flight past the egress

--- Arrival radius for the ingress and egress polls, in meters: the
-- three anchor waypoints render FLY_OVER_POINT, so the AI must
-- pass through them, and one poll interval at strike speed stays
-- inside this.
local ARRIVAL_RADIUS = 1000

--- Timeout buffer applied to every phase budget: the 20 percent
-- slack over the geometric estimate.
local TIMEOUT_BUFFER = 1.2

--- Default attack-leg time in seconds: the middle waypoint to the
-- release point, priced out of the commanded offset distance. The
-- mission layer overrides it per strike package via the
-- `attacklegtime` desc key (mission-layer policy, not sensor
-- seeding - the same role pathmargin plays for FlightPath).
local ATTACK_LEG_TIME = 25

--- Default ground-attack speed factor: the strike CAS is the cruise
-- CAS times this, converted to a commanded ground speed along the
-- leg (mission-layer `attackspeedfactor` policy; 1.2x cruise is
-- about 500 knots at sea level for the F-15/16/18).
local ATTACK_SPEED_FACTOR = 1.2

--- Plan-time pricing leg: cost() runs with no target in hand, so
-- the strike ground speed converts along a synthetic east leg from
-- the agent's position - altitude-correct, with the along-track
-- wind component; the crosswind error stays inside the timeout
-- buffers and the minimum reserve.
local PRICE_LEG = 10000

-- Completion phases: band poll, transit to ingress, employment to
-- weapons release, egress hold.
local PHASE_BAND, PHASE_TRANSIT, PHASE_EMPLOY, PHASE_EGRESS =
	0, 1, 2, 3

--- Declare the strike succeeded: the action's effect materializes
-- on the live world state (runtime writes are the action bodies'
-- job - the GOAP graph applies effects only to synthesized search
-- states). TARGETDEAD true is the action's declared effect and is
-- written on every success path, delivery included; the FlytoTarget
-- reset re-scopes it for the next target.
-- @param action this action instance
local function succeed(action)
	action.complete = Action.Result.SUCCESS
	action.agent:WS():get(WS.ID.TARGETDEAD).value = true
end

--- The weapons-away trip-wire: AG below the enter-time snapshot
-- means stores were released. The ammofact is the honest fast
-- signal (resolution bounded by the Ammo sensor's staleness
-- contract); a nil snapshot or a vanished ammofact keeps the
-- trip-wire inert.
-- @param action this action instance
-- @treturn bool true when weapons are away
local function weapons_away(action)
	if action._agsnapshot == nil then
		return false
	end

	local ammofact = action.agent:getFact(Fact.KEYS.AMMO)
	return ammofact ~= nil and
	       ammofact.value.value.ag < action._agsnapshot
end

--- Convert a calibrated airspeed to the ground speed along a leg,
-- floored so a strong headwind cannot zero the time math (the
-- profile's floor, one home in dct.ai.utils).
-- @param cas calibrated airspeed in m/s
-- @param a leg start (Vec2, the x/z plane)
-- @param b leg end (Vec2, the x/z plane)
-- @param alt leg altitude in meters
-- @return the ground speed in m/s
local function cas_gs(cas, a, b, alt)
	local gs = dcsunit.CAStoGS(cas,
		{ x = a.x, y = alt, z = a.y, },
		{ x = b.x, y = alt, z = b.y, })
	if gs == nil or gs < utils.GS_FLOOR then
		return utils.GS_FLOOR
	end
	return gs
end

local Bombing = class("Bombing", Action)

--- In-range threshold for the strike, in meters (the default of
-- the `attackrange` desc key).
Bombing.ATTACK_RANGE = ATTACK_RANGE
--- Default attack-leg time in seconds (the `attacklegtime` default).
Bombing.ATTACK_LEG_TIME = ATTACK_LEG_TIME
--- Default strike speed factor (the `attackspeedfactor` default).
Bombing.ATTACK_SPEED_FACTOR = ATTACK_SPEED_FACTOR
--- Ingress stand-off from the offset point, in meters.
Bombing.INGRESS_DIST = INGRESS_DIST
--- Egress offset from the target, in meters.
Bombing.EGRESS_DIST = EGRESS_DIST
--- Catch-up leg duration past the egress, in seconds.
Bombing.CATCHUP_LEG_TIME = CATCHUP_LEG_TIME
--- Arrival radius for the ingress and egress polls, in meters.
Bombing.ARRIVAL_RADIUS = ARRIVAL_RADIUS
--- Buffer applied to every phase budget.
Bombing.TIMEOUT_BUFFER = TIMEOUT_BUFFER

--- Constructor. Terminal band: order 100, GOAP cost 3 as the A*
-- fallback (the A* sums the fuel-priced `cost()` override; Land
-- and A2ARefuel leave the same fallback in place). Preconditions
-- stay empty - the band order sequences the action after the move;
-- the in-range threshold is behavioral. Effects declare the
-- TARGETDEAD kill so the graph's effect index keys the unsatisfied
-- symbol to this action.
-- @param agent the Agent the action is attached to
function Bombing:__init(agent)
	Action.__init(self, agent, 3, {
		-- preconditions
	}, {
		-- effects
		goap.Property(WS.ID.TARGETDEAD, true),
	}, 100)

	self.complete = Action.Result.CONTINUE
	self._tgtkey  = nil
	self._tgtpos  = nil
	self._phase   = PHASE_BAND
	self._geo     = nil
	self._agsnapshot = nil
	-- no fixed timeout: every phase arms the timer with its own
	-- geometric budget (math.huge until the first arm)
	self._timer   = Timer(math.huge, timer.getTime)
end

--- The fact kinds this action accepts. AGENT facts are rejected at
-- the gate (enemy agents are not in our tracker; AGENT-typed facts
-- are friendlies); AIRBASE facts belong to AttackRunway.
-- @param fact the goal's target fact
-- @treturn bool true when the fact kind may be struck by this
--   action
function Bombing:acceptedKind(fact)
	local kind = fact:getObjectKind()
	return kind == Fact.OBJKIND.UNIT or
	       kind == Fact.OBJKIND.GROUP or
	       kind == Fact.OBJKIND.STATIC
end

--- Per-class plan-time target validation beyond the shared gate.
-- The default accepts anything the shared gate already vetted.
-- @param fact the goal's target fact
-- @param obj the fact's resolved DCS object
-- @treturn bool true when the target is strikable by this action
function Bombing:validateTarget(--[[fact, obj]])
	return true
end

--- The attack-leg time policy: seconds from the middle waypoint to
-- the release point (the commanded offset distance prices out of
-- it).
-- @return the attack-leg time in seconds
function Bombing:legTime()
	return self.agent:getDescKey("attacklegtime") or ATTACK_LEG_TIME
end

--- The commanded strike ground speed: the cruise CAS scaled by the
-- `attackspeedfactor` policy, converted along the given leg.
-- @param a leg start (Vec2, the x/z plane)
-- @param b leg end (Vec2, the x/z plane)
-- @param alt the leg altitude in meters
-- @return the ground speed in m/s
function Bombing:strikeGS(a, b, alt)
	local cas = (self.agent:getDescKey("cruisespeed") or 0) *
		(self.agent:getDescKey("attackspeedfactor") or
		 ATTACK_SPEED_FACTOR)
	return cas_gs(cas, a, b, alt)
end

--- Build the four-point strike geometry around the fact's position
-- on the direct agent-to-target course: the ingress INGRESS_DIST
-- back from the offset point, the offset one attack leg short of
-- the target (DCS paths the final leg itself once the task fires),
-- the egress EGRESS_DIST off the inbound radial at 90 degrees
-- right, and the catch-up leg extending the egress course by
-- CATCHUP_LEG_TIME of flight. The commanded altitude is the agent's
-- altitude at command time.
-- @param fact the target fact (position authority)
-- @param _ the fact's resolved DCS object (unused here)
-- @treturn table the geometry `{ ingress, offset, egress, exit }`
--   as Vec2 points plus the `gs` and `alt` scalars, or nil without
--   a live agent position
function Bombing:strikeGeometry(fact, _)
	local pos = self.agent:getPoint()
	if pos == nil then
		return nil
	end
	local alt = pos.y
	local agentpos = vector.Vec2(pos)
	local target = vector.Vec2(fact:getPosition())

	local inbound = vector.unitvec(target - agentpos)
	if inbound == nil then
		-- the agent sits on the target: any course serves,
		-- the egress offset carries the exit
		inbound = vector.Vec2.new(0, -1)
	end

	local gs = self:strikeGS(agentpos, target, alt)
	local offset = target - inbound * (gs * self:legTime())
	local ingress = offset - inbound * INGRESS_DIST
	local egressdir = inbound:rotate(math.pi / 2)
	local egress = target + egressdir * EGRESS_DIST
	local exit = egress + egressdir * (gs * CATCHUP_LEG_TIME)

	return {
		ingress = ingress, offset = offset,
		egress = egress, exit = exit,
		gs = gs, alt = alt,
	}
end

--- Build the strike task for the target's kind at the one-pass
-- expenditure policy (the agents are configured to release all
-- stores in a single pass, so a delivered strike leaves nothing to
-- re-attack).
-- @param fact the target fact
-- @param obj the fact's resolved DCS object
-- @param _ the geometry table (unused here; the runway subclass
--   reads its threshold out of it)
-- @return the task table, or nil when the kind has no strike task
-- @return the task type classification
function Bombing:strikeTask(fact, obj, _)
	local params = {
		weaponType = fact:getWeapontype(),
		expend = AI.Task.WeaponExpend.ALL,
	}
	local kind = fact:getObjectKind()

	if kind == Fact.OBJKIND.UNIT then
		return tasks.attackUnit(obj, params)
	elseif kind == Fact.OBJKIND.GROUP then
		params.groupAttack = true
		return tasks.attackGroup(obj, params)
	elseif kind == Fact.OBJKIND.STATIC then
		return tasks.attackMapObject(fact:getPosition(), params)
	end
	return nil
end

--- The subclass's on-task overhead in seconds: the runway carpet
-- run adds its fixed allowance, a point strike has none.
-- @return number the extra on-task seconds
function Bombing:employExtraTime()
	return 0
end

--- Render the geometry into the four-point Mission route and
-- command it, replacing the FlytoTarget route (setTask semantics,
-- exactly as Refueling does). Prices the transit ground speed and
-- the employment window on the way in, then stashes the geometry
-- for the completion polls. All four waypoints share one commanded
-- ground speed and the agent's altitude at command; the three
-- anchor waypoints render FLY_OVER_POINT so the polls see true
-- arrivals and the strike task fires on one, and the strike task
-- rides the middle waypoint's ComboTask.
-- @param geo the geometry table from strikeGeometry
-- @param task the strike task table
-- @param tasktype the task type classification
-- @treturn bool true when the route was commanded
function Bombing:commandRoute(geo, task, tasktype)
	local pos = self.agent:getPoint()
	if pos == nil then
		return false
	end
	local agentpos = vector.Vec2(pos)
	geo.cruisegs = cas_gs(
		self.agent:getDescKey("cruisespeed") or 0,
		agentpos, geo.ingress, geo.alt)
	geo.employtime = vector.distance(geo.ingress, geo.offset) /
		geo.gs + self:legTime() + self:employExtraTime()

	local function addwpt(p2d, wpaction, name)
		local wpt = Waypoint(vector.Vec3.new(p2d.x, geo.alt,
						     p2d.y),
				     Waypoint.wpType.TURNING_POINT,
				     wpaction, geo.gs, name)
		wpt:setAlt(geo.alt, AI.Task.AltitudeType.BARO)
		return wpt
	end

	-- the three anchor waypoints render FLY_OVER_POINT so a
	-- corner-cut turn cannot skip the ingress/egress point the
	-- position poll is waiting on; the exit is a normal turn
	local wpts = {
		addwpt(geo.ingress, Waypoint.wpAction.FLY_OVER_POINT,
		       "ingress"),
		addwpt(geo.offset, Waypoint.wpAction.FLY_OVER_POINT,
		       "attack"),
		addwpt(geo.egress, Waypoint.wpAction.FLY_OVER_POINT,
		       "egress"),
		addwpt(geo.exit, Waypoint.wpAction.TURNING_POINT,
		       "exit"),
	}
	wpts[2]:addTask(task, tasktype)

	self._geo = geo
	local rtask, rtype = Route(true, wpts):get()
	self.agent:doTasksForeachGroup({
		exec.wrapTask(rtask, rtype),
	})
	return true
end

--- Command the strike: resolve the object, build the geometry and
-- the kind's task through the subclass hooks, and render the
-- four-point route. Fails without commanding when any step cannot
-- produce its piece.
-- @param fact the target fact, current at call time
-- @treturn bool true when the route was commanded
function Bombing:commandAttack(fact)
	local obj = fact:getObject()
	if obj == nil then
		return false
	end
	local geo = self:strikeGeometry(fact, obj)
	if geo == nil then
		return false
	end
	local task, tasktype = self:strikeTask(fact, obj, geo)
	if task == nil then
		return false
	end
	return self:commandRoute(geo, task, tasktype)
end

--- The on-task window in seconds: the employment band at the
-- commanded strike ground speed, two attack legs (the offset
-- distance out, the release-to-egress diagonal back - the leg sum
-- overprices the true diagonal, the safe direction for a fuel
-- gate), plus the subclass's on-task overhead. Priced along the
-- synthetic pricing leg from the agent's position: plan time has
-- no target in hand.
-- @return number the on-task time in seconds
function Bombing:onTaskTime()
	local pos = self.agent:getPoint()
	if pos == nil then
		return 0
	end
	local a = vector.Vec2(pos)
	local gs = self:strikeGS(a, vector.Vec2.new(a.x + PRICE_LEG,
						     a.y), pos.y)
	local range = self.agent:getDescKey("attackrange") or
		ATTACK_RANGE
	return (range + EGRESS_DIST)/gs + 2 * self:legTime()
end

--- On-task fuel expenditure for the GOAP plan cost: the whole
-- commanded employment window at the strike flow rate - fuel
-- expended, never a gain, and agent-level context only (the A*
-- calls cost() with no arguments). The strike flow is military
-- power capped for afterburning types at min(1.3 * Kmax, Kab) - a
-- strike runs a bit above military, not the whole way to max AB -
-- and non-afterburning types degrade to exactly Kmax. Missing
-- performance data prices nothing; the mission gate fails on the
-- same data anyway.
-- @return number the on-task fuel expenditure in kg
function Bombing:cost()
	local acdesc = self.agent:getDescKey("desc")
	local cruisespeed = self.agent:getDescKey("cruisespeed")
	if acdesc == nil or acdesc.Kmax == nil or
	   cruisespeed == nil then
		return 0
	end
	local flow = math.min(1.3 * acdesc.Kmax, utils.maxflow(acdesc))
	return flow * self:onTaskTime()
end

--- Plan-time gate: the goal's target fact must exist in memory
-- with a position and a weapon type, its object must resolve and
-- be alive, the ammofact must show AG stores, the fact kind must
-- be one this action accepts, and the fuel aboard must cover the
-- outbound burn, this terminal's on-task cost, the minimum
-- reserve, and the return leg - the strike leaves the agent over
-- hostile territory with less fuel than it arrived with, so the
-- mission prices the way home (`want_return`, the retpath
-- FlightPath already computes on every non-homebase fact). The
-- gate failing keeps GOAP from selecting the Attack goal at all;
-- an unplannable goal leaves the planner with the lower-scoring
-- goals.
-- @param goal the goal world state being planned for
-- @treturn bool true when the action may be planned
function Bombing:checkProceduralPreconditions(goal)
	local key = goal:get(WS.ID.ATTARGET).value
	local fact = self.agent:getFact(key)
	if fact == nil or fact:getPosition() == nil then
		return false
	end

	if not self:acceptedKind(fact) then
		return false
	end

	if fact:getWeapontype() == nil then
		return false
	end

	local obj = fact:getObject()
	if obj == nil or not fact:isAlive() then
		return false
	end

	if not self:validateTarget(fact, obj) then
		return false
	end

	local ammofact = self.agent:getFact(Fact.KEYS.AMMO)
	-- nil until the Ammo sensor lands: unplannable, the same
	-- answer as an empty-handed agent
	if ammofact == nil or ammofact.value.value.ag <= 0 then
		return false
	end

	return utils.mission_reachable(self.agent, fact, self:cost(),
					true)
end

--- Snapshot the target key and position, and the AG store count the
-- trip-wire compares against; reset the completion machine to the
-- band phase. Fails - terminally, a failed entry never completes -
-- when the goal's fact has left memory or lost its position; the
-- failure is the replan trigger, never masked.
function Bombing:enter()
	self.complete = Action.Result.CONTINUE
	self._phase = PHASE_BAND
	self._geo = nil

	local plan = self.agent:getPlan()
	local key = plan:getGoal():WS():get(WS.ID.ATTARGET).value

	local fact = self.agent:getFact(key)
	if fact == nil or fact:getPosition() == nil then
		self._tgtkey = nil
		self._tgtpos = nil
		self._agsnapshot = nil
		self.complete = Action.Result.FAIL
		return
	end

	self._tgtkey = key
	self._tgtpos = vector.Vec3(fact:getPosition())
	local ammofact = self.agent:getFact(Fact.KEYS.AMMO)
	if ammofact ~= nil then
		self._agsnapshot = ammofact.value.value.ag
	end
end

--- Latch the strike's success and arm the egress hold: the release
-- is already confirmed (death or the trip-wire), so the remaining
-- job is escaping the immediate target area before the replan
-- prices the return. The budget is the distance to the egress
-- point at the strike ground speed, taken now; without a live
-- position the hold falls through on its next expiry.
-- @param action this action instance
local function release(action)
	action._phase = PHASE_EGRESS
	local pos = action.agent:getPoint()
	local geo = action._geo
	local budget = TIMEOUT_BUFFER
	if pos ~= nil then
		budget = vector.distance(vector.Vec2(pos),
					 vector.Vec2(geo.egress)) /
			geo.gs * TIMEOUT_BUFFER
	end
	action._timer:reset(budget)
	action._timer:start()
end

--- Band poll: a target that dies before any tasking satisfies the
-- goal outright (no route was commanded and there is no escape leg
-- to fly - the mission aborts and the planner selects the next
-- goal), and inside the attack range the four-point route is
-- commanded once and the transit phase arms.
-- @param action this action instance
-- @param fact the target fact, current at call time
-- @treturn Action.Result the action's result after the poll
local function band_poll(action, fact)
	if not fact:isAlive() then
		succeed(action)
		return action.complete
	end

	local pos = action.agent:getPoint()
	if pos == nil then
		return action.complete
	end
	local range = action.agent:getDescKey("attackrange") or
		ATTACK_RANGE
	if vector.distance(vector.Vec3(pos), action._tgtpos) > range
	then
		return action.complete
	end

	if not action:commandAttack(fact) then
		action.complete = Action.Result.FAIL
		return action.complete
	end

	action._phase = PHASE_TRANSIT
	local geo = action._geo
	local transit = vector.distance(vector.Vec2(pos),
					vector.Vec2(geo.ingress)) /
		geo.cruisegs * TIMEOUT_BUFFER
	action._timer:reset(transit)
	action._timer:start()
	return action.complete
end

--- Transit poll: arrival at the ingress point re-arms the
-- employment window; expiry with the aircraft still inbound fails
-- the action into a replan, where the gate re-vets before any
-- re-command. Arrival is checked before expiry so an agent
-- already at the ingress point cannot trip a zero budget.
-- @param action this action instance
-- @treturn Action.Result the action's result after the poll
local function transit_poll(action)
	action._timer:update()
	local pos = action.agent:getPoint()
	if pos ~= nil and
	   vector.distance(vector.Vec2(pos),
			   vector.Vec2(action._geo.ingress)) <=
	   ARRIVAL_RADIUS then
		action._phase = PHASE_EMPLOY
		action._timer:reset(action._geo.employtime *
				    TIMEOUT_BUFFER)
		action._timer:start()
		return action.complete
	end
	if action._timer:expired() then
		action.complete = Action.Result.FAIL
	end
	return action.complete
end

--- Employment poll: the release window (ingress through the attack
-- leg) closing with no expenditure fails the action into a
-- replan; the release itself is latched by the caller.
-- @param action this action instance
-- @treturn Action.Result the action's result after the poll
local function employ_poll(action)
	action._timer:update()
	if action._timer:expired() then
		action.complete = Action.Result.FAIL
	end
	return action.complete
end

--- Egress-hold poll: arrival at the egress point succeeds, and so
-- does the hold's expiry - the delivery is latched, so the escape
-- is best-effort and a replan from the current position is the
-- honest outcome rather than a hang (or a FAIL that would
-- un-declare a delivered strike).
-- @param action this action instance
-- @treturn Action.Result the action's result after the poll
local function egress_poll(action)
	action._timer:update()
	local pos = action.agent:getPoint()
	if pos ~= nil and
	   vector.distance(vector.Vec2(pos),
			   vector.Vec2(action._geo.egress)) <=
	   ARRIVAL_RADIUS then
		succeed(action)
		return action.complete
	end
	if action._timer:expired() then
		succeed(action)
	end
	return action.complete
end

--- Per-phase completion dispatch: the band phase commands on range
-- and treats a foreign kill as goal success; later phases latch a
-- release (death or weapons away) and fly the egress hold before
-- succeeding.
-- @param action this action instance
-- @param fact the target fact, current at call time
-- @treturn Action.Result the poll's result
local function poll(action, fact)
	if action._phase == PHASE_BAND then
		return band_poll(action, fact)
	end

	if action._phase ~= PHASE_EGRESS and
	   (not fact:isAlive() or weapons_away(action)) then
		release(action)
	end
	if action._phase == PHASE_EGRESS then
		return egress_poll(action)
	end
	if action._phase == PHASE_TRANSIT then
		return transit_poll(action)
	end
	return employ_poll(action)
end

--- Tracks when the action is complete. The band phase polls the
-- target's liveness first, so a kill by anyone else succeeds
-- without employing; after the route is commanded a release latch
-- holds the action through the egress point. A FAIL from enter,
-- from the fact leaving memory, or from a transit/employment
-- expiry is terminal: re-evaluating must not mask it. An
-- isComplete poll before enter() is a no-op.
-- @treturn Action.Result.SUCCESS once the strike is delivered and
--   the egress point is reached (or its hold expires), or a
--   foreign kill retired the target, FAIL when the fact left
--   memory or a pre-release window expired with no expenditure,
--   CONTINUE otherwise
function Bombing:isComplete()
	if self.complete == Action.Result.FAIL then
		return self.complete
	end
	if self._tgtkey == nil then
		return self.complete
	end

	local fact = self.agent:getFact(self._tgtkey)
	if fact == nil then
		self.complete = Action.Result.FAIL
		return self.complete
	end
	return poll(self, fact)
end

return Bombing
