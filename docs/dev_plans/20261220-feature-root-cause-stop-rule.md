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

- The 2026-12-04 `/insights` report recorded gauntlets that ran six or more rounds and circled one root cause until the user stepped in (the ModelSource refactor). The report proposed a findings ledger and a root-cause stop rule. 0.17.0 shipped the ledger (`docs/dev_plans/20261212-feature-ledger-state-schema.md`) and left the stop rule out of scope. Assumption: the report is not in the repo and no run directory from that incident survives, and no recorded run carries `root_cause` until Phase 1 ships. So the claim that the loop crossed files (the gap the seam tripwire misses) stays an unverified premise until a real run shows it; the Phase 5 dogfood run checks only the mechanics it seeds.
- `root_cause_key` exists in every findings record but is always null: `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh:342` writes `root_cause_key: null`; `docs/state-schema.md:127` documents "Always null. Reserved so the record shape stays stable."; the Pi writer `plugins/skein-pi/lib/pi_findings.py:127` writes `None`.
- Guardrail 6 (`plugins/skein/skills/review-gauntlet/SKILL.md:819-823`, Codex `:1013-1017`) requires the fixer to state a one-line root cause for each substantive direct-edit finding, in prose only. The fixer report (`SKILL.md:793`) is `{claimed, quarantined, design_deltas}` with findings shaped `{file, line, category, summary}`; nothing persists the root cause.
- The ledger's claimed set comes from `scripts/claimed-findings.sh`, which merges the applier manifest and the fixer report (`SKILL.md:985`); Guardrail 4 then drops unverified Guardrail 8 claims (`SKILL.md:809`). Applier-owned trivial claims carry no fixer root cause.
- `findings-ledger.sh:157` takes nothing from `fixer-report.json` by design; an unusable report only earns a warning.
- The seam tripwire (`SKILL.md:733-788`, Codex `:917-~980`) keys on `file` plus `function_or_contract`, runs before fixer dispatch, dispatches one contract-level redesign, and on a second move sinks design deltas to the sidecar and escalates. It records state in `$run_dir/seam-tripwire.json` and adds no ledger token (`SKILL.md:276`). It misses a root cause that recurs across different files or functions.
- A convergence-ledger terminal token makes `--resume` return at exit 5 (`SKILL.md:706`); continuing from there would need `--fresh`, which discards round history. `exit 0 + restart` already means "the prior round landed a structural fix" (`--structural`, parsed at `lib/convergence-ledger.sh:314`). Its non-convergence epoch starts after the last round with a structural tally (`:1098-1100`), so a fix landed outside a round is invisible to it.
- The gauntlet reads no plan Files to Modify today. `scripts/lib/auto-fix-common.sh:389` lists that heading only as a forbidden auto-fix section for review-plan.
- Review-gauntlet's bundle (`scripts/lib/bundle-map.sh:176-179`) carries `finding-key.sh`, `claimed-findings.sh` and the report group, but not the decision-record selector (`decisions-active.sh`, `lib/decisions-common.sh` are only in `BUNDLE_LENS`, `:44`).
- Decisions grilled on 2026-12-20 (all eight accepted) are recorded under Architecture Decisions. They supersede the 2026-12-07 grill decision 2 (auto-apply inside Files to Modify): the stop rule always ends the loop, and the fix happens in post-stop triage. Decision 5 (additive schema) stands.

## Requirements

