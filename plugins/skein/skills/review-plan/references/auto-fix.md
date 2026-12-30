<!-- reference: trivial auto-fix step, read only with --auto-fix=trivial -->

### Step 6.5: Apply Trivial Auto-Fixes (opt-in)

Before applying edits, Read `references/marker.md` if the Step 7 acceptance rules are no longer visible.

Run this step **only when** the caller passed `--auto-fix=trivial`. Without the flag the workflow skips straight to Step 7 with `[AUTO-FIXABLE]` annotations from the pre-render audit (dry-run preview).

`--auto-fix=trivial` is an opt-in tier that applies a hard-coded allowlist of structural, semantics-preserving plan edits. The trigger is the `auto_fix` block emitted by a lens; LLM self-classification is explicitly NOT a trigger. The allowlist is defined in `scripts/auto-fix-allowlist.json` and cited verbatim in the GENERIC FINDING SCHEMA AND MERGE block in `reconcile.md`. Read that block again if it is no longer visible.

Preconditions:

- The reconciled v2 envelope from Step 3 has been annotated by `scripts/audit-auto-fix-eligibility.sh --skill review-plan --plan "<reviewed-plan>" <envelope>` so each candidate carries an `auto_fix_status` (`would_apply`, `rejected_kind`, `rejected_scope`, `drift`, ...).
- The user has answered `yes` or `waive` to the Step 7 question (and, when not in `--batch`, routed or waived them through the Step 6.4 loop). Auto-fix runs only on plan content the user has signed off on, and **after** any Step 6.4 `/dev-plan update` edits have landed and been flushed to disk (see the write-then-hash ordering invariant in Step 6.4).

Invocation:

```
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/apply-auto-fix-plan.sh --plan "<reviewed-plan>" <annotated-envelope.json>
```

Per-fix gating (the applier re-verifies even what the auditor already checked):

1. `kind` must be in the `review-plan` array of `scripts/auto-fix-allowlist.json`; unknown kind → `status: rejected_kind`.
2. `auto_fix.scope` MUST be `<path>:<line>` (single-line in v1); multi-line spans → `status: rejected_multiline`.
3. `finding.file`, the path in `auto_fix.scope`, and `--plan "<reviewed-plan>"` must resolve to the same in-repo file; mismatch → `status: rejected_path`.
4. The enclosing heading stack (resolved via `scripts/plan-scope-detect.sh --stack <plan> <line>`) MUST NOT contain any of: `## Requirements`, `## Acceptance Criteria`, `### Files to Modify`, `### New Files to Create`, `### Architecture Decisions`, `### Integration Seams`, `## Architecture & Call Flow`, or `### Phase N:` for any digit count. Match inside any forbidden ancestor section → `status: rejected_scope`. Fenced code blocks are skipped when resolving the heading stack; indented headings (leading whitespace) are NOT treated as headings.
5. The exact `auto_fix.scope` line must byte-match `auto_fix.before`; mismatch → `status: rejected_drift`. The applier does not search for a unique match elsewhere in the file.
6. The plan must be valid UTF-8; a corrupt plan → `status: marker_failed`, the applier rolls back every commit and blob applied during this batch and exits non-zero.
7. Pre-apply, save a `git hash-object -w` blob of every touched path. Rewrite the cited line `before` → `after` in place; stage; commit with subject `auto-fix(review-plan): <kind> at <file>:<line>` and trailer `Auto-Fixed-By: review-plan`.
8. **No test gate.** Plans are markdown; the equivalent of "tests pass" is the marker-hash check at Step 7. Each applied fix lands as its own commit; the manifest documents the range.
9. `marker_refresh` kinds emitted by the lens are a **no-op** in this step — the manifest records `status: marker_pending` and Step 7 writes the real marker exactly once after the run.

Per run, the applier writes a manifest at `.review-plan/auto-fix-<unix>-<pid>.json` listing every attempted fix as `{kind, file, line, status, commit_sha, before_sha}`. The directory `.review-plan/` is gitignored. `git revert <first_sha>..<last_sha>` undoes a batch of successful applies; the manifest documents the range.

The applier handles unknown kinds (anything outside the `review-plan` allowlist) by recording `rejected_kind` and surfacing the finding as advisory. The scope-forbid list is structural, not heuristic: a `prose_clarify` whose `auto_fix.scope` lands inside `## Requirements` is dropped regardless of how innocuous the wording change reads.

After the applier returns, resume Step 7 with the acceptance or waiver already obtained. The marker write hashes the post-edit contract section.
