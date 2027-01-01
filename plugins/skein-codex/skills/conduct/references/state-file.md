<!-- reference: state file schema, helpers and versions, read before the first state write -->

## State File

Path: `<repo-root>/.conduct/state-codex-<plan-stem>-<digest>.json`, where `digest` is `sha1(repo-relative plan path)[:12]`. `.conduct/` is git-ignored. Renaming a plan changes both the stem and the digest, and conduct does not discover or atomically migrate the old state file. Do not auto-resume a renamed plan from old state: abort/close the old run before starting a new run. Never reuse the old `plan_id` or CI-parity request/result bindings; start the new run with a fresh state namespace and fresh CI-parity request/result.

Schema:

```json
{
  "schema_version": 3,
  "last_updated": "2026-12-13T10:30:00Z",
  "plan_path": "docs/dev_plans/20260422-feature-conduct-skill.md",
  "plan_content_hash": "<sha1 of plan with marker stripped>",
  "base_sha": "<git sha before phase 1>",
  "resume_base_sha": "<git sha at the start of this --resume invocation; absent on first run>",
  "phase_index": 3,
  "current_phase_title": "...",
  "completed_phases": [
    { "index": 1, "label": "1", "title": "...", "commit_sha": "...", "tests": "passed", "iterations": 1 }
  ],
  "last_summary": "...",
  "iteration_count": 0,
  "stall_signatures": [],
  "stall_count": 0,
  "autonomous": false,
  "plan_id": "<sha1(abs(plan_path))[:12]>",
  "state_author": "codex",
  "ci_parity_request": null,
  "ci_parity_request_written_at": null,
  "ci_parity_result": null,
  "ci_parity_dispatched": false,
  "ci_parity_skipped": true,
  "ci_parity_owed": { "ci_cmd": null },
  "ci_parity_missing_resume_count": 0,
  "status": "awaiting_user | running | paused | blocked | schema_error | complete | awaiting_ci_parity | ci_failed",
  "blocker": null,
  "app_check": { "result": "pending", "head_sha": "<git HEAD>", "attempt_id": "<opaque id>" },
  "paused_stash_rev": "<stash commit sha recorded by --pause-phase, or null>"
}
```

Version history

- v1 stored phase progress and resume metadata. Unversioned state is treated as v1.
- v2 added CI-parity state.
- v3 adds `last_updated`, optional `session_id`, and optional `completed_phases[].reviewer_findings`. On every save, `_persist_state` stamps a fresh UTC `last_updated` in `YYYY-MM-DDTHH:MM:SSZ` format and stamps `schema_version = 3` unless the file already carries a newer integer version of at most 15 digits. Codex keeps that version so the next load still warns. A larger integer does not trigger a newer-version warning and the next save stamps 3. Codex has no verified session ID source and leaves `session_id` absent in state it creates.
- **`completed_phases[].reviewer_findings`** — the Step 7 reviewer's validated findings, written by `record_completed_phase` (Step 8). Absent when no reviewer result was validated, `[]` for a clean review, `null` when the phase's `commit_sha` is null.

Missing v3 fields stay absent on load.

`aborted` and `preflight_fail` are result-only statuses. All persisted statuses appear in the `status` field above.

`STATE_FIELDS` lists the top-level keys the Codex conductor assigns and `completed_phases[].reviewer_findings`. Loaded state retains its other keys on save.

Completed-phase `tests` values are `passed` or `skipped`, with a `-but-rogue` suffix when a worker committed. The resolved test command and `--no-tests` are per invocation.

Loader compatibility:

- Known versions `1`, `2`, and `3` load without a schema warning. Loading leaves the file on disk unchanged.
- The loader refuses a `schema_version` that is a bool or any other non-integer.
- Unknown integer versions above `3` load the known fields, preserve unknown fields for round-trip, and emit one warning per process: `state file written by newer schema_version=<n>; reading known fields only`.
- `incompatible_with_pre_vN` hard-fails when set to `true` or any positive integer. The loader reports `state file requires a newer conduct loader (incompatible_with_pre_vN=<value>); upgrade the conduct skill or remove the state file to start fresh`. `false` and `0` pass.
- Mid-run downgrades are unsupported. On save, Codex 0.16.1 leaves the version untouched and Claude 0.16.1 stamps `2` only when a `ci_parity_*` field exists, so `schema_version: 3` can coexist with stale `last_updated`, `session_id`, and `completed_phases[].reviewer_findings` because both writers preserve unknown keys (see `docs/state-schema.md` in the skein repository).

