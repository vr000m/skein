---
name: deep-review
description: "Run a multi-lens code review with fresh Codex subagents and strict triage/suppression rules. Use after implementation or when a plan's Review Focus needs targeted review."
argument-hint: "[path/to/plan.md | --pr NUMBER | --full | --continue | --auto-fix=trivial] [--verbose] [--report]"
---

# Deep Review: Multi-Lens Code Review

Run a coordinated review of code changes using fresh Codex subagents. Each lens gets a narrow
prompt, a clean context, and only the target material it needs. Do not pass parent conversation
history into the lens prompts.

## How to Use This File

This file is the short core of the skill. The detail of each step lives in `references/`. Load it when you reach the step, not before.

- **Read before you act.** When a step says to Read a reference, read the whole file before the step's first command. Do not work from memory or from the one-line summary here. Paths are relative to `$SKILL_DIR`.
- **After compaction, read again.** If the conversation was compacted, or you cannot see the text of the step you are on, read `$SKILL_DIR/SKILL.md` and that step's reference again before you act. Finished lens work is in `.deep-review/lenses/<run-id>/` and in the state file: collect it, do not dispatch those lenses again.

## Delegation Pattern


This skill uses one fresh-context reviewer per lens. The main orchestrator coordinates the run and
only consumes each lens's final report; it never shares parent conversation history or asks lenses
to delegate further.

## What This Skill Reviews

- A plan file, when you want to use `## Review Focus` as the review brief
- A PR number or URL, when you want to review a pull request diff directly
- The current branch diff, when no explicit input is provided

## Input Resolution

**Plan path gate.** Before a plan path reaches any shell command, compare the path itself, never with a shell command: refuse a path that holds a double or single quote, a backtick, `$`, `\`, `!`, a newline or another control character, or that starts with `-` or `git:`. Report it as `unsafe plan path` and stop. A path that passes is safe inside double quotes, so always write it there.

1. If a readable plan file path is supplied with no modifiers, load it as the review brief. If one or
   both modifiers (`--verbose`, `--report`) precede the path, resolve the first remaining argument
   as the plan path; modifiers may also follow the path. Use its `## Review Focus` section to steer
   lens prompts.
2. If the arguments are `--pr` with a number, or a PR URL/number directly, optionally combined
   with `--verbose` and/or `--report` in either position, review that PR's diff.
