# Task: Per-finding ledger and a versioned state schema for review-gauntlet and conduct

**Status**: Not Started
**Component**: review-skills
**Plan format**: 2
<!-- Informational header field. It sits above the review marker and is signed. Absence means format 1. -->
**Assigned to**: Claude
**Priority**: Medium
**Branch**: feature/ledger-state-schema
**Created**: 2026-12-12
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: full

## Objective

Make a finished review-gauntlet or conduct run say, per finding, what happened to it (id, status, round or commit), and give both skills' state files a documented, versioned schema that outside tools can read without guessing.

## Context

The 2026-12-04 `/insights` report listed "summary implied all review fixes were done while one finding was still open" as friction, and the gauntlet's own final report is prose only (`review-gauntlet/SKILL.md:659`: "the findings fixed per round"), with nothing persisted behind it. A worktree orchestrator or HTML viewer is explicitly out of scope for skein; the one thing it needs from skein is a stable, documented state contract.

Verified starting facts (Explore, 2026-12-12, tag `v0.16.1`):

- The Claude and Codex gauntlet ledger (`lib/convergence-ledger.sh:888-902`) holds `{target, run_id, [review_scope], cap, k, loop_counter, rounds[]}` with **no `schema_version`**. A round stores counts and tallies only; once key-tracking activates it also stores `present_keys`, `claimed_keys`, and root-level `fixed_keys` / `pending_claims` (`ledger-promote.jq:76-98`). These are finding-key hashes, not ids, statuses or commit shas.
- Per-round files already exist beside the ledger: `<run_dir>/round-N/reconciled.json` (findings `{file, line, category, summary}`) and `round-N/fixer-report.json` (`claimed: [finding objects]`, `design_deltas`), written verbatim by the conductor (`SKILL.md:815`). Key derivation is one place: `scripts/finding-key.sh` (`SKILL.md:813`).
- The gauntlet records **no commit shas** for fixes; only the immutable review scope OIDs.
- Pi already has its own ledger with `schema_version: 1` (`plugins/skein-pi/lib/pi_ledger.py:55-70`; `read()` rejects any other value) in a different shape. Pi conduct has no state code, only prose (`plugins/skein-pi/skills/conduct/SKILL.md:29,78`).
- Claude conduct state: `schema_version` 1 by default, stamped 2 only when a `ci_parity_*` field is set (`conductor.py:132, 859-868`); loader warns for versions outside `{absent,1,2}` and reads known fields (`conductor.py:741-830`; `SKILL.md:490-494`). Codex conduct always stamps `STATE_SCHEMA_VERSION = 2` and migrates v1 to v2 (`plugins/skein-codex/skills/conduct/conductor.py:181, 520-600`). The two `conductor.py` files differ.
- Documented status union (`conduct/SKILL.md:457`) omits statuses the code emits (`awaiting_ci_parity`, `ci_failed`, `preflight_fail`). No `awaiting_code_review`, `last_updated` or `session_id` exists. `completed_phases[]` already carries a per-phase `commit_sha`.
- No schema page exists for either state file. `docs/contributor-reference.md` documents the gauntlet `lib/` (lines 67-76) but not a ledger version, and not conduct state.
- Parity: `convergence-ledger.sh`, `ledger-promote.jq` and five other `lib/` files are byte-compared across the Claude and Codex gauntlet (`tests/parity/test-applier-bundle-parity.sh:226`); a new `lib/` file must be registered there. A ledger test pins that `--init` does not write `fixed_keys` / `pending_claims` (`tests/gauntlet/test-convergence-ledger.sh:1445-1463`).

## Requirements

- Per-finding ledger for review-gauntlet: one record per distinct finding with `id`, `status` (`fixed` | `deferred` | `open`), `round`, `root_cause_key` (optional, nullable, unused until a later stop rule), and `found_at_oid` (no fixed-in sha; see Resolved decision 1). Persisted under `.gauntlet/`, rebuildable from the per-round files, readable on `--resume`. The terminal report prints the table.
- Conduct gets the equivalent per-finding summary at the end of a run, attributed to each phase's existing `commit_sha`.
- State schema, additive only: conduct `schema_version` 2 → 3 with `last_updated`, `session_id`, and the `awaiting_code_review` status; the gauntlet ledger gains its own `schema_version`. Older files read as "field absent"; no migration step.
- One schema page documents both files, the version history, the forward-compat rule, and the full status union as actually emitted.
- Claude, Codex and Pi follow the existing mirror rules: Codex half first via `codex:rescue`, then the Claude half aligned in the same commit. Pi conduct has no state code, so it gets prose only. Pi gets the same per-finding table and `findings.json` shape (Phase 4), derived from its own ledger; the Pi ledger shape and `schema_version` 1 stay unchanged.
- Every commit passes `just ci`.
- Out of scope: the root-cause stop rule, constraint propagation, branch creation, any orchestrator, spawner, tracker or HTML viewer, a `fan-out` `handoff` mode.

