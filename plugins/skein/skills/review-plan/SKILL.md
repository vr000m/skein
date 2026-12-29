---
name: review-plan
description: "Reviews a development plan for gaps, undocumented assumptions, missing constraints, and architectural risks before implementation begins. Dispatches five parallel fresh-context lens agents (architecture, sequencing, spec-and-testing, assumptions, codebase-claims) that audit the plan against the actual codebase, then runs one additional sequential Contradiction Pass after reconciliation to flag plan-internal and cross-lens logical conflicts. Cost: five high-reasoning Opus calls — four parallel judgment lenses plus one sequential Contradiction Pass — plus one cheap Haiku factual lens per run. Use after a dev-plan is created, when the user says \"review plan\", \"audit plan\", \"check plan\", or \"/review-plan\", and proactively after the dev-plan skill produces a new plan file."
argument-hint: "[path/to/plan.md] [--auto-fix=trivial] [--batch] [--verbose]"
---

# Review Plan: Independent Plan Audit

Dispatch five parallel fresh-context lens agents to audit a development plan before implementation begins. None of the lens agents have any knowledge of the conversation that produced the plan — this is intentional. Reviewers who didn't write the plan catch what the author's blind spots miss, and splitting the audit across five narrow scopes (architecture, sequencing, spec-and-testing, assumptions, codebase-claims) catches issues a single combined prompt conflates.

## How to Use This File

This file is the short core of the skill. The detail of each step lives in `references/`. Load it when you reach the step, not before.

- **Read before you act.** When a step says to Read a reference, Read the whole file before the step's first command. Do not work from memory or from the one-line summary here.
- **After compaction, read again.** Auto-compaction keeps only the first 5,000 tokens of this file and drops the references. If the conversation was compacted, or you cannot see the text of the step you are on, Read `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/SKILL.md` and that step's reference again before you act. Finished lens work is in `.review-plan/lenses/<run-id>/`: collect it, do not dispatch those lenses again.
- **Set the plugin root.** Commands name the plugin directory through the shell variable `CLAUDE_PLUGIN_ROOT`, which the Bash tool does not set. Start every Bash call that uses it with `CLAUDE_PLUGIN_ROOT='${CLAUDE_PLUGIN_ROOT}'` on its own line. The value must be an absolute path. A file opened with Read shows the variable's name there instead: then use the directory two levels above this skill's own directory. If a call stops with `CLAUDE_PLUGIN_ROOT: not set`, nothing in it ran: fix the line and rerun it. In any other tool, or in a brief for a subagent, write that path out instead.

## Why This Exists

Plans encode assumptions. Some are stated, most aren't. The author knows what they meant; a fresh reader sees only what's written. This skill exploits that gap: five independent lens agents read the plan cold, each with a narrow scope, explore the codebase to verify claims, and surface what's missing, ambiguous, or risky. Findings are merged by severity and returned to the user for discussion — the plan *body* is never modified automatically. The sole exceptions are (1) a trailing **review marker footer** appended after the user explicitly accepts or waives findings, consumed by `/conduct` as a readiness signal, and (2) an opt-in `--auto-fix=trivial` tier that applies a hard-coded allowlist of structural, semantics-preserving plan edits (typo, single-line clarification, symbol/path/anchor rename) **strictly outside** Requirements, Acceptance Criteria, Files to Modify, New Files to Create, Architecture Decisions, Integration Seams, Architecture & Call Flow, and any `### Phase N:` heading. Auto-fix never writes the real review marker before user acceptance — it records `marker_pending`, and Step 7 publishes the marker exactly once.

## Delegation Pattern

This skill dispatches **five parallel `Agent` calls**, one per lens, each with **isolated context** — no parent conversation history, only the plan content and codebase access. This mirrors the deep-review multi-lens pattern: an orchestrator (this skill) coordinates specialised workers, each with its own model, scope, and prompt, and only sees their final reports — never their intermediate reasoning. Lenses do not call further subagents (one level of delegation only); if a lens needs to read additional repo files, it does so directly.

