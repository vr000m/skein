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

Give every claimed review-gauntlet finding a persisted root cause and a `root_cause_key`. When one key recurs across completed rounds, end the fix loop. The main session then diagnoses the stop. It asks the user only when the way forward needs a human decision; otherwise it implements, tests and verifies the structural fix itself.

## Context

- The 2026-12-04 `/insights` report recorded gauntlets that ran six or more rounds and circled one root cause until the user stepped in (the ModelSource refactor). The report proposed a findings ledger and a root-cause stop rule. 0.17.0 shipped the ledger (`docs/dev_plans/20261212-feature-ledger-state-schema.md`) and left the stop rule out of scope.
- `root_cause_key` exists in every findings record but is always null: `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh:342` writes `root_cause_key: null`, `docs/state-schema.md:127` documents "Always null. Reserved so the record shape stays stable.", and the Pi writer `plugins/skein-pi/lib/pi_findings.py:127` writes `None`.
- Guardrail 6 (`plugins/skein/skills/review-gauntlet/SKILL.md:819-823`, Codex `:1013-1017`) already requires the fixer to state a one-line root cause for each substantive direct-edit finding. That statement is prose only. The fixer report schema (`SKILL.md:793`) is `{claimed, quarantined, design_deltas}` with findings shaped `{file, line, category, summary}`, so nothing persists it.
- `findings-ledger.sh:157` takes nothing from `fixer-report.json` by design; an unusable report only earns a warning. Root causes therefore need their own per-round file, not a new read of the fixer report.
- The seam tripwire (`SKILL.md:733-788`, Codex `:917-~980`) is the nearest existing mechanism. It keys on `file` plus `function_or_contract`, dispatches one contract-level redesign, and on a second move sinks design deltas to the sidecar and escalates. It writes no ledger token (`SKILL.md:276`, `:439`). It misses a root cause that recurs across different files or functions.
- The gauntlet does not read a plan's Files to Modify anywhere today (no reference in review-gauntlet's `SKILL.md`, `lib/` or `scripts/plan-scope-detect.sh`).
- Grill decisions carried from the 2026-12-07 scope proposal: 2 (bounded auto-fix) and 5 (additive schema). The user revised decision 2 on 2026-12-20: the stop rule always ends the loop; the main session then triages instead of the loop auto-applying a structural fix.

## Requirements

- The fixer reports a structured root cause for each claimed finding; the conductor persists it per round in `round-N/root-causes.jsonl` behind the existing state-path guards (`gauntlet_state_path_writable`, `gauntlet_assert_no_symlink`).
- The conductor, not the fixer, derives `root_cause_key`, as it already derives finding keys through `scripts/finding-key.sh`.
- `findings-ledger.sh` fills `root_cause_key` from those files and still reads nothing from `fixer-report.json`. A round with no or unusable `root-causes.jsonl` leaves the key null with a warning, never a failed derivation.
- Stop rule: the same `root_cause_key` on findings claimed in two different completed rounds ends the fix loop with a distinct terminal reason. A key seen in one round only never trips it.
- After the stop, the main session runs a post-stop triage step:
  1. Read the cluster: key, findings, rounds, files, and whether every file is in the plan's Files to Modify.
  2. Classify the way forward as needing human input or not. Needs input: a file outside Files to Modify, a contradiction with an Architecture Decision or active decision record, or a Guardrail 1 design conflict. Otherwise: no input needed.
  3. Needs input: ask the user, with the cluster and a recommended structural fix.
  4. No input needed: implement the structural fix, add or update the regression test, run `just ci`, verify the cluster's findings no longer reproduce, commit, then continue the gauntlet.
- Schema changes stay additive (decision 5): `root_cause_key` changes from always-null to nullable; the findings file `schema_version` bumps only if a reader-visible meaning changes.
- Claude and Codex mirrors stay in step. Byte-identical `lib/` files are registered in `GAUNTLET_LIB_PARITY_FILES` (`tests/parity/test-applier-bundle-parity.sh:228`).
- A ledger written before this change (no root-cause files) derives exactly as today.

## Review Focus

