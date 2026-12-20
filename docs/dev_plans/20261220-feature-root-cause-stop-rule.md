# Task: Root-cause key and stop rule for review-gauntlet

**Status**: Not Started
**Component**: review-skills
**Plan format**: 2
<!-- Informational header field. It sits above the review marker and is signed. Absence means format 1. -->
**Assigned to**: Claude
**Priority**: Medium
**Branch**: feature/root-cause-stop-rule
**Created**: 2026-12-20
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: full

## Objective

Give every verified, substantive review-gauntlet claim a persisted root cause and a `root_cause_key`. When one key recurs across completed rounds, end the fix loop. The main session then triages the stop: it asks the user only when the way forward needs a human decision; otherwise it implements the structural fix, proves it with a regression test and `just ci`, commits, and lets the gauntlet continue.

## Context

- The 2026-12-04 `/insights` report recorded gauntlets that ran six or more rounds and circled one root cause until the user stepped in (the ModelSource refactor). The report proposed a findings ledger and a root-cause stop rule. 0.17.0 shipped the ledger (`docs/dev_plans/20261212-feature-ledger-state-schema.md`) and left the stop rule out of scope. Assumption: the report is not in the repo and no run directory from that incident survives, so the claim that the loop crossed files (the gap the seam tripwire misses) is unverified. Phase 3's replay fixture is the verification step.
- `root_cause_key` exists in every findings record but is always null: `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh:342` writes `root_cause_key: null`; `docs/state-schema.md:127` documents "Always null. Reserved so the record shape stays stable."; the Pi writer `plugins/skein-pi/lib/pi_findings.py:127` writes `None`.
- Guardrail 6 (`plugins/skein/skills/review-gauntlet/SKILL.md:819-823`, Codex `:1013-1017`) requires the fixer to state a one-line root cause for each substantive direct-edit finding, in prose only. The fixer report (`SKILL.md:793`) is `{claimed, quarantined, design_deltas}` with findings shaped `{file, line, category, summary}`; nothing persists the root cause.
- The ledger's claimed set comes from `scripts/claimed-findings.sh`, which merges the applier manifest and the fixer report (`SKILL.md:985`); Guardrail 4 then drops unverified Guardrail 8 claims (`SKILL.md:809`). Applier-owned trivial claims carry no fixer root cause.
- `findings-ledger.sh:157` takes nothing from `fixer-report.json` by design; an unusable report only earns a warning.
- The seam tripwire (`SKILL.md:733-788`, Codex `:917-~980`) keys on `file` plus `function_or_contract`, runs before fixer dispatch, dispatches one contract-level redesign, and on a second move sinks design deltas to the sidecar and escalates. It records state in `$run_dir/seam-tripwire.json` and adds no ledger token (`SKILL.md:276`). It misses a root cause that recurs across different files or functions.
- A convergence-ledger terminal token makes `--resume` return at exit 5 (`SKILL.md:706`); continuing from there would need `--fresh`, which discards round history. `exit 0 + restart` already means "the prior round landed a structural fix" (`--structural`, `lib/convergence-ledger.sh:15`).
- The gauntlet reads no plan Files to Modify today. `scripts/lib/auto-fix-common.sh:389` lists that heading only as a forbidden auto-fix section for review-plan.
- Review-gauntlet's bundle (`scripts/lib/bundle-map.sh:176-179`) carries `finding-key.sh`, `claimed-findings.sh` and the report group, but not the decision-record selector (`decisions-active.sh`, `lib/decisions-common.sh` are only in `BUNDLE_LENS`, `:44`).
- Decisions grilled on 2026-12-20 (all eight accepted) are recorded under Architecture Decisions. They supersede the 2026-12-07 grill decision 2 (auto-apply inside Files to Modify): the stop rule always ends the loop, and the fix happens in post-stop triage. Decision 5 (additive schema) stands.

## Requirements