### Resolved decisions (grilled 2026-12-13)

1. **Finding sha.** Gauntlet findings record `found_at_oid` (HEAD at the start of the round that found the finding) and `round_fixed`; there is no fixed-in sha field, because the gauntlet commits nothing. Conduct findings use the phase's `commit_sha`. Unverified: whether the round directory already records that oid; if not, Phase 1 adds one small write.
2. **Derived ledger.** `lib/findings-ledger.sh` is read-only and derives `findings.json` from the per-round files; it never writes the convergence ledger. `convergence-ledger.sh` still gains `schema_version` at `--init` (Phase 2); only the findings data stays out of its write path.
3. **`awaiting_code_review`.** Informational and non-blocking: written when a run ends and `/code-review xhigh --fix` is the next human step, with `status` and the existing auto-chain into `review-gauntlet` unchanged. This supersedes the earlier "worker stops" grill decision.
4. **Version stamping.** Claude and Codex conduct both always stamp the current `schema_version` (3) on every save. Claude's lowest-sufficient rule is dropped.
5. **Finding id.** Identity is the full `key` from `scripts/finding-key.sh`; the display id is `F-<first 6 hex of key>`, extended to 8 characters on a collision within a run.
6. **Pi scope (override, narrowed after reading `pi_ledger.py` and `review_gauntlet.py`).** Pi gets the same per-finding table and `findings.json` shape, derived from its own ledger: `rounds[].gates[].findings` already holds each finding's file, line, category, summary and severity. The Pi ledger shape and `schema_version` 1 are unchanged, and no migration is needed. Round outcomes gain an optional `claimed` list (`_validate_round` allows extra keys; `append` keeps them), which is the only source of `fixed` status. Pi conduct stays prose only. This overrides the recommended docs-only scope without reshaping the ledger.

### Open decisions (resolve before `/review-plan`)

7. **Pi finding key.** Unverified whether Pi's reconcile step uses `scripts/finding-key.sh`; the Pi skill says only "installed Pi review scripts". Phase 4 must confirm Pi can reach `finding-key.sh`; if it cannot, Pi derives the same hash in Python and a test pins the two to equal keys.
8. **Pi `claimed` persistence.** Unverified how the Pi skill calls `PiLedger.append`; `validate_fixer_result` returns `claimed`, but nothing says it is recorded. Phase 4 adds the write and the SKILL.md step that passes it.

Gates differ by harness, so the three do not share one findings input: the Claude gauntlet shells out to `codex exec` for its adversarial gate (`review-gauntlet/SKILL.md:230-235`), the Codex mirror runs its own adversarial gate through `native_gates.py` on Codex's model (`skein-codex .../SKILL.md:325`), and the Pi skill has no adversarial gate (its gates are probed Pi-native ones, `plugins/skein-pi/lib/review_gauntlet.py`). Each harness derives findings from its own round data.

## Review Focus

