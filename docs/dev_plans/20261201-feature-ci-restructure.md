# Task: CI restructure — parallel jobs, normal vs full tier, pinned tools

**Status**: Not Started
**Component**: meta
**Assigned to**: Claude
**Priority**: High
**Branch**: feature/ci-restructure
**Created**: 2026-12-01
**Completed**: (fill when done)
**Review Gates**: full

## Objective

Cut the time a PR waits for CI by running the work in parallel, run a path-selected *normal* tier on PRs and `main`, keep the *full* tier (`just ci`) as the local gate plus a weekly and on-demand CI run, and pin every tool so local and CI behave the same.

## Context

`.github/workflows/ci.yml` runs one serial `just ci` step: 16–31 minutes (the 26.04 verification run took 31). Locally, `parity-tests` alone took 699 s on one run (timings for the other recipes are recorded in Findings). Nothing is a required check: `main` has no branch protection and no rulesets, so renaming or splitting jobs breaks no gate.

Local and CI drift is a recurring cost. Seen in PR #66: an older CI shellcheck (SC2317), GNU vs BSD `stat -f`, and ruff 0.17.6 locally vs the 0.16.6 pin (local `just ci` stops at SIM102, so every later recipe never runs). Issue #59 (Ubuntu 26.04 runner drift) is fixed separately in PR #71, which also keeps the `ubuntu-24.04` pin with a comment. This plan owns the pinning policy from here.

