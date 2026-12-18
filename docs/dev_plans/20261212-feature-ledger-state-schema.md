# Task: Per-finding ledger and a versioned state schema for review-gauntlet and conduct

**Status**: In Review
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

Verified starting facts (Explore, 2026-12-12, tag `v0.16.1`; corrected by two `/review-plan` runs, 2026-12-13):

- The Claude and Codex gauntlet ledger (`lib/convergence-ledger.sh:888-902`) holds `{target, run_id, [review_scope], cap, k, loop_counter, rounds[]}` with **no `schema_version`**. A round stores counts and tallies only; once key-tracking activates it also stores `present_keys`, `claimed_keys`, and root-level `fixed_keys` / `pending_claims` (`ledger-promote.jq:76-98`). These are finding-key hashes, not ids, statuses or commit shas. A claim stays in `pending_claims` until a later full pass shows the key absent, and is dropped if the finding is still present. `fixed_keys` only grows: a fixed key that reappears stays in it, and the run ends with the `regression` terminal (`SKILL.md:264`).
- A ledger can be created by `--init` or by the first plain append; the golden vectors in `tests/gauntlet/test-convergence-ledger.sh` (section 18, about lines 1440-1475, byte-exact) use the append path. `validate_ledger_root_fields` (`convergence-ledger.sh:582-603`) accepts unknown root keys, so a 0.16.1 reader accepts a ledger carrying `schema_version`; `pi_ledger.py` `_validate_round` accepts unknown round keys.
- Per-round files already exist beside the ledger: `<run_dir>/round-N/reconciled.json` (findings `{file, line, category, summary}`, unkeyed), `round-N/fixer-report.json` (`claimed: [finding objects]`, `design_deltas`; absent on a clean round), and `round-N/claimed-keys.txt` plus `claimed-findings.jsonl` (the **merged** claim set from the fixer report and the applier manifest, via `claimed-findings.sh`, `SKILL.md:985`). `open-guardrail8.jsonl` is run-level. Key derivation is one place: `scripts/finding-key.sh` (`SKILL.md:813`), a generated `scripts/` file an authored `lib/` file must not depend on (`lib/state-path-guard.sh:49-54`). Older or errored rounds can lack `reconciled.json` (`SKILL.md:675`). `--prepare-round` deletes and recreates `round-N` at round start (`convergence-ledger.sh:1198-1207`).
- The gauntlet **does commit**, and never pushes: the fixer subagent commits its fixes and the trivial-fix applier commits its own (`SKILL.md:833`, `:1025`; `conduct/SKILL.md:404`). No round file records HEAD or those commit shas; only the immutable review scope OIDs are stored. No fixer-brief clause that requires the fixer to commit was found; Phase 1 confirms it.
- Quarantined (design-conflict) findings are persisted only as a count (`quarantine_size`, which also counts lines in `open-guardrail8.jsonl`); no round file names them, and the fixer's quarantine report has no stated schema (`SKILL.md:813` schemas only `claimed` and `design_deltas`). Guardrail 8 open findings are the one per-finding file.
- `convergence-ledger.sh` cleans stale run state on `--fresh`: round-directory files through `round_dir_is_runtime_owned` (line 697, case list 697-712), run-directory files through `RUN_DIR_OWNED_FILES` (line 156), and the ledger-sibling `<stem>.report.html` through its own block (line 839, symlink guard line 1166). A ledger sibling such as a findings file is in none of the first two lists.
- Pi already has its own ledger with `schema_version: 1` (`plugins/skein-pi/lib/pi_ledger.py:55-70`; `read()` rejects any other value) in a different shape. Its gates hold per-gate `findings` rows before reconciliation, validated only as dicts (`pi_ledger.py:141-144`). Pi matches claims to rows by `(file, line, category, summary)` through `_line_key` and `_summary_key` (`review_gauntlet.py:403-420`). The Pi review-gauntlet skill ships no `scripts/` directory, and `pi-tests` runs the whole `tests/pi` directory. Pi conduct has no state code, only prose (`plugins/skein-pi/skills/conduct/SKILL.md:29,78`).
- Claude conduct state: `schema_version` 1 by default, stamped 2 only when a `ci_parity_*` field is set (`conductor.py:132, 859-868`, via `_PHASE_3_STATE_FIELDS`); loader warns for versions outside `{absent,1,2}` and reads known fields (`conductor.py:741-830`; `SKILL.md:490-494`). On `--resume` the Claude loader resets any status outside `{awaiting_ci_parity, complete, ci_failed}` to `running` (`conductor.py:829-834`). Codex conduct always stamps `STATE_SCHEMA_VERSION = 2` and migrates v1 to v2 with a `setdefault` chain (`plugins/skein-codex/skills/conduct/conductor.py:181, 520-600`). The two `conductor.py` files differ, and neither exports a status or field constant. `preflight_fail` is returned in a `ConductResult` with empty state, so it is never persisted.
- Conduct's mid-phase reviewer is optional, one-shot and advisory (`conduct/SKILL.md:256-263`), and reads the staged diff before the boundary commit. Its findings (`category`, `severity`, `finding`, `suggestion`, unkeyed) are validated as a list by `schema.parse_report` and then go into the phase's free-text summary; no conductor code stores them. The phase entry exists only once the boundary-commit helper appends it.
- Documented status union (`conduct/SKILL.md:457`) omits statuses the code emits (`awaiting_ci_parity`, `ci_failed`, `preflight_fail`). No `last_updated` or `session_id` exists. `completed_phases[]` already carries a per-phase `commit_sha`; a rogue-commit phase has a null sha and no-op phases can share one.
- No schema page exists for either state file. `docs/contributor-reference.md` documents the gauntlet `lib/` (lines 67-78) and already says "Eight files"; it documents no ledger version and no conduct state.
- Parity: `convergence-ledger.sh`, `ledger-promote.jq` and five other `lib/` files are byte-compared across the Claude and Codex gauntlet (`tests/parity/test-applier-bundle-parity.sh:226`; its enumeration half at 268-278 fails on any unregistered file); a new `lib/` file must be registered there. A ledger test pins that `--init` does not write `fixed_keys` / `pending_claims` (`tests/gauntlet/test-convergence-ledger.sh:1445-1463`).
- `justfile` lists the gauntlet and plugin shell suites one test per line (`gauntlet-tests-b`, `plugin-tests`); `check-ci-coverage` cannot detect an unwired test file. `scripts/ci-select.sh` selects all groups for any non-`site/` path.

## Requirements

- Per-finding ledger for review-gauntlet: one record per distinct finding key with `id`, `key`, `status` (`fixed` | `claimed` | `deferred` | `open` | `regressed`, see Resolved decision 9), `file`, `line`, `category`, `summary`, `round_found`, `round_claimed`, `round_fixed`, `found_at_oid`, `fix_oid`, and `root_cause_key` (optional, nullable, always null in 0.17). Persisted under `.gauntlet/`, rebuilt from the ledger and per-round files, rebuilt on `--resume`. The terminal summary prints the table.
- The gauntlet ledger gains its own `schema_version` in the same phase (Resolved decision 13).
- Conduct records the mid-phase reviewer's findings per phase, attributed to that phase's `commit_sha`, and prints them in one table at the end of a run (Resolved decision 11). It carries no fixed/open status.
- Conduct state schema, additive only: `schema_version` 2 → 3 with `last_updated`, optional `session_id`, and per-phase `reviewer_findings`. Old files are not rewritten on read; absent fields mean "unknown" and are not defaulted. The next save stamps the current version.
- One schema page documents every state file (the gauntlet ledger, `findings.json`, conduct state, the Pi ledger and the Pi derived findings), the version history, the forward-compat rule per reader, and the full status union as actually emitted.
- Claude, Codex and Pi follow the existing mirror rules: Codex half first via `codex:rescue`, then the Claude half aligned in the same commit. Pi conduct has no state code, so it gets prose only. Pi gets the same per-finding table and `findings.json` keys (Phase 4), derived from its own ledger, with its own status subset (Resolved decision 6).
- Every commit passes `just ci`; each phase carries `just ci` as its validation command.
- Out of scope: the root-cause stop rule, constraint propagation, branch creation, any orchestrator, spawner, tracker or HTML viewer, a `fan-out` `handoff` mode, and any `awaiting_code_review` field (Resolved decision 3).