- Byte-identity of the Claude/Codex gauntlet `lib/` files and registration of any new file in `GAUNTLET_LIB_PARITY_FILES` (including the enumeration half of `test-applier-bundle-parity.sh`).
- The no-field-pollution test at `test-convergence-ledger.sh:1445-1463` and the pre-change ledger-file test (~1481): adding `schema_version` or findings data must not break resume of a 0.16.1 ledger.
- The forward-compat contract (`conduct/SKILL.md:490-494`) and the Claude-vs-Codex stamping divergence.
- Decision records that apply: `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (conduct, Claude and Codex) and `20261128-no-push-before-the-gate.md` (all three skill trees).
- Documented-vs-emitted status drift in conduct's state section.

## Implementation Checklist

### Phase 1: Per-finding ledger for review-gauntlet

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/*`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && bash tests/parity/test-applier-bundle-parity.sh`
**Goal:** The per-finding record is derivable from the per-round files alone, so it can be rebuilt and never becomes a second source of truth.

- Add `lib/findings-ledger.sh` (identical in both mirrors, registered in `GAUNTLET_LIB_PARITY_FILES`) that reads `round-N/reconciled.json` and `round-N/fixer-report.json` and writes `findings.json` next to the ledger: `{schema_version, findings: [{id, key, status, round_found, round_fixed, found_at_oid, root_cause_key}]}` (`id` is `F-<6 hex of key>`, 8 on collision) with status `fixed` when a round's `claimed` covers the finding, `deferred` for quarantined findings, `open` otherwise.
- Call it before the terminal report; print the per-finding table in the report (replaces the prose at `SKILL.md:659`) and have `--resume` rebuild it.
- Fixture tests: a fixed, a deferred and an open finding across rounds; rebuild from scratch equals the persisted file; a resumed 0.16.1-style ledger with no findings file.

### Phase 2: Versioned state schema for the gauntlet ledger and conduct

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `tests/gauntlet/test-convergence-ledger.sh, plugins/skein/skills/conduct/tests/test_schema_migration.py, plugins/skein-codex/skills/conduct/tests/test_schema_migration.py, plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py`
**Test command:** `bash tests/gauntlet/test-convergence-ledger.sh && just pytest-tests`
**Goal:** Additive fields only; a state or ledger file written by 0.16.1 loads unchanged, and a newer file never breaks an older reader beyond the existing one-shot warning.

- Gauntlet ledger: add `schema_version` (absent reads as 1), written at `--init`; keep `--init` free of `fixed_keys` / `pending_claims`.
- Conduct: `_STATE_SCHEMA_VERSION` / `STATE_SCHEMA_VERSION` to 3, stamped on every save by both runtimes (Resolved decision 4); add `last_updated` and `session_id` to the allowed keys, defaults for old files, and the known-version set in the loader and the Codex migration.
- `awaiting_code_review` is written informationally at run end (Resolved decision 3); the status union in `SKILL.md` lists every status the code emits.
- Tests: v1 and v2 state still load; v3 written and read; unknown future version warns once and reads known fields; ledger without `schema_version` resumes.

### Phase 3: Conduct per-finding summary

**Impl files:** `plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py`
**Test command:** `just pytest-tests`
**Goal:** The end-of-run summary can say which phase and which commit each reviewer finding belongs to, from data conduct already records.

- Aggregate the reviewer `findings` already parsed per phase (`schema.py`) into an additive per-phase list in state, keyed to the phase's `commit_sha`, and print one table at completion.
- Tests: findings across two phases attributed to the right `commit_sha`; a phase with no findings; a resumed run does not duplicate entries.

### Phase 4: Pi per-finding table

**Impl files:** `plugins/skein-pi/lib/pi_findings.py, plugins/skein-pi/lib/pi_ledger.py, plugins/skein-pi/skills/review-gauntlet/SKILL.md, plugins/skein-pi/skills/conduct/SKILL.md`
**Test files:** `tests/pi/test_gate_capabilities.py, tests/pi/test_pi_findings.py`
**Test command:** `just pi-tests`
**Goal:** Pi derives the same per-finding records as the Claude/Codex gauntlet from its own ledger, with the ledger shape and `schema_version` 1 unchanged, so a 0.16.1 Pi ledger still reads.

- Add `pi_findings.py`: derive `findings.json` (same fields and `F-<hex>` ids as Phase 1) from `rounds[].gates[].findings` plus each round's optional `claimed`; status `fixed` when claimed, `open` otherwise (Pi has no quarantine/`deferred` path unless its fixer artifact carries one; verify).
- Record `claimed` in the round outcome passed to `PiLedger.append` (Open decision 8) and update the Pi SKILL.md step; confirm the finding key source (Open decision 7).
- Pi conduct: prose pointer only (no state code).
- Phases 1-3 do not depend on this phase.

### Phase 5: Schema page and docs

**Impl files:** `docs/state-schema.md, docs/contributor-reference.md, AGENTS.md, CHANGELOG.md`
**Test files:** `tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/plugin/test-state-schema-doc.sh && just ci`
**Goal:** One page is the contract for outside tools, and a test keeps its field and status lists in step with what the code writes.

- Write `docs/state-schema.md`: all state files including the Pi ledger and its derived findings, per-version field tables, forward-compat rule, emitted status union, and what is explicitly not promised.
- Link it from `docs/contributor-reference.md` and `AGENTS.md`; add an `Unreleased` changelog entry (the version bump belongs to the release-bearing PR, not this one).
- Register any new test in the right `just` group so `check-ci-coverage` passes.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/review-gauntlet/SKILL.md`, `plugins/skein-codex/skills/review-gauntlet/SKILL.md` - call `findings-ledger.sh`, print the table at the terminal report, document the ledger `schema_version`.
- `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh` and its Codex copy - `schema_version` at `--init`; both copies stay byte-identical.
- `plugins/skein/skills/conduct/conductor.py`, `plugins/skein-codex/skills/conduct/conductor.py` - version 3, new fields, status, findings summary.
- `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md` - state section and status union.
- `plugins/skein-pi/lib/pi_ledger.py` (optional `claimed` per round), `plugins/skein-pi/skills/review-gauntlet/SKILL.md` - Phase 4; `plugins/skein-pi/skills/conduct/SKILL.md` - prose pointer only.
- `tests/parity/test-applier-bundle-parity.sh` - register the new `lib/` file.
- `docs/contributor-reference.md`, `AGENTS.md`, `CHANGELOG.md`, `docs/dev_plans/README.md`.

