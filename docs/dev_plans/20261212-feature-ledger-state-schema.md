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

Verified starting facts (Explore, 2026-12-12, tag `v0.16.1`; corrected by `/review-plan` 2026-12-13):

- The Claude and Codex gauntlet ledger (`lib/convergence-ledger.sh:888-902`) holds `{target, run_id, [review_scope], cap, k, loop_counter, rounds[]}` with **no `schema_version`**. A round stores counts and tallies only; once key-tracking activates it also stores `present_keys`, `claimed_keys`, and root-level `fixed_keys` / `pending_claims` (`ledger-promote.jq:76-98`). These are finding-key hashes, not ids, statuses or commit shas. A claim stays in `pending_claims` until a later full pass shows the key absent, and is dropped if the finding is still present.
- Per-round files already exist beside the ledger: `<run_dir>/round-N/reconciled.json` (findings `{file, line, category, summary}`), `round-N/fixer-report.json` (`claimed: [finding objects]`, `design_deltas`; absent on a clean round), and `round-N/claimed-keys.txt` plus `claimed-findings.jsonl` (the **merged** claim set from the fixer report and the applier manifest, via `claimed-findings.sh`, `SKILL.md:985`). `open-guardrail8.jsonl` is run-level. Key derivation is one place: `scripts/finding-key.sh` (`SKILL.md:813`). Older or errored rounds can lack `reconciled.json` (`SKILL.md:675`).
- The gauntlet **does commit**, and never pushes: the fixer subagent commits its fixes and the trivial-fix applier commits its own (`SKILL.md:833`, `:1025`; `conduct/SKILL.md:404`). No round file records HEAD or those commit shas; only the immutable review scope OIDs are stored.
- Quarantined (design-conflict) findings are persisted only as a count (`quarantine_size`); no round file names them. Guardrail 8 open findings are the one per-finding file (`open-guardrail8.jsonl`).
- Pi already has its own ledger with `schema_version: 1` (`plugins/skein-pi/lib/pi_ledger.py:55-70`; `read()` rejects any other value) in a different shape. Its gates hold per-gate `findings` rows before reconciliation, and the Pi review-gauntlet skill ships no `scripts/` directory. Pi conduct has no state code, only prose (`plugins/skein-pi/skills/conduct/SKILL.md:29,78`).
- Claude conduct state: `schema_version` 1 by default, stamped 2 only when a `ci_parity_*` field is set (`conductor.py:132, 859-868`); loader warns for versions outside `{absent,1,2}` and reads known fields (`conductor.py:741-830`; `SKILL.md:490-494`). On `--resume` the Claude loader resets any status outside `{awaiting_ci_parity, complete, ci_failed}` to `running` (`conductor.py:829-834`). Codex conduct always stamps `STATE_SCHEMA_VERSION = 2` and migrates v1 to v2 (`plugins/skein-codex/skills/conduct/conductor.py:181, 520-600`). The two `conductor.py` files differ, and neither exports a status or field constant.
- Conduct's mid-phase reviewer is optional, one-shot and advisory (`conduct/SKILL.md:256-263`). Its findings (`category`, `severity`, `finding`, `suggestion`, unkeyed) are validated as a list by `schema.parse_report` and then go into the phase's free-text summary; no conductor code stores them.
- Documented status union (`conduct/SKILL.md:457`) omits statuses the code emits (`awaiting_ci_parity`, `ci_failed`, `preflight_fail`). No `awaiting_code_review`, `last_updated` or `session_id` exists. `completed_phases[]` already carries a per-phase `commit_sha`; a rogue-commit phase has a null sha and no-op phases can share one.
- No schema page exists for either state file. `docs/contributor-reference.md` documents the gauntlet `lib/` (lines 67-76) but not a ledger version, and not conduct state.
- Parity: `convergence-ledger.sh`, `ledger-promote.jq` and five other `lib/` files are byte-compared across the Claude and Codex gauntlet (`tests/parity/test-applier-bundle-parity.sh:226`); a new `lib/` file must be registered there. A ledger test pins that `--init` does not write `fixed_keys` / `pending_claims` (`tests/gauntlet/test-convergence-ledger.sh:1445-1463`), and golden ledger vectors there (section 18, about lines 1440-1475) are byte-exact.
- `convergence-ledger.sh` cleans stale run state on `--fresh` and keeps any round directory holding an unrecognised file (`RUN_DIR_OWNED_FILES`, line 156; `round_dir_is_runtime_owned`, line 697).
- `justfile` lists the gauntlet and plugin shell suites one test per line (`gauntlet-tests-b`, `plugin-tests`); `check-ci-coverage` cannot detect an unwired test file.

