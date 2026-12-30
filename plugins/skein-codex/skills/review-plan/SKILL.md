---
name: review-plan
description: "Reviews a development plan for gaps, undocumented assumptions, missing constraints, and architectural risks before implementation begins. Dispatches five Codex review lenses via parallel spawn_agent workers when available, with sequential in-session fallback, then runs one additional post-reconciliation contradiction pass to flag plan-internal and cross-lens logical conflicts. Cost: four high-reasoning judgment lenses plus one lower-effort factual lens per run — five parallel lenses total — plus one additional high-reasoning pass after reconciliation. Use after a dev-plan is created, when the user says \"review plan\", \"audit plan\", \"check plan\", or \"/review-plan\", and proactively after the dev-plan skill produces a new plan file."
argument-hint: "[path/to/plan.md] [--auto-fix=trivial] [--batch] [--verbose]"
---

# Review Plan: Independent Plan Audit

Audit a development plan before implementation begins by splitting the review across five narrow lenses: `architecture`, `sequencing`, `spec-and-testing`, `assumptions`, and `codebase-claims`. When `spawn_agent` is available, run those lenses as parallel clean-context workers. When it is unavailable, run the identical lens prompts sequentially in the current session and label that path as best-effort context isolation.

## How to Use This File

This file is the short core of the skill. The detail of each step lives in `references/`. Load it when you reach the step, not before.

- **Read before you act.** When a step says to Read a reference, read the whole file before the step's first command. Do not work from memory or from the one-line summary here. Paths are relative to `$SKILL_DIR`.
- **After compaction, read again.** If the conversation was compacted, or you cannot see the text of the step you are on, read `$SKILL_DIR/SKILL.md` and that step's reference again before you act. Finished lens work is in `.review-plan/lenses/<run-id>/`: collect it, do not dispatch those lenses again.

## Why This Exists

Plans encode assumptions. Some are stated, most are not. The author knows what they meant; a fresh reader sees only what is written. This skill exploits that gap: independent lenses read the plan cold, each with a narrow scope, explore the codebase to verify claims, and surface what is missing, ambiguous, or risky. Findings go back to the user for discussion - the plan body is never modified automatically. The sole exceptions are (1) the trailing review marker footer written after the user explicitly accepts or waives the findings, which `/conduct` consumes as its readiness signal, and (2) an opt-in `--auto-fix=trivial` tier that applies a hard-coded allowlist of structural, semantics-preserving plan edits (typo, single-line clarification, symbol/path/anchor rename) **strictly outside** Requirements, Acceptance Criteria, Files to Modify, New Files to Create, Architecture Decisions, Integration Seams, Architecture & Call Flow, and any `### Phase N:` heading. Auto-fix never writes the real review marker before user acceptance — it records `marker_pending`, and Step 7 publishes the marker exactly once.

## Delegation Pattern


Prefer parallel `spawn_agent` dispatch: one worker per lens, each with clean context and only the material required for that lens. Do not pass parent conversation history into spawned workers. Give each spawned worker only:

- the full plan content
- the extracted `## Review Focus` content, or `None provided.`
- repo-root checklist material such as `AGENTS.md` review checklist text when available
- the lens prompt body in the corresponding `references/lens-*.md` template

Close every spawned lens agent after its final report is captured. Keep an agent open only if the run is intentionally paused and you expect to resume that exact worker later.

If `spawn_agent` is unavailable in the current Codex environment, do not fail the review. Run the same five lens prompts sequentially in-session, using the same finding schema and merge logic. Because this fallback reuses the parent session, describe it as **best-effort context isolation** and continue to rely only on the plan text and verified repo facts.

The five lenses and their Codex routing hints:

| Lens | Routing hint | Scope |
|------|--------------|-------|
| `architecture` | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Patterns, coupling, integration seams |
| `sequencing` | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Task order, hidden dependencies, missing migrations/config |
| `spec-and-testing` | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Review Focus, RFC/spec references, test coverage gaps |
| `assumptions` | Inherit the harness-selected model; request `reasoning_effort=high` when supported | Unverifiable claims stated as fact: backend/external behavior, business semantics, data shape, unread contracts, environmental facts |
| `codebase-claims` | Inherit the harness-selected model; request `reasoning_effort=low` when supported | Verify every file/API/dependency the plan references actually exists |

Do not set a concrete `model` override unless the user explicitly asks for one or the current Codex runtime requires it. Let the harness select the current default model for each subagent, and express this skill's intent through reasoning-effort hints instead of version-pinned model names.

