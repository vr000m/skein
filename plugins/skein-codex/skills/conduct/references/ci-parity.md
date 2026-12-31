<!-- reference: CI parity gate protocol, read when the gate fires -->

### Detection Priority

Detection is local-only. When `--ci-cmd` is absent, read the `just` and Make probes in Step 2b of `references/phase-loop.md` before detecting the local entrypoint. Check these entrypoints in order:

1. `just ci` from a local `justfile` or `Justfile` with an active `ci` recipe callable without arguments, using the same parser probe as Step 2b.
2. `make ci` from a `Makefile` with a `ci:` target, using the same Make probe as Step 2b.
3. `npm run ci` from a `package.json` with a `"ci"` script.
4. `cargo test --all` when `Cargo.toml` exists at repo root.

`--ci-cmd CMD` overrides detection. Workflow files under `.github/workflows/` are intentionally not detected because running them locally requires extra tooling and ambiguous environment setup. If no entrypoint is detected and no override is provided, conduct blocks with `ci-parity entrypoint not detected; pass --ci-cmd or --skip-ci-parity`.

### Main-Runtime Dispatch Protocol

Conduct does not call runtime tools from inside `conductor.py`. At end of plan, `_dispatch_ci_parity_if_eligible` sets `state["status"] = "awaiting_ci_parity"`, writes `ci_parity_request`, `ci_parity_request_written_at`, and `ci_parity_missing_resume_count`, persists state, then returns `ConductResult(status="awaiting_ci_parity", next_action="dispatch_ci_parity", request=<dict>)`.

The main Codex runtime orchestrator executes `request["ci_cmd"]` directly from `request["repo_root"]`, captures the numeric exit code, duration, and combined output, derives `status` from the exit code (`0` → `passed`, non-zero/timeout/error → `failed`), then writes the JSON result to `<repo-root>/.conduct/ci-parity-result-<plan-id>.json` by calling `_write_ci_parity_result(path, payload_text)`. The report is one fenced ` ```json ` block with these keys: `role` (`"ci-parity"`), `schema_version`, `plan_id`, `request_written_at_unix`, `status` (`"passed"` or `"failed"`) and `command_run`. `schema_version` is `1`. Copy `plan_id` and `request_written_at_unix` from the request, and its `ci_cmd` as `command_run`. An LLM worker may summarize already-captured output, but it must not be the authority for pass/fail. The write adapter validates the target as a direct child of `.conduct/`, then delegates to `_atomic_write_result_file`, which uses `mkstemp`, `fsync`, and `os.replace`. `_safe_write_text` is reserved for state-file writes and skips the adapter's `.conduct/` containment check.

### Five-Sub-Case Resume Preflight

Use Suggested Conduct Commands in `SKILL.md` for every handback command. Before a handback, Read Step 9b in `references/phase-loop.md` for the summary and the state it saves.

When state is `awaiting_ci_parity`, conduct checks for unfinished phases before consuming or skipping the gate. If a phase is unfinished, `--resume` withdraws the old request and runs the remaining phases. The gate runs again for the resulting HEAD unless `--skip-ci-parity` was passed. Skipping with unfinished phases requires `--resume`. Entering a phase also withdraws any request left by an earlier gate, including after a schema error or a missing-result stop.

When the plan requires App Check, reconcile CI debt before dispatch, even if the app already passed. Keep an outstanding request for the current HEAD and command while all phases are done. Retry a failed or invalid result, or a request for older code or a different command. Reuse a matched passing result only when HEAD and command still match and all phases are done. Keep the debt and command override in `app_check.ci_parity_owed` before withdrawing the request. Clear it when CI reports a new result or the gate is skipped. Skipped and absent gates carry no debt.

When all phases are done, resume checks the result file:

1. Present, regular non-symlink file, valid, `plan_id` matches, `request_written_at_unix` matches, and `command_run` matches the requested `ci_cmd`: consume via `_consume_ci_parity_result`. Route a pass through `_finish_or_hold` and a failure to `ci_failed`. Move the file to `ci-parity-result-<plan-id>.consumed-<unix>.json`.
2. Present but mismatched `plan_id`, `request_written_at_unix`, or `command_run`: ignore it, reset `ci_parity_missing_resume_count`, and re-emit `awaiting_ci_parity` with the same request.
3. Present but unreadable, symlink/non-regular, over the size cap, malformed, or schema-invalid (including a report the JSON parser rejects, such as one with an integer past Python's digit limit or nesting past the recursion limit, a report holding NaN, an infinite number such as `1e309` or a lone surrogate, which the state file cannot store, or one larger than 64 KiB as indented state JSON, which would push the state file past the loader's 1 MiB read cap): set `schema_error` with blocker `ci-parity result file malformed/unreadable at <path>` and preserve the file.
4. Active file absent but a matching `.consumed-<unix>.json` has the same `plan_id`, `request_written_at_unix`, and `command_run`: recover by calling `_consume_ci_parity_result` on the consumed file and skip the move.
5. Active file absent and no matching consumed file exists: increment `ci_parity_missing_resume_count`; after 3 consecutive absent observations, block with `ci-parity result file missing after 3 resume attempts; pass --skip-ci-parity to abandon gate`.

Staleness depends only on the echoed request fields. Filesystem mtime is ignored. The missing counter resets to 0 on any non-absent outcome: consume, stale-ignore, malformed, or consumed-file recovery. An invocation against `awaiting_ci_parity` with neither `--resume` nor `--skip-ci-parity` hard-fails with `state shows awaiting_ci_parity; use --resume to consume the ci-parity result or --skip-ci-parity to abandon the gate`.

### Test/Production Parity

Tests may inject `opts.ci_parity_spawn`, which returns CI-parity JSON synchronously. Production uses the result-file handoff from direct main-runtime command execution. Both paths parse `schema.parse_report(..., "ci-parity")`, validate the report against the conductor request, and call `_consume_ci_parity_result`, so the state mutation path is shared.
