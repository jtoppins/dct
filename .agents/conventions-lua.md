# Lua conventions

Context for any session or subagent editing this repository's Lua sources.
Loaded via the pointers in AGENTS.md.

## Style and linting

- luacheck: Lua 5.1 std, 80-char lines, cyclomatic complexity max 10
  (relaxed for `api/*` and `json.lua`).
- Indentation is hard tabs throughout all Lua sources.
- Every file starts with `-- SPDX-License-Identifier: LGPL-3.0`.

## Naming

- lowercase module name = set of functions/classes;
- Uppercase filename = single class matching the classname;
- public methods camelCase, verbs-first (`readDocs()`);
- internal/local fields prefixed `_`;
- internal functions lower_snake_case.

## Library helpers

- Prefer `dcsext.check` for type and membership validation; use raw `assert`
  only where `check` has no equivalent (callable class tables, duplicate
  names).
- Prefer existing `dcsext.table` helpers (`foreachCall`, `shallowCopy`) over
  local reimplementations.
- For collections where membership is the point (group names, registries),
  store names as **keys**: uniqueness by construction, O(1) removal, and no
  scan guards. Traverse with `tableutil.iterators.sortedPairs` when order
  must be stable and name-sorted.
- Treat `../lua-libs/src/dcsext/` as the source of truth for helper
  signatures.

## Tests

- busted; config in `tests/.busted`;
- `extern/Scripts/dcs-world-api.lua` (on the lua path) stubs the DCS
  environment;
- name test files `test_NNN_<topic>.lua`.
- One home per fact: pin each derived value (cruise speed, reserve
  mass, route burn, ...) in exactly one unit test; relationship tests
  derive their expectations from the same sources the code reads
  (agent desc keys, `dct.ai.utils` helpers) instead of restating the
  formula, so a change to a formula breaks only its own pin. Fixtures
  seed the published desc keys directly rather than re-deriving them
  through the production seeding path.
- Tests that load DCT must `require("dcsext")` before `require("dct")`;
  the dcsext logger expects the global.
- `dcsem` is a test-only global for log sinks; it is allowed in the
  `tests/*` luacheck overrides.
- `make tests` installs `tests/extern/Scripts/dcsext` from the pinned zip.
- dcsext v12 module paths are lowercase (`dcsext.containers.goap`, not
  `GOAP`).
- busted has no `assert.has_no_errors`; call the code directly instead —
  an uncaught error fails the test anyway.
- Overriding a DCS global in tests (e.g. `Group.getByName`): save the
  original in `before_each` and restore it in `after_each` — never
  save/restore inside a single test, so a failure mid-test cannot leak
  the stub into later execution — and whitelist both the DCS global
  and `after_each` in `.luacheckrc` `files["tests/*"]` `globals` in
  the same change.
- The DCS stub's `world.addEventHandler` is a no-op: inject events by
  calling the handler's `onEvent(event)` directly, and assert bus
  notifications via `dcsem.setEventSinks` (the stub records world bus
  traffic).
- `dcsem.setTime` drives the `timer` cadence for sensor-expiry tests.
- `Unit:getPoint`/`Unit:inAir` are stub-absent: monkeypatch
  `Unit.getByName` to return fake units carrying them, following the
  same before_each/after_each and `.luacheckrc` pattern as
  `Group.getByName`.