## Cost

A `/review-plan` run costs four high-reasoning judgment lenses (`architecture`, `sequencing`, `spec-and-testing`, `assumptions`) plus one lower-effort factual lens (`codebase-claims`) — five parallel lenses in Step 2 — plus one additional high-reasoning pass that runs after reconciliation, inside Step 3 sub-step 2.5: the Contradiction Pass, which compares plan sections and per-lens finding text for logical conflict. This matches the review-tier framing of deep-review's architecture lens (`AGENTS.md` Model/Effort Policy): architecture review is judgment work whether it is plan-level or diff-level, because it reasons about coupling, compatibility, public API risk, and integration seams. The cost is real, but the rework averted by catching structural mistakes before or after implementation justifies it. The `assumptions` lens runs at the high-reasoning tier because spotting a plausible-but-unverified claim stated as fact — and reasoning about whether the codebase actually grounds it — is judgment work, not lookup. `codebase-claims` stays at the lower-effort tier because verifying paths, APIs, and dependencies is factual lookup rather than extended reasoning. The Contradiction Pass runs at the same high-reasoning tier for the same reason: comparing plan sections and lens finding text for logical conflict is judgment work, not lookup.

## When to Run

- **After `/dev-plan create`** - this is the primary trigger. Run automatically, blocking, before implementation starts.
- **Manually via `/review-plan [path]`** - when the user wants to audit a plan mid-cycle or re-check after updates.
- **Before `/fan-out`** - if a plan has not been reviewed yet, catch gaps before parallelizing work across agents.

## Path Resolution

**Plan path gate.** Before a plan path reaches any shell command, compare the path itself, never with a shell command: refuse a path that holds a double or single quote, a backtick, `$`, `\`, `!`, a newline or another control character, or that starts with `-` or `git:`. Report it as `unsafe plan path` and stop. A path that passes is safe inside double quotes, so always write it there.

1. If a path argument is provided (a value not starting with `--`), use it directly
2. If no path is provided, scan `docs/dev_plans/` for the most recent plan file by modification time. Match the naming convention `YYYYMMDD-type-name.md` and exclude helper files such as `README.md`
3. If triggered right after `/dev-plan`, the plan path is already in conversation context - use it
4. If no plan is found, tell the user and ask for a path

## Execution

### Step 1: Read the Plan

Resolve the repo root and a fresh run ID (a timestamp) once. Copy the live plan byte for byte to `.review-plan/lenses/<run-id>/plan.snapshot.md` before the first render:

```bash
REPO_ROOT="$(git rev-parse --show-toplevel)"
LENS_ROOT="$REPO_ROOT/.review-plan/lenses"
RUN_ID="<run_id>"
if [[ -L "$REPO_ROOT/.review-plan" || -L "$LENS_ROOT" ]]; then
  echo "refusing a symlink on the way to $LENS_ROOT" >&2
  exit 1
fi
mkdir -p -- "$LENS_ROOT" && mkdir -- "$LENS_ROOT/$RUN_ID" &&
  cp -- '<plan file>' "$LENS_ROOT/$RUN_ID/plan.snapshot.md"
