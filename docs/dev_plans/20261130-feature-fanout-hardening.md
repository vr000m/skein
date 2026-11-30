# Task: fan-out hardening

**Status**: Not Started
**Component**: planning-skills
**Assigned to**: Claude (Codex half via codex:rescue)
**Priority**: Medium
**Branch**: feature/fanout-hardening
**Created**: 2026-11-30
**Completed**: —
**Review Gates**: none

## Objective

Close the fan-out items deferred from PR #68: unguarded record code, a slug truncation bug, an undocumented Git floor, possibly over-long paths, and duplicated `repo_root` derivation.

## Context

PR #68 (`docs/dev_plans/20261127-feature-cadence-alignment.md`) moved fan-out publication and run records into `fan-out.sh`. The review gauntlet hit its round cap with these items open. The run-record format (`v=1`) was introduced by that PR and is **not in the released tag v0.13.0** (verified: the tagged `fan-out.sh` has no `fanout_write_record`), so changes to `slugify`, the digest or the branch/path functions can land before the next release without a `v=` bump or any migration. That window closes at the next release; this work should merge first.

## Requirements

1. **Parity guard covers `fanout_plan_sha256`.** Add it to `RECORD_FUNCTIONS` in `tests/parity/test-fanout-record-parity.sh` (30 names today; it is defined at `fan-out.sh:131` Claude / `:145` Codex and called by `fanout_snapshot_plan`). The existing mutant loop then covers it automatically; add an explicit named mutant.
2. **Slug truncation.** `slugify` ends with `cut -c1-50` and does not re-strip a trailing hyphen (reproduced: a long title yields `implement-the-very-long-task-title-that-goes-past-`). Re-strip after the cut. Separately, define and test how a checkbox line with an empty or punctuation-only title (`- [ ]`, `- [ ] ???`) is handled: refused with the existing slug error, never a branch like `7-`.
3. **Git floor is stated and enforced.** `git worktree list -z` (`fanout_primary_root`, Claude `:431`, Codex `:445`) needs Git ≥ 2.36 per the request; the repo states no floor anywhere (README, AGENTS.md, SKILL.md, scripts). Verify the floor against Git's release notes, document it, and make `fan-out.sh` fail early with a clear message below it. The non-`-z` call in `cmd_cleanup` (`:1220` / `:1247`) is reviewed in the same pass.
4. **Digest/path length.** Measure before changing: the longest derived branch is 188 characters (`fanout/<50>-<n>-<50>--<64 hex>`), well under ref limits; the worktree directory name is `<repo basename>-fanout-<slug>--<64 hex>` and could pass NAME_MAX 255 only for very long repo names. If the measurement shows a real overflow, shorten the digest (for example 16 hex) in `fanout_branch_for` and `fanout_path_for`; if not, record "measured, no change" and close the item.
5. **`fan-out.sh primary-root` subcommand.** Print `fanout_primary_root` so SKILL.md stops describing a manual derivation of `repo_root` (Claude SKILL.md `:204`, `:220-226`; Codex `:212`, `:228-234`). The state file's `repo_root` is then copied from the script, and `cmd_cleanup`'s `-ef` check (`:1198`) stays as the backstop.

Constraints:
- Run-record code stays byte-identical across the Claude and Codex `fan-out.sh` (`tests/parity/test-fanout-record-parity.sh`). Author the Codex half first via `codex:rescue`, then align Claude in the same commit. Path anchors (`${CLAUDE_PLUGIN_ROOT}` vs `"$SKILL_DIR"`) are never collapsed.
- No `v=` bump while `v=1` is unreleased (see Context). If this plan slips past a release containing `v=1`, revisit: any change to `slugify`, `fanout_base_digest`, `fanout_branch_for`, `fanout_path_for` or the record key set must bump `v=` (decision record, "Record upgrades").
- `tests/parity/test-no-ungated-push.sh` pins `git push` counts; this plan adds no push.
- Pi has no fan-out; nothing to change there.

## Review Focus

