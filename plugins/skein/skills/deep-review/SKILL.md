---
name: deep-review
description: Thorough multi-lens code review using parallel subagents with clean context. Spawns independent reviewers for logic, security, spec compliance, architecture, and documentation — catching issues that single-pass reviews miss. Use when the user says "deep review", "thorough review", "audit code", or "/deep-review". Complements built-in /review and /security-review.
argument-hint: "[path/to/review-target|PR] [--full] [--continue] [--auto-fix=trivial] [--verbose] [--report]"
---

# Deep Review: Multi-Lens Code Audit

Run a thorough review by splitting the work into independent lenses. Each lens gets fresh context, a narrow scope, and a clear output format. The goal is to catch bugs, security issues, spec mismatches, architecture regressions, and documentation drift that a single-pass review may miss.

## How to Use This File

This file is the short core of the skill. The detail of each step lives in `references/`. Load it when you reach the step, not before.

- **Read before you act.** When a step says to Read a reference, Read the whole file before the step's first command. Do not work from memory or from the one-line summary here.
- **After compaction, read again.** Auto-compaction keeps only the first 5,000 tokens of this file and drops the references. If the conversation was compacted, or you cannot see the text of the step you are on, Read `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/SKILL.md` and that step's reference again before you act. Finished lens work is in `.deep-review/lenses/<run-id>/` and in the state file: collect it, do not dispatch those lenses again.
- **Set the plugin root.** Commands name the plugin directory through the shell variable `CLAUDE_PLUGIN_ROOT`, which the Bash tool does not set. Start every Bash call that uses it with `CLAUDE_PLUGIN_ROOT='${CLAUDE_PLUGIN_ROOT}'` on its own line. The value must be an absolute path. A file opened with Read shows the variable's name there instead: then use the directory two levels above this skill's own directory. If a call stops with `CLAUDE_PLUGIN_ROOT: not set`, nothing in it ran: fix the line and rerun it. In any other tool, or in a brief for a subagent, write that path out instead.

## When to Run

- After implementation and before merge
- When the user explicitly asks for a thorough code review
- When a previous run failed or timed out and `--continue` is requested

## Input Resolution

