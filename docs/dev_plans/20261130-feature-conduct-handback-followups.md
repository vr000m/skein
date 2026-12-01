# Task: conduct hand-back follow-ups

**Status**: Shipped (PR #69)
**Component**: planning-skills
**Assigned to**: Claude (Codex half via codex:rescue)
**Priority**: Medium
**Branch**: feature/conduct-handback-followups
**Created**: 2026-11-30
**Completed**: 2026-12-01
**Review Gates**: none

## Objective

Close the five conduct hand-back items deferred from PR #68 so the "no test command" hand-back is truthful, observable and tested in isolation, and record the hard-hand-back decision.

## Context

PR #68 (`docs/dev_plans/20261127-feature-cadence-alignment.md`) made conduct resolve the test command once per phase and hand back before spawning when none resolves (`--no-tests` is the opt-in skip). The review gauntlet hit its round cap with these items open; they were judged narrow and deferred (plan "Issues & Solutions"). All five sit in `conduct` and its probes, so they ship as one plan. Fan-out hardening is a separate plan on its own branch, and the Codex `quick` Review Gates value is intentional (Codex-only, documented in both `dev-plan` SKILL.md files), so it is not an item here.

## Requirements

1. **Probe timeout is visible and fails closed.** `justfile_has_recipe` and `makefile_has_target` (`repo_probes.py`, `timeout=5`) swallow `TimeoutExpired` into `return False`, so a slow `just`/`make` looks like "no recipe". A probe timeout must (a) stop resolution at once, so `_repo_default_test_cmd` returns `None` and never falls through to a later probe's command, and (b) leave a note naming the tool (for example `make probe timed out after 5s`). The `JUST_DRY_RUN`/`JUST_NO_DEPS`/`JUST_ALLOW_MISSING` guard in `justfile_has_recipe` also leaves a note, since it is a second silent "absent" path. Notes reach the user on every path: the no-command hand-back summary, the entry advisory, and, when `--no-tests` is set, the phase warnings and stderr (`--no-tests` still commits `Tests: skipped (no test command)`).
2. **The no-command hand-back calls `opts.on_handback(state)`**, like the other hand-back paths (`_handback`, the ci-failed path, the absent-counter path). Scope is this one site. The other `awaiting_user`/`blocked`/`schema_error` returns that skip the hook today (validation failure, rogue commit, `max_phases` cap, schema errors) stay as they are, and no production code in `plugins/` sets `on_handback`; both facts are recorded in Issues & Solutions.
3. **`_retry_after_hook_failure` respawn role.** After a commit-hook failure whose tests passed, the retry must respawn the `implementer`. Codex already sets `respawn_role = "implementer"` in the `_CommitHookFailure` branch (L2120); Claude flips `respawn_role` before the test run (L2179-2184) and the hook-failure `continue` (L2212-2217) carries the flipped value, possibly `test-writer`. The one change: Claude sets `respawn_role = "implementer"` in its `_CommitHookFailure` branch. Out of scope, noted for later: Codex skips `_reset_index` when the next role is test-writer, and calls `_worker_blocker_result` and `_summarize_failure_output`, which Claude does not.
4. **Probe tests are env-isolated.** Both mirrors' `test_ci_parity.py` and `test_conductor_harness.py` run real `just`/`make` and inherit the developer's environment (baseline: the Claude conduct suite fails 42 tests, 20 in `test_ci_parity.py` and 22 in `test_conductor_harness.py`, with `JUST_DRY_RUN`, `JUST_NO_DEPS`, `JUST_ALLOW_MISSING` exported). An autouse fixture in each mirror's `conftest.py` clears those three names plus `JUST_JUSTFILE`, `JUST_JUSTFILE_NAME` and `JUST_WORKING_DIRECTORY`; tests that exercise the guard set them deliberately.
5. **Decision record** `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (format of `20261128-no-push-before-the-gate.md`; all header fields required) stating: no resolved command hands back before any worker spawns; `--no-tests` is the only skip; resolution happens once per phase per call site. `Applies to` names the two conduct mirrors and not Pi (cadence-alignment D4).

Constraints:
- `repo_probes.py` stays byte-identical across the two mirrors (`tests/parity/test-conduct-repo-probes-parity.sh`); author the Codex copy first, copy to Claude.
- Codex-mirror edits go through `codex:rescue`, Codex half first, then Claude aligned in the same commit. Path anchors are never collapsed.
- Pi conduct is unchanged (cadence-alignment D4).
- The probes keep a `bool` return; `ci_parity.py` callers (Claude L38/41, Codex L16/19) and the lint probe call them positionally with two arguments and stay untouched.

## Review Focus

- Item 3 is inferred from the Claude/Codex divergence at `_retry_after_hook_failure`. Phase 2 reproduces it first with this exact sequence: the commit hook fails twice, tests pass, and the implementer round inside the retry returns `test_contract_mismatch=True`; assert the next spawn is `implementer` and no `test-writer` spawn follows. A mismatch in the `_run_phase` round does not reproduce it, because the retry starts at `implementer`. If the exact sequence does not fail before the fix, record that and drop the code change.
- Item 1: the notes plumbing. `_repo_default_test_cmd` (not `_resolve_test_cmd`) runs the probes. Signatures: `_repo_default_test_cmd(repo_root, notes=None)` and `_resolve_test_cmd(opts, phase=None, notes=None)`, both still returning `str | None`. `_resolve_test_cmd` has two callers (entry advisory, `_run_phase`), so a note could print twice; each hand-back summary must carry each note once. The harness test `test_advisory_and_phase_share_test_command_resolution` replaces the resolver with a `(options, phase=None)` wrapper and must be updated in both mirrors.
- A probe that times out must resolve to "no command" (fail closed), never to a guessed command, including when a later probe (`just test`) would have matched.
- Parity mutants for `repo_probes.py` anchor on the `"JUST_ALLOW_MISSING")` tuple and the module docstring, not on a signature, so an optional parameter needs no re-anchor (verify by running the parity script).

## Implementation Checklist

Phase tasks are plain bullets; completion lives in `## Progress` below the marker.