3. If the arguments are `--continue`, optionally combined with `--verbose` and/or `--report` in either position,
   follow the continuation rules in [Persisted Run State](#persisted-run-state); the diff range
   depends on prior state.
4. If the arguments are `--full`, optionally combined with `--verbose` and/or `--report` in either position, or no
   explicit argument is provided (or only `--verbose` and/or `--report` is provided), review the current branch diff
   against the merge base with the default branch.
5. If no target can be resolved, ask the user for a plan path or PR reference.

`--verbose` is a rendering-mode modifier, composable with any of the five resolution rules above — it does not change which diff range or target is resolved, only how the `## Output` section renders the resulting findings. `--report` is also a rendering-mode modifier: it changes no target, lenses, suppression, or findings. It adds the opt-in HTML report step after the normal output. Without the flag, output and scratch-file behavior stay unchanged.

Input resolution questions are part of setup. It is fine to ask the user which PR, commit range,
plan, or branch diff to review when that target is ambiguous or missing.

If a plan file is supplied, treat it as the author-supplied review brief. If the plan's branch does
not match the current branch or the requested PR, call out the mismatch before proceeding.

## Worktree Identity and Scope Check

Branch identity is resolved **every invocation** via `git rev-parse --show-toplevel` (to obtain the worktree root) and `git branch --show-current` (to obtain the active branch), run from the current working directory at invocation time. Any harness-cached branch state is ignored. If the Codex harness exposes no such cache surface, this is a no-op contract: per-invocation resolution is the only path.

Before doing anything else — and **before writing or updating `.deep-review/latest-codex.json`** — resolve worktree identity and validate scope:

1. **Resolve worktree identity:**
   ```
   WORKTREE_ROOT=$(git rev-parse --show-toplevel)
   BRANCH=$(git branch --show-current)
   ```
   If `$BRANCH` is empty (detached HEAD), use `(detached HEAD @ <short-sha>)` in place of `<branch>` in the pre-dispatch banner, and **skip** the trunk-vs-trunk halt below — a detached HEAD is by definition not a checked-out trunk branch.

2. **Trunk-vs-trunk halt.** When invoked without `--pr` or `--continue` AND `$BRANCH` is non-empty, detect whether the current branch is trunk:
   ```
   BASE=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')
   if [ -z "$BASE" ]; then
     if git show-ref --verify --quiet refs/heads/main; then BASE=main
     elif git show-ref --verify --quiet refs/heads/master; then BASE=master
     else BASE=""; fi
   fi
   ```
   If neither `origin/HEAD` nor a local `main`/`master` exists, treat the repo as having no configured trunk and skip the halt entirely (do **not** fall back to the lexicographically-first local branch — that would spuriously halt single-branch repos where the only branch is the feature branch).
   If `$BASE` is non-empty and `$BRANCH == $BASE`, **halt immediately** with:
   ```
   Refusing to review trunk against itself — pass --pr <N> or check out a feature branch.
   ```
   The halt fires **before** any `.deep-review/latest-codex.json` write. A subsequent `--continue` from a feature branch must not be poisoned by a prior aborted trunk invocation.

> **Note on trunk-resolution snippet duplication.** The `git symbolic-ref refs/remotes/origin/HEAD` + main/master fallback snippet above is duplicated verbatim from `update-docs/SKILL.md`. Shared text cannot be included across skills at run time. `review-plan` deliberately uses a second form in `review-plan/references/dispatch.md`: it resolves a trunk commit and never puts a branch name in a shell word. This skill's dispatch recipe resolves its checklist commit the same way, against the reviewed head. `scripts/check-trunk-snippet-parity.sh` compares the branch-name form in `update-docs` and `deep-review` and the commit-based forms between the two mirrors of `review-plan` and of `deep-review`.

## Review Focus

If the chosen plan includes `## Review Focus`, use it to:

- Decide whether the spec-compliance lens should run
- Highlight the exact areas that deserve extra scrutiny
- Avoid guessing about standards, backward compatibility, or risk areas the author already named

If there is no plan or no `Review Focus` section, run the non-spec lenses only and skip spec
compliance unless the user explicitly supplies spec/RFC references in the prompt.

## Lens Routing Map

Let the Codex harness select the concrete model unless the user explicitly asks for a model override
or the current runtime requires one. Keep this skill's routing tiered by analysis depth through
reasoning-effort hints instead of version-pinned model names.

| Lens | Routing hint | Why |
|------|--------------|-----|
| Logic | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Deep reasoning for edge cases, state transitions, and failure paths |
| Security | Inherit the harness-selected model; request `reasoning_effort=high` when supported | High-impact findings deserve strong analysis |
| Spec compliance | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Cross-referencing standards requires careful reading |
| Architecture | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Review-tier architecture judgment needs deep reasoning for coupling, compatibility, and public API risk |
| Documentation | Inherit the harness-selected model; request `reasoning_effort=low` when supported | Mostly mechanical drift detection across docs and plans |

<!-- BEGIN REFERENCE: references/dispatch.md -->
## Lens Prompts and Orchestration

**Before you run a lens, read [references/dispatch.md](references/dispatch.md)** and keep it at hand until every lens is terminal. It renders the lens prompts from `references/lens-*.md` with a bundled script, orders the run, sets the budgets, and holds the collect, checkpoint and one-respawn rules. Before the first checkpoint, read the persistence recipe immediately before [Output](#output) in this core. Do not read the `lens-*.md` templates and do not paste the diff into a prompt: the script fills them. Print the [pre-dispatch banner](#pre-dispatch-banner) before any lens starts.
<!-- END REFERENCE -->

## Pre-Dispatch Banner

**Before spawning any lens subagents**, print the resolved-range banner. This is the "Confirm scope before dispatch" gate — the banner output is the proceed signal.

Before counting commits or files for a local Git range, follow the range and file quoting rules in [Orchestration](references/dispatch.md#orchestration).

Resolve the diff range based on the current mode:

- **`--continue` resume mode** (HEAD == stored `head_commit`, state file present, schema version matches): banner shows the **stored** range with a `(resume)` tag:
  ```
  Reviewing: <branch> @ <worktree-root> | <stored-base>..<stored-head> (<N> commits, <M> files) (resume)
  ```
- **`--continue` schema-mismatch or missing-state-file fallback**: print the schema-mismatch warning first, then behave as `--full` — fresh-resolved range, no `(resume)` tag:
  ```
  Warning: state file missing or schema mismatch — falling back to full review.
  Reviewing: <branch> @ <worktree-root> | <merge-base>..<HEAD> (<N> commits, <M> files)
  ```
- **`--continue` force-push/rebase/branch-switch fallback** (stored `head_commit` is not an ancestor of `HEAD`): print the existing fallback warning and **append** the resolved-range banner:
  ```
  Warning: stored head is not an ancestor of HEAD (force-push, rebase, or branch switch) — falling back to full review.
  Reviewing: <branch> @ <worktree-root> | <merge-base>..<HEAD> (<N> commits, <M> files)
  ```
- **`--pr <N>` mode**: `<base>..<head>` resolves to `origin/<base-branch>..<pr-head-sha>` (the GitHub PR base and head):
  ```
  Reviewing: <branch> @ <worktree-root> | origin/<base-branch>..<pr-head-sha> (<N> commits, <M> files)
  ```
- **Full or incremental modes** (no prior state or HEAD advanced): fresh-resolved range:
  ```
  Reviewing: <branch> @ <worktree-root> | <base>..<head> (<N> commits, <M> files)
  ```

**Concurrent-worktree informational line.** Run `git worktree list` here (single call, inline — do not split detection across sections). If the output has more than one active worktree, append a second line immediately after the banner:
```
Other worktrees present (informational): <count> (<root1>, <root2>, ...); anchored to <worktree-root>
```
Use the word "informational" (not "warning") — this is context, not an error. The list of other worktrees is included so the user can confirm the correct one is active.

**Lens budgets.** Print each lens's wall-clock budget with the banner. Compute it with `"$SKILL_DIR"/scripts/lens-budget.sh --kind lens --files <N> --lines <L>`, where N and L are the files and lines assigned to that lens.

After printing the banner (and the optional informational line), proceed with the run. The banner is the confirm-scope gate; no additional prompt is needed.

## Persisted Run State

Store the last run in `.deep-review/latest-codex.json` so `--continue` can either resume an
incomplete run or review only commits added since the last completed review. Each runtime owns its
own state file (Claude uses `.deep-review/latest-claude.json`) so concurrent or interleaved runs
don't clobber each other's resume target. The `.deep-review/` directory is gitignored as a whole.

- The write is performed by the bundled script `"$SKILL_DIR"/scripts/persist-deep-review-state.sh`, not by hand-written prose — see the persistence paragraph immediately before `## Output` for the invocation and its exit-code contract. If `"$SKILL_DIR"/scripts/persist-deep-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand, mirroring the auto-fix applier's and marker entrypoint's abort-if-absent contract elsewhere in this file.
- The per-lens status/findings data this script persists is available after Step 2 (lens dispatch) completes. The script is invoked **incrementally**, at each checkpoint during Step 2 — do not wait for all lenses to return before the first checkpoint (see [Orchestration](references/dispatch.md#orchestration) for the exact invocation points) — with the accumulating per-lens object growing by one key each time. The persistence invocation immediately before `## Output` is simply the FINAL of these incremental checkpoints (the one covering the complete final lens set, after reconciliation/auto-fix have run), not a special first-and-only write.
- **Disk-first lens results.** Each checkpoint is now `collect-lens-results.sh` (reads the per-lens attempt files under `.deep-review/lenses/<run-id>/`) piped into `persist-deep-review-state.sh` with `--from-collector` (derives `.lenses` from the collector's shape) — a single derivation path. The disk attempt files, written by each lens via `persist-lens-result.sh` as it works (or by the orchestrator itself on a sequential-fallback lens's behalf — see [Orchestration](references/dispatch.md#orchestration)), are the source of truth; a spawned worker's return value is a fallback only.
- **Status enum** `completed | partial | timed_out | errored | skipped | missing` (an absent key is a further, distinct case: the lens never reached a checkpoint), emitted verbatim by `collect-lens-results.sh` and persisted verbatim into `.lenses`. `skipped` is orchestrator-emitted on a deliberately-skipped lens's behalf (e.g. the spec lens with no Review Focus) and is terminal for `--continue`. `partial` means the lens is still mid-run (pre-respawn); `timed_out` means a respawn already happened and the lens still produced no completion signal.
- **Absent lens keys count as unresolved, not skipped.** A lens whose key is entirely absent from the persisted `.lenses` object — because the process terminated before that lens's incremental checkpoint ever ran — must be treated identically to `errored`/`timed_out`/`partial`/`missing` (any status other than `completed` or `skipped`) by `--continue`'s resume logic (mode 1, below): it needs to be (re-)run, not silently skipped. This closes the gap where a lens that had not yet resolved when the process died would otherwise fall through every explicit status check.

Any downstream consumer of this run's findings (for example, `skein:review-gauntlet`'s gate 3)
MUST source them from this state file or the pre-render Step 3.5 reconciled data — never from the
rendered `## Output` report, which intentionally omits Evidence/Suggestion for Minor findings under
this plan's compact default.

Suggested schema. The per-lens entries are the collector's shape; concrete model and
`reasoning_effort` routing hints stay in the run summary/banner, not in `.lenses`.
```json
{
  "schema_version": 2,
  "run_id": "2026-03-17T14:30:00Z",
  "target_kind": "plan|pr|branch",
  "target_ref": "feature/deep-review",
  "base_commit": "abc1234",
  "head_commit": "def5678",
  "diff_hash": "sha256:...",
  "review_focus_source": "docs/dev_plans/20260317-feature-deep-review.md",
  "review_focus_hash": "sha256:...",
  "lenses": {
    "logic":    { "status": "completed", "assigned": 4, "reviewed": 4, "unreviewed": [], "findings": [] },
    "security": { "status": "timed_out", "assigned": 3, "reviewed": 1, "unreviewed": ["src/b.ts", "src/c.ts"], "findings": [] },
    "spec":     { "status": "skipped", "assigned": 0, "reviewed": 0, "unreviewed": [], "findings": [] }
  }
}
```

`--continue` rules:
- If the state file is missing, warn and fall back to `--full`
- If `schema_version` is absent or does not match the current expected version (2), warn and fall
  back to `--full`
- If `review_focus_hash` no longer matches, warn and fall back to `--full`
- If stored `head_commit` equals current `HEAD`, resume the incomplete run: rerun every lens whose
  status is not `completed` and not `skipped`, plus every lens whose key is entirely absent from
  the persisted `.lenses` object (never resolved before the prior run terminated); reuse completed
  and skipped lens findings, and keep the range `base_commit..head_commit`. Include the
  architecture lens on every same-HEAD resume. Read [references/dispatch.md](references/dispatch.md)
  before resuming it. Select active decisions again with `--all-active` and use the fresh attempt
  boundary `--from-attempt architecture:N` on every collector call.
- If stored `head_commit` is an ancestor of current `HEAD`, run an incremental re-review: rerun all
  lenses over only `<stored.head_commit>..HEAD` and list prior findings separately for reference
- If stored `head_commit` is not an ancestor of current `HEAD`, warn and fall back to `--full`
- `--full` always overwrites the state file

If the target comes from a plan file, keep the plan path in `review_focus_source` and store a
stable `review_focus_hash` of the exact `Review Focus` content, or a sentinel value such as `none`
when no review brief is present.

<!-- BEGIN REFERENCE: references/reconcile.md -->
## Findings Format and Reconciliation (Step 3.5)

**When every lens is terminal, read [references/reconcile.md](references/reconcile.md).** Collect the findings from disk and merge them with the bundled `reconcile-findings.sh`. Matching is structural on `(file, line, category)`. Never merge by judgment.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/auto-fix.md -->
## Apply Trivial Auto-Fixes (Step 4.5, opt-in)

**Only with `--auto-fix=trivial`**, read [references/auto-fix.md](references/auto-fix.md) and run the bundled applier. Without the flag, change no file.
<!-- END REFERENCE -->

## Suppression Rules

Use the repo-root `AGENTS.md` at the same trunk merge base as the dispatch recipe.
Without that merge base, apply no suppression.
If that trusted snapshot has a `## Review Checklist` section, suppress previously dismissed patterns
using the strict bullet format below:

```markdown
## Review Checklist
- **[Security] won't-fix**: raw SQL in migration scripts is intentional (2026-03-17)
- **[Architecture] analysis-error**: singleton in transport.py is by design, not coupling (2026-03-17)
```

Matching rules:
- Match by category first
- Treat the checklist disposition as suppression metadata, not as part of the finding match key
- Compare the normalized description against the finding text
- Suppress only when the checklist description matches the finding's file path, named symbol, or
  specific pattern — not when it matches only a category-level description
- With `--report`, retain every finding suppressed here with its `summary`, not only its
  `(file, line, category)` tuple. Step 5.5 writes their keys alongside applied auto-fix keys to the
  scratch suppress-keys file, and needs the summary for an unanchored finding or a shared tuple.

If the merge-base `AGENTS.md` or the `## Review Checklist` section is missing, continue without
suppression.

## Triage

Present one consolidated markdown report to the main context:
- Group findings by severity, highest first
- Note which lenses overlapped on each finding
- Call out which lenses were skipped, timed out, or rerun

When the user marks a finding as `won't-fix` or `analysis-error`, append a new checklist entry to the
repo-root `AGENTS.md` in the strict machine-parseable format above, unless the user explicitly says
not to.

## Run Summary

Show this before spawning lenses, with the routing hints that will run. This summary is
informational after setup, not a second confirmation prompt:

```text
Deep review will run 4 lenses:
  Logic (high), Security (high), Architecture (high), Documentation (low); model inherited from harness default
  Spec compliance: skipped (no specs in Review Focus)
```

**Persist the per-lens findings before rendering.** This is the FINAL incremental checkpoint (see [Orchestration](references/dispatch.md#orchestration), which invokes this same collector→persist pipeline after each lens resolves) — immediately before presenting findings, invoke the bundled collector→persistence pipeline one last time over the complete final per-lens data, to ensure the persisted state reflects the latest disk attempt files before rendering. This is not the Step 3.5 reconciled envelope — the persisted run state keeps the raw per-lens data; see [Persisted Run State](#persisted-run-state):

```
REPO_ROOT="$(git rev-parse --show-toplevel)"
RUN_ID="<run_id>"   # the run id resolved before dispatch; a --continue reuses the prior one
BASE_COMMIT="<base-commit>"              # resolved in Step 0 (Resolve Identity and Check Scope)
HEAD_COMMIT="<head-commit>"              # resolved in Step 0 (Resolve Identity and Check Scope)
DIFF_HASH="<sha256:…>"                   # resolved in Step 0 (Resolve Identity and Check Scope)
REVIEW_FOCUS_HASH="<sha256:… or empty>"  # resolved in Step 1a (Pre-dispatch Banner)
"$SKILL_DIR"/scripts/collect-lens-results.sh --root "$REPO_ROOT" --skill deep-review --run-id "$RUN_ID" --expected-file "$REPO_ROOT/.deep-review/lenses/$RUN_ID/expected.json" [--attempts "<lens>:<n>" ...] [--running "<lens>:<n>" ...] [--from-attempt "architecture:<N>"] \
  | "$SKILL_DIR"/scripts/persist-deep-review-state.sh --harness codex --run-id "$RUN_ID" --base-commit "$BASE_COMMIT" --head-commit "$HEAD_COMMIT" --diff-hash "$DIFF_HASH" --review-focus-hash "$REVIEW_FOCUS_HASH" --from-collector
```

The positional `lenses.json` input is test-only (as the script header says) and must never be used
by the skill.

Branch on the script's exit code:
- **`0` (success)** — proceed to render normally (compact or `--verbose`, per the flag).
- **non-zero exit `1` (best-effort write failure)** — the script printed `Could not persist findings JSON: <reason>` to stderr. Surface that exact warning line in the rendered report (immediately above the `**Full findings JSON**:` footer line below) and render **this run in full-verbose mode** — every severity gets full detail — regardless of whether `--verbose` was passed. This is a best-effort write; a failed persistence write should not also silently degrade the rendered detail.
- **non-zero exit `2` (usage/schema error)** — a contract violation (for example, a bad invocation or per-lens input that is not a valid JSON object), not a write failure; this should not happen in normal operation and points at a bundling or argument-passing bug rather than a disk/permissions problem. The script's diagnostic here is different — do not assume it says `Could not persist findings JSON:`. Handle it the same way as exit `1` (surface the diagnostic, render full-verbose), but treat it as a cue to double-check the invocation itself rather than a transient environment failure.

If `"$SKILL_DIR"/scripts/persist-deep-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand or skipping persistence silently.

<!-- BEGIN REFERENCE: references/report.md -->
## Output

**Before you print the report, read [references/report.md](references/report.md).** It holds the report template and the compact and `--verbose` rules. Use the persistence recipe immediately before this section in the core for every checkpoint.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/html-report.md -->
### 5.5. Render the HTML Report (`--report` only)

**Only with `--report`**, read [references/html-report.md](references/html-report.md) after the report. Without the flag this step does not exist.
<!-- END REFERENCE -->

## Deep Review Rules

- Keep every lens independent.
- Do not reuse the parent conversation as context for lens agents.
- If `--continue` is requested, follow the three-mode rule in
  [Persisted Run State](#persisted-run-state): when `HEAD` has not advanced, resume **every lens
  whose status is not `completed` and not `skipped`, plus every lens whose key is absent** from the
  persisted `.lenses` object — the same complement rule stated there, never a re-listed subset
  (this enumeration once omitted `partial` outright). Refresh the architecture lens as described there;
  otherwise re-review the new commit range and list prior findings separately for reference.
- If `--full` is requested, ignore prior run state and start fresh.
- Findings must include severity, category, file:line, evidence, and a concrete suggestion.
- Default rendering: Minor findings render compact (no Evidence/Suggestion); `--verbose` restores full detail for all severities. This is a display-only switch — it does not change lens dispatch, reconciliation, or suppression.

## Self-Check Rubric

Before presenting findings, verify the report against [rubric.md](rubric.md). The rubric covers
coverage, finding quality, suppression discipline, scope discipline, output structure, and
continuation safety.
