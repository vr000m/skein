# Skills never push before the gate

**Status**: active
**Date**: 2026-11-28
**Revised**: 2026-11-29 (gauntlet round 6): option-2 publication moved from fan-out SKILL.md prose into `fan-out.sh publish`; the allowlist now names that script instead of the SKILL.md files.
**Applies to**: plugins/skein/skills/*, plugins/skein-codex/skills/*, plugins/skein-pi/skills/*, tests/parity/test-no-ungated-push.sh
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261127-feature-cadence-alignment.md

## Decision
No skill prompt, worker prompt or helper script under `plugins/` tells an agent or the conductor to run `git push`, except three allowlisted paths:
- the `release` skills (tag push, after explicit confirmation);
- the two pushes in each mirror's `fan-out.sh publish` (the base branch, then the approved task tip OID to its `fanout/*` branch), run from the main checkout root and only after the user picks option 2;
- the existing "Do NOT run git push" prohibitions in worker prompts.

Both fan-out SKILL.md files contain no push. `tests/parity/test-no-ungated-push.sh` pins the occurrence count per file, exempts only `fan-out.sh` from zero tolerance for non-Markdown files (at a pinned count of two), and fails, naming the file and rule, on any other push.

## Why
Commits land at verified checkpoints; a push is outward-facing and CI is expensive, so it happens once, at a gate (conduct finishes with the full suite green, review-gauntlet converges, or the user asks for CI). fan-out workers and the fan-out merge path pushed before integration tests ran, which broke that cadence.

Option 2 moved from SKILL.md prose into `fan-out.sh` (round 6, superseding plan decision D8). Reasons:
- Each review round found a new hole in the prose state machine: empty values comparing equal, a missed re-binding, a model-substituted base-branch literal.
- Shell state does not survive between tool calls, so values resolved in one block (the push URL, the target repository) were gone by the next.
- The worker controls its worktree, `.git` file included, so running `git -C <worktree>` there could execute worker-authored hooks with the user's push credentials. `publish` runs Git only at the repo root.
- The user approves a specific tip OID, and `publish` pushes that OID. A same-slug rerun that moves the branch after approval is refused, not published.
- A fresh session can rebuild the candidate list from on-disk setup records (`fan-out.sh inventory`) without the original run's context.

## Alternatives rejected
- Leave fan-out pushing and rely on the global rule: the skill prompt overrides the rule at run time.
- Refuse to run on a kept unmerged branch: breaks the documented same-slug rerun; setup now warns with the old tip SHA instead.
- Keyword-match "push" lines in the guard: a push appended to an existing line would slip through, so it pins occurrences per file.
- Keep option 2 as a SKILL.md bash block with stricter prose guards (plan D8 as signed): every round added checks and still found gaps, and the model still bound the inputs.

## Consequences
- fan-out branches stay local; worktrees share refs, so the local merge needs no push, and unmerged branches survive cleanup.
- Adding a push to any skill file means updating the pinned count deliberately, which a reviewer sees.
- `publish` pushes the base branch first because `gh pr create --base` needs it on the remote.
- Setup writes one run record per task under `$(git rev-parse --git-common-dir)/skein-fanout/`; cleanup removes the records of the branches it deletes.
