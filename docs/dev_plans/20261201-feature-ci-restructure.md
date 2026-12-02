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

`.github/workflows/ci.yml` runs one serial `just ci` step: 15–31 minutes over 25 recent runs (the 26.04 verification run took 31). Per-recipe CI durations do not exist yet because the workflow has one step; Phase 1 derives them from the `just` echo lines in the step log. Local macOS timings from one run: `parity-tests` 699 s, `gauntlet-tests` 551 s, `pytest-tests` 257 s, `plugin-tests` 68 s, `pi-tests` 41 s, `lens-tests` 31 s, `lint-scripts` 24 s, `reconciliation-tests` 20 s, the rest under 2 s (about 1690 s serial). Three heavy recipes hold 89% of the time. Nothing is a required check: `main` has no branch protection and no rulesets, so renaming or splitting jobs breaks no gate.

Local and CI drift is a recurring cost. Seen in PR #66: an older CI shellcheck (SC2317), GNU vs BSD `stat -f`, and ruff 0.17.6 locally vs the 0.16.6 pin. Today local shfmt is 3.14.1 against a v3.12.0 pin, and Homebrew only ships the latest, so a "fail on mismatch" guard would make local `just ci` red with no code fix. Issue #59 (Ubuntu 26.04 runner drift) is fixed separately in PR #71, which also keeps the `ubuntu-24.04` pin with a comment. This plan owns the pinning policy from here.

