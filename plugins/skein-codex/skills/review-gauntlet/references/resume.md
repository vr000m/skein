<!-- reference: resume routing and the stop branch check used in triage -->

### Resume Decision Table

Read the checkout guard and scope comparison in `references/target-and-resume.md` if they are no longer visible. After the read-only peek validates the ledger, apply the checkout guard to the selected ledger for every resume entry, including implicit auto-chain resume. Use its canonical path and route the guarded stop record before any `review_scope` comparison. Use its open stop first. Otherwise use the applicable closed-stop row. Rerun `--check` on a non-terminal ledger before any gate when that row leaves the check applicable. The direct `--resume --ledger <path> --target <target>` entry requires an open stop at entry. The `--repair-triage` form selects the supplied ledger for the last-round `triaged` row.

For the open stop or the last-round `triaged` or `waived` entry selected for continuation, use the stop branch check. If the entry has `stop_branch`, require `git symbolic-ref HEAD` in the stop's checkout to succeed and equal `refs/heads/<stop_branch>` exactly. Run that check and the resume HEAD and reachability checks through `gauntlet_clean_git` in the validated ledger checkout root. Refuse recovery on a mismatch or detached HEAD before any state write or gate. Legacy entries without `stop_branch` skip this check. The stop-answer path never compares `review_scope`. The helpers independently enforce the stop branch for `--begin-triage`, `--reopen`, `--write-triage-report`, `--commit-triage` and `--mark-triaged`. The same check applies to `--escalate` and `--resolve`. A moved HEAD on the same branch follows the interruption rows below.

Stop mutators and ledger writers share a per-ledger lock at `.root-cause-stop.lock/<ledger-basename>` beside the ledger. The `.root-cause-stop.lock` directory and its contents, and the ledger name `.root-cause-stop.lock.json`, are reserved in every letter case. If either refuses because that lock exists, a stop mutator refuses because `.root-cause-stop.tmp` or `round-N/.triage-report-<12hex>.tmp` exists, or a seam reset refuses because `.seam-tripwire.tmp` exists, the operator confirms that no gauntlet or helper process is running and that the exact path is untracked in the ledger checkout, then removes the stale lock directory and its holder token, or the stale temporary file, and resumes.

Before routing an open stop, read `references/post-stop-triage.md`. If a row needs to record a stop, first read the recording rules in `references/root-cause-stop.md`.

| Stop record state | Resume action |
|---|---|
| Reopened `pending_triage` without `triage_start_oid` | Go to the fixer path at step 4. Start from current HEAD and skip the `stop_head_oid` comparison. |
| Automatic `pending_triage` without `triage_start_oid`, HEAD equals `stop_head_oid` | Start triage at step 1. |
| Automatic `pending_triage` without `triage_start_oid`, HEAD moved since `stop_head_oid` | Call `--escalate --reason interrupted_triage --ledger "$ledger_path"`, read the cluster at step 1 and ask at step 3. |
| `pending_triage` with `triage_start_oid` | Call `"$SKILL_DIR"/lib/root-cause-stop.sh --resume-triage --ledger "$ledger_path"`. Exit 0 closes the stop and selects a full pass at the next round. Skip the `--check` rerun when `stop_round` for the closed stop equals the ledger round count. Exit 3 means no candidate commit can be recovered. Call `--escalate --reason interrupted_triage --ledger "$ledger_path"`, read the cluster at step 1 and ask at step 3. On any other exit, surface the helper error and stop before running gates or changing the stop status. |
| `escalated` | Read the cluster at step 1, then show it with the reason and ask at step 3. |
| `triaged` at the last ledger round | Before any gate, call `"$SKILL_DIR"/lib/root-cause-stop.sh --repair-triage --ledger "$ledger_path"`. Under the stop lock, it requires a full 40- or 64-hex `triage_commit` naming a commit object reachable from current HEAD in the bound checkout. It repairs a missing next epoch and, for a fixer, resets stale seam state. Stop before running any gates if repair fails. After repair, skip the `--check` rerun when `stop_round` for the repaired stop equals the ledger round count. The next stop check follows the next recorded round. Force a full pass for `fixer`. For `redesign`, follow the ledger's pass decision. Continue on the same run. |
| Older `triaged` | Leave state and the next-round decision unchanged. |
| `waived` | Use the normal next-round decision without marking the epoch. If `stop_round` for the waived stop equals the ledger round count, skip the `--check` rerun and continue on the same run. |
| No open stop, non-terminal last decision, and no closed stop at the last round | Rerun `"$SKILL_DIR"/lib/root-cause-stop.sh --check --ledger "$ledger_path"`. If it fires, call `--record --head-oid <HEAD> --ledger "$ledger_path"` and enter triage before any gate. This covers an interruption after `--check` and before `--record`. |

For ledger-only resume, apply the usual `review_scope` comparison before any `--record` retry. Then act on `convergence-ledger.sh --last-decision`'s exit code, using its printed decision token inside the non-terminal branch. A full pass selected by the last-round fixer repair takes precedence over a non-terminal pass decision below.

| `--last-decision` result | Resume action |
|--------------------------|---------------|
| exit 0 + `continue` | Start a fresh gate-1 full pass. |
| exit 0 + `restart` | Start a fresh gate-1 full pass; the prior round landed a structural fix. |
| exit 0 + `confirm` | Run the confirm-pass gate sequence before returning to the full loop. Preserve the Codex gate matrix: supported native gates run, gated/deferred permanent capability slots are still reported separately, and only transient unresolved outcomes count toward `--unresolved`. |
| exit 0 + `no-rounds` | Treat the existing empty ledger as a fresh run and start at gate 1 without reinitializing it. |
| exit 4 | Missing ledger: stop and tell the operator there is nothing to resume for the resolved target. |
| exit 5 | Terminal ledger (`success`, `success_with_quarantine`, `regression`, `cap`, or `non-converge`): Read `references/terminal.md`, rebuild the findings table under Convergence Algorithm in the core, report the existing terminal token and return without running gates. |
| any other non-zero exit | Stop and surface the script error; do not run gates against an ambiguous ledger. |

### What Resume Cannot Restore

- **Mid-round work**: findings collected earlier in an interrupted round, before the round append point, are not persisted. Resume restarts at a round boundary, never mid-gate or mid-fixer-dispatch.
- **Cross-surface target unification**: `--pr <N>` and an equivalent branch-name invocation are separate ledgers by design.
- **Worktree teardown**: a `fan-out` linked-worktree run writes under that worktree's repo root. If the worktree is deleted, its ledger is deleted too and cannot be resumed from the main checkout.
