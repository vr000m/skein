# Skills never push before the gate

**Status**: active
**Date**: 2026-11-28
**Applies to**: plugins/skein/skills/*, plugins/skein-codex/skills/*, plugins/skein-pi/skills/*, tests/parity/test-no-ungated-push.sh
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261127-feature-cadence-alignment.md

## Decision
No skill prompt, worker prompt or helper script under `plugins/` tells an agent or the conductor to run `git push`, except three allowlisted paths: the `release` skills (tag push, after explicit confirmation), the fan-out option-2 pushes (base branch first, then each task branch, only after the user picks option 2), and the existing "Do NOT run git push" prohibitions in worker prompts. `tests/parity/test-no-ungated-push.sh` pins the occurrence count per file and fails, naming the file and rule, on any other push.

## Why
Commits land at verified checkpoints; a push is outward-facing and CI is expensive, so it happens once, at a gate (conduct finishes with the full suite green, review-gauntlet converges, or the user asks for CI). fan-out workers and the fan-out merge path pushed before integration tests ran, which broke that cadence.

## Alternatives rejected
- Leave fan-out pushing and rely on the global rule: the skill prompt overrides the rule at run time.
- Refuse to run on a kept unmerged branch: breaks the documented same-slug rerun; setup now warns with the old tip SHA instead.
- Keyword-match "push" lines in the guard: a push appended to an existing line would slip through, so it pins occurrences per file.

## Consequences
- fan-out branches stay local; worktrees share refs, so the local merge needs no push, and unmerged branches survive cleanup.
- Adding a push to any skill file means updating the pinned count deliberately, which a reviewer sees.
- Option 2 pushes the base branch first because `gh pr create --base` needs it on the remote.