## Requirements

- Per-finding ledger for review-gauntlet: one record per distinct finding key with `id`, `key`, `status` (`fixed` | `claimed` | `deferred` | `open`, see Resolved decision 9), `round_found`, `round_claimed`, `round_fixed`, `found_at_oid`, `fixed_in_oid`, and `root_cause_key` (optional, nullable, always null in 0.17). Persisted under `.gauntlet/`, rebuildable from the ledger and per-round files, rebuilt on `--resume`. The terminal summary prints the table.
- Conduct records the mid-phase reviewer's findings per phase, attributed to that phase's `commit_sha`, and prints them in one table at the end of a run (Resolved decision 11). It carries no fixed/open status.
- State schema, additive only: conduct `schema_version` 2 → 3 with `last_updated`, optional `session_id`, per-phase `reviewer_findings`, and an informational `awaiting_code_review` field; the gauntlet ledger gains its own `schema_version`. Older files are not rewritten on read: the loader fills defaults in memory and the next save stamps the current version.
- One schema page documents every state file (the gauntlet ledger, `findings.json`, conduct state, the Pi ledger and the Pi derived findings), the version history, the forward-compat rule per reader, and the full status union as actually emitted.
- Claude, Codex and Pi follow the existing mirror rules: Codex half first via `codex:rescue`, then the Claude half aligned in the same commit. Pi conduct has no state code, so it gets prose only. Pi gets the same per-finding table and `findings.json` shape (Phase 4), derived from its own ledger, with its own status subset (Resolved decision 6).
- Every commit passes `just ci`.
- Out of scope: the root-cause stop rule, constraint propagation, branch creation, any orchestrator, spawner, tracker or HTML viewer, a `fan-out` `handoff` mode.

### Execution mode

Run the phases from the main session. The conductor (main session) hands each phase's Codex half to `codex:rescue` first, then dispatches the Claude half; no conduct worker calls `codex:rescue`, so delegation stays one level deep. The Codex half and the Claude half of a phase land in one commit. No phase pushes.

### Resolved decisions (grilled 2026-12-13)