### Phase 1: Probe timeout visibility and test isolation (items 1, 4)

**Impl files:** `plugins/skein-codex/skills/conduct/repo_probes.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/repo_probes.py, plugins/skein/skills/conduct/conductor.py`
**Test files:** `plugins/skein-codex/skills/conduct/tests/conftest.py, plugins/skein/skills/conduct/tests/conftest.py, plugins/skein-codex/skills/conduct/tests/test_ci_parity.py, plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_ci_parity.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py, tests/parity/test-conduct-repo-probes-parity.sh`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/conduct plugins/skein/skills/conduct -q && JUST_DRY_RUN=true JUST_NO_DEPS=true JUST_ALLOW_MISSING=true JUST_JUSTFILE=/nonexistent uv run --with pytest pytest plugins/skein-codex/skills/conduct plugins/skein/skills/conduct -q && bash tests/parity/test-conduct-repo-probes-parity.sh`
**Goal:** A timed-out probe fails closed to "no command" and says so; no conduct test result depends on the developer's `JUST_*` environment.

- Codex half first: add the optional `notes` out-parameter to both probes, append a note on `TimeoutExpired` (naming the tool) and on the `JUST_*` env guard; other errors stay silent. Keep the `bool` return.
- `_repo_default_test_cmd(repo_root, notes=None)` returns `None` as soon as a probe appends a timeout note; `_resolve_test_cmd(opts, phase=None, notes=None)` passes the list through.
- The no-command hand-back summary and the entry advisory carry the notes (each once); under `--no-tests` the notes go to the phase warnings and stderr, and the trailer is still committed.
- Add an autouse fixture to each mirror's `conftest.py` that `monkeypatch.delenv`s the five `JUST_*` names; keep the explicit env-guard tests setting them deliberately. Update `test_advisory_and_phase_share_test_command_resolution` for the new keyword.
- Tests: one timeout test per probe (just and make) asserting the note names the tool and the result is `False`; make times out while a valid justfile `test` recipe exists, so conduct hands back and does not run `just test`; the hand-back summary carries each note once; `--no-tests` with a timeout notes it and still commits `Tests: skipped (no test command)`; non-timeout errors add no note. Patch `subprocess.run` selectively, because the `repo` fixture runs git through it.
- Copy `repo_probes.py` byte-identical to the Claude mirror; align Claude `conductor.py`.

### Phase 2: Hand-back hook and retry role (items 2, 3)

**Impl files:** `plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/conductor.py`
**Test files:** `plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/conduct plugins/skein/skills/conduct -q`
**Goal:** The no-command hand-back fires `on_handback` once, and a hook-failure retry never respawns the test-writer.

- Failing tests first. `on_handback`: fires exactly once on the no-command hand-back, in legacy and autonomous mode, with state equal to the persisted file; plus one regression pin on the plain `_handback` path. Retry role: the exact sequence in Review Focus (build on `test_nested_precommit_hook_failure_inside_retry_loop_recovers`), with a `--no-tests` variant because the flip also runs when `test_cmd is None`.
- Codex half first, then align Claude. `on_handback` call shape matches the existing sites (after `_persist_state`, before return). Claude's change is limited to the `_CommitHookFailure` branch of `_retry_after_hook_failure`.
- Sweep every `respawn_role` / `next_respawn_role` write in both mirrors and state the invariant in the commit message.

### Phase 3: Decision record and docs (item 5)

**Impl files:** `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md, CHANGELOG.md, docs/dev_plans/README.md`
**Test files:** `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md`
**Test command:** `just check-decisions && grep -q "before any worker spawns" docs/decisions/20261130-hard-handback-when-no-tests-resolve.md && grep -q -- "--no-tests" docs/decisions/20261130-hard-handback-when-no-tests-resolve.md && grep -q "once per phase" docs/decisions/20261130-hard-handback-when-no-tests-resolve.md`
**Goal:** The decision is recorded in the repo's decision-record format and validates.

- Write the record (Status active, Date, Applies to the two conduct mirrors and their SKILL.md files, Supersedes/Superseded by none, Source plan this file).
- Add `## Promoted Decisions` below the marker with a link to the record.
- CHANGELOG `Fixed`/`Changed` entries for items 1-4; update the existing index row's status (the row was added with the plan).