- Re-stripping after `cut` changes slugs that previously ended in a hyphen; check every consumer (Claude `:123`, `:378`, `:397`, `:472`, `:517`, `:771`, `:786`, `fanout_worktree_is_ours` `~:241`) for a stored-vs-derived mismatch, especially the setup fixed-point check at `:786`.
- Item 3 interacts with `fanout_primary_root` failing closed: a Git below the floor must give the version message, not the generic "layout Git cannot resolve" refusal.
- Item 5 adds a subcommand to the `case "$cmd"` dispatch and the `usage()` text; both mirrors' usage text differs in the header, so edit each in place.
- `fanout_plan_sha256` uses `shasum -a 256`; confirm it is available wherever the other record functions already assume `shasum`.

## Implementation Checklist

Phase tasks are plain bullets; completion lives in `## Progress` below the marker.

### Phase 1: Parity guard and slug fix (items 1, 2)

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, tests/parity/test-fanout-record-parity.sh`
**Test files:** `tests/plugin/test-fanout-slug-guard.sh, tests/plugin/test-fanout-slug-guard-codex.sh, tests/parity/test-fanout-record-parity.sh, plugins/skein-codex/skills/fan-out/tests/test_cadence.py, plugins/skein/skills/fan-out/tests/test_cadence.py`
**Test command:** `bash tests/parity/test-fanout-record-parity.sh && bash tests/plugin/test-fanout-slug-guard.sh && bash tests/plugin/test-fanout-slug-guard-codex.sh`
**Goal:** Every record function, `fanout_plan_sha256` included, is drift-guarded, and no slug ever ends in a hyphen or is empty-suffixed.

- Failing tests first: a long title slugifies without a trailing hyphen; `- [ ]` and `- [ ] ???` are refused; a named mutant on `fanout_plan_sha256` is caught by the guard.
- Codex half first: add the re-strip after `cut`, add the name to `RECORD_FUNCTIONS`, then copy the bodies to Claude and re-run the byte-identity guard.
- Sweep the slug consumers listed in Review Focus.

### Phase 2: Git floor and primary-root subcommand (items 3, 5)

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, plugins/skein-codex/skills/fan-out/SKILL.md, plugins/skein/skills/fan-out/SKILL.md`
**Test files:** `plugins/skein-codex/skills/fan-out/tests/test_cadence.py, plugins/skein/skills/fan-out/tests/test_cadence.py, tests/parity/test-fanout-record-parity.sh, tests/parity/test-fanout-no-push.sh`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/fan-out plugins/skein/skills/fan-out -q && bash tests/parity/test-fanout-record-parity.sh`
**Goal:** A Git below the floor fails early with a named version message; `repo_root` has one source of truth, the script.

- Verify the 2.36 floor from Git's release notes; record the source in Findings.
- Add a version check used by the record commands (not by `--help`); test it with a stubbed `git` on `PATH` reporting an older version.
- Add `primary-root` to the dispatch and `usage()` in both mirrors; replace the manual derivation prose in both SKILL.md files with a call to it; keep the cleanup `-ef` backstop.
- Document the floor in `README.md` and the decision record's Consequences.

### Phase 3: Path length measurement (item 4) and docs

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, docs/decisions/20261128-no-push-before-the-gate.md, CHANGELOG.md, docs/dev_plans/README.md`
**Test files:** `tests/plugin/test-fanout-slug-guard.sh, tests/plugin/test-fanout-slug-guard-codex.sh, tests/parity/test-fanout-record-parity.sh`
**Test command:** `bash tests/parity/test-fanout-record-parity.sh && bash tests/plugin/test-fanout-slug-guard.sh && bash tests/plugin/test-fanout-slug-guard-codex.sh && just check-decisions`
**Goal:** The path-length decision is measured and recorded; docs match the final behaviour.

- Measure worst-case branch, worktree directory and record file name lengths against NAME_MAX 255 for realistic repo basenames; write the numbers into Findings.
- If a real overflow exists: shorten the digest in `fanout_branch_for` / `fanout_path_for` (Codex first), update the parity mutants and slug-guard tests. Otherwise record "measured, no change".
- CHANGELOG entries; decision record `Revised` line; index row.