1. If the first argument is a readable plan file path, load it as the review brief and use its `## Review Focus` section to steer lens prompts.
2. If the arguments are `--pr` with a number (or a PR URL), optionally combined with `--verbose` and/or `--report` in any position, review that PR's diff via `gh pr diff`.
3. If the user provides another explicit target (file path, branch name, commit range), use it directly. A file path names the only files the lenses review.
4. If the arguments are exactly `--continue`, optionally combined with `--verbose` and/or `--report`, follow the continuation rules in [Review State](#review-state) — the diff range depends on prior state.
5. If the arguments are exactly `--full`, optionally combined with `--verbose` and/or `--report`, or no argument is provided (or only `--verbose` and/or `--report` is provided), review the current branch diff against the merge base.
6. If no target can be resolved, ask the user for a plan path or PR reference.

`--verbose` is a rendering-mode modifier, composable with any of the six resolution rules above — it does not change which diff range or target is resolved, only how Step 5 renders the resulting findings.

`--report` is also a rendering-mode modifier, composable with all six rules and with `--verbose`: it does not change which diff range or target is resolved, which lenses run, or any finding. It only adds the opt-in [HTML report step](references/html-report.md#55-render-the-html-report---report-only) after Step 5. Without `--report` the output is unchanged, and nothing in that step runs.

**Plan path gate.** Before a plan path reaches any shell command, compare the path itself, never with a shell command: refuse a path that holds a double or single quote, a backtick, `$`, `\`, `!`, a newline or another control character, or that starts with `-` or `git:`. Report it as `unsafe plan path` and stop. A path that passes is safe inside double quotes, so always write it there.

If a plan file is supplied, treat it as the author-supplied review brief. If the plan's branch does not match the current branch or the requested PR, call out the mismatch before proceeding.

## Review State

- Persist the latest run in `.deep-review/latest-claude.json`. Each runtime owns its own state file (Codex uses `.deep-review/latest-codex.json`) so concurrent or interleaved runs don't clobber each other's resume target. The `.deep-review/` directory is gitignored as a whole.
- Keep the file local-only and gitignored.
- Store `run_id`, `base_commit`, `head_commit`, `diff_hash`, `review_focus_hash`, per-lens status, and the findings that were produced.
- The write is performed by the bundled script `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/persist-deep-review-state.sh`, not by hand-written prose — see [Step 5](references/report.md#5-present-findings) for the invocation and its exit-code contract. If `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/persist-deep-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand, mirroring the auto-fix applier's abort-if-absent contract elsewhere in this skill.
- The per-lens data this script persists becomes available after Step 2 (lens dispatch) completes — this is deep-review-specific timing, not an inherited symmetry with review-plan's write, which happens only after its Step 3 audit sub-step completes because review-plan persists the post-audit *reconciled* envelope, not raw per-lens data. The script is invoked **incrementally**, at each checkpoint during Step 2 — do not wait for all lenses to return before the first checkpoint (see [Step 2](references/dispatch.md#2-spawn-fresh-context-subagents) for the exact invocation points) — with the accumulating per-lens object growing by one key each time. The Step 5 invocation in [references/report.md](references/report.md#5-present-findings) is simply the LAST of these incremental checkpoints (the one covering the complete, final lens set, after reconciliation/auto-fix have run), not a special first-and-only write.
- **Disk-first lens results.** Each checkpoint is `collect-lens-results.sh` (reads the per-lens attempt files under `.deep-review/lenses/<run-id>/`) piped into `persist-deep-review-state.sh` with `--from-collector` (derives `.lenses` from the collector's shape) — a single derivation path. Never assemble a per-lens object by hand. The disk attempt files, written by each lens subagent via `persist-lens-result.sh` as it works, are the source of truth; the Agent return value is a fallback only. See [Step 2](references/dispatch.md#2-spawn-fresh-context-subagents) for the full protocol (persistence contract, budgets, and the one-respawn rule).
- **Status enum** `completed | partial | timed_out | errored | skipped | missing` (an absent key is a further, distinct case: the lens never reached a checkpoint), emitted verbatim by `collect-lens-results.sh` and persisted verbatim into `.lenses`. `skipped` is orchestrator-emitted on a deliberately-skipped lens's behalf (e.g. the spec lens with no Review Focus) and is terminal for `--continue`. `partial` means the lens is still mid-run (pre-respawn); `timed_out` means a respawn already happened and the lens still produced no completion signal.
- **Absent lens keys count as unresolved, not skipped.** A lens whose key is entirely absent from the persisted `.lenses` object — because the process terminated before that lens's incremental checkpoint ever ran — must be treated identically to `errored`/`timed_out`/`partial`/`missing` (any status other than `completed` or `skipped`) by `--continue`'s resume logic (mode 1 in `references/continue.md`): it needs to be (re-)run, not silently skipped. This closes the gap where a lens that hadn't even started yet when the process died would otherwise fall through every explicit status check.
- If the state file is missing, or `schema_version` is absent / does not match the current expected version (2), treat `--continue` as `--full` with a warning.
- Any downstream consumer of this run's findings (e.g. `skein:review-gauntlet`'s gate 3) MUST source them from this state file or the pre-render Step 3.5 reconciled data — never from Step 5's rendered report, which intentionally omits Evidence/Suggestion for Minor findings under this plan's compact default.

<!-- BEGIN REFERENCE: references/continue.md -->
### Worktree Identity

Resolve branch identity from git on every invocation (step 0 below) and ignore any branch state the harness cached.

**On `--continue`, Read [references/continue.md](references/continue.md) before step 0.** It decides between resuming the run, reviewing only new commits, and falling back to `--full`, and it holds the state file schema.
<!-- END REFERENCE -->

## Lens Model Tiers

Use the smallest model that still fits the lens, but keep the tiering stable. Code review is judgment work — every lens except the factual `documentation` lookup runs at the strong model, high effort, per the two-tier policy (`AGENTS.md` Model/Effort Policy):

| Lens | Model | Effort |
|------|-------|--------|
| Logic | opus | high |
| Security | opus | high |
| Spec compliance | opus | high |
| Architecture | opus | high |
| Documentation | haiku | low |

## Delegation Pattern

This skill spawns one subagent per lens, each with **isolated context** (no parent conversation history) and a **self-contained prompt**. The orchestrator (this skill) coordinates the lenses and sees only their final reports, never their intermediate reasoning. Lenses do not call further subagents (one level of delegation only); if a lens needs spec text, it fetches it directly rather than spawning a sub-subagent.

## Workflow

### 0. Resolve Identity and Check Scope (run before writing any state)

Before doing anything else — and **before writing or updating `.deep-review/latest-claude.json`** — resolve worktree identity and validate scope:

1. **Resolve worktree identity:**
   ```
   WORKTREE_ROOT=$(git rev-parse --show-toplevel)
   BRANCH=$(git branch --show-current)
   ```
   If `$BRANCH` is empty (detached HEAD), use `(detached HEAD @ <short-sha>)` in place of `<branch>` in the §1a banner, and **skip** the trunk-vs-trunk halt below — a detached HEAD is by definition not a checked-out trunk branch.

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
   The halt fires **before** any `.deep-review/latest-claude.json` write. A subsequent `--continue` from a feature branch must not be poisoned by a prior aborted trunk invocation.

> **Note on trunk-resolution snippet duplication.** The `git symbolic-ref refs/remotes/origin/HEAD` + main/master fallback snippet above is duplicated verbatim from `update-docs/SKILL.md`. Shared text cannot be included across skills at run time. `review-plan` deliberately uses a second form in `review-plan/references/dispatch.md`: it resolves a trunk commit and never puts a branch name in a shell word. This skill's dispatch recipe resolves its checklist commit the same way, against the reviewed head. `scripts/check-trunk-snippet-parity.sh` compares the branch-name form in `update-docs` and `deep-review` and the commit-based forms between the two mirrors of `review-plan` and of `deep-review`.

Concurrent-worktree detection happens inline in §1a (single `git worktree list` call there) so the informational line is produced in the same step as the banner it annotates; do not split it across a section boundary.

### 1. Announce the Run

Print a single-line summary of which lenses will run and which model each uses. If the spec compliance lens is skipped because the plan has no `## Review Focus` specs or RFCs, say that on the same line. Then proceed immediately — no confirmation prompt. The user can interrupt at any time if they need to abort.

### 1a. Pre-dispatch Banner

**Before spawning any lens subagents**, print the resolved-range banner. This is the "Confirm scope before dispatch" gate — the banner output is the proceed signal.

Before counting commits or files for a local Git range, Read [references/dispatch.md](references/dispatch.md) and follow its range and file quoting rules.

**Resolve the diff range** based on the current mode:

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

**Lens budgets.** Print each lens's wall-clock budget with the banner. Compute it with `"${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/lens-budget.sh --kind lens --files <N> --lines <L>`, where N and L are the files and lines assigned to that lens.

After printing the banner (and the optional informational line), proceed with the run. The banner is the confirm-scope gate; no additional prompt is needed.

<!-- BEGIN REFERENCE: references/dispatch.md -->
### 2. Spawn Fresh-Context Subagents

**Before you spawn a lens, Read [references/dispatch.md](references/dispatch.md)** and keep it at hand until every lens is terminal. It renders the lens prompts from `references/lens-*.md` with a bundled script, sets the budgets, and holds the collect, checkpoint and one-respawn rules. Before the first checkpoint, Read [references/report.md](references/report.md) for the persist command. Do not Read the `lens-*.md` templates and do not paste the diff into a prompt: the script fills them.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/reconcile.md -->
### 3 and 3.5. Deduplicate and Reconcile Findings

**When every lens is terminal, Read [references/reconcile.md](references/reconcile.md).** Collect the findings from disk and merge them with the bundled `reconcile-findings.sh`. Matching is structural on `(file, line, category)`. Never merge by judgment.
<!-- END REFERENCE -->

### 4. Apply Suppression

- Read the `## Review Checklist` section of the repo-root `AGENTS.md` at the same trunk merge base as the dispatch recipe, not from the current branch. Without that merge base, apply no suppression and say so. This prevents the diff under review from suppressing its own findings by adding entries to AGENTS.md.
- If the merge base has no `AGENTS.md` or no `## Review Checklist` section, continue without suppression and say so.
- Match by category first. Treat the checklist disposition (`won't-fix` / `analysis-error`) as suppression metadata, not as part of the match key.
- Suppress only when the checklist description matches the finding's file path, named symbol, or specific pattern — not when it matches only a category-level description. Do not generalize a dismissal beyond what is written in the checklist.
- When the user marks a finding as `won't-fix` or `analysis-error`, update the checklist using the strict format below:
  - `- **[Category] disposition**: description (YYYY-MM-DD)`

Supported categories are `Logic`, `Security`, `Spec`, `Architecture`, and `Documentation`.

<!-- BEGIN REFERENCE: references/auto-fix.md -->
### 4.5. Apply Trivial Auto-Fixes (opt-in)

**Only with `--auto-fix=trivial`**, Read [references/auto-fix.md](references/auto-fix.md) and run the bundled applier. Without the flag, change no file.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/report.md -->
### 5. Present Findings

**Before the first checkpoint, and again before you print the report if its text is no longer visible, Read [references/report.md](references/report.md).** It holds the persist command, the report template and the compact and `--verbose` rules.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/html-report.md -->
### 5.5. Render the HTML Report (`--report` only)

**Only with `--report`**, Read [references/html-report.md](references/html-report.md) after step 5. Without the flag this step does not exist.
<!-- END REFERENCE -->

## Deep Review Rules

- Keep every lens independent.
- Do not reuse the parent conversation as context for the subagents.
- Do not guess about specs or RFCs. The spec compliance lens only runs when the plan explicitly names them in `## Review Focus`.
- If no `AGENTS.md` or no `## Review Checklist` section exists, proceed gracefully and note that no suppression source was available.
- If `--continue` is requested, follow the three-mode rule in [references/continue.md](references/continue.md): when HEAD has not advanced, resume **every lens whose status is not `completed` and not `skipped`, plus every lens whose key is absent** from the persisted `.lenses` object — the same complement rule stated there, never a re-listed subset (an enumeration here once omitted `partial` outright), and include the architecture lens on every same-HEAD resume, using the fresh `--from-attempt architecture:N` boundary stated there; otherwise re-review the new commit range and list prior findings separately for reference.
- If `--full` is requested, ignore prior run state and start fresh.
- Findings must include severity, category, file:line, evidence, and a concrete suggestion.
- Triage outcomes are:
  - `fix`
  - `won't-fix` with a reason
  - `analysis-error` with a correction
- Default rendering: Minor findings render compact (no Evidence/Suggestion); `--verbose` restores full detail for all severities. This is a display-only switch — it does not change lens dispatch, reconciliation, or suppression.

## Self-Check Rubric

Before presenting findings, verify the report against [rubric.md](rubric.md). The rubric defines gradeable criteria covering coverage, finding quality, suppression discipline, scope discipline, output structure, and continuation safety. It also doubles as a Managed Agents outcome rubric if this skill is later run as a graded session.
