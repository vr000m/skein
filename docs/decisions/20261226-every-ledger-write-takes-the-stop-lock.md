# Every convergence-ledger write takes the ledger's stop lock

**Status**: active
**Date**: 2026-12-26
**Applies to**: plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh, plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh, plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh, plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261220-feature-root-cause-stop-rule.md

## Decision
Each convergence ledger has one reentrant stop lock, taken through `gauntlet_with_stop_lock` in `lib/state-path-guard.sh`. The lock is a directory created with `mkdir`, and holds a random holder token. Every ledger write (`--init`, `--append`, `--mark-epoch`, `--bind-review-scope`) and every stop-record mutation takes it. A write fails at once when another process holds the lock; it never waits. A nested call from the holder keeps the outer holder's ownership. The lock is released safely when a signal arrives: release ignores signals and renames the lock aside before removing it.

## Why
The ledger and the stop record change together during triage. Without one lock, a ledger append could run between the triage commit and the stop close. A lock that fails fast surfaces a second writer instead of hiding it.

## Alternatives rejected
- A separate lock per file: a triage step that touches both files would need lock ordering.
- `flock`: it is not on macOS by default.
- Waiting for the lock: it would hide a second gauntlet run on the same ledger.

## Consequences
A new writer of the ledger or the stop record must go through `gauntlet_with_stop_lock`. Renaming the lock from "stop lock" to "ledger lock" is deferred to `docs/BACKLOG.md`. The lock does not protect against two steps of one run executing at once; see the AGENTS.md Review Checklist won't-fix dated 2026-12-25.