Decisions settled in grill sessions on 2026-12-01:
- No required checks exist, so this plan does not add branch protection.
- `main` push runs the normal tier. A weekly scheduled run executes every group and skips only when a green full run on the same SHA is under 6 days old (not 7: the cron period is 7 days, so a 7-day window would make scheduler jitter decide the skip). `workflow_dispatch` runs every group on demand and never skips.
- `just ci` stays the full tier (conduct's CI-parity gate and the "local gate = `just ci`" rule do not change). New recipes: `ci-fast`, `ci-normal`, `ci-group NAME`, `ci-tests`, `push`.
- Job shape: one dynamic matrix job generated from the group map (`fromJSON`), run through `just ci-group NAME`, aggregated by a `ci-complete` job.
- Full-run identity is the leg set: a run is *full* when, on one exact `headSha`, every leg the map defines has a successful job. The run title is a display label only (no tier in it), so no tier derivation lives in YAML. A normal-tier run that happened to select every group therefore qualifies, because it did run everything.
- `ci-tools.env` is *sourced* by the recipes that need it (not loaded through `just` dotenv settings, which would stop `.env` loading). Keys are prefixed `SKEIN_CI_`.
- Lint tools are hermetic: ruff, shellcheck and shfmt run through `uv tool run` at the pinned versions, so a host install cannot drift and there is no version guard or local install precondition. gh, jq, git, bash, coreutils come from the runner image or the host and stay outside the pin policy. `pre-commit` is no longer required to run `just ci`.
- No repo pre-push hook. `skein:release` hard-stops when any file exists at the effective `pre-push` path, and `fan-out.sh publish` would run the hook twice. The fast gate is `just push [args]` (runs `ci-fast`, then `git push`); direct `git push`, the release skill and fan-out are untouched.
- Shards are separate sub-recipes. `parity-tests` and `gauntlet-tests` stay as aggregates; the tests that read their justfile text are retargeted to check registration by reachability from `ci:`.
- Until the `/release` gate plan lands, `main` has no automatic full run before a release: Phase 6 adds a manual confirm-or-dispatch step to the AGENTS.md release procedure.
- Conduct never pushes. The push, live verification and rebalance are a manual post-conduct checkpoint (not a conduct phase); `Review Gates` is `none` and `review-gauntlet` runs by hand after it.
- The `/release` full-CI gate is a separate follow-up plan that reuses this plan's contract (see Integration Seams).
- Global CI/test guidance goes to sync-computer as a finished snippet (Phase 7), not edited here.

Preconditions, checked before `/conduct` starts (not Phase 1 steps, because conduct stops when `HEAD` moves during a phase):
1. PR #71 is merged.
2. This branch is rebased onto the new `main` (`git rebase`; `git merge` is denied here).
3. `just ci` is green on the rebased tree.

## Requirements

- Every leaf recipe reachable from `just ci` belongs to exactly one CI group, and every group recipe is reachable from `just ci`, both enforced by one coverage check. "Covered" means the recipe itself, or all of its leaf recipes, sit in exactly one group; a group may list an aggregate or its leaves, never both. Extra Python-version legs are exempt (below).
- One implementation computes reachability from `ci:` (declared dependencies plus `just NAME` calls in recipe bodies, as `_reachable_from_ci` in `tests/parity/test_release_skill_contract.py` does). The coverage check and the registration helper both call it. A test asserts nothing reachable from `ci:` has a required parameter, an argument-carrying dependency or `confirm` (conduct's `repo_probes.py` returns False on those).
- The group map names a `core` group that is always on: `lint`, `check-sync`, `check-decisions`, `check-trunk-snippet-parity`, `release-baseline-check` and the coverage check. `ci-fast` runs exactly `core`. `ci-tests` is never in `core` (the fast gate must not recurse into the test suite).
- Python versions: the default leg runs on the runner's default interpreter. The map marks which groups also run under Python 3.13 (`SKEIN_CI_PY_EXTRA`); each such group gets one extra leg that exports `UV_PYTHON`. Leg names are `group (<name>)` and `group (<name>, py3.13)`; one function in the map lists every leg and the matrix and the full-run check both use it.
- Normal tier: groups selected from changed paths by `scripts/ci-select.sh`. A changed path that no rule places selects every group (fail safe). `scripts/ci-plan.sh` owns event, range, draft skip, last-full-run lookup, the `should_run` verdict and the final `ci-complete` verdict; nothing is decided inside YAML expressions. The only permitted expressions are `run-name`, `concurrency`, job `if`/`name`, the matrix `fromJSON` and env mappings; `test-workflow-shape.sh` pins their text and forbids `${{` inside any `run:` string.
- Full tier: every group, on `schedule` (unless skipped), `workflow_dispatch`, and locally via `just ci`.
- One matrix job runs one leg per selected group, `fail-fast: false`. A final `ci-complete` job (`if: always()`, `needs: [plan, group]`) passes only when `needs.plan.result` is success and either `should_run` is false or every group leg succeeded; a skipped, cancelled or failed `plan` fails it.
- The slow `parity-tests` and `gauntlet-tests` are sharded using the Phase 1 timings. A snapshot of their pre-split command lines is a test fixture and the shard union must equal it; a later edit to a sharded test updates the fixture in the same commit.
- Tool versions live in `ci-tools.env` (`SKEIN_CI_*` keys, unquoted `KEY=value`, no comments). Keys: runner, ruff, shellcheck-py, shfmt-py, shfmt pre-commit hook rev, uv, just, node, Pi CLI, PyYAML, extra Python version. The recipes source it, the workflow appends it to `$GITHUB_ENV`, and a test compares the pre-commit revs and the runner literal in `ci.yml` against it (the hook revs derive from the PyPI versions by a stated rule: `shellcheck-py` `0.11.0.1` ↔ hook `v0.11.0.1`; `shfmt-py` `3.12.0.2` ↔ hook `v3.12.0-2`).
- Scripts run on macOS and Ubuntu 24.04: bash 3.2 compatible (no associative arrays or `mapfile`), jq features available in 1.7.1 (the runner's version; local jq is newer), date arithmetic in `jq` with an injectable clock.
- Tests that read YAML use `uv run --with pyyaml==<pin>` and fail, never skip, when it is unavailable. (PyYAML parses the key `on` as boolean `True`; the shape test accounts for that.)
- `just push [args]` runs `just ci-fast` and, only on success, `git push [args]`. It is documented as the fast gate for people and agents; nothing installs a Git hook.
- The weekly full run skips when `scripts/ci-last-full-run.sh` finds a full run (leg-set identity) on the same `headSha`, under 6 days old (argument `--max-age-days`, default 6), excluding the current run. A skip-only run never qualifies.
- `run-name` is `ci <sha> (<event>)` with the full SHA (`github.event.pull_request.head.sha` on PRs, `github.sha` otherwise); Actions expressions cannot slice a SHA.
- Gauntlet fixer rounds keep running `just ci` locally; no extra pushes are introduced.

## Review Focus

- The coverage invariant, in both directions, over the single reachability implementation; the matrix and `ci-group` are generated from the same map; removing a shard, a group or an unsharded recipe fails a test. It must hold for the weekly and dispatch runs, not only PRs.
- Fail-safe selection: an unclaimed, deleted, renamed or oddly named path selects everything and prints why. Local `ci-normal` must see uncommitted and untracked files, because conduct tests before it commits.
- Workflow security: minimal `permissions` (`contents: read`, `actions: read`), no expression interpolated into `run:` steps, `GH_TOKEN` bound only in the steps that call `gh`, `timeout-minutes` on every job.
- Same-SHA skip must not skip a *red*, *cancelled* or skip-only run, must key on the leg set and the exact `headSha`, and must exclude the current run.
- Draft PRs: `ci-plan.sh` returns `should_run=false` with a printed reason, and `ci-complete` treats that as success; a skipped `plan` is a failure.
- Actions semantics stated as fact (job `needs`/`if` skipping, matrix job names in `gh run view`, `displayTitle` vs `run-name`, schedule only on the default branch, `workflow_dispatch` accepting a ref whose file differs from `main`, `pull_request` firing for a non-`main` base) are named assumptions, verified in the post-conduct checkpoint against real runs. GitHub also disables scheduled workflows on public repositories after 60 days without activity; AGENTS.md says so and the interim release step does not depend on the schedule.
- Hermetic lint assumes `shellcheck-py` and `shfmt-py` ship wheels for macOS arm64 and Linux x86_64; Phase 2 verifies locally first and, if a wheel is missing, falls back to a pinned release binary with a checksum.
- Conduct commits a phase only after its tests pass, so no phase test or validation may depend on a remote run of unpushed code.
- No plan decision supersedes `docs/decisions/20261128-no-push-before-the-gate.md`. The earlier pre-push hook design conflicted with it and with `skein:release`; it was dropped.
- Mirrors: nothing here edits a skill under `plugins/`, so the Claude/Codex/Pi mirror rules do not apply; confirm.

## Implementation Checklist

The Implementation Checklist is part of the immutable contract above the review marker. Conduct walks Phases 1–7 and then runs its CI-parity gate (`just ci`, long; run it backgrounded). The manual checkpoint after it is not a conduct phase.

### Phase 1: Measure, define groups and shards, enforce coverage, retarget existing tests

**Impl files:** `scripts/lib/ci-groups.sh, scripts/lib/ci-reachable.sh, scripts/check-ci-coverage.sh, justfile, AGENTS.md, tests/parity/test-conduct-repo-probes-parity.sh, tests/parity/test-no-ungated-push.sh, tests/parity/test-fanout-branch-guard.sh, tests/parity/test-fanout-no-push.sh, tests/parity/test-fanout-record-parity.sh, tests/parity/test-conduct-skip-prose.sh, tests/parity/test_release_skill_contract.py, tests/gauntlet/test-goal-docs.sh`
**Test files:** `tests/ci/test-ci-groups.sh, tests/ci/fixtures/pre-split-parity-tests.txt, tests/ci/fixtures/pre-split-gauntlet-tests.txt`
**Test command:** `bash tests/ci/test-ci-groups.sh && just ci-group core && bash tests/plugin/test_manifests.sh && bash tests/parity/test-prompt-parity-extended.sh && bash tests/gauntlet/test-goal-docs.sh && bash tests/parity/test-conduct-repo-probes-parity.sh && bash tests/parity/test-no-ungated-push.sh && bash tests/parity/test-fanout-branch-guard.sh && bash tests/parity/test-fanout-no-push.sh && bash tests/parity/test-fanout-record-parity.sh && bash tests/parity/test-conduct-skip-prose.sh && uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py -q`
**Goal:** The group map is the single source for the CI matrix and `just ci-group`; `ci:` stays a hand-written list that the coverage check proves equal to the map in both directions; splitting a recipe never leaves `just ci` red.

- Record timings in Findings: per-recipe Ubuntu durations from the `just` echo lines and timestamps of a recent CI step log; per-test timings inside `parity-tests` and `gauntlet-tests`. Record the chosen group names and shard layout in Findings before Phase 2 starts (group names are stable identifiers from here on).
- Define groups in `scripts/lib/ci-groups.sh` (name, recipes, `always_on`, path globs, `reads_docs`, optional extra Python), balanced by the measurements; add the function that lists every leg.
- Split `parity-tests` and `gauntlet-tests` into shard sub-recipes; keep the original names as aggregates. `scripts/check-prompt-parity.sh` stays the first command of the first parity shard and shards stay plain linewise command lists, because `test-prompt-parity-extended.sh` copies the justfile into a fake root, expects that failure text first and stubs `bash`. Store the pre-split command lines as fixtures; the test asserts the shard union equals them (no command dropped or duplicated).
- Add `just ci-group NAME` (runs the named group's recipes from the map, exports `UV_PYTHON` for an extra-Python leg; an unknown or empty name fails and a failing recipe propagates) and `ci-tests` (globs `tests/ci/test-*.sh`, fails on an empty match); `ci-tests` belongs to a group, never to `core`.
- Add `scripts/lib/ci-reachable.sh` (single reachability implementation and the `ci_recipe_registered` predicate) and `scripts/check-ci-coverage.sh`: exit non-zero naming a missing, unreachable or duplicated recipe, a group that lists an aggregate and its leaf, a dropped shard, and any parameterised or `confirm` recipe reachable from `ci:`. Register the check in `ci` and `core`.
- Retarget the six parity suites, `test_release_skill_contract.py` and `test-goal-docs.sh` to `ci_recipe_registered`. Pytest ids stay unchanged so `release-baseline-check` stays green.
- Add the new recipes to the AGENTS.md Commands block (`tests/plugin/test_manifests.sh` fails a `tests/*.sh`-running recipe that is not listed, and needs a `just ci-tests` line).
- `tests/ci/test-ci-groups.sh` cases: map vs `ci:` both directions, duplicate, aggregate-plus-leaf, dropped shard, removed unsharded group (group names and the direct `ci:` dependency list pinned in a fixture), `ci-fast` equals `core`, `ci-tests` not in `core`, `ci-group` unknown name, empty name and failure propagation, a scratch-justfile registration helper (unreachable fails, dependency chain passes, `just NAME` body call passes, comment-only mention fails, substring path fails).
- Budget: the phase command is about 200 s locally (existing commands ~127 s, prompt-parity 37 s, `core`/`ci-tests` ~40 s) against conduct's 300 s default test timeout; record the measured time in Findings.

### Phase 2: Pin tools in one file, hermetic lint

**Impl files:** `ci-tools.env, scripts/lib/ci-tools.sh, justfile, .pre-commit-config.yaml, ruff.toml, .github/workflows/ci.yml (tool-install steps only)`
**Test files:** `tests/ci/test-tool-pins.sh, tests/parity/test-prompt-parity-extended.sh`
**Test command:** `bash tests/ci/test-tool-pins.sh && bash tests/parity/test-prompt-parity-extended.sh && bash tests/ci/test-ci-groups.sh && just ci-group core`
**Goal:** One edit changes a tool version everywhere it is installed; a test fails on any drifted copy; local lint cannot silently use a different ruff, shellcheck or shfmt than CI, and needs no host install of them.

- First verify locally that `uv tool run --from shfmt-py==3.12.0.2 shfmt --version` and `uv tool run --from shellcheck-py==0.11.0.1 shellcheck --version` work on this machine; record the result in Findings. If either wheel is missing for a platform, switch that tool to a pinned release binary with a checksum and note it.
- Create `ci-tools.env` with the keys listed in Requirements. `scripts/lib/ci-tools.sh` sources it and exports the `uv tool run` invocations used by `lint-python` (ruff) and `lint-scripts` (shellcheck, shfmt). `just` dotenv settings stay as they are (`dotenv-load` keeps loading `.env`).
- In `ci.yml` replace the unpinned apt shellcheck and any unpinned installs with the pinned versions: this phase owns the install-step edits; Phase 4 owns structure only. The existing pre-commit hooks keep their revs, equal to `ci-tools.env` by the stated derivation rule.
- Tests: pre-commit revs and the runner literal equal `ci-tools.env`; the workflow installs only pinned tools (an explicit allowlist of unpinned runner-image tools: `git`, `gh`, `jq`, `bash`); a fake failing `ruff`, `shellcheck` and `shfmt` first on `PATH` do not change `just lint`; an exported conflicting `SKEIN_CI_RUFF` does not change the pinned run; a `.env` value (`MANAGED_SKILLS`) still reaches a recipe, probed at recipe level; the file obeys the `$GITHUB_ENV` grammar. The fake-root tests in `test-prompt-parity-extended.sh` (which copy only the justfile) keep passing.
- Note in Findings the starting drift on this machine (ruff 0.17.6, shfmt 3.14.1) that hermetic lint removes.

### Phase 3: Path selection and tier recipes

**Impl files:** `scripts/ci-select.sh, scripts/lib/ci-groups.sh, justfile`
**Test files:** `tests/ci/test-ci-select.sh`
**Test command:** `bash tests/ci/test-ci-select.sh && bash tests/ci/test-ci-groups.sh && just ci-group core`
**Goal:** Selection is a pure function of changed paths: table-driven, testable offline, and anything it cannot place selects every group, with the reason printed to stderr.

- `scripts/ci-select.sh --base <ref> [--head <ref>]` prints selected group names, one per line, on stdout (reasons go to stderr only), from NUL-delimited `git diff --name-status -z` (renames, deletes and copies count every path; a type change counts as a change). Without `--head` (local `ci-normal`) it diffs the merge-base against the working tree and adds untracked files, so conduct's pre-commit test runs see their own changes. A missing ref, a new branch (all-zero `before`) or any diff error selects everything. `ci-plan.sh` chooses the CI ranges (Phase 4).
- First version is deliberately conservative; the speedup comes mostly from parallelism, and finer narrowing is decided from post-conduct measurements. Rules: (a) `site/**` selects `site-tests` plus `core`; (b) a pure-doc change (`AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/**`, `.claude/CLAUDE.md`, `.env.example`) selects `core` plus every group marked `reads_docs`; (c) everything else, including `plugins/**`, `scripts/**`, `tests/**`, `justfile`, `ci-tools.env`, `.github/**`, `.pre-commit-config.yaml`, `ruff.toml` and any unclaimed path, selects every group.
- A check keeps `reads_docs` honest: scan `tests/` and `plugins/*/skills/*/tests` for the doc paths above and fail when a test file referencing one lives in a group without `reads_docs`. The expected output of the doc-only table rows is derived from the same marks, never hand-listed.
- Add `just ci-fast` (the `core` group), `just ci-normal` (`core` plus the selected groups through `ci-group`) and `just push [args]` (runs `ci-fast`, then `git push {{args}}` only on success).
- Cases with expected outputs: empty diff, docs-only (`AGENTS.md`-only selects `core` plus the `reads_docs` groups), `site/`-only, one skill file (selects all), a `scripts/` change, a rename out of a selected tree, a rename into one, a copy, a type change, a deleted path, an unclaimed top-level path, a path with a space, a path with a newline, a missing ref, an all-zero `before`, a diff error, uncommitted and untracked files in local mode, stdout carrying only group names while reasons appear on stderr.

### Phase 4: Workflow restructure

**Impl files:** `.github/workflows/ci.yml, scripts/ci-plan.sh, scripts/ci-last-full-run.sh, scripts/lib/ci-groups.sh`
**Test files:** `tests/ci/test-workflow-shape.sh, tests/ci/test-ci-plan.sh, tests/ci/test-last-full-run.sh, tests/ci/test-tool-pins.sh`
**Test command:** `bash tests/ci/test-workflow-shape.sh && bash tests/ci/test-ci-plan.sh && bash tests/ci/test-last-full-run.sh && bash tests/ci/test-ci-groups.sh && bash tests/ci/test-tool-pins.sh && just ci-group core`
**Goal:** PR and `main` runs execute the normal tier in parallel; `schedule` and `workflow_dispatch` run every group; the weekly run skips only on a full run for the same SHA under 6 days old; one stable check (`ci-complete`) reports the result.

- `plan` job (always runs, including on drafts) runs `scripts/ci-plan.sh`, which owns event, the diff range (PR: merge-base to head; push: `before` to `after`; dispatch and schedule: everything), the draft decision (`should_run=false` with a printed reason), the last-full-run lookup for `schedule` only, and outputs `should_run` and the leg JSON. A `verdict` subcommand takes `plan` result, `should_run` and `group` result and returns the `ci-complete` exit status. Table tests cover: schedule with and without a full run, dispatch, push to `main`, PR, draft PR, a failed `gh` call, and every verdict row (plan skipped/failed/cancelled, `should_run` false, group success/failure/cancelled/skipped).
- `group` job: one matrix job from the `plan` output, `fail-fast: false`, named `group (<leg>)`, runs `just ci-group <name>` (extra Python legs export `UV_PYTHON`). `ci-complete` has `if: always()`, `needs: [plan, group]` and runs `ci-plan.sh verdict`. Keep `fetch-depth: 0`, concurrency (cancel only superseded PR runs; every other run has its own group) and the literal `ubuntu-24.04` runner.
- Triggers: keep PR (including `ready_for_review`) and push to `main`; add `schedule` (weekly cron). `workflow_dispatch` keeps no inputs and runs every group. `run-name` is `ci <sha> (<event>)`.
- `scripts/ci-last-full-run.sh <sha> [--max-age-days N]` queries `gh run list --workflow ci --commit <sha> --limit 50 --json databaseId,status,conclusion,createdAt,headSha`, excludes the current run (`GITHUB_RUN_ID`), requires `headSha` to equal the argument, then checks `gh run view --json jobs`: every leg from the map's leg list must have a successful job. Age is computed in `jq` from an injectable clock (`SKEIN_CI_NOW`). Exit 0 and the run id mean a full run under the age limit; anything else, including a `gh` failure, is non-zero.
- Cases for `test-last-full-run.sh`: green same SHA, red, cancelled, in-progress, skip-only success, one leg skipped or absent, a missing extra-Python leg, `headSha` mismatch, the 6-day boundary, newer red with an older green, no runs, a `gh` failure, a re-run attempt, a normal-tier run that selected every group.
- `test-workflow-shape.sh` (PyYAML, fails when the parser is missing) asserts: triggers, the pinned text of every permitted expression (`run-name`, `concurrency`, job `if`/`name`, matrix `fromJSON`), no `${{` inside any `run:` string, `permissions`, `timeout-minutes` on every job, `GH_TOKEN` bound only where `gh` runs, `ci-complete`'s `if: always()` and `needs`, `fail-fast: false`, `fetch-depth: 0`, the group job gated on `should_run`, the full-tier leg list equal to the map, and that removing a group from the map or the matrix fails.
- Local gate for this phase is these tests only. Live behaviour is verified in the post-conduct checkpoint, after an authorised push.

### Phase 5: `just push` fast gate

**Impl files:** `justfile`
**Test files:** `tests/ci/test-just-push.sh`
**Test command:** `bash tests/ci/test-just-push.sh && bash tests/ci/test-ci-groups.sh && just ci-group core`
**Goal:** `just push` runs `ci-fast` before any push and never pushes on failure; no Git hook is installed and the release skill and fan-out push paths are untouched.

- Test: copy the working tree (tracked and untracked files, not `HEAD`, because conduct tests before it commits) into a scratch clone with a scratch bare remote: a lint error leaves the remote unchanged and exits non-zero; a clean tree pushes; extra arguments reach `git push`; a failing `ci-fast` prints which group failed. Assert no `.git/hooks/pre-push` exists afterwards and that `.pre-commit-config.yaml` carries no `pre-push` stage.
- Target: `just ci-fast` under 60 s locally (hermetic lint included); record the measured time in Findings.
- Documented limits: `just push` is a convenience, not a gate; `git push` direct and `--no-verify`-style bypass remain possible and CI remains the check.

### Phase 6: Docs, interim release step, cleanup

**Impl files:** `AGENTS.md, README.md, CHANGELOG.md, docs/BACKLOG.md, justfile, .github/workflows/ci.yml`
**Test files:** `tests/plugin/test-claude-md-hygiene.sh, tests/ci/test-workflow-shape.sh`
**Test command:** `just plugin-tests && just pi-tests && just site-tests && bash tests/gauntlet/test-goal-docs.sh && bash tests/gauntlet/test-comment-policy-briefs.sh && bash tests/parity/test-in-your-own-words-docs.sh && bash tests/parity/test-no-ungated-push.sh && bash tests/parity/test-conduct-skip-prose.sh && bash tests/ci/test-workflow-shape.sh && just ci-group core && just ci-tests`

- AGENTS.md: the commands list, the `just ci` description, the pin note (line 33 region: hermetic lint, pre-commit now optional), tiers, `ci-tools.env`, `just push`, the weekly full run and the 60-day schedule-disable limit. Add an interim step to the release procedure: confirm with `scripts/ci-last-full-run.sh <sha>` that a full run is green on the release SHA, or dispatch the workflow and wait, before tagging, until the release-gate plan automates it.
- Fix the stale comment above `ci:` in the justfile (lines 250–252 say `ci.yml` runs `just ci` on every pull request) and the header comment of `ci.yml`; the `ci.yml` edit is a comment only.
- CHANGELOG `[Unreleased]` entries (brief, one line each). Fix the stale `docs/BACKLOG.md` line that says `tests/pi` is outside `just ci`.
- Extend the hygiene test with assertions that AGENTS.md documents `ci-fast`, `ci-normal`, `ci-group`, `ci-tests`, `push`, `ci-tools.env` and the interim release step; rerun the workflow-shape test after any YAML edit.
- Leave `Decision candidate:` notes in Findings for `/update-docs` (promoted only with approval): "CI tiers: `just ci` is full; PR/main run the path-selected normal tier; a full run is the leg set on one SHA" and "No repo pre-push hook: `skein:release` requires its absence; the fast gate is `just push`".
- Note that `release-script-tests` is not in `ci` by name, but `parity-tests` runs every one of its steps; not changed here.

### Phase 7: Portable CI/test guidance snippet

**Impl files:** `docs/global-ci-guidance.md`
**Test files:** `docs/global-ci-guidance.md`
**Test command:** `test -s docs/global-ci-guidance.md && test "$(wc -l < docs/global-ci-guidance.md)" -le 25 && ! grep -Eqi 'skein|plugins/|just ci' docs/global-ci-guidance.md`

- Draft a short, project-neutral snippet (at most 25 lines) from what the measurements showed: pin runner and tool versions and run lint tools hermetically; parallel by default; one command shared by local and CI tiers; heavy suites local, CI is the pinned-environment check; push or re-run remote CI at gates only, not per fixer round (the full local suite still runs each round); weekly full run with a same-SHA skip; never install a repo pre-push hook that a release flow must hard-stop on.
- The file is a handover artifact with no permanent test: sync-computer's `~/.claude/CLAUDE.md` is authoritative once it accepts the snippet, and this file is then removed in a follow-up. This plan does not edit `~/.claude/CLAUDE.md`; the hand-over is a separate step the user triggers.

## Post-Conduct Checkpoint: push, verify on GitHub, rebalance (manual)

This is not a conduct phase: conduct finishes at Phase 7 and runs its CI-parity gate. Start here only after a green, backgrounded `just ci` and the user's authorisation of each push below (no `git push` happens before it).

- Push 1: the branch; open the PR. Observe the PR run (this PR changes `scripts/`, `tests/`, the justfile and `.github/`, so it selects every group and by the leg-set identity is a full run); record `createdAt` to `updatedAt` from `gh run view --json`.
- Optional dispatch: `gh workflow run ci.yml --ref feature/ci-restructure` (look the run up by branch and `workflow_dispatch` event; `gh` may not print the URL). `main`'s workflow already declares `workflow_dispatch`; if GitHub refuses a branch ref, the PR run above already serves as the full run.
- Push 2 (stacked throwaway PR, base `feature/ci-restructure`, non-draft so it runs): commit 1 edits one skill file, measuring which groups a skill edit selects; a draft-PR variant produces a real `should_run=false` run to capture as the skip-only fixture; commit 2 breaks one group on purpose and confirms `ci-complete` goes red. Closing that PR and deleting its branch needs the user (`gh pr close` is on the deny list).
- Capture real `gh run list` and `gh run view --json jobs` output from these runs as fixtures and add cases to `test-last-full-run.sh`. This verifies the named assumptions: the title vs `run-name`, matrix leg job names, how a skipped job appears, the group JSON on the skip path, the conclusion of a skip-only run, and that `if: always()` on `ci-complete` behaves as stated.
- Compare per-group durations with the Phase 1 estimates; rebalance the shards in the map, update the fixtures and the AGENTS.md Commands block, set `timeout-minutes` per job from the measured values, and run `just ci-tests` and `just plugin-tests`. A red first run may also need fixes to `ci-plan.sh`, `ci-last-full-run.sh`, `ci-select.sh` or `ci-tools.env`; batch the fixes into one push (Push 3) and end with a green `just ci`.
- Run `review-gauntlet` by hand after this checkpoint so review covers the fixture and rebalance commits.
- After merge, the first scheduled run is observed (or correctly skips) and recorded in a PR comment, not a commit to `main`; this is a non-gating follow-up.

## Technical Specifications

### Files to Modify
- `.github/workflows/ci.yml` — tool-install pins (Phase 2); `plan`/`group`/`ci-complete` jobs, triggers, `run-name`, permissions (Phase 4); header comment (Phase 6).
- `justfile` — shard sub-recipes (aggregates keep their names), `ci-group`, `ci-tests`, `ci-fast`, `ci-normal`, `push`, hermetic lint, stale comment.
- `.pre-commit-config.yaml` — revs equal to `ci-tools.env`; no new hook.
- `ruff.toml` — pin comment points at `ci-tools.env`.
- `AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/BACKLOG.md` — docs and the interim release step.
- Retargeted tests (Phase 1): `tests/parity/test-conduct-repo-probes-parity.sh`, `test-no-ungated-push.sh`, `test-fanout-branch-guard.sh`, `test-fanout-no-push.sh`, `test-fanout-record-parity.sh`, `test-conduct-skip-prose.sh`, `tests/parity/test_release_skill_contract.py`, `tests/gauntlet/test-goal-docs.sh`.

### New Files to Create
- `ci-tools.env`, `scripts/lib/ci-tools.sh`, `scripts/lib/ci-groups.sh`, `scripts/lib/ci-reachable.sh`.
- `scripts/check-ci-coverage.sh`, `scripts/ci-select.sh`, `scripts/ci-plan.sh`, `scripts/ci-last-full-run.sh`.
- `tests/ci/test-ci-groups.sh`, `test-tool-pins.sh`, `test-ci-select.sh`, `test-ci-plan.sh`, `test-workflow-shape.sh`, `test-last-full-run.sh`, `test-just-push.sh`, plus `tests/ci/fixtures/`.
- `docs/global-ci-guidance.md` (handover artifact).

### Architecture Decisions
- `just ci` remains the full tier and the name conduct's CI-parity gate discovers (`ci_parity.py` priority is `just ci` first; the hand-written `ci:` list keeps the probe working).
- The group map is the single source for the matrix, the leg list and `ci-group`. `ci:` stays a hand-written list; the coverage check enforces equality with the map in both directions, using one reachability implementation shared with the registration helper.
- Decisions about event, range, draft, skip and the final verdict live in scripts with offline tests, not in YAML expressions; the only expressions are a short allowlist pinned by a test.
- Full-run identity is the leg set on one SHA, not a title or a tier flag.
- Path selection is a local script, not a third-party action, so it is testable and behaves the same in `just ci-normal`. The first version is conservative.
- No Git hook. `just push` is the fast gate, so `skein:release` (which hard-stops on any `pre-push` file) and `fan-out.sh publish` are unaffected.
- Lint tools run through `uv tool run` at pinned versions; no host-version guard.
- The runner stays pinned (`ubuntu-24.04`) deliberately; moving it means editing both `ci-tools.env` and the `ci.yml` literal (a test fails if they differ).
- No branch protection is added.

### Dependencies
- PR #71 merged first (touches the same `runs-on` lines of `ci.yml`).
- Tools: `gh`, `jq` (1.7.1 floor), `uv`, `just`, PyYAML via `uv run --with` for YAML-reading tests.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Group map | Phase 1 `ci-groups.sh` | `ci-select.sh`, `ci-plan.sh`, `just ci-group`, `ci-last-full-run.sh`, workflow matrix, `check-ci-coverage.sh` | Group names are stable identifiers; every leaf recipe reachable from `ci:` is covered by exactly one group; the map also lists every leg. |
| Reachability | Phase 1 `ci-reachable.sh` | `check-ci-coverage.sh`, the eight retargeted suites | One implementation: declared dependencies plus `just NAME` body calls; rejects parameterised or `confirm` recipes. |
| Run one group | Phase 1 `just ci-group NAME` | `ci-normal`, every matrix leg | Runs exactly the group's recipes; unknown name fails; extra-Python legs export `UV_PYTHON`; `core` is the always-on group. |
| Tool pins | Phase 2 `ci-tools.env` | justfile, workflow, pre-commit config | `SKEIN_CI_*` keys, unquoted `KEY=value`, no comments; hook revs derive from the PyPI versions by the stated rule; the runner literal must match. |
| Selection output | Phase 3 `ci-select.sh` | Phase 4 `ci-plan.sh` | Group names only on stdout, one per line, reasons on stderr; anything unclaimed or any error selects all groups. |
| Plan output | Phase 4 `ci-plan.sh` | workflow `group` and `ci-complete` jobs | Outputs `should_run` and the leg JSON; owns the draft decision; `verdict` subcommand returns the `ci-complete` status. |
| Leg names | Phase 4 workflow | `ci-last-full-run.sh`, release gate | Each leg is `group (<name>)` or `group (<name>, py3.13)`; the expected set comes from the map's leg list. |
| Full-run identity | Phase 4 `ci-last-full-run.sh` | weekly skip; the follow-up `/release` gate plan | `ci-last-full-run.sh <sha> [--max-age-days N]` exits 0 and prints the run id only when, on that exact `headSha`, every expected leg is successful, the run is under the age limit (default 6 days) and it is not the current run; any other outcome is non-zero. The release gate reuses it unchanged and passes its own max age. |
| Fast gate | Phase 5 `just push` | developers and agents | Runs `ci-fast`, then `git push`; never installs a hook; release and fan-out pushes are unaffected. |

## Architecture & Call Flow

Component graph:

```mermaid
graph LR
  Dev["Developer / agent"] -->|"just push"| FAST["ci-fast = core group"]
  FAST -->|"passes"| GIT["git push"]
  Dev -->|"git push (direct)"| GH
  GIT --> GH["GitHub: ci.yml"]
  MAP["scripts/lib/ci-groups.sh (group map and leg list)"] --> COV["check-ci-coverage.sh"]
  MAP --> GRP["just ci-group NAME"]
  MAP --> SEL["scripts/ci-select.sh (changed paths to groups)"]
  MAP --> LAST
  REACH["scripts/lib/ci-reachable.sh"] --> COV
  TOOLS["ci-tools.env (SKEIN_CI_* pins)"] --> GH
  TOOLS --> JF["justfile recipes (hermetic lint)"]
  TOOLS --> PC[".pre-commit-config.yaml revs (tested equal)"]
  GH --> PLAN["plan job: scripts/ci-plan.sh (event, range, draft, last full run, should_run)"]
  PLAN --> SEL
  PLAN --> LAST["scripts/ci-last-full-run.sh (same headSha, all legs green, under 6 days)"]
  PLAN --> MATRIX["group matrix: just ci-group NAME, one leg per group (plus py3.13 legs)"]
  MATRIX --> DONE["ci-complete (if: always, ci-plan.sh verdict)"]
  PUSHMAIN["push to main"] --> GH
  PR["pull_request (draft: should_run false)"] --> GH
  SCHED["weekly schedule"] --> GH
  DISP["workflow_dispatch (every group)"] --> GH
  REL["/release (follow-up plan)"] --> LAST
  REL -->|"none found: dispatch and wait"| DISP
  Dev -.->|"just ci = every group locally"| JF
  Dev -.->|"just ci-normal = selected groups locally"| SEL
```

Trigger order:

```mermaid
sequenceDiagram
  participant D as Developer
  participant P as just push
  participant G as GitHub ci.yml
  participant R as /release (follow-up)
  D->>P: just push
  P-->>D: ci-fast (core: lint, sync, decisions, parity snippet, baseline, coverage); push only on success
  D->>G: PR opened or updated, or push to main
  G->>G: plan (select groups, draft check), matrix legs, ci-complete verdict
  Note over G: weekly schedule runs every group unless a full run exists on this SHA; dispatch always runs every group
  D->>R: /release X.Y.Z (after merge)
  Note over D,R: Until the follow-up plan lands, AGENTS.md has a manual confirm-or-dispatch step
  R->>G: ci-last-full-run.sh on this exact SHA
  alt none found
    R->>G: dispatch and wait
    G-->>R: pass, or fail (fail: no tag)
  end
  R-->>D: Step 4 shows "full CI: green on SHA"
```

Context lifecycle:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| just push | developer or agent | local tree | none | `ci-fast` pass or block, then the push |
| plan | PR, `main` push, schedule or dispatch | event, changed-file list, draft flag, last-full-run lookup (schedule only) | job outputs (per run) | feeds the matrix and `ci-complete` |
| group legs | plan outputs | checkout, pinned tools | job logs only | each leg's result |
| ci-complete | all legs | plan result, `should_run`, group result | the PR check status | pass or fail the run |
| weekly full | cron | last-full-run lookup via `gh` | run title `ci <sha> (schedule)` | skip or run |
| dispatch | manual or `/release` | none | run title | `/release` polls to completion |
| release gate | `/release X.Y.Z` (follow-up) | release SHA | none; status shown at Step 4 | dispatch when missing; hard stop on red or a failed dispatch |

## Testing Notes

### Test Approach
- [ ] Coverage check fails when a `ci:` leaf is in no group, when a group recipe is not reachable from `ci:`, on a duplicate, on an aggregate-plus-leaf, when a shard or an unsharded group is dropped, and on a parameterised or `confirm` recipe.
- [ ] `ci-group` and the registration helper have their own positive and negative cases (Phase 1).
- [ ] `ci-select.sh` table-driven cases (see Phase 3), run on macOS and Ubuntu 24.04.
- [ ] `ci-plan.sh` table cases (event × draft × full-run state) and the `verdict` table.
- [ ] Workflow-shape assertions (see Phase 4), including removal of a group or the matrix failing.
- [ ] `ci-last-full-run.sh` against canned and, after the checkpoint, captured real `gh` JSON.
- [ ] `just push` test with a scratch clone and bare remote.
- [ ] Manual (checkpoint): a PR run, a draft run, one deliberately failing group.

### Test Results
- [ ] Each phase's test command passes (every one includes `just ci-group core`)
- [ ] `just ci` passes at the end of conduct and before the first push
- [ ] New tests added and passing
- [ ] Measured wall-clocks recorded in Findings

### Edge Cases Tested
- [ ] A docs-only PR runs `core` plus the `reads_docs` groups
- [ ] A rename out of a selected tree still selects that tree
- [ ] An unclaimed path selects every group and prints why
- [ ] Scheduled run skips on a full run under 6 days, runs on red, cancelled or skip-only
- [ ] A draft PR shows a green `ci-complete`; a skipped `plan` shows red

## Acceptance Criteria

- `just ci` still runs everything and exits non-zero on any failure; conduct's CI-parity gate needs no change. Each phase's test command (which includes `just ci-group core`) passes before its commit, and a full `just ci` is green at the end of conduct and before the first push.
- The coverage check proves, in both directions, that the groups cover exactly the leaf recipes `just ci` runs; the Python 3.13 legs are extra legs outside that rule.
- Local `just lint` uses the pinned ruff, shellcheck and shfmt without any host install; the pre-commit revs, the workflow installs and the runner literal match `ci-tools.env`.
- A scheduled run on an unchanged SHA with a full run under 6 days old does not execute the groups; proven offline by `test-ci-plan.sh` and `test-last-full-run.sh`, and by captured real `gh` JSON after the checkpoint.
- `ci-last-full-run.sh` is documented as the contract for the release gate; the run title carries no tier.
- No `pre-push` file exists after any test or install step; `skein:release` and `fan-out.sh publish` need no change.
- Provisional performance target (measured at the checkpoint on this PR's own all-groups run, `createdAt` to `updatedAt`): wall-clock under 10 minutes against the 15–31 minute baseline, and no single group job over a limit set from the Phase 1 timings and enforced by `timeout-minutes`. A miss triggers the rebalance; it is recorded, not hidden. Path narrowing is not part of this target: the first selection version selects every group for any `plugins/**` or `scripts/**` change.
- The AGENTS.md release procedure carries the interim manual full-run step.
- Code reviewed and approved
- Tests passing
- Documentation updated (AGENTS.md, README, CHANGELOG)

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Measure, define groups and shards, enforce coverage, retarget existing tests
- [ ] Phase 2: Pin tools in one file, hermetic lint
- [ ] Phase 3: Path selection and tier recipes
- [ ] Phase 4: Workflow restructure
- [ ] Phase 5: `just push` fast gate
- [ ] Phase 6: Docs, interim release step, cleanup
- [ ] Phase 7: Portable CI/test guidance snippet
- [ ] Post-conduct checkpoint: push, verify on GitHub, rebalance (manual)

## Findings

- 2026-12-01: `release-script-tests` is not in `ci` by name; `parity-tests` runs all of its steps.
- 2026-12-01: local per-recipe timings (macOS, one run): lint-scripts 24 s, check-sync 0 s, check-decisions 1 s, check-trunk-snippet-parity 0 s, release-baseline-check 0 s, parity-tests 699 s, gauntlet-tests 551 s, pytest-tests 257 s, plugin-tests 68 s, pi-tests 41 s, lens-tests 31 s, reconciliation-tests 20 s, site-tests under 1 s (about 1690 s serial). Three heavy recipes hold 89% of the time, so about three shards each for parity and gauntlet and two for pytest would put the longest leg near 4–5 minutes on this hardware (Ubuntu runners to be measured in Phase 1).
- 2026-12-01: pass 1: Codex (read-only) 2 blockers and 6 majors, all folded in. Pass 2 (`/review-plan`, run 20261202T011803Z): 73 findings, 8 open decisions grilled and accepted. Pass 3 (run 20261202T033825Z): 57 lens findings (4 Critical, 30 Important, 23 Minor) plus 9 contradictions. Grilled and accepted: drop the pre-push hook for `just push` (release skill hard-stops on any `pre-push` file; fan-out publish would run it twice), hermetic lint through `uv tool run` (local shfmt 3.14.1 vs pin 3.12.0), leg-set full-run identity (`run-name` cannot read a job output). Applied as standard fixes: Phase 8 moved out of the conduct-parsed phase list into a manual checkpoint; PR #71 merge and rebase moved to preconditions; per-phase test commands now include `just ci-group core`; Python 3.13 modelled as extra legs outside the coverage rule; aggregates and leaves defined; one reachability implementation; draft ownership and `ci-complete` verdict moved into `ci-plan.sh`; `workflow_dispatch` loses its `tier` input; first-version selection made conservative with a `reads_docs` check; `fail-fast: false`; jq 1.7.1 and bash 3.2 floors; 60-day schedule-disable limit documented. The plan is re-reviewed after this revision.
- Starting drift to record in Phase 2: local ruff 0.17.6 and shfmt 3.14.1 against pins 0.16.6 and 3.12.0; hermetic lint removes it.
- Follow-up plans: (3) `/release` full-CI gate for the Claude, Codex and Pi release skills, using the Full-run identity seam above; a finer path-to-group narrowing once the checkpoint has measurements; a repo pre-push hook only together with a release-skill change.