**Capture**
- The fixer reports `root_cause: {label, mechanism, text}` on each substantive direct-edit claim (Guardrail 6's scope). `label` is from the closed vocabulary below; `mechanism` is a short phrase naming the component or contract at fault; `text` is free and never feeds the key. The fixer brief lists the run's earlier root causes (`root_cause_key`, `label`, `mechanism`) inside the existing `<untrusted-content>` wrapper. The fixer reuses one verbatim only when both its label and its mechanism fit the new defect; otherwise it states a new one.
- Label vocabulary, exact and case-sensitive: `validation-gap`, `contract-mismatch`, `state-machine`, `encoding`, `ordering`, `path-safety`, `parity-drift`, `error-handling`, `spec-prose`, `test-gap`, `other`. `scripts/root-cause-key.sh` holds the canonical list; both SKILL.md mirrors repeat it, and a test keeps the three lists equal.
- A `root_cause` is malformed when it is not an object, a field is missing or not a string, `label` is not exactly a vocabulary entry, `mechanism` is longer than 120 bytes or empty after normalization, or any field holds a NUL.
- The conductor derives `root_cause_key = sha256(label + "\0" + normalized mechanism)` through canonical `scripts/root-cause-key.sh`; the fixer never computes keys, and a key the fixer supplies is ignored. Normalization runs under `LC_ALL=C` on bytes: ASCII `A-Z` lowercased, every byte outside `[a-z0-9]` replaced by a space, space runs collapsed, the result trimmed. A mechanism with only non-ASCII text normalizes to empty and is malformed. The script uses `shasum -a 256` or `sha256sum` (same output) and exits 2 when neither exists.
- `lib/write-root-causes.sh` writes `round-N/root-causes.jsonl` after Guardrail 4. Its inputs are the round's `fixer-report.json`, `claimed-keys.txt` (Guardrail 4 already removed unverified Guardrail 8 claims from it, `SKILL.md:809`) and the applier manifest. A row is written for a fixer-report `claimed` entry whose `finding-key.sh` key is in `claimed-keys.txt`, is not an applier-applied entry, and carries a well-formed `root_cause`. Writes use `gauntlet_state_path_writable` and `gauntlet_assert_no_symlink` (`lib/state-path-guard.sh`) on the file and its temp `.root-causes.tmp`, noclobber temp creation, and a recheck before rename.
- The writer prints the count of verified substantive claims without a usable `root_cause` and warns when it is non-zero; the conductor repeats the count in the round's status line. The count is not persisted and `--table` does not show it.
- `findings-ledger.sh` and `root-cause-stop.sh` read round files through one shared reader, `lib/root-causes-common.sh` (regular non-symlink file, blank lines skipped, malformed rows warned and skipped), so their skip rules cannot drift. A missing round file means no keys for that round and is not an error.
- `findings-ledger.sh` sets a finding's `root_cause_key` from the `root-causes.jsonl` of its `round_claimed` round, null when that round has no row for it. It still reads nothing from `fixer-report.json`.

**Stop rule**
- After `convergence-ledger.sh --append`, the conductor runs `lib/root-cause-stop.sh --check --ledger <path>`. `--check` itself calls `convergence-ledger.sh --last-decision` and prints `none` when the decision is terminal (exit 5). Otherwise it fires when one non-retired key has claims in two different counted rounds, or a retired key has a claim in one round after its `triage_round`. Counted rounds are listed from the ledger, never by globbing. It reads only the ledger, round files and the stop record; it has no tripwire input and no wait rule.
- Terminal precedence, one path per round: a seam-tripwire escalation happens before dispatch, so that round gets no ledger row and its round file is never counted; a terminal ledger decision makes `--check` print `none`; only then can the stop fire.
- `--check` is read-only and prints `none` or one cluster JSON (on several firing keys, the lowest key, with the rest listed). The conductor then calls `--record`, which writes `pending_triage`, or `escalated` when the key is retired (no second automatic triage). A fired stop is recorded in `$run_dir/root-cause-stop.json` (`v: 1`), not as a ledger token.
- Every write to `root-cause-stop.json` uses `gauntlet_state_path_writable` on the record and its temp `.root-cause-stop.tmp`, noclobber temp creation, and a recheck before rename. `convergence-ledger.sh --init` clears both, and `round_dir_is_runtime_owned` accepts `root-causes.jsonl`, `.root-causes.tmp`, `triage-report.json` and `.triage-report.tmp` (Phase 1 adds the first two, Phase 3 the rest).
- Statuses and the only allowed transitions (every other mutator/status pair exits non-zero and leaves the file unchanged; `--record` on a key with an open `pending_triage` or `escalated` stop is refused):

  | From | Mutator | To |
  |------|---------|----|
  | no open stop for K | `--record` (K not retired) | `pending_triage` |
  | no open stop for K | `--record` (K retired) | `escalated` |
  | `pending_triage` | `--begin-triage --start-oid O` | `pending_triage` with `triage_start_oid` |
  | `pending_triage` | `--escalate` | `escalated` |
  | `pending_triage` | `--mark-triaged --commit C` | `triaged` |
  | `escalated` | `--resolve --as triaged --commit C` | `triaged` |
  | `escalated` | `--resolve --as waived` | `waived` |

  `triaged` and `waived` retire the key and record `triage_round` (the stop round). `waived` is the only exit with no commit.
- `--resume` reads the stop record before any gate runs. `pending_triage` resumes triage (see the crash rule in step 4); `escalated` reports and waits for the user. With no open stop and a non-terminal last decision, `--resume` reruns `--check` (and `--record` if it fires) before any gate, closing the window where `--check` fired but `--record` never ran.

**Post-stop triage**, in the main session as orchestrator:
  1. Read the cluster: key, label, mechanism, rounds, findings, files.
  2. Classify with `root-cause-stop.sh --scope-check --key K --plan <path>`, which prints `in_scope` or `needs_input` with a reason and exits 0. It errors when K is not a `pending_triage` stop. It returns `needs_input` when a cluster file is null, empty, absolute, holds a `..` component, or is not among the plan's scope paths, and when the plan is missing, unreadable, symlinked or unresolvable. Scope paths are the backticked tokens in Files to Modify and New Files to Create bullets and the comma-split backticked list of each `**Impl files:**` line; a token ending in `/` matches as a directory prefix; text outside backticks is ignored. Triage treats any non-zero exit as `needs_input`. The main session also returns `needs_input` when the proposed structural fix contradicts an Architecture Decision or an active decision record, when the cluster's findings do not share one cause (the user may waive it), or when no executable test can fail before the fix (a prose or model-behaviour cluster). These three are prompt behaviour.
  3. Needs input: `--escalate`, run the design-delta sink with `design_delta_sidecar_only=true` and the terminal report step when `--report` was passed, the same as a tripwire escalation, then show the cluster and a recommended structural fix and ask the user. If the user approves a fix, run step 4's fixer flow and close with `--resolve --as triaged --commit C`; if the user waives, `--resolve --as waived`; otherwise stop. In an unattended run (conduct's auto-chain), an escalation is a terminal handback.
  4. No input needed:
     - If the stop round's fixer brief was a seam-tripwire redesign (`seam-tripwire.json` shows `redesign_dispatched` on a seam whose file is a cluster file) and Guardrail 4 verified its Guardrail 8 evidence, that redesign is the structural fix: `--mark-triaged --commit <stop round's fixer commit>`, no fixer dispatch, and `seam-tripwire.json` is left as is so a further move on that seam still escalates.
     - Otherwise, `--begin-triage --start-oid <HEAD>`, then dispatch one fixer subagent with a structural-fix brief: the cluster inside the `<untrusted-content>` wrapper and a Guardrail 8 contract statement. Guardrails 3, 4, 5 and 8 apply as in any round. The fails-before evidence is the Guardrail 8 mutation check (revert the fix, the new test fails, restore it), reported by the fixer and checked by the main session under Guardrail 4; a report missing it gets one follow-up fixer, then escalates. The main session reruns the new test (it must pass), runs `just ci`, commits, calls `--mark-triaged --commit C`, and rewrites `seam-tripwire.json` with `seams: []` through the existing guarded atomic write. The triage fixer's report is persisted as `round-N/triage-report.json` (N is the stop round) under the same guards; the design-delta sink collects its `design_deltas` with that round's fixer report. Its claims are not added to the ledger: the next round's gates re-check the fix, and a recurrence of the retired key escalates.
     - Crash rule: on `--resume` of a `pending_triage` stop with `triage_start_oid` set, a clean tree whose HEAD has advanced past it means the triage commit landed; the main session reruns the test and `just ci`, then calls `--mark-triaged` with HEAD and dispatches no second fixer. A dirty tree escalates.
  5. After `triaged`, `convergence-ledger.sh --mark-epoch` starts a new non-convergence epoch at the next round without forcing a restart, and the next round runs as a full pass; it is appended normally, with no `--structural` override.
  Order is fixed: test, fix, `just ci`, commit. Triage never runs gates and never pushes; its wording never contains a literal push command. The next round's gates are the reproduction check.

**Compatibility and scope**
- `<stem>.findings.json` stays at `schema_version` 1. `root_cause_key` becomes nullable; ledgers without root-cause files derive byte-identically to today. The convergence ledger gains an optional top-level `epoch_floor` (absent means today's epoch rule) and stays at schema 2.
- Conduct's auto-chain hands back an escalated or unresolved stop as `awaiting_user`, the same as its existing design-conflict halt (`conduct/SKILL.md:404`); both conduct mirrors name it.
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

**Impl files:** `scripts/root-cause-key.sh, scripts/lib/bundle-map.sh, plugins/skein/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein-codex/skills/review-gauntlet/scripts/root-cause-key.sh, plugins/skein/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein-codex/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-causes-common.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh, tests/plugin/test-state-schema-doc.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-key.sh, tests/gauntlet/test-write-root-causes.sh, tests/gauntlet/test-convergence-ledger.sh, tests/gauntlet/test-gauntlet-skill-shape.sh, tests/plugin/test-state-schema-doc.sh`
**Test command:** `just check-sync && just check-prompt-parity && bash tests/parity/test-applier-bundle-parity.sh && just lint-scripts && bash tests/gauntlet/test-root-cause-key.sh && bash tests/gauntlet/test-write-root-causes.sh && bash tests/gauntlet/test-convergence-ledger.sh && just gauntlet-tests && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A verified substantive claim's root cause is persisted once per round with a conductor-derived key; the fixer reuses earlier root causes verbatim for the same cause.

