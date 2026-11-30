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