1. **Finding oids** (reopened after `/review-plan`: the gauntlet does commit, and never pushes). A gauntlet finding records `found_at_oid` (HEAD at the start of the round that first found it) and `fixed_in_oid` (HEAD after the fixer and applier commits of the round that claimed it), plus the rounds. The conductor writes a small per-round `round-N/oids.json` (`start_oid`, `end_oid`) in Phase 1; no such record exists today. Findings fixed by one commit share an oid. Conduct findings use the phase's `commit_sha`.
2. **Derived findings file.** `lib/findings-ledger.sh` reads the convergence ledger and the per-round files and never writes either; its only output is `.gauntlet/<ledger-stem>.findings.json` (per-target, like the ledger and the report). `convergence-ledger.sh` still gains `schema_version` at `--init` (Phase 2) and the new run-state file names in its cleanup lists (Phase 1).
3. **`awaiting_code_review`.** An informational boolean field on conduct state, not a `status` value, so the loader's reset of unknown statuses to `running` never touches it and the existing auto-chain into `review-gauntlet` is unchanged. The conductor helper sets it in the same save that records the run's final status, when `/code-review xhigh --fix` is the next human step. It is not cleared by conduct (conduct cannot observe the operator), so the page documents it as stale once the operator has run the review. **Claude only**: the Codex mirror has no `/code-review` step and never writes it. This supersedes the earlier "worker stops" grill decision.
4. **Version stamping.** Claude and Codex conduct both always stamp the current `schema_version` (3) on every save. Claude's lowest-sufficient rule is dropped. A 0.16.1 writer that resumes a v3 file re-stamps its own version; downgrading mid-run is unsupported and the schema page says so.
5. **Finding id.** Identity is the full `key` from `scripts/finding-key.sh`; the display id is `F-<first 6 hex of key>`, extended to 8 characters when two keys in one run collide. `findings.json` stores both.
6. **Pi scope.** Pi gets the same per-finding table and `findings.json` shape, derived from its own ledger (`rounds[].gates[].findings`, deduplicated by key across gates). The Pi ledger shape and `schema_version` 1 are unchanged. Round outcomes gain an optional `claimed` list, the only source of status. Pi has no later-pass confirmation and no persisted quarantine record, so it emits only `claimed` and `open`, never `fixed` or `deferred`; the schema page says so. Pi conduct stays prose only.
7. **Pi finding key.** Pi's review-gauntlet skill has no `scripts/` directory to bundle `finding-key.sh` into, so Phase 4 ports the hash to Python in `pi_findings.py`. A test runs `finding-key.sh` and the Python function on the same fixtures (string and integer `line` values included) and asserts equal keys.
8. **Pi `claimed` persistence.** Phase 4 passes `validate_fixer_result`'s `claimed` into the round outcome given to `PiLedger.append`, validates it as a list of finding objects in `_validate_round`, and updates the Pi SKILL.md step that makes the call. It is a task, not an open question.
9. **Status model.** `fixed` means the key is in the ledger's `fixed_keys` (confirmed absent on a later full pass). `claimed` means the fixer or applier claimed it and no full pass has confirmed it yet (the key is in `pending_claims`). `deferred` means quarantined. `open` is everything else, including a claimed finding that reappeared. Precedence: `fixed`, then `deferred`, then `claimed`, then `open`. The claim set is the merged `round-N/claimed-keys.txt`, never `fixer-report.json` alone, so applier-owned fixes count. A ledger without key-tracking cannot distinguish `fixed` and `claimed`: `findings.json` records `"tracking": false` and the table footnotes it.
10. **Quarantine source.** The gauntlet conductor writes `round-N/quarantine.jsonl` (`key`, `file`, `summary`, `round`; one line per quarantined finding), modelled on `open-guardrail8.jsonl`, in Phase 1. `findings-ledger.sh` reads it. A round from an older run has no such file, so its quarantined findings print `open` and the report footnotes the ledger's `quarantine_size`.
11. **Conduct per-finding summary.** Narrowed to "raised against": at phase completion the orchestrator passes the reviewer's findings (when a reviewer ran) to a conductor helper, which stores `reviewer_findings` on that phase's `completed_phases[]` entry next to its `commit_sha`. A phase with a null `commit_sha` stores null; entries are keyed by phase label, not sha, so no-op phases sharing a sha stay distinct and a resumed run replaces rather than appends. The completion table lists phase, commit and findings, with no status column.
12. **`last_updated` and `session_id`.** `last_updated` is a UTC ISO-8601 timestamp (`YYYY-MM-DDTHH:MM:SSZ`) the conductor helper stamps on every save. `session_id` is optional: the Claude helper copies `CLAUDE_CODE_SESSION_ID` when set and omits the field otherwise; the Codex helper omits it (no verified source). The environment variable name was observed in a Claude Code process, not taken from a documented contract, so a test pins only "present when set, absent when unset", and the page names it as best-effort.

