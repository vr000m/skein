"""In-process conductor implementation of the SKILL.md per-phase algorithm.

This module exists primarily as a deterministic test harness. Real /conduct
runs are driven by main Codex inlining the SKILL.md algorithm with
``spawn_agent`` / ``wait_agent`` as the worker-control
primitive — but that path is impossible to unit-test because real delegated
agents cost budget and produce non-deterministic output.

Here we factor the loop into a function with three injectable seams:

- ``spawn_fn(SpawnRequest) -> str`` — replaces delegated-agent orchestration.
  Receives a
  request describing what role to spawn and the rendered prompt context;
  returns the raw text the subagent would have printed (must end in a fenced
  ```json block per the schema in implementer-prompt.md / test-writer-prompt.md).
- ``test_runner_fn(cmd, timeout, cwd) -> TestResult`` — defaults to ``runner.run_tests``;
  tests can inject scripted results without spawning subprocesses.
- ``lint_check_fn() -> Optional[str]`` — defaults to no-op; tests inject a stub
  that returns a diagnostic string when a pre-existing lint failure is seeded.

The module is intentionally NOT a CLI. SKILL.md is the user-facing contract;
this is the algorithmic core that a human-readable algorithm description and a
LLM-driven harness both target.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Literal
from uuid import uuid4

from .ci_parity import detect_ci_entrypoint
from .fileutil import (
    InvalidPlanIdError,
    atomic_write_result_file,
    atomic_write_text,
    ensure_direct_child,
    open_regular_file,
    read_result_file,
    validate_plan_id,
)
from .lock import LockError, StateLock
from .marker import (
    MARKER_RE,
    _masked_hash,
    _split_around_marker,
    _unmasked_hash,
    last_marker_index,
)
from .parser import Phase, files_overlap, parse_app_check, parse_phases
from .progress import compute_staged_diff_stat, iteration_signature
from .repo_probes import (
    justfile_has_recipe,
    makefile_has_target,
    package_json_has_script,
    probe_timed_out,
)
from .runner import TestResult, run_tests
from .schema import SchemaError, parse_report

# Plan-id derivations in this module are intentionally different:
#   _state_path()                    digests rel(plan_path, repo_root) -> Codex state filename
#   _compute_cross_runtime_plan_id() digests abs(plan_path)           -> cross-runtime handoff id
#
# DO NOT use _state_path's digest for cross-runtime handoffs.
# DO NOT use _compute_cross_runtime_plan_id for state-file naming.

_UNKNOWN_SCHEMA_VERSION_WARNED = False
_MAX_LEGACY_STATE_BYTES = 1 * 1024 * 1024


# ---------------------------------------------------------------------------
# Public types
# ---------------------------------------------------------------------------


@dataclass
class SpawnRequest:
    """Everything the spawn seam needs to produce a subagent reply.

    Mirrors the placeholders enumerated in the prompt templates, plus a couple
    of fields a stub harness needs for scripted dispatch (role, iteration).
    """

    role: str  # 'implementer' | 'test-writer' | 'reviewer'
    plan_path: str
    phase_position: int
    phase_label: str
    phase_title: str
    iteration: int
    base_sha: str
    prior_diff: str = ""
    test_failures: str = ""
    diff: str = ""  # reviewer only


@dataclass
class CIParitySpawnRequest:
    """Payload for the CI-parity worker dispatch seam."""

    plan_path: str
    base_sha: str
    head_sha: str
    ci_entrypoint_kind: str
    ci_cmd: str
    repo_root: str
    plan_id: str
    request_written_at_unix: float


SpawnFn = Callable[[SpawnRequest], str]
TestRunnerFn = Callable[[str, float, Path], TestResult]
LintCheckFn = Callable[[], str | None]
HandbackFn = Callable[[dict], None]
CIParitySpawnFn = Callable[[CIParitySpawnRequest], str]
TestsStatus = Literal["passed", "skipped"]


@dataclass
class ConductOptions:
    plan_path: Path
    repo_root: Path
    spawn: SpawnFn
    test_runner: TestRunnerFn = run_tests
    # If None, run_preflight runs ``default_lint_check(repo_root)`` — which
    # probes for pre-commit / make lint / npm run lint / ruff per SKILL.md
    # Step 3. Tests inject a stub to bypass real subprocess work.
    lint_check: LintCheckFn | None = None
    test_cmd_override: str | None = None
    test_timeout: float = 300.0
    max_iterations: int = 3
    max_iterations_ceiling: int = 8
    stall_threshold: int = 2
    no_progress_detection: bool = False
    autonomous: bool = False
    # Autonomous mode safety cap. None resolves at conduct() entry to
    # len(parsed_phases) + 1 because the parsed phase count is unavailable when
    # options are constructed.
    max_phases: int | None = None
    run_ci_parity: bool = False
    ci_cmd: str | None = None
    skip_ci_parity: bool = False
    # Test-only synchronous dispatch seam. Production orchestration leaves this
    # unset, reads ConductResult.request, runs the worker, then persists the
    # worker JSON through _write_ci_parity_result before resuming conduct.
    ci_parity_spawn: CIParitySpawnFn | None = None
    resume: bool = False
    on_handback: HandbackFn | None = None
    no_tests: bool = False


@dataclass
class ConductResult:
    status: str
    state: dict
    summary: str
    next_command: str | None = None
    diagnostic: str | None = None
    next_action: str | None = None
    request: dict | None = None


DELEGATION_UNAVAILABLE_MESSAGE = (
    "Delegated subagents unavailable in this Codex runtime; the conduct skill requires "
    "spawn_agent and wait_agent support."
)


class UnsafeConductPathError(RuntimeError):
    pass


STATE_SCHEMA_VERSION = 3
# Match the gauntlet ledger's 15-digit bound so jq and bash read it exactly.
_MAX_SCHEMA_VERSION = 10**15 - 1
PERSISTED_STATUSES = frozenset(
    {
        "awaiting_ci_parity",
        "awaiting_user",
        "blocked",
        "ci_failed",
        "complete",
        "paused",
        "running",
        "schema_error",
    }
)
RESULT_ONLY_STATUSES = frozenset({"aborted", "preflight_fail"})
STATE_FIELDS = frozenset(
    {
        "app_check",
        "autonomous",
        "base_sha",
        "blocker",
        "ci_parity_dispatched",
        "ci_parity_missing_resume_count",
        "ci_parity_request",
        "ci_parity_request_written_at",
        "ci_parity_result",
        "ci_parity_skipped",
        "ci_parity_owed",
        "completed_phases",
        "completed_phases[].reviewer_findings",
        "current_phase_title",
        "iteration_count",
        "last_summary",
        "last_updated",
        "paused_stash_rev",
        "phase_index",
        "plan_content_hash",
        "plan_id",
        "plan_path",
        "resume_base_sha",
        "schema_version",
        "stall_count",
        "stall_signatures",
        "state_author",
        "status",
    }
)


def _validate_options(opts: ConductOptions) -> None:
    if not opts.no_progress_detection and opts.stall_threshold >= opts.max_iterations:
        print(
            f"conduct: stall_threshold={opts.stall_threshold} is "
            f">= max_iterations={opts.max_iterations}; legacy cap will always fire first.",
            file=sys.stderr,
        )


def _check_iteration_bound(
    state: dict,
    opts: ConductOptions,
    signature: str,
) -> ConductResult | None:
    """Single source of truth for iteration_count increments and stall bounds."""
    state["iteration_count"] = state.get("iteration_count", 0) + 1

    history = list(state.get("stall_signatures") or [])
    previous = history[-1] if history else None
    history.append(signature)
    state["stall_signatures"] = history[-2:]
    if previous is not None and signature == previous:
        state["stall_count"] = state.get("stall_count", 0) + 1
    else:
        state["stall_count"] = 0

    if not opts.no_progress_detection and state["stall_count"] >= opts.stall_threshold:
        state["status"] = "blocked"
        state["blocker"] = "stall_threshold exceeded"
        return ConductResult(status="blocked", state=state, summary=state["blocker"])

    if state["iteration_count"] > opts.max_iterations_ceiling:
        state["status"] = "blocked"
        state["blocker"] = "max_iterations_ceiling exceeded"
        return ConductResult(status="blocked", state=state, summary=state["blocker"])

    if state["iteration_count"] > opts.max_iterations:
        state["status"] = "blocked"
        state["blocker"] = "max_iterations exceeded (legacy)"
        return ConductResult(status="blocked", state=state, summary=state["blocker"])

    return None


def _extract_failing_tests_from_output(output: str) -> list[str]:
    found: set[str] = set()
    for line in output.splitlines():
        stripped = line.strip()
        if stripped.startswith("FAILED "):
            nodeid = stripped[len("FAILED ") :].strip().split(" ", 1)[0]
            if nodeid:
                found.add(nodeid)
    return sorted(found)


def _extract_failing_hook_ids(output: str) -> list[str]:
    found: set[str] = set()
    for line in output.splitlines():
        stripped = line.strip()
        if "Failed" not in stripped or "." not in stripped:
            continue
        dot = stripped.find(".")
        candidate = stripped[:dot].strip()
        if (
            candidate
            and " " not in candidate
            and "/" not in candidate
            and len(candidate) <= 64
        ):
            found.add(candidate)
    return sorted(found)


def delegation_unavailable_result(plan_path: str | Path) -> ConductResult:
    """Hard-stop result for runtimes that cannot delegate phase workers."""
    return ConductResult(
        status="preflight_fail",
        state={},
        summary="delegation unavailable",
        diagnostic=(
            f"{DELEGATION_UNAVAILABLE_MESSAGE}\n"
            f"Run this skill in a Codex session with agent delegation support: "
            f"{_conduct_command(plan_path)}"
        ),
    )


# ---------------------------------------------------------------------------
# Git helpers (cwd-scoped)
# ---------------------------------------------------------------------------


def _git(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        capture_output=True,
        text=True,
        check=check,
    )


def _head_sha(repo_root: Path) -> str:
    return _git(["rev-parse", "HEAD"], repo_root).stdout.strip()


def _staged_diff(repo_root: Path) -> str:
    return _git(["diff", "--cached"], repo_root).stdout


def _staged_paths(repo_root: Path) -> list[str]:
    output = _git(
        ["diff", "--cached", "--name-only", "--diff-filter=ACMR"], repo_root
    ).stdout
    return [line.strip() for line in output.splitlines() if line.strip()]


def _tracked_modified_paths(repo_root: Path) -> list[str]:
    output = _git(["diff", "--name-only"], repo_root, check=False).stdout
    return [line.strip() for line in output.splitlines() if line.strip()]


def _reset_index(repo_root: Path) -> None:
    _git(["reset"], repo_root)


_REDACTION_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"(?im)\b(authorization\s*:\s*bearer)\s+\S+"),
        r"\1 [REDACTED]",
    ),
    (
        re.compile(r"(?im)\b(api[_-]?key|token|secret|password)\b\s*[:=]\s*\S+"),
        r"\1=[REDACTED]",
    ),
)


def _summarize_failure_output(
    output: str, *, max_chars: int = 1200, max_lines: int = 20
) -> str:
    redacted = output
    for pattern, replacement in _REDACTION_PATTERNS:
        redacted = pattern.sub(replacement, redacted)
    lines = redacted.splitlines()
    if len(lines) > max_lines:
        redacted = "\n".join(["[...]", *lines[-max_lines:]])
    redacted = redacted.strip()
    if len(redacted) > max_chars:
        redacted = "[...]\n" + redacted[-max_chars:]
    return redacted or "(no output captured)"


def _diagnostic_tail(output: str, *, max_chars: int = 2000) -> str:
    return _summarize_failure_output(output, max_chars=max_chars, max_lines=40)


# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class PlanSnapshot:
    text: str
    plan_hash: str
    unmasked_hash: str
    app_check_required: bool


def _review_marker(text: str) -> tuple[str, str] | None:
    lines = text.splitlines()
    marker_index = last_marker_index(lines)
    if marker_index is None:
        return None
    marker = MARKER_RE.match(lines[marker_index])
    assert marker is not None
    return marker.group(1), marker.group(2)


def _preflight_plan(
    opts: ConductOptions,
    state: dict,
    *,
    legacy_skip: bool = False,
) -> PlanSnapshot | ConductResult:
    def refuse(summary: str) -> ConductResult:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary=summary,
            diagnostic=f"Run: /review-plan {opts.plan_path}",
        )

    try:
        text = opts.plan_path.read_bytes().decode("utf-8")
    except FileNotFoundError:
        return refuse(f"plan not found: {opts.plan_path}")
    required = parse_app_check(text) == "required"
    plan_hash = _masked_hash(text)
    unmasked_hash = _unmasked_hash(text)
    if legacy_skip and not required:
        return _check_preflight_health(
            replace(opts, lint_check=None),
            PlanSnapshot(text, plan_hash, unmasked_hash, required),
        )

    marker = _review_marker(text)
    if marker is None:
        return refuse("no review marker")
    old_iso, old_sha = marker
    if old_sha not in (plan_hash, unmasked_hash):
        if not opts.resume or (
            isinstance(state.get("app_check"), dict) and not required
        ):
            return refuse("stale review marker")
        if not _plan_matches_snapshot(opts.plan_path, text):
            return refuse("plan changed during preflight")
        above, below = _split_around_marker(text)
        iso = datetime.now(UTC).date().isoformat()
        new_marker = f"<!-- reviewed: {iso} @ {plan_hash} -->"
        text = f"{above}{new_marker}\n"
        if below:
            text += "\n" + below.lstrip("\n").removesuffix("\n") + "\n"
        if _masked_hash(text) != plan_hash:
            return refuse("plan changed during preflight")
        opts.plan_path.write_bytes(text.encode("utf-8"))
        print(
            "conduct: review marker auto-refreshed on resume "
            f"(was {old_iso} @ {old_sha[:12]}, now @ {plan_hash[:12]})",
            file=sys.stderr,
        )

    return _check_preflight_health(
        opts, PlanSnapshot(text, plan_hash, unmasked_hash, required)
    )


def _plan_matches_snapshot(plan_path: Path, text: str) -> bool:
    try:
        return plan_path.read_bytes() == text.encode("utf-8")
    except FileNotFoundError:
        return False


def _check_preflight_health(
    opts: ConductOptions, snapshot: PlanSnapshot
) -> PlanSnapshot | ConductResult:
    lint_diag = opts.lint_check() if opts.lint_check is not None else None
    if not _plan_matches_snapshot(opts.plan_path, snapshot.text):
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="plan changed during preflight",
        )
    if lint_diag:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="pre-existing lint failure",
            diagnostic=(
                "Tree has pre-existing lint/hook failures; fix them before running this skill\n"
                + _diagnostic_tail(lint_diag)
            ),
        )
    return snapshot


def run_preflight(opts: ConductOptions) -> ConductResult | None:
    """Take the state lock and return None on success or a preflight failure."""
    sp = _state_path(opts)
    try:
        lock = _state_lock(opts)
    except UnsafeConductPathError:
        return _conduct_path_result("preflight_fail", "unsafe conduct state path", sp)
    try:
        with lock:
            state = (
                json.loads(_safe_read_state_text(sp))
                if opts.resume and sp.exists()
                else {}
            )
            result = _preflight_plan(opts, state)
            return result if isinstance(result, ConductResult) else None
    except LockError as exc:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="conduct state is locked",
            diagnostic=str(exc),
        )


# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------


def _state_path(opts: ConductOptions) -> Path:
    try:
        rel_plan = (
            opts.plan_path.resolve().relative_to(opts.repo_root.resolve()).as_posix()
        )
    except ValueError:
        rel_plan = opts.plan_path.resolve().as_posix()
    digest = hashlib.sha1(rel_plan.encode("utf-8")).hexdigest()[:12]
    return (
        opts.repo_root / ".conduct" / f"state-codex-{opts.plan_path.stem}-{digest}.json"
    )


def _legacy_state_paths(opts: ConductOptions) -> list[Path]:
    try:
        rel_plan = (
            opts.plan_path.resolve().relative_to(opts.repo_root.resolve()).as_posix()
        )
    except ValueError:
        rel_plan = opts.plan_path.resolve().as_posix()
    digest = hashlib.sha1(rel_plan.encode("utf-8")).hexdigest()[:12]
    return [
        opts.repo_root / ".conduct" / f"state-{opts.plan_path.stem}-{digest}.json",
        opts.repo_root / ".conduct" / f"state-{opts.plan_path.stem}.json",
    ]


def _safe_read_legacy_state(path: Path) -> bytes | None:
    try:
        fd = open_regular_file(path)
        try:
            st = os.fstat(fd)
            if st.st_size > _MAX_LEGACY_STATE_BYTES:
                return None
            return os.read(fd, _MAX_LEGACY_STATE_BYTES)
        finally:
            os.close(fd)
    except OSError:
        return None


def _compute_cross_runtime_plan_id(plan_path: Path) -> str:
    return hashlib.sha1(plan_path.resolve().as_posix().encode("utf-8")).hexdigest()[:12]


def _maybe_warn_unknown_schema_version(version: int) -> None:
    global _UNKNOWN_SCHEMA_VERSION_WARNED
    if _UNKNOWN_SCHEMA_VERSION_WARNED:
        return
    _UNKNOWN_SCHEMA_VERSION_WARNED = True
    print(
        f"state file written by newer schema_version={version}; reading known fields only",
        file=sys.stderr,
    )


def _ensure_safe_conduct_dir(repo_root: Path) -> Path:
    conduct_dir = repo_root / ".conduct"
    if conduct_dir.exists() or conduct_dir.is_symlink():
        if conduct_dir.is_symlink() or not conduct_dir.is_dir():
            raise UnsafeConductPathError(f"unsafe conduct dir: {conduct_dir}")
        return conduct_dir
    conduct_dir.mkdir(parents=True, exist_ok=True)
    if conduct_dir.is_symlink() or not conduct_dir.is_dir():
        raise UnsafeConductPathError(f"unsafe conduct dir: {conduct_dir}")
    return conduct_dir


def _ensure_safe_fs_path(path: Path, *, expect_dir: bool | None = None) -> None:
    try:
        path.lstat()
    except FileNotFoundError:
        return
    if path.is_symlink():
        raise UnsafeConductPathError(f"unsafe conduct path: {path}")
    if expect_dir is True and not path.is_dir():
        raise UnsafeConductPathError(f"expected directory at conduct path: {path}")
    if expect_dir is False and path.is_dir():
        raise UnsafeConductPathError(f"expected file at conduct path: {path}")


def _safe_write_text(path: Path, text: str) -> None:
    """Replace the state file at ``path`` with ``text`` through
    ``atomic_write_text``, so a failed save raises and leaves the previous
    file whole. Refuses a symlink, directory, FIFO or device at ``path``:
    the replace would otherwise swap it for a regular file."""
    _ensure_safe_fs_path(path, expect_dir=False)
    try:
        st = path.lstat()
    except FileNotFoundError:
        pass
    else:
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"not a regular file: {path}")
    atomic_write_text(path, text)


def _safe_read_state_text(path: Path) -> str:
    """Read the main state file through ``open_regular_file``, capped at
    ``_MAX_LEGACY_STATE_BYTES``. Defence-in-depth against a symlink swapped in
    between the pre-lock ``_ensure_safe_fs_path`` check and the read: even
    though the state-lock window narrows the race, a TOCTOU swap inside it
    would otherwise let an attacker redirect the read to an arbitrary file.
    The pre-lock check passes a FIFO, which must not hang the read either.
    Raises ``RuntimeError`` on a non-regular file, OS failure or size cap; the
    caller is expected to surface the error rather than fall through to
    ``json.loads`` on bytes from an unrelated file."""
    try:
        fd = open_regular_file(path)
    except OSError as exc:
        raise RuntimeError(f"refusing to read state file at {path}: {exc}") from exc
    try:
        st = os.fstat(fd)
        if st.st_size > _MAX_LEGACY_STATE_BYTES:
            raise RuntimeError(
                f"state file at {path} exceeds {_MAX_LEGACY_STATE_BYTES}-byte cap"
            )
        return os.read(fd, _MAX_LEGACY_STATE_BYTES).decode("utf-8")
    finally:
        os.close(fd)


def _conduct_path_result(status: str, summary: str, path: Path) -> ConductResult:
    return ConductResult(
        status=status,
        state={},
        summary=summary,
        diagnostic=f"Unsafe .conduct filesystem path: {path}",
    )


def _validate_state_shape(state: dict) -> dict:
    if type(state.get("schema_version", 1)) is not int:
        raise UnsafeConductPathError(
            "invalid conduct state: schema_version must be an int"
        )
    if not isinstance(state.get("completed_phases"), list):
        raise UnsafeConductPathError(
            "invalid conduct state: completed_phases must be a list"
        )
    if (
        "paused_stash_rev" in state
        and state["paused_stash_rev"] is not None
        and not isinstance(state["paused_stash_rev"], str)
    ):
        raise UnsafeConductPathError(
            "invalid conduct state: paused_stash_rev must be a string"
        )
    if type(state.get("phase_index")) is not int:
        raise UnsafeConductPathError(
            "invalid conduct state: phase_index must be an int"
        )
    return state


def _normalize_loaded_state(state: dict) -> dict:
    normalized = dict(state)
    normalized.setdefault("schema_version", 1)
    normalized.setdefault("phase_index", len(normalized.get("completed_phases") or []))
    normalized.setdefault("current_phase_title", "")
    normalized.setdefault("completed_phases", [])
    normalized.setdefault("last_summary", "")
    normalized.setdefault("iteration_count", 0)
    normalized.setdefault("status", "running")
    normalized.setdefault("blocker", None)
    normalized.setdefault("paused_stash_rev", None)
    normalized.setdefault("stall_signatures", [])
    normalized.setdefault("stall_count", 0)
    normalized.setdefault("autonomous", False)
    normalized.setdefault("state_author", "codex")
    normalized.setdefault("plan_id", "")
    normalized.setdefault("ci_parity_request", None)
    normalized.setdefault("ci_parity_request_written_at", None)
    normalized.setdefault("ci_parity_result", None)
    normalized.setdefault("ci_parity_dispatched", False)
    normalized.setdefault("ci_parity_missing_resume_count", 0)
    return _validate_state_shape(normalized)


def _migrate_loaded_state(state: dict) -> dict:
    incompat_marker = state.get("incompatible_with_pre_vN")
    if incompat_marker is True or (
        type(incompat_marker) is int and incompat_marker > 0
    ):
        raise UnsafeConductPathError(
            "state file requires a newer conduct loader "
            f"(incompatible_with_pre_vN={incompat_marker!r}); "
            "upgrade /conduct or remove the state file to start fresh"
        )
    version = state.get("schema_version", 1)
    if type(version) is not int:
        raise UnsafeConductPathError(
            "invalid conduct state: schema_version must be an int"
        )
    if 1 <= version <= _MAX_SCHEMA_VERSION and version not in (
        1,
        2,
        STATE_SCHEMA_VERSION,
    ):
        _maybe_warn_unknown_schema_version(version)
    migrated = dict(state)
    if version < 1:
        migrated["schema_version"] = 1
    return migrated


def _init_state(opts: ConductOptions, plan_hash: str) -> dict:
    return {
        "schema_version": STATE_SCHEMA_VERSION,
        "plan_path": str(opts.plan_path),
        "plan_content_hash": plan_hash,
        "base_sha": _head_sha(opts.repo_root),
        "phase_index": 0,
        "current_phase_title": "",
        "completed_phases": [],
        "last_summary": "",
        "iteration_count": 0,
        "status": "running",
        "blocker": None,
        "paused_stash_rev": None,
        "stall_signatures": [],
        "stall_count": 0,
        "autonomous": opts.autonomous,
        "plan_id": _compute_cross_runtime_plan_id(opts.plan_path),
        "state_author": "codex",
        "ci_parity_request": None,
        "ci_parity_request_written_at": None,
        "ci_parity_result": None,
        "ci_parity_dispatched": False,
        "ci_parity_missing_resume_count": 0,
    }


def _resolve_recorded_plan(recorded: str) -> Path:
    """Resolve a ``plan_path`` read from a state file, raising ``OSError``,
    ``RuntimeError`` or ``ValueError`` when it cannot.

    Strict, because from Python 3.13 non-strict resolution returns a path
    for a symlink loop instead of raising. Only a missing component falls
    back to non-strict resolution: a path that does not exist names no
    existing plan."""
    path = Path(recorded)
    try:
        return path.resolve(strict=True)
    except FileNotFoundError:
        return path.resolve()


def _bootstrap_from_legacy_state(opts: ConductOptions, plan_hash: str) -> dict | None:
    for legacy_path in _legacy_state_paths(opts):
        raw = _safe_read_legacy_state(legacy_path)
        if raw is None:
            continue
        try:
            parsed = json.loads(raw.decode("utf-8"))
            if not isinstance(parsed, dict):
                continue
            legacy = _normalize_loaded_state(_migrate_loaded_state(parsed))
        except (UnicodeDecodeError, ValueError, RuntimeError, UnsafeConductPathError):
            continue
        plan_path = legacy.get("plan_path")
        if isinstance(plan_path, str):
            try:
                if _resolve_recorded_plan(plan_path) != opts.plan_path.resolve():
                    continue
            except (ValueError, OSError, RuntimeError):
                continue
        state = _init_state(opts, plan_hash)
        base = legacy.get("base_sha")
        if isinstance(base, str) and base and base != state["base_sha"]:
            state["resume_base_sha"] = state["base_sha"]
            state["base_sha"] = base
        state["last_summary"] = (
            f"Bootstrapped Codex runtime state from legacy shared state {legacy_path.name}; "
            "phase progress intentionally reset for Codex mirror ownership."
        )
        return state
    return None


def _load_or_init_state(opts: ConductOptions, plan_hash: str) -> tuple[dict, bool]:
    sp = _state_path(opts)
    if sp.exists():
        state = _normalize_loaded_state(
            _migrate_loaded_state(json.loads(_safe_read_state_text(sp)))
        )
        if not state.get("plan_id"):
            state["plan_id"] = _compute_cross_runtime_plan_id(opts.plan_path)
        state["state_author"] = "codex"
        state["autonomous"] = opts.autonomous or bool(state.get("autonomous"))
        return state, True
    legacy = _bootstrap_from_legacy_state(opts, plan_hash)
    if legacy is not None:
        return legacy, False
    return _init_state(opts, plan_hash), False


def _state_matches_plan(
    state: dict, opts: ConductOptions, plan_hash: str, unmasked_hash: str
) -> bool:
    return _state_path_matches_plan(state, opts) and state.get("plan_content_hash") in (
        plan_hash,
        unmasked_hash,
    )


def _state_path_matches_plan(state: dict, opts: ConductOptions) -> bool:
    plan_path = state.get("plan_path")
    if not isinstance(plan_path, str):
        return False
    try:
        return _resolve_recorded_plan(plan_path) == opts.plan_path.resolve()
    except (ValueError, OSError, RuntimeError):
        return False


def _phase_window(state: dict, phases: list[Phase]) -> tuple[list[Phase], str | None]:
    """Return the phases conduct walks, indexed by the completed-phase count,
    or an error when the recorded ``completed_phases`` no longer fit the plan.

    A phase is done when it is recorded or Progress marks it complete. The
    recorded entries must match, in order, by label and title, the parsed
    phases with only Progress-complete phases between them. The window is the
    matched phases, then every later phase Progress does not mark complete,
    so its entry at the completed count is the first unfinished phase in
    plan order.

    Label and title can repeat: ``title`` drops a heading's trailing
    parenthetical, so ``Verify (API)`` and ``Verify (CLI)`` share one. An
    entry binds one of the same-named phases it reaches by skipping only
    Progress-complete phases: the one at its recorded ``index`` (rebound on
    every run) when that is among them, else the first. Binding the first
    alone would give a phase conduct finished to a Progress-ticked twin
    before it and run the finished phase again. An ``index`` an accepted plan
    edit made stale cannot be told from a fresh one, so it falls back to the
    first."""
    completed = state.get("completed_phases") or []
    matched: list[Phase] = []
    position = 0
    for idx, entry in enumerate(completed):
        if not isinstance(entry, dict):
            return [], f"completed phase entry {idx + 1} is not an object"
        recorded = f"Phase {entry.get('label')}: {entry.get('title')}"
        candidates: list[Phase] = []
        blocking: Phase | None = None
        for phase in phases[position:]:
            if entry.get("label") == phase.label and entry.get("title") == phase.title:
                candidates.append(phase)
            if not phase.is_complete:
                blocking = phase
                break
        if not candidates:
            if blocking is not None:
                return [], (
                    "completed phase prefix no longer matches reviewed plan at "
                    f"position {blocking.position + 1}: state has {recorded}; "
                    f"plan has Phase {blocking.label}: {blocking.title}"
                )
            return [], (
                f"completed phase entry {idx + 1} ({recorded}) matches no "
                f"parsed phase after position {len(phases)}"
            )
        index = entry.get("index")
        chosen = next(
            (p for p in candidates if type(index) is int and p.position == index),
            candidates[0],
        )
        matched.append(chosen)
        position = chosen.position + 1
    rest = [p for p in phases[position:] if not p.is_complete]
    return [*matched, *rest], None


def _rebind_completed_positions(state: dict, window: list[Phase]) -> None:
    """Set each recorded entry's ``index`` to the document position of the
    phase ``_phase_window`` matched it to. An accepted plan edit before a
    recorded phase moves it, and ``record_completed_phase`` replaces the
    entry at the same ``index`` and ``label``, so a stale ``index`` would let
    the next phase overwrite a finished one."""
    for entry, phase in zip(state.get("completed_phases") or [], window):
        entry["index"] = phase.position


_GATE_PENDING_STATUSES = ("awaiting_ci_parity", "ci_failed")


def _phase_prefix_mismatch_result(
    opts: ConductOptions, state: dict, detail: str, *, app_check_required: bool
) -> ConductResult:
    """Block on a completed-phase prefix the plan no longer fits.

    State with a pending ci-parity gate is not saved: overwriting its status
    would let a resume after the prefix is restored end ``complete`` without
    the requested or failed gate running again."""
    blocker = "completed phase prefix no longer matches reviewed plan"
    if state.get("status") not in _GATE_PENDING_STATUSES:
        if (
            app_check_required
            and (opts.run_ci_parity or opts.autonomous)
            and not opts.skip_ci_parity
        ):
            _record_ci_parity_debt(opts, state)
        state["status"] = "blocked"
        state["blocker"] = blocker
        _persist_state(opts, state)
    return ConductResult(
        status="blocked",
        state=state,
        summary=blocker,
        diagnostic=(
            f"{detail}\n"
            "A reviewed structural edit changed phases that were already marked "
            "complete. Abort and restart, or restore the "
            "completed phase prefix before resuming.\n"
            f"Run: {_conduct_command(opts.plan_path, '--abort-run')}"
        ),
    )


def _resume_required_result(opts: ConductOptions, state: dict) -> ConductResult:
    completed = len(state.get("completed_phases") or [])
    summary = (
        f"Existing conduct state found for {opts.plan_path}\n"
        f"  Status: {state.get('status', 'unknown')}\n"
        f"  Completed phases: {completed}"
    )
    if state.get("last_summary"):
        summary = f"{summary}\n{state['last_summary'].rstrip()}"
    return ConductResult(
        status="awaiting_user",
        state=state,
        summary=summary,
        next_command=f"Run: {_resume_command(opts)}",
        diagnostic=f"Run: {_conduct_command(opts.plan_path, '--abort-run')}",
    )


def _state_mismatch_result(
    opts: ConductOptions, state: dict, current_plan_hash: str
) -> ConductResult:
    return ConductResult(
        status="preflight_fail",
        state=state,
        summary="state does not match current reviewed plan",
        diagnostic=(
            "Existing conduct state does not belong to the current reviewed plan.\n"
            f"Stored plan_path: {state.get('plan_path', '<missing>')}\n"
            f"Stored plan_content_hash: {state.get('plan_content_hash', '<missing>')}\n"
            f"Current plan_path: {opts.plan_path}\n"
            f"Current plan_content_hash: {current_plan_hash}\n"
            f"Run: {_conduct_command(opts.plan_path, '--abort-run')}"
        ),
    )


def _schema_version_to_stamp(stored: object) -> int:
    """Keep a newer version within the ledger integer bound."""
    if type(stored) is int and STATE_SCHEMA_VERSION < stored <= _MAX_SCHEMA_VERSION:
        return stored
    return STATE_SCHEMA_VERSION


def _persist_state(opts: ConductOptions, state: dict) -> None:
    sp = _state_path(opts)
    _ensure_safe_conduct_dir(opts.repo_root)
    state["schema_version"] = _schema_version_to_stamp(state.get("schema_version"))
    state["last_updated"] = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    text = _state_text_within_read_cap(state)
    _safe_write_text(sp, text)


def _strict_json(value: object, indent: int | None = None) -> str:
    """``value`` as strict JSON that every JSON reader accepts: no NaN or
    Infinity, and no lone surrogate, whose ``\\ud800`` escape jq rejects.
    Raises ``ValueError`` for any value it cannot encode."""
    try:
        text = json.dumps(value, indent=indent, allow_nan=False)
        json.dumps(value, ensure_ascii=False, allow_nan=False).encode("utf-8")
    except UnicodeEncodeError as exc:
        raise ValueError(f"not encodable as UTF-8 JSON: {exc.reason}") from exc
    except (ValueError, TypeError, RecursionError) as exc:
        raise ValueError(f"not encodable as strict JSON: {exc}") from exc
    return text


def _encoded_state(state: dict) -> str:
    try:
        return _strict_json(state, indent=2)
    except ValueError as exc:
        raise RuntimeError(f"conduct state {exc}; not saved") from exc


def _state_text_within_read_cap(state: dict) -> str:
    """Serialise ``state`` as strict JSON so the loader's size cap accepts it.

    Reviewer findings are advisory. A phase's findings that
    ``_strict_json`` refuses (only possible in a file loaded from disk,
    since the validator refuses them) are dropped (absent: no data
    recorded), and when the file would exceed ``_MAX_LEGACY_STATE_BYTES``
    they are dropped from every phase, rather than writing a file no resume
    can read. Raises
    ``RuntimeError`` without writing if the state still cannot be encoded or
    is still too large.
    """
    phases = state.get("completed_phases")
    phases = (
        [p for p in phases if isinstance(p, dict)] if isinstance(phases, list) else []
    )
    for phase in phases:
        try:
            _strict_json(phase.get("reviewer_findings"))
        except ValueError:
            del phase["reviewer_findings"]
    text = _encoded_state(state)
    if len(text.encode()) <= _MAX_LEGACY_STATE_BYTES:
        return text
    for phase in phases:
        phase.pop("reviewer_findings", None)
    text = _encoded_state(state)
    if len(text.encode()) > _MAX_LEGACY_STATE_BYTES:
        raise RuntimeError(
            f"conduct state exceeds the {_MAX_LEGACY_STATE_BYTES}-byte read cap; "
            "not saved"
        )
    return text


_MAX_FINDING_LABEL_CHARS = 40
_TABLE_CELL_BLANKED = re.compile(
    "[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]"
)


def render_reviewer_findings_table(state: dict) -> str:
    """Render one Markdown row per completed phase, or an empty string.

    Always encodable as UTF-8: ``json.loads`` keeps a lone surrogate escape
    from the reviewer's report, so each cell replaces one with U+FFFD.

    A finding's ``category`` and ``severity`` come from a reviewer that read
    an untrusted diff, so each renders at most
    ``_MAX_FINDING_LABEL_CHARS`` characters: longer text is cut and ends in
    an ellipsis. The cut is made before escaping, so it never splits an
    entity. Each C0 or C1 control character (ESC, BEL and the like) and each
    bidi mark, embedding, override or isolate (U+061C, U+200E, U+200F,
    U+202A to U+202E, U+2066 to U+2069) becomes a space, as in the gauntlet and Pi
    tables, so no cell carries a terminal escape sequence or reorders how a
    reader sees the row."""

    def cell(value: object, limit: int | None = None) -> str:
        if not isinstance(value, str):
            return "-"
        text = re.sub("[\ud800-\udfff]", "�", value)
        text = " ".join(_TABLE_CELL_BLANKED.sub(" ", text).split())
        if limit is not None and len(text) > limit:
            text = text[: limit - 1] + "…"
        return (
            re.sub(
                r"[\\|`*_[\]<>~&]",
                lambda match: f"&#{ord(match[0])};",
                text,
            )
            or "-"
        )

    def finding_cell(value: object) -> str:
        return cell(value, _MAX_FINDING_LABEL_CHARS)

    rows = []
    for phase in state.get("completed_phases") or []:
        if not isinstance(phase, dict):
            continue
        findings = phase.get("reviewer_findings")
        count = "-"
        labels = "-"
        if isinstance(findings, list):
            count = str(len(findings))
            labels = (
                ", ".join(
                    f"{finding_cell(finding.get('category'))} "
                    f"({finding_cell(finding.get('severity'))})"
                    if isinstance(finding, dict)
                    else "-"
                    for finding in findings
                )
                or "-"
            )
        rows.append(
            f"| {cell(phase.get('label'))} | {cell(phase.get('commit_sha'))} | "
            f"{count} | {labels} |"
        )

    if not rows:
        return ""
    return "\n".join(
        [
            "| Phase | commit_sha | Count | Findings |",
            "| --- | --- | --- | --- |",
            *rows,
        ]
    )


def _terminal_result(opts: ConductOptions, state: dict, summary: str) -> ConductResult:
    if state["status"] == "awaiting_user":
        pending = state["blocker"] == _APP_CHECK_PENDING
        return ConductResult(
            status=state["status"],
            state=state,
            summary=f"{summary}; {state['blocker']}",
            next_action="run_app_check" if pending else None,
            next_command=None if pending else f"Run: {_resume_command(opts)}",
        )
    table = render_reviewer_findings_table(state)
    if table:
        summary = f"{summary}\n\n{table}"
    return ConductResult(
        status="complete",
        state=state,
        summary=summary,
        next_command=(
            "Next: run /update-docs to sync the docs and offer decision-record promotion."
            if app_check_passed(state)
            else None
        ),
    )


_APP_CHECK_PREFIX = "app check "
_APP_CHECK_PASSED = "passed"
_APP_CHECK_PENDING = f"{_APP_CHECK_PREFIX}pending"


def app_check_passed(state: dict, *, head_sha: str | None = None) -> bool:
    record = state.get("app_check")
    return (
        isinstance(record, dict)
        and record.get("result") == _APP_CHECK_PASSED
        and (head_sha is None or record.get("head_sha") == head_sha)
    )


def app_check_is_open(state: dict) -> bool:
    return isinstance(state.get("app_check"), dict) and not app_check_passed(state)


def _load_app_check_attempt(opts: ConductOptions, attempt_id: str) -> dict:
    sp = _state_path(opts)
    if not sp.exists():
        raise ValueError("app check run no longer exists")
    state = _normalize_loaded_state(
        _migrate_loaded_state(json.loads(_safe_read_state_text(sp)))
    )
    record = state.get("app_check")
    if (
        not _state_path_matches_plan(state, opts)
        or state["status"] != "awaiting_user"
        or state["blocker"] != _APP_CHECK_PENDING
        or not app_check_is_open(state)
        or not attempt_id
        or record.get("attempt_id") != attempt_id
        or state.get("ci_parity_owed")
    ):
        raise ValueError("app check attempt no longer owns the live run; use --resume")
    return state


def _state_lock(opts: ConductOptions) -> StateLock:
    sp = _state_path(opts)
    _ensure_safe_conduct_dir(opts.repo_root)
    _ensure_safe_fs_path(sp, expect_dir=False)
    return StateLock(str(sp.with_suffix(sp.suffix + ".lock")))


def app_check_result_path(repo_root: Path, attempt_id: str) -> Path:
    if not re.fullmatch(r"[0-9a-f]{32}", attempt_id):
        raise ValueError("invalid app check attempt ID")
    return repo_root / ".conduct" / "app-check" / f"result-{attempt_id}.json"


def read_app_check_result(repo_root: Path, attempt_id: str) -> dict:
    path = app_check_result_path(repo_root, attempt_id)
    _ensure_safe_fs_path(path.parent.parent, expect_dir=True)
    _ensure_safe_fs_path(path.parent, expect_dir=True)
    _ensure_safe_fs_path(path, expect_dir=False)
    with os.fdopen(open_regular_file(path), encoding="utf-8") as handle:
        return json.load(handle)


def _prepare_app_check_evidence(repo_root: Path, attempt_id: str) -> None:
    evidence = _ensure_safe_conduct_dir(repo_root) / "app-check"
    _ensure_safe_fs_path(evidence, expect_dir=True)
    ignore_file = evidence / ".gitignore"
    result_file = app_check_result_path(repo_root, attempt_id)
    _ensure_safe_fs_path(ignore_file, expect_dir=False)
    _ensure_safe_fs_path(result_file, expect_dir=False)
    if result_file.exists():
        raise ValueError(f"App Check result path already exists: {result_file}")
    evidence.mkdir(exist_ok=True)
    for path in (result_file, evidence / "evidence"):
        ignored = _git(
            ["check-ignore", "-q", str(path.relative_to(repo_root))],
            repo_root,
            check=False,
        )
        if ignored.returncode == 1:
            break
        ignored.check_returncode()
    else:
        return
    try:
        with ignore_file.open("x", encoding="utf-8") as handle:
            handle.write("*\n")
    except FileExistsError:
        raise ValueError(
            f"App Check result or evidence is not ignored by {ignore_file}"
        ) from None


def start_app_check(opts: ConductOptions, attempt_id: str) -> tuple[str, str]:
    """Claim the pending check and return its new attempt ID and commit."""
    with _state_lock(opts):
        state = _load_app_check_attempt(opts, attempt_id)
        record = state["app_check"]
        if record.get("started"):
            raise ValueError("app check already started; use --resume to run it again")
        head_sha = _head_sha(opts.repo_root)
        if record.get("head_sha") != head_sha:
            raise ValueError("HEAD changed; use --resume to run the app check again")
        attempt_id = uuid4().hex
        _prepare_app_check_evidence(opts.repo_root, attempt_id)
        record.update(attempt_id=attempt_id, started=True)
        _persist_state(opts, state)
        return attempt_id, head_sha


def finish_app_check(
    opts: ConductOptions, attempt_id: str, outcome: str, reason: str | None = None
) -> ConductResult:
    if outcome == _APP_CHECK_PASSED:
        if reason is not None:
            raise ValueError("passed does not take a reason")
        result = outcome
    elif outcome in ("failed", "could not run"):
        if not isinstance(reason, str) or not reason.strip():
            raise ValueError(f"{outcome} requires a non-empty reason")
        result = f"{outcome}: {reason}"
    else:
        raise ValueError("outcome must be passed, failed or could not run")

    with _state_lock(opts):
        state = _load_app_check_attempt(opts, attempt_id)
        record = state["app_check"]
        if not record.get("started"):
            raise ValueError("start the app check before recording a result")
        head_sha = record["head_sha"]
        if outcome == _APP_CHECK_PASSED:
            if head_sha != _head_sha(opts.repo_root):
                raise ValueError(
                    "HEAD changed; use --resume to run the app check again"
                )
            changed = "plan changed since the app check was offered; use --resume"
            try:
                text = opts.plan_path.read_bytes().decode("utf-8")
            except (OSError, UnicodeDecodeError):
                raise ValueError(changed) from None
            marker = _review_marker(text)
            plan_hash = _masked_hash(text)
            if (
                plan_hash != state.get("plan_content_hash")
                or marker is None
                or (marker[1] != plan_hash and marker[1] != _unmasked_hash(text))
            ):
                raise ValueError(changed)
            phases, prefix_error = _phase_window(state, parse_phases(text))
            if prefix_error is not None or len(phases) != len(
                state["completed_phases"]
            ):
                raise ValueError("plan phases changed or are unfinished; use --resume")
        record["result"] = result
        del record["attempt_id"], record["started"]
        _finish_or_hold(state, True, head_sha=head_sha, app_check_result=result)
        state["last_summary"] = f"{_APP_CHECK_PREFIX}{result}"
        _persist_state(opts, state)
        summary = "All phases complete"
        if outcome == _APP_CHECK_PASSED:
            summary += "; app check passed"
        return _terminal_result(opts, state, summary)


def _drop_app_check_pass(state: dict) -> None:
    record = state.get("app_check")
    if isinstance(record, dict) and record.get("result") == _APP_CHECK_PASSED:
        record["result"] = "pending"
        record.pop("head_sha", None)


def _prepare_app_check(state: dict, *, phases_done: bool, head_sha: str) -> None:
    record = state.setdefault("app_check", {"result": "pending"})
    if not phases_done or record.get("head_sha") != head_sha:
        _drop_app_check_pass(state)
    if state["status"] == "complete" and not app_check_passed(state, head_sha=head_sha):
        state.update(status="running", blocker=None)


def _finish_or_hold(
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
    app_check_result: str = "pending",
) -> None:
    assert not state.get("ci_parity_owed")
    assert not app_check_required or head_sha
    if not app_check_required:
        state.pop("app_check", None)
    elif not app_check_passed(state, head_sha=head_sha):
        record = state.setdefault("app_check", {})
        if app_check_result == "pending":
            record.pop("started", None)
            record.update(result="pending", head_sha=head_sha, attempt_id=uuid4().hex)
        state["status"] = "awaiting_user"
        state["blocker"] = f"{_APP_CHECK_PREFIX}{app_check_result}"
        return
    state["status"] = "complete"
    state["blocker"] = None


def _record_ci_parity_debt(opts: ConductOptions, state: dict) -> str | None:
    request = state.get("ci_parity_request") or {}
    owed = state.get("ci_parity_owed") or {}
    override = (
        request.get("ci_cmd")
        if request.get("ci_entrypoint_kind") == "override"
        else None
    )
    ci_cmd = opts.ci_cmd or owed.get("ci_cmd") or override
    state["ci_parity_owed"] = {"ci_cmd": ci_cmd}
    state.pop("ci_parity_skipped", None)
    return ci_cmd


def _ci_parity_is_unsettled(state: dict) -> bool:
    """Whether the run asked for CI and has no pass for that request and no skip."""
    request = state.get("ci_parity_request")
    if (
        not request
        or state.get("status") == "complete"
        or state.get("ci_parity_skipped")
    ):
        return False
    return _ci_parity_outcome(state) != "passed"


def _ci_parity_outcome(state: dict) -> str | None:
    """The saved result of the current request. An older result can outlive its
    request, and says nothing about this one."""
    report = state.get("ci_parity_result") or {}
    if _ci_parity_request_validation_error(state["ci_parity_request"], report):
        return None
    return report.get("status")


def _keep_ci_parity_request(
    opts: ConductOptions, state: dict, phases_done: bool
) -> None:
    """Stop a plain resume from losing a CI request that has no pass.

    A stop such as three missing results, a malformed result or a phase cap
    replaces the status that waits for CI. The run would then look like one that
    never asked for it. Put the waiting status back with the same request, so a
    result that arrived late still counts. A failed gate, another
    ``--ci-cmd`` and an unfinished phase need a new request, so they turn it into
    debt, which keeps the command. All of it is derived from the
    request, so it also works for state that an older version saved.
    """
    if phases_done and state.get("status") in ("awaiting_ci_parity", "ci_failed"):
        return
    command = state["ci_parity_request"].get("ci_cmd")
    if (
        not phases_done
        or _ci_parity_outcome(state) == "failed"
        or opts.ci_cmd not in (None, command)
    ):
        _record_ci_parity_debt(opts, state)
        return
    _set_malformed_ci_result_aside(opts, state)
    state["status"] = "awaiting_ci_parity"
    state["blocker"] = None
    state["ci_parity_missing_resume_count"] = 0


def _set_malformed_ci_result_aside(opts: ConductOptions, state: dict) -> None:
    """Rename a result file that stopped the run, if nothing has replaced it, so
    the next CI run is not judged by it. Best-effort, like the consumed move."""
    # The blocker, because a resume has already replaced the status.
    if not (state.get("blocker") or "").startswith(
        ("ci-parity result file malformed", "ci-parity result file unreadable")
    ):
        return
    plan_id = (
        state["ci_parity_request"].get("plan_id")
        or state.get("plan_id")
        or _compute_cross_runtime_plan_id(opts.plan_path)
    )
    path = _ci_parity_result_path(opts, plan_id)
    try:
        _parse_ci_parity_report(read_result_file(path)[0])
    except FileNotFoundError:
        return
    except (OSError, UnicodeDecodeError, SchemaError):
        try:
            path.rename(path.with_name(f"{path.stem}.malformed-{time.time_ns()}.json"))
        except OSError:
            pass


def _reopen_ci_parity(
    opts: ConductOptions,
    state: dict,
    *,
    app_check_required: bool,
    phases_done: bool,
    head_sha: str,
) -> tuple[ConductOptions, bool]:
    request = state.get("ci_parity_request") or {}
    report = state.get("ci_parity_result") or {}
    owed = state.get("ci_parity_owed")
    explicit_request = opts.run_ci_parity or opts.autonomous
    if opts.skip_ci_parity and phases_done:
        return opts, False
    skipped = state.get("ci_parity_skipped") and not owed
    if skipped and not explicit_request:
        if request:
            _withdraw_ci_parity_request(state)
            state["ci_parity_skipped"] = True
            state["ci_parity_dispatched"] = True
        return opts, phases_done

    current = (
        phases_done
        and request.get("head_sha") == head_sha
        and (opts.ci_cmd is None or opts.ci_cmd == request.get("ci_cmd"))
    )
    if (
        current
        and not owed
        and not skipped
        and report.get("status") == "passed"
        and _ci_parity_request_validation_error(request, report, require_head=True)
        is None
    ):
        return opts, True

    if owed or (
        app_check_required and (request or explicit_request or state.get("autonomous"))
    ):
        ci_cmd = _record_ci_parity_debt(opts, state)
        if request and (state.get("status") != "awaiting_ci_parity" or not current):
            _withdraw_ci_parity_request(state)
        if not opts.skip_ci_parity:
            opts = replace(opts, run_ci_parity=True, ci_cmd=ci_cmd)
    return opts, False


# ---------------------------------------------------------------------------
# CI-parity result file
# ---------------------------------------------------------------------------


def _atomic_write_result_file(path: Path, text: str) -> None:
    """Crash-safe write for ci-parity result handoff files."""
    atomic_write_result_file(path, text)


def _write_ci_parity_result(path: Path, payload_text: str) -> None:
    """Conductor-owned adapter for ci-parity result persistence."""
    parent = path.parent
    if parent.name != ".conduct":
        raise UnsafeConductPathError(
            f"ci-parity result path must live directly under .conduct/: {path}"
        )
    if not parent.exists():
        parent.mkdir(parents=True, exist_ok=True)
    _ensure_safe_fs_path(parent, expect_dir=True)
    try:
        ensure_direct_child(path, parent)
    except ValueError as exc:
        raise UnsafeConductPathError(str(exc)) from exc
    _ensure_safe_fs_path(path, expect_dir=False)
    _atomic_write_result_file(path, payload_text)


def _ci_parity_result_path(opts: ConductOptions, plan_id: str) -> Path:
    validate_plan_id(plan_id)
    return opts.repo_root / ".conduct" / f"ci-parity-result-{plan_id}.json"


def load_ci_parity_request(opts: ConductOptions) -> dict:
    sp = _state_path(opts)
    _ensure_safe_fs_path(sp.parent, expect_dir=True)
    _ensure_safe_fs_path(sp, expect_dir=False)
    message = "no pending CI parity request for this plan; use --resume"
    if not sp.exists():
        raise ValueError(message)
    state = _normalize_loaded_state(
        _migrate_loaded_state(json.loads(_safe_read_state_text(sp)))
    )
    request = state.get("ci_parity_request")
    if (
        state["status"] != "awaiting_ci_parity"
        or not _state_path_matches_plan(state, opts)
        or not isinstance(request, dict)
        or not _state_path_matches_plan(request, opts)
        or request.get("plan_id") != state["plan_id"]
        or not isinstance(request.get("repo_root"), str)
        or Path(request["repo_root"]).resolve() != opts.repo_root.resolve()
        or not isinstance(request.get("ci_cmd"), str)
        or not request["ci_cmd"].strip()
    ):
        raise ValueError(message)
    return request


def run_ci_parity(request: dict, *, timeout: float | None = None) -> Path:
    root = Path(request["repo_root"])
    plan_id = request["plan_id"]
    validate_plan_id(plan_id)
    path = root / ".conduct" / f"ci-parity-result-{plan_id}.json"
    head_sha = _head_sha(root)
    if head_sha != request.get("head_sha"):
        raise ValueError(
            "HEAD does not match the CI parity request; run conduct with --resume to request CI for the current commit"
        )
    result = run_tests(request["ci_cmd"], timeout=timeout, cwd=root)
    if _head_sha(root) != head_sha:
        raise ValueError("HEAD changed during CI parity; no result was written")
    payload = {
        "role": "ci-parity",
        "schema_version": 1,
        "plan_id": request["plan_id"],
        "request_written_at_unix": request["request_written_at_unix"],
        "head_sha": head_sha,
        "status": "passed"
        if result.returncode == 0 and not result.timed_out
        else "failed",
        "command_run": request["ci_cmd"],
        "duration_seconds": result.duration_seconds,
        "last_2000_bytes_of_output": result.output.encode("utf-8")[-2000:].decode(
            "utf-8", errors="replace"
        ),
    }
    _write_ci_parity_result(path, f"```json\n{json.dumps(payload)}\n```")
    return path


def _ci_parity_consumed_pattern(repo_root: Path, plan_id: str) -> list[Path]:
    validate_plan_id(plan_id)
    conduct_dir = repo_root / ".conduct"
    if not conduct_dir.exists() or not conduct_dir.is_dir():
        return []
    return sorted(conduct_dir.glob(f"ci-parity-result-{plan_id}.consumed-*.json"))


def _unix_time(value: object) -> float | None:
    """``value`` as a finite float, or None for a value the request writer
    never stores: it writes ``time.time()``, and a bool, a non-number, or an
    integer too large for a float (``float()`` raises ``OverflowError``) can
    never equal it."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        converted = float(value)
    except OverflowError:
        return None
    return converted if math.isfinite(converted) else None


