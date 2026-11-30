# Skills never push before the gate

**Status**: active
**Date**: 2026-11-28
**Revised**: 2026-11-29 (gauntlet round 6): option-2 publication moved from fan-out SKILL.md prose into `fan-out.sh publish`; the allowlist now names that script instead of the SKILL.md files. 2026-11-29 (gauntlet round 7): run records are versioned (`v=1`) and keyed by task branch; `publish` pushes by remote name `origin` and is idempotent; option 1 merges through `fan-out.sh merge`; cleanup walks the records. 2026-11-29 (gauntlet round 8): any checkout root, a linked worktree included, may run the record commands; `publish` treats only an open PR into the approved base as already published; `merge` verifies a real merge commit; cleanup checks the recorded base; the record upgrade and reclamation policy is stated below. 2026-11-29 (gauntlet round 9): record paths derive from Git's main checkout; cleanup acts only on the caller's repository and keeps branches under a paused rebase; known limits are listed below.
**Applies to**: plugins/skein/skills/*, plugins/skein-codex/skills/*, plugins/skein-pi/skills/*, tests/parity/test-no-ungated-push.sh
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261127-feature-cadence-alignment.md

## Decision
No skill prompt, worker prompt or helper script under `plugins/` tells an agent or the conductor to run `git push`, except three allowlisted paths:
- the `release` skills (tag push, after explicit confirmation);
- the two pushes in each mirror's `fan-out.sh publish` (the base branch, then the approved task tip OID to its `fanout/*` branch), sent to the named `origin` remote from the base branch's checkout root and only after the user picks option 2;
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
- What binds a publish or merge is the approved tip OID, the checked-out base and the task's run record, not a run identity: inventory lists every live record for the current base, so the user confirms the selection before approving.
- `publish` pushes to the remote name `origin`, not to a URL it looked up. Git applies `insteadOf`/`pushInsteadOf` once, and the PR repository comes from the same resolution; feeding a looked-up URL back to `git push` would rewrite it a second time. A retry of an approved row is idempotent and returns `already-published` once an open PR from the task branch into the approved base exists; a PR into another base does not count.

## Alternatives rejected
- Leave fan-out pushing and rely on the global rule: the skill prompt overrides the rule at run time.
- Refuse to run on a kept unmerged branch: breaks the documented same-slug rerun; setup now warns with the old tip SHA instead.
- Keyword-match "push" lines in the guard: a push appended to an existing line would slip through, so it pins occurrences per file.
- Keep option 2 as a SKILL.md bash block with stricter prose guards (plan D8 as signed): every round added checks and still found gaps, and the model still bound the inputs.

## Consequences
- fan-out branches stay local; worktrees share refs, so the local merge needs no push, and unmerged branches survive cleanup.
- Adding a push to any skill file means updating the pinned count deliberately, which a reviewer sees.
- `publish` pushes the base branch first because `gh pr create --base` needs it on the remote.
- Record lifecycle: setup writes one versioned (`v=1`) record per task branch under `$(git rev-parse --git-common-dir)/skein-fanout/`, named after the branch, so the same task slug on two bases keeps two records. The Claude and Codex fan-out.sh copies share the directory deliberately; `tests/parity/test-fanout-record-parity.sh` keeps their record code byte-identical. Cleanup deletes a record together with its merged branch, keeps the record of an unmerged branch so a later cleanup (or `fan-out.sh cleanup` with no state file) revisits it, and drops records whose branch is missing. A branch is deleted only when its tip is merged into the base ref named in its record; a missing recorded base keeps the branch.
- Record paths derive from Git's main checkout (the first entry of `git worktree list`), never from the live linked checkout that ran setup, so a record stays valid after the linked checkout that created it is removed. Records written before round 9 by a linked checkout are read only while Git still registers their worker or their creating checkout is live.
- Cleanup acts only on the repository it is invoked from. It refuses a state file whose `repo_root` is not that repository's main checkout (compared by file identity), so a state file cannot redirect worktree removal or branch deletion to another repository. A branch named in any worktree's paused rebase state is kept.
- Record upgrades: any change to `slugify`, `fanout_base_digest`, `fanout_branch_for`, `fanout_path_for`, the main-checkout anchor of record paths, or the record's key set bumps `v=`. A reader refuses a record whose version it does not know, or that fails validation, instead of guessing. There is no backward-read obligation: after a bump, older records are stranded. Because the Claude and Codex plugins update independently and share the record directory, one runtime may meet records written by a newer or older copy of the other; `cleanup` lists every refused record on stderr with the exact manual removal command and never deletes a record it cannot validate, so the user reclaims it deliberately.
- conduct's Makefile probe parses the Makefile with `make -sqp`, which expands `$(shell ...)` calls while reading it. Its trust therefore equals running `make test` or `make lint`, which conduct already does once the probe succeeds.
- Known limits (accepted for a single-user tool): `publish` pushes the base branch at its checked-out tip; the decision binds the checked-out base, and only the task tip is OID-pinned. Cleanup does not guard against another process rewinding the recorded base between its ancestry check and the branch delete.