Progress fields:

- `stall_signatures` stores the last two fix-loop signatures.
- `stall_count` counts consecutive matching signatures for the current phase.
- `autonomous` records whether autonomous mode was requested. Once a state file records `true`, later resumes preserve that fact even if the immediate invocation omits `--autonomous`; the current invocation flag still controls whether the process continues past the next successful boundary.
- `plan_id` uses `sha1(abs(plan_path))[:12]` for future cross-runtime handoffs and is intentionally distinct from the state-file digest.
- `state_author` is `"codex"` for Codex-owned runtime state.
- `ci_parity_request` stores `{plan_path, base_sha, head_sha, ci_entrypoint_kind, ci_cmd, repo_root, plan_id, request_written_at_unix}` for an in-flight gate.
- `ci_parity_request_written_at` is the dispatch timestamp. The result must echo it as `request_written_at_unix`. Conduct ignores result file mtime.
- `ci_parity_result` stores the parsed CI-parity report after consume.
- `ci_parity_dispatched` suppresses duplicate gate dispatch after consume or skip.
- `ci_parity_skipped` is optional. An explicit skip sets it to `true`. Dispatching a new gate or entering a phase clears it.
- `ci_parity_missing_resume_count` counts consecutive absent-result resume observations and resets on any non-absent outcome.

Helpers cited by the state contract: `_check_iteration_bound`, `_dispatch_ci_parity_if_eligible`, `_consume_ci_parity_result`, `_write_ci_parity_result`, `_atomic_write_result_file`, `_compute_cross_runtime_plan_id`, `reviewer_findings_from_report(text, phase_position, phase_label)`, and `record_completed_phase(state, entry, reviewer_findings)`.

App Check stores `result` (`pending`, `passed`, `failed: <reason>` or `could not run: <reason>`). `app_check_is_open(state)` is true when the record exists and its result is unfinished. An offer has an opaque `attempt_id` and the `head_sha` from the terminal decision. A new phase or failed CI invalidates an earlier app pass.

`start_app_check(opts, attempt_id)` claims the check, sets `started`, and returns the new ID and commit. `finish_app_check(opts, attempt_id, outcome, reason=None)` returns a `ConductResult` through the shared terminal path. Both helpers lock and reload the existing run. Only the current attempt can record a result. A pass requires the same HEAD and the reviewed plan from the offer. The record names the commit that was checked. If HEAD moves after the comparison, the next resume reopens the check. Recording a result retires the attempt and removes `started`.

The optional top-level `ci_parity_owed` stores a command override or null under `ci_cmd`. The first state save records it when a required check has an unsettled CI request, including one activated by saved autonomous mode. Without a required check, it is recorded only when no CI command was found, and when a `--resume` without `--skip-ci-parity` has a phase to run while the CI request has no pass. Entering a phase clears the gate's request, result and flags together. Debt survives phase entry, failed or invalid results, and turning off App Check. Only an accepted pass for HEAD or an explicit skip clears it. `_reopen_ci_parity` restores the gate from debt and `_finish_or_hold` requires settled CI and any required app pass.

Forward-compat contract: future `schema_version` values must add only optional fields or fields with safe defaults for older readers. Required-semantics additions must set `incompatible_with_pre_vN: true`, which older loaders hard-fail. Runtime ownership is represented by the runtime-specific state filename plus `state_author`, not by `schema_version`.

Named exception for `app_check` and `ci_parity_owed`: the check is opt-in and mid-run downgrades are unsupported. Neither field sets `incompatible_with_pre_vN`. An older conductor ignores an open App Check and can finish without running owed CI.

### Locking

- Primary: `lock.py` acquires `fcntl.flock` on `<state-file>.lock` fd.
- Fallback if Python has no `fcntl`: atomic `mkdir <state-file>.lockdir`.
- An existing fallback lockdir blocks acquisition. Check the reported pid and remove the lockdir by hand only after the owner exits. Abort acquires the same lock before deleting state.
- `flock(1)` is NOT used — unavailable by default on macOS.
- Two `/conduct` invocations on the same plan in the same worktree race on the same lock. Sibling worktrees resolve to distinct repo-roots via `git rev-parse --show-toplevel` and therefore distinct state files.
