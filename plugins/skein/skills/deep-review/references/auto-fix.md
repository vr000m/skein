<!-- reference: trivial auto-fix step, read only with --auto-fix=trivial -->

### 4.5. Apply Trivial Auto-Fixes (opt-in)

Run this step **only when** the caller passed `--auto-fix=trivial`. Without the flag the workflow skips straight to Step 5 with `[AUTO-FIXABLE]` annotations from the pre-render audit (dry-run preview).

`--auto-fix=trivial` is an opt-in tier that applies a hard-coded allowlist of mechanical, semantics-preserving fixes. The trigger is the structural `auto_fix` block emitted by a lens; LLM self-classification of "uncontroversial" is explicitly NOT a trigger. The allowlist is defined in `scripts/auto-fix-allowlist.json` and cited verbatim in the GENERIC FINDING SCHEMA AND MERGE block in `reconcile.md`. Read that block again if it is no longer visible.

Preconditions:

- The reconciled v2 envelope from Step 3.5 has been annotated by `scripts/audit-auto-fix-eligibility.sh --skill deep-review` so each candidate carries an `auto_fix_status` (`would_apply`, `rejected_kind`, `drift`, `unsupported`, ...).
- The caller supplied an explicit test command via `--test-cmd <cmd>` or `AUTO_FIX_TEST_CMD=<cmd>`. Missing command → applier exits non-zero before any edit. This is a hard contract — `/deep-review` auto-fix does NOT guess a repo test command.

Invocation:

```
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/apply-auto-fix-code.sh --test-cmd "<cmd>" <annotated-envelope.json>
```

Per-fix gating (the applier re-verifies even what the auditor already checked):

1. `kind` must be in the `deep-review` array of `scripts/auto-fix-allowlist.json`; unknown kind → `status: rejected_kind`.
2. For `mechanical_replace`, multi-line `before` is rejected pre-apply → `status: rejected_multiline`.
3. The applier refuses to start unless the working tree, index, and untracked-file set are clean, so an auto-fix commit cannot sweep unrelated work into the tested change.
4. For `docstring_typo`, the replacement must stay inside a comment or triple-quoted string; code edits → `status: rejected_kind_scope`.
5. For `import_sort`, the imported/bound symbol set before and after must match exactly; added or removed symbols → `status: rejected_semantic_change`.
6. For `unused_import`, the applier re-runs `git grep -w <symbol>` and rejects any non-comment reference outside the import line → `status: rejected_revar`.
7. For `unused_var`, the applier re-runs `git grep -w <var>` across all tracked files, tests included, and rejects any reference outside the declaration line → `status: rejected_revar`.
8. The cited file:line must byte-match `auto_fix.before` (multi-line allowed for `import_sort`); mismatch → `status: drift`.
9. Pre-apply, save a `git hash-object -w` blob of every touched path. Rollback handle.
10. Rewrite line N `before` → `after` in place; stage the file.
11. Run the supplied test command **exactly once** per applied fix. No retry. Flake is the caller's problem.
12. On test pass: commit with subject `auto-fix(deep-review): <kind> at <file>:<line>` and trailer `Auto-Fixed-By: deep-review`.
13. On test fail: restore the touched paths from the saved blob, unstage them, leave `HEAD` unchanged, append `status: test_failed` with the test output truncated to the last 2000 bytes. The finding is re-surfaced as advisory in Step 5.

Per run, the applier writes a manifest at `.deep-review/auto-fix-<unix>-<pid>.json` listing every attempted fix as `{kind, file, line, status, commit_sha, before_sha}`. The directory `.deep-review/` is gitignored. `git revert <first_sha>..<last_sha>` undoes a batch of successful applies; the manifest documents the range.

The applier handles `dead_branch` the same way it handles any other unknown kind — it is not in the v1 allowlist: unreachability is something a lens cannot reliably self-tag, so without a static-analysis gate the applier cannot verify a proposed removal is safe.

After the applier returns, proceed to Step 5. Findings that landed as commits should not be re-surfaced; only `rejected_*`, `drift`, `unsupported`, and `test_failed` entries appear in the report (as advisory).
