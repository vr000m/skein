<!-- reference: state file schema, helpers and versions, read before the first state write -->

## State File

Path: `<repo-root>/.conduct/state-<plan-id>.json`, where `plan-id` is the basename plus a short SHA-1 digest of the repo-relative plan path. `.conduct/` is git-ignored. Pre-digest state files (`state-<basename>.json`) are migrated automatically on the next load when their recorded `plan_path` matches the active plan.

Schema:

```json
{
  "plan_path": "docs/dev_plans/20260422-feature-conduct-skill.md",
  "plan_content_hash": "<sha1 of plan with marker stripped>",
  "base_sha": "<git sha before phase 1>",
  "resume_base_sha": "<git sha at the start of this --resume invocation; absent on first run>",
  "phase_index": 3,
  "current_phase_title": "...",
  "completed_phases": [
    { "index": 1, "label": "1", "title": "...", "commit_sha": "...", "tests": "passed", "iterations": 1 }
  ],
  // Optional per-entry fields (written only when the condition fires):
  //   "no_op": true              — Step 8 no-op branch; commit_sha is the unchanged HEAD.
  //   "rogue_commit_sha": "..."  — subagent committed during phase; commit_sha is null,
  //                                this records what HEAD advanced to.
  //   "diagnostic_finding": "..."— narrative recorded when a phase resolves without code
  //                                change; paired with no_op or a null commit_sha.
  // "commit_sha" is immutable once written; it is NOT updated if the user amends or
  // adds follow-up commits during handback.
  "last_summary": "...",
  "iteration_count": 0,
  "stall_signatures": [],
  "stall_count": 0,
  "plan_id": "<sha1(abs(plan_path))[:12]>",
  "schema_version": 3,
  "last_updated": "2026-12-13T10:30:00Z",
  "session_id": "<CLAUDE_CODE_SESSION_ID, when set>",
  "status": "awaiting_user | running | paused | blocked | schema_error | complete | awaiting_ci_parity | ci_failed",
  "blocker": null,
  "ci_parity_skipped": true,
  "ci_parity_owed": { "ci_cmd": null },
  "app_check": { "result": "pending", "head_sha": "<git HEAD>", "attempt_id": "<opaque id>" }
}
```

`preflight_fail` and `aborted` are result-only statuses: a `ConductResult` carries them but they are never written to state. The code exports the two sets as `PERSISTED_STATUSES` and `RESULT_ONLY_STATUSES`, and the persisted top-level keys as `STATE_FIELDS` (plus the nested `completed_phases[].reviewer_findings`): exactly the keys the Claude conductor assigns. A loaded file's other keys are saved back unchanged.

Completed-phase `tests` values are `passed` or `skipped`, with a `-but-rogue` suffix when a worker committed. The resolved test command and `--no-tests` are per invocation.

### Fields introduced for progress-aware iteration bound

- **`stall_signatures`** — rolling list of the last 2 fix-loop iteration signatures (`progress.iteration_signature(failing_tests, staged_diff_stat)`). The conductor uses the pair to detect "no progress" (two identical signatures = one stall).
- **`stall_count`** — count of consecutive identical signatures observed in the current phase. Reset to 0 whenever a new signature differs from the previous. Blocks the fix loop with `stall_threshold exceeded` once it reaches `--stall-threshold` (default 2).
- **`plan_id`** — stable 12-character digest of the absolute plan path (`sha1(abs(plan_path))[:12]`), computed via `_compute_cross_runtime_plan_id`. Computed once on first state write. Distinct from the state-file naming digest (which scopes to the repo-relative path inside a worktree); `plan_id` is filesystem-absolute so a future autonomous main-Claude orchestrator can re-derive it without re-loading state.
- **`state_author`** — `"claude"` or `"codex"`. Diagnostic counterpart to the runtime-specific state filename prefix (`state-claude-…` / `state-codex-…`). The two runtimes MUST NOT share a state file; this field is a readable cross-check independent of `schema_version`.
- **`schema_version`** — serialization-contract marker. Absent is treated as `1`. Every save (`_persist_state`) stamps the current version, `3`, except that a file already carrying a newer integer version of at most 15 digits keeps it, so the next load still warns; a bool, a non-integer or a longer integer is replaced by `3`. A file loaded from disk is not rewritten until its next save. Note: `schema_version` is NOT a runtime-author signal — runtime authorship is carried by `state_author` and the runtime-specific state filename.