def _ci_parity_request_validation_error(
    request: dict, report: dict, *, require_head: bool = False
) -> str | None:
    plan_id = request.get("plan_id")
    try:
        validate_plan_id(plan_id)
    except InvalidPlanIdError as exc:
        return str(exc)
    if report.get("plan_id") != plan_id:
        return "plan_id mismatch"
    if (
        request.get("request_written_at_unix") is None
        or report.get("request_written_at_unix") is None
    ):
        return "request_written_at_unix missing"
    request_written_at = _unix_time(request.get("request_written_at_unix"))
    report_written_at = _unix_time(report.get("request_written_at_unix"))
    if request_written_at is None or report_written_at is None:
        return "request_written_at_unix invalid"
    if report_written_at != request_written_at:
        return "request_written_at_unix mismatch"
    requested_cmd = request.get("ci_cmd")
    if requested_cmd is not None and report.get("command_run") != requested_cmd:
        return "command_run mismatch"
    if "head_sha" not in report:
        return "head_sha missing" if require_head else None
    if report["head_sha"] != request.get("head_sha"):
        return "head_sha mismatch"
    return None


def _move_result_to_consumed(result_path: Path) -> None:
    consumed = result_path.with_name(
        f"{result_path.stem}.consumed-{int(time.time())}{result_path.suffix}"
    )
    try:
        os.replace(str(result_path), str(consumed))
    except OSError:
        pass


