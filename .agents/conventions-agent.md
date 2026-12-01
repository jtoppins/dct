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
  planned compositions). `Agent:setup()` seeds no WS itself. Agreed
  semantics for the group-composition sensor: `INAIR` is true only when
  all alive units are in air (mixed state -> false at construction);
  `HEALTH` is `DEAD` (no alive units), `DAMAGED` (any alive unit with
  `getLife() < getLife0()`), else `OPERATIONAL`; groups reporting zero
  units keep the defaults.
- The tracked group set is frozen by `Agent:setup()`: `addGroup`
  asserts after setup, mirroring the component lock. `removeGroup`
  stays available for dead-group bookkeeping.

## Porting from the attic branch

- Attic behavior is design intent. Deviations must be surfaced to the
  author as questions, not silently "fixed"; agreed deviations are
  recorded in the implementation plan.
- Verify dcsext v12 signatures against `tests/extern/Scripts/dcsext/`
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
