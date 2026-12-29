# `strict-report.jq` is the one fixer-report validator

**Status**: active
**Date**: 2026-12-26
**Revised**: 2026-12-28: `Applies to` also names the step files (`references/`, `steps/`) that now hold the rules, after the split of the largest skills. The decision is unchanged: report validation still needs only `jq`. A run now needs `python3` 3.9 or newer for another reason, to render the lens prompts, so the last point under Why holds for report validation and no longer for a whole run.
**Applies to**: plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, plugins/skein/skills/review-gauntlet/lib/strict-report.jq, plugins/skein-codex/skills/review-gauntlet/lib/strict-report.jq, plugins/skein/skills/review-gauntlet/lib/publish-fixer-report.sh, plugins/skein-codex/skills/review-gauntlet/lib/publish-fixer-report.sh, plugins/skein/skills/review-gauntlet/references/*, plugins/skein/skills/review-gauntlet/steps/*, plugins/skein-codex/skills/review-gauntlet/references/*, plugins/skein-codex/skills/review-gauntlet/steps/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261220-feature-root-cause-stop-rule.md

## Decision
Every raw `fixer-report.json`, in every run, is checked by `lib/strict-report.jq` and published through `lib/publish-fixer-report.sh`. A report with a duplicate key, an unpaired surrogate, invalid UTF-8 or a non-finite number is refused. There is no second validator: the Python `report-json.py` was deleted, so reading a report needs only `jq`.

## Why
Two validators disagreed on edge cases. A report that one accepted and the other refused could be read differently by the ledger and by the triage. One jq program used by every reader removes that split, and it drops `python3` from runs that never stop.

## Alternatives rejected
- Keeping the Python validator for triage reports: it needs `python3` and a parity test against the jq one.
- Validating only reports from a stop round: a bad report from an ordinary round would still reach the design-delta sink.

## Consequences
A new report field or reader must use `strict-report.jq`, not a parser of its own. Post-stop triage still needs `python3`, but for `--scope-check` and the phase-heading grammar, not for reading reports.
