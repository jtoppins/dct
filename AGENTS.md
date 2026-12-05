# AGENTS.md

DCS Dynamic Campaign Tools (DDCT) for the DCS mission scripting environment.
Code targets Lua 5.1 and runs inside DCS's sandbox where `os`, `io`, `lfs`,
and `package`/`require` are removed after loading — don't rely on them at
runtime.

## Commands

- Setup deps: `./scripts/devel-setup` (lua5.1, luacheck, busted, ldoc, lua-zip)
- CI gate: `make check` (= lint + tests + doc lint); CI runs `make V=1 check`
- Before editing: run `make check` and record the baseline
- Lint only: `make syntax` (luacheck + `git diff --check` whitespace check)
- Tests: `make tests` (busted, config in `tests/.busted`)
- Single test: `(cd tests && busted test_007_vector.lua)`; filter by
  name with `--filter 'pattern'` — `-t` selects *tags*, not names,
  and filter patterns cannot contain literal spaces (use `%s*`, e.g.
  `category%s*bands`)
- Docs: `make docs` (LDoc + `scripts/gendocs` → `docs/_reference/`);
  `make check` already runs the LDoc step, so a following `make docs`
  is a no-op
- Install to DCS saved games: `make install PREFIX="<SAVED_GAMES>/DCS"`
- Release zip: `make dist`

## Generated code

- `src/dct.lua` is GENERATED from `src/dct.lua.in` (sed swaps
  `%VERSION%` for `git describe`). Edit the `.in` file, never the output.
  Both it and `docs/_reference/` are gitignored; run `make` once on a fresh
  clone before testing since tests do `require("dct")`.
- New submodule/class: add `src/dct/<Name>.lua`, then register it in its
  area's wrapper (`src/dct/<area>.lua`) AND in the require list of
  `src/dct.lua.in`.
- New DCS globals go in `.luacheckrc` `read_globals`.
- `.build/` is untracked local directory for scratch output; don't commit it.
- `tests/extern/Scripts/dcsext/` is the installed dependency copy created by
  `make tests`; use it as the source of truth for dcsext helper signatures.
  Verify a helper exists by reading its file directly - directory-level
  greps have produced false "missing helper" reports (`tasks.hold`).

## Agent context files

This file stays thin; load the context file matching your task before
starting work:

| Task | Read first |
|------|------------|
| Editing Lua sources or tests | `.agents/conventions-lua.md` |
| Writing or editing LDoc comments | `.agents/conventions-ldoc.md` |
| Designing sensors/actions/goals or porting from attic | `.agents/conventions-agent.md` |
| Coordinating parallel doc fan-outs | `.agents/docs-workflow.md` |

## Workflow

- Track multi-step work in the session task list and keep statuses
  truthful in real time: mark an item `in_progress` when starting it
  and `completed` only once its verification has actually run (gate
  green, diff reviewed, commit created); never carry planning-time
  statuses unrefreshed into later turns.
- Reconcile the list at every checkpoint - after drafting plans or
  prompts, after each launch-count confirmation, after each gate run,
  and after each commit - updating statuses before processing results
  or reporting progress.
- Before reporting a change as done, do a final tracker sync so every
  item matches verified reality.
- When resuming a session, first reconcile the list against repo state
  (`git log --oneline`, `git status`) and correct stale statuses before
  starting new work.
- After a rebase or commit reorganization: re-sync commit-hash citations
  in plan and ledger files (hashes die on every rebase), reconcile doc
  claims spanning the new commit boundaries, and verify each commit
  gates independently (`git rebase -x 'make check'`) before merging.
- After editing source files run `make check`, then review `git diff`
  before reporting the change as done.
- Commit at each checkpoint: once a wave's gate is green, commit that
  wave's files and tests. The `/git-commit` command is the message
  format reference: subject `scope: <Imperative phrase>` - scope from
  the first path segment or log precedent (`ai:`, `agents:`, `docs:`,
  `systems:`, `tests:`, `dct:`, `build:`), imperative, capitalized,
  no trailing period, <= 50 chars total; body wrapped at 72 explaining
  what and why of the logical change, never the working process (no
  wave/plan narration), with an `Added test in <path> ("<name>")
  verifying:` section when tests were added; record that wave's
  deviations in its own commit. No end-of-feature mega-commits.
- Before closing a multi-wave feature, run a read-only code-review
  pass over the consolidated diff with the approved plan as ground
  truth; fix BLOCKERS/CONCERNS parent-owned before the final commit.
- Treat pre-existing gate failures as out of scope unless explicitly
  approved; report them before broadening the diff.
- When porting from the attic branch, treat attic code as scaffolding,
  not design intent: port its structure, APIs, and patterns, verify its
  logic independently, and fix bugs found, recording the fixes; do not
  preserve attic behavior as design intent.
- If no session task-list tool is available, state a brief written plan
  with verifiable checks instead of implying tracker updates.
- On multi-session feature work, write the approved plan and its
  deviation ledger to a durable handoff file before implementation
  begins, so a session restart can resume the work. Write it out as
  soon as the design freezes - not only when asked; a plan that exists
  only in conversation is not a handoff.
- State the execution model (single-session sequential vs. delegated
  waves) in the first plan draft as a decision to surface, not a
  default; derive the wave structure from the dependency graph once the
  design settles.
- In delegation waves, files more than one coder would need (shared
  test files, registry wrappers) are parent-owned and written
  tests-first one wave at a time; coders get strictly disjoint file
  sets within a wave.
- Treat untracked files and staged WIP as user work: leave them untouched
  and call them out.
- Feature branches off the current working branch; merge back with
  `--no-ff` and a merge commit documenting the feature as a single unit
  (the consolidated deviation ledger belongs in that merge message).
- Tagging `v*` triggers a release build (`make dist` zip attached to the
  GitHub release).
- `todos.md` holds coding standards and planned modules.
