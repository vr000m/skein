# A fixer triage commits and closes only through `--commit-triage`

**Status**: active
**Date**: 2026-12-26
**Revised**: 2026-12-28: `Applies to` also names the step files (`references/`, `steps/`) that now hold the rules, after the split of the largest skills. The decision is unchanged.
**Applies to**: plugins/skein/skills/review-gauntlet/SKILL.md, plugins/skein-codex/skills/review-gauntlet/SKILL.md, plugins/skein/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein-codex/skills/review-gauntlet/lib/root-cause-stop.sh, plugins/skein/skills/review-gauntlet/references/*, plugins/skein/skills/review-gauntlet/steps/*, plugins/skein-codex/skills/review-gauntlet/references/*, plugins/skein-codex/skills/review-gauntlet/steps/*
**Supersedes**: none
**Superseded by**: none
**Source plan**: docs/dev_plans/20261220-feature-root-cause-stop-rule.md

## Decision
On the fixer path, the main session commits a post-stop triage and closes the stop only through `root-cause-stop.sh --commit-triage`. In one locked step, that mode:

- stages exactly the approved paths;
- checks the staged tree against the expected tree;
- runs `git commit` with hooks enabled;
- marks the stop `triaged`;
- resets the seam tripwire;
- marks the new epoch.

It refuses any index, worktree, branch or commit state it cannot prove, including an unfinished merge, cherry-pick, revert or rebase. It never restores or rewrites the index. The triage fixer is forbidden to commit. `--resume-triage` finishes a triage whose commit landed before the close, and `--repair-triage` repairs a last-round triaged stop on resume. A commit with the recorded tree on the recorded start OID, on the stop's branch, is the triage commit. No commit OID is stored before the close.

## Why
Rounds 4 and 5 of the gauntlet showed that a commit-and-close sequence written in prose could drop unrelated staged changes, close a stop whose commit had failed, or leave the seams unreset. With one locked mode, the checks and state changes happen together or not at all.

## Alternatives rejected
- A prose sequence the main session runs by hand (`git commit` then `--mark-triaged --path fixer`): it failed in rounds 4 and 5.
- Committing with `--no-verify`, or restoring the index after a failure: either one would bypass or overwrite the operator's own state.

## Consequences
Any change to how a triage commits must go through this mode. Concurrent operator actions on the checkout and adversarial hooks are out of scope; see the AGENTS.md Review Checklist won't-fix dated 2026-12-25. The redesign path still closes with `--mark-triaged --path redesign`.
