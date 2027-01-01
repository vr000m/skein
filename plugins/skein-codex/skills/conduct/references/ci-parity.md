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

From the repository root, supply the shell-quoted plan path. The command loads the live request from the plan's state file and prints the result path. For long CI, run this command in a background terminal job. Wait for it to finish, then resume conduct.

```bash
: "${SKILL_DIR:?set SKILL_DIR to the conduct skill directory}"
PLAN_PATH='<plan path>'
python3 -P -c '
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from conduct.conductor import ConductOptions, load_ci_parity_request, run_ci_parity

opts = ConductOptions(plan_path=Path(sys.argv[2]), repo_root=Path.cwd(), spawn=lambda _: "")
try:
    result_path = run_ci_parity(load_ci_parity_request(opts))
except (OSError, RuntimeError, ValueError) as exc:
    sys.exit(str(exc))
print(result_path)
' "$(dirname "$SKILL_DIR")" "$PLAN_PATH"
```

Do not set `PYTHONPATH` for this command: the CI command inherits it, and conduct's modules have common names such as `schema` and `parser`.

`run_ci_parity(request, timeout=None)` has no time limit by default. Library callers can set a timeout in seconds. The runner compares `git rev-parse HEAD` with the requested `head_sha` before starting CI. On a mismatch, it exits nonzero with `HEAD does not match the CI parity request; run conduct with --resume to request CI for the current commit` and writes no report. It checks HEAD again after CI and exits nonzero with `HEAD changed during CI parity; no result was written` if it moved. Otherwise the runner writes the result through `_write_ci_parity_result` and returns the path. The fenced JSON report carries `head_sha` observed by the runner, plus `role` (`"ci-parity"`), `schema_version` (1), `plan_id`, `request_written_at_unix`, `command_run`, and `status` from the command exit (zero means passed). An LLM worker may summarize captured output. The command exit determines pass or fail.

CI runs in the live checkout, so uncommitted changes are tested under the commit's name. Commit or stash those changes before running CI.

### Five-Sub-Case Resume Preflight

Use Suggested Conduct Commands in `SKILL.md` for every handback command. Before a handback, Read Step 9b in `references/phase-loop.md` for the summary and the state it saves.

When state is `awaiting_ci_parity`, conduct checks for unfinished phases before consuming or skipping the gate. If a phase is unfinished, `--resume` withdraws the old request and runs the remaining phases. The gate runs again for the resulting HEAD unless `--skip-ci-parity` was passed. Skipping with unfinished phases requires `--resume`. Entering a phase also withdraws any request left by an earlier gate, including after a schema error or a missing-result stop.

Reconcile CI debt before dispatch, even if the app already passed or the plan has since turned off App Check. When App Check is required or CI is owed, keep a current outstanding request while all phases are done. Withdraw a request for older code or a different command. The next dispatch, subject to the phase cap, creates a request for the current HEAD and the command owed. Retry a failed or invalid result. Record the command override or null in top-level `ci_parity_owed`. Only an accepted pass for HEAD or an explicit skip clears debt.

Without a required App Check, record the debt only when no CI command was found, and when a `--resume` without `--skip-ci-parity` has a phase to run while the CI request has no pass. When every phase is done and the run stopped with a request that has no pass (no result after three resumes, a malformed result, or a phase cap after a failure), a plain `--resume` waits for the same request again. For a failed gate or another `--ci-cmd` it owes a new one. A result for that request that arrived late still counts. A malformed file is renamed to `ci-parity-result-<plan-id>.malformed-<unix-ns>.json` first. A gate that is already owed always gets a new request instead, and CI runs again.

When all phases are done, a non-skip resume checks HEAD before reading any active or consumed report. When the plan has no required App Check and no CI debt, it refreshes a stale request in place with the current `head_sha`, a different `request_written_at_unix`, a zero missing counter and no blocker. It then hands back `awaiting_ci_parity` with `dispatch_ci_parity`. An explicit retry from a saved CI error or a missing-result stop also requests CI for the current HEAD.

When HEAD matches the request, resume checks the result file:

1. Present, regular non-symlink file, valid, `plan_id` matches, `request_written_at_unix` matches, and `command_run` matches the requested `ci_cmd`. The observed `head_sha` must match the request. A report may omit it only when the plan requires no App Check and has no CI debt: consume via `_consume_ci_parity_result`. Route a pass through `_finish_or_hold` and a failure to `ci_failed`. Move the file to `ci-parity-result-<plan-id>.consumed-<unix>.json`.
2. Present but mismatched `plan_id`, `request_written_at_unix`, `command_run`, or `head_sha`, or missing a required `head_sha`: ignore it, name the field in the summary, reset `ci_parity_missing_resume_count`, and re-emit `awaiting_ci_parity` with the same request.
3. Present but unreadable, symlink/non-regular, over the size cap, malformed, or schema-invalid (including a report the JSON parser rejects, such as one with an integer past Python's digit limit or nesting past the recursion limit, a report holding NaN, an infinite number such as `1e309` or a lone surrogate, which the state file cannot store, or one larger than 64 KiB as indented state JSON, which would push the state file past the loader's 1 MiB read cap): set `schema_error` with blocker `ci-parity result file malformed/unreadable at <path>` and preserve the file.
4. Active file absent but a `.consumed-<unix>.json` satisfies the same binding checks: recover by calling `_consume_ci_parity_result` on the consumed file and skip the move.
5. Active file absent and no matching consumed file exists: increment `ci_parity_missing_resume_count`; after 3 consecutive absent observations, block with `ci-parity result file missing after 3 resume attempts; pass --skip-ci-parity to abandon gate`.

Staleness depends on the request fields and the runner’s observed HEAD. Filesystem mtime is ignored. The missing counter resets to 0 on any non-absent outcome: consume, stale-ignore, malformed, or consumed-file recovery. After the plan and saved state checks, an invocation against `awaiting_ci_parity` with neither `--resume` nor `--skip-ci-parity` hard-fails with `state shows awaiting_ci_parity; use --resume to consume the ci-parity result or --skip-ci-parity to abandon the gate` and leaves the state file unchanged.

### Test/Production Parity

Tests may inject `opts.ci_parity_spawn`, which returns CI-parity JSON synchronously. Production uses the result-file handoff from direct main-runtime command execution. Both paths parse `schema.parse_report(..., "ci-parity")`, validate the report against the conductor request, and call `_consume_ci_parity_result`, so the state mutation path is shared.