Decisions settled in a grill session on 2026-12-01:
- No required checks exist, so this plan does not add branch protection.
- `main` push runs the normal tier. A weekly scheduled run executes the full tier and skips when the last green full run is on the same SHA and under 7 days old. `workflow_dispatch` with `tier=full` runs the full tier on demand.
- `just ci` stays the full tier (conduct's CI-parity gate and the "local gate = `just ci`" rule do not change). New recipes `ci-normal` and `ci-fast` are added.
- The `/release` full-CI gate is a separate follow-up plan. This plan only provides the contract it needs (see Integration Seams).
- Global CI/test guidance goes to sync-computer as a finished snippet (Phase 7), not edited here.

## Requirements

- Every recipe in `just ci` belongs to exactly one CI group, enforced by a check, so adding a recipe cannot silently drop it from CI.
- Normal tier: groups selected from changed paths. `lint`, `check-sync`, `check-decisions`, `check-trunk-snippet-parity` and `release-baseline-check` always run. An unrecognised path selects every group (fail safe).
- Full tier: every group, on `schedule`, `workflow_dispatch tier=full`, and locally via `just ci`.
- Parallel jobs, one per group; the slow `parity-tests` and `gauntlet-tests` are sharded using measured timings.
- ruff, shellcheck, shfmt, uv, just, node and the Pi CLI versions come from one file, `ci-tools.env`; the justfile and the workflow install steps read it, and the pre-commit revs are checked against it. Local `just lint` runs the pinned ruff regardless of the Homebrew version. The runner label stays a literal in `ci.yml` (Actions resolves `runs-on` before any job can read a file); a test asserts it equals the `ci-tools.env` value.
- Pre-push hook runs `just ci-fast`. It is bypassable (`--no-verify`); CI remains the check.
- Weekly full run skips when `scripts/ci-last-full-run.sh` finds a green full run on the same SHA younger than 7 days. "Green" means the run concluded success *and* every group job in it ran and succeeded; a run that only skipped never qualifies.
- Full-tier runs are identifiable: `run-name` carries the tier and the full SHA (Actions expressions cannot slice `github.sha`).
- Gauntlet fixer rounds keep running `just ci` locally; no extra pushes are introduced.

## Review Focus

- The coverage invariant: the union of CI groups equals the recipes `ci:` expands to (including aggregate shards), the workflow matrix is generated from the same map, and removing a shard or a job fails a test. Check it holds for the weekly and dispatch runs, not only PRs.
- Fail-safe selection: an unknown or deleted path must select everything; a rename must be handled.
- Workflow security: `permissions` kept minimal (`contents: read`, `actions: read` for the lookup), no untrusted input interpolated into `run:` steps, `workflow_dispatch` input validated against `normal|full`.
- Same-SHA skip must not skip a *red*, *cancelled* or skip-only run, must key on the full tier and the exact `head_sha`, and must exclude the current run.
- Conduct commits a phase only after its tests pass, so no phase test or validation may depend on a remote run of unpushed code.
- Shell portability: the new scripts run on macOS (BSD) and Ubuntu 24.04 (GNU); #66 was bitten by exactly this.
- Mirrors: nothing here edits a skill, so the Claude/Codex/Pi mirror rules do not apply; confirm.

## Implementation Checklist

The Implementation Checklist is part of the immutable contract above the review marker.

### Phase 1: Measure, define groups, enforce coverage

**Impl files:** `scripts/lib/ci-groups.sh, scripts/check-ci-coverage.sh, justfile`
**Test files:** `tests/ci/test-ci-groups.sh`
**Test command:** `bash tests/ci/test-ci-groups.sh`
**Goal:** The group→recipe map is the single source for both CI jobs and `just ci`; a recipe in `ci:` that no group lists fails the check.

- Record per-recipe timings (CI step durations from a recent run; local `time just <recipe>`) and per-test timings inside `parity-tests` and `gauntlet-tests`, in Findings.
- Define groups in `scripts/lib/ci-groups.sh` (name, recipes), balanced by the measurements; split `parity-tests` and `gauntlet-tests` into sub-recipes while keeping the original names as aggregates so `just parity-tests` still works.
- Add `scripts/check-ci-coverage.sh`: expand `ci:` transitively (`just --dump --dump-format json`), compare the leaf recipes with the group map, and exit non-zero naming a missing or duplicated recipe, including an aggregate whose shard was dropped. The workflow matrix is generated from the same map (Phase 4), and the test removes a shard and a job to prove each fails. Register the check in `ci` and in the always-on set.
- Register `tests/ci/` in a `ci-tests` recipe that belongs to a group.

### Phase 2: Pin tools in one file

**Impl files:** `ci-tools.env, justfile, .pre-commit-config.yaml, ruff.toml, .github/workflows/ci.yml (tool-install steps only)`
**Test files:** `tests/ci/test-tool-pins.sh`
**Test command:** `bash tests/ci/test-tool-pins.sh`
**Goal:** One edit changes a tool version everywhere; local lint cannot silently use a different ruff than CI.

- Create `ci-tools.env` (`KEY=value` lines: runner image, ruff, shellcheck wrapper and binary, shfmt, uv, just, node, pi CLI). The justfile loads it with `set dotenv-filename`/`dotenv-required` (verify with `just --evaluate` in the test; fall back to sourcing it in the same shell as each invocation); the workflow appends it to `$GITHUB_ENV`.
- `just lint-python` runs `uv tool run ruff@<pin>` so a newer Homebrew ruff no longer fails local `just ci`.
- Replace the unpinned apt shellcheck in `ci.yml` with a pinned release binary. Model the two shellcheck versions separately: the pre-commit wrapper `shellcheck-py` `v0.11.0.1` installs binary `v0.11.0`; the test asserts both.
- Pin uv, just and the setup actions' tool inputs in the workflow install steps (this phase owns those edits; Phase 4 owns structure only).
- Test: pre-commit `rev`s for ruff, shellcheck-py and shfmt equal the `ci-tools.env` values; the workflow installs only pinned tools; the runner literal equals `ci-tools.env`.

### Phase 3: Path selection and tier recipes

**Impl files:** `scripts/ci-select.sh, scripts/lib/ci-groups.sh, justfile`
**Test files:** `tests/ci/test-ci-select.sh`
**Test command:** `bash tests/ci/test-ci-select.sh`
**Goal:** Selection is a pure function of changed paths: table-driven, testable offline, and unknown paths select every group.

- `scripts/ci-select.sh --base <ref> --head <ref>` prints the selected group names, one per line, from NUL-delimited `git diff --name-status -z` (renames and deletes count both paths). Ranges: PR is merge-base to head, push is `before` to `after`, a normal-tier dispatch with no reliable range selects everything. A missing ref, a new branch (all-zero `before`) or any diff error selects everything. Rules in a table at the top of the file.
- Docs-only changes select only the always-on set. `site-tests` also reads `README.md` and the Claude skill inventory (`tests/site/test_site.py`), so those paths, `site/**` and `plugins/skein/skills/*/SKILL.md` select `site-tests`. `scripts/**`, `tests/**`, `justfile`, `ci-tools.env`, `.github/**` select everything.
- Add `just ci-fast` (always-on set, no tests) and `just ci-normal` (always-on plus selected groups against `origin/main`).
- Cases: empty diff, docs-only, one plugin mirror, `scripts/` change, a rename out of a selected tree, a deleted file, an unknown top-level path.

### Phase 4: Workflow restructure

**Impl files:** `.github/workflows/ci.yml, scripts/ci-last-full-run.sh`
**Test files:** `tests/ci/test-workflow-shape.sh, tests/ci/test-last-full-run.sh`
**Test command:** `bash tests/ci/test-workflow-shape.sh && bash tests/ci/test-last-full-run.sh`
**Goal:** PR and `main` runs execute the normal tier in parallel; `schedule` and `tier=full` run every group; the weekly run skips only when a green full run on the same SHA is under 7 days old.

- `select` job runs `scripts/ci-select.sh` and outputs an explicit `should_run` flag plus a JSON group list generated from the group map. Group jobs run only when `should_run` is true and the group is selected (full tier selects all); an empty selection on a skipped weekly run must not fall through to "full". A final `ci-complete` job `needs` every group job and fails unless each expected group succeeded, so one stable check reports the result. Keep the `pytest (python 3.13)` job, the draft-PR skip and the literal `ubuntu-24.04` runner.
- Triggers: add `schedule` (weekly cron) and `workflow_dispatch` input `tier` (`normal|full`, default `normal`). `run-name` is `ci <tier> <full sha> (<event>)`, with the tier `full` for `schedule` and `tier=full` (the contract in Integration Seams).
- `scripts/ci-last-full-run.sh <sha>` queries `gh run list --workflow ci --commit <sha> --json databaseId,conclusion,createdAt,displayTitle,headSha`, excludes the current run (`GITHUB_RUN_ID`), requires `headSha` to equal the argument, then checks the run's jobs with `gh run view --json jobs`: every group job must be `success`. Exit 0 and the run id mean "green full run under 7 days"; the scheduled run uses it to skip. A red, cancelled, in-progress, skip-only or other-tier run never counts. The workflow step binds `GH_TOKEN`.
- `permissions: contents: read, actions: read`. The `tier` input is validated against the allowed values before use; no input is interpolated into a shell command.
- Concurrency: keep cancelling only superseded PR runs; scheduled and dispatched full runs get their own group.
- Local gate for this phase is the two shape tests only. After an authorised push, dispatch `gh workflow run ci.yml --ref feature/ci-restructure -f tier=full` and watch the exact run (`gh run watch`); the PR run shows the normal tier. `schedule` runs only from the default branch, so the first weekly run is observed after merge (recorded in Findings).

### Phase 5: Pre-push fast tier

**Impl files:** `.pre-commit-config.yaml, justfile`
**Test files:** `tests/ci/test-prepush-hook.sh`
**Test command:** `bash tests/ci/test-prepush-hook.sh`
**Goal:** A normal `git push` runs `just ci-fast` and a failing lint blocks it; `--no-verify` bypasses it; the existing pre-commit hooks are unchanged.

- Add a `local` hook with `stages: [pre-push]`, `entry: just ci-fast`, `pass_filenames: false`, `always_run: true` (a hook with no matching files is otherwise skipped). Pin the existing ruff, shellcheck and shfmt hooks to `stages: [pre-commit]` so the shfmt hook, which rewrites files, does not start running at pre-push.
- Add `just hooks-install` running `pre-commit install --hook-type pre-commit --hook-type pre-push`. The existing unmanaged `.git/hooks/pre-commit` is replaced only by that explicit command, never silently.
- Test pushes to a scratch bare remote from a scratch clone: a lint error blocks the push, a clean tree pushes, `--no-verify` bypasses, and no file is rewritten at pre-push.
- Target: `just ci-fast` completes in under 60 s locally (lint-scripts alone was 24 s).

### Phase 6: Docs, decision candidate, cleanup

**Impl files:** `AGENTS.md, README.md, CHANGELOG.md, docs/BACKLOG.md, .github/workflows/ci.yml`
**Test files:** `tests/plugin/test-claude-md-hygiene.sh, tests/ci/test-workflow-shape.sh`
**Test command:** `bash tests/plugin/test-claude-md-hygiene.sh && bash tests/ci/test-workflow-shape.sh`

- AGENTS.md (commands list, the `just ci` description, the pre-commit/pin note at line 33): tiers, `ci-tools.env`, `hooks-install`, the weekly full run.
- CHANGELOG `[Unreleased]` entries (brief, one line each). Fix the stale `docs/BACKLOG.md` line that says `tests/pi` is outside `just ci`.
- Leave a `Decision candidate:` note in Findings for `/update-docs`: "CI tiers: `just ci` is full; PR/main run the path-selected normal tier; releases need a green full run" (promoted only with approval).
- Extend the hygiene test with assertions that AGENTS.md documents `ci-fast`, `ci-normal`, `ci-tools.env` and `hooks-install`; rerun the workflow-shape test after any YAML edit.
- Note that `release-script-tests` is not in `ci` by name, but `parity-tests` runs every one of its steps; not changed here.

### Phase 7: Portable CI/test guidance snippet

**Impl files:** `docs/global-ci-guidance.md`
**Test files:** `tests/ci/test-guidance-snippet.sh`
**Test command:** `bash tests/ci/test-guidance-snippet.sh`

- Draft a short, project-neutral snippet (about 15 lines) from what the measurements showed: pin runner and tool versions; parallel by default; one command shared by local and CI tiers; heavy suites local, CI is the pinned-environment check; never re-run a full suite per fixer round; weekly full with same-SHA skip.
- Test asserts the file stays under 25 lines and names no skein-specific paths.
- Hand-over to sync-computer's Claude is a separate step the user triggers; this plan does not edit `~/.claude/CLAUDE.md`.

## Technical Specifications

### Files to Modify
- `.github/workflows/ci.yml` — select job, group jobs, triggers, `run-name`, permissions (Phase 4).
- `justfile` — split `parity-tests` and `gauntlet-tests` into sub-recipes (aggregates keep their names), add `ci-fast`, `ci-normal`, `ci-tests`, `hooks-install`, read `ci-tools.env`, pinned ruff in `lint-python`.
- `.pre-commit-config.yaml` — pre-push hook; revs kept equal to `ci-tools.env`.
- `ruff.toml` — pin-comment points at `ci-tools.env`.
- `AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/BACKLOG.md` — docs.

### New Files to Create
- `ci-tools.env` — single source of tool versions.
- `scripts/lib/ci-groups.sh` — group→recipe map.
- `scripts/check-ci-coverage.sh`, `scripts/ci-select.sh`, `scripts/ci-last-full-run.sh`.
- `tests/ci/test-ci-groups.sh`, `test-tool-pins.sh`, `test-ci-select.sh`, `test-workflow-shape.sh`, `test-last-full-run.sh`, `test-prepush-hook.sh`, `test-guidance-snippet.sh`.
- `docs/global-ci-guidance.md`.

### Architecture Decisions
- `just ci` remains the full tier and the name conduct's CI-parity gate discovers (`ci_parity.py` priority is `just ci` first).
- Path selection is a local script, not a third-party action, so it is testable and behaves the same in `just ci-normal`.
- The pre-push hook uses the existing pre-commit framework (a `pre-push` stage) instead of a second hook mechanism or `core.hooksPath`, which would bypass the installed pre-commit hook.
- The runner stays pinned (`ubuntu-24.04`) deliberately; moving it is an explicit edit of `ci-tools.env`.
- No branch protection is added.

### Dependencies
- PR #71 merged first (touches the same `runs-on` lines of `ci.yml`).
- Tools already in use: `gh`, `jq`, `uv`, `just`, `pre-commit` (optional locally), `yq` or `jq` for workflow-shape assertions (confirm availability in Phase 4).

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Group map | Phase 1 `ci-groups.sh` | Phase 3 `ci-select.sh`, Phase 4 workflow, `check-ci-coverage.sh` | Group names are stable identifiers; every `ci:` recipe is in exactly one group. |
| Tool pins | Phase 2 `ci-tools.env` | justfile, workflow, pre-commit config | One key per tool; pre-commit revs must equal it. |
| Selection output | Phase 3 `ci-select.sh` | Phase 4 `select` job | Group names, one per line; unknown path selects all groups. |
| Full-run identity | Phase 4 `run-name` + `ci-last-full-run.sh` | Phase 4 schedule skip; the follow-up `/release` gate plan | `run-name` is `ci <tier> <full sha> (<event>)`. `ci-last-full-run.sh <sha>` exits 0 and prints the run id only for a full run on that exact `head_sha`, under 7 days old, whose group jobs all succeeded; any other outcome is non-zero. The release gate reuses it unchanged. |
| Pre-push | Phase 5 hook | developer `git push` | Runs `just ci-fast` only; never a test group. |

## Architecture & Call Flow

Component graph:

```mermaid
graph LR
  Dev["Developer / agent"] -->|"git push"| PP["pre-push hook (just ci-fast)"]
  PP -->|"passes"| GH["GitHub: ci.yml"]
  GH --> SEL["select job (scripts/ci-select.sh)"]
  SEL --> NORM["normal tier: parallel group jobs"]
  SCHED["weekly schedule"] --> SKIP["scripts/ci-last-full-run.sh"]
  SKIP -->|"no green full run on this SHA under 7d"| FULL["full tier: every group"]
  DISP["workflow_dispatch tier=full"] --> FULL
  REL["/release (follow-up plan)"] -->|"ci-last-full-run.sh SHA"| GH
  REL -->|"none: dispatch tier=full and wait"| DISP
  Dev -.->|"just ci = full tier locally"| FULL
```

Trigger order:

```mermaid
sequenceDiagram
  participant D as Developer
  participant H as pre-push hook
  participant G as GitHub ci.yml
  participant R as /release (follow-up)
  D->>H: git push
  H-->>D: ci-fast (lint, sync, parity, decisions), bypassable
  D->>G: PR opened or updated
  G->>G: select, then parallel normal-tier jobs
  Note over G: weekly schedule and dispatch run the full tier
  D->>R: /release X.Y.Z (after merge)
  R->>G: green full run on this exact SHA?
  alt none
    R->>G: dispatch tier=full, wait
    G-->>R: pass or fail (fail: no tag)
  end
  R-->>D: Step 4 shows "full CI: green on SHA"
```

Context lifecycle:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| ci-fast | `git push` (hook) | local tree | none | pass or block the push |
| select | PR or `main` push | changed-file list | job outputs (per run) | feeds the job matrix |
| normal jobs | select outputs | checkout, pinned tools | job logs only | PR check status |
| weekly full | cron | last-green-run lookup via `gh` | run name `ci full <full sha> (schedule)` | skip or run |
| dispatch full | manual or `/release` | `tier=full` input | run name | `/release` polls to completion |
| release gate | `/release X.Y.Z` (follow-up) | release SHA | none; status shown at Step 4 | hard stop on red or missing |

## Testing Notes

### Test Approach
- [ ] Coverage check fails when a recipe is added to `ci:` but not to a group, and when one is listed twice.
- [ ] `ci-select.sh` table-driven cases (see Phase 3), run on macOS and Ubuntu 24.04.
- [ ] Workflow-shape assertions (jobs per group, triggers, `run-name`, permissions, no unpinned installs).
- [ ] `ci-last-full-run.sh` against canned `gh` JSON: green same SHA, red, cancelled, in-progress, stale, other tier, none.
- [ ] Manual: a PR run (normal tier) and a `tier=full` dispatch on the branch; compare wall-clock with the 16–31 min baseline.

### Test Results
- [ ] `just ci` passes locally and on CI
- [ ] New tests added and passing
- [ ] Measured PR wall-clock recorded in Findings

### Edge Cases Tested
- [ ] Docs-only PR runs only the always-on set
- [ ] A rename out of a selected tree still selects that tree
- [ ] Scheduled run skips on a green same-SHA run, runs on red
- [ ] `--no-verify` bypasses the pre-push hook; CI still runs

## Acceptance Criteria

- The first scheduled run after merge executes (or correctly skips) and is recorded in Findings.
- Normal-tier PR wall-clock is under 10 minutes (baseline 16–31); no group job exceeds a limit set from the Phase 1 measurements and recorded in Findings.
- `just ci` still runs everything and exits non-zero on any failure; conduct's CI-parity gate needs no change.
- Local `just ci` is no longer blocked by a newer Homebrew ruff.
- The coverage check proves every `ci:` recipe runs in the full tier on `schedule` and `tier=full`.
- A scheduled run on an unchanged SHA with a green full run under 7 days old does not execute the groups.
- `run-name` of a full run is `ci full <full sha> (<event>)`; `ci-last-full-run.sh` is documented as the contract for the release gate.
- Code reviewed and approved
- Tests passing
- Documentation updated (AGENTS.md, README, CHANGELOG)

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Measure, define groups, enforce coverage
- [ ] Phase 2: Pin tools in one file
- [ ] Phase 3: Path selection and tier recipes
- [ ] Phase 4: Workflow restructure
- [ ] Phase 5: Pre-push fast tier
- [ ] Phase 6: Docs, decision candidate, cleanup
- [ ] Phase 7: Portable CI/test guidance snippet

## Findings

- 2026-12-01: `release-script-tests` is not in `ci` by name; `parity-tests` runs all of its steps.
- 2026-12-01: Codex review (read-only) found 2 blockers and 6 majors, all folded into the phases above; Phase 4 live behaviour (dispatch, schedule) is verified only after a push.
- 2026-12-01: local per-recipe timings (macOS, one run): lint-scripts 24 s, check-sync 0 s, check-decisions 1 s, check-trunk-snippet-parity 0 s, release-baseline-check 0 s, parity-tests 699 s. The remaining recipes are appended when the timing run finishes.
- Follow-up plans: (3) `/release` full-CI gate for the Claude, Codex and Pi release skills, using the Full-run identity seam above.