Gates differ by harness, so the three do not share one findings input: the Claude gauntlet shells out to `codex exec` for its adversarial gate (`review-gauntlet/SKILL.md:230-235`), the Codex mirror runs its own adversarial gate through `native_gates.py` on Codex's model (`skein-codex .../SKILL.md:325`), and the Pi skill has no adversarial gate (its gates are probed Pi-native ones, `plugins/skein-pi/lib/review_gauntlet.py`). Each harness derives findings from its own round data.

## Review Focus

- Byte-identity of the Claude/Codex gauntlet `lib/` files and registration of any new file in `GAUNTLET_LIB_PARITY_FILES` (including the enumeration half of `test-applier-bundle-parity.sh`).
- The no-field-pollution test at `test-convergence-ledger.sh:1445-1463`, the golden ledger vectors there, and the pre-change ledger-file test (~1481): adding `schema_version` must not break resume of a 0.16.1 ledger.
- The status model (Resolved decision 9) against the ledger's own promotion rule in `ledger-promote.jq`: the table must never print `fixed` for a finding the ledger still holds as pending.
- The forward-compat contract (`conduct/SKILL.md:490-494`) and the Claude-vs-Codex stamping divergence.
- Decision records that apply: `docs/decisions/20261130-hard-handback-when-no-tests-resolve.md` (conduct, Claude and Codex) and `20261128-no-push-before-the-gate.md` (all three skill trees; this plan adds commits to no push path).
- Documented-vs-emitted status drift in conduct's state section.

## Implementation Checklist

