<!-- reference: worktree identity and the --continue modes, read only on --continue -->

### Worktree Identity

Branch identity is resolved **every invocation** via `git rev-parse --show-toplevel` (to obtain the worktree root) and `git branch --show-current` (to obtain the active branch), run from the current working directory at invocation time. Any harness-cached branch state is ignored — this skill explicitly does not consult it. If the Claude harness exposes no such cache surface, this is a no-op contract (there is no cache surface to bypass; per-invocation resolution is the only path). This ensures that when multiple Claude sessions share a repository via separate `git worktree`s, each invocation anchors its identity to the correct worktree rather than relying on any stale cached value.

> **Note on trunk-resolution snippet duplication.** The `git symbolic-ref refs/remotes/origin/HEAD` + main/master fallback snippet below is duplicated verbatim from `update-docs/SKILL.md`. SKILL.md files are prose prompts with no include mechanism in this repo, so duplication is the available pattern. If a third skill needs trunk resolution, copy the snippet verbatim from `update-docs/SKILL.md` and add a grep-based parity check in `scripts/` to keep the copies in sync.

`--continue` has three modes, decided by comparing the stored `head_commit` to the current `HEAD`:

1. **Resume incomplete run** — when stored `head_commit == HEAD`. Re-run **every lens whose status is not `completed` and not `skipped`, plus every lens whose key is entirely absent** from the persisted `.lenses` object (never resolved before the prior run terminated); reuse completed lens findings as-is. The architecture lens always starts fresh on a same-scope resume. Active records can change or disappear without a new commit. Re-run architecture over all its assigned units, even if it completed and the fresh selection is empty. No state field records the selection. Before dispatching that fresh architecture attempt, derive its next on-disk attempt number `N` as described in [Step 2](dispatch.md#2-spawn-fresh-context-subagents)'s `--continue` re-run attempts. Pass `--from-attempt architecture:N` on every collector call for this invocation, including checkpoint, final summary and findings JSONL calls. Use the same `N` through any retry. Start collection for the new attempt at `N`; its one retry uses `N + 1` with the usual absolute `--attempts` and `--running` values. Older architecture attempts stay on disk but contribute no findings, progress or status. Other lenses continue to merge their attempts as before. This is a **complement** rule on purpose, not a list of non-terminal statuses: an allowlist is not total. `collect-lens-results.sh` also emits `missing`, and `persist-deep-review-state.sh` persists it verbatim; stated as a complement, any status added to the enum later is covered without editing this rule. An absent key and the `missing` status are **different things** and both resume. Diff range stays `base_commit..head_commit`. Per-lens status enum: `completed | partial | timed_out | errored | skipped | missing` — the superset emitted by `collect-lens-results.sh` (see [Review State](../SKILL.md#review-state) and [Step 2](dispatch.md#2-spawn-fresh-context-subagents)).
2. **Incremental re-review** — when stored `head_commit` is an ancestor of `HEAD` (i.e. new commits have landed since the last run, typically fixes for prior findings). Re-run **all** lenses, but only over the new range `<stored.head_commit>..HEAD`. Prior findings are not re-checked; they are listed for reference in the report (see [Present Findings](report.md#5-present-findings)).
3. **Fall back to `--full`** — in any of the following cases. Warn the user and review the full `merge-base..HEAD` diff.
   - Stored `head_commit` is NOT an ancestor of `HEAD` (force-push, rebase, branch switch).
   - `review_focus_hash` no longer matches (the plan's `## Review Focus` section changed).

Suggested schema:

```json
{
  "schema_version": 2,
  "run_id": "2026-03-17T14:30:00Z",
  "base_commit": "abc1234",
  "head_commit": "def5678",
  "diff_hash": "sha256:...",
  "review_focus_hash": "sha256:...",
  "lenses": {
    "logic":    { "status": "completed", "assigned": 4, "reviewed": 4, "unreviewed": [], "findings": [] },
    "security": { "status": "timed_out", "assigned": 3, "reviewed": 1, "unreviewed": ["src/b.ts", "src/c.ts"], "findings": [] },
    "spec":     { "status": "skipped",   "assigned": 0, "reviewed": 0, "unreviewed": [], "findings": [] }
  }
}
```

This is the only shape `persist-deep-review-state.sh --from-collector` can emit — one object per lens with `{status, assigned, reviewed, unreviewed, findings}`, derived from `collect-lens-results.sh`'s output. It does not carry per-lens `model`/`effort`/`reason`; if the run summary still wants routing hints, they stay in the §1 banner prose, not here.