The five lenses and their scopes:

| Lens | Model | Effort | Scope |
|------|-------|--------|-------|
| `architecture` | opus | high | Patterns, coupling, integration seams |
| `sequencing` | opus | high | Task order, hidden dependencies, missing migrations/config |
| `spec-and-testing` | opus | high | Review Focus, RFC/spec references, test coverage gaps |
| `assumptions` | opus | high | Unverifiable claims stated as fact: backend/external behavior, business semantics, data shape, unread contracts, environmental facts |
| `codebase-claims` | haiku | low | Verify every file/API/dependency the plan references actually exists |

## Cost

A `/review-plan` run costs five high-effort Opus calls — the four parallel judgment lenses (`architecture`, `sequencing`, `spec-and-testing`, `assumptions`) plus the Step 3 sub-step 2.5 Contradiction Pass, which runs sequential, not parallel, immediately after the Step 2 five return — plus one cheap, low-effort Haiku factual lens (`codebase-claims`). Under the two-tier policy (`AGENTS.md` Model/Effort Policy), plan review and code review are both judgment work and both bet on the strongest model at high effort catching the details. The five calls dispatch at `model: opus`. The cost is real (5× opus at high effort per run — four parallel, one sequential) but the rework averted by catching plan-level mistakes before implementation justifies it. The `assumptions` lens runs at the judgment tier because spotting a plausible-but-unverified claim stated as fact — and reasoning about whether the codebase actually grounds it — is judgment work, not lookup. `codebase-claims` stays at `haiku` at low effort because verifying paths/APIs/dependencies is factual lookup, not extended reasoning.

## When to Run

- **After `/dev-plan create`** — this is the primary trigger. Run automatically, blocking, before implementation starts.
- **Manually via `/review-plan [path]`** — when the user wants to audit a plan mid-cycle or re-check after updates.
- **Before `/fan-out`** — if a plan hasn't been reviewed yet, catch gaps before parallelizing work across agents.

## Path Resolution

1. If a path argument is provided (a value not starting with `--`), use it directly
2. If no path is provided, scan `docs/dev_plans/` for the most recent `.md` file by modification time
3. If triggered right after `/dev-plan`, the plan path is already in conversation context — use it
4. If no plan is found, tell the user and ask for a path