- Add canonical `scripts/root-cause-key.sh` (vocabulary, `LC_ALL=C` normalization, key). Register it in `bundle_extra_for review-gauntlet` and run `just bundle-appliers`.
- Add `lib/write-root-causes.sh`: reads `fixer-report.json`, `claimed-keys.txt` and the applier manifest, writes `round-N/root-causes.jsonl` rows `{v:1, finding_key, root_cause_key, label, mechanism, text, round}` with the guards and atomic write, and prints the unreported-claim count. Add `lib/root-causes-common.sh` (the shared round-file reader). Register both in `GAUNTLET_LIB_PARITY_FILES`.
- `convergence-ledger.sh` (both): add `root-causes.jsonl` and `.root-causes.tmp` to `round_dir_is_runtime_owned` (`:734-752`), so `--prepare-round` and `--init` accept a round dir that holds them.
- SKILL.md (both): fixer report schema gains `root_cause`; the label vocabulary; the malformed rule; the fixer brief carries the run's earlier root causes, wrapped as untrusted, and the reuse rule; Guardrail 6 points at the field; the conductor calls the writer after Guardrail 4 and shows the unreported count. Name `lib/write-root-causes.sh` and `lib/root-causes-common.sh` in both mirrors, which check R7-G7a (`test-gauntlet-skill-shape.sh:2270`) requires for every `GAUNTLET_LIB_PARITY_FILES` entry.
- `docs/state-schema.md`: document `root-causes.jsonl`; pin its fields in `tests/plugin/test-state-schema-doc.sh`.