# The report is stored whole in state, so it gets its own share of the
# _MAX_LEGACY_STATE_BYTES read cap; the same share as a phase's reviewer
# findings.
_MAX_CI_PARITY_REPORT_BYTES = 64 * 1024


def _parse_ci_parity_report(text: str) -> dict:
    """``parse_report`` for a ci-parity report. Conduct stores the report
    whole in ``ci_parity_result``, so a report a save could not write is
    malformed here rather than failing every later save: one
    ``_strict_json`` refuses (NaN, an infinite number such as ``1e309`` or
    a lone surrogate, in any key), or one whose indented encoding under
    ``ci_parity_result`` exceeds ``_MAX_CI_PARITY_REPORT_BYTES``. So is one
    whose ``request_written_at_unix`` ``_unix_time`` refuses, because every
    later resume compares it with the request as a float."""
    report = parse_report(text, "ci-parity")
    if _unix_time(report["request_written_at_unix"]) is None:
        raise SchemaError(
            "ci-parity report request_written_at_unix is not a finite number"
        )
    try:
        stored = _strict_json({"ci_parity_result": report}, indent=2)
    except ValueError as exc:
        raise SchemaError(f"ci-parity report {exc}") from exc
    if len(stored.encode()) > _MAX_CI_PARITY_REPORT_BYTES:
        raise SchemaError(
            "ci-parity report exceeds "
            f"{_MAX_CI_PARITY_REPORT_BYTES} bytes as indented state JSON"
        )
    return report