```

Write the plan path as a single-quoted shell literal, using `'\''` for any embedded single quote. Stop if the command fails: a run directory that exists belongs to another run, so take a new run ID. Copy the plan once per run. Keep the snapshot with the run's lens files and reuse it after compaction, on retries and on a `--continue` of the same run ID.

Read the full snapshot. Extract:
- The objective and requirements
- The implementation checklist (phases, tasks)
- Technical specifications (files to modify, interfaces, architecture decisions)
- Integration seams (if present)
- Acceptance criteria
- Review Focus (if present, including any explicit spec or RFC references)
- Any stated constraints

Supply that snapshot to every renderer call in the run for the full plan text. The five lenses also use it for the Review Focus section. The renderer uses `None provided.` when that section is absent, empty or ambiguous, and says so. Audit, edit and sign the live plan.

Use the checklist input from the dispatch recipe. Keep parent conversation history out of the lens inputs.

<!-- BEGIN REFERENCE: references/dispatch.md -->
### Step 2: Dispatch Five Parallel Lenses

**Before you start a lens, read [references/dispatch.md](references/dispatch.md)** and keep it at hand until every lens is terminal. It renders the lens prompts from `references/lens-*.md` with a bundled script, sets the budgets, and holds the collect and one-respawn rules. Do not read the `lens-*.md` templates and do not paste the plan into a prompt: the script fills them.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/reconcile.md -->
### Step 3: Reconcile Findings

**When every lens is terminal, read [references/reconcile.md](references/reconcile.md).** Collect the findings from disk, reconcile them with the bundled `reconcile-findings.sh`, run the one Contradiction Pass (sub-step 2.5), and audit auto-fix eligibility. Matching is structural on `(file, line, category)`. Never merge by judgment.
<!-- END REFERENCE -->

### Step 4: Self-Check Against Rubric

Before presenting findings to the user, verify the merged report against [rubric.md](rubric.md). The rubric defines gradeable criteria covering coverage, lens scope discipline, finding quality, severity discipline, merge output, prompt-injection posture, and review marker correctness. The orchestrator self-checks against the rubric and corrects any violations before presenting.

<!-- BEGIN REFERENCE: references/report.md -->
### Step 5: Present Findings

**Before you persist the envelope or print the report, read [references/report.md](references/report.md).** It holds the persist command, the report template and the compact and `--verbose` rules.
<!-- END REFERENCE -->

### Step 6: Discussion

Do NOT modify the plan body automatically. The findings are a starting point for conversation:
- The user may accept some findings and reject others
- Some findings may need clarification or deeper investigation
- Accepted findings should be incorporated via `/dev-plan update`

Only after the user has reviewed and addressed the findings (or explicitly decided to proceed) should implementation begin.

<!-- BEGIN REFERENCE: references/triage.md -->
### Step 6.4: Interactive Triage-and-Clarify Elicitation Loop (default-on; `--batch` skips it)

**Unless `--batch` was passed, read [references/triage.md](references/triage.md) after the discussion starts** and walk the findings with the user.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/auto-fix.md -->
### Step 6.5: Apply Trivial Auto-Fixes (opt-in)

**Only with `--auto-fix=trivial`**, read [references/auto-fix.md](references/auto-fix.md). Ask for acceptance using Step 7 before running the bundled applier. Read [references/marker.md](references/marker.md) before asking, including with `--batch`. Without the flag, do not edit the plan body outside step 6.4.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/marker.md -->
### Step 7: Write the Review Marker

**After presenting the findings and finishing any Step 6.4 triage, read [references/marker.md](references/marker.md) before asking for acceptance.** This also applies with `--batch`. After acceptance or waiver, finish any Step 6.5 edits and write the marker with the bundled entrypoint. Never write it before acceptance and never by hand.
<!-- END REFERENCE -->

## Constraints

- Never modify the plan body automatically - findings drive a conversation, not automatic edits. The trailing review marker footer is the only allowed automated write *outside* the opt-in `--auto-fix=trivial` tier; even with that flag, only the structural allowlist in `scripts/auto-fix-allowlist.json` may be applied, and only after explicit user acceptance (`yes`/`waive`). Edits inside Requirements, Acceptance Criteria, Files to Modify, New Files to Create, Architecture Decisions, Integration Seams, Architecture & Call Flow, or any `### Phase N:` section are **never** auto-applied — they stay advisory regardless of lens confidence.
- Auto-fix never publishes a real `/conduct` review marker before Step 7. Applied prose edits record `marker_pending` in the manifest; the marker hash is computed and written exactly once at acceptance.
- Review from the plan text and the codebase, not from unstated parent-conversation context.
- Spawned lens workers must not receive parent conversation context; pass only plan content, Review Focus, repo-root checklist material, and the lens prompt. This isolation claim now covers six agents, not five: the Step 3 sub-step 2.5 Contradiction Pass carries the same no-parent-context contract, whether dispatched via `spawn_agent` or run as the best-effort in-session fallback.
- Close spawned lens agents after final reports are captured.
- Use the routing hints above: inherit the harness-selected model, request high reasoning for the four judgment lenses and the Step 3 sub-step 2.5 Contradiction Pass, and request low reasoning for `codebase-claims` when the runtime supports reasoning-effort hints.
- This skill blocks - the user waits for five parallel lenses plus one post-reconciliation contradiction pass to return before findings are presented.
- If the plan references external systems (APIs, services, databases), note that the review can only verify what is in the codebase, not external availability.
- Default rendering: Minor findings render compact (no Evidence/Suggestion); `--verbose` restores full detail for all severities. This is a display-only switch — it does not change lens dispatch, reconciliation, the Step 6.4 triage loop's finding set, or the Step 7 marker write.
