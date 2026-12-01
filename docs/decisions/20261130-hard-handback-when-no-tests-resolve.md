# conduct hands back when no test command resolves

**Status**: active
**Date**: 2026-11-30
**Applies to**: plugins/skein/skills/conduct/*, plugins/skein-codex/skills/conduct/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261130-feature-conduct-handback-followups.md

## Decision
When no test command resolves for a phase, `conduct` hands back before any worker spawns. It does not warn, skip the tests and commit.

- The command resolves from `--test-cmd`, the phase's `**Test command:**` slot, or a repository default, in that order.
- `--no-tests` is the only way to skip tests. A phase then commits with the trailer `Tests: skipped (no test command)`.
- Resolution runs once per phase per call site, and the no-command hand-back fires once per phase: the entry advisory and the phase start each resolve once, and the hook-retry path reuses the phase-start resolution instead of resolving again.
- A probe that times out is not "no recipe": `_repo_default_test_cmd` stops at once and never falls through to a later probe's command, and the timeout note reaches the hand-back summary and persisted blocker, the entry advisory and, under `--no-tests`, the phase warnings and stderr. A phase skipped that way commits with `Tests: skipped (test-command probe timed out)`, so history tells a timeout from a missing command.
- The local-CI entrypoint and lint probes also stop on a `just`/`make` timeout (no fall-through to `npm`, `cargo` or `ruff`) and show the note, but they differ in outcome: the ci-parity gate blocks with the note in its diagnostic, while preflight lint is skipped with a stderr warning, the same as when no lint tool exists. A slow Makefile therefore never blocks the run at preflight. The timeout marker and its `probe_timed_out` helper live in `repo_probes.py`, so the check does not depend on note wording.

This binds the Claude and Codex conduct mirrors. The Pi conduct skill is unchanged.

## Why
A phase that quietly skipped tests committed unverified work at a boundary that is meant to be a verified checkpoint. Handing back before spawning costs nothing; discovering the gap after a worker has run costs a phase.

A timeout read as "absent" hid a real test command behind a slow `just` or `make` and could select a different, wrong command. Failing closed and naming the tool lets the user fix the cause or opt out explicitly.

## Alternatives rejected
- Warn, skip tests and commit (the previous behaviour): unverified commits look like verified ones.
- Treat `just ci` as a per-phase default: it runs the whole CI suite on every phase, which is the end-of-plan gate's job.
- Fall through to the next probe after a timeout: a slow `make test` would silently become `just test`, a different command.
- Let an unset command skip tests when the plan omits the slot: omitting the slot is not consent to skip.

## Consequences
- Plans with no `**Test command:**` slot, in repositories with no resolvable default, stop at the hand-back until the slot, a `test` recipe, `--test-cmd` or `--no-tests` is supplied. Headless runs under `fan-out` stop too.
- Every suggested `/conduct` command keeps `--no-tests`, so resuming after a hand-back does not land on the same blocker.
- The behaviour is mirrored: a change to one conduct mirror's resolution or hand-back path needs the other aligned in the same commit, and `repo_probes.py` stays byte-identical across both.