- One terminal path: the stop rule and the seam tripwire must not both escalate the same round in conflicting ways.
- The post-stop triage must never run gates or push; it commits only at a verified checkpoint, per the repo's push gate.
- Key stability: two fixers describing the same defect must get the same key, and unrelated defects must not collide.
- Backward compatibility of `findings.json` readers (`docs/state-schema.md:84` forward-compat rule).
- Untrusted text: `root_cause.text` is fixer output and must reach files only through `jq` encoding, never shell interpolation.

## Implementation Checklist

The Codex half of each mirror pair goes through `codex:rescue` first; Claude aligns its mirror in the same commit.

### Phase 1: Capture root causes per round

**Impl files:** `plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein-codex/skills/review-gauntlet/scripts/root-cause-key.sh`
**Test files:** `tests/gauntlet/test-root-cause-key.sh`
**Test command:** `bash tests/gauntlet/test-root-cause-key.sh`
**Goal:** A claimed finding's root cause is persisted once per round, with a key derived by the conductor; the fixer never computes keys.

- Extend the fixer report schema: each `claimed[]` entry gains `root_cause: {label, mechanism, text}`. Guardrail 6 points at this field instead of prose only.
- Add `scripts/root-cause-key.sh`: normalize `label` and `mechanism` and hash them (shape set by Open Decision 1).
- The conductor writes `round-N/root-causes.jsonl` (`{finding_key, root_cause_key, label, mechanism, text, round}`) after `fixer-report.json`, under the same guards and atomic temp-then-rename write.

### Phase 2: Fill `root_cause_key` in the findings ledger

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, docs/state-schema.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh`
**Goal:** The derived findings file carries the claimed round's root_cause_key; old ledgers derive byte-identically to today.

- Read each completed round's `root-causes.jsonl` (regular non-symlink file, blank lines skipped, malformed rows warned and skipped). Set `root_cause_key` from the round that claimed the finding.
- `--table` adds a cluster line under the table when any key spans two or more rounds.
- `docs/state-schema.md`: replace "always null" for the gauntlet file and document `root-causes.jsonl`.

### Phase 3: Stop rule and post-stop triage

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/root-cause-cluster.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-cluster.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh`
**Test files:** `tests/gauntlet/test-root-cause-stop-rule.sh, tests/gauntlet/test-gauntlet-skill-shape.sh`
**Test command:** `bash tests/gauntlet/test-root-cause-stop-rule.sh && bash tests/gauntlet/test-gauntlet-skill-shape.sh`
**Goal:** A key recurring in two completed rounds always ends the loop; the main session then fixes it itself unless the cluster needs a human decision.

- Add `lib/root-cause-cluster.sh`: given the run dir and plan path, print `none` or a JSON cluster `{root_cause_key, rounds, findings, files, outside_files_to_modify}`. Parse the plan's `### Files to Modify` and `### New Files to Create` bullets plus every phase `**Impl files:**` line; a plan that cannot be resolved counts every file as outside.
- The conductor runs it after each completed round, after the seam tripwire check (order fixed by Open Decision 2). A cluster ends the loop with terminal reason `root-cause` (recording shape fixed by Open Decision 4).
- Add a "Post-stop triage" section to both SKILL.md mirrors implementing the Requirements' four steps. The fix runs in the main session (or one fixer subagent with the Guardrail 1-9 brief), never from inside the loop.
- Register `root-cause-cluster.sh` in `GAUNTLET_LIB_PARITY_FILES`.

### Phase 4: Pi mirror (scope per Open Decision 3)

**Impl files:** `plugins/skein-pi/lib/pi_findings.py, plugins/skein-pi/skills/review-gauntlet/SKILL.md, docs/state-schema.md`
**Test files:** `tests/pi/test_pi_findings.py`
**Test command:** `uv run --no-project --with pytest pytest tests/pi/test_pi_findings.py -q`

- If Pi is in scope: mirror Phases 1-3 for the Pi ledger. Otherwise: keep `root_cause_key` null and say so in the Pi section of `docs/state-schema.md`.

### Phase 5: Wiring, docs and changelog