### Phase 2: Fill `root_cause_key` in the findings ledger

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, docs/state-schema.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && just gauntlet-tests && bash tests/plugin/test-state-schema-doc.sh && just check-sync && just lint-scripts`
**Goal:** The findings file carries the claiming round's key; old ledgers derive byte-identically and the version stays 1.

- Read each ledger-listed completed round's `root-causes.jsonl` through `lib/root-causes-common.sh`. Set `root_cause_key` from the `round_claimed` round's row, null when that round has none.
- `docs/state-schema.md`: `root_cause_key` is nullable, null for trivial or unreported claims.

### Phase 3: Stop rule, stop record and post-stop triage

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, scripts/lib/bundle-map.sh, plugins/skein/skills/review-gauntlet/scripts/decisions-active.sh, plugins/skein-codex/skills/review-gauntlet/scripts/decisions-active.sh, plugins/skein/skills/review-gauntlet/scripts/lib/decisions-common.sh, plugins/skein-codex/skills/review-gauntlet/scripts/lib/decisions-common.sh, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md, tests/parity/test-applier-bundle-parity.sh, tests/plugin/test-decisions-active.sh, docs/state-schema.md, justfile`
**Test files:** `tests/gauntlet/test-root-cause-stop-rule.sh, tests/gauntlet/test-convergence-ledger.sh, tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/test-gauntlet-skill-shape.sh, tests/plugin/test-decisions-active.sh, tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/gauntlet/test-root-cause-stop-rule.sh && just gauntlet-tests && bash tests/plugin/test-decisions-active.sh && bash tests/parity/test-applier-bundle-parity.sh && bash tests/parity/test-no-ungated-push.sh && just check-sync && just check-prompt-parity && just lint-scripts && just pytest-tests && bash tests/plugin/test-state-schema-doc.sh`
**Goal:** A key recurring in two counted rounds always ends the loop; triage fixes it unless a human decision is needed; a retired key that recurs escalates; an escalated stop has one exit through `--resolve`.

