<!-- reference: CI parity gate protocol, read when the gate fires -->

### Detection priority

The gate resolves the CI command in this order. Workflows under `.github/workflows/` are intentionally NOT in scope — they require external tooling like `act` to run locally and would produce confusing soft-dep fall-through. When `--ci-cmd` is absent, Read the `just` and Make probes in Step 2b of `references/phase-loop.md` before detecting the local entrypoint.

1. `just ci` — local `justfile` or `Justfile` at repo root with an active `ci` recipe callable without arguments, using the same parser probe as Step 2b.
2. `make ci` — `Makefile` at repo root with a `ci:` rule, using the same Make probe as Step 2b.
3. `npm run ci` — `package.json` with a `"ci"` script entry.
4. `cargo test --all` — `Cargo.toml` at repo root.

`--ci-cmd CMD` overrides detection unconditionally. When detection returns nothing AND no `--ci-cmd` override is set, the gate blocks with `ci-parity entrypoint not detected; pass --ci-cmd or --skip-ci-parity`.

### Main-runtime dispatch protocol

In production the conductor does NOT call runtime tools directly from inside the Python helper. Dispatch is main-runtime-orchestrated through a single result-persistence adapter, in this sequence:

1. The conductor computes `plan_id = sha1(abs(plan_path))[:12]` via `_compute_cross_runtime_plan_id`, sets `state["ci_parity_request"]` (with `plan_id` and a `request_written_at_unix` timestamp), `state["ci_parity_request_written_at"]`, initialises `state["ci_parity_missing_resume_count"] = 0`, sets `state["status"] = "awaiting_ci_parity"`, persists state, releases the lock by exiting `with lock:`, and returns `ConductResult(status="awaiting_ci_parity", next_action="dispatch_ci_parity", request=<dict>)`.
2. The main runtime orchestrator executes `request["ci_cmd"]` directly from `request["repo_root"]`, captures the numeric exit code, duration, and combined output, and derives `status` from the exit code (`0` → `passed`, non-zero/timeout/error → `failed`). An LLM worker may summarize already-captured output, but it must not be the authority for pass/fail.
3. The orchestrator MUST persist the JSON report to `<repo-root>/.conduct/ci-parity-result-<plan-id>.json` via the conductor-owned `_write_ci_parity_result(path, payload_text)` adapter. The report is one fenced ` ```json ` block with these keys: `role` (`"ci-parity"`), `schema_version`, `plan_id`, `request_written_at_unix`, `status` (`"passed"` or `"failed"`) and `command_run`. `schema_version` is `1`. Copy `plan_id` and `request_written_at_unix` from the request, and its `ci_cmd` as `command_run`. The adapter writes to a tmp path then `os.replace` (atomic on POSIX). **Do NOT cite `_safe_write_text` here** — that helper is reserved for state-file writes and skips the adapter's `.conduct/` containment check.
4. The orchestrator re-invokes `/conduct` with `--resume <plan>`. Preflight observes `awaiting_ci_parity` and runs the five-sub-case branch below.

Conduct itself ensures `.conduct/` exists on the dispatch path (idempotent `mkdir -p`-style) — orchestrators do not have to.

### CI debt under a required App Check

When the plan requires the App Check, `--resume` first settles what the gate still owes, also when the app already passed:

- Request outstanding, gate failed, no result after three resumes, or schema error: owed. An outstanding request for the current HEAD and command stands. Otherwise conduct withdraws it and dispatches a new one.
- Gate passed for the current HEAD and command, with every phase done: the result still holds. Conduct does not run CI again.
- Gate passed for an older HEAD, a different `--ci-cmd`, or with unfinished phases: owed.
- Gate skipped (`ci_parity_skipped`) or never requested: not owed.

Dispatch saves the debt, with any `--ci-cmd` override, in `app_check.ci_parity_owed` before it looks for an entrypoint. The debt stays until CI reports a new result or the gate is skipped, so a plain `--resume` cannot finish the run before that. `--skip-ci-parity` clears it once every phase is done. A run saved before `ci_parity_skipped` existed owes any gate that it requested and that has no valid pass.

Conduct offers the App Check only for the commit whose CI result it accepted. If HEAD moves while a gate runs in the same turn, its pass is not used: conduct blocks with the debt saved.

### Five-sub-case preflight on `--resume`

Use Suggested Conduct Commands in `SKILL.md` for every handback command. Before a handback, Read Step 9b in `references/phase-loop.md` for the summary and the state it saves.

When state status is `awaiting_ci_parity`, preflight computes `result_path = <repo-root>/.conduct/ci-parity-result-<plan-id>.json` and branches:

1. **Present + regular non-symlink + valid + matches state** (parses, schema OK, `plan_id` matches, `request_written_at_unix` echoed back matches `state["ci_parity_request"]["request_written_at_unix"]`, `command_run` matches the stored `ci_cmd`) → call `_consume_ci_parity_result(state, opts, report)`. On `passed`: finish through `_finish_or_hold` (`status=complete`, or `awaiting_user` for a required App Check), append summary. On `failed`: `status=ci_failed`, persist `ci_parity_result`, set blocker, handback. Move the file to `ci-parity-result-<plan-id>.consumed-<unix>.json` for post-mortem.
2. **Present but stale** (any of: `plan_id` disagrees, `request_written_at_unix` field mismatches state, `command_run` mismatches state) → ignore the file, re-emit `awaiting_ci_parity` with the same request (idempotent re-dispatch).
3. **Present but unreadable, symlink/non-regular, over the size cap, malformed, or schema-invalid** (including a report the JSON parser rejects, such as one with an integer past Python's digit limit or nesting past the recursion limit, a report holding NaN, an infinite number such as `1e309` or a lone surrogate, which the state file cannot store, or one larger than 64 KiB as indented state JSON, which would push the state file past the loader's 1 MiB read cap) → `status=schema_error`, blocker `ci-parity result file malformed/unreadable at <path>`, file preserved for inspection.
4. **Absent active file BUT matching `.consumed-<unix>.json` exists** whose `plan_id`, `request_written_at_unix`, and `command_run` match state's request → TOCTOU recovery: another `--resume` consumed the file already. Run `_consume_ci_parity_result` against the consumed file's payload (canonical state mutation); skip the move (the file is already at the consumed name).
5. **Absent** (no consumed match) → `state["ci_parity_missing_resume_count"] += 1`. At ≥3 → handback with blocker `ci-parity result file missing after 3 resume attempts; pass --skip-ci-parity to abandon gate`. Else re-emit `awaiting_ci_parity` with the same request.

**Missing-counter reset rule.** The `ci_parity_missing_resume_count` resets to 0 on *any* non-absent preflight outcome — present-and-consumed (sub-case 1), TOCTOU recovery (sub-case 4), present-but-stale (sub-case 2), or present-but-malformed (sub-case 3). "Consecutive" therefore means "consecutive absent observations, uninterrupted by any other outcome"; a stale-then-absent sequence does not progress toward the 3-strike handback.

### Test/production code-path parity

The same Python function `_consume_ci_parity_result(state, opts, ci_parity_report)` is invoked from both the test-injection path (when `opts.ci_parity_spawn` is set; consume happens inline in the same Python turn, no lock release) and the production result-file path (called by preflight on re-invocation). State mutations are byte-identical across the two paths; this is the invariant behind `ci-parity-injection-and-result-file-paths-share-consume-code`.

Result-file persistence flows through a single adapter `_write_ci_parity_result(path, payload_text)` → `_atomic_write_result_file(path, text)` (tmp-file write + `os.replace`). Orchestrators MUST use this adapter — do NOT call `_safe_write_text` directly on the result-file path.

### Lock-release contention

Between the conductor's lock release at `awaiting_ci_parity` and the orchestrator's `--resume`, another `/conduct` invocation could acquire the lock. Defined behaviour:

- `/conduct` invoked with `--resume <plan>` against `awaiting_ci_parity` state follows the five-sub-case flow (idempotent).
- `/conduct` invoked with `<plan>` (no `--resume`) against `awaiting_ci_parity` state hard-fails preflight with `state shows awaiting_ci_parity; use --resume to consume the ci-parity result or --skip-ci-parity to abandon the gate`.
- A separate `/conduct` invocation with `--resume <other-plan>` and a different `plan_id` is unaffected (different state file, different lock).