**Impl files:** `justfile, tests/ci/fixtures/timings.txt, AGENTS.md, docs/contributor-reference.md, CHANGELOG.md`
**Test files:** `tests/ci/test-ci-groups.sh`
**Test command:** `just ci`

- Add the two new suites to `gauntlet-tests` (the a/b split at `justfile:103`/`:113`) and their timings.
- Document the stop rule and triage in AGENTS.md's gauntlet line and `docs/contributor-reference.md`; add an `[Unreleased]` CHANGELOG entry.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/review-gauntlet/SKILL.md` and `plugins/skein-codex/skills/review-gauntlet/SKILL.md` - fixer report schema, Guardrail 6 wording, round recording, stop-rule check, terminal reason, post-stop triage section, resume table row.
- `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh` and the Codex copy - fill `root_cause_key`, cluster line in `--table`.
- `plugins/skein-pi/lib/pi_findings.py` and `plugins/skein-pi/skills/review-gauntlet/SKILL.md` - per Open Decision 3.
- `docs/state-schema.md` - `root_cause_key` meaning, `root-causes.jsonl` record, Pi section.
- `tests/gauntlet/test-findings-ledger.sh`, its fixtures, `tests/gauntlet/test-gauntlet-skill-shape.sh` - new cases and shape pins.
- `tests/parity/test-applier-bundle-parity.sh` - register the new lib file.
- `justfile`, `tests/ci/fixtures/timings.txt`, `AGENTS.md`, `docs/contributor-reference.md`, `CHANGELOG.md`.
- `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh` and the Codex copy - only if Open Decision 4 picks a ledger token.

### New Files to Create
- `plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh` and the Codex copy - key derivation.
- `plugins/skein/skills/review-gauntlet/lib/root-cause-cluster.sh` and the Codex copy - recurrence check and Files to Modify reader.
- `tests/gauntlet/test-root-cause-key.sh`, `tests/gauntlet/test-root-cause-stop-rule.sh` - fixture suites.

### Architecture Decisions
- Root causes get their own per-round file because `findings-ledger.sh` reads nothing from `fixer-report.json` (`:157`).
- The conductor derives keys, matching how finding keys already work.
- The stop rule always ends the loop; deciding and applying the structural fix happens after the loop, in the main session (user direction, 2026-12-20). This replaces the earlier "auto-apply inside Files to Modify" idea; Files to Modify now only feeds the needs-human-input test.

### Open Decisions (resolve in `/skein:grill` before Phase 1)
1. Key derivation: a closed `label` vocabulary plus normalized `mechanism`, or normalized free text.
2. Stop rule and seam tripwire: replace the tripwire, or run both with a fixed precedence so one round never escalates twice.
3. Pi mirror: in this release, or `root_cause_key` stays null on Pi.
4. Recording the stop and continuing after triage: a new `convergence-ledger.sh` terminal token (resume currently returns on terminal tokens, `SKILL.md:705`), or a conductor-side record like the seam tripwire with continuation as a `restart` round.

### Dependencies
- None new. Uses `jq`, `bash`, `uv` as today.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fixer-report.json` `root_cause` | Fixer (Phase 1) | Conductor | Present on every `claimed[]` entry; free text is data only |
| `round-N/root-causes.jsonl` | Conductor (Phase 1) | `findings-ledger.sh` (Phase 2), `root-cause-cluster.sh` (Phase 3) | One row per claimed finding; written atomically; absent file means no keys |
| Cluster verdict | `root-cause-cluster.sh` (Phase 3) | Conductor | `none` or one JSON object on stdout; non-zero exit on unreadable state, never a silent `none` |
| Files to Modify reader | `root-cause-cluster.sh` | Post-stop triage | Unresolvable plan means every file is outside |

## Architecture & Call Flow

Component graph — which component triggers which:

```mermaid
graph LR
  G[Gate reviewers] -->|findings| C[Conductor]
  C -->|brief + findings| F[Fixer subagent]
  F -->|"fixer-report.json + root_cause per claim"| C
  C -->|"writes round-N/root-causes.jsonl"| RC[(round files)]
  C -->|stop-rule check| SR[root-cause-cluster.sh]
  SR -->|reads| RC
  SR -->|"Files to Modify reader"| P[(dev plan)]
  SR -->|cluster verdict| C
  C -->|"loop ends: root-cause"| T[Post-stop triage]
  T -->|needs input| U[User]
  T -->|"no input: fix, test, verify, commit"| C
  FL[findings-ledger.sh] -->|reads| RC
  FL -->|"root_cause_key filled"| FJ[(stem.findings.json)]
