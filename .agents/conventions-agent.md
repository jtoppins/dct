# Agent component conventions

Context for any session or subagent designing `dct.ai` components
(sensors, actions, goals) or porting agent code from the attic branch
(`attic/dct-2.0-reorganize`). Loaded via the pointers in AGENTS.md.

## Component contracts

- Sensor `update()` returns a **back-pressure** signal, not a state
  change: `true` means the sensor did heavy work this tick (e.g. a GOAP
  scoring pass) and the Agent stops processing further sensors for this
  update window; `false` means the sensor took a cheap early exit and
  later sensors still run. Never condition the return on whether a plan
  was adopted or other state changed.
- Cadence sensors follow the **arm-at-end** contract (documented on
  the `Sensor:update()` interface): the cadence timer is constructed
  but never started in `setup()`; the un-started state means "due
  now", so the first `update()` pass after `Agent:setup()` runs
  immediately and the pass re-arms (`reset` + `start`) at its end,
  making each expiry measured pass-to-pass. `setup()` keeps only
  construction-gated work (WS seeds, desc keys, the failed-setup
  gate); periodic work lives only in the pass, never duplicated
  between `setup()` and `update()`. Back-pressure staggers the first
  passes across ticks (one heavy sensor per tick, in `order`), so a
  composed agent finalizes over the first few update windows rather
  than `UPDATE_TIME` seconds after construction.
- The Planning sensor is the terminal sensor (order 70): nothing
  orders above it. A planless agent runs its aggressive planless
  escape (a full scoring pass returning `true`) on every tick it
  gets; that is only harmless while no sensor executes after
  Planning, so new sensors take order values below 70.
- Constructors keep generic signatures so future factories can share
  them (e.g. `Agent(name, owner, debug)`; the group factory
  `Agent.fromGroup(grp, debug)` is separate and calls `__init`).
- Components are registered, not attached: registry modules
  (`src/dct/ai/sensors.lua`, `actions.lua`, `goals.lua`) auto-register
  built-ins at load time and export a `register()` hook so tests can
  re-arm after `Registry.reset()`.
- Sensors own world state initialization: the Agent's `_ws` starts at
  `WorldState.createAll()` defaults and each composition sensor seeds
  the WS symbols it manages in its `setup()` hook
  (`AircraftSensor`, `SurfaceGroupSensor`, `FacilitySensor` are the
  planned compositions). `Agent:setup()` seeds no WS itself.
  Agreed semantics for the aircraft composition sensor: the initial
  `INAIR` state is seeded at setup from the live units (true only
  when all live units are in air); `HEALTH` is not written at setup —
  the agent is created `OPERATIONAL`.
- **WorldState access protocol**: at runtime, WorldState symbols are
  written only by Action classes; sensors publish observations as
  Agent memory facts. The single exception is setup, where a sensor
  may seed symbols that have no invalid value in their domain
  (booleans such as `INAIR`) so goal relevance is correctly
  calculated and planning considers all needed actions — e.g. the
  aircraft sensor seeds the initial INAIR state, otherwise the
  Takeoff action may never be chosen and the plan can never succeed.
  `Agent:setHealth` is the sanctioned HEALTH lifecycle API (death
  notify and tracker removal flow through it). WS `IDLE` is a special
  case managed by the planner — the planner does not want to be idle —
  so `Agent:replan()` clearing IDLE is sanctioned planner behavior.
- Action order values follow category bands: Start (Takeoff) → Move
  (FlytoNode, FlytoNodeType, FlytoTarget) → Terminal Action (A2ARefuel,
  Idle, Land).
  The planner sequences categories by order and chooses within a
  category by preconditions and cost (band mates share one order
  value; they are alternatives in a plan, never sequence steps).
- FlytoX move actions are command-phase: `enter()` issues the route
  and `isComplete()` reports SUCCESS immediately. The in-range
  threshold belongs to the terminal action, which varies by purpose
  (Land's approach distance, A2ARefuel's 5NM join-up, a future attack
  action's 40NM), so move actions never wait for arrival.
- The tracked group set is frozen by `Agent:setup()`: `addGroup`
  asserts after setup, mirroring the component lock. `removeGroup`
  stays available for dead-group bookkeeping.

## Porting from the attic branch

- Attic code is scaffolding, not design intent: port its structure,
  APIs, and patterns, but verify its logic independently and fix bugs
  found, recording the fixes. Do not preserve attic behavior as
  design intent.
- Verify dcsext v13 signatures against `tests/extern/Scripts/dcsext/`
  before porting an attic call that used the pre-v12 `libs.*` paths.

### Source-of-truth map

The reorganize tip is a mid-refactor WIP snapshot: its own dependencies
may be missing or stale. Before porting, locate the authoritative copy:

- `dct.ai.tasks` is absent on the tip. The complete copy (with
  `Waypoint.createLandingTakeoff`) exists only on
  `attic/dct-2.0-airbase:src/dct/ai/tasks.lua`; the dct-2.0 port maps
  that API to dcsext instead of porting the module.
- `libs/{Timer,vector,Logger,utils}` were deleted on the tip (moved to
  dcsext); use `dcsext.Timer`, `dcsext.vector`, and equivalents.
- `systems/testagent.lua` is stale WIP: it calls `Agent.fromDCSGroup`,
  which does not exist on the tip.
- Known tip ambiguities — surface them as questions, never fix
  silently: `WS.Facts.factKey.DEPARTURE` is referenced but undefined;
  `WS.ID.ATNODE` is missing (the attic A2ARefuel goal builds
  `Property(nil, node)`); HEALTH/STANCE enum values diverge from the
  current branch (current-branch values stand).
- Verify a module actually exists on the named branch before planning a
  port around it (`MoveToNode` exists in no branch or remote; derive
  missing counterparts from their siblings and confirm with the
  author).