## Technical Specifications

### Files to Modify
- `plugins/skein-codex/skills/conduct/repo_probes.py`, `plugins/skein/skills/conduct/repo_probes.py` — `notes` out-parameter; byte-identical.
- `plugins/skein-codex/skills/conduct/conductor.py`, `plugins/skein/skills/conduct/conductor.py` — `_repo_default_test_cmd` and `_resolve_test_cmd` note plumbing, no-command `on_handback`, retry role (Claude).
- `plugins/skein-codex/skills/conduct/tests/` and `plugins/skein/skills/conduct/tests/`: `conftest.py` (env fixture), `test_ci_parity.py`, `test_conductor_harness.py` (new cases and the updated resolver wrapper).
- `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (new), `CHANGELOG.md`, `docs/dev_plans/README.md`.

### Architecture Decisions
- Keep the probes' `bool` contract and add a side channel (`notes`) rather than a tri-state, so `ci_parity.py` callers and the parity guard are untouched.
- A probe timeout aborts test-command resolution (fail closed) instead of falling through to the next probe, so a slow tool can never silently select a different command than the one the repo's priority order picks.
- Notes are produced for `TimeoutExpired` and for the `JUST_*` env guard; other probe failures stay "absent".
- Decision (hard hand-back when no tests resolve): conduct resolves the test command once per phase per call site and hands back before any worker spawns when none resolves; `--no-tests` is the only way to skip, and it commits the `Tests: skipped (no test command)` trailer. This is the text promoted to the decision record in Phase 3.
- `on_handback` scope: only the no-command hand-back is added; other non-`running` returns are unchanged (no production consumer exists in `plugins/`).

### Dependencies
- No new dependencies. Tests run via `uv run --with pytest` (see `justfile` `pytest-tests`); no `pyproject.toml` at the repo root. The combined two-mirror pytest invocation was checked: each mirror binds its own modules and the run passes (1229 tests).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `repo_probes` ↔ `_repo_default_test_cmd` | Phase 1 probes | `_repo_default_test_cmd`, `ci_parity.py` | bool result unchanged; `notes` optional and append-only; timeout note aborts resolution |
| `_repo_default_test_cmd` ↔ `_resolve_test_cmd` | Phase 1 | `_run_phase`, entry advisory, `test_advisory_and_phase_share_test_command_resolution` | `notes` keyword optional; both return `str \| None` |
| `on_handback` (no-command path only) | Phase 2 | host harness callbacks (none in-repo) | called once, after the state is persisted, before the return |

## Testing Notes

### Test Approach
- [ ] Unit: probe timeout note per probe; no note on other errors (both mirrors)
- [ ] Unit: make timeout with a valid justfile hands back; `--no-tests` timeout commits the skip trailer
- [ ] Unit: no-command hand-back calls `on_handback` once; hook-failure retry role (exact sequence)
- [ ] Parity: `test-conduct-repo-probes-parity.sh`
- [ ] Full conduct suite with the five `JUST_*` names exported
- [ ] `just ci` in the background with a Monitor before the push gate

### Edge Cases
- [ ] A note produced by the entry advisory and again by the phase resolve appears once in the summary
- [ ] `JUST_DRY_RUN=true` exported in the shell does not change probe tests
- [ ] The `--no-tests` variant of the retry-role sequence

## Acceptance Criteria

- A probe timeout produces a distinct hand-back message, resolution never falls through to a later probe, and it still fails closed.
- Under `--no-tests`, a probe timeout is surfaced in the warnings and stderr and the skip trailer is still committed.
- The no-command hand-back calls `on_handback` once (legacy and autonomous mode).
- Claude's hook-failure retry respawns the `implementer`, proven by the exact-sequence test that fails before the fix (or the item is recorded as not reproducing).
- The conduct suite passes in both mirrors with `JUST_*` exported, and the baseline of 42 failures is recorded in Findings.
- Decision record validates under `just check-decisions` and contains the three stated rules.
- `repo_probes.py` is byte-identical across mirrors; full `just ci` green.

<!-- reviewed: 2026-12-01 @ 05c0480b794be517fecc4898c2895ddbdcaa30e9 -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [x] Phase 1: Probe timeout visibility and test isolation
- [x] Phase 2: Hand-back hook and retry role
- [x] Phase 3: Decision record and docs

## Findings

- Phase 1: Baseline recorded earlier by the spec-and-testing lens: with `JUST_DRY_RUN`, `JUST_NO_DEPS`, `JUST_ALLOW_MISSING` exported the Claude conduct suite failed 42 tests (20 in `test_ci_parity.py`, 22 in `test_conductor_harness.py`). After the fix both mirrors pass 1239 tests with the names exported (plus `JUST_JUSTFILE=/nonexistent`); parity guard 5/5.
- Phase 1 advisory review (opus): no Critical or Important. Deferred Minor: `justfile_has_recipe` adds the `JUST_*` guard note before checking that a justfile exists, so a repo with no justfile and an inherited `JUST_DRY_RUN` gets a misleading "just probe skipped" warning. Fix is to move the guard after the existence check in `repo_probes.py` (Codex first, then copy); not done in Phase 1.
- Phase 2: reproduction-first confirmed on Claude: before the fix both retry-role tests failed (third retry spawn was `test-writer`, stub had no scripted reply for `('test-writer', 2)`) and both no-command `on_handback` tests failed (hook never called); the plain `_handback` pin passed before and after. Codex already respawned the implementer, so only its `on_handback` call changed. After: 1249 tests pass across both mirrors.

### Review Waivers

- Waived: "The combined pytest command assumes each mirror's tests import that mirror's modules; they do not" (assumptions lens). The contradiction pass checked `conftest.py` in both mirrors and a combined run: Codex tests import `conduct.repo_probes`, Claude tests import top-level `repo_probes`, each binds its own file, and the combined run passes (1229 tests). Splitting the command is optional.
- Out of scope, noted for later: the Codex/Claude `_retry_after_hook_failure` differences beyond the role reset (`_reset_index` conditional, `_worker_blocker_result`, `_summarize_failure_output`), and the other non-`running` returns that skip `on_handback`.

## Issues & Solutions

- Superseded by the code-review follow-ups (see Final Results): Requirement 1's skip trailer reads `Tests: skipped (test-command probe timed out)` when a probe timeout caused the skip, and the Constraints' "`ci_parity.py` callers and lint probe stay untouched" no longer holds: both now stop on a `just`/`make` timeout (ci-parity blocks with the note; preflight lint is skipped with a stderr warning).
- Dropped from scope: the Codex `quick` Review Gates value is intentional (Codex-only, documented in both `dev-plan` SKILL.md files), so no change.
- Fan-out hardening (parity-guard entry for `fanout_plan_sha256`, slug bug, Git ≥2.36 floor for `worktree list -z`, 64-hex path length, `primary-root` subcommand) is a separate plan on its own branch.
- `on_handback` has no production setter in `plugins/` and three call sites before Phase 2 (Claude L979, L1386, L1949) and four after it added the no-command hand-back (Claude L1645); only field-name lists in the harness tests reference it.

## Promoted Decisions

- `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md`: conduct hands back when no test command resolves

## Final Results

All three phases are committed (`1227da80`, `d88aefbf`, `52e2d768`) and the full `just ci` passed.

- Probe timeouts fail closed and leave a note naming the tool (`just` or `make`). The note reaches the no-command hand-back, the entry advisory and, under `--no-tests`, the phase warnings and stderr. The `JUST_*` guard leaves a note too, and both mirrors' conduct tests clear the `JUST_*` environment.
- The no-command hand-back calls `on_handback` once in both mirrors. Claude's hook-failure retry respawns the implementer after a `test_contract_mismatch` round, as Codex already did.
- The decision is recorded in `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md`.
- Code-review follow-ups (commit `43e87aa5`): the `JUST_*` guard note moved after the justfile-existence check; a `PROBE_TIMEOUT_MARKER`/`probe_timed_out` helper replaced string-prefix matching; the CI-parity and lint probes now stop on a timeout; the no-command blocker carries the probe note; `--no-tests` after a timeout commits `Tests: skipped (test-command probe timed out)`; both SKILL.md files describe the timeout stop. The review-gate marker was re-signed after moving the Status header to In Review.