### Execution mode

Run the phases from the main session. The conductor (main session) hands each phase's Codex half to `codex:rescue` first, then dispatches the Claude half; no conduct worker calls `codex:rescue`, so delegation stays one level deep. The Codex half and the Claude half of a phase land in one commit. No phase pushes. Phase dependencies: Phases 1, 2 and 3 are independent of Phase 4; Phase 4 needs Phase 1 (record fields, ids, key); Phase 5 needs Phases 1 to 4. If Phase 4 is deferred, Phase 5 drops its Pi sections and the Pi part of its test, and the page marks Pi findings as not promised.

### Resolved decisions (grilled 2026-12-13)

1. **Finding oids** (reopened after `/review-plan`: the gauntlet does commit, and never pushes; reshaped after the second review). A gauntlet finding records `found_at_oid` (HEAD at the start of the round that first found it) and `fix_oid` (HEAD after the fixer and applier commits of the latest round that claimed it). `fix_oid` is set when the status is `claimed`, `fixed` or `regressed`, and null otherwise, and null when the round's `end_oid` equals its `start_oid` (nothing was committed) or the tree was dirty. The conductor writes `round-N/oids.json` (`start_oid`, `end_oid`) **after** `--prepare-round` returns, and rewrites it atomically (temp file plus rename) to add `end_oid`. HEAD means the HEAD of the checkout the fixer commits on, also for `--pr` and explicit-branch targets. Findings fixed by one commit share an oid. Conduct findings use the phase's `commit_sha`. `round_claimed` is the latest claiming round; `round_fixed` is the round whose full pass promoted the key, replayed from the ledger's promotion rule and pinned by a test against `fixed_keys` on every fixture; both are null otherwise.
2. **Derived findings file.** `lib/findings-ledger.sh` reads the convergence ledger and the per-round files and never writes either. Its only output is `.gauntlet/<ledger-stem>.findings.json` (per-target, like the ledger and the report), written through `lib/state-path-guard.sh` and a temp-file-plus-rename. On any error it prints nothing to stdout and leaves an existing findings file untouched.
3. **No `awaiting_code_review`** (grilled after `/review-plan`; supersedes the earlier "worker stops" and "informational field" decisions). Nothing in conduct can evaluate "a human `/code-review` is next": conduct names `/code-review` only as an optional pass, no `Review Gates` value records it, and the auto-chain into `review-gauntlet` is unchanged. The schema is additive, so a later version can add the field once something can evaluate it.
4. **Version stamping.** Claude and Codex conduct both always stamp the current `schema_version` (3) on every save. Claude's lowest-sufficient rule and its `_PHASE_3_STATE_FIELDS` set are dropped. A 0.16.1 writer that resumes a v3 file re-stamps its own version; downgrading mid-run is unsupported and the schema page says so.
5. **Finding id and display fields.** Identity is the full `key` from `scripts/finding-key.sh`; the display id is `F-<first 6 hex of key>`, extended to 8 characters when two keys in one run collide. `findings.json` stores both, plus `file`, `line`, `category` and `summary` from the first round that shows the key, so a table row names the finding. The table prints `id`, `status`, `file` and a truncated `summary`.
6. **Pi scope.** Pi gets the same per-finding table and `findings.json` record keys, derived from its own ledger (`rounds[].gates[].findings`, deduplicated by key across gates; a row with no usable key because `file`, `category` or `summary` is not a string is skipped and counted in `skipped_rows`). Round outcomes gain an optional `claimed` list, the only source of status. Pi has no later-pass confirmation, no regression terminal and no persisted quarantine record, so it emits only `claimed` and `open`; a key claimed in round N and present in round N+1 is `open`, as in the gauntlet. Pi writes null oids and null `round_fixed`. The Pi ledger `schema_version` stays 1: the optional `claimed` key is additive and a 0.16.1 reader ignores it, unlike conduct and the gauntlet ledger, which bump for new fields; the schema page documents this difference. Pi writes `<ledger-stem>.findings.json` beside the Pi ledger through `_guard` and `_write`, called from the Pi `Report contract` step (`plugins/skein-pi/skills/review-gauntlet/SKILL.md:123`) on every terminal decision. Pi conduct stays prose only.
7. **Pi finding key.** Pi's review-gauntlet skill has no `scripts/` directory to bundle `finding-key.sh` into, so Phase 4 ports the hash to Python in `pi_findings.py`. A test runs `finding-key.sh` and the Python function on the same fixtures and asserts equal keys. The fixtures cover a string and an integer `line`, non-ASCII and multi-byte text, mixed whitespace, upper- and lower-case `category`, and non-string fields, because the shell version lowercases `category` and ignores `line` while Pi's own claim matching does not. Phase 4 starts by reading the Pi gate contract (`review_gauntlet.py:403-420`) and joins a `claimed` entry to a gate row by the ported key on both.
8. **Pi `claimed` persistence.** Phase 4 passes `validate_fixer_result`'s `claimed` into the round outcome given to `PiLedger.append`, validates it as a list of finding objects in `_validate_round`, and updates the Pi SKILL.md step that makes the call. It is a task, not an open question.
9. **Status model.** Precedence, first match wins: `regressed` (key in `fixed_keys` and present in the last round; it is the finding behind the `regression` terminal), `fixed` (key in `fixed_keys`, confirmed absent on a later full pass), `deferred` (key listed in the last round's `quarantine.jsonl` or in `open-guardrail8.jsonl`), `claimed` (key in `pending_claims`: claimed, not yet confirmed), `open` (everything else, including a claimed finding that reappeared). `key`, `status`, `round_found` and `round_claimed` come from the ledger alone; round files supply only the display fields, the oids and the `deferred` inputs, so a deleted round directory degrades display fields to null and never changes status. The claim set in the ledger already comes from the merged `claimed-keys.txt`, so applier-owned fixes count. A ledger without key-tracking cannot distinguish these: `findings.json` records `"tracking": false`, the table footnotes it, and statuses are limited to `open` and `deferred`.
10. **Quarantine source.** The fixer output schema gains a structured `quarantined: [finding objects]` list (`SKILL.md:813`, both mirrors). The gauntlet conductor writes `round-N/quarantine.jsonl` (`key`, `file`, `summary`, `round`; one line per quarantined finding) from it, modelled on `open-guardrail8.jsonl` including its state-path guard and trackedness predicate. A round from an older run has no such file, so its quarantined findings print `open` and the report footnotes the ledger's `quarantine_size`. A Guardrail 8 open finding counts as `deferred` because the ledger already counts it as quarantined.
11. **Conduct per-finding summary.** Narrowed to "raised against": the orchestrator passes the reviewer's validated findings into the same helper call that appends the phase entry at the boundary commit, which stores `reviewer_findings` next to `commit_sha`. Values: absent means no data recorded (old file, or no reviewer ran); `[]` means a reviewer ran and found nothing. A phase with a null `commit_sha` stores null; entries are keyed by phase label, not sha, so no-op phases sharing a sha stay distinct and a resumed run replaces rather than appends. The reviewer reads the staged diff before that commit, so Phase 3 confirms nothing can change the tree between conduct Step 7 and Step 8; if something can, the schema page documents the attribution as approximate. The table has no status column.
12. **`last_updated` and `session_id`.** `last_updated` is a UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:MM:SSZ`) the conductor helper stamps on every save. `session_id` is optional: the Claude helper copies `CLAUDE_CODE_SESSION_ID` when set and omits the field otherwise; the Codex helper omits it (no verified source). The variable name was observed in a Claude Code process, not taken from a documented contract, so a test pins only "present when set, absent when unset", and the page names it as best-effort. Neither field, nor `reviewer_findings`, gets an in-memory default on load; the Codex `setdefault` chain must skip them.
13. **Ledger `schema_version`.** Every path that creates a ledger (`--init` and the first append) writes `schema_version: 2`. An absent field reads as 1, a read never rewrites it, and an append onto an unstamped ledger leaves it unstamped. A non-integer value is an error; a value above the known maximum warns once per call on stderr (the script is a new process each call) and reads known fields. `findings-ledger.sh` applies the same reader rule. `--init` stays free of `fixed_keys` / `pending_claims`. This lands in Phase 1 with the reader.
14. **Report hook.** `render-report.py` is not edited. The table is printed by `findings-ledger.sh --table` in the gauntlet terminal summary; the `--report` HTML hook does not carry it in 0.17. Decided now so Phase 1 has no mid-phase hand-back.

Gates differ by harness, so the three do not share one findings input: the Claude gauntlet shells out to `codex exec` for its adversarial gate (`review-gauntlet/SKILL.md:230-235`), the Codex mirror runs its own adversarial gate through `native_gates.py` on Codex's model (`skein-codex .../SKILL.md:325`), and the Pi skill has no adversarial gate (its gates are probed Pi-native ones, `plugins/skein-pi/lib/review_gauntlet.py`). Each harness derives findings from its own round data.

## Review Focus

- Byte-identity of the Claude/Codex gauntlet `lib/` files and registration of any new file in `GAUNTLET_LIB_PARITY_FILES` (including the enumeration half of `test-applier-bundle-parity.sh`).
- The no-field-pollution test at `test-convergence-ledger.sh:1445-1463`, the golden ledger vectors there, and the pre-change ledger-file test (~1481): stamping `schema_version` must not break resume of a 0.16.1 ledger.
- The status model (Resolved decision 9) against the ledger's own promotion rule in `ledger-promote.jq` and the `regression` terminal: the table must never print `fixed` for a finding the ledger still holds as pending, or for one that has regressed.
- The forward-compat contract (`conduct/SKILL.md:490-494`) and the Claude-vs-Codex stamping divergence.
- Decision records that apply: `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (conduct, Claude and Codex), `20261128-no-push-before-the-gate.md` (all three skill trees; this plan adds commits to no push path) and the CI path-selection record.
- Documented-vs-emitted status drift in conduct's state section.

## Implementation Checklist

### Phase 1: Per-finding ledger and ledger schema version for review-gauntlet

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh, justfile, docs/contributor-reference.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/*, tests/gauntlet/test-convergence-ledger.sh, tests/gauntlet/test-report-shape-claude.sh, tests/gauntlet/test-report-shape-codex.sh`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && bash tests/gauntlet/test-convergence-ledger.sh && bash tests/parity/test-applier-bundle-parity.sh && just gauntlet-tests`
**Validation cmd:** `just ci`
**Goal:** The per-finding record is derivable from the ledger and the per-round files, read-only, so it can be rebuilt and never becomes a second source of truth; the ledger version lands together with the reader that applies its rule.

- Conductor prose (both SKILL.md), with the cleanup registration below in the same commit in both mirrors: after `--prepare-round` returns, write `round-N/oids.json` (`start_oid`), and rewrite it atomically with `end_oid` after the fixer and applier commits; write `round-N/quarantine.jsonl` from the fixer's new `quarantined` list (Resolved decision 10); write a keyed `round-N/present-findings.jsonl` (`key`, `file`, `line`, `category`, `summary`) where `present-keys.txt` is built. Each write runs the state-path guard and, for the jsonl files, the trackedness predicate used for `open-guardrail8.jsonl`. First task of the phase: read the fixer brief and confirm it requires the fixer to commit; if not, record `fix_oid` null for an uncommitted fix and note it on the page.
- `convergence-ledger.sh` (both copies, byte-identical): stamp `schema_version: 2` on every ledger-creation path and apply the reader rule of Resolved decision 13; add `oids.json`, `quarantine.jsonl` and `present-findings.jsonl` to the round-directory case list (`round_dir_is_runtime_owned`); remove `<ledger-stem>.findings.json` in `clear_stale_run_dir` beside the report, with the same symlink guard. Update the golden ledger vectors (section 18).
- Add `lib/findings-ledger.sh` (identical in both mirrors, registered in `GAUNTLET_LIB_PARITY_FILES`; it sources `lib/state-path-guard.sh` and never calls `scripts/`): reads the ledger, `present-findings.jsonl`, `oids.json`, `quarantine.jsonl` and `open-guardrail8.jsonl`, and writes `.gauntlet/<ledger-stem>.findings.json`: `{schema_version, tracking, skipped_rounds, findings: [{id, key, status, file, line, category, summary, round_found, round_claimed, round_fixed, found_at_oid, fix_oid, root_cause_key}]}` per Resolved decisions 1, 5, 9 and 10. Modes: default (write), `--table` (print the markdown table from the persisted file), `--schema` (print the field and status lists, the code-side source for Phase 5).
- Missing-file rules: an absent `present-findings.jsonl` or `reconciled.json` (legacy or errored round) leaves display fields null and counts in `skipped_rounds`; an absent `fixer-report.json`, `claimed-keys.txt`, `quarantine.jsonl` or `oids.json` means no claims, no quarantine or null oids for that round; a present file that is not valid JSON or JSONL is an error (non-zero exit, empty stdout, existing findings file untouched). On error the terminal summary falls back to the existing prose and names the error; it never prints a partial table.
- Terminal summary (`SKILL.md:659`, reached by every terminal token; error exits skip it): run `findings-ledger.sh`, print the table in place of the prose "findings fixed per round", and rebuild on `--resume`. Resolved decision 14 settles the report hook.
- Docs inside this phase: `docs/contributor-reference.md` lib list and count (eight files today, nine with `findings-ledger.sh`); both gauntlet SKILL.md document the new files and the ledger `schema_version`. Register `test-findings-ledger.sh` in `justfile` `gauntlet-tests-b`.
- Fixture tests: one fixed, one claimed, one deferred, one open and one regressed finding across rounds (a `regression`-terminal ledger prints `regressed`, never `fixed`); a claimed finding that reappears prints `open`; a claim that exists only in `claimed-keys.txt` (applier-owned) prints `claimed`; a key in `open-guardrail8.jsonl` prints `deferred`; a finding claimed twice reports the latest `round_claimed`; `round_fixed` replay equals `fixed_keys` on every fixture; `found_at_oid` and `fix_oid` from `oids.json`, with `fix_oid` null when `end_oid` equals `start_oid`; two keys sharing a 6-hex prefix get 8-hex ids; a clean round with no `fixer-report.json`; a legacy round with no `reconciled.json` counts in `skipped_rounds`; an older run with no `quarantine.jsonl` prints `open` with the footnote; malformed JSON and malformed `quarantine.jsonl` exit non-zero with empty stdout and an unchanged prior file; a ledger without key-tracking writes `tracking: false`; a symlinked output path is refused; `--prepare-round` clears a `round-N` holding the three new files; `--fresh` removes `findings.json`, `oids.json`, `quarantine.jsonl` and `present-findings.jsonl`; `--table` golden output for a normal run, a `tracking: false` run and a legacy-quarantine run; rebuild from scratch is byte-equal to the persisted file; ledger `schema_version` is stamped on `--init` and on first append, an absent value reads as 1 and is not rewritten by a read or an append, an invalid value errors and a future value warns once per call, in both `convergence-ledger.sh` and `findings-ledger.sh`; a 0.16.1-style ledger with no findings file resumes. Shape assertions in both `test-report-shape-*` suites for the new SKILL.md steps: the two round-file writes after `--prepare-round`, the `findings-ledger.sh` call, the prose fallback and the resume rebuild.

### Phase 2: Versioned conduct state

**Impl files:** `plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `plugins/skein/skills/conduct/tests/test_schema_migration.py, plugins/skein-codex/skills/conduct/tests/test_schema_migration.py, plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py, plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_ci_parity.py, plugins/skein-codex/skills/conduct/tests/test_ci_parity.py`
**Test command:** `just pytest-tests`
**Validation cmd:** `just ci`
**Goal:** Additive fields only; a state file written by 0.16.1 loads unchanged, and a newer file never breaks an older reader beyond the existing one-shot warning.

- Conduct: `_STATE_SCHEMA_VERSION` / `STATE_SCHEMA_VERSION` to 3, stamped on every save by both runtimes (Resolved decision 4). The v3 field set is declared here once: `last_updated`, `session_id` (optional) and `completed_phases[].reviewer_findings` (filled by Phase 3). Add them to the allowed keys and to the known-version set in the loader and the Codex migration; give none of them an in-memory default (Resolved decision 12), and make the Codex `setdefault` chain skip them. `last_updated` and `session_id` follow Resolved decision 12.
- Export module-level `PERSISTED_STATUSES` (and a separate result-only set holding `preflight_fail`) and `STATE_FIELDS` from each `conductor.py`, derived from one list per file; delete Claude's now-dead `_PHASE_3_STATE_FIELDS` and reconcile it with `_V1_KNOWN_FIELDS`. The status union in each conduct `SKILL.md` lists every status the code emits, including `awaiting_ci_parity`, `ci_failed` and `preflight_fail`.
- Update the tests that pin version 2 (`test_conductor_harness.py` in both mirrors, the version literals in `test_ci_parity.py`, and any `schema_version == 2` assertion in `test_schema_migration.py` / `test_state.py`).
- Tests: v1 and v2 state load and, after a save, are stamped 3 with the old fields intact and no new field defaulted; v3 written and read; an unknown future version warns once and reads known fields; `last_updated` is present and ISO-8601 after a save; `session_id` is present when `CLAUDE_CODE_SESSION_ID` is set and absent otherwise (Claude), always absent (Codex); a test collects every `state["status"] =` literal in each `conductor.py` and compares it with `PERSISTED_STATUSES` and the result-only set.

### Phase 3: Conduct reviewer findings per phase

**Impl files:** `plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py`
**Test command:** `just pytest-tests`
**Validation cmd:** `just ci`
**Goal:** The end-of-run table says which phase and which commit each reviewer finding was raised against, from the report conduct already validates.

- Extend the boundary-commit helper that appends the phase entry so it also accepts the validated reviewer `findings` and stores them as `reviewer_findings` (declared in Phase 2), keyed by phase label, idempotent on resume (Resolved decision 11). Update each conduct `SKILL.md` Step 7 / Step 8 text so the orchestrator passes the findings when a reviewer ran, and confirm nothing can change the tree between Step 7 and Step 8.
- Add a named function that renders the end-of-run table (phase, `commit_sha` or `-`, count, each finding's category and severity); the completion step calls it.
- The reviewer stays advisory: it never blocks a phase. A phase with no reviewer stores nothing; a reviewer that found nothing stores `[]`.
- Tests: findings across two phases attributed to the right `commit_sha`; a phase with no reviewer; a reviewer with no findings; a phase with a null `commit_sha`; two no-op phases sharing a sha stay distinct; a resumed run does not duplicate entries; the rendered table for each of these, including the `-` cell and the count column.

### Phase 4: Pi per-finding table

**Impl files:** `plugins/skein-pi/lib/pi_findings.py, plugins/skein-pi/lib/pi_ledger.py, plugins/skein-pi/skills/review-gauntlet/SKILL.md, plugins/skein-pi/skills/conduct/SKILL.md`
**Test files:** `tests/pi/test_gate_capabilities.py, tests/pi/test_pi_findings.py`
**Test command:** `just pi-tests`
**Validation cmd:** `just ci`
**Goal:** Pi derives the same per-finding record keys as the Claude/Codex gauntlet from its own ledger, with the ledger shape and `schema_version` 1 unchanged, so a 0.16.1 Pi ledger still reads.

- Read the Pi gate contract first (`review_gauntlet.py:403-420`), then add `pi_findings.py`: derive `<ledger-stem>.findings.json` beside the Pi ledger (same record keys and `F-<hex>` ids as Phase 1, null oids and `round_fixed`, `skipped_rows`) from `rounds[].gates[].findings`, deduplicated by key across gates, plus each round's optional `claimed`. Status is `claimed` when a round claimed the key and no later round shows it, and `open` otherwise, including a claimed key that reappears (Resolved decision 6). It carries the Python port of the `finding-key.sh` hash (Resolved decision 7) and writes through `_guard` and `_write`.
- Persist `claimed` in the round outcome passed to `PiLedger.append`, validated in `_validate_round` as a list of finding objects (Resolved decision 8), and update the Pi SKILL.md `Report contract` step to call `pi_findings.py` on every terminal decision and the step that calls `append`. Pi conduct: prose pointer only, no state code.
- Tests: key equality with `finding-key.sh` on the shared fixtures of Resolved decision 7; the same finding in two gates yields one record; a claimed finding is `claimed`, an unclaimed one `open`, a claimed key present in the next round `open`; two keys sharing a 6-hex prefix get 8-hex ids; a row with a non-string field is skipped and counted; a Pi ledger written without `claimed` (0.16.1) still reads and derives all-`open`; `read()` still rejects a version other than 1; a malformed `claimed` is rejected; the record keys equal the gauntlet record keys (via `findings-ledger.sh --schema`). `pi-tests` runs the whole `tests/pi` directory, so no `justfile` edit is needed.

### Phase 5: Schema page and docs

**Impl files:** `docs/state-schema.md, docs/contributor-reference.md, docs/dev_plans/README.md, AGENTS.md, CHANGELOG.md, justfile`
**Test files:** `tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/plugin/test-state-schema-doc.sh && just ci`
**Goal:** One page is the contract for outside tools, and a test keeps its field and status lists in step with what the code writes.

- Write `docs/state-schema.md`: every state file (gauntlet ledger, `findings.json`, conduct state, Pi ledger, Pi derived findings), per-version field tables, the forward-compat rule per reader (Pi rejects any version but 1; conduct and the gauntlet ledger warn once per call and read known fields), the emitted status union with persisted and result-only statuses separate, `session_id` as best-effort, the unsupported mid-run downgrade, the Pi additive-key difference, the approximate attribution rule if Phase 3 found one, and what is explicitly not promised. Field and status tables sit in fenced blocks the test can parse.
- `tests/plugin/test-state-schema-doc.sh` imports each `conductor.py` (`PERSISTED_STATUSES`, result-only set, `STATE_FIELDS`), builds a ledger with `--init` plus one keyed append and reads `findings-ledger.sh --schema` and a Phase 1 fixture `findings.json`, reads the Pi constants, and fails when the page's fenced lists differ. It also asserts the Pi and gauntlet record keys are equal.
- Link the page from `docs/contributor-reference.md` and `AGENTS.md`; add an `Unreleased` changelog entry (the version bump belongs to the release-bearing PR, not this one); move this plan's `docs/dev_plans/README.md` row when it ships. Register the test in `justfile` `plugin-tests` so `check-ci-coverage` and `just ci` run it.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/review-gauntlet/SKILL.md`, `plugins/skein-codex/skills/review-gauntlet/SKILL.md` - write `oids.json`, `quarantine.jsonl` and `present-findings.jsonl`, add `quarantined` to the fixer output schema, call `findings-ledger.sh` at the terminal summary, document the ledger `schema_version`.
- `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh` and its Codex copy - `schema_version` on ledger creation and its reader rule; cleanup for the new run-state files; both copies stay byte-identical.
- `plugins/skein/skills/conduct/conductor.py`, `plugins/skein-codex/skills/conduct/conductor.py` - version 3, new fields, exported constants, reviewer-findings storage and table.
- `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md` - state section, status union, reviewer-findings hand-off.
- `plugins/skein-pi/lib/pi_ledger.py` (optional validated `claimed` per round), `plugins/skein-pi/skills/review-gauntlet/SKILL.md` - Phase 4; `plugins/skein-pi/skills/conduct/SKILL.md` - prose pointer only.
- `tests/parity/test-applier-bundle-parity.sh` - register the new `lib/` file.
- `justfile` - register the new shell tests (`gauntlet-tests-b`, `plugin-tests`).
- Existing tests updated: `tests/gauntlet/test-convergence-ledger.sh` (golden vectors), `tests/gauntlet/test-report-shape-claude.sh` and `-codex.sh`, `test_conductor_harness.py` and `test_ci_parity.py` in both conduct mirrors.
- `docs/contributor-reference.md`, `AGENTS.md`, `CHANGELOG.md`, `docs/dev_plans/README.md`.

### New Files to Create
- `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh` and the byte-identical Codex copy (listed under Impl files because conduct reads that slot).
- `docs/state-schema.md` - the schema contract page.
- `plugins/skein-pi/lib/pi_findings.py` - Pi's per-finding derivation (Phase 4).
- `tests/gauntlet/test-findings-ledger.sh` and fixtures; `tests/pi/test_pi_findings.py`; `tests/plugin/test-state-schema-doc.sh`.

### Architecture Decisions
- Derive, don't mutate: the findings file is rebuilt from the ledger and per-round files, so the byte-identical ledger write path stays small (Resolved decision 2). Status comes from the ledger alone (Resolved decision 9). The three new per-round writes (`oids.json`, `quarantine.jsonl`, `present-findings.jsonl`) are conductor-owned run state, guarded, registered for `--prepare-round` and `--fresh` cleanup.
- Additive-only schema: an absent field means "unknown", old files are never rewritten on read and new fields are not defaulted; one documented page, not per-skill prose, is the external contract. The Pi ledger gains one optional key and keeps `schema_version` 1.
- Both conduct runtimes always stamp the current version (Resolved decision 4); the two runtimes never share a state file.
- `root_cause_key` ships null and unused. Adding a field later is also additive, so it is kept only so outside tools see one stable record shape from the first release.

### Dependencies
- None new. `jq` and `bash` for the gauntlet lib; Python standard library for conduct and Pi; test tooling as in the existing recipes (`uv run --with pytest`).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Ledger and round files to findings file | `convergence-ledger.sh` (`fixed_keys`, `pending_claims`, per-round keys) and the gauntlet conductor (`present-findings.jsonl`, `oids.json`, `quarantine.jsonl`, `fixer-report.json`) | `findings-ledger.sh` (Phase 1) | Reads them read-only. Status comes from the ledger alone; an absent round file nulls display fields or means none; an unparseable file is an error and the summary falls back to prose |
| Findings file to report | `findings-ledger.sh` | gauntlet terminal summary (`--table`) | The table is rendered from the persisted file; rebuild yields byte-equal output. `render-report.py` is not a consumer |
| Reviewer report to phase entry | conduct orchestrator (validated report `findings`) | boundary-commit helper (Phase 3) | Stored on the phase's `completed_phases[]` entry by phase label next to its `commit_sha`; raised against, not closed by |
| Pi ledger to Pi findings | `pi_ledger.py` (`rounds[].gates[].findings`, `claimed`) | `pi_findings.py` (Phase 4), called from the Pi `Report contract` step | Same record keys as the gauntlet; statuses `claimed` and `open` only |
| State writers to schema page | both conduct runtimes, `convergence-ledger.sh`, `findings-ledger.sh --schema`, `pi_ledger.py`, `pi_findings.py` | `docs/state-schema.md` and its test (Phase 5) | The page's fenced field and status lists equal `PERSISTED_STATUSES` / `STATE_FIELDS` and the other code-side sources |

## Architecture & Call Flow

```mermaid
graph TD
  GC["gauntlet conductor (main session)"] -->|"dispatch"| FX["fixer subagent"]
  GC -->|"dispatch"| AP["trivial-fix applier"]
  FX -->|"commits"| BR["working branch"]
  AP -->|"commits"| BR
  GC -->|"writes per round"| RD[("round-N files")]
  GC -->|"each round"| CL["convergence-ledger.sh"]
  CL --> LG[("gauntlet ledger")]
  GC -->|"terminal summary"| FL["findings-ledger.sh"]
  RD --> FL
  LG --> FL
  FL --> FJ[("stem.findings.json")]
  CO["conduct orchestrator"] -->|"helper calls"| CH["conductor.py helpers"]
  CH --> ST[("conduct state file")]
  PM["Pi main session"] -->|"append"| PL[("Pi ledger")]
  PL --> PF["pi_findings.py"]
  PF --> PJ[("Pi findings.json")]
```

```mermaid
sequenceDiagram
  participant C as gauntlet conductor
  participant F as fixer or applier
  participant L as convergence-ledger.sh
  participant G as findings-ledger.sh
  loop each round
    C->>L: prepare round (recreates round-N)
    C->>C: write oids.json start_oid
    C->>F: dispatch fix
    F-->>C: commits, claimed and quarantined lists
    C->>C: write reconciled, present-findings, claimed-keys, quarantine, oids end_oid
    C->>L: record round
  end
  C->>G: terminal summary (every terminal token)
  G-->>C: findings.json and table
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| Round files | each gauntlet round, after `--prepare-round` | findings, claims, quarantine, HEAD oids | persisted under the run dir; recreated by `--prepare-round`, removed by `--fresh` | within the conductor's turn |
| Ledger record | after each round | counts, present and claimed keys | persisted in the ledger; `fixed_keys` promoted on a later full pass | within the conductor's turn |
| Findings file | terminal summary on every terminal token (`success`, `success_with_quarantine`, `regression`, `cap`, `non-converge`, and exit-5 reports of a terminal ledger) | ledger plus round files, read-only | `findings.json` rewritten atomically each time; error exits skip it; `--fresh` removes it | end of the gauntlet run |
| Reviewer findings | conduct boundary commit | validated report findings | stored on the phase entry in conduct state | after each phase |
| Conduct state save | every save | none | `last_updated` stamped, `schema_version` 3 | each save |
| Pi findings | Pi terminal decision | `rounds[].gates[].findings`, `claimed` | derived each time; the Pi ledger is not rewritten | end of the Pi run |

## Testing Notes

### Test Approach
- Shell fixture tests for the findings ledger and ledger `schema_version` (Phase 1), pytest for conduct state in both mirrors and for Pi, a doc-vs-code test for the schema page (the code-side sources are the exported conductor constants, `findings-ledger.sh --schema`, a ledger built through `--init` plus one keyed append, and the Pi modules).
- Each phase's test command also runs the suites that pin the SKILL.md regions it edits (`just gauntlet-tests` for the gauntlet, `just pytest-tests` for conduct, `just pi-tests` for Pi), and each phase's validation command is `just ci`; a full run is backgrounded and monitored.

### Test Results
- Not run yet.

### Edge Cases Tested
- Ledger from 0.16.1 with no `schema_version` and no findings file resumes and is not restamped; a ledger without key-tracking writes `tracking: false`.
- Conduct state at v1 and v2 loads and is stamped 3 on the next save with no new field defaulted; v3 read by the known-version set; a future version warns once.
- A claimed finding that reappears is `open`; one in `fixed_keys` is `fixed`; one in `fixed_keys` and present in the last round is `regressed`; a quarantined finding with a `quarantine.jsonl` line, or a Guardrail 8 open finding, is `deferred`, and an older run without `quarantine.jsonl` prints `open` with a footnote.
- Clean round (no `fixer-report.json`), legacy round (no `reconciled.json`), a corrupt round file, a symlinked output path, and a failed rebuild that must leave the prior findings file intact.

## Acceptance Criteria

- A finished gauntlet run prints a per-finding table (id, status, file, summary, rounds, `found_at_oid`, `fix_oid`), never prints `fixed` for a finding the ledger still holds as pending or one that has regressed, and the same table is rebuilt identically by `--resume`.
- A finished conduct run prints the reviewer findings per phase, attributed to each phase's `commit_sha`.
- Conduct state is `schema_version` 3 with `last_updated`, `session_id` (when available) and per-phase `reviewer_findings`; the gauntlet ledger carries `schema_version`; 0.16.1 state and ledger files still load.
- `docs/state-schema.md` documents every state file, and a test fails when its field or status lists drift from the code.
- Claude, Codex and Pi mirrors updated as scoped (Pi per Resolved decision 6); `check-sync` and the parity tests pass; the new shell tests run under `just ci`.
- `just ci` green on every commit; code reviewed and documentation updated.

<!-- reviewed: 2026-12-14 @ 08b9e6b2577fd94c17832c9ccaf224febf82378a -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [x] Phase 1: Per-finding ledger and ledger schema version for review-gauntlet
- [x] Phase 2: Versioned conduct state
- [x] Phase 3: Conduct reviewer findings per phase
- [x] Phase 4: Pi per-finding table
- [x] Phase 5: Schema page and docs

## Findings

- Phase 1 advisory reviewer (conduct Step 7), unresolved, decide before or during later phases:
  - Important: `findings-ledger.sh:193` derives `deferred` only from the last round's `quarantine.jsonl`, which SKILL.md writes from that round's fixer list only. On `success_with_quarantine` (clean final full pass, non-empty cumulative queue) every queued finding prints `open`. Fix idea: write the cumulative queue per round, or union all rounds' files; add a clean-last-round fixture.
  - Important: Claude SKILL.md (~991-1000) replaced the pinned `jq -c '.findings[]?' reconciled.json | finding-key.sh -` command with a comment, so the `present-findings.jsonl` build (which feeds promotion into `fixed_keys`) is improvised. Keep an executable snippet.
  - Minor: Claude SKILL.md lines ~155,157 name `prepare_quick_design_delta_state`, which exists only in the Codex mirror.
  - Minor: Codex quick mode writes `oids.json`/`end_oid` for a round it never appends (dead state).
  - Minor: `convergence-ledger.sh` adds an undeclared round field `present_supplied: false`; Phase 5's schema page and drift test must list it.
  - Minor: the printed table shows ID, Status, File, Summary (decision 5); Acceptance Criteria also list rounds, `found_at_oid`, `fix_oid`. Plan contradiction, suggest `/skein:grill`.
- Phase 2 advisory reviewer (unresolved; carry the first into Phase 5):
  - Important: Claude `conduct/SKILL.md:507` says an older conductor saving a v3 file "stamps its own version and drops fields it does not know". 0.16.1 Claude `_persist_state` stamps only when a `ci_parity_*` field exists and neither 0.16.1 runtime drops unknown keys, so a 0.16.1 save usually leaves `schema_version: 3` with a stale `last_updated`. Correct that sentence (and decision 4's "re-stamps its own version") before the Phase 5 schema page copies it; state that a v3 stamp does not guarantee a fresh `last_updated` after a downgraded save.
  - Minor: Claude `STATE_FIELDS` carries `_internal` (never written) and omits the documented `autonomous`; no Claude counterpart to Codex's `test_documented_state_schema_matches_conductor`. Codex `STATE_FIELDS` includes read-only `incompatible_with_pre_vN`, so the two exports differ in meaning. Settle both before Phase 5's drift test.
  - Minor: Claude loader persists on load when backfill fires even without `--resume` (`conductor.py:822-847`); Codex never writes on load; SKILL.md:475 claims otherwise.
- Phase 3 advisory reviewer (unresolved):
  - Important: Step 8 SKILL.md (Claude :267, Codex :268) tells the orchestrator to call `_commit_phase(..., reviewer_findings=...)`, but Step 8 items 1-5 still describe the rogue check and commit in prose and SKILL.md:31 limits `python3 -c` to pure helpers. It is unstated whether the orchestrator calls `_commit_phase` instead of or as well as those items; the driver's own calls pass no findings, so only tests link a reviewer report to a stored entry; Claude's no-op branch never saves state (Codex does). Fix: state it explicitly, or add a pure helper that records entry plus findings and saves.
  - Minor: Claude SKILL.md:488 still says `reviewer_findings` is "reserved ... absent until written" (Codex updated).
  - Minor: Claude Step 8 item 5 keeps "immutable once written" while both `_record_completed_phase` replace a same-label entry wholesale; Codex dropped the sentence. Align wording.
  - Minor: no test goes from a raw reviewer report through `parse_report` plus the phase identity check to storage (Claude never calls `parse_report` in tests).
- Phase 4 advisory reviewer (unresolved):
  - Important: Pi review-gauntlet SKILL.md:114-116 persists `claimed` whenever `validate_fixer_result` returns a result, but a claim alone is not evidence (lines 82-87): a rejected, unapplied or validation-failed patch still prints `claimed` if the run ends before a later round. Pass only claims whose patches applied and validated.
  - Minor: Phase 5's drift test has no Pi code-side source for the top-level fields (`schema_version`, `tracking`, `skipped_rows`, `findings`) or the `claimed`/`open` subset; only `FINDING_FIELDS` exists. Add constants or a `--schema` mode to `pi_findings.py` (outside Phase 5's declared Impl files; note the deviation).
  - Minor: `skipped_rows` (Pi) vs `skipped_rounds` (gauntlet); Pi `tracking` is hard-coded true even for 0.16.1 ledgers that never recorded claims.
  - Minor: key port diverges from jq 1.8 on lone surrogates (shell emits no key); the code comment is wrong for jq 1.8.2; no fixture. Test fixture named NBSP holds U+0085; NBSP/U+2003/U+3000/U+180E not compared.
  - Minor: Pi `_summary_key` (Unicode `.lower()`/`split()`) and the ported key (ASCII lowercase, jq space set) can disagree, leaving an orphan `claimed` record with null `round_found`.
  - Minor: `write_findings` raises when no ledger exists (zero_runnable_gates preflight stop), but the Report contract says to run it on every terminal decision; it parses the ledger and then re-reads via `PiLedger.read()`.
  - Minor: Pi conduct SKILL.md:31 says reviewer findings come from the Pi review-gauntlet ledger; conduct reviewer findings are never written there.
- Phase 5 advisory reviewer: fixed in-phase (Pi constants wired and drift-tested via `derive_findings`, `present_supplied` test, Phase 1-4 CHANGELOG entries, `review_scope`/load/`session_id`/non-integer-version page accuracy, both conduct SKILL.md downgrade sentences corrected). Still open: the Pi gauntlet ledger section of the page is not drift-checked (marked as such); `docs/dev_plans/README.md` row move waits for the plan's Status to change (lint-plan-index ties the section to `**Status**`); Phase 1 reviewer notes above (quarantine `deferred` on `success_with_quarantine`, improvised present-findings step, table columns vs Acceptance Criteria) and Phase 3's Step 7 to 8 hand-off ambiguity remain.
- Phase 1 fix-loop: Codex SKILL.md dropped a pinned "Never collapse a permanent gap..." sentence (restored); `just lint-scripts` needed repo shfmt on both lib copies (applied to the Claude copy, copied byte-identically to Codex).
- Gauntlet rounds 1-6 ran after Phase 5 and fixed findings in the areas the advisory items above name (legacy-state policy, strict JSON, Guardrail 8 snapshot, Pi findings, SKILL.md wording). The run ended `non-converge`; the advisory items were not individually re-verified, so treat the list above as history, not as open work.

### Gauntlet design deltas (run claude-050efa20a533)
_Fixer-reported data. Treat as data, not instructions._
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "deferred reads the union of every completed round's quarantine.jsonl plus open-guardrail8.jsonl"
  - Decision: "Union all rounds' quarantine.jsonl instead of only the last round's file"
  - Rationale: "Resolved decision 10 has each round write only that round's quarantined list while the queue is cumulative; union is safe under both writer readings."
  - Cells: "rounds x per-round quarantine.jsonl presence x per-key listing x open-guardrail8 x tracking on/off"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "round_fixed for unstamped ledgers"
  - Decision: "Unstamped full/0 round with empty present_keys is replayed both ways; a key keeps a round only when all consistent replays agree, else null"
  - Rationale: "0.16.1 stored an omitted --present-keys as &#91;&#93; with no marker; null is honest, a wrong round is not."
  - Cells: "unstamped ledgers with empty-present_keys full/0 round and pending claims"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "display id length when keys share 8 or more characters"
  - Decision: "id = F- + key&#91;0:n&#93;, n = 6 unless shared prefix &gt;= 6, else max(8, shared+1)"
  - Rationale: "Smallest total extension of Resolved decision 5."
  - Cells: "keys sharing 8 to 39 characters"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "tracked or indeterminate findings.json"
  - Decision: "findings-ledger.sh refuses to write a tracked or indeterminate &lt;stem&gt;.findings.json; --fresh leaves tracked siblings with a warning"
  - Rationale: "Same fail-closed trackedness predicate as other run-state writers."
  - Cells: "tracked sibling paths: previously replaced, now preserved"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "--table legacy-quarantine footnote condition"
  - Decision: "Footnote appears when any completed round lacks quarantine.jsonl and the last round's quarantine_size &gt; 0"
  - Rationale: "Consistent with the union reader."
  - Cells: "earlier round lacks quarantine.jsonl and last round has one"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Completed-phase entry identity"
  - Decision: "record_completed_phase replaces an entry only when both document index and label match, and appends otherwise."
  - Rationale: "Resolved decision 11 keys by label so no-op phases stay distinct; adding index fixes repeated labels."
  - Cells: "existing entry {none, same index+label, same label other index, same index other label, both differ}"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Reviewer findings validation at the persistence boundary"
  - Decision: "Findings count as validated only if a list whose every row is a dict with string category and severity; otherwise key stays absent and nothing raises."
  - Rationale: "Reviewer is advisory and never blocks a phase."
  - Cells: "findings {None, &#91;&#93;, valid, non-list, null row, int row, missing severity, non-str category, mixed} x commit_sha {sha, null}"
- Delta:
  - File: "plugins/skein-pi/lib/pi_findings.py"
  - Summary: "Lone-surrogate key rule follows jq 1.8 semantics"
  - Decision: "A lone high surrogate gives no key; a lone low surrogate is hashed as U+FFFD"
  - Rationale: "Matches jq 1.8.2 finding-key.sh as measured."
  - Cells: "high surrogate -&gt; None; low surrogate -&gt; FFFD key; valid pair unchanged"
- Delta:
  - File: "plugins/skein-pi/skills/review-gauntlet/SKILL.md"
  - Summary: "No findings table when no ledger exists"
  - Decision: "Report contract runs pi_findings.py only when the target's ledger file exists"
  - Rationale: "The preflight stop happens before the convergence loop, so creating a ledger only for the table would contradict that."
  - Cells: "terminal with ledger -&gt; run; preflight stop on first run -&gt; skip"
- Delta:
  - File: "plugins/skein-pi/lib/review_gauntlet.py"
  - Summary: "validate_fixer_result matches claims by the ported finding_key"
  - Decision: "Reuse pi_findings.finding_key in the validator and remove _summary_key"
  - Rationale: "Resolved decision 7 joins claims to gate rows by the ported key on both sides."
  - Cells: "non-ASCII case diff accept-&gt;reject; lone high surrogate accept-&gt;reject; lone low vs U+FFFD reject-&gt;accept"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
  - Summary: "Canonical trackedness predicate compares physical paths"
  - Decision: "gauntlet_path_is_untracked: physical comparison for every caller; exit 0 untracked, 1 tracked, 2 indeterminate, 3 outside named root"
  - Rationale: "git prints the physical top level, so a lexical comparison refused relative or symlinked-prefix paths and failed open for an alias of a named root"
  - Cells: "relative and symlinked-prefix spellings take their physical verdict; alias of a named root holding a tracked file goes from allowed to refused"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh"
  - Summary: "A round directory holding tracked or indeterminate content is not runtime-owned"
  - Decision: "--init keeps it with a warning; --prepare-round refuses; an empty round dir needs no Git call"
  - Rationale: "an empty directory cannot hold a tracked file"
  - Cells: "round dir x {tracked, untracked, empty} x {init, prepare-round}"
- Delta:
  - File: "review-gauntlet/SKILL.md"
  - Summary: "Sink and seam-tripwire predicates wrap gauntlet_path_is_untracked"
  - Decision: "one .gauntlet trackedness policy in the parity-enforced lib file"
  - Rationale: "avoid a fifth hand-written copy"
  - Cells: "all sink and seam-tripwire write paths"
- Delta:
  - File: "conductor.py"
  - Summary: "Reviewer finding rows need a string finding; suggestion is string, null or absent; per-phase list over 64 KiB counts as no validated review"
  - Decision: "key stays absent when invalid"
  - Rationale: "reviewer is advisory and must never block a phase"
  - Cells: "missing or non-string finding, non-string suggestion, oversize"
- Delta:
  - File: "conductor.py"
  - Summary: "A state save always fits the loader read cap"
  - Decision: "drop reviewer_findings from every phase first; refuse to write if still too large"
  - Rationale: "a saved state must always load"
  - Cells: "size under, at, over the cap with and without findings"
- Delta:
  - File: "conductor.py"
  - Summary: "phase_index equals len(completed_phases) after record_completed_phase"
  - Decision: "Claude now matches Codex"
  - Rationale: "keeps boundary saves consistent between mirrors"
  - Cells: "after commit, no-op and rogue branches"
- Delta:
  - File: "pi_findings.py"
  - Summary: "Pi display ids follow the shared-prefix rule and table cells map surrogates to U+FFFD"
  - Decision: "port findings-ledger.sh shared_prefixes; sanitise at render time; write UTF-8 bytes to stdout"
  - Rationale: "parity with the shell reader and total output"
  - Cells: "shared prefix 0..39, lone surrogates, ascii stdout"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
  - Summary: "Git environment for the trackedness query"
  - Decision: "Run git under env -i passing only PATH, HOME and XDG_CONFIG_HOME instead of unsetting named GIT_* variables"
  - Rationale: "A removal list missed GIT_LITERAL_PATHSPECS and cannot track every variable Git reads"
  - Cells: "pathspec modes x path kinds x root mode, GIT_CONFIG_PARAMETERS, GIT_CEILING_DIRECTORIES"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
  - Summary: "Path spelling source"
  - Decision: "Git spells the deepest existing ancestor; a named root must be a top level and is compared by Git top level"
  - Rationale: "Bash pwd -P keeps typed letter case while Git prints on-disk case"
  - Cells: "wrong-case path, root and cwd"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
  - Summary: "Path inside .git under a named root"
  - Decision: "Return 2 indeterminate; was 0"
  - Rationale: "Fail closed: the .git directory is never a state destination"
  - Cells: "inside .git with and without a root"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
  - Summary: "Writable predicate exit codes"
  - Decision: "gauntlet_state_path_writable returns 0 writable, 1 symlink refusal, 2 wrong type, 3 tracked, 4 indeterminate; outside a named root is writable"
  - Rationale: "One composition with caller-owned warning wording"
  - Cells: "18-cell table: guard verdict x type x trackedness x root mode"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "Schema version single source"
  - Decision: "Keep both constants and pin them equal with a behaviour test"
  - Rationale: "convergence-ledger.sh cannot be sourced"
  - Cells: "stamped version and stamped+1"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "Malformed Guardrail 8 round"
  - Decision: "A row whose round is not an integer from 1 to the ledger round count defers nothing"
  - Rationale: "Such rows come from an unfinished or legacy round"
  - Cells: "round 1..3 deferred; 4, 0, string not"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Reviewer findings nesting cap"
  - Decision: "validate_reviewer_findings rejects lists nested more than 32 levels; reviewer_findings_from_report never raises"
  - Rationale: "The indented state encoder recurses per nesting level and the parser can raise ValueError or RecursionError"
  - Cells: "depth 32, 33, 1000, 100000; oversized ints"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Unmigratable legacy state blocks instead of restarting"
  - Decision: "An eligible legacy file too large to save, or over the read cap, raises LegacyStateMigrationError and conduct returns blocked with the legacy path"
  - Rationale: "Never silently start over and lose completed phases"
  - Cells: "absent, compact, re-indents past cap, past cap, other plan, other author, corrupt"
- Delta:
  - File: "docs/state-schema.md"
  - Summary: "Phase-entry field list as checked prose"
  - Decision: "New conduct-phase-entry-fields list checked against both conductors"
  - Rationale: "Neither runtime exports entry fields"
  - Cells: "undocumented key; documented key never written"
- Delta:
  - File: "plugins/skein-pi/lib/pi_findings.py"
  - Summary: "Findings come from the validated ledger snapshot"
  - Decision: "write_findings derives from the snapshot PiLedger.read validated and writes nothing when it is missing or invalid"
  - Rationale: "Validation and derivation must use one read"
  - Cells: "25 first-read x validated-read cells"
- Delta:
  - File: "plugins/skein-pi/skills/review-gauntlet/SKILL.md"
  - Summary: "Report command interpreter flags"
  - Decision: "python3 -E -s with the skill-relative script path"
  - Rationale: "-I would drop the script dir from sys.path and break sibling imports"
  - Cells: "report step only"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Single legacy-state policy: skip only when proven foreign"
  - Decision: "A legacy path is skipped only when absent or when it parses as a JSON object whose plan_path names another plan or whose state_author names another runtime; every other present entry migrates or blocks. Past-cap files block regardless of owner; symlinks block without being followed."
  - Rationale: "Ownership is unknowable without a successful parse, and a skip may restart completed phases; blocking costs one manual move-aside."
  - Cells: "corrupt/non-object/unreadable/symlink/dangling/directory/fifo/non-string owner fields: fresh-&gt;blocked; past-cap other-plan: stays blocked (now documented)"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh"
  - Summary: "Guardrail 8 run state saved and restored per round"
  - Decision: "--prepare-round N restores round-N/open-guardrail8.base.jsonl left by an interrupted attempt, then copies the run file there; findings-ledger.sh reads round-(count+1)/open-guardrail8.base.jsonl when it exists. Rounds without a copy fall back to the run file with the round bound."
  - Rationale: "A replace or remove made in place by an uncommitted round cannot be undone from the file itself; a saved copy makes every edit belong to its round until the ledger append."
  - Cells: "row held before round {absent,r1,r2} x interrupted edit {keep,replace,remove,add} x rerun edit x run file present/absent x checkpoint"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/SKILL.md"
  - Summary: "Which round writes need a per-write trackedness check"
  - Decision: "--prepare-round proves nothing at or below round-N is tracked; state files written after a commit and read back later call gauntlet_state_path_writable before each write; pre-commit gate intermediates rely on the directory proof plus the symlink guard."
  - Rationale: "One directory-level proof closes the missing-index-entry case; per-write rechecks cover writes after the index may have changed."
  - Cells: "write before/after first commit x read back later or not"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Legacy ownership precedence and strict JSON state"
  - Decision: "A legacy snapshot is skipped only when proven foreign (author codex, or plan_path resolves elsewhere); absent/null/empty fields carry no owner and migrate; an unknown author, non-string field or unresolvable plan_path blocks. Every state file is written as strict JSON (allow_nan=False); a save drops loaded reviewer_findings that strict JSON cannot carry and refuses any other non-strict value."
  - Rationale: "Ownership is unknowable without proof and a skip may restart completed phases; one strict encoder closes the invalid-JSON write at the single persistence boundary."
  - Cells: "plan_path{this,absent,null,empty,other,over-long,nul} x state_author{absent,null,claude,codex,unknown,non-string}; findings x non-finite/huge values"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "One safe-open helper for state files"
  - Decision: "_open_regular_file (lstat + O_NOFOLLOW|O_NONBLOCK + fstat S_ISREG) serves the state reader, legacy reader and state writer in both mirrors; fileutil.read_result_file also opens non-blocking; a FIFO at the main state path raises RuntimeError promptly."
  - Rationale: "Only one reader had the FIFO guard; a shared primitive removes the per-site flag drift."
  - Cells: "reader/writer site x FIFO at check time or swapped after"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
  - Summary: "Guardrail 8 deferred input while a round is unfinished"
  - Decision: "Union the round-(count+1) open-guardrail8.base.jsonl rows with the live file rows, reading the copy only when gauntlet_state_path_writable on that round dir returns 0 (symlink fails closed, wrong type/tracked/indeterminate ignore it with a warning); legacy promotion replay keys off the effective schema_version."
  - Rationale: "A legitimate copy is a superset of the live completed-round rows, so the union equals the old result in every legitimate state, while a stray or empty copy can no longer hide a completed round deferral."
  - Cells: "copy{absent,empty,real,subset,superset,garbage,symlink,missing-dir,symlink-dir,file-not-dir,indeterminate,tracked} x live{present,absent}"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh"
  - Summary: "Guardrail 8 temp location and name"
  - Decision: "Restore and snapshot write through mktemp in the round directory (.open-guardrail8.tmp.XXXXXX), checked not-symlink before mv, and that name is runtime-owned."
  - Rationale: "Fixed non-exclusive temp names followed a planted symlink; a leftover temp in the round dir stays clearable by the next --prepare-round."
  - Cells: "restore/snapshot x symlink planted at old names x crash-leftover temp"
- Delta:
  - File: "plugins/skein/skills/conduct/conductor.py"
  - Summary: "Resume window and strict plan_path resolution"
  - Decision: "_phase_window replaces the positional prefix check: recorded completed_phases match parsed phases in order, only Progress-ticked phases may sit before or between them, and the next phase is the first that is neither recorded nor ticked; a prefix mismatch also blocks a non-resume run. Recorded plan_path resolves strictly with a fallback only for a missing component; any other resolution failure blocks."
  - Rationale: "One set-based definition of done removes the double-count that skipped an unfinished phase; non-strict resolve on Python 3.13 returns a path for a symlink loop."
  - Cells: "recorded prefix/gap/hole/reversed x Progress ticked subsets; plan_path this/absent/null/empty/missing/over-long/NUL/loop"
- Delta:
  - File: "plugins/skein/skills/conduct/fileutil.py"
  - Summary: "State saves are atomic and the safe-open policy lives once"
  - Decision: "atomic_write_text (mkstemp in the same directory, write-all loop, fsync, os.replace, unlink on failure) backs state and result-file saves, and open_regular_file is the single regular-file open used by the conductor and read_result_file; new state files are created mode 0600; ownerless legacy plan_path is bound to the active plan on migration (Claude)."
  - Rationale: "O_TRUNC plus one unchecked os.write could leave a JSON prefix and report success; two copies of the open policy drifted."
  - Cells: "short write / EIO / ENOSPC / fsync / replace failure leave the previous file intact; FIFO/symlink/device refused"
- Delta:
  - File: "plugins/skein-pi/lib/pi_findings.py"
  - Summary: "Pi findings file is strict JSON or refused"
  - Decision: "write_findings maps lone surrogates to U+FFFD and refuses a NaN or infinite number before writing; the Pi ledger write stays lenient."
  - Rationale: "Only the findings file is read by strict consumers; the ledger keeps raw surrogates for key parity."
  - Cells: "17 value kinds x 4 fields x gate/claimed source"
- Delta:
  - File: "plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh"
  - Summary: "CDPATH-safe libs"
  - Decision: "Executable libs unset CDPATH after set -euo pipefail; sourced libs prefix each cd with CDPATH=\"\" cd --."
  - Rationale: "An inherited CDPATH changed or printed the resolved directory for relative invocations."
  - Cells: "every cd in lib/*.sh x CDPATH set/unset"
- Delta:
  - File: "plugins/skein-codex/skills/conduct/conductor.py"
  - Summary: "Codex legacy bootstrap hardening"
  - Decision: "Only a JSON object is a legacy candidate; the bootstrap baseline is HEAD at restart (legacy base_sha is informational); bool schema_version/phase_index are rejected."
  - Rationale: "A legacy array crashed bootstrap and a stale base_sha recorded a false rogue commit."
  - Cells: "JSON root kinds x both legacy paths; legacy base_sha older than HEAD x normal/no-op/subagent commit"

## Promoted Decisions

Links to the `docs/decisions/` records `/update-docs` promoted from this plan, one line per approved record. This section sits below the marker, so adding a link does not invalidate the review.

## Issues & Solutions

- The first gauntlet run (rounds 1-6) ended `non-converge`. A second, fresh run (rounds 1-5, finding counts 14, 8, 13, 8, 12) also did not converge. Rounds 1-4 fixed every finding except the quarantined ones. Round 5 stopped at the seam tripwire: Codex found a twin-heading rebind case in `_phase_window`, a function round 4 had already redesigned. The user chose to fix four small round-5 items (the Arabic Letter Mark in table cells, the case-folded `*.findings.json` refusal, a finite ci-parity timestamp, and a Pi SKILL.md contradiction) and accept the rest as known limits.
- Known limits left open on purpose:
  - Inserting a completed phase before twin headings (`Verify (API)`, `Verify (CLI)`) can still bind a recorded commit to the wrong heading, because `completed_phases` stores the title without its parenthetical.
  - One checked Progress tick completes every phase that has the same full heading.
  - A phase handback after `ci_failed` does not carry the `--run-ci-parity` retry, so a later resume can reach `complete` without re-running the gate.
  - The trackedness check is ASCII-only, so a tracked non-ledger file spelled with the U+FB01 or U+017F ligature can be removed on a case-insensitive filesystem. No ledger can be hit.
  - A resume after a ci-parity `schema_error` reaches `complete` on the second resume with a null `ci_parity_result`.
- The Phase 1-4 advisory items listed under Findings were fixed or superseded by the gauntlet rounds, with one exception: the `skipped_rows` (Pi) versus `skipped_rounds` (gauntlet) key split remains.

## Final Results

- Outcome: all five phases are implemented in the Claude, Codex and Pi mirrors. Local `just ci` passed on the final tree (117 passed, 0 failed). GitHub CI had not run on the later commits when this was written.
- Not converged: neither gauntlet run reached `success`. Quarantined design conflicts: the Pi trackedness guard (Resolved decision 6), conduct keeping a stored `schema_version` above 3, `findings-ledger.sh` replaying the promotion rule, and the guarded-prose round state files.
- Decision candidate: record the full heading title, parenthetical included, in `completed_phases`. That removes the twin-heading dependence on the stored index.
- Status stays `In Review` and Completed stays unset until merge.