def _consume_ci_parity_result(
    opts: ConductOptions,
    state: dict,
    ci_parity_report: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
) -> ConductResult:
    """Apply a parsed ci-parity report to state; shared by test and prod paths."""
    state["ci_parity_result"] = ci_parity_report
    state["ci_parity_dispatched"] = True
    state["ci_parity_missing_resume_count"] = 0

    status = ci_parity_report.get("status")
    summary_text = ci_parity_report.get("summary") or f"ci-parity {status}"
    state["last_summary"] = f"ci-parity: {summary_text}"
    if status == "passed":
        if (app_check_required or state.get("ci_parity_owed")) and (
            state["ci_parity_request"].get("head_sha") != head_sha
        ):
            _withdraw_ci_parity_request(state)
            blocker = "HEAD changed during CI parity; use --resume to rerun the gate"
            state.update(status="blocked", blocker=blocker, last_summary=blocker)
            _persist_state(opts, state)
            return ConductResult(status="blocked", state=state, summary=blocker)
        state.pop("ci_parity_owed", None)
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        _persist_state(opts, state)
        return _terminal_result(
            opts, state, f"All phases complete; ci-parity passed: {summary_text}"
        )

    _drop_app_check_pass(state)
    state["status"] = "ci_failed"
    blocker = f"ci-parity failed: {summary_text}"
    state["blocker"] = blocker
    _persist_state(opts, state)
    result = ConductResult(
        status="ci_failed",
        state=state,
        summary=blocker,
        next_command=f"Run: {_resume_command(opts)}",
        diagnostic=(ci_parity_report.get("last_2000_bytes_of_output") or "")[-2000:],
    )
    if opts.on_handback:
        opts.on_handback(state)
    return result