### Phase 1: Per-finding ledger for review-gauntlet

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/findings-ledger.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, tests/parity/test-applier-bundle-parity.sh, justfile, docs/contributor-reference.md`
**Test files:** `tests/gauntlet/test-findings-ledger.sh, tests/gauntlet/fixtures/findings-ledger/*`
**Test command:** `bash tests/gauntlet/test-findings-ledger.sh && bash tests/parity/test-applier-bundle-parity.sh && just gauntlet-tests`
**Goal:** The per-finding record is derivable from the ledger and the per-round files, read-only, so it can be rebuilt and never becomes a second source of truth.

- Conductor prose (both SKILL.md): write `round-N/oids.json` (`start_oid` at round start, `end_oid` after the fixer and applier commits) and `round-N/quarantine.jsonl` (Resolved decision 10). Confirm the applier manifest's recorded commit sha is the same value as `end_oid` when the applier commits; if they can differ, `end_oid` is HEAD after both.
- Add `lib/findings-ledger.sh` (identical in both mirrors, registered in `GAUNTLET_LIB_PARITY_FILES`): reads `<ledger>`, `round-N/reconciled.json`, `claimed-keys.txt`, `quarantine.jsonl` and `oids.json`, and writes `.gauntlet/<ledger-stem>.findings.json`: `{schema_version, tracking, skipped_rounds, findings: [{id, key, status, round_found, round_claimed, round_fixed, found_at_oid, fixed_in_oid, root_cause_key}]}` per Resolved decisions 1, 5, 9 and 10. A `--table` mode prints the markdown table from the persisted file.
- Missing-file rules: an absent `reconciled.json` (legacy or errored round) skips that round and increments `skipped_rounds`; an absent `fixer-report.json`, `claimed-keys.txt`, `quarantine.jsonl` or `oids.json` means no claims, no quarantine or null oids for that round; a present file that is not valid JSON or JSONL is an error (non-zero exit). On error the terminal summary falls back to the existing prose and names the error; it never prints a partial table.
- Register `<ledger-stem>.findings.json`, `oids.json` and `quarantine.jsonl` in `convergence-ledger.sh`'s run-state cleanup (`RUN_DIR_OWNED_FILES` and `round_dir_is_runtime_owned`; confirm which list covers a run-level file and which a round-level file) so `--fresh` removes them.
- Terminal summary (`SKILL.md:659`, reached by every terminal token; error exits skip it): run `findings-ledger.sh`, print the table in place of the prose "findings fixed per round", and rebuild on `--resume`. `render-report.py` is not edited; if the hook output must carry the table, Phase 1 stops and hands back, since that needs `just bundle-appliers` and bundled-copy regeneration.
- Docs inside this phase: `docs/contributor-reference.md` lib count 7 → 8 and its `lib/` list; the gauntlet SKILL.md notes the new files.
- Register `test-findings-ledger.sh` in `justfile` `gauntlet-tests-b`.
- Fixture tests: one fixed, one claimed, one deferred and one open finding across rounds; a claimed finding that reappears prints `open`; a claim that exists only in `claimed-keys.txt` (applier-owned) prints `claimed`; a `fixed_keys` entry prints `fixed`; `found_at_oid` and `fixed_in_oid` from `oids.json`; two keys sharing a 6-hex prefix get 8-hex ids; a clean round with no `fixer-report.json`; a legacy round with no `reconciled.json` counts in `skipped_rounds`; an older run with no `quarantine.jsonl` prints `open`; malformed JSON exits non-zero; a ledger without key-tracking writes `tracking: false`; `--fresh` removes `findings.json`, `oids.json` and `quarantine.jsonl`; rebuild from scratch is byte-equal to the persisted file; a 0.16.1-style ledger with no findings file resumes.

### Phase 2: Versioned state schema for the gauntlet ledger and conduct

**Impl files:** `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `tests/gauntlet/test-convergence-ledger.sh, plugins/skein/skills/conduct/tests/test_schema_migration.py, plugins/skein-codex/skills/conduct/tests/test_schema_migration.py, plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py, plugins/skein/skills/conduct/tests/test_conductor_harness.py, plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py`
**Test command:** `bash tests/gauntlet/test-convergence-ledger.sh && just pytest-tests && just gauntlet-tests`
**Goal:** Additive fields only; a state or ledger file written by 0.16.1 loads unchanged, and a newer file never breaks an older reader beyond the existing one-shot warning.

- Gauntlet ledger: `--init` writes `schema_version: 2` (an absent field reads as 1); `--init` stays free of `fixed_keys` / `pending_claims`. A non-integer value is an error; a value above the known maximum warns once on stderr and reads known fields, matching conduct. Update the golden ledger vectors in `test-convergence-ledger.sh` (section 18) and document the field in both gauntlet SKILL.md files.
- Conduct: `_STATE_SCHEMA_VERSION` / `STATE_SCHEMA_VERSION` to 3, stamped on every save by both runtimes (Resolved decision 4). The v3 field set is declared here once: `last_updated`, `session_id` (optional), `awaiting_code_review` (Claude only), and `completed_phases[].reviewer_findings` (filled by Phase 3). Add them to the allowed keys, with in-memory defaults for old files, and to the known-version set in the loader and the Codex migration. `last_updated` and `session_id` follow Resolved decision 12.
- Export module-level `PERSISTED_STATUSES` and `STATE_FIELDS` from each `conductor.py` (the code-side source the Phase 5 drift test compares against); the status union in each conduct `SKILL.md` lists every status the code emits, including `awaiting_ci_parity`, `ci_failed` and `preflight_fail`.
- Update the tests that pin version 2 (`test_conductor_harness.py` in both mirrors and any `schema_version == 2` assertion in `test_schema_migration.py` / `test_state.py`).
- Tests: v1 and v2 state load and, after a save, are stamped 3 with the old fields intact; v3 written and read; an unknown future version warns once and reads known fields; `last_updated` is present and ISO-8601 after a save; `session_id` is present when `CLAUDE_CODE_SESSION_ID` is set and absent otherwise (Claude), always absent (Codex); `awaiting_code_review` is set at run end on Claude, never on Codex, and does not change `status`; a ledger without `schema_version` resumes; an invalid ledger version errors; a future ledger version warns once.

### Phase 3: Conduct reviewer findings per phase

**Impl files:** `plugins/skein/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/conductor.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md`
**Test files:** `plugins/skein/skills/conduct/tests/test_state.py, plugins/skein-codex/skills/conduct/tests/test_state.py`
**Test command:** `just pytest-tests`
**Goal:** The end-of-run table says which phase and which commit each reviewer finding was raised against, from the report conduct already validates.

- Add a conductor helper that stores the validated reviewer `findings` on the phase's `completed_phases[]` entry (`reviewer_findings`, declared in Phase 2), keyed by phase label, idempotent on resume. Update each conduct `SKILL.md` Step 7 / phase-completion text so the orchestrator passes the findings when a reviewer ran. Print one table at completion: phase, `commit_sha` (or `-`), count, and each finding's category and severity.
- The reviewer stays advisory: it never blocks a phase, and a phase with no reviewer or no findings stores an empty list.
- Tests: findings across two phases attributed to the right `commit_sha`; a phase with no reviewer; a phase with a null `commit_sha`; two no-op phases sharing a sha stay distinct; a resumed run does not duplicate entries.

### Phase 4: Pi per-finding table

**Impl files:** `plugins/skein-pi/lib/pi_findings.py, plugins/skein-pi/lib/pi_ledger.py, plugins/skein-pi/skills/review-gauntlet/SKILL.md, plugins/skein-pi/skills/conduct/SKILL.md, justfile`
**Test files:** `tests/pi/test_gate_capabilities.py, tests/pi/test_pi_findings.py`
**Test command:** `just pi-tests`
**Goal:** Pi derives the same per-finding records as the Claude/Codex gauntlet from its own ledger, with the ledger shape and `schema_version` 1 unchanged, so a 0.16.1 Pi ledger still reads.

- Add `pi_findings.py`: derive `findings.json` (same fields and `F-<hex>` ids as Phase 1) from `rounds[].gates[].findings`, deduplicated by key across gates, plus each round's optional `claimed`. Status is `claimed` when claimed and `open` otherwise (Resolved decision 6). It carries a Python port of the `finding-key.sh` hash (Resolved decision 7).
- Persist `claimed` in the round outcome passed to `PiLedger.append`, validated in `_validate_round` as a list of finding objects (Resolved decision 8), and update the Pi SKILL.md step that calls it. Pi conduct: prose pointer only, no state code.
- Tests: key equality with `finding-key.sh` on shared fixtures, including a string and an integer `line`; the same finding in two gates yields one record; a claimed finding is `claimed`, an unclaimed one `open`; a Pi ledger written without `claimed` (0.16.1) still reads and derives all-`open`; `read()` still rejects a version other than 1; a malformed `claimed` is rejected. Register the new test in `justfile` if `pi-tests` lists tests by hand.
- Phases 1-3 do not depend on this phase.

### Phase 5: Schema page and docs

**Impl files:** `docs/state-schema.md, docs/contributor-reference.md, docs/dev_plans/README.md, AGENTS.md, CHANGELOG.md, justfile`
**Test files:** `tests/plugin/test-state-schema-doc.sh`
**Test command:** `bash tests/plugin/test-state-schema-doc.sh && just ci`
**Goal:** One page is the contract for outside tools, and a test keeps its field and status lists in step with what the code writes.

- Write `docs/state-schema.md`: every state file (gauntlet ledger, `findings.json`, conduct state, Pi ledger, Pi derived findings), per-version field tables, the forward-compat rule per reader (Pi rejects any version but 1; conduct and the gauntlet ledger warn once and read known fields), the emitted status union, `awaiting_code_review` as informational and possibly stale, `session_id` as best-effort, the unsupported mid-run downgrade, and what is explicitly not promised. Field and status tables sit in fenced blocks the test can parse.
- `tests/plugin/test-state-schema-doc.sh` imports each `conductor.py` (`PERSISTED_STATUSES`, `STATE_FIELDS`), reads the gauntlet `--init` output and the Pi ledger and `pi_findings.py` constants, and fails when the page's fenced lists differ.
- Link the page from `docs/contributor-reference.md` and `AGENTS.md`; add an `Unreleased` changelog entry (the version bump belongs to the release-bearing PR, not this one); move this plan's `docs/dev_plans/README.md` row when it ships. Register the test in `justfile` `plugin-tests` so `check-ci-coverage` and `just ci` run it.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/review-gauntlet/SKILL.md`, `plugins/skein-codex/skills/review-gauntlet/SKILL.md` - write `oids.json` and `quarantine.jsonl`, call `findings-ledger.sh` at the terminal summary, document the ledger `schema_version` and the new files.
- `plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh` and its Codex copy - `schema_version` at `--init`; cleanup lists for the new run-state files; both copies stay byte-identical.
- `plugins/skein/skills/conduct/conductor.py`, `plugins/skein-codex/skills/conduct/conductor.py` - version 3, new fields, exported constants, reviewer-findings helper.
- `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md` - state section, status union, reviewer-findings hand-off.
- `plugins/skein-pi/lib/pi_ledger.py` (optional validated `claimed` per round), `plugins/skein-pi/skills/review-gauntlet/SKILL.md` - Phase 4; `plugins/skein-pi/skills/conduct/SKILL.md` - prose pointer only.
- `tests/parity/test-applier-bundle-parity.sh` - register the new `lib/` file.
- `justfile` - register the new shell tests (`gauntlet-tests-b`, `plugin-tests`, and `pi-tests` if hand-listed).
- Existing tests updated: `tests/gauntlet/test-convergence-ledger.sh` (golden vectors), `test_conductor_harness.py` in both conduct mirrors.
- `docs/contributor-reference.md`, `AGENTS.md`, `CHANGELOG.md`, `docs/dev_plans/README.md`.

### New Files to Create
- `plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh` and the byte-identical Codex copy.
- `docs/state-schema.md` - the schema contract page.
- `plugins/skein-pi/lib/pi_findings.py` - Pi's per-finding derivation (Phase 4).
- `tests/gauntlet/test-findings-ledger.sh` and fixtures; `tests/pi/test_pi_findings.py`; `tests/plugin/test-state-schema-doc.sh`.

### Architecture Decisions
- Derive, don't mutate: the findings file is rebuilt from the ledger and per-round files, so the byte-identical ledger write path stays small (Resolved decision 2). The two new per-round writes (`oids.json`, `quarantine.jsonl`) are conductor-owned run state, registered for `--fresh` cleanup.
- Additive-only schema: an absent field means "unknown" and old files are never rewritten on read; one documented page, not per-skill prose, is the external contract. The Pi ledger gains one optional key and keeps `schema_version` 1.
- Both conduct runtimes always stamp the current version (Resolved decision 4); the two runtimes never share a state file.
- `root_cause_key` ships null and unused. Adding a field later is also additive, so it is kept only so outside tools see one stable record shape from the first release.

### Dependencies
- None new. `jq` and `bash` for the gauntlet lib; Python standard library for conduct and Pi; test tooling as in the existing recipes (`uv run --with pytest`).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Round files to findings file | gauntlet conductor (`reconciled.json`, `claimed-keys.txt`, `fixer-report.json`, `oids.json`, `quarantine.jsonl`) and `convergence-ledger.sh` (`fixed_keys`, `pending_claims`) | `findings-ledger.sh` (Phase 1) | Reads them read-only. Absent `reconciled.json` skips the round; absent claim, quarantine or oid files mean none; an unparseable file is an error and the summary falls back to prose |
| Findings file to report | `findings-ledger.sh` | gauntlet terminal summary (`--table`) | The table is rendered from the persisted file; rebuild yields byte-equal output. `render-report.py` is not a consumer |
| Reviewer report to phase entry | conduct orchestrator (validated report `findings`) | conductor helper (Phase 3) | Stored on the phase's `completed_phases[]` entry by phase label next to its `commit_sha`; raised against, not closed by |
| State writers to schema page | both conduct runtimes, `convergence-ledger.sh`, `pi_ledger.py`, `pi_findings.py` | `docs/state-schema.md` and its test (Phase 5) | The page's fenced field and status lists equal `PERSISTED_STATUSES` / `STATE_FIELDS` and the other code-side sources |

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
    C->>C: write oids.json start_oid
    C->>F: dispatch fix
    F-->>C: commits, claimed list
    C->>C: write reconciled, claimed-keys, quarantine, oids end_oid
    C->>L: record round
  end
  C->>G: terminal summary (every terminal token)
  G-->>C: findings.json and table
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| Round files | each gauntlet round | findings, claims, HEAD oids | persisted under the run dir; removed by `--fresh` | within the conductor's turn |
| Ledger record | after each round | counts, present, claimed keys | persisted in the ledger; `fixed_keys` promoted on a later full pass | within the conductor's turn |
| Findings file | terminal summary on every terminal token (`success`, `success_with_quarantine`, `regression`, `cap`, `non-converge`, and exit-5 reports of a terminal ledger) | ledger plus round files, read-only | `findings.json` rewritten each time; error exits skip it | end of the gauntlet run |
| Reviewer findings | conduct phase completion | validated report findings | stored on the phase entry in conduct state | after each phase |
| Conduct run end | all phases done | final status | `awaiting_code_review` set on Claude, `last_updated` stamped on every save | end of the conduct run |
| Pi findings | Pi terminal summary | `rounds[].gates[].findings`, `claimed` | derived each time; the Pi ledger is not rewritten | end of the Pi run |

## Testing Notes

### Test Approach
- Shell fixture tests for the findings ledger (Phase 1) and ledger `schema_version` (Phase 2), pytest for conduct state in both mirrors and for Pi, a doc-vs-code test for the schema page (the code-side sources are the exported conductor constants, the ledger `--init` output and the Pi modules).
- Each phase's test command also runs the suites that pin the SKILL.md regions it edits (`just gauntlet-tests` for the gauntlet, `just pytest-tests` for conduct, `just pi-tests` for Pi).
- `just ci` per commit; a full run is backgrounded and monitored.

### Test Results
- Not run yet.

### Edge Cases Tested
- Ledger from 0.16.1 with no `schema_version` and no findings file resumes; a ledger without key-tracking writes `tracking: false`.
- Conduct state at v1 and v2 loads and is stamped 3 on the next save; v3 read by the known-version set; a future version warns once.
- A claimed finding that reappears is `open`; one in `fixed_keys` is `fixed`; a quarantined finding with a `quarantine.jsonl` line is `deferred`, and without one prints `open` with a footnote.
- Clean round (no `fixer-report.json`), legacy round (no `reconciled.json`), and a corrupt round file.

## Acceptance Criteria

- A finished gauntlet run prints a per-finding table (id, status, round found and claimed, `found_at_oid`, `fixed_in_oid`), never prints `fixed` for a finding the ledger still holds as pending, and the same table is rebuilt identically by `--resume`.
- A finished conduct run prints the reviewer findings per phase, attributed to each phase's `commit_sha`.
- Conduct state is `schema_version` 3 with `last_updated`, `session_id` (when available), per-phase `reviewer_findings` and `awaiting_code_review` (Claude) handled; the gauntlet ledger carries `schema_version`; 0.16.1 state and ledger files still load.
- `docs/state-schema.md` documents every state file, and a test fails when its field or status lists drift from the code.
- Claude, Codex and Pi mirrors updated as scoped (Pi per Resolved decision 6); `check-sync` and the parity tests pass; the new shell tests run under `just ci`.
- `just ci` green on every commit; code reviewed and documentation updated.

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Per-finding ledger for review-gauntlet
- [ ] Phase 2: Versioned state schema for the gauntlet ledger and conduct
- [ ] Phase 3: Conduct reviewer findings per phase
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