- Add `lib/root-cause-stop.sh` with `--check --ledger <path>` (read-only; calls `convergence-ledger.sh --last-decision` and prints `none` on a terminal decision; otherwise `none` or one cluster JSON, lowest key first with the rest listed), `--clusters --ledger <path>` (all firing keys, for the table), the mutators in the transition table (`--record`, `--begin-triage`, `--escalate`, `--mark-triaged`, `--resolve`) and `--scope-check --key K --plan <path>`. Non-zero exit on an unreadable or symlinked ledger or stop file, a refused transition, or a `--scope-check` key that is not `pending_triage`; plan problems are a `needs_input` verdict, not an exit. Register it in `GAUNTLET_LIB_PARITY_FILES` and name it in both SKILL.md mirrors (R7-G7a).
- `findings-ledger.sh --table`: add the cluster line from `root-cause-stop.sh --clusters`; label and mechanism pass through `jq` and are rendered as data.
- `convergence-ledger.sh` (both): `--init` clears `root-cause-stop.json` and `.root-cause-stop.tmp` with `seam-tripwire.json`; `round_dir_is_runtime_owned` accepts `triage-report.json` and `.triage-report.tmp`; add `--mark-epoch --ledger <path>`, which sets top-level `epoch_floor` to the next round's index, and make the non-convergence epoch start at the later of the last structural round + 1 and `epoch_floor`. A ledger without `epoch_floor` decides exactly as today.
- Add a named `BUNDLE_DECISIONS` group (`decisions-active.sh`, `lib/decisions-common.sh`) to `bundle-map.sh`, use it in `BUNDLE_LENS`'s place for the selector files and in `bundle_extra_for review-gauntlet`, then run `just bundle-appliers` to generate the four review-gauntlet copies. In `tests/plugin/test-decisions-active.sh:1710-1726`, the review-gauntlet check becomes "bundled byte-identically" for `skein` and `skein-codex` and stays "absent" for `skein-pi`; update the shipping comment at `:1707-1709` to match. Triage selects active decision records the way review-plan does, wrapped as untrusted.
- SKILL.md (both): the check after `--append`; the terminal precedence rule; the `root-cause-stop.json` contract, its four statuses and transition table; a "Post-stop triage" section with the five steps, the redesign-as-fix rule, the mutation-check evidence, the crash rule, the fixed order and "never runs gates, never pushes" with no literal push command; the sink collecting `triage-report.json`; resume-table rows for `pending_triage`, `escalated`, `triaged` (next round is a full pass) and the no-stop `--check` rerun.
- conduct SKILL.md (both): the auto-chain handback list (`:404`) names an escalated or unresolved root-cause stop.
- `docs/state-schema.md`: document `root-cause-stop.json`, `triage-report.json` and the ledger's `epoch_floor`; pin their fields and statuses in `tests/plugin/test-state-schema-doc.sh`.

### Phase 4: Pi stays null (docs only)

**Impl files:** `docs/state-schema.md, tests/plugin/test-state-schema-doc.sh`
**Test files:** `tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/plugin/test-state-schema-doc.sh`

- State in the Pi section that `root_cause_key` stays null and the stop rule is Claude/Codex only, pending a follow-up plan. Pin that sentence in `test-state-schema-doc.sh`.

### Phase 5: Dogfood on the installed branch (operator-run)

No conduct slots: conduct hands back here. Reinstall both harness plugins from this branch, restart the `claude` process (the skill cache is process-scoped), and confirm the loaded review-gauntlet SKILL.md names `root-cause-stop.sh`. Then run the gauntlet on a seeded scratch branch: a fixture plan plus planted defects committed so each case below appears in the stated rounds. Record each case's expected and actual outcome in Findings, and fix any defect found before Phase 6.
- (a) One cause in two rounds, files in the plan's scope: the fixer reuses the earlier root cause, the stop fires, triage commits a fix with mutation evidence, and the next round is a full pass.
- (b) A distinct defect in the same file in round 2: the fixer states a new root cause (no over-reuse) and no stop fires for it.
- (c) A recurring cause whose obvious fix contradicts an active decision record: `needs_input`, escalated.
- (d) A recurring key whose findings have unrelated causes: `needs_input`, offered for waiver.
The cross-file premise in Context stays unverified; this run proves only the seeded mechanics.