def _dispatch_ci_parity_if_eligible(
    opts: ConductOptions,
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
) -> ConductResult:
    retrying_ci_failed = state.get("status") == "ci_failed"
    dispatch = (
        opts.autonomous
        or opts.run_ci_parity
        or retrying_ci_failed
        or state.get("ci_parity_owed")
    )
    if (
        (opts.skip_ci_parity or not dispatch)
        and app_check_required
        and head_sha is None
    ):
        head_sha = _head_sha(opts.repo_root)
    if opts.skip_ci_parity:
        _skip_ci_parity(state, app_check_required)
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        state["last_summary"] = "ci-parity: skipped (--skip-ci-parity)"
        _persist_state(opts, state)
        return _terminal_result(
            opts, state, "All phases complete; ci-parity skipped (--skip-ci-parity)"
        )

    if not dispatch:
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        state["phase_index"] = len(state.get("completed_phases") or [])
        state["last_summary"] = "All phases complete"
        _persist_state(opts, state)
        return _terminal_result(opts, state, "All phases complete")

    state.pop("ci_parity_skipped", None)
    if opts.ci_cmd:
        kind = "override"
        cmd = opts.ci_cmd
    else:
        notes: list[str] = []
        detected = detect_ci_entrypoint(opts.repo_root, notes=notes)
        if detected is None:
            warnings = "".join(f"\n  Warning: {note}" for note in notes)
            state["status"] = "blocked"
            state["blocker"] = (
                "ci-parity entrypoint not detected; pass --ci-cmd or --skip-ci-parity"
                + warnings
            )
            state["last_summary"] = state["blocker"]
            # No request exists yet, so only the debt tells a resume to ask again.
            _record_ci_parity_debt(opts, state)
            _persist_state(opts, state)
            return ConductResult(
                status="blocked",
                state=state,
                summary=state["blocker"],
                diagnostic=(
                    "No CI entrypoint detected (just/make/npm/cargo). "
                    "Pass --ci-cmd to run a command or --skip-ci-parity to abandon the gate."
                    + warnings
                ),
            )
        kind, cmd = detected

    if retrying_ci_failed:
        state.pop("ci_parity_request", None)
        state["ci_parity_result"] = None
        state["ci_parity_dispatched"] = False
        state["ci_parity_missing_resume_count"] = 0
        state["blocker"] = None

    plan_id = state.get("plan_id") or _compute_cross_runtime_plan_id(opts.plan_path)
    state["plan_id"] = plan_id
    existing_request = state.get("ci_parity_request")
    head_sha = head_sha or _head_sha(opts.repo_root)
    if isinstance(existing_request, dict):
        request = dict(existing_request)
        if request.get("head_sha") != head_sha:
            request = _refresh_ci_parity_request(state, request, head_sha)
    else:
        written_at = time.time()
        request = {
            "plan_path": str(opts.plan_path),
            "base_sha": state.get("base_sha") or head_sha,
            "head_sha": head_sha,
            "ci_entrypoint_kind": kind,
            "ci_cmd": cmd,
            "repo_root": str(opts.repo_root),
            "plan_id": plan_id,
            "request_written_at_unix": written_at,
        }
        state["ci_parity_request"] = request
        state["ci_parity_request_written_at"] = written_at
        state["ci_parity_missing_resume_count"] = 0

    if opts.ci_parity_spawn is not None:
        spawn_req = CIParitySpawnRequest(
            plan_path=request["plan_path"],
            base_sha=request["base_sha"],
            head_sha=request["head_sha"],
            ci_entrypoint_kind=request["ci_entrypoint_kind"],
            ci_cmd=request["ci_cmd"],
            repo_root=request["repo_root"],
            plan_id=request["plan_id"],
            request_written_at_unix=request["request_written_at_unix"],
        )
        text = opts.ci_parity_spawn(spawn_req)
        try:
            report = _parse_ci_parity_report(text)
        except SchemaError as exc:
            state["status"] = "schema_error"
            state["blocker"] = f"ci-parity worker schema error: {exc}"
            _persist_state(opts, state)
            return ConductResult(
                status="schema_error",
                state=state,
                summary=state["blocker"],
                diagnostic=str(exc),
            )
        validation_error = _ci_parity_request_validation_error(
            request,
            report,
            require_head=app_check_required or bool(state.get("ci_parity_owed")),
        )
        if validation_error is not None:
            if validation_error.startswith("head_sha "):
                return _redispatch_ci_parity(
                    opts, state, request, f"stale file ignored: {validation_error}"
                )
            state["status"] = "schema_error"
            state["blocker"] = (
                f"ci-parity worker report did not match request: {validation_error}"
            )
            _persist_state(opts, state)
            return ConductResult(
                status="schema_error",
                state=state,
                summary=state["blocker"],
                diagnostic=validation_error,
            )
        return _consume_ci_parity_result(
            opts,
            state,
            report,
            app_check_required,
            head_sha=_head_sha(opts.repo_root)
            if app_check_required or state.get("ci_parity_owed")
            else None,
        )

    state["status"] = "awaiting_ci_parity"
    state["blocker"] = None
    _ensure_safe_conduct_dir(opts.repo_root)
    _persist_state(opts, state)
    return ConductResult(
        status="awaiting_ci_parity",
        state=state,
        summary="awaiting ci-parity result",
        next_action="dispatch_ci_parity",
        request=request,
    )


def _withdraw_ci_parity_request(state: dict) -> None:
    """Withdraw the request so the next dispatch builds a new one."""
    state["ci_parity_request"] = None
    state["ci_parity_request_written_at"] = None
    state.pop("ci_parity_skipped", None)
    state["ci_parity_dispatched"] = False
    state["ci_parity_missing_resume_count"] = 0
    if state["status"] != "paused":
        state["status"] = "running"
    state["blocker"] = None


def _reset_ci_parity_for_phase(state: dict) -> None:
    _withdraw_ci_parity_request(state)
    state["ci_parity_result"] = None


def _skip_ci_parity(state: dict, app_check_required: bool) -> None:
    if app_check_required or state.get("ci_parity_owed"):
        _withdraw_ci_parity_request(state)
    state.pop("ci_parity_owed", None)
    state["ci_parity_skipped"] = True
    state["ci_parity_dispatched"] = True


def _redispatch_ci_parity(
    opts: ConductOptions, state: dict, request: dict, reason: str
) -> ConductResult:
    state.update(
        status="awaiting_ci_parity", blocker=None, ci_parity_missing_resume_count=0
    )
    _persist_state(opts, state)
    return ConductResult(
        status="awaiting_ci_parity",
        state=state,
        summary=f"awaiting ci-parity result ({reason})",
        next_action="dispatch_ci_parity",
        request=request,
    )


def _refresh_ci_parity_request(state: dict, request: dict, head_sha: str) -> dict:
    written_at = time.time()
    if written_at == _unix_time(request.get("request_written_at_unix")):
        written_at = math.nextafter(written_at, math.inf)
    request = request | {"head_sha": head_sha, "request_written_at_unix": written_at}
    state["ci_parity_request"] = request
    state["ci_parity_request_written_at"] = written_at
    state["ci_parity_missing_resume_count"] = 0
    return request


def _awaiting_ci_parity_needs_resume(state: dict) -> ConductResult:
    return ConductResult(
        status="blocked",
        state=state,
        summary=(
            "state shows awaiting_ci_parity; use --resume to consume the "
            "ci-parity result or --skip-ci-parity to abandon the gate"
        ),
        diagnostic=(
            "state shows awaiting_ci_parity; use --resume to consume or "
            "--skip-ci-parity to abandon"
        ),
    )


def _preflight_ci_parity_resume(
    opts: ConductOptions,
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
) -> ConductResult:
    request = state.get("ci_parity_request") or {}
    plan_id = (
        request.get("plan_id")
        or state.get("plan_id")
        or _compute_cross_runtime_plan_id(opts.plan_path)
    )
    try:
        validate_plan_id(plan_id)
    except InvalidPlanIdError as exc:
        state["status"] = "schema_error"
        state["blocker"] = f"invalid ci-parity plan_id: {exc}"
        _persist_state(opts, state)
        return ConductResult(
            status="schema_error",
            state=state,
            summary=state["blocker"],
            diagnostic=str(exc),
        )
    if opts.skip_ci_parity:
        _skip_ci_parity(state, app_check_required)
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        state["last_summary"] = (
            "ci-parity: skipped from awaiting_ci_parity (--skip-ci-parity)"
        )
        _persist_state(opts, state)
        return _terminal_result(
            opts, state, "ci-parity skipped from awaiting_ci_parity (--skip-ci-parity)"
        )

    head_sha = head_sha or _head_sha(opts.repo_root)
    if request and request.get("head_sha") != head_sha:
        request = _refresh_ci_parity_request(state, request, head_sha)
        return _redispatch_ci_parity(
            opts, state, request, "HEAD changed; request refreshed"
        )

    require_head = app_check_required or bool(state.get("ci_parity_owed"))
    result_path = _ci_parity_result_path(opts, plan_id)
    try:
        raw, _result_mtime = read_result_file(result_path)
    except FileNotFoundError:
        raw = None
    except (OSError, UnicodeDecodeError) as exc:
        state["ci_parity_missing_resume_count"] = 0
        state["status"] = "schema_error"
        state["blocker"] = f"ci-parity result file unreadable at {result_path}: {exc}"
        _persist_state(opts, state)
        return ConductResult(
            status="schema_error",
            state=state,
            summary=state["blocker"],
            diagnostic=str(exc),
        )
    if raw is not None:
        try:
            report = _parse_ci_parity_report(raw)
        except (OSError, SchemaError) as exc:
            state["ci_parity_missing_resume_count"] = 0
            state["status"] = "schema_error"
            state["blocker"] = (
                f"ci-parity result file malformed at {result_path}: {exc}"
            )
            _persist_state(opts, state)
            return ConductResult(
                status="schema_error",
                state=state,
                summary=state["blocker"],
                diagnostic=str(exc),
            )

        # Staleness is decided only by request-binding fields echoed in the
        # report. Filesystem mtimes are too coarse on HFS+ and some NFS mounts.
        mismatch = _ci_parity_request_validation_error(
            request, report, require_head=require_head
        )
        if mismatch:
            return _redispatch_ci_parity(
                opts, state, request, f"stale file ignored: {mismatch}"
            )

        outcome = _consume_ci_parity_result(
            opts, state, report, app_check_required, head_sha=head_sha
        )
        _move_result_to_consumed(result_path)
        return outcome

    for consumed_path in _ci_parity_consumed_pattern(opts.repo_root, plan_id):
        try:
            raw, _mtime = read_result_file(consumed_path)
            report = _parse_ci_parity_report(raw)
        except (OSError, UnicodeDecodeError, SchemaError):
            continue
        if (
            _ci_parity_request_validation_error(
                request, report, require_head=require_head
            )
            is None
        ):
            return _consume_ci_parity_result(
                opts, state, report, app_check_required, head_sha=head_sha
            )

    state["ci_parity_missing_resume_count"] = (
        state.get("ci_parity_missing_resume_count", 0) + 1
    )
    if state["ci_parity_missing_resume_count"] >= 3:
        state["status"] = "blocked"
        blocker = (
            "ci-parity result file missing after 3 resume attempts; "
            "pass --skip-ci-parity to abandon gate"
        )
        state["blocker"] = blocker
        _persist_state(opts, state)
        result = ConductResult(
            status="blocked",
            state=state,
            summary=blocker,
            next_command=f"Run: {_resume_command(replace(opts, skip_ci_parity=True))}",
        )
        if opts.on_handback:
            opts.on_handback(state)
        return result

    state["blocker"] = None
    _persist_state(opts, state)
    return ConductResult(
        status="awaiting_ci_parity",
        state=state,
        summary="awaiting ci-parity result (file absent)",
        next_action="dispatch_ci_parity",
        request=request,
    )


