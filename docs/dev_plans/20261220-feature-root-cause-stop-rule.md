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

- The 2026-12-04 `/insights` report recorded gauntlets that ran six or more rounds and circled one root cause until the user stepped in (the ModelSource refactor). The report proposed a findings ledger and a root-cause stop rule. 0.17.0 shipped the ledger (`docs/dev_plans/20261212-feature-ledger-state-schema.md`) and left the stop rule out of scope. Assumption: the report is not in the repo and no run directory from that incident survives, and no recorded run carries `root_cause` until Phase 1 ships. So the claim that the loop crossed files (the gap the seam tripwire misses) is unverified; the Phase 5 dogfood run is the verification step.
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

- The fixer reports `root_cause: {label, mechanism, text}` on each substantive direct-edit claim (Guardrail 6's scope). `label` is from a closed vocabulary; `mechanism` is a short phrase naming the component or contract at fault; `text` is free and never feeds the key. The fixer brief lists the run's earlier root causes (`root_cause_key`, `label`, `mechanism`). The fixer reuses one verbatim only when both its label and its mechanism fit the new defect; otherwise it states a new one.
- A `root_cause` is malformed when it is not an object, a field is missing or not a string, `label` is outside the vocabulary, `mechanism` is empty after normalization or longer than 120 characters, or any field holds a NUL.
- The conductor derives `root_cause_key = sha256(label + "\0" + normalized mechanism)` through canonical `scripts/root-cause-key.sh`; the fixer never computes keys. Normalized means lowercase, whitespace runs collapsed to one space, punctuation removed, trimmed. The script uses `shasum -a 256` or `sha256sum` and exits 2 when neither exists.
- The conductor writes `round-N/root-causes.jsonl` from the verified claim set (`claimed-findings.sh` output after Guardrail 4), through `lib/write-root-causes.sh` under the existing state-path guards (`gauntlet_state_path_writable`, `gauntlet_assert_no_symlink`, both in `lib/state-path-guard.sh`) and an atomic temp-then-rename write. Applier-owned trivial claims and claims with no or malformed `root_cause` get no row and keep a null key. The writer prints the count of substantive claims without a usable `root_cause` and warns when it is non-zero, so a fixer that omits root causes is visible rather than a silent no-fire.
- `findings-ledger.sh` and `root-cause-stop.sh` read round files through one shared reader, `lib/root-causes-common.sh`, so their skip rules cannot drift. `findings-ledger.sh` fills `root_cause_key` from those files and still reads nothing from `fixer-report.json`. A missing round file means no keys for that round; a malformed row is skipped with a warning; neither fails the derivation.
- Stop rule: after `convergence-ledger.sh --append` and only when that round's decision is non-terminal, `lib/root-cause-stop.sh --check --ledger <path>` runs. It fires when one key has claims in two different completed rounds counted for it (rounds listed from the ledger, never by globbing). It reads only the ledger, round files and the stop record; it has no tripwire input and no wait rule.
- Terminal precedence, one path per round: a seam-tripwire escalation happens before dispatch, so that round never reaches `--append` and the stop check never runs; a terminal ledger decision skips the check; only then can the stop fire. A tripwire redesign round is an ordinary round for the stop rule.
- `--check` is read-only and prints `none` or one cluster. The conductor then calls `--record` to write the stop. A fired stop is recorded in `$run_dir/root-cause-stop.json` (`v: 1`), not as a ledger token. `--init` clears it and its temp name. `--resume` reads it before any gate runs: `pending_triage` resumes triage; `escalated` reports and waits for the user.
- Stop statuses: `pending_triage`, `triaged`, `escalated`, `waived`. `--resolve --key K --as triaged|waived` is the only exit from `escalated`, run after the user answers. `waived` retires the key like `triaged` with no commit.
- A triaged or waived key is retired: it counts only claims from rounds after its `triage_round`. If it appears in any one later completed round, the stop fires as `escalated`, with no second automatic triage.
- Post-stop triage, in the main session as orchestrator:
  1. Read the cluster: key, label, mechanism, rounds, findings, files.
  2. Classify with `root-cause-stop.sh --scope-check --plan <path>`, which prints `in_scope` or `needs_input` with a reason. It returns `needs_input` when a cluster file is not among the plan's scope paths or the plan cannot be resolved. Scope paths are the backticked tokens in Files to Modify and New Files to Create bullets and the comma-split backticked list of each `**Impl files:**` line; a token ending in `/` matches as a directory prefix; text outside backticks is ignored. The main session also returns `needs_input` when the proposed structural fix contradicts an Architecture Decision or an active decision record (prompt behaviour), or when the cluster's findings do not share one cause (then the user may waive it).
  3. Needs input: set `escalated` with `--escalate`, run the design-delta sink with `design_delta_sidecar_only=true` and the terminal report step when `--report` was passed, the same as a tripwire escalation, then show the cluster and a recommended structural fix and ask the user. After the answer, `--resolve` and continue, or stop.
  4. No input needed: dispatch one fixer subagent with a structural-fix brief (the cluster plus a Guardrail 8 contract statement), so Guardrails 3, 4, 5 and 8 apply as in any round. The main session verifies the claim under Guardrail 4, confirms the regression test fails before the fix and passes after, runs `just ci`, commits, sets `triaged` with `triage_commit` through `--mark-triaged`, and rewrites `seam-tripwire.json` with `seams: []` through the existing guarded atomic write so a stale seam cannot trigger right after the fix. The gauntlet continues; the next round is appended normally, with no `--structural` override.
  Order is fixed: test, fix, `just ci`, commit. Triage never runs gates and never pushes. The next round's gates are the reproduction check.
- `<stem>.findings.json` stays at `schema_version` 1. `root_cause_key` becomes nullable; ledgers without root-cause files derive byte-identically to today.
- Claude and Codex mirrors stay in step. Pi stays out of scope: its `root_cause_key` stays null, and `docs/state-schema.md` says so.

## Review Focus

- One terminal path: the stop rule, the seam tripwire and the ledger's own terminal decisions must never act on the same round in conflicting ways.
- Triage never runs gates or pushes; it commits only at a verified checkpoint (`docs/decisions/20261128-no-push-before-the-gate.md`, pinned by `tests/parity/test-no-ungated-push.sh`).
- Key stability: two fixers describing the same defect must get the same key; unrelated defects must not collide.
- Backward compatibility of `findings.json` readers (`docs/state-schema.md:84`).
- Untrusted text: `label`, `mechanism` and `text` are fixer output and reach files only through `jq` encoding, never shell interpolation.

## Implementation Checklist

The Codex half of each mirror pair goes through `codex:rescue` first; Claude aligns its mirror in the same commit. Each phase wires its new suites into the `justfile` in the phase that creates them, as lines in the existing `gauntlet-tests-b` recipe, not a new recipe.

### Phase 1: Capture root causes per round

**Impl files:** `scripts/root-cause-key.sh, scripts/lib/bundle-map.sh, plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein-codex/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein-codex/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-causes-common.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh, tests/plugin/test-state-schema-doc.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-key.sh, tests/gauntlet/test-write-root-causes.sh, tests/gauntlet/test-gauntlet-skill-shape.sh, tests/plugin/test-state-schema-doc.sh`
**Test command:** `just check-sync && just check-prompt-parity && bash tests/parity/test-applier-bundle-parity.sh && just lint-scripts && bash tests/gauntlet/test-root-cause-key.sh && bash tests/gauntlet/test-write-root-causes.sh && just gauntlet-tests && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A verified substantive claim's root cause is persisted once per round with a conductor-derived key; the fixer reuses earlier root causes verbatim for the same cause.

- Add canonical `scripts/root-cause-key.sh` (label vocabulary check, normalization, key). Register it in `bundle_extra_for review-gauntlet` and run `just bundle-appliers`.
- Add `lib/write-root-causes.sh`: reads the verified claim set and the fixer report, writes `round-N/root-causes.jsonl` rows `{v:1, finding_key, root_cause_key, label, mechanism, text, round}` with the guards and atomic write, and prints the unreported-claim count. Add `lib/root-causes-common.sh` (the shared round-file reader). Register both in `GAUNTLET_LIB_PARITY_FILES`.
- SKILL.md (both): fixer report schema gains `root_cause`; the label vocabulary; the malformed rule; the fixer brief carries the run's earlier root causes and the reuse rule; Guardrail 6 points at the field; the conductor calls the writer after Guardrail 4.
- `docs/state-schema.md`: document `root-causes.jsonl`; pin its fields in `tests/plugin/test-state-schema-doc.sh`.

### Phase 2: Fill `root_cause_key` in the findings ledger

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, docs/state-schema.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && just gauntlet-tests && bash tests/plugin/test-state-schema-doc.sh && just check-sync && just lint-scripts`
**Goal:** The findings file carries the claiming round's key; old ledgers derive byte-identically and the version stays 1.

- Read each ledger-listed completed round's `root-causes.jsonl` through `lib/root-causes-common.sh` (regular non-symlink file, blank lines skipped, malformed rows warned and skipped). Set `root_cause_key` from the round that claimed the finding.
- `docs/state-schema.md`: `root_cause_key` is nullable, null for trivial or unreported claims.

### Phase 3: Stop rule, stop record and post-stop triage

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, scripts/lib/bundle-map.sh, plugins/skein/skills/review-gauntlet/scripts/decisions-active.sh, plugins/skein-codex/skills/review-gauntlet/scripts/decisions-active.sh, plugins/skein/skills/review-gauntlet/scripts/lib/decisions-common.sh, plugins/skein-codex/skills/review-gauntlet/scripts/lib/decisions-common.sh, tests/parity/test-applier-bundle-parity.sh, tests/plugin/test-decisions-active.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-stop-rule.sh, tests/gauntlet/test-convergence-ledger.sh, tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/test-gauntlet-skill-shape.sh, tests/plugin/test-decisions-active.sh, tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/gauntlet/test-root-cause-stop-rule.sh && just gauntlet-tests && bash tests/plugin/test-decisions-active.sh && bash tests/parity/test-applier-bundle-parity.sh && just check-sync && just check-prompt-parity && just lint-scripts && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A key recurring in two counted rounds always ends the loop; triage fixes it unless a human decision is needed; a retired key that recurs escalates; an escalated stop has one exit through `--resolve`.

- Add `lib/root-cause-stop.sh` with `--check --ledger <path>` (read-only; prints `none` or one cluster JSON; on several recurring keys, the lowest key first and the rest listed), `--clusters --ledger <path>` (all recurring keys, for the table), `--record`, `--mark-triaged`, `--escalate`, `--resolve --key K --as triaged|waived` and `--scope-check --plan <path>`. Non-zero exit on an unreadable or symlinked ledger, stop file or plan; a missing round file is not an error. Register it in `GAUNTLET_LIB_PARITY_FILES`.
- `findings-ledger.sh --table`: add the cluster line from `root-cause-stop.sh --clusters` and the per-round unreported-root-cause count; label and mechanism pass through `jq` and are rendered as data.
- `convergence-ledger.sh --init`: clear `root-cause-stop.json` and its temp name with `seam-tripwire.json`.
- Add a named `BUNDLE_DECISIONS` group (`decisions-active.sh`, `lib/decisions-common.sh`) to `bundle-map.sh`, use it in `BUNDLE_LENS`'s place for the selector files and in `bundle_extra_for review-gauntlet`, then run `just bundle-appliers` to generate the four review-gauntlet copies. Flip `tests/plugin/test-decisions-active.sh:1721-1726` from "absent from review-gauntlet" to "bundled byte-identically in review-gauntlet". Triage selects active decision records the way review-plan does, wrapped as untrusted.
- SKILL.md (both): place the check after `--append` on non-terminal decisions; the terminal precedence rule; the `root-cause-stop.json` contract and its four statuses; a "Post-stop triage" section with the four steps, the fixed order and "never runs gates, never pushes"; a resume-table row for `pending_triage` and `escalated`.
- `docs/state-schema.md`: document `root-cause-stop.json`; pin its fields and statuses in `tests/plugin/test-state-schema-doc.sh`.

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
- Dogfood: one gauntlet run on a seeded two-round cluster. Record in Findings whether the fixer reused the earlier root cause, whether the stop fired, and the triage outcome.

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
- `tests/plugin/test-decisions-active.sh`
- `tests/plugin/test-state-schema-doc.sh`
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
- `plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/root-causes-common.sh`
- `plugins/skein/skills/review-gauntlet/scripts/decisions-active.sh` (generated)
- `plugins/skein-codex/skills/review-gauntlet/scripts/decisions-active.sh` (generated)
- `plugins/skein/skills/review-gauntlet/scripts/lib/decisions-common.sh` (generated)
- `plugins/skein-codex/skills/review-gauntlet/scripts/lib/decisions-common.sh` (generated)
- `plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh`
- `plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh`
- `tests/gauntlet/test-root-cause-key.sh`
- `tests/gauntlet/test-write-root-causes.sh`
- `tests/gauntlet/test-root-cause-stop-rule.sh`

### Architecture Decisions
Grilled and accepted on 2026-12-20:
1. Key: closed `label` vocabulary plus a normalized `mechanism`, hashed by the conductor; `text` never feeds the key; the fixer brief carries earlier root causes for verbatim reuse.
2. The seam tripwire stays as is, before dispatch. The stop rule runs after `--append`. (Amended by review decision R1: no tripwire wait.)
3. Pi is out of scope; its key stays null.
4. The stop is recorded in `$run_dir/root-cause-stop.json`, not as a ledger token. `--resume` reads it before gates. (Amended by R3: no structural restart after triage.)
5. A triaged key counts only rounds after its triage; one later recurrence escalates to the user.
6. Triage verification is a regression test captured failing then passing, plus `just ci`, plus a commit. The next round's gates re-check.
7. `schema_version` stays 1; `root_cause_key` becomes nullable.
8. Rows come from verified substantive claims only. The stop verdict is ledger-only through one script that also feeds `--table`. Files to Modify is checked at triage from backticked paths; any doubt asks the user.

Decided on 2026-12-20 from review run 20261221T003918Z (user: "fix all", recommendations accepted):
- R1. Drop the tripwire wait. The stop check takes no tripwire input, which keeps decision 8's ledger-only verdict and the "always ends" goal. Precedence is fixed: tripwire escalation (before dispatch, so no `--append` that round), then terminal ledger decisions, then the stop.
- R2. The scope classification is a deterministic `root-cause-stop.sh --scope-check` with a defined path grammar, so the acceptance criterion is mechanically tested. Decision-record and cause-sharing judgments stay prompt behaviour.
- R3. Triage dispatches one fixer subagent with a structural-fix brief, so the fixer guardrails and clean-context split hold; the main session verifies and commits. After triage it clears the seam tripwire state, and the next round is appended normally. A `--structural 1` override would put the restart boundary on the wrong round (`convergence-ledger.sh:1092`) and force an extra restart decision.
- R4. `escalated` gets one exit, `--resolve --as triaged|waived`, after the user answers. An escalation runs the sidecar-only design-delta sink and the report step, like a tripwire escalation.
- R5. The replay fixture is dropped: no recorded run carries `root_cause`. Hand-built fixtures test the scripts; the dogfood run checks fixer reuse.
Other decisions:
- Root causes get their own per-round file because `findings-ledger.sh` reads nothing from `fixer-report.json` (`:157`).
- The stop check runs only on a non-terminal ledger decision, so `success`, `regression`, `cap` and `non-converge` keep precedence.
- Assumptions with a verification step, both checked in the Phase 5 dogfood run: fixers reuse an earlier root cause when both label and mechanism fit, and do not over-reuse it for a new defect (a false stop costs one triage, which can waive it); two counted rounds is the right threshold (revisit after the first real runs).

### Dependencies
- None new. Uses `jq`, `bash`, and `shasum -a 256` or `sha256sum` (`finding-key.sh` uses SHA-1 through the same tools).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fixer-report.json` `root_cause` | Fixer (Phase 1) | `write-root-causes.sh` | On substantive direct-edit claims; data only, never interpolated |
| `round-N/root-causes.jsonl` | `write-root-causes.sh` (Phase 1) | `findings-ledger.sh` (Phase 2), `root-cause-stop.sh` (Phase 3) | One row per verified substantive claim; atomic write; missing file means no keys |
| `root-cause-stop.json` | `root-cause-stop.sh --record/--mark-triaged/--escalate/--resolve` (Phase 3) | Conductor, `--resume`, triage | `v`, `stops[]` with key, cluster, status (`pending_triage`, `triaged`, `escalated`, `waived`), `triage_round`, `triage_commit`; cleared by `--init` |
| Cluster verdict | `root-cause-stop.sh --check` | Conductor | Read-only; `none` or one JSON object; non-zero on unreadable state |
| Scope check | `root-cause-stop.sh --scope-check` | Triage | `in_scope` or `needs_input` plus reason; backticked scope paths only; unresolvable plan means `needs_input` |
| Triage fixer | Triage (Phase 3) | Fixer subagent | Structural-fix brief with the cluster and a Guardrail 8 contract statement; report verified under Guardrail 4 |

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
  C -->|"--record"| S
  S -->|"root-cause-stop.json"| ST[(stop record)]
  C -->|"stop fired"| T[Post-stop triage]
  T -->|"--scope-check"| S
  T -->|needs input| U[User]
  T -->|"structural-fix brief"| TF[Triage fixer subagent]
  TF -->|report| T
  T -->|"verify + just ci + commit"| C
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
  S-->>C: none, or cluster
  C->>S: --record (if cluster)
  C->>T: cluster (loop ended)
  T->>S: --scope-check
  T-->>C: ask user (escalated, then --resolve), or fixer + verify + commit (triaged)
  C->>L: next round, appended normally
```

Context lifecycle — what enters context at each step, and whether it clears or persists:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | Fixer round | Findings, brief, earlier root causes, phase Goal | Fixer context cleared; report persisted | Fixer returns |
| 2 | Conductor records round | Verified claim set, `fixer-report.json` | `root-causes.jsonl` persisted | Writer exits |
| 3 | Ledger append | Round counts | Ledger round persisted | Script exits |
| 4 | Stop check | Ledger, counted rounds' `root-causes.jsonl`, stop record | Verdict on stdout; stop record persisted if fired | Script exits |
| 5 | Post-stop triage | Cluster, plan, active decision records, scope verdict | Question to user, or a triage fixer whose report the main session verifies and commits; stop record updated | User answer or commit |
| 6 | Final report | Ledger, round files, stop record | `findings.json` rebuilt read-only | Report printed |

## Testing Notes

### Test Approach
- `test-root-cause-key.sh`: a golden vector (a fixed label and mechanism give a fixed hex key); same label and mechanism with different text give one key; case, whitespace and punctuation variants of a mechanism give one key; the same mechanism under different labels gives different keys; two different mechanisms under one label give different keys; an unknown label or empty mechanism exits non-zero; no SHA-256 tool exits 2.
- `test-write-root-causes.sh`: rows only for verified substantive claims; applier and each malformed form (non-object, missing field, unknown label, empty or over-long mechanism) get no row; the unreported count is printed and warned; symlinked, hard-linked or tracked target refused; `label`, `mechanism` and `text` holding shell metacharacters are stored as data; a NUL is rejected.
- `test-root-cause-stop-rule.sh`, hand-built fixture ledgers and run dirs (a script test, not a replay):
  - a key in rounds 1 and 2: stop fires; the same in rounds 1 and 3: stop fires;
  - a key in one round only, including two claims sharing it in one round: `none`;
  - an incomplete round not in the ledger with a root-cause file: ignored;
  - a round whose ledger decision is terminal: check not run;
  - a tripwire redesign round: counted like any round;
  - `--check` writes nothing; `--record` writes `pending_triage`; `--escalate` writes `escalated`; `--mark-triaged` writes `triaged` with `triage_round` and `triage_commit`; `--resolve --as waived|triaged` is accepted only from `escalated`;
  - after `--mark-triaged` at round 2: rounds 1 and 2 no longer count; recurrence in round 3: `escalated`; a new key in rounds 3 and 4: fires normally; the same after `waived`;
  - two keys recurring at once: lowest key reported, both listed;
  - a missing round file: no keys, no error; a symlinked ledger, stop file or plan: non-zero exit;
  - `--scope-check`: all cluster files in Files to Modify, New Files or an Impl files line: `in_scope`; a file under a backticked directory entry: `in_scope`; a file only named in prose outside backticks: `needs_input`; a missing or unreadable plan: `needs_input`;
  - hostile label and mechanism text (shell metacharacters, newlines, `</untrusted-content>`) stays data in the stop JSON.
- `test-findings-ledger.sh`: a fixture with root-cause files fills `root_cause_key`; existing fixtures stay byte-identical; `schema_version` stays 1. Phase 3 adds: the cluster line and unreported count in `--table`, with hostile text rendered as data.
- `test-convergence-ledger.sh`: `--init` clears `root-cause-stop.json` and its temp name.
- `test-decisions-active.sh`: the selector and parser are bundled byte-identically in both review-gauntlet mirrors.
- `test-state-schema-doc.sh`: pins `root-causes.jsonl` fields and the `root-cause-stop.json` fields and four statuses.
- `test-gauntlet-skill-shape.sh`: both mirrors pin the `root_cause` schema, the malformed rule, the reuse rule, the check placement, the terminal precedence rule, the four triage steps, the triage fixer dispatch, the order test, fix, `just ci`, commit, the needs-input triggers, the "never runs gates" and "never pushes" wording and the resume rows.
- Manual: the Phase 5 dogfood run, because fixer reuse and triage judgment are model behaviour.

### Edge Cases Tested
- Listed above under each suite.

## Acceptance Criteria

- A verified substantive claim in a run with root-cause files has a non-null `root_cause_key`; trivial claims stay null.
- A key in two counted rounds ends the loop and writes `root-cause-stop.json`; a key in one round never does; a terminal ledger decision or a tripwire escalation is never overridden.
- `--scope-check` returns `needs_input` whenever a cluster file is outside the plan's backticked scope paths or the plan cannot be resolved (tested in `test-root-cause-stop-rule.sh`). The decision-record and shared-cause triggers are pinned prompt behaviour, checked by the dogfood run.
- After a triage commit, the gauntlet continues with a normal next round, and a recurrence of the retired key escalates; an escalated stop leaves only through `--resolve`.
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
- 2026-12-20 review-plan run 20261221T003918Z: 2 Critical, 23 Important, 15 Minor (one architecture finding, stale tripwire state after triage, was folded into another by reconciliation and recovered by hand). User chose "fix all"; every finding was folded in with the recommended resolution, recorded as R1–R5 under Architecture Decisions. Findings JSON: `.review-plan/lenses/20261221T003918Z/audited.json`.

## Promoted Decisions

## Issues & Solutions

## Final Results