### Phase 6: Docs, changelog and full gate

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
- `plugins/skein/skills/conduct/SKILL.md`
- `plugins/skein-codex/skills/conduct/SKILL.md`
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
Decided on 2026-12-21 from review run 20261221T064330Z (user: "fix all and keep it all in one place", recommendations accepted; automatic triage stays in this plan):
- R6. The fails-before evidence is the Guardrail 8 mutation check, reported by the fixer and checked by the main session under Guardrail 4; the main session reruns the test after the fix. A cluster with no executable failing test is `needs_input`.
- R7. When the stop round's fixer ran a tripwire redesign on a cluster file with verified Guardrail 8 evidence, that redesign is the structural fix: no second fixer, and the seam state is kept so the tripwire's next escalation still works. This satisfies decision 6, because the redesign carries the same evidence.
- R8. `--resolve --as triaged` requires a commit from the step-4 flow; `waived` is the only commit-free exit. A retired key's recurrence is recorded directly as `escalated`.
- R9. Triage adds a ledger-visible epoch boundary (`--mark-epoch`, `epoch_floor`) without a restart, and the post-triage round is a full pass, so the non-convergence streak does not run across the fix.
- R10. Triage claims stay out of the ledger; the next round's gates and the retired-key escalation cover regression. The triage report is persisted and its design deltas reach the sink.
- R11. The unreported-root-cause count is shown per round, not persisted; `--table` shows only clusters.
- R12. Crash windows close through `--begin-triage` (records the start OID) and a `--check` rerun on resume.
Other decisions:
- Root causes get their own per-round file because `findings-ledger.sh` reads nothing from `fixer-report.json` (`:157`).
- The stop check runs only on a non-terminal ledger decision, so `success`, `regression`, `cap` and `non-converge` keep precedence.
- Assumptions checked by the Phase 5 dogfood run (cases a and b): fixers reuse an earlier root cause when both label and mechanism fit, and do not over-reuse it for a distinct defect (a false stop costs one triage, which can waive it). Unverified until real runs: two counted rounds is the right threshold, and loops cross files.

### Dependencies
- None new. Uses `jq`, `bash`, and `shasum -a 256` or `sha256sum` (`finding-key.sh` uses SHA-1 through the same tools).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fixer-report.json` `root_cause` | Fixer (Phase 1) | `write-root-causes.sh` | On substantive direct-edit claims; data only, never interpolated |
| `round-N/root-causes.jsonl` | `write-root-causes.sh` (Phase 1) | `findings-ledger.sh` (Phase 2), `root-cause-stop.sh` (Phase 3) | One row per verified substantive claim with a usable `root_cause`; atomic write; missing file means no keys; accepted by `round_dir_is_runtime_owned` |
| `root-cause-stop.json` | `root-cause-stop.sh` mutators (Phase 3) | Conductor, `--resume`, triage | `v`, `stops[]` with key, cluster, status (`pending_triage`, `triaged`, `escalated`, `waived`), `triage_start_oid`, `triage_round`, `triage_commit`; transition table only; guarded atomic write; cleared by `--init` |
| Cluster verdict | `root-cause-stop.sh --check` | Conductor, `--resume` | Read-only; `none` on a terminal decision; else `none` or one JSON object; non-zero on unreadable state |
| Scope check | `root-cause-stop.sh --scope-check --key K` | Triage | Exit 0 with `in_scope` or `needs_input` plus reason; backticked scope paths only; plan problems and unsafe cluster paths mean `needs_input`; non-zero exit is treated as `needs_input` |
| Triage fixer | Triage (Phase 3) | Fixer subagent | Structural-fix brief with the cluster (untrusted-wrapped) and a Guardrail 8 contract statement; mutation evidence checked under Guardrail 4 |
| `round-N/triage-report.json` | Triage (Phase 3) | Design-delta sink | The triage fixer's report; guarded atomic write; `design_deltas` collected with that round's fixer report |
| Ledger `epoch_floor` | `convergence-ledger.sh --mark-epoch` (Phase 3) | Non-convergence decision | Optional; absent means today's epoch rule |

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
  S -->|"--last-decision"| CL
  C -->|"stop fired"| T[Post-stop triage]
  R["--resume"] -->|"reads stop record, reruns --check"| S
  T -->|"--scope-check --key"| S
  S -->|"reads plan scope paths"| P[(plan)]
  T -->|"selects"| D[decisions-active.sh]
  T -->|"needs input: --escalate"| S
  T -->|"sidecar-only sink + report"| DS[Design-delta sink]
  T -->|ask| U[User]
  U -->|"answer: --resolve"| S
  T -->|"--begin-triage"| S
  T -->|"structural-fix brief"| TF[Triage fixer subagent]
  TF -->|"triage-report.json"| T
  T -->|"verify + just ci + commit, --mark-triaged"| S
  T -->|"seams: []"| TW[(seam-tripwire.json)]
  T -->|"--mark-epoch"| CL
  DS -->|"reads triage-report.json"| RC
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
  C->>S: --check
  S->>L: --last-decision
  S-->>C: none (terminal or no recurrence), or cluster
  C->>S: --record (pending_triage, or escalated if retired)
  C->>T: cluster (loop ended)
  T->>S: --scope-check --key K
  alt needs input
    T->>S: --escalate
    T-->>C: ask user, then --resolve (triaged needs a commit)
  else redesign round is the fix
    T->>S: --mark-triaged (stop round's commit)
  else in scope
    T->>S: --begin-triage (start OID)
    T->>T: triage fixer, mutation evidence, rerun test, just ci, commit
    T->>S: --mark-triaged (commit)
    T->>T: seam-tripwire.json seams: []
  end
  T->>L: --mark-epoch
  C->>L: next round, full pass, appended normally
  Note over C,S: --resume reads the stop record first; with no open stop it reruns --check
```

