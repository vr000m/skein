# Task: CI restructure — parallel jobs, normal vs full tier, pinned tools

**Status**: Not Started
**Component**: meta
**Assigned to**: Claude
**Priority**: High
**Branch**: feature/ci-restructure
**Created**: 2026-12-01
**Completed**: (fill when done)
**Review Gates**: none

## Objective

Cut the time a PR waits for CI by running the work in parallel, run a path-selected *normal* tier on PRs and `main`, keep the *full* tier (`just ci`) as the local gate plus a weekly and on-demand CI run, and make local and CI use the same versions of the tools skein installs or checks.

## Context

`.github/workflows/ci.yml` runs one serial `just ci` step: 15–31 minutes over 25 recent runs (the 26.04 verification run took 31). Per-recipe CI durations do not exist yet because the workflow has one step; Phase 1 derives them from the `just` echo lines in the step log. The only per-recipe data so far is one local macOS run: `parity-tests` 699 s, `lint-scripts` 24 s, the cheap checks under 2 s. Nothing is a required check: `main` has no branch protection and no rulesets, so renaming or splitting jobs breaks no gate.

Local and CI drift is a recurring cost. Seen in PR #66: an older CI shellcheck (SC2317), GNU vs BSD `stat -f`, and ruff 0.17.6 locally vs the 0.16.6 pin (local `just ci` then stopped at SIM102). On today's tree local `ruff check .` passes, so the ruff drift has not recurred, but nothing prevents it. Issue #59 (Ubuntu 26.04 runner drift) is fixed separately in PR #71, which also keeps the `ubuntu-24.04` pin with a comment. This plan owns the pinning policy from here.