**Plan path gate.** Before a plan path reaches any shell command, compare the path itself, never with a shell command: refuse a path that holds a double or single quote, a backtick, `$`, `\`, `!`, a newline or another control character, or that starts with `-` or `git:`. Report it as `unsafe plan path` and stop. A path that passes is safe inside double quotes, so always write it there.

`--verbose` is a rendering-mode modifier, composable with `--auto-fix=trivial` and `--batch` in any order — it does not change lens dispatch (Step 2 still always runs all five lenses), the Step 3 reconciliation output, the Step 6.4 triage/clarify loop's finding set, or the Step 7 marker-write logic. It only changes how Step 5 renders the already-reconciled findings.

## Review State

- Persist the latest run's reconciled findings envelope to `.review-plan/latest-claude.json` (`.review-plan/` is already gitignored — used today for `--auto-fix=trivial` manifests, so no `.gitignore` change is needed).
- The persisted file is **the v2 reconciled envelope after Step 3's audit sub-step** — i.e. `scripts/audit-auto-fix-eligibility.sh`'s output, which is `reconcile-findings.sh`'s `schema_version: 2, summary: {raw, merged, unique, related, dropped}, findings: [...merged], related: [...]` envelope annotated in-place with each finding's `auto_fix_status` — not the raw pre-audit `reconcile-findings.sh` output, and not a raw per-lens shape like deep-review's Review State. The footer's purpose is letting the user `jq` exactly what the rendered report was based on, and the rendered report's `[AUTO-FIXABLE]` markers come from `auto_fix_status`, so the persisted shape must be the post-audit annotated envelope, not the pre-audit one.
- The envelope is extended with exactly three additive top-level fields, no wrapper object and no second `schema_version`: `plan_path`, `plan_hash` (the output of `git hash-object` on the plan snapshot from Step 1, computed immediately before Step 3 sub-step 2 (reconciliation pass A), by the orchestrator, and passed unchanged to `persist-review-state.sh` at Step 5 — a snapshot of what was reviewed, never rewritten or re-hashed after Step 6.4/6.5 edits or before Step 7's marker write), and `run_id` (the timestamp chosen in Step 1).
- The write happens after Step 3's audit sub-step (`audit-auto-fix-eligibility.sh`) and before Step 5 renders. This is a review-plan-specific design choice, not an inherited timing symmetry with deep-review — deep-review persists raw per-lens findings (ready after Step 2), while review-plan persists the post-audit annotated envelope (only available once Step 3's audit sub-step completes).
- The write is performed by the bundled script `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/persist-review-state.sh`, not by hand-written prose — see [Step 5](references/report.md#step-5-present-findings) for the invocation and its exit-code contract. If `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/persist-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand, mirroring the auto-fix applier's and marker entrypoint's abort-if-absent contract elsewhere in this skill.
- Any downstream consumer of this run's findings (e.g. a future `--continue`-style tool) MUST source them from this state file or the pre-render post-audit annotated envelope (Step 3's `audit-auto-fix-eligibility.sh` output) — never from Step 5's rendered report, which intentionally omits Evidence/Suggestion for Minor findings under the compact default.
- **Disk-first lens results.** Unlike deep-review, review-plan does NOT derive a `.lenses` object into this state file — `persist-review-state.sh` is unmodified and still persists only the post-audit reconciled envelope. Instead, each lens subagent streams its progress and findings directly to its own per-attempt file under `.review-plan/lenses/<run-id>/`, and the orchestrator reads that disk state directly (via `collect-lens-results.sh`) to decide on respawns and to source its errored/timed-out report list for Step 5 — see [Step 2](references/dispatch.md#step-2-dispatch-five-parallel-lens-agents) for the full protocol. The disk attempt files, not this state file, are the source of truth for per-lens coverage during a single run.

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
- Review Focus (if present, including any explicit spec or RFC references)
- Integration seams (if present)
- Acceptance criteria
- Any stated constraints

Supply that snapshot to every renderer call in the run for the full plan text. The five lenses also use it for the Review Focus section. The renderer uses `None provided.` when that section is absent, empty or ambiguous, and says so. Audit, edit and sign the live plan.

Use the checklist input from the dispatch recipe. Keep parent conversation history out of the lens inputs. The checklist is how prior `won't-fix` / `analysis-error` dispositions get honoured; mirroring deep-review's suppression contract here means a finding the user already dismissed is not re-flagged on every run.

<!-- BEGIN REFERENCE: references/dispatch.md -->
### Step 2: Dispatch Five Parallel Lenses

**Before you start a lens, Read [references/dispatch.md](references/dispatch.md)** and keep it at hand until every lens is terminal. It renders the lens prompts from `references/lens-*.md` with a bundled script, sets the budgets, and holds the collect and one-respawn rules. Do not Read the `lens-*.md` templates and do not paste the plan into a prompt: the script fills them.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/reconcile.md -->
### Step 3: Reconcile Findings

**When every lens is terminal, Read [references/reconcile.md](references/reconcile.md).** Collect the findings from disk, reconcile them with the bundled `reconcile-findings.sh`, run the one Contradiction Pass (sub-step 2.5), and audit auto-fix eligibility. Matching is structural on `(file, line, category)`. Never merge by judgment.
<!-- END REFERENCE -->

### Step 4: Self-Check Against Rubric

Before presenting findings to the user, verify the merged report against [rubric.md](rubric.md). The rubric defines gradeable criteria covering coverage, lens scope discipline, finding quality, severity discipline, merge output, prompt-injection posture, and review marker correctness. The orchestrator self-checks against the rubric and corrects any violations (e.g. a sequencing-lens finding that strays into architecture territory) before presenting.

<!-- BEGIN REFERENCE: references/report.md -->
### Step 5: Present Findings

**Before you persist the envelope or print the report, Read [references/report.md](references/report.md).** It holds the persist command, the report template and the compact and `--verbose` rules.
<!-- END REFERENCE -->

### Step 6: Discussion

Do NOT modify the plan *body* automatically. The findings are a starting point for conversation:
- The user may accept some findings and reject others
- Some findings may need clarification or deeper investigation
- Accepted findings should be incorporated via `/dev-plan update`

Only after the user has reviewed and addressed the findings (or explicitly decided to proceed) should implementation begin.

<!-- BEGIN REFERENCE: references/triage.md -->
### Step 6.4: Interactive Triage-and-Clarify Elicitation Loop (default-on; `--batch` skips it)

**Unless `--batch` was passed, Read [references/triage.md](references/triage.md) after the discussion starts** and walk the findings with the user.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/auto-fix.md -->
### Step 6.5: Apply Trivial Auto-Fixes (opt-in)

**Only with `--auto-fix=trivial`**, Read [references/auto-fix.md](references/auto-fix.md). Ask for acceptance using Step 7 before running the bundled applier. Read [references/marker.md](references/marker.md) before asking, including with `--batch`. Without the flag, do not edit the plan body outside step 6.4.
<!-- END REFERENCE -->

<!-- BEGIN REFERENCE: references/marker.md -->
### Step 7: Write the Review Marker

**After presenting the findings and finishing any Step 6.4 triage, Read [references/marker.md](references/marker.md) before asking for acceptance.** This also applies with `--batch`. After acceptance or waiver, finish any Step 6.5 edits and write the marker with the bundled entrypoint. Never write it before acceptance and never by hand.
<!-- END REFERENCE -->

## Constraints

- Do not modify the plan *body* automatically — findings drive a conversation, not edits. The trailing review marker footer is the only permitted automated write *outside* the opt-in `--auto-fix=trivial` tier; even with that flag, only the structural allowlist in `scripts/auto-fix-allowlist.json` may be applied, and only after explicit user acceptance (`yes`/`waive`). Edits inside Requirements, Acceptance Criteria, Files to Modify, New Files to Create, Architecture Decisions, Integration Seams, Architecture & Call Flow, or any `### Phase N:` section are **never** auto-applied — they stay advisory regardless of lens confidence.
- Auto-fix never publishes a real `/conduct` review marker before Step 7. Applied prose edits record `marker_pending` in the manifest; the marker hash is computed and written exactly once at acceptance.
- The five lens agents must not receive parent conversation context — fresh eyes are the entire value, and **five parallel lenses plus one sequential contradiction pass** multiply the cost of any context leak. Pass only the plan content, Review Focus, repo-root checklist material, and the lens prompt. This isolation claim now covers six agents, not five: the Step 3.5 Contradiction Pass carries the same no-parent-context contract.
- Use the model/effort assignments above (`opus`/`high` for the four judgment lenses and the Contradiction Pass, `haiku`/`low` for `codebase-claims`) — see the Cost section for rationale.
- This skill blocks — the user waits for **five parallel lenses plus one sequential contradiction pass** to return before findings are presented.
- If the plan references external systems (APIs, services, databases), note that the lens agents can only verify what's in the codebase, not external availability.
- Default rendering: Minor findings render compact (no Evidence/Suggestion); `--verbose` restores full detail for all severities. This is a display-only switch — it does not change lens dispatch, reconciliation, the Step 6.4 triage loop's finding set, or the Step 7 marker write.