Context lifecycle — what enters context at each step, and whether it clears or persists:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | Fixer round | Findings, brief, earlier root causes, phase Goal | Fixer context cleared; report persisted | Fixer returns |
| 2 | Conductor records round | Verified claim set, `fixer-report.json` | `root-causes.jsonl` persisted | Writer exits |
| 3 | Ledger append | Round counts | Ledger round persisted | Script exits |
| 4 | Stop check | Ledger, counted rounds' `root-causes.jsonl`, stop record | Verdict on stdout; stop record persisted if fired | Script exits |
| 5 | Post-stop triage | Cluster (untrusted-wrapped), plan, active decision records, scope verdict, `seam-tripwire.json` | Question to user, or a triage fixer whose report is persisted as `triage-report.json`, verified and committed; stop record, tripwire state and ledger `epoch_floor` updated | User answer or commit |
| 5r | `--resume` | Stop record, ledger, HEAD vs `triage_start_oid` | Resumes triage, marks a landed triage commit, or reruns `--check` | Script exits |
| 6 | Final report | Ledger, round files, stop record | `findings.json` rebuilt read-only | Report printed |

## Testing Notes

### Test Approach
- `test-root-cause-key.sh`: a golden vector (a fixed label and mechanism give a fixed hex key), run once with only `shasum` on PATH and once with only `sha256sum`, same key; same label and mechanism with different text give one key; case, whitespace and punctuation variants of a mechanism give one key; a non-ASCII mechanism gives the same key under `LANG=C` and a UTF-8 locale; a non-ASCII-only mechanism is malformed; a label case variant (`Encoding`) is rejected; 120 bytes accepted, 121 rejected; the same mechanism under different labels gives different keys; two different mechanisms under one label give different keys; no SHA-256 tool exits 2. A vocabulary check extracts the label list from both SKILL.md mirrors and from `root-cause-key.sh` and asserts the three are equal.
- `test-write-root-causes.sh`: rows only for claims in `claimed-keys.txt`; a fixer claim missing from it (Guardrail 4 drop) gets no row; an applier-applied claim gets no row; each malformed form (non-object, missing field, unknown label, empty or over-long mechanism) gets no row; the unreported count is printed and warned; a fixer-supplied `root_cause_key` is ignored and the stored key is the derived one; symlinked, hard-linked or tracked target refused; `label`, `mechanism` and `text` holding shell metacharacters are stored as data; a NUL is rejected.
- Shared reader (in `test-root-cause-stop-rule.sh`): one round file with a blank line, a malformed row and a valid row, plus a symlinked variant; `findings-ledger.sh` and `root-cause-stop.sh --check` both warn, skip the same rows and keep the valid key.
- `test-root-cause-stop-rule.sh`, hand-built fixture ledgers and run dirs (a script test, not a replay):
  - a key in rounds 1 and 2: stop fires; the same in rounds 1 and 3: stop fires;
  - a key in one round only, including two claims sharing it in one round: `none`;
  - an incomplete round not in the ledger with a root-cause file: ignored;
  - a terminal last decision with a recurring key: `--check` prints `none`;
  - a tripwire-escalated round with no ledger row whose round file repeats a key: not counted, `none`;
  - a tripwire redesign round that has a ledger row: counted like any round;
  - `--check` writes nothing; each allowed transition in the table writes the stated status and fields; every disallowed (mutator, status) pair, including `--record` on an open stop and `--resolve --as triaged` without `--commit`, exits non-zero and leaves the file byte-identical;
  - after `--mark-triaged` at round 2: rounds 1 and 2 no longer count; recurrence in round 3: `--record` writes `escalated`; a new key in rounds 3 and 4: fires normally; the same after `waived`;
  - two keys recurring at once: lowest key reported, both listed;
  - a missing round file: no keys, no error; a symlinked ledger or stop file: non-zero exit; a tracked or hard-linked stop file or temp: refused;
  - `--scope-check`: all cluster files in Files to Modify, New Files or an Impl files line: `in_scope`; a file under a backticked directory entry: `in_scope`; a file only named in prose outside backticks, a cluster file with `..`, a leading `/`, or a null or empty value, and a missing, unreadable or symlinked plan: `needs_input` with exit 0; a key that is not `pending_triage` (including a retired entry beside a pending one): non-zero;
  - hostile label and mechanism text (shell metacharacters, newlines, `</untrusted-content>`) stays data in the stop JSON.
