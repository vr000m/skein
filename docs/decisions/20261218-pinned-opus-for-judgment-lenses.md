# Judgment lenses are pinned at opus, not chosen by the invoker

**Status**: active
**Date**: 2026-12-18
**Applies to**: plugins/skein/skills/*/SKILL.md, tests/parity/test-spawn-tiers.sh
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261218-chore-drop-fable-tier.md

## Decision
Skills pin the model and effort of every subagent they spawn: judgment work (review-plan lenses and Contradiction Pass, deep-review lenses, spec-compliance, the conduct reviewer) runs at `opus`/`high`, implementation at `sonnet`, factual lookups at `haiku`. `review-plan` no longer uses `fable` and has no usage-limit retry; a lens that errors is handled by the errored-lens rule. The invoking model does not pick a model per run. The Codex mirror names no model and is unaffected.

## Why
A model chosen at run time cannot be pinned by `test-spawn-tiers.sh`, gives the same plan different review depth between runs, and tends to under-spec the judgment calls where a weak model misses findings. One exception tier (`fable` with an `opus` retry) cost an error-matching path, a tracked fallback list and a report line, for one skill.

## Alternatives rejected
- Invoker-chosen model and thinking budget per run: untestable and inconsistent between runs.
- Keeping `fable` with the `opus` retry: a second tier and a fallback path for one skill.
- Naming Codex models in the Codex mirror: it stays harness-selected.

## Consequences
A new subagent spawn declares its tier in its header and why-comment, and `test-spawn-tiers.sh` counts change with it. A user-supplied `--model` / `--effort` override is deferred; if added it must be an explicit argument, never a silent invoker choice.
