# Judgment lenses are pinned at opus, not chosen by the invoker

**Status**: active
**Date**: 2026-12-18
**Revised**: 2026-12-28: `Applies to` also names the step files (`references/`, `steps/`) that now hold the rules, after the split of the largest skills. The decision is unchanged.
**Applies to**: plugins/skein/skills/review-plan/SKILL.md, tests/parity/test-spawn-tiers.sh, plugins/skein/skills/review-plan/references/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261218-chore-drop-fable-tier.md

## Decision
`review-plan`'s four judgment lenses and its Contradiction Pass are pinned at `opus`/`high`, and its factual lens at `haiku`/`low`. The invoking model does not pick a model per run. `review-plan` has no `fable` tier and no usage-limit retry: a lens whose dispatch fails collects as `missing`, is respawned once, then recorded as `timed_out`. The general tier policy stays in the Model/Effort Policy in `docs/contributor-reference.md`. The Codex mirror names no model and is unaffected.

## Why
A model chosen at run time cannot be pinned by `test-spawn-tiers.sh`, gives the same plan different review depth between runs, and tends to under-spec the judgment calls where a weak model misses findings. One exception tier (`fable` with an `opus` retry) cost an error-matching path, a tracked fallback list and a report line, for one skill.

## Alternatives rejected
- Invoker-chosen model and thinking budget per run: untestable and inconsistent between runs.
- Keeping `fable` with the `opus` retry: a second tier and a fallback path for one skill.
- Naming Codex models in the Codex mirror: it stays harness-selected.

## Consequences
A `review-plan` lens declares its tier in its header and why-comment, and `test-spawn-tiers.sh` counts change with it. A user-supplied `--model` / `--effort` override is deferred; if added it must be an explicit argument, never a silent invoker choice.