### New Files to Create
- `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh` and the byte-identical Codex copy.
- `docs/state-schema.md` - the schema contract page.
- `plugins/skein-pi/lib/pi_findings.py` - Pi's per-finding derivation (Phase 4).
- `tests/gauntlet/test-findings-ledger.sh` and fixtures; `tests/pi/test_pi_findings.py`; `tests/plugin/test-state-schema-doc.sh`.

### Architecture Decisions
- Derive, don't mutate: the findings file is rebuilt from per-round files, so the byte-identical ledger write path stays small (Resolved decision 2).
- Additive-only schema: absent field means "unknown", no migration; one documented page, not per-skill prose, is the external contract. The Pi ledger gains one optional key and keeps `schema_version` 1.
- Both conduct runtimes always stamp the current version (Resolved decision 4); the two runtimes never share a state file.

### Dependencies
- None new. `jq` and `bash` for the gauntlet lib; Python standard library for conduct; test tooling as in the existing recipes (`uv run --with pytest`).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Round files to findings file | gauntlet conductor (`fixer-report.json`, `reconciled.json`) | `findings-ledger.sh` (Phase 1) | Reads the two files per round; a missing or malformed round file is an error, not an empty round |
| Findings file to report | `findings-ledger.sh` | terminal report and `render-report.py` | Table is rendered from the persisted file; rebuild yields byte-equal output |
| Phase commit to finding | conduct `completed_phases[].commit_sha` | per-finding summary (Phase 3) | A finding is attributed to the phase whose commit closed it |
| State files to schema page | both state writers | `docs/state-schema.md` and its test (Phase 5) | Field and status lists on the page match what the code writes |

## Testing Notes

### Test Approach
- Shell fixture tests for the findings ledger (Phase 1) and ledger `schema_version` (Phase 2), pytest for conduct state in both mirrors, a doc-vs-code test for the schema page.
- `just ci` per commit; a full run is backgrounded and monitored.

### Test Results
- Not run yet.

### Edge Cases Tested
- Ledger from 0.16.1 with no `schema_version` and no findings file resumes.
- Conduct state at v1 and v2 loads; v3 file read by the known-version set; a future version warns once.
- Finding present in the final round with no claim stays `open`; quarantined finding is `deferred`.

## Acceptance Criteria

- A finished gauntlet run prints a per-finding table (id, status, round found and fixed, `found_at_oid`) and the same table is rebuilt identically by `--resume`.
- A finished conduct run prints a per-finding summary attributed to phase commits.
- Conduct state is `schema_version` 3 with `last_updated`, `session_id` and `awaiting_code_review` handled; the gauntlet ledger carries `schema_version`; 0.16.1 state and ledger files still load.
- `docs/state-schema.md` documents both files, and a test fails when its field or status lists drift from the code.
- Claude, Codex and Pi mirrors updated as scoped (Pi per Resolved decision 6); `check-sync` and the parity tests pass.
- `just ci` green on every commit; code reviewed and documentation updated.

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Per-finding ledger for review-gauntlet
- [ ] Phase 2: Versioned state schema for the gauntlet ledger and conduct
- [ ] Phase 3: Conduct per-finding summary
- [ ] Phase 4: Pi per-finding table
- [ ] Phase 5: Schema page and docs

## Findings

- (append findings here as work proceeds)

## Promoted Decisions

Links to the `docs/decisions/` records `/update-docs` promoted from this plan, one line per approved record. This section sits below the marker, so adding a link does not invalidate the review.

## Issues & Solutions

(none yet)

## Final Results

[Fill this section when the work is complete]
