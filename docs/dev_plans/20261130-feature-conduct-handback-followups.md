# Task: conduct hand-back follow-ups

**Status**: Not Started
**Component**: planning-skills
**Assigned to**: Claude (Codex half via codex:rescue)
**Priority**: Medium
**Branch**: feature/conduct-handback-followups
**Created**: 2026-11-30
**Completed**: —
**Review Gates**: none

## Objective

Close the five conduct hand-back items deferred from PR #68 so the "no test command" hand-back is truthful, observable and tested in isolation, and record the hard-hand-back decision.

## Context

PR #68 (`docs/dev_plans/20261127-feature-cadence-alignment.md`) made conduct resolve the test command once per phase and hand back before spawning when none resolves (`--no-tests` is the opt-in skip). The review gauntlet hit its round cap with these items open; they were judged narrow and deferred (plan "Issues & Solutions"). All five sit in `conduct` and its probes, so they ship as one plan. Fan-out hardening is a separate plan on its own branch, and the Codex `quick` Review Gates value is intentional (Codex-only, documented in both `dev-plan` SKILL.md files), so it is not an item here.

## Requirements

1. **Probe timeout is visible.** `justfile_has_recipe` and `makefile_has_target` (`repo_probes.py`, `timeout=5`) swallow `TimeoutExpired` into `return False`, so a slow `just`/`make` looks like "no recipe". The hand-back must say a probe timed out, separately from "absent".
2. **The no-command hand-back calls `opts.on_handback(state)`**, like the other hand-back paths (`_handback`, the ci-failed path, the absent-counter path).
3. **`_retry_after_hook_failure` respawn role.** After a commit-hook failure whose tests passed, the retry must respawn the `implementer`. Codex already resets to `implementer` on `_CommitHookFailure`; Claude flips `respawn_role` before the test run and carries the flipped value (possibly `test-writer`) into the hook-failure `continue`. Make Claude match Codex.
4. **Probe tests are env-isolated.** `test_ci_parity.py` runs real `just`/`make` and inherits `JUST_DRY_RUN`, `JUST_NO_DEPS`, `JUST_ALLOW_MISSING` from the developer's shell; only one harness test clears them. Isolate once, in a fixture.
5. **Decision record** `docs/decisions/<date>-hard-handback-when-no-tests-resolve.md` (format of `20261128-no-push-before-the-gate.md`; all header fields required) stating: no resolved command hands back before any worker spawns; `--no-tests` is the only skip; resolution happens once per phase.

Constraints:
- `repo_probes.py` stays byte-identical across the two mirrors (`tests/parity/test-conduct-repo-probes-parity.sh`); author the Codex copy first, copy to Claude.
- Codex-mirror edits go through `codex:rescue`, Codex half first, then Claude aligned in the same commit. Path anchors are never collapsed.
- Pi conduct is unchanged (cadence-alignment D4).
- Existing probe return type stays `bool` for callers in `ci_parity.py` (Claude L38/41, Codex L16/19) unless the phase proves otherwise.

## Review Focus

- Item 3 is inferred from the Claude/Codex divergence at `_retry_after_hook_failure` (Claude `respawn_role` flipped at L2179-2184 before tests; Codex `next_respawn_role`, reset at L2120). Phase 2 must first reproduce it with a failing test; if it does not reproduce, record that and drop the code change.
- Item 1: how a timeout note reaches the hand-back text without changing the probes' bool contract. Proposed: an optional `notes: list[str] | None` out-parameter on both probes, collected by `_resolve_test_cmd` and prefixed onto the hand-back summary the way `command_advisory` already is.
- A probe that times out must still resolve to "no command" (fail closed), never to a guessed command.
- Parity mutants for `repo_probes.py` may need re-anchoring when the signature changes.

## Implementation Checklist

Phase tasks are plain bullets; completion lives in `## Progress` below the marker.

### Phase 1: Probe timeout visibility and test isolation (items 1, 4)