def _latest_stash_rev(repo_root: Path) -> str | None:
    proc = _git(["stash", "list", "--format=%H", "-1"], repo_root, check=False)
    rev = proc.stdout.strip()
    return rev or None


def _stash_ref_for_rev(repo_root: Path, rev: str) -> str | None:
    proc = _git(["stash", "list", "--format=%gd%x00%H"], repo_root, check=False)
    for line in proc.stdout.splitlines():
        if not line:
            continue
        ref, _, sha = line.partition("\x00")
        if sha.strip() == rev:
            return ref.strip()
    return None


def _restore_paused_stash(opts: ConductOptions, state: dict) -> ConductResult | None:
    if state.get("status") != "paused":
        return None
    stash_rev = state.get("paused_stash_rev")
    if stash_rev == "":
        return None
    if stash_rev is None:
        return ConductResult(
            status="blocked",
            state=state,
            summary="paused run missing stash metadata",
            diagnostic="Restore the paused stash manually or abort the run.",
        )
    stash_ref = _stash_ref_for_rev(opts.repo_root, stash_rev)
    if stash_ref is None:
        return ConductResult(
            status="blocked",
            state=state,
            summary="paused stash is no longer available",
            diagnostic=f"Missing stash rev: {stash_rev}",
        )
    state_path = _state_path(opts)
    checkpoint = _encoded_state(state | {"paused_stash_rev": ""})
    if len(checkpoint.encode("utf-8")) > _MAX_LEGACY_STATE_BYTES:
        raise RuntimeError("restored stash checkpoint exceeds the state read cap")
    apply_proc = _git(
        ["stash", "apply", "--index", stash_ref], opts.repo_root, check=False
    )
    if apply_proc.returncode != 0:
        return ConductResult(
            status="blocked",
            state=state,
            summary="failed to restore paused stash",
            diagnostic=_diagnostic_tail(
                (apply_proc.stdout or "") + (apply_proc.stderr or "")
            ),
        )
    _git(["stash", "drop", stash_ref], opts.repo_root, check=False)
    _safe_write_text(state_path, checkpoint)
    state["paused_stash_rev"] = ""
    return None


# ---------------------------------------------------------------------------
# Per-phase
# ---------------------------------------------------------------------------


def _spawn_strategy(phase: Phase) -> tuple[str, str]:
    """Return ('parallel'|'sequential', reason)."""
    if not phase.impl_files or not phase.test_files:
        return "sequential", "missing slot"
    if files_overlap(phase.impl_files, phase.test_files):
        return "sequential", "file overlap"
    return "parallel", "disjoint paths"


def _resolve_test_cmd(
    opts: ConductOptions, phase: Phase | None = None, notes: list[str] | None = None
) -> str | None:
    if opts.test_cmd_override:
        return opts.test_cmd_override
    if phase is not None and phase.test_command:
        return phase.test_command
    return _repo_default_test_cmd(opts.repo_root, notes=notes)


def _run_validation_if_present(
    opts: ConductOptions, state: dict, phase: Phase, warnings: list[str]
) -> ConductResult | None:
    if not phase.validation_command:
        return None
    validation = opts.test_runner(
        phase.validation_command, opts.test_timeout, opts.repo_root
    )
    if validation.returncode != 0 or validation.timed_out:
        state["status"] = "awaiting_user"
        state["blocker"] = f"Phase {phase.label} validation failed"
        _persist_state(opts, state)
        return ConductResult(
            status="awaiting_user",
            state=state,
            summary=state["blocker"],
            next_command=f"Run: {_resume_command(opts)}",
            diagnostic=_diagnostic_tail(validation.output),
        )
    warnings.append("validation passed")
    return None


def detect_lint_command(
    repo_root: Path, notes: list[str] | None = None
) -> list[str] | None:
    """SKILL.md Preflight Step 3 probe.

    Returns the argv of the first available lint check that applies to this
    repo, or ``None`` if none apply or the Make probe times out. Detection
    probes for commands without running the lint checks themselves.

    Probe order:
      1. ``pre-commit run --all-files`` — needs ``.pre-commit-config.yaml`` and the binary on PATH.
      2. ``make lint`` — needs a ``Makefile`` with a ``lint:`` target and ``make`` on PATH.
      3. ``npm run lint`` — needs ``package.json`` with ``scripts.lint`` and ``npm`` on PATH.
      4. ``ruff check .`` — needs ``ruff`` on PATH and at least one Python signal in repo
         (``pyproject.toml`` or any tracked-source-style ``*.py`` file anywhere under the repo
         root other than ``.git`` internals).
    """
    pcc = repo_root / ".pre-commit-config.yaml"
    if pcc.exists() and shutil.which("pre-commit"):
        return ["pre-commit", "run", "--all-files"]

    if shutil.which("make"):
        if notes is None:
            notes = []
        before = len(notes)
        if makefile_has_target(repo_root, "lint", notes=notes):
            return ["make", "lint"]
        if probe_timed_out(notes[before:]):
            return None

    if shutil.which("npm") and package_json_has_script(repo_root, "lint"):
        return ["npm", "run", "lint"]

    if shutil.which("ruff") and (
        (repo_root / "pyproject.toml").exists()
        or any(".git" not in py.parts for py in repo_root.rglob("*.py"))
    ):
        return ["ruff", "check", "."]

    return None


def default_lint_check(repo_root: Path) -> str | None:
    """Run the first available lint check; return its diagnostic on failure.

    Returns ``None`` when no lint tool is available (skip per SKILL.md) OR
    when the configured check passed. Returns the captured stdout+stderr tail
    when the check exits non-zero — that text becomes the preflight diagnostic.
    """
    notes: list[str] = []
    argv = detect_lint_command(repo_root, notes=notes)
    if argv is None:
        if probe_timed_out(notes):
            for note in notes:
                print(f"  Warning: {note}", file=sys.stderr)
        return None
    proc = subprocess.run(
        argv, cwd=str(repo_root), capture_output=True, text=True, check=False
    )
    if proc.returncode == 0:
        return None
    output = (proc.stdout or "") + (proc.stderr or "")
    cmd = " ".join(argv)
    return f"{cmd} (exit {proc.returncode}):\n{output[-2000:]}"


def _repo_default_test_cmd(
    repo_root: Path, notes: list[str] | None = None
) -> str | None:
    """Detect the repository default from SKILL.md Step 2b.

    Probes in this order:
      1. ``package.json`` with a ``scripts.test`` entry → ``npm test``.
      2. ``pyproject.toml`` with ``[tool.pytest.ini_options]`` → ``uvx pytest``.
      3. ``Makefile`` with a ``test:`` target → ``make test``.
      4. ``justfile`` or ``Justfile`` with a callable ``test`` recipe and ``just``
         available to run it and its dependencies → ``just test`` from the repository root.

    If Make or Just times out, stop resolution and return ``None`` with a note.
    A Make timeout stops resolution before probing ``just test``.
    """
    if package_json_has_script(repo_root, "test"):
        return "npm test"

    pyproject = repo_root / "pyproject.toml"
    if pyproject.exists():
        try:
            text = pyproject.read_text()
        except OSError:
            text = ""
        if "[tool.pytest.ini_options]" in text:
            return "uvx pytest"

    if notes is None:
        notes = []
    for tool, probe in (("make", makefile_has_target), ("just", justfile_has_recipe)):
        before = len(notes)
        if probe(repo_root, "test", notes=notes):
            return f"{tool} test"
        if probe_timed_out(notes[before:]):
            return None
    return None


def _phase_baseline(state: dict) -> str:
    """Baseline SHA for the rogue-commit comparison.

    Prefer ``resume_base_sha`` after resume or legacy bootstrap. Otherwise use
    the most recent concrete phase commit (or ``base_sha`` for phase 1).
    Skip entries with ``commit_sha: None`` from rogue-commit handbacks.
    """
    if state.get("resume_base_sha"):
        return state["resume_base_sha"]
    for entry in reversed(state.get("completed_phases") or []):
        sha = entry.get("commit_sha")
        if sha:
            return sha
    return state["base_sha"]


def _worker_blocker_result(
    opts: ConductOptions,
    state: dict,
    phase: Phase,
    *,
    impl_report: dict[str, Any] | None = None,
    test_report: dict[str, Any] | None = None,
) -> ConductResult | None:
    if impl_report is not None:
        flags = impl_report.get("flags", {})
        if flags.get("blocked") is True:
            detail = (
                flags.get("explanation")
                or impl_report.get("summary")
                or "implementer reported blocked"
            )
            state["status"] = "blocked"
            state["blocker"] = f"Phase {phase.label} blocked by implementer: {detail}"
            state["last_summary"] = state["blocker"]
            _persist_state(opts, state)
            return ConductResult(
                status="blocked",
                state=state,
                summary=state["blocker"],
                diagnostic=str(detail),
            )

    if test_report is not None:
        flags = test_report.get("flags", {})
        clarification = flags.get("needs_impl_clarification")
        if flags.get("blocked") is True or clarification:
            detail = (
                clarification
                or test_report.get("coverage_summary")
                or "test-writer reported blocked"
            )
            state["status"] = "blocked"
            state["blocker"] = f"Phase {phase.label} blocked by test-writer: {detail}"
            state["last_summary"] = state["blocker"]
            _persist_state(opts, state)
            return ConductResult(
                status="blocked",
                state=state,
                summary=state["blocker"],
                diagnostic=str(detail),
            )

    return None


def _resume_command(opts: ConductOptions) -> str:
    return _conduct_command(opts.plan_path, "--resume", resume_options=opts)


def _conduct_command(
    plan_path: str | Path,
    action: Literal["--resume", "--abort-run"] | None = None,
    *,
    resume_options: ConductOptions | None = None,
) -> str:
    args = ["/conduct", *([action] if action else []), str(plan_path)]
    if action != "--resume" or resume_options is None:
        return shlex.join(args)
    opts = resume_options
    for flag, enabled in (
        ("--autonomous", opts.autonomous),
        ("--no-tests", opts.no_tests),
        ("--no-progress-detection", opts.no_progress_detection),
        ("--run-ci-parity", opts.run_ci_parity),
        ("--skip-ci-parity", opts.skip_ci_parity),
    ):
        if enabled:
            args.append(flag)
    for flag, value, default in (
        ("--test-cmd", opts.test_cmd_override or None, None),
        ("--test-timeout", opts.test_timeout, ConductOptions.test_timeout),
        ("--max-iterations", opts.max_iterations, ConductOptions.max_iterations),
        (
            "--max-iterations-ceiling",
            opts.max_iterations_ceiling,
            ConductOptions.max_iterations_ceiling,
        ),
        ("--stall-threshold", opts.stall_threshold, ConductOptions.stall_threshold),
        ("--max-phases", opts.max_phases, None),
        ("--ci-cmd", opts.ci_cmd, None),
    ):
        if value != default:
            args.extend((flag, str(value)))
    return shlex.join(args)