```

Trigger order — the sequence of calls across a single run:

```mermaid
sequenceDiagram
  participant C as Conductor
  participant F as Fixer
  participant S as root-cause-cluster.sh
  participant T as Post-stop triage
  participant L as findings-ledger.sh
  C->>F: fix findings (Guardrail 6: state root cause)
  F-->>C: claimed[] each with root_cause
  C->>C: derive root_cause_key, write round-N/root-causes.jsonl
  C->>S: run dir + plan path
  S-->>C: none, or cluster
  C->>L: derive findings.json (on stop or terminal)
  C->>T: cluster (loop ended)
  T->>T: needs human input?
  T-->>C: ask user, or fix + just ci + verify + commit, then continue
```

Context lifecycle — what enters context at each step, and whether it clears or persists:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | Fixer round | Findings, brief, phase Goal | Fixer context cleared; report persisted | Fixer returns |
| 2 | Conductor records round | `fixer-report.json` | `root-causes.jsonl` persisted per round | File written |
| 3 | Stop-rule check | All completed rounds' `root-causes.jsonl`, plan Files to Modify | Verdict on stdout; no state written | Script exits |
| 4 | Cluster found | Cluster JSON | Loop ends; stop recorded (Open Decision 4) | Terminal reason written |
| 5 | Post-stop triage | Cluster, plan, decision records | Question to user, or a verified commit | User answer or commit |
| 6 | Final report | Ledger and round files | `findings.json` rebuilt read-only | Report printed |

## Testing Notes

### Test Approach
- `test-root-cause-key.sh`: same label and mechanism with different text give the same key; different mechanisms give different keys; malformed input exits non-zero.
- `test-root-cause-stop-rule.sh` fixture run dirs:
  - a key repeated in rounds 1 and 2, all files inside Files to Modify: cluster with `outside_files_to_modify: []`;
  - the same, with one file outside: cluster listing that file;
  - a key in one round only, including two findings sharing it in one round: `none`;
  - a missing or malformed `root-causes.jsonl`: warning, no cluster from that round;
  - an unresolvable plan: every file outside.
- `test-findings-ledger.sh`: a fixture with root-cause files fills `root_cause_key`; the existing fixtures without them stay byte-identical.
- `test-gauntlet-skill-shape.sh`: both mirrors carry the post-stop triage section, the `root_cause` schema field and the terminal reason.

### Edge Cases Tested
- A symlinked or hard-linked `root-causes.jsonl` is refused.
- A `root_cause.text` holding shell metacharacters or a NUL is stored as data or rejected, never executed.

## Acceptance Criteria

- A claimed finding in a run with root-cause files has a non-null `root_cause_key` in `<stem>.findings.json`.
- A key in two completed rounds ends the loop with terminal reason `root-cause`; a key in one round never does.
- The post-stop triage asks the user exactly when the cluster touches a file outside Files to Modify, contradicts an Architecture Decision or decision record, or is a Guardrail 1 design conflict; otherwise it lands a verified fix and continues.
- Ledgers without root-cause files derive byte-identically to before.
- Claude and Codex mirrors pass parity; `just ci` passes.
- `docs/state-schema.md`, AGENTS.md, `docs/contributor-reference.md` and CHANGELOG are updated.

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Capture root causes per round
- [ ] Phase 2: Fill `root_cause_key` in the findings ledger
- [ ] Phase 3: Stop rule and post-stop triage
- [ ] Phase 4: Pi mirror
- [ ] Phase 5: Wiring, docs and changelog

## Findings

- (append findings here as work proceeds)

## Promoted Decisions

## Issues & Solutions

## Final Results