**Impl files:** `plugins/skein-codex/skills/conduct/repo_probes.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/repo_probes.py, plugins/skein/skills/conduct/conductor.py`
**Test files:** `plugins/skein-codex/skills/conduct/tests/test_ci_parity.py, plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_ci_parity.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py, tests/parity/test-conduct-repo-probes-parity.sh`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/conduct plugins/skein/skills/conduct -q && bash tests/parity/test-conduct-repo-probes-parity.sh`
**Goal:** A timed-out probe fails closed to "no command" and says so; no test result depends on the developer's `JUST_*` environment.

- Codex half first: add the optional `notes` out-parameter to both probes, append a timeout note on `TimeoutExpired` only (other errors stay silent), keep the bool return.
- Collect notes in `_resolve_test_cmd` and prefix them onto the no-command hand-back summary.
- Add an autouse fixture (conftest or module) that `monkeypatch.delenv`s the three `JUST_*` names for probe tests; keep the explicit env-guard tests setting them deliberately.
- Tests: timeout produces the note and `False`; non-timeout errors add no note; hand-back text contains the note; an inherited `JUST_DRY_RUN=true` no longer changes any probe test.
- Copy `repo_probes.py` byte-identical to the Claude mirror; align Claude `conductor.py`; re-anchor parity mutants if needed.

### Phase 2: Hand-back hook and retry role (items 2, 3)

**Impl files:** `plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/conductor.py`
**Test files:** `plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/conduct plugins/skein/skills/conduct -q`
**Goal:** Every hand-back fires `on_handback` once; a hook-failure retry never respawns the test-writer.

- Failing tests first: no-command hand-back invokes `on_handback` once with the persisted state; a hook failure after a `test_contract_mismatch` implementer round respawns `implementer` (Claude), and Codex stays green.
- Codex half first, then align Claude. Keep the call shape of the existing `on_handback` sites (after `_persist_state`, before return).
- Sweep every `respawn_role` / `next_respawn_role` write in both mirrors and state the invariant in the commit message.

### Phase 3: Decision record and docs (item 5)

**Impl files:** `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md, CHANGELOG.md, docs/dev_plans/README.md`
**Test files:** `tests/parity/test-conduct-skip-prose.sh`
**Test command:** `bash tests/parity/test-conduct-skip-prose.sh && just check-decisions`
**Goal:** The decision is recorded in the repo's decision-record format and validates.

- Write the record (Status active, Date, Applies to the two conduct mirrors and their SKILL.md files, Supersedes/Superseded by none, Source plan this file).
- CHANGELOG `Fixed`/`Changed` entries for items 1-4; index row for this plan.

## Technical Specifications

### Files to Modify
- `plugins/skein-codex/skills/conduct/repo_probes.py`, `plugins/skein/skills/conduct/repo_probes.py` — `notes` out-parameter; byte-identical.
- `plugins/skein-codex/skills/conduct/conductor.py`, `plugins/skein/skills/conduct/conductor.py` — `_resolve_test_cmd` note collection, no-command `on_handback`, retry role (Claude).
- Both mirrors' `tests/test_ci_parity.py` and `tests/test_conductor_harness.py` — env fixture and new tests.
- `tests/parity/test-conduct-repo-probes-parity.sh` — mutant re-anchor if needed.
- `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (new), `CHANGELOG.md`, `docs/dev_plans/README.md`.

### Architecture Decisions
- Keep the probes' `bool` contract and add a side channel (`notes`) rather than a tri-state, so `ci_parity.py` callers and the parity guard are untouched.
- Only `TimeoutExpired` produces a note; other probe failures stay "absent" (unchanged behaviour).

### Dependencies
- No new dependencies. Tests run via `uv run --with pytest` (see `justfile` `pytest-tests`); no `pyproject.toml` at the repo root.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `repo_probes` ↔ conductor | Phase 1 probes | `_resolve_test_cmd`, `ci_parity.py` | bool result unchanged; `notes` optional and append-only |
| `on_handback` | Phase 2 | host harness callbacks | called once per hand-back, after the state is persisted |

## Testing Notes

### Test Approach
- [ ] Unit: probe timeout note, no note on other errors (both mirrors)
- [ ] Unit: no-command hand-back calls `on_handback`; hook-failure retry role
- [ ] Parity: `test-conduct-repo-probes-parity.sh`, `test-conduct-skip-prose.sh`
- [ ] `just ci` in the background, with a Monitor, before the push gate

### Edge Cases
- [ ] Both `just` and `make` probes time out in one resolution
- [ ] `--no-tests` with a timed-out probe still commits `Tests: skipped (no test command)`
- [ ] `JUST_DRY_RUN=true` exported in the shell does not change probe tests

## Acceptance Criteria

- A probe timeout produces a distinct hand-back message and still fails closed.
- The no-command hand-back calls `on_handback`.
- Claude's hook-failure retry matches Codex's `implementer` reset, proven by a test that fails before the fix (or the item is recorded as not reproducing).
- Probe tests pass with `JUST_*` exported in the shell.
- Decision record validates under `just check-decisions`.
- `repo_probes.py` is byte-identical across mirrors; full `just ci` green.

<!-- reviewed: pending /review-plan -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Probe timeout visibility and test isolation
- [ ] Phase 2: Hand-back hook and retry role
- [ ] Phase 3: Decision record and docs

## Findings

- (append findings here as work proceeds)

## Issues & Solutions

- Dropped from scope: the Codex `quick` Review Gates value is intentional (Codex-only, documented in both `dev-plan` SKILL.md files), so no change.
- Fan-out hardening (parity-guard entry for `fanout_plan_sha256`, slug bug, Git ≥2.36 floor for `worktree list -z`, 64-hex path length, `primary-root` subcommand) is a separate plan on its own branch.

## Final Results

(fill when complete)
