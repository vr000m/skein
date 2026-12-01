# Task: fan-out hardening

**Status**: Shipped (PR #70)
**Component**: planning-skills
**Assigned to**: Claude (Codex half via codex:rescue)
**Priority**: Medium
**Branch**: feature/fanout-hardening
**Created**: 2026-11-30
**Completed**: 2026-12-01
**Review Gates**: none

## Objective

Close the fan-out items deferred from PR #68: unguarded record code, a slug truncation bug that also blocks long titles at `setup`, an undocumented Git floor, possibly over-long paths, and duplicated `repo_root` derivation.

## Context

PR #68 (`docs/dev_plans/20261127-feature-cadence-alignment.md`) moved fan-out publication and run records into `fan-out.sh`. The review gauntlet hit its round cap with these items open. The run-record format (`v=1`) was introduced by that PR and is **not in any release tag** (verified: the `v0.13.0` tag has no `fanout_write_record`; no tag contains the merge that added it).

"Released" in this plan means **tagged**. While `v=1` is untagged, changes to `slugify`, the task-slug helper and the branch/path functions can land without a `v=` bump or migration. Two caveats are handled, not ignored:
- Installs that track `main` (README `--ref main`; the Codex cache already holds a byte-identical `v=1` build) may hold `v=1` records. A record that stops validating after this work fails closed, and `cleanup` lists it for manual removal. The CHANGELOG tells users to finish in-flight fan-out runs before updating.
- A pre-merge check, `git tag --contains <commit that introduced fanout_write_record>`, must print nothing. If a tag contains `v=1`, or Phase 3 changes the digest, `v=` is bumped (see Constraints).

## Requirements

1. **Parity guard covers `fanout_plan_sha256`, and stops being a hand-kept list.** Add `fanout_plan_sha256` to `RECORD_FUNCTIONS` in `tests/parity/test-fanout-record-parity.sh` (30 names today; it is defined at `fan-out.sh:131` Claude / `:145` Codex and called by `fanout_snapshot_plan`). Add `cmd_status` and `command_supports_effort` (byte-identical today). Invert the guard so it fails on any column-zero function in either `fan-out.sh` that is neither listed nor in an explicit exempt list limited to `usage`, `cmd_spawn` and `cmd_cancel` (the genuinely divergent ones). The mutant loop then covers every listed name; add named mutants for `fanout_plan_sha256` and for an unlisted new function.
2. **Slug budget and truncation.** The task slug is `<id>-<title slug>` and `setup` requires the whole slug to be a fixed point of `slugify` (at most 50 characters). Today a title slug of 49 or more characters is refused at `fan-out.sh:786` ("would be rewritten by slugify"), and re-stripping after `cut -c1-50` alone does not fix it (reproduced: the re-stripped 51-character composite still differs from its 50-character rewrite). So:
   - Add one helper, used by both `fanout_task_record` (`:123`) and `cmd_tasks` (`:378`), that derives the task slug: slugify the title with a budget of `50 - len(id) - 1`, strip a trailing hyphen, then compose `<id>-<title slug>`. List it in `RECORD_FUNCTIONS`.
   - `slugify` also re-strips a trailing hyphen after the cut (reproduced: a long title yields `implement-the-very-long-task-title-that-goes-past-`).
   - Empty titles, decided: a bare `- [ ]` is not a checklist item (the parser at `:100` needs whitespace after `]`) and keeps taking no ordinal. `- [ ] ` (trailing space) and `- [ ] ???` derive an empty title slug; `tasks` and `setup` both refuse them with the existing slug error and a non-zero exit, so `tasks` never prints `N-`.
3. **Git floor is stated and enforced.** `git worktree list -z` (`fanout_primary_root`, Claude `:431`, Codex `:445`) needs Git 2.36: verified at review time against Git's 2.36.0 release notes (`-z` added to `git worktree list --porcelain`; `--path-format` is 2.31 and `--show-current` 2.22, both below it). The repo states no floor anywhere (README, AGENTS.md, SKILL.md, scripts).
   - Add one named function `fanout_require_git_floor`, byte-identical in both mirrors and listed in `RECORD_FUNCTIONS`. It parses the first two numeric fields of `git --version` (vendor and rc suffixes ignored), compares them numerically (2.9 is below 2.36), fails closed on an unparsable string, and names the floor in its message.
   - Each command function that reaches `fanout_primary_root` (`inventory`, `publish`, `merge`, `setup`, `cleanup`, `primary-root`) calls it as its first statement, so the version message wins over slug refusals and over the generic "cannot locate main checkout" refusal. `tasks`, `help` and `usage` do not call it.
   - Document the floor in README, AGENTS.md and the decision record's Consequences. The non-`-z` call in `cmd_cleanup` (`:1220` / `:1247`) is reviewed in the same pass and its outcome recorded in Findings.
4. **Digest/path length.** Measure before changing. Figures from review (recompute after the Requirement 2 helper): longest derived branch 174 characters, record file name 171, worktree directory name `<repo basename> + 124`, which passes NAME_MAX 255 only for a basename over 131 bytes. Decision rule: a real overflow is any derived name above 255 bytes for a repo basename of 100 characters or fewer. Also measure total path length against PATH_MAX for a typical worktree location. If the rule is met, shorten the digest (for example 16 hex) in `fanout_branch_for` and `fanout_path_for` (this bumps `v=`); otherwise record "measured, no change" and close the item.
5. **`fan-out.sh primary-root` subcommand.** Takes no arguments, writes nothing, and prints the main checkout (what the state file's `repo_root` needs): `fanout_checkout_root` then `fanout_primary_root`, exactly as `cmd_cleanup` does (`:1196-1197`), after `fanout_require_git_floor`. It is not the checkout root that `tasks` and `setup` take as `REPO_ROOT`; in a linked worktree the two differ, and SKILL.md in both mirrors says its output feeds only the state file's `repo_root` (Claude SKILL.md `:204`, `:220-226`; Codex `:212`, `:230-234`). The conductor still copies the value, so this gives one derivation, not one source of truth: `cmd_cleanup`'s `-ef` check (`:1198`) stays as the backstop.

Constraints:
- Run-record code stays byte-identical across the Claude and Codex `fan-out.sh` (`tests/parity/test-fanout-record-parity.sh`). Author the Codex half first via `codex:rescue`, then align Claude in the same commit. Path anchors (`${CLAUDE_PLUGIN_ROOT}` vs `"$SKILL_DIR"`) are never collapsed.
- No `v=` bump for the slug fix and the task-slug helper while `v=1` is untagged (see Context). The decision record's "Record upgrades" bullet and `AGENTS.md:57` currently say any `slugify` change bumps `v=` with no exception; Phase 1 amends both to say `v=1` denotes the corrected `slugify` because no tagged build wrote `v=1`. A digest change (Requirement 4), or a tag that contains `v=1`, bumps `v=`.
- `tests/parity/test-no-ungated-push.sh` pins `git push` counts; this plan adds no push.
- Pi has no fan-out; nothing to change there.

## Review Focus

- The re-strip and the budgeted helper change no stored task slug: the old and new fixed points are identical, so the consumers at `:472`, `:517` and `:786` accept the same set. The one changed consumer is `base_slug` in `fanout_branch_for` (`:397`): a base name with a hyphen at character 50 derives a different branch and record name, and a record the current main build wrote for such a base then fails `fanout_read_record` closed. Check this, and add a slug-guard case for a long base name with a hyphen at the cut.
- Requirement 3 interacts with `fanout_primary_root` failing closed: a Git below the floor must give the version message, not the generic "cannot locate main checkout" refusal. Add a negative assertion for the generic text.
- Requirement 5 adds a subcommand to the `case "$cmd"` dispatch and the `usage()` text; both mirrors' usage text differs in the header, so edit each in place. Add assertions that `help` lists `primary-root` in each mirror.
- `fanout_plan_sha256` uses `shasum -a 256`; this holds: `fanout_base_digest` (`:392`) already uses the same call. Record it in Findings.

## Implementation Checklist

Phase tasks are plain bullets; completion lives in `## Progress` below the marker.

### Phase 1: Parity guard, slug budget and record policy (items 1, 2)

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, tests/parity/test-fanout-record-parity.sh, docs/decisions/20261128-no-push-before-the-gate.md, AGENTS.md`
**Test files:** `tests/plugin/test-fanout-slug-guard.sh, tests/plugin/test-fanout-slug-guard-codex.sh, tests/parity/test-fanout-record-parity.sh, plugins/skein-codex/skills/fan-out/tests/test_cadence.py, plugins/skein/skills/fan-out/tests/test_cadence.py`
**Test command:** `bash tests/parity/test-fanout-record-parity.sh && bash tests/plugin/test-fanout-slug-guard.sh && bash tests/plugin/test-fanout-slug-guard-codex.sh && uv run --with pytest pytest plugins/skein-codex/skills/fan-out -q && uv run --with pytest pytest plugins/skein/skills/fan-out -q && just check-decisions`
**Goal:** Every record function is drift-guarded, and every title, however long, derives a task slug that passes the setup fixed point with no trailing hyphen and no empty suffix.

- Red-proof first: add each new case and run it against the phase-base `fan-out.sh`, recording each failure in Findings. Conduct may run the implementer before the test-writer, so the proof, not the order, is the requirement. Cases: a 60-character title through `setup --plan` (one- and two-digit ids); title slugs of 48, 49, 50 and 51 characters; bare `- [ ]`, `- [ ] ` and `- [ ] ???` through both `tasks` and `setup`; a non-ASCII title that slugifies to empty; a long base name with a hyphen at the cut; named mutants for `fanout_plan_sha256` and for an unlisted new function. `- [ ] ???` in `setup` already passes today (existing case k13), so it is a regression case, not a failing-first one.
- Codex half first: the task-slug helper, the re-strip in `slugify`, the inverted guard and the `RECORD_FUNCTIONS` additions; then copy to Claude and re-run the byte-identity guard.
- Sweep the slug consumers (Claude `:123`, `:378`, `:397`, `:472`, `:517`, `:771`, `:786`, `fanout_worktree_is_ours` `:253` Claude / `:267` Codex) and record the result in Findings.
- Amend the decision record (a `Revised` line and the "Record upgrades" bullet) and `AGENTS.md:57` as stated in Constraints. Add the CHANGELOG warning for main-tracking installs.
- Pre-merge: run `git tag --contains <commit that introduced fanout_write_record>` and list `<git-common-dir>/skein-fanout/*.rec` in a scratch repo; record both in Findings.

### Phase 2: Git floor and primary-root subcommand (items 3, 5)

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, plugins/skein-codex/skills/fan-out/SKILL.md, plugins/skein/skills/fan-out/SKILL.md, tests/parity/test-fanout-record-parity.sh, tests/parity/test-fanout-no-push.sh, README.md, AGENTS.md, docs/decisions/20261128-no-push-before-the-gate.md`
**Test files:** `plugins/skein-codex/skills/fan-out/tests/test_cadence.py, plugins/skein/skills/fan-out/tests/test_cadence.py, tests/parity/test-fanout-record-parity.sh, tests/parity/test-fanout-no-push.sh, tests/plugin/test-fanout-slug-guard.sh, tests/plugin/test-fanout-slug-guard-codex.sh`
**Test command:** `uv run --with pytest pytest plugins/skein-codex/skills/fan-out -q && uv run --with pytest pytest plugins/skein/skills/fan-out -q && bash tests/parity/test-fanout-record-parity.sh && bash tests/parity/test-fanout-no-push.sh && bash tests/plugin/test-fanout-slug-guard.sh && bash tests/plugin/test-fanout-slug-guard-codex.sh && just check-decisions`
**Goal:** A Git below the floor fails early with a named version message; `repo_root` has one derivation, the script, and the conductor copies it.

- Record the 2.36 floor source (Git 2.36.0 release notes) in Findings. A test ties the floor value in both scripts to the value in README and the decision record.
- `fanout_require_git_floor` and its calls as stated in Requirement 3. Stub-`git` cases: 2.9.x (numeric, not string, comparison), 2.35.9 refused, 2.36.0 accepted, `2.39.3 (Apple Git-146)`, `2.40.0.windows.1`, `2.37.0-rc1`, an unparsable string (fails closed). Assert the message names the floor and does not contain "cannot locate main checkout". `tasks` and `--help` are unaffected.
- `primary-root`: add to the dispatch and `usage()` in both mirrors. Tests give an expected path per layout: main checkout (itself), linked worktree (the main checkout), submodule; refusal cases from the existing suite (a `--separate-git-dir` linked worktree, a bare-linked worktree); a linked-worktree case showing `setup` keeps the linked checkout's base branch.
- Replace the manual-derivation prose in both SKILL.md files with a call to `primary-root` and the "feeds only the state file" sentence; pin that prose and the `help` listing in `test-fanout-no-push.sh` with named mutants. Keep the cleanup `-ef` backstop.
- Add `fanout_require_git_floor` and the `primary-root` body to `RECORD_FUNCTIONS` with named mutants; the inverted guard makes any omission fail.
- Document the floor in `README.md`, `AGENTS.md` and the decision record's Consequences, and rewrite the Known-limits sentence that says the model writes `repo_root` from SKILL.md prose.

### Phase 3: Path length measurement (item 4) and docs

**Impl files:** `plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/fan-out.sh, docs/decisions/20261128-no-push-before-the-gate.md, CHANGELOG.md, docs/dev_plans/README.md`
**Test files:** `tests/plugin/test-fanout-slug-guard.sh, tests/plugin/test-fanout-slug-guard-codex.sh, tests/parity/test-fanout-record-parity.sh, plugins/skein-codex/skills/fan-out/tests/test_cadence.py, plugins/skein/skills/fan-out/tests/test_cadence.py`
**Test command:** `bash tests/parity/test-fanout-record-parity.sh && bash tests/plugin/test-fanout-slug-guard.sh && bash tests/plugin/test-fanout-slug-guard-codex.sh && uv run --with pytest pytest plugins/skein-codex/skills/fan-out -q && uv run --with pytest pytest plugins/skein/skills/fan-out -q && just check-decisions`
**Goal:** The path-length decision is measured and recorded; docs match the final behaviour.

- Measure worst-case branch, worktree directory and record file name lengths against NAME_MAX 255, and a typical worktree path against PATH_MAX, after the Phase 1 helper; write the numbers into Findings and apply the Requirement 4 decision rule.
- If a real overflow exists: shorten the digest in `fanout_branch_for` / `fanout_path_for` (Codex first), bump `v=`, update the parity mutants and slug-guard tests. Otherwise record "measured, no change".
- CHANGELOG entries (including the main-tracking-install warning); decision record `Revised` line for Phases 2 and 3; index row.

## Technical Specifications

### Files to Modify
- `plugins/skein-codex/skills/fan-out/fan-out.sh`, `plugins/skein/skills/fan-out/fan-out.sh` — `slugify`, the task-slug helper, `fanout_require_git_floor`, `primary-root` subcommand and usage; digest only if Phase 3 finds an overflow.
- `plugins/skein-codex/skills/fan-out/SKILL.md`, `plugins/skein/skills/fan-out/SKILL.md` — `repo_root` prose replaced by `primary-root`.
- `tests/parity/test-fanout-record-parity.sh` — `RECORD_FUNCTIONS`, the inverted completeness check and named mutants; `tests/parity/test-fanout-no-push.sh` — SKILL.md prose and `help` assertions.
- `tests/plugin/test-fanout-slug-guard.sh`, `tests/plugin/test-fanout-slug-guard-codex.sh`, both mirrors' `tests/test_cadence.py` — new cases.
- `docs/decisions/20261128-no-push-before-the-gate.md` (Phase 1: `Revised` and "Record upgrades"; Phase 2: Consequences and Known limits), `AGENTS.md` (line 57 in Phase 1; the floor in Phase 2), `README.md` (Phase 2), `CHANGELOG.md`, `docs/dev_plans/README.md`.

### Architecture Decisions
- Fix `slugify` and add the task-slug helper now, inside the untagged `v=1` window, rather than bumping to `v=2`; change the digest only if Phase 3 measures an overflow, and bump `v=` if it does.
- The Git floor is one named, parity-guarded function called first by each command function that reaches `fanout_primary_root`; it parses the version string rather than probing for a failure code, so the message can name the floor.
- `primary-root` prints the main checkout only and writes nothing; it reuses `fanout_primary_root` so there is one derivation, and `cleanup`'s `-ef` check stays.
- Item 4 is measure-first; closing it as "no change" is an acceptable outcome.

### Dependencies
- Git 2.36 (verified from the 2.36.0 release notes); local Git is 2.56.1. `shasum`, `awk`, `sed`, `tr`, `cut` already assumed. No `pyproject.toml` at the repo root; Python tests run through `uv run --with pytest`, one invocation per mirror because both ship `tests/test_cadence.py` under one module name (`justfile` `pytest-tests`).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `fanout_primary_root` ↔ SKILL.md state file | Phase 2 `primary-root` | conductor prose writing `repo_root` | value copied from the script and used only for the state file; `cleanup` still refuses a mismatch |
| `slugify` + task-slug helper ↔ record/branch/path functions | Phase 1 | `fanout_branch_for`, `fanout_path_for`, `cmd_setup`, `cmd_tasks` | slug alphabet `[a-z0-9-]`, whole task slug at most 50 characters, no trailing hyphen, setup fixed point holds |
| `fanout_require_git_floor` ↔ command functions | Phase 2 | `inventory`, `publish`, `merge`, `setup`, `cleanup`, `primary-root` | called first; version message wins over slug and layout refusals |
| Claude ↔ Codex record code | Phase 1-3 | `test-fanout-record-parity.sh` | bodies byte-identical for every name in `RECORD_FUNCTIONS`; any unlisted function outside the exempt list fails the guard |

## Testing Notes

### Test Approach
- [x] Parity: named mutants on `fanout_plan_sha256` and an unlisted function; guard stays green after Codex→Claude copy
- [x] Slug guard: 60-character title (one- and two-digit ids), title slugs of 48/49/50/51 characters, `- [ ]` / `- [x] ` / `- [x] ???` through `tasks` and `setup`, both mirrors
- [x] Version check with stubbed `git` (see Phase 2 cases); `--help` and `tasks` unaffected
- [x] `primary-root` output per layout (main checkout, linked worktree, submodule) and the refusal layouts; `setup` base branch in a linked worktree
- [x] SKILL.md prose and `help` assertions in `test-fanout-no-push.sh`
- [x] `just ci` in the background with a Monitor before the push gate

### Edge Cases (each is a task in the phase named above)
- [x] Task slug of exactly 50 and 51 characters, including the id prefix, with a hyphen on the cut boundary (Phase 1)
- [x] Non-ASCII title slugifying to empty (Phase 1)
- [x] Base name with a hyphen at character 50 (Phase 1)
- [x] Repo with a very long basename (Phase 3 measurement)

## Acceptance Criteria

- `fanout_plan_sha256` is in `RECORD_FUNCTIONS`, a mutant on it is caught, and an unlisted function outside the exempt list fails the guard.
- Every title derives a task slug that passes the setup fixed point (checked at 48, 49, 50 and 51 title-slug characters and with a two-digit id) with no trailing hyphen; `tasks` and `setup` refuse an empty-suffix slug.
- A Git below the documented floor fails early with a message naming the floor (not the generic refusal); the floor is documented in README, AGENTS.md and the decision record, and a test ties the script's value to the documented one.
- `fan-out.sh primary-root` exists in both mirrors, `help` lists it, and SKILL.md no longer describes a manual derivation (pinned by test).
- Path-length item is either fixed with tests or closed with recorded measurements, including total path length.
- The decision record and `AGENTS.md:57` no longer say a `slugify` change always bumps `v=`; the CHANGELOG warns main-tracking installs.
- Full `just ci` green; both mirrors' record code byte-identical.

<!-- reviewed: 2026-12-01 @ 926c9cc58da37803ab2804145b686e70999e99d4 -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [x] Phase 1: Parity guard, slug budget and record policy
- [x] Phase 2: Git floor and primary-root subcommand
- [x] Phase 3: Path length measurement (item 4) and docs

## Findings

- Review (2026-12-01, /review-plan, 43 findings: 4 Critical, 23 Important, 16 Minor) resolved by rewriting the contract: budgeted task-slug helper (re-strip alone cannot pass the setup fixed point), per-mirror pytest invocations, empty-title rules, "released = tagged" definition with a CHANGELOG warning, inverted parity guard, one parity-guarded Git-floor function, `primary-root` call contract, test-gate and doc-assignment fixes. Verified at review time: Git 2.36.0 added `-z` to `git worktree list --porcelain`; `fanout_base_digest` already uses `shasum -a 256`.
- Phase 1 red-proof (new cases against the phase-base script): 15 pytest cases and 1 shell case failed. Passing before the fix: 48-char title; bare `- [ ]` (takes no ordinal); `- [ ] ???` and the non-ASCII title in `setup` (existing case k13). Failing: title slugs of 49/50/51 chars, hyphen at the task cutoff and a 60-char title with ids 1 and 10 (both `tasks` lists an over-budget slug and `setup` refuses it with "would be rewritten by slugify"); `- [ ] `, `- [ ] ???` and a non-ASCII title in `tasks` (printed `1-` and exited 0); a long base name with a hyphen at character 50 (doubled hyphen in the branch and record key).
- Phase 1 slug-consumer sweep: previously valid derived task slugs and stored `slug=` values are preserved; the reader, action validator and setup regex/fixed-point checks accept the same task-slug set; `fanout_worktree_is_ours` keeps its regex predicate. The one changed consumer is `base_slug` in `fanout_branch_for`: a base name with a hyphen at character 50 now derives a different branch and record key, and a record the main build wrote for such a base fails closed. Records stay `v=1`; `git tag --contains` the commit that introduced `fanout_write_record` prints nothing, so `v=1` is untagged.
- Phase 1 advisory review (opus): inverted guard missed `function name`, `name(){`, `name () {` and a later redefinition of a listed function; fixed (column-zero forms only, plus a duplicate-definition check, three new mutants). Not fixed, noted: `tasks` prints earlier tasks before refusing a later empty-slug one (exit 1); slugify/checklist code sets no `LC_ALL`, so invalid UTF-8 or non-ASCII letters give locale-dependent slugs (predates this plan).
- Phase 2 floor source: Git 2.36.0 release notes (https://raw.githubusercontent.com/git/git/v2.36.0/Documentation/RelNotes/2.36.0.txt) add `-z` to `git worktree list --porcelain`. `cmd_cleanup`'s plain (non-`-z`) `git worktree list --porcelain` call works on Git 2.35 (git-worktree 2.35 docs), so it needs no gate of its own; cleanup still needs 2.36 because its main-checkout resolution uses the `-z` form, so the floor call at the top of `cmd_cleanup` covers it. `fanout_require_git_floor` is called first in inventory, publish, merge, setup, cleanup and primary-root (verified by the advisory review under bash 3.2 and 5.3), not in tasks, help or usage; minors are parsed with `10#`, so `2.08`/`2.09` are refused instead of raising an octal error.
- Phase 2 red-proof against the Phase 1 base script: 15 pytest cases failed (7 version cases, 6 `primary-root` cases, 2 documentation checks) and 8 shell cases failed (6 floor-first checks, 2 `help` listings); `tasks`, `--help` and linked-worktree `setup` keeping its base branch passed at the base, as expected. The version matrix runs through `inventory` in pytest; the other five commands are covered by the slug-guard stub-git case (q).
- Phase 3 measurement (real `fanout_branch_for`/`fanout_path_for` from the Claude script; scratch repo with real `git worktree add`): worst case is a 50-char task slug, a 50-char base slug that differs from its base (digest suffix) and a non-`main` base. Branch `fanout/<base 50>-<task 50>--<64 hex>` = 174 characters (173 measured with a base that slugifies to 49), record file name 171, worktree directory name = repository basename + 124 (224 for a 100-character basename; passes NAME_MAX 255 only up to a 131-byte basename). `getconf NAME_MAX /` = 255, `PATH_MAX` = 1024 (macOS); a typical parent path (~60 characters) plus 224 stays far below it. Git accepted the 173-character branch and the 224-character worktree directory. Decision rule met (no derived name above 255 bytes for a basename of 100 characters or fewer): measured, no change; the digest stays 64 hex and `v=1` is not bumped. `shasum -a 256` (already used by `fanout_base_digest`) is the digest tool, so no new dependency.
- (append further findings here as work proceeds)

## Issues & Solutions

- Unverified at planning time: the 2.36 floor (user's claim), the empty-title behaviour of `- [ ]` in practice, concrete path lengths, and byte-identity of the two `fan-out.sh` files outside the header and spawn region. Each is checked in the phase that depends on it.

## Final Results

(fill when complete)
