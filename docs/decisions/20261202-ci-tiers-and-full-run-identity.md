# CI runs a path-selected normal tier; a full run is the leg set on one SHA

**Status**: active
**Date**: 2026-12-02
**Applies to**: .github/workflows/ci.yml, justfile, ci-tools.env, scripts/ci-*.sh, scripts/check-ci-coverage.sh, scripts/lib/ci-*.sh, tests/ci/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261201-feature-ci-restructure.md

## Decision
`just ci` is the full tier: every group in the map (`scripts/lib/ci-groups.sh`) except the CI-only `extra` groups. Pull requests and pushes to `main` run the normal tier: `scripts/ci-select.sh` picks groups from the changed paths, and any path it cannot place selects every group. `workflow_dispatch` runs every group, `py313` included; `schedule` runs every group too, unless `ci-last-full-run.sh` already finds a full run on the SHA, in which case the scheduled run skips the groups (`scripts/ci-plan.sh`) and its `ci-complete` verdict accepts the skip.
- A "full run" is defined by its leg set on one SHA, not by a run title or an event name. `scripts/ci-last-full-run.sh <sha>` accepts a successful `push`, `schedule` or `workflow_dispatch` run on exactly that `headSha` whose jobs include a successful `group (<leg>)` for every leg in the map. `pull_request` runs never qualify, and neither does a skip-only run.
- Every leg is one `just ci-group <name>` call, and the map, the matrix and the coverage check all read the same group list.
- Tool versions live in `ci-tools.env`; lint runs hermetically through `uv tool run` at those pins.

## Why
A single serial `just ci` took about 22 minutes on the runner, and most pull requests touch a small part of the tree. Running only the groups a change can affect cuts the wait, while the weekly and dispatch full runs keep the whole suite checked. Defining a full run by its leg set means a shard rebalance or a new group cannot make an old green run count as full.

## Alternatives rejected
- Run everything on every pull request: about 22 minutes of serial work for a docs edit.
- Define a full run by `run-name` or by the triggering event: neither reads job results, so a skipped or partial run could pass.
- Keep host-installed linters: local and CI lint drifted (ruff 0.17.6 against 0.16.6, shfmt 3.15.0 against 3.14.1).

## Consequences
- A new test recipe must join exactly one group, or `check-ci-coverage.sh` fails the build.
- The slowest single command (`tests/release/test-scripts.sh`, about 588 s) sets the floor for any leg's wall-clock; a shorter run needs that script split.
- The release flow checks for a full run on the release SHA with `ci-last-full-run.sh`; until the release-gate plan automates it, that is a manual step in AGENTS.md.