Decisions settled in grill sessions on 2026-12-01:
- No required checks exist, so this plan does not add branch protection.
- `main` push runs the normal tier. A weekly scheduled run executes the full tier and skips only when a green full run on the same SHA is under 6 days old (not 7: the cron period is 7 days, so a 7-day window would make scheduler jitter decide the skip). `workflow_dispatch` with `tier=full` runs the full tier on demand.
- `just ci` stays the full tier (conduct's CI-parity gate and the "local gate = `just ci`" rule do not change). New recipes: `ci-fast`, `ci-normal`, `ci-group NAME`, `ci-tests`.
- Job shape: one dynamic matrix job generated from the group map (`fromJSON`), run through `just ci-group NAME`, aggregated by a `ci-complete` job.
- `ci-tools.env` is *sourced* by the recipes that need it (not loaded through `just` dotenv settings, which would stop `.env` loading). Keys are prefixed `SKEIN_CI_`.
- Local pin scope: ruff runs through `uv tool run ruff@<pin>`; `lint-scripts` fails with an install hint when local shellcheck or shfmt differs from the pins. gh, jq, git, bash, coreutils and Python come from the runner image and stay outside the pin policy.
- `pre-commit` is pinned and installed in CI and is required to run `just ci` locally; its absence fails with an install hint.
- Shards are separate sub-recipes. `parity-tests` and `gauntlet-tests` stay as aggregates; the tests that read their justfile text are retargeted to check registration by reachability from `ci:`.
- Until the `/release` gate plan lands, `main` has no automatic full run before a release: Phase 6 adds a manual dispatch-and-confirm step to the AGENTS.md release procedure.
- Conduct never pushes, so a final Phase 8 does the push, the live verification and any rebalance; `Review Gates` is `none` and `review-gauntlet` runs by hand after Phase 8.
- The `/release` full-CI gate is a separate follow-up plan that reuses this plan's contract (see Integration Seams).
- Global CI/test guidance goes to sync-computer as a finished snippet (Phase 7), not edited here.

Preconditions: PR #71 is merged and this branch is rebased onto the new `main` before Phase 1 (`git merge` is denied in this environment; use `git rebase`).

## Requirements

- Every recipe reachable from `just ci` belongs to exactly one CI group, and every group recipe is reachable from `just ci`, both enforced by a check that expands `ci:` transitively. The `pytest (python 3.13)` job is modelled as a group with a Python-version attribute, so it is path-selected and counted like any other group.
- The group map names a `core` group that is always on: `lint`, `check-sync`, `check-decisions`, `check-trunk-snippet-parity`, `release-baseline-check` and the coverage check. `ci-fast` runs exactly `core`.
- Normal tier: groups selected from changed paths. Each group declares path globs in the map. A changed path that no group claims selects every group (fail safe). Tier, event, range, last-full-run lookup and the `should_run` verdict come from one script (`scripts/ci-plan.sh`) with offline table tests; nothing is decided inside YAML expressions.
- Full tier: every group, on `schedule`, `workflow_dispatch tier=full`, and locally via `just ci`.
- One matrix job runs one group per leg, named `group (<name>)`. A final `ci-complete` job (`if: always()`, `needs` the plan and group jobs) fails unless the plan said not to run, or every leg succeeded.
- The slow `parity-tests` and `gauntlet-tests` are sharded using the Phase 1 timings. A snapshot of their pre-split command lines is kept as a test fixture and the shard union must equal it.
- Tool versions live in `ci-tools.env` (`SKEIN_CI_*` keys, unquoted `KEY=value`, no comments). The recipes source it, the workflow appends it to `$GITHUB_ENV`, and a test compares the pre-commit revs and the runner literal in `ci.yml` against it. Keys: runner, ruff, shellcheck binary, shellcheck-py wrapper rev, shfmt binary, shfmt pre-commit rev, uv, just, node, Pi CLI, pre-commit, PyYAML.
- Tests that read YAML use `uv run --with pyyaml==<pin>` and fail, never skip, when it is unavailable. (PyYAML parses the key `on` as boolean `True`; the shape test accounts for that.)
- The pre-push hook runs `just ci-fast`. It is bypassable (`--no-verify`); CI remains the check.
- The weekly full run skips when `scripts/ci-last-full-run.sh` finds a green full run on the same `headSha`, under 6 days old, whose every group leg succeeded. A skip-only run never qualifies, and the current run is excluded.
- Full-tier runs are identifiable: `run-name` is `ci <tier> <sha> (<event>)` with the full SHA (`github.event.pull_request.head.sha` on PRs, `github.sha` otherwise); Actions expressions cannot slice a SHA.
- Gauntlet fixer rounds keep running `just ci` locally; no extra pushes are introduced.

## Review Focus

- The coverage invariant, in both directions, over the transitive expansion of `ci:`; the matrix is generated from the same map; removing a shard or a group fails a test. It must hold for the weekly and dispatch runs, not only PRs.
- Fail-safe selection: an unclaimed, deleted, renamed or oddly named path selects everything and prints why. Local `ci-normal` must see uncommitted and untracked files, because conduct tests before it commits.
- Workflow security: minimal `permissions` (`contents: read`, `actions: read`), no untrusted input interpolated into `run:` steps, `GH_TOKEN` bound only in the steps that call `gh`, `tier` validated against `normal|full`, `timeout-minutes` on every job.
- Same-SHA skip must not skip a *red*, *cancelled* or skip-only run, must key on the full tier and the exact `headSha`, and must exclude the current run.
- Actions semantics stated as fact (job `needs`/`if` skipping, matrix job names in `gh run view`, `displayTitle` vs `run-name`, schedule only on the default branch) are named assumptions, verified in Phase 8 against real runs.
- Shell portability: the new scripts run on macOS (BSD) and Ubuntu 24.04 (GNU). Date arithmetic is done in `jq` with an injectable clock.
- Conduct commits a phase only after its tests pass, so no phase test or validation may depend on a remote run of unpushed code.
- Mirrors: nothing here edits a skill under `plugins/`, so the Claude/Codex/Pi mirror rules do not apply; confirm.

## Implementation Checklist

The Implementation Checklist is part of the immutable contract above the review marker.

### Phase 1: Measure, define groups and shards, enforce coverage, retarget existing tests

**Impl files:** `scripts/lib/ci-groups.sh, scripts/lib/ci-recipe-registered.sh, scripts/check-ci-coverage.sh, justfile, AGENTS.md, tests/parity/test-conduct-repo-probes-parity.sh, tests/parity/test-no-ungated-push.sh, tests/parity/test-fanout-branch-guard.sh, tests/parity/test-fanout-no-push.sh, tests/parity/test-fanout-record-parity.sh, tests/parity/test-conduct-skip-prose.sh, tests/parity/test_release_skill_contract.py, tests/gauntlet/test-goal-docs.sh`
**Test files:** `tests/ci/test-ci-groups.sh, tests/ci/fixtures/pre-split-parity-tests.txt, tests/ci/fixtures/pre-split-gauntlet-tests.txt`
**Test command:** `bash tests/ci/test-ci-groups.sh && bash tests/plugin/test_manifests.sh && bash tests/gauntlet/test-goal-docs.sh && bash tests/parity/test-conduct-repo-probes-parity.sh && bash tests/parity/test-no-ungated-push.sh && bash tests/parity/test-fanout-branch-guard.sh && bash tests/parity/test-fanout-no-push.sh && bash tests/parity/test-fanout-record-parity.sh && bash tests/parity/test-conduct-skip-prose.sh && uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py -q`
**Goal:** The group map is the single source for the CI matrix and `just ci-group`; `ci:` stays a hand-written list that the coverage check proves equal to the map in both directions; splitting a recipe never leaves `just ci` red.

- Confirm PR #71 is merged and rebase onto `main`.
- Record timings in Findings: per-recipe Ubuntu durations from the `just` echo lines and timestamps of a recent CI step log, plus the local macOS run; per-test timings inside `parity-tests` and `gauntlet-tests`.
- Define groups in `scripts/lib/ci-groups.sh` (name, recipes, `always_on`, path globs, optional Python version), balanced by the measurements.
- Split `parity-tests` and `gauntlet-tests` into shard sub-recipes; keep the original names as aggregates. Store the pre-split command lines as fixtures; the test asserts the shard union equals them (no command dropped or duplicated).
- Add `just ci-group NAME` (runs the named group's recipes from the map) and `ci-tests` (globs `tests/ci/test-*.sh`, fails on an empty match); `ci-tests` belongs to a group.
- Add `scripts/check-ci-coverage.sh`: expand `ci:` transitively with `just --dump --dump-format json`, compare with the map in both directions, and exit non-zero naming a missing, unreachable or duplicated recipe, including an aggregate whose shard was dropped. Register it in `ci` and `core`.
- Add `scripts/lib/ci-recipe-registered.sh` (a recipe is registered when it is reachable from `ci:`, following the `_reachable_from_ci` logic in `tests/parity/test_release_skill_contract.py`) and retarget the six parity suites, `test_release_skill_contract.py` and `test-goal-docs.sh` to it. Pytest ids stay unchanged so `release-baseline-check` stays green.
- Add the new recipes to the AGENTS.md Commands block (`tests/plugin/test_manifests.sh` fails a `tests/*.sh`-running recipe that is not listed).

### Phase 2: Pin tools in one file

**Impl files:** `ci-tools.env, scripts/lib/ci-tools.sh, justfile, .pre-commit-config.yaml, ruff.toml, .github/workflows/ci.yml (tool-install steps only)`
**Test files:** `tests/ci/test-tool-pins.sh, tests/parity/test-prompt-parity-extended.sh`
**Test command:** `bash tests/ci/test-tool-pins.sh && bash tests/parity/test-prompt-parity-extended.sh && bash tests/ci/test-ci-groups.sh`
**Goal:** One edit changes a tool version everywhere it is installed; a test fails on any drifted copy; local lint cannot silently use a different ruff, shellcheck or shfmt than CI.

- Create `ci-tools.env` with the `SKEIN_CI_*` keys listed in Requirements. `scripts/lib/ci-tools.sh` sources it and holds the version guard.
- `just lint-python` runs `uv tool run ruff@$SKEIN_CI_RUFF`. `just lint-scripts` fails with an install hint when local shellcheck or shfmt differs from the pins. `just` dotenv settings stay as they are (`dotenv-load` keeps loading `.env`).
- In `ci.yml` replace the unpinned apt shellcheck with a pinned release binary; pin uv, just, node, the Pi CLI and pre-commit; pin the PyYAML version used by tests. This phase owns those install-step edits; Phase 4 owns structure only. The shellcheck wrapper (`shellcheck-py` `v0.11.0.1` installs binary `v0.11.0`) and the shfmt rev (`v3.12.0-2` for pre-commit, `v3.12.0` for the binary) are separate keys with a stated comparison rule.
- Tests: pre-commit revs and the runner literal equal `ci-tools.env`; the workflow installs only pinned tools; a fake failing `ruff` first on `PATH` does not change `just lint-python`; an exported conflicting `SKEIN_CI_RUFF` does not change the pinned run; a `.env` value (`MANAGED_SKILLS`) still reaches a recipe, probed at recipe level; the file obeys the `$GITHUB_ENV` grammar. The fake-root tests in `test-prompt-parity-extended.sh` (which copy only the justfile) keep passing.

### Phase 3: Path selection and tier recipes

**Impl files:** `scripts/ci-select.sh, scripts/lib/ci-groups.sh, justfile`
**Test files:** `tests/ci/test-ci-select.sh`
**Test command:** `bash tests/ci/test-ci-select.sh && bash tests/ci/test-ci-groups.sh`
**Goal:** Selection is a pure function of changed paths: table-driven, testable offline, and anything it cannot place selects every group, with the reason printed.

- `scripts/ci-select.sh --base <ref> [--head <ref>]` prints selected group names, one per line, from NUL-delimited `git diff --name-status -z` (renames and deletes count both paths). Without `--head` (local `ci-normal`) it diffs the merge-base against the working tree and adds untracked files, so conduct's pre-commit test runs see their own changes. A missing ref, a new branch (all-zero `before`) or any diff error selects everything and prints why. The CI ranges are chosen by `ci-plan.sh` in Phase 4.
- Rules: each group's path globs from the map select it. Doc paths (`AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/**`, `.claude/CLAUDE.md`, `.env.example`) select the groups whose tests reference them, found by scanning `tests/` and `plugins/*/skills/*/tests` for the path and mapping each test file to its recipe and group. `scripts/**`, `tests/**`, `justfile`, `ci-tools.env`, `.github/**`, `.pre-commit-config.yaml` and `ruff.toml` select everything. `site-tests` also reads `README.md` and the Claude skill inventory (`tests/site/test_site.py`), so those select it.
- The first version is conservative: a skill edit that crosses areas selects the shared groups. The speedup then comes mostly from parallelism; finer narrowing is decided from Phase 8 measurements.
- Add `just ci-fast` (the `core` group) and `just ci-normal` (`core` plus the selected groups through `ci-group`).
- Cases with expected outputs: empty diff, docs-only, `AGENTS.md`-only (selects `plugin-tests`), one skill file, a `scripts/` change, a rename out of a selected tree, a rename into one, a deleted path, an unclaimed top-level path, a path with a space, a path with a newline, a missing ref, an all-zero `before`, a diff error, uncommitted and untracked files in local mode. A check fails when a test file references a doc that no rule maps to that test's group.

### Phase 4: Workflow restructure

**Impl files:** `.github/workflows/ci.yml, scripts/ci-plan.sh, scripts/ci-last-full-run.sh, scripts/lib/ci-groups.sh`
**Test files:** `tests/ci/test-workflow-shape.sh, tests/ci/test-ci-plan.sh, tests/ci/test-last-full-run.sh`
**Test command:** `bash tests/ci/test-workflow-shape.sh && bash tests/ci/test-ci-plan.sh && bash tests/ci/test-last-full-run.sh && bash tests/ci/test-ci-groups.sh && bash tests/ci/test-tool-pins.sh`
**Goal:** PR and `main` runs execute the normal tier in parallel; `schedule` and `tier=full` run every group; the weekly run skips only on a green full run for the same SHA under 6 days old; one stable check (`ci-complete`) reports the result.

- `plan` job runs `scripts/ci-plan.sh`, which owns event, `tier` input validation, the diff range (PR: merge-base to head; push: `before` to `after`; normal-tier dispatch: everything), the last-full-run lookup, and outputs `should_run`, the group JSON and the tier. Table tests cover: schedule with and without a green run, dispatch full, dispatch normal, invalid tier, push to `main`, PR, a failed `gh` call.
- `group` job: one matrix job from the `plan` output, named `group (<name>)`, runs `just ci-group <name>`. `ci-complete` has `if: always()`, `needs: [plan, group]` and fails unless `should_run` is false or `needs.group.result` is success. Keep the draft-PR skip, `fetch-depth: 0`, concurrency (cancel only superseded PR runs; scheduled and dispatched full runs get their own group) and the literal `ubuntu-24.04` runner.
- Triggers: add `schedule` (weekly cron) and `workflow_dispatch` input `tier` (`normal|full`, default `normal`). `run-name` is `ci <tier> <sha> (<event>)` (the contract in Integration Seams).
- `scripts/ci-last-full-run.sh <sha>` queries `gh run list --workflow ci --commit <sha> --limit 50 --json databaseId,status,conclusion,createdAt,displayTitle,headSha`, excludes the current run (`GITHUB_RUN_ID`), requires `headSha` to equal the argument and the title to carry the full tier, then checks `gh run view --json jobs`: every group name in the map must have a `group (<name>)` job with conclusion `success`. Age is computed in `jq` from an injectable clock (`SKEIN_CI_NOW`). Exit 0 and the run id mean a green full run under 6 days; anything else is non-zero.
- Cases for `test-last-full-run.sh`: green same SHA, red, cancelled, in-progress, skip-only success, one group job skipped or absent, other tier, `headSha` mismatch, the 6-day boundary, newer red with an older green, no runs, a `gh` failure, a re-run attempt.
- `test-workflow-shape.sh` (PyYAML, fails when the parser is missing) asserts: triggers, `run-name`, `permissions`, `timeout-minutes` on every job, `GH_TOKEN` bound only where `gh` runs, no `${{ }}` of untrusted input inside `run:`, the `ci-complete` `if: always()` and `needs`, the draft skip, `fetch-depth: 0`, and that removing a group from the map or the matrix fails.
- Local gate for this phase is these tests only. Live behaviour is verified in Phase 8, after an authorised push.

### Phase 5: Pre-push fast tier

**Impl files:** `.pre-commit-config.yaml, justfile, ci-tools.env`
**Test files:** `tests/ci/test-prepush-hook.sh`
**Test command:** `bash tests/ci/test-prepush-hook.sh && bash tests/ci/test-tool-pins.sh`
**Goal:** A normal `git push` runs `just ci-fast` and a failing lint blocks it; `--no-verify` bypasses it; the existing pre-commit hooks are unchanged; the hook never rewrites files at pre-push.

- Add a `local` hook with `stages: [pre-push]`, `entry: just ci-fast`, `pass_filenames: false`, `always_run: true` (a hook with no matching files is otherwise skipped). Pin the existing ruff, shellcheck and shfmt hooks to `stages: [pre-commit]` so the shfmt hook, which rewrites files, does not start running at pre-push.
- Add `just hooks-install` running `pre-commit install --hook-type pre-commit --hook-type pre-push`. An existing hook is kept by pre-commit as a `.legacy` file; the command says so and never replaces anything silently.
- The test copies the working tree (not `HEAD`, because conduct tests before it commits) into a scratch clone with a scratch bare remote: a lint error blocks the push, a clean tree pushes, `--no-verify` bypasses, and no file is rewritten at pre-push. It fails with an install hint when `pre-commit` is missing (the tool is pinned in CI by Phase 2).
- Target: `just ci-fast` under 60 s locally including `lint-python` and the coverage check; the measured time is recorded in Findings.

### Phase 6: Docs, interim release step, cleanup

**Impl files:** `AGENTS.md, README.md, CHANGELOG.md, docs/BACKLOG.md, justfile, .github/workflows/ci.yml`
**Test files:** `tests/plugin/test-claude-md-hygiene.sh, tests/ci/test-workflow-shape.sh`
**Test command:** `bash tests/plugin/test-claude-md-hygiene.sh && bash tests/ci/test-workflow-shape.sh`

- AGENTS.md: the commands list, the `just ci` description, the pre-commit and pin note (line 33), tiers, `ci-tools.env`, `hooks-install`, the weekly full run. Add an interim step to the release procedure: dispatch `tier=full` on the release SHA and confirm with `scripts/ci-last-full-run.sh <sha>` before tagging, until the release-gate plan automates it.
- Fix the stale comment above `ci:` in the justfile (lines 250–252 say `ci.yml` runs `just ci` on every pull request) and the header comment of `ci.yml`; the `ci.yml` edit is a comment only.
- CHANGELOG `[Unreleased]` entries (brief, one line each). Fix the stale `docs/BACKLOG.md` line that says `tests/pi` is outside `just ci`.
- Extend the hygiene test with assertions that AGENTS.md documents `ci-fast`, `ci-normal`, `ci-group`, `ci-tools.env`, `hooks-install` and the interim release step; rerun the workflow-shape test after any YAML edit.
- Leave a `Decision candidate:` note in Findings for `/update-docs`: "CI tiers: `just ci` is full; PR/main run the path-selected normal tier; releases need a green full run" (promoted only with approval).
- Note that `release-script-tests` is not in `ci` by name, but `parity-tests` runs every one of its steps; not changed here.

### Phase 7: Portable CI/test guidance snippet

**Impl files:** `docs/global-ci-guidance.md`
**Test files:** `docs/global-ci-guidance.md`
**Test command:** `test -s docs/global-ci-guidance.md && test "$(wc -l < docs/global-ci-guidance.md)" -le 25 && ! grep -Eq 'skein|plugins/|just ci' docs/global-ci-guidance.md`

- Draft a short, project-neutral snippet (at most 25 lines) from what the measurements showed: pin runner and tool versions; parallel by default; one command shared by local and CI tiers; heavy suites local, CI is the pinned-environment check; never push or re-run remote CI per fixer round (the full local suite still runs each round); weekly full run with a same-SHA skip.
- The file is a handover artifact with no permanent test: sync-computer's `~/.claude/CLAUDE.md` is authoritative once it accepts the snippet, and this file is then removed in a follow-up. This plan does not edit `~/.claude/CLAUDE.md`; the hand-over is a separate step the user triggers.

### Phase 8: Push, verify on GitHub, rebalance (manual checkpoint)

**Impl files:** `tests/ci/fixtures/gh-run-list.json, tests/ci/fixtures/gh-run-view-jobs.json, scripts/lib/ci-groups.sh, .github/workflows/ci.yml`
**Test files:** `tests/ci/test-last-full-run.sh, tests/ci/test-ci-groups.sh`
**Test command:** `bash tests/ci/test-last-full-run.sh && bash tests/ci/test-ci-groups.sh && bash tests/ci/test-workflow-shape.sh`

This phase starts only after the user authorises the first push; conduct hands back before it.

- Push the branch and open the PR. Observe the normal-tier run and record `createdAt` to `updatedAt` from `gh run view --json`.
- Dispatch `gh workflow run ci.yml --ref feature/ci-restructure -f tier=full` and watch the exact run (`gh run watch`); `gh` may not print the run URL, so look the run up by branch and `workflow_dispatch` event.
- Capture real `gh run list` and `gh run view --json jobs` output from both runs as fixtures and add them as cases to `test-last-full-run.sh`. This verifies the named assumptions: `displayTitle` equals `run-name`, matrix leg job names, how a skipped matrix job appears, and that `if: always()` on `ci-complete` behaves as stated.
- On a throwaway branch, break one group on purpose and confirm `ci-complete` goes red; delete the branch.
- Compare per-group durations with the Phase 1 estimates; rebalance the shards in the map and set `timeout-minutes` per job from the measured values.
- Run `review-gauntlet` by hand after this phase so review covers the fixture and rebalance commits.
- After merge, the first scheduled run is observed (or correctly skips) and recorded in a PR comment, not a commit to `main`; this is a non-gating follow-up.

## Technical Specifications

### Files to Modify
- `.github/workflows/ci.yml` — tool-install pins (Phase 2); `plan`/`group`/`ci-complete` jobs, triggers, `run-name`, permissions (Phase 4); header comment (Phase 6).
- `justfile` — shard sub-recipes (aggregates keep their names), `ci-group`, `ci-tests`, `ci-fast`, `ci-normal`, `hooks-install`, pinned ruff, version guard, stale comment.
- `.pre-commit-config.yaml` — pre-push hook, per-hook `stages`, revs equal to `ci-tools.env`.
- `ruff.toml` — pin comment points at `ci-tools.env`.
- `AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/BACKLOG.md` — docs and the interim release step.
- Retargeted tests (Phase 1): `tests/parity/test-conduct-repo-probes-parity.sh`, `test-no-ungated-push.sh`, `test-fanout-branch-guard.sh`, `test-fanout-no-push.sh`, `test-fanout-record-parity.sh`, `test-conduct-skip-prose.sh`, `tests/parity/test_release_skill_contract.py`, `tests/gauntlet/test-goal-docs.sh`.

### New Files to Create
- `ci-tools.env`, `scripts/lib/ci-tools.sh`, `scripts/lib/ci-groups.sh`, `scripts/lib/ci-recipe-registered.sh`.
- `scripts/check-ci-coverage.sh`, `scripts/ci-select.sh`, `scripts/ci-plan.sh`, `scripts/ci-last-full-run.sh`.
- `tests/ci/test-ci-groups.sh`, `test-tool-pins.sh`, `test-ci-select.sh`, `test-ci-plan.sh`, `test-workflow-shape.sh`, `test-last-full-run.sh`, `test-prepush-hook.sh`, plus `tests/ci/fixtures/`.
- `docs/global-ci-guidance.md` (handover artifact).

### Architecture Decisions
- `just ci` remains the full tier and the name conduct's CI-parity gate discovers (`ci_parity.py` priority is `just ci` first).
- The group map is the single source for the matrix and `ci-group`. `ci:` stays a hand-written list; the coverage check enforces equality with the map in both directions.
- Decisions about event, tier, range and skip live in scripts with offline tests, not in YAML expressions.
- Path selection is a local script, not a third-party action, so it is testable and behaves the same in `just ci-normal`.
- The pre-push hook uses the existing pre-commit framework instead of `core.hooksPath`, which would bypass the installed pre-commit hook.
- The runner stays pinned (`ubuntu-24.04`) deliberately; moving it means editing both `ci-tools.env` and the `ci.yml` literal (a test fails if they differ).
- No branch protection is added.

### Dependencies
- PR #71 merged first (touches the same `runs-on` lines of `ci.yml`).
- Tools: `gh`, `jq`, `uv`, `just`, `pre-commit` (pinned, required), PyYAML via `uv run --with` for YAML-reading tests.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Group map | Phase 1 `ci-groups.sh` | `ci-select.sh`, `ci-plan.sh`, workflow matrix, `check-ci-coverage.sh` | Group names are stable identifiers; every `ci:` recipe is in exactly one group and every group recipe is reachable from `ci:`. |
| Run one group | Phase 1 `just ci-group NAME` | `ci-normal`, every matrix leg | Runs exactly the group's recipes from the map; `core` is the always-on group. |
| Tool pins | Phase 2 `ci-tools.env` | justfile, workflow, pre-commit config | `SKEIN_CI_*` keys, unquoted `KEY=value`, no comments; pre-commit revs and the runner literal must match. |
| Selection output | Phase 3 `ci-select.sh` | Phase 4 `ci-plan.sh` | Group names, one per line; anything unclaimed or any error selects all groups and prints the reason. |
| Plan output | Phase 4 `ci-plan.sh` | workflow `group` and `ci-complete` jobs | Outputs `should_run`, the group JSON and the tier; validates the `tier` input. |
| Group job name | Phase 4 workflow | `ci-last-full-run.sh`, release gate | Each matrix leg is named `group (<name>)`; a full run is green only if every group in the map has a successful leg. |
| Full-run identity | Phase 4 `run-name` + `ci-last-full-run.sh` | weekly skip; the follow-up `/release` gate plan | `run-name` is `ci <tier> <sha> (<event>)`. `ci-last-full-run.sh <sha>` exits 0 and prints the run id only for a full run on that exact `headSha`, under 6 days old, all group legs successful; any other outcome is non-zero. The release gate reuses it unchanged. |
| Pre-push | Phase 5 hook | developer `git push` | Runs `just ci-fast` only; never a test group. |

## Architecture & Call Flow

Component graph:

```mermaid
graph LR
  Dev["Developer / agent"] -->|"git push"| PP["pre-push hook (just ci-fast = core group)"]
  PP -->|"passes"| GH["GitHub: ci.yml"]
  MAP["scripts/lib/ci-groups.sh (group map)"] --> COV["check-ci-coverage.sh"]
  MAP --> PLAN
  TOOLS["ci-tools.env (SKEIN_CI_* pins)"] --> GH
  TOOLS --> JF["justfile recipes"]
  GH --> PLAN["plan job: scripts/ci-plan.sh (event, tier, range, last full run, should_run)"]
  PLAN --> SEL["scripts/ci-select.sh (changed paths to groups)"]
  PLAN --> MATRIX["group matrix: just ci-group NAME, one leg per group (includes the py3.13 group)"]
  MATRIX --> DONE["ci-complete (if: always)"]
  PUSHMAIN["push to main"] --> GH
  PR["pull_request"] --> GH
  SCHED["weekly schedule"] --> GH
  DISP["workflow_dispatch tier=full or normal"] --> GH
  PLAN -->|"full tier: every group"| MATRIX
  PLAN --> LAST["scripts/ci-last-full-run.sh (same headSha, under 6 days, all legs green)"]
  REL["/release (follow-up plan)"] --> LAST
  REL -->|"none: dispatch tier=full and wait"| DISP
  Dev -.->|"just ci = full tier locally"| JF
```

Trigger order:

```mermaid
sequenceDiagram
  participant D as Developer
  participant H as pre-push hook
  participant G as GitHub ci.yml
  participant R as /release (follow-up)
  D->>H: git push
  H-->>D: ci-fast (core: lint, sync, decisions, parity snippet, baseline, coverage), bypassable
  D->>G: PR opened or updated, or push to main
  G->>G: plan (select groups), then matrix legs, then ci-complete
  Note over G: weekly schedule and dispatch tier=full run every group
  D->>R: /release X.Y.Z (after merge)
  R->>G: ci-last-full-run.sh on this exact SHA
  alt none
    R->>G: dispatch tier=full, wait
    G-->>R: pass, or fail (fail: no tag)
  end
  R-->>D: Step 4 shows "full CI: green on SHA"
```

Context lifecycle:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| ci-fast | `git push` (hook) | local tree | none | pass or block the push |
| plan | PR, `main` push, schedule or dispatch | event, `tier` input, changed-file list, last-full-run lookup | job outputs (per run) | feeds the matrix and `ci-complete` |
| group legs | plan outputs | checkout, pinned tools | job logs only | each leg's result |
| ci-complete | all legs | aggregate result | the PR check status | pass or fail the run |
| weekly full | cron | last-green-run lookup via `gh` | run name `ci full <sha> (schedule)` | skip or run |
| dispatch full | manual or `/release` | `tier=full` input | run name | `/release` polls to completion |
| release gate | `/release X.Y.Z` (follow-up) | release SHA | none; status shown at Step 4 | dispatch when missing; hard stop on red or a failed dispatch |

## Testing Notes

### Test Approach
- [ ] Coverage check fails when a `ci:` recipe is in no group, when a group recipe is not reachable from `ci:`, on a duplicate, and when a shard is dropped (snapshot fixtures).
- [ ] `ci-select.sh` table-driven cases (see Phase 3), run on macOS and Ubuntu 24.04.
- [ ] `ci-plan.sh` table cases (event × tier × green-run state × invalid tier).
- [ ] Workflow-shape assertions (see Phase 4), including removal of a group or the matrix failing.
- [ ] `ci-last-full-run.sh` against canned and, after Phase 8, captured real `gh` JSON.
- [ ] Pre-push test with a scratch clone and bare remote.
- [ ] Manual (Phase 8): a PR run, a `tier=full` dispatch, one deliberately failing group.

### Test Results
- [ ] `just ci` passes locally after every phase commit
- [ ] New tests added and passing
- [ ] Measured wall-clocks recorded in Findings

### Edge Cases Tested
- [ ] A docs-only PR runs only the groups that read those docs, plus `core`
- [ ] A rename out of a selected tree still selects that tree
- [ ] An unclaimed path selects every group and prints why
- [ ] Scheduled run skips on a green same-SHA run under 6 days, runs on red or skip-only
- [ ] `--no-verify` bypasses the pre-push hook; CI still runs

## Acceptance Criteria

- `just ci` still runs everything and exits non-zero on any failure; conduct's CI-parity gate needs no change; `just ci` is green after every phase commit.
- The coverage check proves, in both directions, that the full tier on `schedule` and `tier=full` runs exactly the recipes `just ci` runs.
- Local `just lint` uses the pinned ruff and fails with an install hint on a shellcheck or shfmt version mismatch; the pre-commit revs, the workflow installs and the runner literal match `ci-tools.env`.
- A scheduled run on an unchanged SHA with a green full run under 6 days old does not execute the groups; proven offline by `test-ci-plan.sh` and `test-last-full-run.sh`, and by captured real `gh` JSON after Phase 8.
- `run-name` of a full run is `ci full <sha> (<event>)`; `ci-last-full-run.sh` is documented as the contract for the release gate.
- Provisional performance target (measured in Phase 8 on a named PR class, a PR that edits one skill file, `createdAt` to `updatedAt` of the run): wall-clock under 10 minutes against the 15–31 minute baseline, and no single group job over a limit set from the Phase 1 timings and enforced by `timeout-minutes`. A miss triggers the Phase 8 rebalance; it is recorded, not hidden.
- The AGENTS.md release procedure carries the interim manual full-run step.
- Code reviewed and approved
- Tests passing
- Documentation updated (AGENTS.md, README, CHANGELOG)

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Measure, define groups and shards, enforce coverage, retarget existing tests
- [ ] Phase 2: Pin tools in one file
- [ ] Phase 3: Path selection and tier recipes
- [ ] Phase 4: Workflow restructure
- [ ] Phase 5: Pre-push fast tier
- [ ] Phase 6: Docs, interim release step, cleanup
- [ ] Phase 7: Portable CI/test guidance snippet
- [ ] Phase 8: Push, verify on GitHub, rebalance (manual checkpoint)

## Findings

- 2026-12-01: `release-script-tests` is not in `ci` by name; `parity-tests` runs all of its steps.
- 2026-12-01: local per-recipe timings (macOS, one run): lint-scripts 24 s, check-sync 0 s, check-decisions 1 s, check-trunk-snippet-parity 0 s, release-baseline-check 0 s, parity-tests 699 s, gauntlet-tests 551 s, pytest-tests 257 s, plugin-tests 68 s, pi-tests 41 s, lens-tests 31 s, reconciliation-tests 20 s, site-tests under 1 s (about 1690 s serial). Three heavy recipes hold 89% of the time, so about three shards each for parity and gauntlet and two for pytest would put the longest leg near 4–5 minutes on this hardware (Ubuntu runners to be measured in Phase 1).
- 2026-12-01: first review pass: Codex (read-only) 2 blockers and 6 majors, all folded in. Second pass (`/review-plan`, run 20261202T011803Z): 73 findings (3 Critical, 43 Important, 27 Minor), 10 contradictions. The 8 open decisions were grilled and accepted as recommended; all other findings were folded in as standard fixes. The plan is re-reviewed after this revision.
- Follow-up plans: (3) `/release` full-CI gate for the Claude, Codex and Pi release skills, using the Full-run identity seam above; a finer path-to-group narrowing once Phase 8 has measurements.