### Version history and fields introduced in schema_version 3

- v1 stored phase progress and resume metadata. Unversioned state is treated as v1.
- v2 added the CI-parity gate fields below.
- v3 adds `last_updated`, `session_id` and `completed_phases[].reviewer_findings`. All three are optional and have no in-memory defaults: a v1 or v2 file loads unchanged, and the fields appear only once written.
- **`last_updated`** — UTC `YYYY-MM-DDTHH:MM:SSZ`, refreshed on every save.
- **`session_id`** — copied from the `CLAUDE_CODE_SESSION_ID` environment variable on save when set and non-empty, omitted otherwise. Best-effort: it identifies the session that last wrote the file, not a guaranteed identity.
- **`completed_phases[].reviewer_findings`** — the Step 7 reviewer's validated findings, written by `record_completed_phase` (Step 8). Absent when no reviewer result was validated, `[]` for a clean review, `null` when the phase's `commit_sha` is null.

### Fields introduced for the CI-parity gate (schema_version 2)

- **`ci_parity_request`** — dict with `{plan_path, base_sha, head_sha, ci_entrypoint_kind, ci_cmd, repo_root, plan_id, request_written_at_unix}`. Written on dispatch; read back by preflight to validate the result file (`plan_id`, `request_written_at_unix`, `command_run` and `head_sha`).
- **`ci_parity_request_written_at`** — float unix timestamp captured at dispatch. The result file must echo it as `request_written_at_unix`; its mtime is not checked.
- **`ci_parity_result`** — parsed CI-parity JSON after consume. Persisted on both `passed` (status → `complete`, or `awaiting_user` for a required App Check) and `failed` (status → `ci_failed`) outcomes.
- **`ci_parity_dispatched`** — bool flag preventing the gate from re-dispatching across `--resume` invocations after a successful consume. The single-dispatch invariant lives here. A phase start clears the request, the result, the skip and this flag together. It leaves `false`, not an absent key, when an earlier gate was settled: a plan without the App Check field then applies `--max-phases` before the gate.
- **`ci_parity_skipped`** — optional, `true` after `--skip-ci-parity` resolved the gate. A new CI request or a phase start removes it. No other field says that the user skipped the gate. Added without a version bump.
- **`ci_parity_owed`** — optional, `{"ci_cmd": <override or null>}`. Set in the first state save of a run that asks for the gate (`--run-ci-parity` or `--autonomous`) on a plan that requires the App Check, and on `--resume` when such a plan has a requested gate without a valid pass for HEAD. A plan without that check gets it when no CI command was found, and when a `--resume` without `--skip-ci-parity` has a phase to run while the CI request has no pass. Cleared only by an accepted CI pass for HEAD or by an explicit skip that takes effect. A phase start, a failed or invalid result, and turning the App Check off all keep it. No run finishes while it is set. Added without a version bump.
- **`ci_parity_missing_resume_count`** — int counter for the five-sub-case absent path. Resets to 0 on ANY non-absent outcome (consume, TOCTOU recovery, stale-ignore, malformed). Hits handback at 3.

### Helpers cited by this contract