def _run_phase(
    opts: ConductOptions,
    state: dict,
    phase: Phase,
    command_advisory: tuple[str, ...] = (),
    autonomous: bool = False,
) -> ConductResult:
    if state.get("current_phase_title") != phase.title:
        state["iteration_count"] = 0
        state["stall_signatures"] = []
        state["stall_count"] = 0
    state["current_phase_title"] = phase.title
    # Keep on-disk phase_index aligned with the number of already-completed
    # phases so external readers see a live counter that matches SKILL.md's
    # documented schema.
    state["phase_index"] = len(state.get("completed_phases") or [])
    probe_notes: list[str] = []
    test_cmd = _resolve_test_cmd(opts, phase, notes=probe_notes)
    probe_warnings = [f"  Warning: {note}" for note in probe_notes]
    if test_cmd is None and not opts.no_tests:
        resume = _resume_command(opts)
        blocker = (
            f"Phase {phase.label} has no test command. Choose one way to resume:\n"
            f"- Pass --test-cmd: {resume} --test-cmd '<cmd>'\n"
            f"- Add a **Test command:** slot, then resume: {resume}\n"
            f"- Explicitly skip tests: {resume} --no-tests"
        )
        blocker = "\n".join((*probe_warnings, blocker))
        # Deduplicate warnings already in the advisory, preserving the resume text.
        summary = "\n".join(
            dict.fromkeys(
                (*command_advisory, *blocker.split("\n", len(probe_warnings)))
            )
        )
        state["status"] = "awaiting_user"
        state["blocker"] = blocker
        state["last_summary"] = summary
        _persist_state(opts, state)
        if opts.on_handback:
            opts.on_handback(state)
        return ConductResult(
            status="awaiting_user",
            state=state,
            summary=summary,
            next_command=f"Run: {resume}",
        )
    if probe_warnings:
        print("\n".join(probe_warnings), file=sys.stderr)
    tests_status: TestsStatus = "skipped" if test_cmd is None else "passed"
    state["blocker"] = None
    _persist_state(opts, state)

    strategy, strategy_reason = _spawn_strategy(phase)
    base_sha = _phase_baseline(state)

    iteration = 0
    prior_diff = ""
    test_failures = ""
    respawn_role = "implementer"  # may flip to test-writer for one iteration

    while True:
        req = SpawnRequest(
            role=respawn_role,
            plan_path=str(opts.plan_path),
            phase_position=phase.position,
            phase_label=phase.label,
            phase_title=phase.title,
            iteration=iteration,
            base_sha=base_sha,
            prior_diff=prior_diff,
            test_failures=test_failures,
        )

        # On the first iteration we may also spawn the test-writer (parallel
        # or sequential per strategy). For fix-loop iterations we only respawn
        # one role per the SKILL.md algorithm.
        impl_text: str | None = None
        test_text: str | None = None

        if iteration == 0:
            impl_text = opts.spawn(req)
            if strategy == "parallel":
                test_req = SpawnRequest(
                    role="test-writer",
                    plan_path=req.plan_path,
                    phase_position=req.phase_position,
                    phase_label=req.phase_label,
                    phase_title=req.phase_title,
                    iteration=0,
                    base_sha=req.base_sha,
                )
                test_text = opts.spawn(test_req)
            else:
                test_req = SpawnRequest(
                    role="test-writer",
                    plan_path=req.plan_path,
                    phase_position=req.phase_position,
                    phase_label=req.phase_label,
                    phase_title=req.phase_title,
                    iteration=0,
                    base_sha=req.base_sha,
                )
                test_text = opts.spawn(test_req)
        else:
            text = opts.spawn(req)
            if respawn_role == "implementer":
                impl_text = text
            else:
                test_text = text

        # Parse reports (every text we got).
        try:
            if impl_text is not None:
                impl_report = parse_report(impl_text, "implementer")
            else:
                impl_report = None
            if test_text is not None:
                test_report = parse_report(test_text, "test-writer")
            else:
                test_report = None
        except SchemaError as exc:
            state["status"] = "schema_error"
            state["blocker"] = str(exc)
            _persist_state(opts, state)
            return ConductResult(
                status="schema_error",
                state=state,
                summary=f"phase {phase.label} schema error: {exc}",
                diagnostic=str(exc),
            )

        block_result = _worker_blocker_result(
            opts, state, phase, impl_report=impl_report, test_report=test_report
        )
        if block_result is not None:
            return block_result

        # Step 5: run tests.
        result = (
            opts.test_runner(test_cmd, opts.test_timeout, opts.repo_root)
            if test_cmd is not None
            else None
        )
        if result is None or (result.returncode == 0 and not result.timed_out):
            warnings = probe_notes.copy()
            validation_result = _run_validation_if_present(opts, state, phase, warnings)
            if validation_result is not None:
                return validation_result
            try:
                commit_outcome = _commit_phase(
                    opts, state, phase, base_sha, tests_status, warnings
                )
            except _CommitHookFailure as exc:
                exc.test_cmd = test_cmd
                exc.tests_status = tests_status
                exc.probe_notes = probe_notes
                raise
            if commit_outcome.status != "running":
                return commit_outcome
            if autonomous:
                return commit_outcome
            return _handback(
                opts,
                state,
                phase,
                tests_status,
                iteration,
                strategy,
                strategy_reason,
                warnings,
            )

        # Step 6: fix loop. Observe the failure signature before the helper
        # owns the increment; this matches the legacy increment position.
        failing_tests = _extract_failing_tests_from_output(result.output)
        signature = iteration_signature(
            failing_tests, compute_staged_diff_stat(opts.repo_root)
        )
        bound = _check_iteration_bound(state, opts, signature)
        _persist_state(opts, state)
        if bound is not None:
            bound.diagnostic = _diagnostic_tail(result.output)
            return bound

        # Capture staged diff, reset index, then choose respawn role.
        prior_diff = _staged_diff(opts.repo_root)
        flag_mismatch = bool(
            impl_report
            and impl_report.get("flags", {}).get("test_contract_mismatch") is True
        )
        if not flag_mismatch:
            _reset_index(opts.repo_root)
        test_failures = _summarize_failure_output(result.output)
        respawn_role = "test-writer" if flag_mismatch else "implementer"
        iteration = state["iteration_count"]


# One phase's findings may use at most this much of the state file's
# _MAX_LEGACY_STATE_BYTES read cap, so one oversized review cannot crowd out
# the rest of the run's state.
_MAX_REVIEWER_FINDINGS_BYTES = 64 * 1024
# The indented state encoder recurses once per nesting level, so a row the
# parser accepts can still overflow the stack when the phase is saved.
_MAX_REVIEWER_FINDINGS_DEPTH = 32


def _json_depth_exceeds(value: object, limit: int) -> bool:
    stack = [(value, 1)]
    while stack:
        node, depth = stack.pop()
        if isinstance(node, (list, dict)):
            if depth > limit:
                return True
            children = node.values() if isinstance(node, dict) else node
            stack.extend((child, depth + 1) for child in children)
    return False


def validate_reviewer_findings(findings: object) -> list | None:
    """Return ``findings`` when every row is an object with string
    ``category``, ``severity`` and ``finding`` and a ``suggestion`` that is a
    string, null or absent, the list nests at most
    ``_MAX_REVIEWER_FINDINGS_DEPTH`` levels and encodes as strict JSON (no
    NaN or Infinity, the state writer's encoding, and no lone surrogate)
    within ``_MAX_REVIEWER_FINDINGS_BYTES``; else None (no validated review).
    Never raises."""
    if not isinstance(findings, list):
        return None
    if _json_depth_exceeds(findings, _MAX_REVIEWER_FINDINGS_DEPTH):
        return None
    for row in findings:
        if not isinstance(row, dict):
            return None
        for key in ("category", "severity", "finding"):
            if not isinstance(row.get(key), str):
                return None
        if not isinstance(row.get("suggestion"), (str, type(None))):
            return None
    try:
        encoded = _strict_json(findings)
    except ValueError:
        return None
    if len(encoded.encode()) > _MAX_REVIEWER_FINDINGS_BYTES:
        return None
    return findings


def reviewer_findings_from_report(
    text: str, phase_position: int, phase_label: str
) -> list | None:
    """SKILL.md Step 7: the reviewer's validated findings, or None when the
    report is malformed, names another phase, or has a malformed row.

    Never raises: the review is advisory, so a report the JSON parser
    rejects (an over-long integer, nesting past the recursion limit) means
    no validated review rather than a stopped phase."""
    try:
        report = parse_report(text, "reviewer")
    except (SchemaError, ValueError, RecursionError):
        return None
    if (
        report["phase_position"] != phase_position
        or report["phase_label"] != phase_label
    ):
        return None
    return validate_reviewer_findings(report["findings"])


def record_completed_phase(
    state: dict, completed: dict, reviewer_findings: object = None
) -> None:
    """SKILL.md Step 8: record one phase entry with its reviewer findings.

    The entry replaces an existing one at the same document ``index`` and
    ``label`` (a resumed phase), otherwise it is appended, so two phases that
    share a label or a sha stay distinct. ``phase_index`` is set to the
    number of completed entries. The caller saves state afterwards.
    """
    findings = validate_reviewer_findings(reviewer_findings)
    if findings is not None:
        completed["reviewer_findings"] = (
            findings if completed["commit_sha"] is not None else None
        )
    phases = state.setdefault("completed_phases", [])
    for index, entry in enumerate(phases):
        if (
            isinstance(entry, dict)
            and entry.get("index") == completed["index"]
            and entry.get("label") == completed["label"]
        ):
            phases[index] = completed
            break
    else:
        phases.append(completed)
    state["phase_index"] = len(phases)


def _commit_phase(
    opts: ConductOptions,
    state: dict,
    phase: Phase,
    base_sha: str,
    tests_status: TestsStatus,
    warnings: list[str],
    reviewer_findings: list | None = None,
) -> ConductResult:
    """Step 8: rogue-commit detection + boundary commit.

    Returns ConductResult with status='running' on success (caller continues to
    handback), or a terminal status on rogue/hook failure.
    """
    head_now = _head_sha(opts.repo_root)
    if head_now != base_sha:
        state["status"] = "awaiting_user"
        state["blocker"] = "rogue commit"
        completed = {
            "index": phase.position,
            "label": phase.label,
            "title": phase.title,
            # HEAD has advanced to head_now by the subagent's rogue commit.
            # Leave commit_sha=None to signal "conductor did not itself
            # commit" (harness tests and state readers rely on this), but the
            # baseline for any later phase walks back to a concrete SHA via
            # `_phase_baseline`'s skip-None rule.
            "commit_sha": None,
            "rogue_commit_sha": head_now,
            "tests": f"{tests_status}-but-rogue",
            "iterations": state["iteration_count"],
        }
        record_completed_phase(state, completed, reviewer_findings)
        _persist_state(opts, state)
        return ConductResult(
            status="awaiting_user",
            state=state,
            summary=f"phase {phase.label}: rogue commit {head_now}",
            diagnostic=f"subagent committed {head_now}; conductor refused to stack a second commit",
        )

    if not _staged_diff(opts.repo_root):
        warnings.append("no staged changes; skipping commit")
        completed = {
            "index": phase.position,
            "label": phase.label,
            "title": phase.title,
            # HEAD is unchanged; record it so the next phase's baseline
            # falls back to the correct SHA rather than None.
            "commit_sha": head_now,
            "tests": tests_status,
            "iterations": state["iteration_count"],
            "no_op": True,
        }
        record_completed_phase(state, completed, reviewer_findings)
        state.pop("resume_base_sha", None)
        _persist_state(opts, state)
        return ConductResult(status="running", state=state, summary="")

    commit_msg = f"conduct: phase {phase.label} — {phase.title}"
    trailers = (
        "Conducted-By: codex "
        f"(skill: conduct, plan: {opts.plan_path}, phase: {phase.label})"
    )
    if tests_status == "skipped":
        reason = (
            "test-command probe timed out"
            if probe_timed_out(warnings)
            else "no test command"
        )
        trailers = f"Tests: skipped ({reason})\n{trailers}"
    staged_paths = _staged_paths(opts.repo_root)
    proc = _git(
        ["commit", "-m", commit_msg, "-m", trailers], opts.repo_root, check=False
    )
    if proc.returncode != 0:
        modified_paths = _tracked_modified_paths(opts.repo_root)
        if modified_paths:
            if staged_paths and set(modified_paths).issubset(set(staged_paths)):
                warnings.append(
                    "pre-commit hook modified files; re-staged and retrying"
                )
                _git(["add", "-u", "--", *staged_paths], opts.repo_root, check=False)
                proc = _git(
                    ["commit", "-m", commit_msg, "-m", trailers],
                    opts.repo_root,
                    check=False,
                )
            else:
                state["status"] = "awaiting_user"
                state["blocker"] = (
                    f"Phase {phase.label} pre-commit modified files outside the staged set"
                )
                state["last_summary"] = state["blocker"]
                _persist_state(opts, state)
                return ConductResult(
                    status="awaiting_user",
                    state=state,
                    summary=state["blocker"],
                    next_command=f"Run: {_resume_command(opts)}",
                    diagnostic=_diagnostic_tail(
                        "Modified tracked files after failed commit:\n"
                        + "\n".join(modified_paths)
                        + "\n\nOriginally staged files:\n"
                        + "\n".join(staged_paths or ["<none>"])
                    ),
                )
    if proc.returncode != 0:
        # Pre-commit hook failure → route into fix loop.
        hook_output = proc.stdout + proc.stderr
        signature = iteration_signature(
            _extract_failing_hook_ids(hook_output),
            compute_staged_diff_stat(opts.repo_root),
        )
        bound = _check_iteration_bound(state, opts, signature)
        _persist_state(opts, state)
        if bound is not None:
            bound.diagnostic = _diagnostic_tail(hook_output)
            return bound
        raise _CommitHookFailure(
            output=hook_output, reviewer_findings=reviewer_findings
        )

    new_head = _head_sha(opts.repo_root)
    completed = {
        "index": phase.position,
        "label": phase.label,
        "title": phase.title,
        "commit_sha": new_head,
        "tests": tests_status,
        "iterations": state["iteration_count"],
    }
    record_completed_phase(state, completed, reviewer_findings)
    # The next phase uses this phase's commit as its baseline.
    state.pop("resume_base_sha", None)
    _persist_state(opts, state)
    return ConductResult(status="running", state=state, summary="")


class _CommitHookFailure(Exception):
    test_cmd: str | None
    tests_status: TestsStatus
    probe_notes: list[str]

    def __init__(self, output: str, reviewer_findings: list | None = None) -> None:
        self.output = output
        self.reviewer_findings = reviewer_findings


def _handback(
    opts: ConductOptions,
    state: dict,
    phase: Phase,
    test_status: str,
    iteration: int,
    strategy: str,
    strategy_reason: str,
    warnings: list[str],
) -> ConductResult:
    state["status"] = "awaiting_user"
    summary = (
        f"Phase {phase.label}: {phase.title}\n"
        f"  Spawn: {strategy} ({strategy_reason})\n"
        f"  Tests: {test_status}\n"
        f"  Iterations: {iteration}\n"
        + ("".join(f"  Warning: {w}\n" for w in warnings) if warnings else "")
    )
    state["last_summary"] = summary
    _persist_state(opts, state)
    result = ConductResult(
        status="awaiting_user",
        state=state,
        summary=summary,
        next_command=f"Run: {_resume_command(opts)}",
    )
    if opts.on_handback:
        opts.on_handback(state)
    return result


# ---------------------------------------------------------------------------
# Top-level entry
# ---------------------------------------------------------------------------


def _ci_parity_already_consumed(
    opts: ConductOptions, state: dict, app_check_required: bool, *, head_sha: str | None
) -> ConductResult:
    _finish_or_hold(state, app_check_required, head_sha=head_sha)
    _persist_state(opts, state)
    return _terminal_result(
        opts, state, "All phases complete (ci-parity already consumed)"
    )