## Technical Specifications

### Files to Modify
- `plugins/skein-codex/skills/fan-out/fan-out.sh`, `plugins/skein/skills/fan-out/fan-out.sh` — `slugify`, version check, `primary-root` subcommand and usage; digest only if Phase 3 finds an overflow.
- `plugins/skein-codex/skills/fan-out/SKILL.md`, `plugins/skein/skills/fan-out/SKILL.md` — `repo_root` prose replaced by `primary-root`.
- `tests/parity/test-fanout-record-parity.sh` — `RECORD_FUNCTIONS` plus named mutants.
- `tests/plugin/test-fanout-slug-guard.sh`, `tests/plugin/test-fanout-slug-guard-codex.sh`, both mirrors' `tests/test_cadence.py` — new cases.
- `docs/decisions/20261128-no-push-before-the-gate.md`, `AGENTS.md` (record contract line), `README.md`, `CHANGELOG.md`, `docs/dev_plans/README.md`.

### Architecture Decisions
- Fix `slugify` and the digest now, inside the unreleased `v=1` window, rather than bumping to `v=2`.
- `primary-root` prints the path only and writes nothing; it reuses `fanout_primary_root` so there is one derivation.
- Item 4 is measure-first; closing it as "no change" is an acceptable outcome.

### Dependencies
- Git ≥ 2.36 (to verify, Phase 2); local Git is 2.56.1. `shasum`, `awk`, `sed`, `tr`, `cut` already assumed. No `pyproject.toml` at the repo root; Python tests run through `uv run --with pytest` (`justfile` `pytest-tests`).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fanout_primary_root` ↔ SKILL.md state file | Phase 2 `primary-root` | conductor prose writing `repo_root` | value copied from the script; `cleanup` still refuses a mismatch |
| `slugify` ↔ record/branch/path functions | Phase 1 | `fanout_branch_for`, `fanout_path_for`, `cmd_setup`, `cmd_tasks` | slug alphabet `[a-z0-9-]`, no trailing hyphen, setup fixed-point holds |
| Claude ↔ Codex record code | Phase 1-3 | `test-fanout-record-parity.sh` | bodies byte-identical for every name in `RECORD_FUNCTIONS` |

## Testing Notes

### Test Approach
- [ ] Parity: new named mutant on `fanout_plan_sha256`; guard stays green after Codex→Claude copy
- [ ] Slug guard: long title, `- [ ]`, `- [ ] ???`, both mirrors
- [ ] Version check with a stubbed older `git`; `--help` unaffected
- [ ] `primary-root` output equals `fanout_primary_root` in a main checkout, a linked worktree and a submodule
- [ ] `just ci` in the background with a Monitor before the push gate

### Edge Cases
- [ ] Title of exactly 50 and 51 characters; hyphen falls on the cut boundary
- [ ] Non-ASCII title slugifying to empty
- [ ] Repo with a very long basename (Phase 3 measurement)

## Acceptance Criteria

- `fanout_plan_sha256` is in `RECORD_FUNCTIONS` and a mutant on it is caught.
- No derived slug ends in a hyphen or has an empty suffix; the setup fixed-point check passes for long titles.
- A Git below the documented floor fails early with a message naming the floor; the floor is documented in README and the decision record.
- `fan-out.sh primary-root` exists in both mirrors and SKILL.md no longer describes a manual derivation.
- Path-length item is either fixed with tests or closed with recorded measurements.
- Full `just ci` green; both mirrors' record code byte-identical.

<!-- reviewed: pending /review-plan -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Parity guard and slug fix
- [ ] Phase 2: Git floor and primary-root subcommand
- [ ] Phase 3: Path length measurement and docs

## Findings

- (append findings here as work proceeds)

## Issues & Solutions

- Unverified at planning time: the 2.36 floor (user's claim), the empty-title behaviour of `- [ ]` in practice, concrete path lengths, and byte-identity of the two `fan-out.sh` files outside the header and spawn region. Each is checked in the phase that depends on it.

## Final Results

(fill when complete)