- `_check_iteration_bound` — single source of truth for `iteration_count += 1` and the stall/ceiling/legacy-cap check.
- `_dispatch_ci_parity_if_eligible` — single entry point for the end-of-plan CI-parity gate; called from both the autonomous post-loop and the legacy non-autonomous early-return paths.
- `_consume_ci_parity_result` — shared consume code path; identical state mutations from the test-injection seam and the production result-file path.
- `start_app_check(opts, attempt_id)` and `finish_app_check(opts, attempt_id, outcome, reason=None)`: the only writers of an App Check result. Each takes the state lock, reloads the state and refuses unless `attempt_id` still owns the live run, so an aborted, restarted or resumed run is never overwritten. `start_app_check` prepares `.conduct/app-check/`, saves `started` and returns a new ID and the commit to check. `app_check_result_path(repo_root, attempt_id)` is that attempt's own result file, and `read_app_check_result` reads it. `finish_app_check` takes `passed`, `failed` or `could not run`, with a reason for the last two only, removes `attempt_id` and `started`, and returns a `ConductResult`. A pass requires the same HEAD and the reviewed plan from the offer.
- `app_check_passed(state, *, head_sha=None)` and `app_check_is_open(state)`: the one test for a pass, and its opposite for a required check. `app_check` holds `result` (`pending`, `passed`, `failed: <reason>` or `could not run: <reason>`). Any value but `passed` makes an open check. Neither looks at CI. The field is absent when the plan requires no check. A new phase, a new HEAD or a failed CI-parity gate voids an earlier pass.
- `_finish_or_hold` and `_terminal_result`: every healthy end of a run, also after `finish_app_check`. `_finish_or_hold` is the one place that needs both no CI debt and an app check pass. They set and return `complete` with the reviewer findings table, or hold the run as `awaiting_user`: with `run_app_check` for a new attempt, or with the resume command after a recorded problem.
- `_reopen_ci_parity`: decides on each run whether the gate is settled for HEAD, and sets `ci_parity_owed` when it is not.
- `load_ci_parity_request(opts)` and `run_ci_parity(request, *, timeout=None)`: load the waiting request, run its command and write the report.
- `_write_ci_parity_result(path, payload_text)` — conductor-owned adapter; orchestrators MUST use this for result-file persistence. Delegates to `_atomic_write_result_file`.
- `_atomic_write_result_file(path, text)` — tmp-file write + `os.replace`. Crash-safe-vs-partial-write (preflight reads the file with `json.loads`).
- `reviewer_findings_from_report(text, phase_position, phase_label)` — Step 7 reviewer report to a validated findings list, or `None`.
- `record_completed_phase(state, entry, reviewer_findings)` — Step 8 single writer of a `completed_phases` entry and its `reviewer_findings`; the caller saves state.
- `_compute_cross_runtime_plan_id(plan_path)` — `sha1(abs(plan_path))[:12]`. Intentionally divergent from `_state_path`'s rel-path digest; the two are documented side-by-side in `conductor.py`.

### What an App Check pass guarantees

`app_check.head_sha` names the commit that was checked. Conduct reads HEAD once for each decision and passes that commit on: the commit that it offers for the check is the one whose CI result it accepted. The state lock covers the state file, not Git, so HEAD can also move between the comparison and the save in `finish_app_check`. The record then still names the commit that was checked. If HEAD moves after the comparison, the next resume reopens the check.

### Forward-compat contract for `schema_version`

The loader treats `schema_version` values `>=1` and not in the known set (`{absent, 1, 2, 3}`) as a future version: it reads the **known subset** of fields (every field documented in this section literally), emits a one-shot warning `state file written by newer schema_version=<n>; reading known fields only`, and proceeds. The warning is suppressed for the rest of the same Python process (idempotent within process) and re-fires on a fresh `--resume` (new process).

Mid-run downgrades are unsupported: a 0.16.1 conductor that saves a v3 file does not reliably re-stamp its version (Claude 0.16.1 stamps `2` only when a `ci_parity_*` field exists), and neither runtime drops unknown keys, so a `schema_version` of 3 does not guarantee a fresh `last_updated`. See `docs/state-schema.md` in the skein repository. A newer file never breaks an older reader beyond the one-shot warning.

Future schema versions MUST add only optional fields, or fields with documented safe defaults for older readers. Required-semantics fields require an explicit `incompatible_with_pre_vN: true` marker that older loaders hard-fail on — the contract is "older loaders silently degrade to the known subset unless the writer explicitly opts the field into a hard-fail".

**Named exceptions: `app_check` and `ci_parity_owed`.** Their semantics are required, but they do not write `incompatible_with_pre_vN`: both are opt-in, and mid-run downgrades are already unsupported. The consequence is that an older conductor ignores an open check and an owed CI gate, and can end the run `complete` without either.

### Locking

- Primary: `lock.py` acquires `fcntl.flock` on `<state-file>.lock` fd.
- Fallback if Python has no `fcntl`: atomic `mkdir <state-file>.lockdir`.
- Nobody removes a lock that they do not hold. An flock ends with its holder. A fallback lockdir can outlive its process: conduct then stops with `Lock held`, the lockdir path and the recorded pid. Check that the process is gone, then remove the lockdir by hand.
- `--abort-run` always takes the lock first, and deletes state and unlinks the lockfile only while it holds it. If it cannot take the lock, it returns `blocked` and changes nothing.
- `flock(1)` is NOT used — unavailable by default on macOS.
- Two `/conduct` invocations on the same plan in the same worktree race on the same lock. Sibling worktrees resolve to distinct repo-roots via `git rev-parse --show-toplevel` and therefore distinct state files.