def conduct(opts: ConductOptions) -> ConductResult:
    """Run preflight, then walk phases according to the selected mode.

    Legacy mode runs one phase and hands back. Autonomous mode keeps the same
    lock acquisition and advances through every unfinished phase until complete
    or until a hard-stop result is returned.
    """
    _validate_options(opts)
    sp = _state_path(opts)
    try:
        lock = _state_lock(opts)
    except UnsafeConductPathError:
        return _conduct_path_result("preflight_fail", "unsafe conduct state path", sp)
    with lock:
        state_exists = sp.exists()
        state = {}
        if state_exists:
            try:
                stored_state = json.loads(_safe_read_state_text(sp))
                state = _normalize_loaded_state(_migrate_loaded_state(stored_state))
            except RuntimeError as exc:
                return ConductResult(
                    status="preflight_fail",
                    state={},
                    summary="state file requires newer loader",
                    diagnostic=str(exc),
                )
            if opts.resume:
                if not _state_path_matches_plan(state, opts):
                    return _state_mismatch_result(opts, state, "<not checked>")
                if state["status"] == "paused":
                    restore_result = _restore_paused_stash(opts, stored_state)
                    if restore_result is not None:
                        return restore_result
                    state["paused_stash_rev"] = stored_state["paused_stash_rev"]
            if not state.get("plan_id"):
                state["plan_id"] = _compute_cross_runtime_plan_id(opts.plan_path)
            state["state_author"] = "codex"
            state["autonomous"] = opts.autonomous or bool(state.get("autonomous"))

        awaiting_ci = state.get("status") == "awaiting_ci_parity"
        if (
            state.get("status") == "paused"
            and not opts.resume
            and not opts.plan_path.exists()
        ):
            return _resume_required_result(opts, state)

        legacy_skip = (
            awaiting_ci
            and opts.skip_ci_parity
            and not opts.resume
            and not isinstance(state.get("app_check"), dict)
            and not state.get("ci_parity_owed")
        )
        snapshot = _preflight_plan(opts, state, legacy_skip=legacy_skip)
        if isinstance(snapshot, ConductResult):
            return snapshot
        plan_hash = snapshot.plan_hash
        app_check_required = snapshot.app_check_required
        all_phases = parse_phases(snapshot.text)
        if state_exists:
            if (
                not opts.resume
                and not (legacy_skip and not app_check_required)
                and not _state_matches_plan(
                    state, opts, plan_hash, snapshot.unmasked_hash
                )
            ):
                return _state_mismatch_result(opts, state, plan_hash)
        else:
            state = _bootstrap_from_legacy_state(opts, plan_hash) or _init_state(
                opts, plan_hash
            )

        phases, prefix_error = _phase_window(state, all_phases)
        if prefix_error is not None:
            return _phase_prefix_mismatch_result(
                opts, state, prefix_error, app_check_required=app_check_required
            )
        if awaiting_ci and not (opts.resume or opts.skip_ci_parity):
            return _awaiting_ci_parity_needs_resume(state)
        if state_exists and not awaiting_ci and not opts.resume:
            return _resume_required_result(opts, state)
        _rebind_completed_positions(state, phases)

        phases_done = len(phases) == len(state["completed_phases"])
        head_sha = None
        ci_settled = False
        if (
            not (
                app_check_required or opts.skip_ci_parity or state.get("ci_parity_owed")
            )
            and not (phases_done and (opts.run_ci_parity or opts.autonomous))
            and _ci_parity_is_unsettled(state)
        ):
            _keep_ci_parity_request(opts, state, phases_done)
            awaiting_ci = state["status"] == "awaiting_ci_parity"
        if app_check_required or state.get("ci_parity_owed"):
            head_sha = _head_sha(opts.repo_root)
            if app_check_required:
                state["plan_content_hash"] = plan_hash
                _prepare_app_check(state, phases_done=phases_done, head_sha=head_sha)
            opts, ci_settled = _reopen_ci_parity(
                opts,
                state,
                app_check_required=app_check_required,
                phases_done=phases_done,
                head_sha=head_sha,
            )
        if state.get("ci_parity_owed"):
            if state["status"] == "complete":
                state.update(status="running", blocker=None)
            _persist_state(opts, state)
        if not app_check_required:
            state.pop("app_check", None)

        if awaiting_ci:
            if not phases_done and opts.resume:
                # The outstanding request belongs to the HEAD before these phases.
                _withdraw_ci_parity_request(state)
                if not opts.skip_ci_parity:
                    opts = replace(opts, run_ci_parity=True)
            elif not phases_done and opts.skip_ci_parity:
                return _resume_required_result(opts, state)
            elif state["status"] == "awaiting_ci_parity":
                if opts.resume and not opts.skip_ci_parity:
                    state["plan_content_hash"] = plan_hash
                return _preflight_ci_parity_resume(
                    opts, state, app_check_required, head_sha=head_sha
                )

        if state_exists and opts.resume:
            state["plan_content_hash"] = plan_hash
            state["resume_base_sha"] = head_sha or _head_sha(opts.repo_root)
            if state.get("status") not in {"complete", "ci_failed"}:
                state["status"] = "running"
            _persist_state(opts, state)

        if phases_done and app_check_required and opts.skip_ci_parity:
            state["phase_index"] = len(phases)
            return _dispatch_ci_parity_if_eligible(
                opts, state, app_check_required, head_sha=head_sha
            )

        if ci_settled and app_check_is_open(state):
            state["phase_index"] = len(phases)
            return _ci_parity_already_consumed(
                opts, state, app_check_required, head_sha=head_sha
            )

        max_phases_cap = (
            opts.max_phases if opts.max_phases is not None else len(phases) + 1
        )
        command_advisory: tuple[str, ...] = ()
        if not opts.no_tests:
            missing_slots = [
                f"{p.label} ({p.title})"
                for p in phases[len(state.get("completed_phases", [])) :]
                if not p.test_command
            ]
            advisory_notes: list[str] = []
            if missing_slots and _resolve_test_cmd(opts, notes=advisory_notes) is None:
                command_advisory = (
                    "Unfinished phases with no test command: "
                    + ", ".join(missing_slots),
                    *(f"  Warning: {note}" for note in advisory_notes),
                )
                print("\n".join(command_advisory), file=sys.stderr)

        while True:
            # phase_index in state is the count of completed phases.
            idx = len(state.get("completed_phases", []))
            if idx >= max_phases_cap:
                state["status"] = "blocked"
                state["blocker"] = f"max_phases ceiling hit ({max_phases_cap})"
                state["last_summary"] = state["blocker"]
                _persist_state(opts, state)
                return ConductResult(
                    status="blocked", state=state, summary=state["blocker"]
                )
            if idx >= len(phases):
                break

            phase = phases[idx]
            head_sha = None
            _drop_app_check_pass(state)
            _reset_ci_parity_for_phase(state)
            try:
                result = _run_phase(
                    opts,
                    state,
                    phase,
                    command_advisory=command_advisory,
                    autonomous=opts.autonomous,
                )
            except _CommitHookFailure as hook_fail:
                # Re-enter the loop with hook output as the failure context.
                result = _retry_after_hook_failure(
                    opts,
                    state,
                    phase,
                    hook_fail.output,
                    test_cmd=hook_fail.test_cmd,
                    tests_status=hook_fail.tests_status,
                    probe_notes=hook_fail.probe_notes,
                    reviewer_findings=hook_fail.reviewer_findings,
                    autonomous=opts.autonomous,
                )
            if result.status != "running":
                return result
            if not opts.autonomous:
                return _handback(
                    opts,
                    state,
                    phase,
                    state["completed_phases"][-1]["tests"],
                    state.get("iteration_count", 0),
                    "sequential",
                    "legacy-loop-fallback",
                    [],
                )

        state["phase_index"] = len(phases)
        if ci_settled or (
            not app_check_required
            and not state.get("ci_parity_owed")
            and state.get("ci_parity_dispatched")
            and state.get("status") == "complete"
        ):
            return _ci_parity_already_consumed(
                opts, state, app_check_required, head_sha=head_sha
            )
        return _dispatch_ci_parity_if_eligible(
            opts, state, app_check_required, head_sha=head_sha
        )


def _retry_after_hook_failure(
    opts: ConductOptions,
    state: dict,
    phase: Phase,
    hook_output: str,
    *,
    test_cmd: str | None,
    tests_status: TestsStatus,
    probe_notes: list[str],
    reviewer_findings: list | None = None,
    autonomous: bool = False,
) -> ConductResult:
    """Respawn implementer with hook output as test_failures, then re-enter.

    SKILL.md Step 8: pre-commit hook failure routes back into Step 6 as a
    fix-loop iteration. iteration_count was already incremented before raising.
    ``reviewer_findings`` is the review the failed commit carried, recorded
    with whichever retry commits the phase.
    """
    base_sha = _phase_baseline(state)
    iteration = state["iteration_count"]
    prior_diff = _staged_diff(opts.repo_root)
    _reset_index(opts.repo_root)
    failure_context = _summarize_failure_output(hook_output)

    respawn_role = "implementer"
    while True:
        req = SpawnRequest(
            role=respawn_role,
            plan_path=str(opts.plan_path),
            phase_position=phase.position,
            phase_label=phase.label,
            phase_title=phase.title,
            iteration=iteration,
            base_sha=base_sha,
            prior_diff=prior_diff,
            test_failures=failure_context,
        )
        text = opts.spawn(req)
        try:
            report = parse_report(text, respawn_role)
        except SchemaError as exc:
            state["status"] = "schema_error"
            state["blocker"] = str(exc)
            _persist_state(opts, state)
            return ConductResult(status="schema_error", state=state, summary=str(exc))
        block_result = _worker_blocker_result(
            opts,
            state,
            phase,
            impl_report=report if respawn_role == "implementer" else None,
            test_report=report if respawn_role == "test-writer" else None,
        )
        if block_result is not None:
            return block_result
        # SKILL.md Step 6: if implementer flagged test_contract_mismatch, the
        # next iteration respawns the test-writer instead.
        next_respawn_role = "implementer"
        if respawn_role == "implementer" and report.get("flags", {}).get(
            "test_contract_mismatch"
        ):
            next_respawn_role = "test-writer"

        # Tests
        if test_cmd is not None:
            result = opts.test_runner(test_cmd, opts.test_timeout, opts.repo_root)
            if result.returncode != 0 or result.timed_out:
                signature = iteration_signature(
                    _extract_failing_tests_from_output(result.output),
                    compute_staged_diff_stat(opts.repo_root),
                )
                bound = _check_iteration_bound(state, opts, signature)
                _persist_state(opts, state)
                if bound is not None:
                    bound.diagnostic = _diagnostic_tail(result.output)
                    return bound
                prior_diff = _staged_diff(opts.repo_root)
                if next_respawn_role != "test-writer":
                    _reset_index(opts.repo_root)
                failure_context = _summarize_failure_output(result.output)
                iteration = state["iteration_count"]
                respawn_role = next_respawn_role
                continue
        warnings = probe_notes.copy()
        validation_result = _run_validation_if_present(opts, state, phase, warnings)
        if validation_result is not None:
            return validation_result

        try:
            commit_outcome = _commit_phase(
                opts,
                state,
                phase,
                base_sha,
                tests_status,
                warnings,
                reviewer_findings,
            )
        except _CommitHookFailure as exc:
            prior_diff = _staged_diff(opts.repo_root)
            _reset_index(opts.repo_root)
            failure_context = _summarize_failure_output(exc.output)
            iteration = state["iteration_count"]
            respawn_role = "implementer"
            continue
        if commit_outcome.status != "running":
            return commit_outcome
        if autonomous:
            return commit_outcome
        return _handback(
            opts,
            state,
            phase,
            tests_status,
            iteration,
            "sequential",
            "post-hook-fix",
            warnings,
        )


# ---------------------------------------------------------------------------
# Pause / abort helpers
# ---------------------------------------------------------------------------


def pause_phase(opts: ConductOptions) -> ConductResult:
    """`--pause-phase`: stash work, mark state paused, exit."""
    sp = _state_path(opts)
    try:
        _ensure_safe_conduct_dir(opts.repo_root)
        _ensure_safe_fs_path(sp, expect_dir=False)
    except UnsafeConductPathError:
        return _conduct_path_result("blocked", "unsafe conduct state path", sp)
    if not sp.exists():
        return ConductResult(status="awaiting_user", state={}, summary="no active run")
    lock = StateLock(str(sp.with_suffix(sp.suffix + ".lock")))
    with lock:
        state = json.loads(_safe_read_state_text(sp))
        label = state.get("current_phase_title", "?")
        msg = f"conduct-pause-phase-{label}"
        before_stash_rev = _latest_stash_rev(opts.repo_root)
        stash_proc = _git(
            ["stash", "push", "-u", "-m", msg, "--", ".", ":(exclude).conduct"],
            opts.repo_root,
            check=False,
        )
        if stash_proc.returncode != 0:
            return ConductResult(
                status="blocked",
                state=state,
                summary="failed to stash paused phase work",
                diagnostic=_diagnostic_tail(
                    (stash_proc.stdout or "") + (stash_proc.stderr or "")
                ),
            )
        state["status"] = "paused"
        after_stash_rev = _latest_stash_rev(opts.repo_root)
        state["paused_stash_rev"] = (
            after_stash_rev if after_stash_rev != before_stash_rev else ""
        )
        _persist_state(opts, state)
        return ConductResult(status="paused", state=state, summary=f"paused: {msg}")


def abort_run(opts: ConductOptions) -> ConductResult:
    """Delete the state under its lock."""
    sp = _state_path(opts)
    lockfile = sp.with_suffix(sp.suffix + ".lock")
    lockdir = lockfile.with_suffix(lockfile.suffix + ".lockdir")
    try:
        _ensure_safe_conduct_dir(opts.repo_root)
        _ensure_safe_fs_path(sp, expect_dir=False)
        _ensure_safe_fs_path(lockfile, expect_dir=False)
        _ensure_safe_fs_path(lockdir, expect_dir=True)
        with StateLock(lockfile):
            sp.unlink(missing_ok=True)
    except UnsafeConductPathError:
        return _conduct_path_result("blocked", "unsafe conduct state path", sp)
    except LockError as exc:
        return ConductResult(
            status="blocked",
            state={},
            summary="conduct state lock unavailable",
            diagnostic=str(exc),
        )
    return ConductResult(status="aborted", state={}, summary="state deleted")
