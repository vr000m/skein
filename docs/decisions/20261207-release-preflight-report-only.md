# Release preflight is a read-only mode of skein:release

**Status**: active
**Date**: 2026-12-07
**Applies to**: plugins/skein/skills/release/*, plugins/skein-codex/skills/release/*, tests/release/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261206-feature-release-preflight.md

## Decision
`/release preflight X.Y.Z` is a mode of `skein:release`, backed by one lib script (`release-preflight.sh`) with two call sites (`preflight` and `step4-manifest`). It is user-invoked on Claude (the Codex mirror exposes it to model invocation; Pi carries prose only) and report-only: it writes no repository file, reports a missing CHANGELOG section without drafting one, and never calls `gh`. Its one hard stop is the manifest-versions check in Step 4's New-tag branch. Re-sync, local-only-tag and historical-SHA runs never reach it.

## Why
The mode shares the CHANGELOG section helpers, `release-common.sh` and the mirror parity machinery, and adds no skill, install or site surface. A report that writes nothing cannot leave the tree in a state the release steps then have to untangle.

## Alternatives rejected
- A separate `skein:release-preflight` skill, which would duplicate the helpers and the mirror checks.
- A mode that drafts the missing `[X.Y.Z]` section, which breaks the read-only contract.
- A model-invocable mode on Claude. This one was deferred, not ruled out; the owner can change it later.

## Consequences
Changes to the preflight keep both mirrors and the shared lib scripts byte-identical. Tests for it run read-only and `gh`-free under a fixed minimal `PATH`. A future change that makes the mode write files or call `gh` needs to supersede this record.