- The fixer reports `root_cause: {label, mechanism, text}` on each substantive direct-edit claim (Guardrail 6's scope). `label` is from a closed vocabulary; `mechanism` is a short phrase naming the component or contract at fault; `text` is free and never feeds the key. The fixer brief lists the run's earlier root causes (`root_cause_key`, `label`, `mechanism`), and the fixer must reuse one verbatim when it is the same cause.
- The conductor derives `root_cause_key = sha256(label + "\0" + normalized mechanism)` through canonical `scripts/root-cause-key.sh`; the fixer never computes keys. Normalized means lowercase, whitespace runs collapsed to one space, punctuation removed, trimmed.
- The conductor writes `round-N/root-causes.jsonl` from the verified claim set (`claimed-findings.sh` output after Guardrail 4), through `lib/write-root-causes.sh` under the existing state-path guards (`gauntlet_state_path_writable`, `gauntlet_assert_no_symlink`, both in `lib/state-path-guard.sh`) and an atomic temp-then-rename write. Applier-owned trivial claims and claims with no or malformed `root_cause` get no row and keep a null key.
- `findings-ledger.sh` fills `root_cause_key` from those files and still reads nothing from `fixer-report.json`. A missing round file means no keys for that round; a malformed row is skipped with a warning; neither fails the derivation.
- Stop rule: after `convergence-ledger.sh --append` and only when that round's decision is non-terminal, `lib/root-cause-stop.sh --check --ledger <path>` runs. It fires when one key has claims in two different completed rounds counted for it (rounds listed from the ledger, never by globbing). It waits one round for a cluster when the seam tripwire dispatched a redesign this round for a seam that holds any of the cluster's findings.
- A fired stop is recorded in `$run_dir/root-cause-stop.json` (`v: 1`), not as a ledger token. `--init` clears it. `--resume` reads it before any gate runs: `pending_triage` resumes triage; `escalated` reports and waits for the user.
- A triaged key is retired: it counts only claims from rounds after its `triage_round`. If it appears in any one later completed round, the stop fires as `escalated`, with no second automatic triage.
- Post-stop triage, in the main session:
  1. Read the cluster: key, label, mechanism, rounds, findings, files.
  2. Classify. It needs human input when a cluster file is not among the backticked repo paths in the plan's Files to Modify, New Files to Create or any `**Impl files:**` line, when the plan cannot be resolved, or when the proposed structural fix contradicts an Architecture Decision or an active decision record. Otherwise no input is needed.
  3. Needs input: set `escalated`, show the cluster and a recommended structural fix, and ask the user.
  4. No input needed: implement the structural fix; add or update a regression test and capture it failing before the fix and passing after; run `just ci`; commit; set `triaged` with `triage_commit`; continue the gauntlet with the next round appended as `--structural 1`.
  Triage never runs gates and never pushes. The next round's gates are the reproduction check.
- `<stem>.findings.json` stays at `schema_version` 1. `root_cause_key` becomes nullable; ledgers without root-cause files derive byte-identically to today.
- Claude and Codex mirrors stay in step. Pi stays out of scope: its `root_cause_key` stays null, and `docs/state-schema.md` says so.

## Review Focus

- One terminal path: the stop rule, the seam tripwire and the ledger's own terminal decisions must never act on the same round in conflicting ways.
- Triage never runs gates or pushes; it commits only at a verified checkpoint (`docs/decisions/20261128-no-push-before-the-gate.md`, pinned by `tests/parity/test-no-ungated-push.sh`).
- Key stability: two fixers describing the same defect must get the same key; unrelated defects must not collide.
- Backward compatibility of `findings.json` readers (`docs/state-schema.md:84`).
- Untrusted text: `label`, `mechanism` and `text` are fixer output and reach files only through `jq` encoding, never shell interpolation.

## Implementation Checklist

The Codex half of each mirror pair goes through `codex:rescue` first; Claude aligns its mirror in the same commit. Each phase wires its new suites into the `justfile` in the phase that creates them.

### Phase 1: Capture root causes per round

**Impl files:** `scripts/root-cause-key.sh, scripts/lib/bundle-map.sh, plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein-codex/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein-codex/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-key.sh, tests/gauntlet/test-write-root-causes.sh, tests/gauntlet/test-gauntlet-skill-shape.sh`
**Test command:** `just check-sync && just check-prompt-parity && bash tests/gauntlet/test-root-cause-key.sh && bash tests/gauntlet/test-write-root-causes.sh && just gauntlet-tests && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A verified substantive claim's root cause is persisted once per round with a conductor-derived key; the fixer reuses earlier root causes verbatim for the same cause.

- Add canonical `scripts/root-cause-key.sh` (label vocabulary check, normalization, key). Register it in `bundle_extra_for review-gauntlet` and run `just bundle-appliers`.
- Add `lib/write-root-causes.sh`: reads the verified claim set and the fixer report, writes `round-N/root-causes.jsonl` rows `{v:1, finding_key, root_cause_key, label, mechanism, text, round}` with the guards and atomic write. Register it in `GAUNTLET_LIB_PARITY_FILES`.
- SKILL.md (both): fixer report schema gains `root_cause`; the label vocabulary; the fixer brief carries the run's earlier root causes and the reuse rule; Guardrail 6 points at the field; the conductor calls the writer after Guardrail 4.
- `docs/state-schema.md`: document `root-causes.jsonl`.

### Phase 2: Fill `root_cause_key` in the findings ledger

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, docs/state-schema.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && bash tests/plugin/test-state-schema-doc.sh && just check-sync`
**Goal:** The findings file carries the claiming round's key; old ledgers derive byte-identically and the version stays 1.

- Read each ledger-listed completed round's `root-causes.jsonl` (regular non-symlink file, blank lines skipped, malformed rows warned and skipped). Set `root_cause_key` from the round that claimed the finding.
- `docs/state-schema.md`: `root_cause_key` is nullable, null for trivial or unreported claims; Claude/Codex only, Pi stays null.

### Phase 3: Stop rule, stop record and post-stop triage

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, scripts/lib/bundle-map.sh, tests/parity/test-applier-bundle-parity.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-stop-rule.sh, tests/gauntlet/test-convergence-ledger.sh, tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/test-gauntlet-skill-shape.sh`
**Test command:** `bash tests/gauntlet/test-root-cause-stop-rule.sh && just gauntlet-tests && just check-sync && just check-prompt-parity && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A key recurring in two counted rounds always ends the loop; triage fixes it unless a human decision is needed; a retired key that recurs escalates.

- Add `lib/root-cause-stop.sh` with `--check --ledger <path>` (prints `none` or one cluster JSON; on several recurring keys, the lowest key first and the rest listed), `--clusters --ledger <path>` (all recurring keys, for the table), `--record`, `--mark-triaged`, `--escalate`. Non-zero exit on an unreadable or symlinked ledger or stop file; a missing round file is not an error. Register it in `GAUNTLET_LIB_PARITY_FILES`.
- `findings-ledger.sh --table`: add the cluster line from `root-cause-stop.sh --clusters`.
- `convergence-ledger.sh --init`: clear `root-cause-stop.json` and its temp name with `seam-tripwire.json`.
- Bundle `decisions-active.sh` and `lib/decisions-common.sh` into review-gauntlet (`bundle_extra_for`) so triage selects active decision records the way review-plan does, wrapped as untrusted.
- SKILL.md (both): place the check after `--append` on non-terminal decisions; the tripwire wait rule; the `root-cause-stop.json` contract; a "Post-stop triage" section with the four steps; a resume-table row for `pending_triage` and `escalated`.

### Phase 4: Pi stays null (docs only)

**Impl files:** `docs/state-schema.md`
**Test files:** `tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/plugin/test-state-schema-doc.sh`

- State in the Pi section that `root_cause_key` stays null and the stop rule is Claude/Codex only, pending a follow-up plan.

### Phase 5: Docs, changelog and full gate

**Impl files:** `tests/ci/fixtures/timings.txt, AGENTS.md, docs/contributor-reference.md, CHANGELOG.md`
**Test files:** `tests/ci/test-ci-groups.sh`
**Test command:** `just ci`

- Add timings for the new suites; document the stop rule and triage in AGENTS.md's gauntlet recipe line and `docs/contributor-reference.md`; add an `[Unreleased]` CHANGELOG entry.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/review-gauntlet/SKILL.md`
- `plugins/skein-codex/skills/review-gauntlet/SKILL.md`
- `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh`
- `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh`
- `scripts/lib/bundle-map.sh`
- `tests/parity/test-applier-bundle-parity.sh`
- `docs/state-schema.md`
- `tests/gauntlet/test-findings-ledger.sh`
- `tests/gauntlet/fixtures/findings-ledger/`
- `tests/gauntlet/test-convergence-ledger.sh`
- `tests/gauntlet/test-gauntlet-skill-shape.sh`
- `justfile`
- `tests/ci/fixtures/timings.txt`
- `AGENTS.md`
- `docs/contributor-reference.md`
- `CHANGELOG.md`

### New Files to Create
- `scripts/root-cause-key.sh` (canonical; bundled copies generated by `just bundle-appliers`)
- `plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh`
- `plugins/skein-codex/skills/review-gauntlet/scripts/root-cause-key.sh`
- `plugins/skein/skills/review-gauntlet/lib/write-root-causes.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/write-root-causes.sh`
- `plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh`
- `tests/gauntlet/test-root-cause-key.sh`
- `tests/gauntlet/test-write-root-causes.sh`
- `tests/gauntlet/test-root-cause-stop-rule.sh`

### Architecture Decisions
Grilled and accepted on 2026-12-20:
1. Key: closed `label` vocabulary plus a normalized `mechanism`, hashed by the conductor; `text` never feeds the key; the fixer brief carries earlier root causes for verbatim reuse.
2. The seam tripwire stays as is, before dispatch. The stop rule runs after `--append`. It waits one round for a cluster whose seam got a tripwire redesign this round.
3. Pi is out of scope; its key stays null.
4. The stop is recorded in `$run_dir/root-cause-stop.json`, not as a ledger token. `--resume` reads it before gates. After triage, the next round is appended as a structural restart.
5. A triaged key counts only rounds after its triage; one later recurrence escalates to the user.
6. Triage verification is a regression test captured failing then passing, plus `just ci`, plus a commit. The next round's gates re-check.
7. `schema_version` stays 1; `root_cause_key` becomes nullable.
8. Rows come from verified substantive claims only. The stop verdict is ledger-only through one script that also feeds `--table`. Files to Modify is checked at triage from backticked paths; any doubt asks the user.
Other decisions:
- Root causes get their own per-round file because `findings-ledger.sh` reads nothing from `fixer-report.json` (`:157`).
- The stop check runs only on a non-terminal ledger decision, so `success`, `regression`, `cap` and `non-converge` keep precedence.
- Assumptions with a verification step: fixers reuse earlier root causes when told to (checked by a replay fixture built from a recorded multi-round run); two counted rounds is the right threshold (revisit after the first real runs).

### Dependencies
- None new. Uses `jq`, `bash`, `shasum`/`sha256sum` as `finding-key.sh` already does, and `uv`.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fixer-report.json` `root_cause` | Fixer (Phase 1) | `write-root-causes.sh` | On substantive direct-edit claims; data only, never interpolated |
| `round-N/root-causes.jsonl` | `write-root-causes.sh` (Phase 1) | `findings-ledger.sh` (Phase 2), `root-cause-stop.sh` (Phase 3) | One row per verified substantive claim; atomic write; missing file means no keys |
| `root-cause-stop.json` | `root-cause-stop.sh` (Phase 3) | Conductor, `--resume`, triage | `v`, `stops[]` with key, cluster, status, `triage_round`, `triage_commit`; cleared by `--init` |
| Cluster verdict | `root-cause-stop.sh --check` | Conductor | `none` or one JSON object; non-zero on unreadable state |
| Files to Modify check | Triage (Phase 3) | User question | Backticked repo paths only; unresolvable plan means ask |

## Architecture & Call Flow

Component graph — which component triggers which:

```mermaid
graph LR
  G[Gate reviewers] -->|findings| C[Conductor]
  C -->|"brief + earlier root causes"| F[Fixer subagent]
  F -->|"fixer-report.json + root_cause"| C
  C -->|"verified claims"| W[write-root-causes.sh]
  W -->|"round-N/root-causes.jsonl"| RC[(round files)]
  C -->|"--append"| CL[convergence-ledger.sh]
  C -->|"--check --ledger"| S[root-cause-stop.sh]
  S -->|reads| RC
  S -->|"root-cause-stop.json"| ST[(stop record)]
  C -->|"stop fired"| T[Post-stop triage]
  T -->|needs input| U[User]
  T -->|"fix + test + just ci + commit"| C
  FL[findings-ledger.sh] -->|reads| RC
  FL -->|"--clusters"| S
  FL -->|"root_cause_key"| FJ[(stem.findings.json)]
```

Trigger order — the sequence of calls across a single run:

```mermaid
sequenceDiagram
  participant C as Conductor
  participant F as Fixer
  participant W as write-root-causes.sh
  participant L as convergence-ledger.sh
  participant S as root-cause-stop.sh
  participant T as Post-stop triage
  C->>C: seam tripwire check (before dispatch)
  C->>F: fix findings + earlier root causes
  F-->>C: claimed[] with root_cause
  C->>W: verified claims after Guardrail 4
  C->>L: --append (decision)
  C->>S: --check (only if decision non-terminal)
  S-->>C: none, or cluster (stop recorded)
  C->>T: cluster (loop ended)
  T-->>C: ask user (escalated), or fix + verify + commit (triaged)
  C->>L: next round --structural 1
```

Context lifecycle — what enters context at each step, and whether it clears or persists:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | Fixer round | Findings, brief, earlier root causes, phase Goal | Fixer context cleared; report persisted | Fixer returns |
| 2 | Conductor records round | Verified claim set, `fixer-report.json` | `root-causes.jsonl` persisted | Writer exits |
| 3 | Ledger append | Round counts | Ledger round persisted | Script exits |
| 4 | Stop check | Ledger, counted rounds' `root-causes.jsonl`, stop record | Verdict on stdout; stop record persisted if fired | Script exits |
| 5 | Post-stop triage | Cluster, plan, active decision records | Question to user, or a verified commit and `triaged` | User answer or commit |
| 6 | Final report | Ledger, round files, stop record | `findings.json` rebuilt read-only | Report printed |

## Testing Notes

### Test Approach
- `test-root-cause-key.sh`: same label and mechanism with different text give one key; case, whitespace and punctuation variants of a mechanism give one key; the same mechanism under different labels gives different keys; an unknown label or empty mechanism exits non-zero.
- `test-write-root-causes.sh`: rows only for verified substantive claims; applier and malformed claims get no row; symlinked, hard-linked or tracked target refused; `label`, `mechanism` and `text` holding shell metacharacters are stored as data; a NUL is rejected.
- `test-root-cause-stop-rule.sh`, fixture ledgers and run dirs:
  - a key in rounds 1 and 2: stop fires; the same in rounds 1 and 3: stop fires;
  - a key in one round only, including two claims sharing it in one round: `none`;
  - an incomplete round not in the ledger with a root-cause file: ignored;
  - a round whose ledger decision is terminal: check not run;
  - a tripwire redesign this round on a cluster seam: waits one round;
  - after `--mark-triaged` at round 2: rounds 1 and 2 no longer count; recurrence in round 3: `escalated`; a new key in rounds 3 and 4: fires normally;
  - two keys recurring at once: lowest key reported, both listed;
  - a missing round file: no keys, no error; a symlinked ledger or stop file: non-zero exit;
  - a replay fixture built from a recorded multi-round run's fixer reports.
- `test-findings-ledger.sh`: a fixture with root-cause files fills `root_cause_key` and adds the cluster line; existing fixtures stay byte-identical; `schema_version` stays 1.
- `test-convergence-ledger.sh`: `--init` clears `root-cause-stop.json`.
- `test-gauntlet-skill-shape.sh`: both mirrors pin the `root_cause` schema, the reuse rule, the check placement, the four triage steps, the needs-input triggers, the "never runs gates" wording and the resume rows.
- Manual: one dogfood gauntlet run on a seeded two-round cluster, recorded in Findings, because triage judgment is model behaviour.

### Edge Cases Tested
- Listed above under each suite.

## Acceptance Criteria

- A verified substantive claim in a run with root-cause files has a non-null `root_cause_key`; trivial claims stay null.
- A key in two counted rounds ends the loop and writes `root-cause-stop.json`; a key in one round never does; a terminal ledger decision is never overridden.
- Triage asks the user whenever a cluster file is outside the plan's backticked Files to Modify, New Files to Create or Impl files paths, or the plan cannot be resolved (mechanically tested). The decision-record and design-intent triggers are pinned prompt behaviour, checked by the dogfood run.
- After a triage commit, the gauntlet continues with a structural restart, and a recurrence of the retired key escalates.
- Ledgers without root-cause files derive byte-identically; `schema_version` stays 1.
- Claude and Codex mirrors pass parity and check-sync; `just ci` passes.
- `docs/state-schema.md`, AGENTS.md, `docs/contributor-reference.md` and CHANGELOG are updated; Pi is documented as null.

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Capture root causes per round
- [ ] Phase 2: Fill `root_cause_key` in the findings ledger
- [ ] Phase 3: Stop rule, stop record and post-stop triage
- [ ] Phase 4: Pi stays null (docs only)
- [ ] Phase 5: Docs, changelog and full gate

## Findings

- 2026-12-20 review-plan run 20261220T210140Z: 3 Critical, 32 Important, 19 Minor. Grilled the same day; all eight decisions accepted and folded into the contract above.

## Promoted Decisions

## Issues & Solutions

## Final Results
