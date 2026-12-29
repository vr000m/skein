# A recurring root cause stops the gauntlet through its own stop record

**Status**: active
**Date**: 2026-12-26
**Revised**: 2026-12-28: `Applies to` also names the step files (`references/`, `steps/`) that now hold the rules, after the split of the largest skills. The decision is unchanged.
**Applies to**: plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein/skills/review-gauntlet/lib/write-root-causes.sh, plugins/skein-codex/skills/review-gauntlet/lib/write-root-causes.sh, scripts/root-cause-key.sh, plugins/skein/skills/conduct/SKILL.md, plugins/skein-codex/skills/conduct/SKILL.md, plugins/skein/skills/fan-out/SKILL.md, plugins/skein-codex/skills/fan-out/SKILL.md, plugins/skein/skills/review-gauntlet/references/*, plugins/skein/skills/review-gauntlet/steps/*, plugins/skein-codex/skills/review-gauntlet/references/*, plugins/skein-codex/skills/review-gauntlet/steps/*, plugins/skein/skills/conduct/references/*, plugins/skein-codex/skills/conduct/references/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261220-feature-root-cause-stop-rule.md

## Decision
A fixer claim's root cause has a key: the conductor hashes a label from a closed list together with a normalized mechanism. The claim's free text never feeds the key. `root-cause-stop.sh --check` stops the fix loop when one key has claims in two counted rounds, or when a retired key recurs after its triage. The stop lives in `<ledger-stem>/root-cause-stop.json`, not as a ledger token, and moves through `pending_triage`, `triaged`, `escalated` and `waived`. The check runs only on a non-terminal ledger decision, so `success`, `regression`, `cap` and `non-converge` take precedence. A triage marks a new non-convergence epoch (`--mark-epoch`) and does not restart. One recurrence after triage escalates to the user. Conduct and fan-out hand back only an `escalated` stop, with the `review-gauntlet --resume --ledger --target` command that answers it. Pi keeps a null key.

## Why
A loop that fixes the same cause in several places never converges, and the finding count does not show it, because each new location looks like a new finding. A key built from a fixed vocabulary is stable across rounds; free text is not. A separate record keeps the ledger's terminal decisions and schema as they were. A stop then never outranks a decision the ledger has already made.

## Alternatives rejected
- A ledger token for the stop: it would change the ledger decision vocabulary and its schema.
- Keying on the fixer's free-text description: it changes between rounds for the same cause.
- A structural restart after triage: it puts the restart boundary on the wrong round and forces an extra decision.

## Consequences
New fixer claims must carry `root_cause: {label, mechanism, text}`. A claim without a well-formed root cause keeps a null key and is counted, not rejected. Resuming a run with an older skein build after a stop or triage is unsupported. The two-round threshold has not been checked against real runs: the Phase 4 dogfood run was deferred.