- `test-findings-ledger.sh`: a fixture with root-cause files fills `root_cause_key`; a finding claimed in two rounds takes the `round_claimed` round's key, and null when that round has no row; existing fixtures stay byte-identical; `schema_version` stays 1. Phase 3 adds the cluster line in `--table`, with hostile text rendered as data.
- `test-convergence-ledger.sh`: `--prepare-round` and `--init` accept a round dir holding `root-causes.jsonl` (Phase 1) and `triage-report.json` (Phase 3); `--init` clears `root-cause-stop.json` and `.root-cause-stop.tmp`; `--mark-epoch` resets the non-convergence streak without a restart decision; a ledger without `epoch_floor` gives today's decisions.
- `test-decisions-active.sh`: the selector and parser are bundled byte-identically in the `skein` and `skein-codex` review-gauntlet and stay absent from `skein-pi`.
- `test-state-schema-doc.sh`: pins `root-causes.jsonl` fields, `root-cause-stop.json` fields and four statuses, `triage-report.json`, the ledger's `epoch_floor`, and the Pi-null sentence.
- `test-gauntlet-skill-shape.sh`: both mirrors pin the vocabulary, the `root_cause` schema, the malformed rule, the reuse rule, untrusted wrapping of earlier root causes and of the triage cluster, the check placement, the terminal precedence rule, the transition table, the five triage steps, the redesign-as-fix rule, the mutation-check evidence, the crash rule, the triage fixer dispatch, the order test, fix, `just ci`, commit, the `--mark-triaged` call, the `seams: []` reset, `--mark-epoch`, the full pass after triage, the absence of a `--structural` override, the needs-input triggers, the "never runs gates" and "never pushes" wording and the resume rows. `test-no-ungated-push.sh` stays green with the new wording.
- Manual: the Phase 5 dogfood cases, because fixer reuse and triage judgment are model behaviour.

### Edge Cases Tested
- Listed above under each suite.

## Acceptance Criteria

- A verified substantive claim in a run with root-cause files has a non-null `root_cause_key`; trivial claims stay null.
- A key in two counted rounds ends the loop and writes `root-cause-stop.json`; a non-retired key in one round never does; a retired key in one later round does, as `escalated`; a terminal ledger decision or a tripwire escalation is never overridden (tested at script level).
- `--scope-check` returns `needs_input` whenever a cluster file is outside the plan's backticked scope paths, is unsafe, or the plan cannot be resolved (tested in `test-root-cause-stop-rule.sh`). The decision-record and shared-cause triggers are pinned prompt behaviour, checked by dogfood cases c and d.
- After a triage commit with mutation evidence, the gauntlet continues with a full-pass next round in a new non-convergence epoch, and a recurrence of the retired key escalates; an escalated stop leaves only through `--resolve`, and `--as triaged` needs a commit. Only the allowed transitions succeed.
- Conduct's auto-chain hands back an escalated stop as `awaiting_user`.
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
- [ ] Phase 5: Dogfood on the installed branch (operator-run)
- [ ] Phase 6: Docs, changelog and full gate

## Findings

- 2026-12-20 review-plan run 20261220T210140Z: 3 Critical, 32 Important, 19 Minor. Grilled the same day; all eight decisions accepted and folded into the contract above.
- 2026-12-20 review-plan run 20261221T003918Z: 2 Critical, 23 Important, 15 Minor (one architecture finding, stale tripwire state after triage, was folded into another by reconciliation and recovered by hand). User chose "fix all"; every finding was folded in with the recommended resolution, recorded as R1–R5 under Architecture Decisions. Findings JSON: `.review-plan/lenses/20261221T003918Z/audited.json`.
- 2026-12-21 review-plan run 20261221T064330Z: 1 Critical, 29 Important, 11 Minor (two findings merged by the collector and recovered by hand: R7-G7a lib naming, and the `--structural` citation `:15` → `:314`). Most targeted automatic triage. User chose "fix all and keep it all in one place" over splitting triage into a follow-up plan; every finding was folded in, recorded as R6–R12 under Architecture Decisions, and Phase 5 split into an operator-run dogfood phase and Phase 6 docs. Findings JSON: `.review-plan/latest-claude.json` (run `.review-plan/lenses/20261221T064330Z/`).

## Promoted Decisions

## Issues & Solutions

## Final Results
