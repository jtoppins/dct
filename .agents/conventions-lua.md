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
- Treat `../lua-libs/src/dcsext/` as the source of truth for helper
  signatures.

## Tests

- busted; config in `tests/.busted`;
- `extern/Scripts/dcs-world-api.lua` (on the lua path) stubs the DCS
  environment;
- name test files `test_NNN_<topic>.lua`.
- Tests that load DCT must `require("dcsext")` before `require("dct")`;
  the dcsext logger expects the global.
- `dcsem` is a test-only global for log sinks; it is allowed in the
  `tests/*` luacheck overrides.
- `make tests` installs `tests/extern/Scripts/dcsext` from the pinned zip.
- dcsext v12 module paths are lowercase (`dcsext.containers.goap`, not
  `GOAP`).
