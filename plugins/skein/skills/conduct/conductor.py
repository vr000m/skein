"""In-process conductor implementation of the SKILL.md per-phase algorithm.

This module exists primarily as a deterministic test harness. Real /conduct
runs are driven by main Claude inlining the SKILL.md algorithm with the Agent
tool as the spawn primitive — but that path is impossible to unit-test because
``Agent`` calls cost real budget and produce non-deterministic output.

Here we factor the loop into a function with three injectable seams:

- ``spawn_fn(SpawnRequest) -> str`` — replaces the ``Agent`` tool. Receives a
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
import tempfile
import time
import warnings
from collections.abc import Callable
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal
from uuid import uuid4

from ci_parity import detect_ci_entrypoint
from fileutil import (
    atomic_write_result_file as _atomic_write_result_file,
)
from fileutil import (
    atomic_write_text,
    ensure_under_directory,
    open_regular_file,
    read_result_file,
    validate_plan_id,
)
from lock import LockError, StateLock
from marker import compute_plan_hash, marker_is_stale, read_marker, write_marker
from parser import Phase, files_overlap, parse_app_check, parse_phases
from progress import compute_staged_diff_stat, iteration_signature
from repo_probes import (
    justfile_has_recipe,
    makefile_has_target,
    package_json_has_script,
    probe_timed_out,
)
from runner import TestResult, run_tests
from schema import SchemaError, parse_report

# Plan-id derivations in this module are intentionally divergent:
#   _state_path()                       digests rel(plan_path, repo_root)  -> state-file naming, repo-scoped
#   _compute_cross_runtime_plan_id()    digests abs(plan_path)            -> cross-runtime handoff id (ci-parity gate)
#
# DO NOT use _state_path's digest for cross-runtime handoffs.
# DO NOT use _compute_cross_runtime_plan_id for state-file naming.
# See _compute_cross_runtime_plan_id's docstring for the worktree rationale.

# Runtime authorship for state files and locks. Claude-side conductor writes
# state-claude-<plan-stem>-<digest>.json; the Codex mirror writes
# state-codex-<...>. The two runtimes MUST NOT share a state file or lock; the
# author field on every state write is the diagnostics counterpart to this
# filename prefix.
_RUNTIME_AUTHOR = "claude"
_KNOWN_RUNTIME_AUTHORS = frozenset({"claude", "codex"})


# Module-level flag: emit the unknown-schema_version warning exactly once per
# Python process. Reset implicitly on a fresh process (e.g. a new --resume).
_UNKNOWN_SCHEMA_VERSION_WARNED: bool = False


# Current state schema version, stamped on every save by ``_persist_state``
# unless the file already carries a newer integer version, which is kept.
# Versions 1 and 2 (and an absent version) load unchanged; a newer version
# loads the known subset with a one-shot warning.
_STATE_SCHEMA_VERSION = 3

# The largest stored ``schema_version`` read as a version: at most 15 digits,
# the bound the gauntlet ledger readers apply, so jq and bash still read it
# exactly. A larger integer is not a version, like a non-integer.
_MAX_SCHEMA_VERSION = 10**15 - 1

# Statuses a state file can carry on disk.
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

# Statuses only a ConductResult can carry; never written to state.
RESULT_ONLY_STATUSES = frozenset({"aborted", "preflight_fail"})

# Exactly the top-level keys this conductor assigns, plus the nested
# completed_phases[].reviewer_findings entry-key. Future versions add only
# optional fields or fields with documented safe defaults; required-semantics
# fields need ``incompatible_with_pre_vN: true``, which older loaders
# hard-fail on.
STATE_FIELDS = frozenset(
    {
        "app_check",
        "base_sha",
        "blocker",
        "ci_parity_dispatched",
        "ci_parity_missing_resume_count",
        "ci_parity_owed",
        "ci_parity_request",
        "ci_parity_request_written_at",
        "ci_parity_result",
        "ci_parity_skipped",
        "completed_phases",
        "completed_phases[].reviewer_findings",
        "current_phase_title",
        "iteration_count",
        "last_summary",
        "last_updated",
        "phase_index",
        "plan_content_hash",
        "plan_id",
        "plan_path",
        "resume_base_sha",
        "schema_version",
        "session_id",
        "stall_count",
        "stall_signatures",
        "state_author",
        "status",
    }
)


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
    """Payload handed to the CI-parity worker dispatch seam.

    Mirrors the placeholders in ``ci-parity-prompt.md`` so a scripted spawner
    (test injection) can render the prompt and execute the command in-process,
    while production dispatch goes through the main-runtime orchestrator (which
    reads these fields off ``ConductResult.request`` and writes the worker's
    final JSON to ``<repo-root>/.conduct/ci-parity-result-<plan-id>.json`` via
    ``_write_ci_parity_result``).
    """

    plan_path: str
    base_sha: str
    head_sha: str
    ci_entrypoint_kind: str  # 'just' | 'make' | 'npm' | 'cargo' | 'override'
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
    # Progress-aware autonomous-runway cap. Default 8 leaves headroom for a
    # progressing phase while the legacy `max_iterations` (default 3) still
    # dominates when smaller (see startup validator in `_validate_options`).
    max_iterations_ceiling: int = 8
    # Stall threshold: N matching signatures in a row block the fix-loop with
    # blocker `stall_threshold exceeded`. Helper-call semantics: signature 1
    # → stall_count 0; signature 2 (matching) → stall_count 1; signature 3
    # (matching) → stall_count 2 → blocks at threshold 2.
    stall_threshold: int = 2
    # Disable progress detection (legacy behaviour). When True, signatures are
    # still computed but never counted as stalls.
    no_progress_detection: bool = False
    resume: bool = False
    on_handback: HandbackFn | None = None
    # Autonomous mode: when True, ``conduct()`` walks every unfinished phase in
    # a single Python process under one lock acquisition, only handing back on
    # a hard-stop (rogue commit, schema error, validation-cmd failure, stall,
    # iteration ceiling, max_phases cap). Default False preserves the legacy
    # one-phase-per-resume contract.
    autonomous: bool = False
    # Optional cap on total phases walked in autonomous mode. ``None`` is
    # resolved at ``conduct()`` entry to ``len(parsed_phases) + 1`` (the +1
    # leaves a single-iteration headroom; the cap fires before the (N+1)th
    # phase would enter ``_run_phase``). Resolution happens inline at
    # ``conduct()`` entry — NOT in ``__post_init__`` — because parsed phase
    # count is not known until after preflight + plan parsing.
    max_phases: int | None = None
    # Phase 3 ci-parity gate flags.
    #   run_ci_parity: enable the gate explicitly. Implied by autonomous=True.
    #   ci_cmd: override the detected CI entrypoint (e.g. "just ci", "make ci",
    #     or any user-supplied shell command).
    #   skip_ci_parity: resolve the gate with a skip summary; leaves result
    #     files on disk.
    #   ci_parity_spawn: test-only synchronous dispatch seam. When set, the
    #     gate runs the spawner inline and consumes the resulting JSON in the
    #     same Python turn (no lock release). Production runs leave this None
    #     and rely on the main-runtime orchestrator + result-file handoff.
    run_ci_parity: bool = False
    ci_cmd: str | None = None
    skip_ci_parity: bool = False
    ci_parity_spawn: CIParitySpawnFn | None = None
    # ``--no-tests``: allow a phase to proceed when no test command resolves
    # (SKILL.md Step 2b). A resolved command still runs. Per invocation only;
    # never persisted, so each ``--resume`` must pass it again.
    no_tests: bool = False


@dataclass
class ConductResult:
    status: str  # PERSISTED_STATUSES | RESULT_ONLY_STATUSES
    state: dict
    summary: str
    next_command: str | None = None
    diagnostic: str | None = None
    # Phase 3 ci-parity gate handoff fields (reserved now; populated only when
    # status == 'awaiting_ci_parity'). Defined here so the runtime orchestrator
    # can read them directly off the result without round-tripping state.
    next_action: str | None = None  # e.g. 'dispatch_ci_parity'
    request: dict | None = None  # ci-parity request payload (see Phase 3 spec)


def _validate_options(opts: ConductOptions) -> None:
    """Startup validator. Emits one warning per misconfiguration.

    Currently only checks ``stall_threshold >= max_iterations`` while progress
    detection is enabled — under that configuration the legacy cap will always
    fire before the stall threshold can, so the stall configuration is
    effectively dead (and probably a typo).
    """
    if not opts.no_progress_detection and opts.stall_threshold >= opts.max_iterations:
        warnings.warn(
            f"conduct: stall_threshold={opts.stall_threshold} is "
            f">= max_iterations={opts.max_iterations}; legacy cap will "
            "always fire first (stall detection effectively disabled).",
            RuntimeWarning,
            stacklevel=2,
        )


def _check_iteration_bound(
    state: dict,
    opts: ConductOptions,
    signature: str,
) -> ConductResult | None:
    """Single source of truth for ``iteration_count += 1`` and the dual-cap +
    stall check across all three fix-loop call sites.

    Semantics (helper-owns-increment invariant):

    1. ``state["iteration_count"] += 1`` — only place in the module.
    2. Push ``signature`` onto ``state["stall_signatures"]``, truncate to
       length 2 (oldest first).
    3. If the new entry equals the previous entry, ``state["stall_count"] +=
       1``; else reset ``state["stall_count"] = 0``.
    4. Return blocked ``ConductResult("stall_threshold exceeded", ...)`` if
       ``state["stall_count"] >= opts.stall_threshold`` (unless progress
       detection is disabled).
    5. Return blocked ``ConductResult("max_iterations_ceiling exceeded", ...)``
       if ``state["iteration_count"] > opts.max_iterations_ceiling``.
    6. Return blocked ``ConductResult("max_iterations exceeded (legacy)",
       ...)`` if ``state["iteration_count"] > opts.max_iterations``.
    7. Otherwise return ``None``.

    Call ORDER at each site MUST be: observe the failure (compute the
    signature from ``failing_tests`` + ``compute_staged_diff_stat``), then
    invoke this helper. This preserves byte-identical iteration_count
    semantics with today's code, where the bump always fires AFTER the failure
    is observable.
    """
    state["iteration_count"] = state.get("iteration_count", 0) + 1

    history = list(state.get("stall_signatures") or [])
    prev_sig = history[-1] if history else None
    history.append(signature)
    # Rolling window of length 2, oldest first.
    if len(history) > 2:
        history = history[-2:]
    state["stall_signatures"] = history

    if prev_sig is not None and signature == prev_sig:
        state["stall_count"] = state.get("stall_count", 0) + 1
    else:
        state["stall_count"] = 0

    # Stall threshold fires first (it represents "no progress", which is a
    # stronger signal than "ran out of attempts"). Disabled when
    # `no_progress_detection` is set.
    if not opts.no_progress_detection and state["stall_count"] >= opts.stall_threshold:
        state["status"] = "blocked"
        state["blocker"] = "stall_threshold exceeded"
        return ConductResult(
            status="blocked",
            state=state,
            summary=state["blocker"],
        )

    if state["iteration_count"] > opts.max_iterations_ceiling:
        state["status"] = "blocked"
        state["blocker"] = "max_iterations_ceiling exceeded"
        return ConductResult(
            status="blocked",
            state=state,
            summary=state["blocker"],
        )

    if state["iteration_count"] > opts.max_iterations:
        state["status"] = "blocked"
        state["blocker"] = "max_iterations exceeded (legacy)"
        return ConductResult(
            status="blocked",
            state=state,
            summary=state["blocker"],
        )

    return None


def _extract_failing_tests_from_output(output: str) -> list[str]:
    """Best-effort pytest failing-test extractor for the stall signature.

    Looks for lines emitted by pytest's failure summary (``FAILED <nodeid>``).
    Returns the sorted, de-duplicated list of node ids found, or ``[]`` if no
    such lines are present. The diff stat then carries the signal alone — a
    stalled implementer typically produces both an unchanged failing set AND
    an unchanged diff, so signature collision is preserved either way.
    """
    if not output:
        return []
    found: set[str] = set()
    for line in output.splitlines():
        stripped = line.strip()
        if stripped.startswith("FAILED "):
            # ``FAILED tests/x.py::test_y - AssertionError: ...``
            rest = stripped[len("FAILED ") :].strip()
            nodeid = rest.split(" ", 1)[0]
            if nodeid:
                found.add(nodeid)
    return sorted(found)


def _extract_failing_hook_ids(output: str) -> list[str]:
    """Best-effort pre-commit failing-hook-id extractor for the stall signature.

    pre-commit's per-hook summary lines look like ``ruff.....Failed`` or
    ``ruff-format.....Failed``. Captures the hook id before the dotted leader
    and returns sorted, de-duplicated ids. Returns ``[]`` if nothing parses —
    the diff stat then carries the signal alone.
    """
    if not output:
        return []
    found: set[str] = set()
    for line in output.splitlines():
        # pre-commit hook lines have the form '<hook-id>....Failed' (variable
        # dot count, with optional surrounding whitespace).
        stripped = line.strip()
        if "Failed" not in stripped or "." not in stripped:
            continue
        # Split on the first run of dots; the head is the hook id.
        head = stripped
        # Walk forward until we hit a '.'; everything to that point is the id.
        dot = head.find(".")
        if dot <= 0:
            continue
        candidate = head[:dot].strip()
        # Filter obvious non-ids (paths, file names with spaces).
        if not candidate or " " in candidate or "/" in candidate:
            continue
        # Skip anything that looks like a normal sentence (capitalised word
        # followed by lowercase prose) — hook ids are short kebab-case tokens.
        if len(candidate) > 64:
            continue
        # The tail must indicate failure.
        if "Failed" not in stripped[dot:]:
            continue
        found.add(candidate)
    return sorted(found)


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


def _reset_index(repo_root: Path) -> None:
    _git(["reset"], repo_root)


# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class PlanSnapshot:
    """The plan text that preflight validated. The hash, the phases and the App
    Check field that a run uses all describe this text."""

    text: str
    plan_hash: str
    app_check_required: bool


def _saved_run_has_app_check(opts: ConductOptions) -> bool:
    sp = _state_path(opts)
    if not sp.exists():
        return False
    state = json.loads(_safe_read_state_text(sp))
    return isinstance(state, dict) and isinstance(state.get("app_check"), dict)


def _plan_matches_snapshot(plan_path: Path, text: str) -> bool:
    try:
        return plan_path.read_bytes() == text.encode("utf-8")
    except FileNotFoundError:
        return False


def _is_reviewed_contract(text: str, plan_hash: object) -> bool:
    """True when ``text`` has a valid review marker over the contract that
    ``plan_hash`` names."""
    with tempfile.TemporaryDirectory() as tmp:
        # As in _preflight_plan: marker.py reads a path each time.
        copy = Path(tmp) / "plan.md"
        copy.write_bytes(text.encode("utf-8"))
        return marker_is_stale(copy) is False and compute_plan_hash(copy) == plan_hash


def _preflight_plan(opts: ConductOptions) -> PlanSnapshot | ConductResult:
    """Validate the plan, or describe the hard stop. The caller holds the state
    lock, because the saved app check decides whether a resume may refresh the
    review marker."""

    def refuse(summary: str, diagnostic: str | None = None) -> ConductResult:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary=summary,
            diagnostic=diagnostic or f"Run: /review-plan {opts.plan_path}",
        )

    changed = "plan changed during preflight"
    try:
        text = opts.plan_path.read_bytes().decode("utf-8")
    except FileNotFoundError:
        missing = f"plan not found: {opts.plan_path}"
        return refuse(missing, missing)

    # Marker hashing shells out to ``git hash-object``; state init does the
    # same. Fail fast here rather than with a FileNotFoundError deep in the
    # stack when ``git`` is missing from PATH.
    if shutil.which("git") is None:
        return refuse(
            "git not found on PATH",
            "`git` is required for marker hashing and commit; install git and retry.",
        )

    with tempfile.TemporaryDirectory() as tmp:
        # marker.py reads a path each time, so it gets a copy that nobody edits.
        copy = Path(tmp) / "plan.md"
        copy.write_bytes(text.encode("utf-8"))
        marker = read_marker(copy)
        if marker is None:
            return refuse("no review marker")
        app_check_required = parse_app_check(text) == "required"
        if marker_is_stale(copy):
            # Only a reviewed edit may turn an app check off.
            if not opts.resume or (
                not app_check_required and _saved_run_has_app_check(opts)
            ):
                return refuse("stale review marker")
            # A phase legitimately amended the contract section above the
            # marker (workspace edits below the marker do not affect the hash
            # by construction, so a stale marker on resume always means an
            # above-marker edit). Rewrite the marker in place rather than
            # forcing the user to re-run /review-plan: the user has already
            # committed to this plan by starting the run, and an interrupted
            # phase is not a good moment to demand a fresh review pass. Initial
            # runs (no --resume) keep the hard-stop — refreshing there would
            # silently bless drift between /review-plan and the first phase.
            old_iso, old_sha = marker
            new_sha = write_marker(copy)
            if not _plan_matches_snapshot(opts.plan_path, text):
                return refuse(changed)
            text = copy.read_bytes().decode("utf-8")
            opts.plan_path.write_bytes(text.encode("utf-8"))
            print(
                "conduct: review marker auto-refreshed on resume "
                f"(was {old_iso} @ {old_sha[:12]}, now @ {new_sha[:12]})",
                file=sys.stderr,
            )
        plan_hash = compute_plan_hash(copy)

    lint_check = opts.lint_check or (lambda: default_lint_check(opts.repo_root))
    lint_diag = lint_check()
    if not _plan_matches_snapshot(opts.plan_path, text):
        return refuse(changed)
    if lint_diag:
        return refuse(
            "pre-existing lint failure",
            "Tree has pre-existing lint/hook failures; fix them before running this skill\n"
            + lint_diag,
        )
    return PlanSnapshot(text, plan_hash, app_check_required)


def run_preflight(opts: ConductOptions) -> ConductResult | None:
    """Returns None on success, else a ConductResult describing the hard stop.

    Takes the state lock itself, so a caller that holds it gets the hard stop."""
    try:
        with _state_lock(opts):
            result = _preflight_plan(opts)
    except UnsafeConductPathError as exc:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="unsafe conduct state path",
            diagnostic=str(exc),
        )
    except LockError as exc:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="conduct state is locked",
            diagnostic=str(exc),
        )
    return result if isinstance(result, ConductResult) else None


# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------


class UnsafeConductPathError(RuntimeError):
    pass


class LegacyStateMigrationError(RuntimeError):
    """A legacy state file this runtime would carry over cannot be migrated."""


# Cap on legacy state-file size during migration. Bounds attacker-supplied
# JSON: a planted multi-GB file in `.conduct/` would otherwise OOM the load.
_MAX_LEGACY_STATE_BYTES = 1 * 1024 * 1024  # 1 MiB


def _ensure_safe_conduct_dir(repo_root: Path) -> Path:
    """Mirror of Codex `_ensure_safe_conduct_dir`: refuse `.conduct/` when it
    is a symlink or non-directory. Ports the path-safety helper that PR-cb05a15
    added on the Codex side."""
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


def _safe_read_legacy_state(path: Path) -> bytes | None:
    """Read the legacy state file without following a symlink, capped at
    `_MAX_LEGACY_STATE_BYTES`. Returns None only when nothing is at ``path``.

    Raises ``LegacyStateMigrationError`` for anything else that cannot be read
    in full: a symlink, a non-regular file, an open or read failure, or a file
    past the cap. Ownership is unknown until the file parses, so the file may
    hold this plan's completed phases and skipping it would restart them."""

    def unreadable(reason: object) -> LegacyStateMigrationError:
        return LegacyStateMigrationError(
            f"legacy conduct state {path} cannot be read: {reason}"
        )

    try:
        fd = open_regular_file(path)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise unreadable(exc) from exc
    try:
        if os.fstat(fd).st_size > _MAX_LEGACY_STATE_BYTES:
            raise LegacyStateMigrationError(
                f"legacy conduct state {path} exceeds the "
                f"{_MAX_LEGACY_STATE_BYTES}-byte read cap"
            )
        try:
            return os.read(fd, _MAX_LEGACY_STATE_BYTES)
        except OSError as exc:
            raise unreadable(exc) from exc
    finally:
        os.close(fd)


# `_state_path` is intentionally module-private but is also imported by tests
# in both the Claude and Codex mirrors as a stable test seam. Treat it as a
# semi-public path helper: rename only with a coordinated test update.
def _state_path(opts: ConductOptions) -> Path:
    try:
        rel_plan = (
            opts.plan_path.resolve().relative_to(opts.repo_root.resolve()).as_posix()
        )
    except ValueError:
        rel_plan = opts.plan_path.resolve().as_posix()
    digest = hashlib.sha1(rel_plan.encode("utf-8")).hexdigest()[:12]
    return (
        opts.repo_root
        / ".conduct"
        / f"state-{_RUNTIME_AUTHOR}-{opts.plan_path.stem}-{digest}.json"
    )


def _legacy_state_path(opts: ConductOptions) -> Path:
    """Pre-digest legacy path: `.conduct/state-<plan-stem>.json`."""
    return opts.repo_root / ".conduct" / f"state-{opts.plan_path.stem}.json"


def _pre_partition_state_path(opts: ConductOptions) -> Path:
    """Pre-runtime-partition legacy path: `.conduct/state-<plan-stem>-<digest>.json`.

    This was the active path before Phase 1 introduced runtime-author
    partitioning. The other runtime may still need to bootstrap from it, so
    callers MUST read non-destructively.
    """
    try:
        rel_plan = (
            opts.plan_path.resolve().relative_to(opts.repo_root.resolve()).as_posix()
        )
    except ValueError:
        rel_plan = opts.plan_path.resolve().as_posix()
    digest = hashlib.sha1(rel_plan.encode("utf-8")).hexdigest()[:12]
    return opts.repo_root / ".conduct" / f"state-{opts.plan_path.stem}-{digest}.json"


def _bootstrap_from_legacy_state(opts: ConductOptions) -> tuple[Path, dict] | None:
    """Non-destructively load a legacy state file as bootstrap input.

    Tries the pre-runtime-partition path first, then the pre-digest path.
    A path is skipped only when nothing is there, or when it parses as a JSON
    object ``_legacy_state_owner`` proves belongs to another plan or runtime.
    The first other entry is returned with its parsed state dict; if it
    cannot be read, parsed as a JSON object or attributed to this plan and
    runtime, ``LegacyStateMigrationError`` is raised, because its owner is
    unknown.

    The legacy file is NEVER renamed or deleted: the *other* runtime may
    still bootstrap from the same file. Each runtime persists its own
    runtime-specific state via `_persist_state` after bootstrap.
    """
    for legacy in (_pre_partition_state_path(opts), _legacy_state_path(opts)):
        raw = _safe_read_legacy_state(legacy)
        if raw is None:
            continue
        try:
            parsed = json.loads(raw.decode("utf-8", errors="strict"))
        except (UnicodeDecodeError, ValueError, RecursionError) as exc:
            raise LegacyStateMigrationError(
                f"legacy conduct state {legacy} is not valid JSON: {exc}"
            ) from exc
        if not isinstance(parsed, dict):
            raise LegacyStateMigrationError(
                f"legacy conduct state {legacy} is not a JSON object"
            )
        owner = _legacy_state_owner(parsed, opts)
        if owner == "foreign":
            continue
        if owner != "this":
            raise LegacyStateMigrationError(
                f"legacy conduct state {legacy} cannot be attributed: {owner}"
            )
        return legacy, parsed
    return None


def _legacy_state_owner(parsed: dict, opts: ConductOptions) -> str:
    """Return "foreign", "this" or why the legacy snapshot cannot be
    attributed.

    "foreign" needs proof: a ``state_author`` naming the other known runtime,
    or a ``plan_path`` that ``_resolve_recorded_plan`` resolves to another
    plan. An absent, null or empty value carries no owner, as in files
    written before the field existed. Anything else (a non-string value, an
    unknown author, a ``plan_path`` whose resolution raises) is
    unattributable, because the file may still hold this plan's completed
    phases."""
    recorded = parsed.get("plan_path")
    author = parsed.get("state_author")
    for key, value in (("plan_path", recorded), ("state_author", author)):
        if value is not None and not isinstance(value, str):
            return f"non-string {key}"
    if author in _KNOWN_RUNTIME_AUTHORS and author != _RUNTIME_AUTHOR:
        return "foreign"
    if recorded:
        try:
            if _resolve_recorded_plan(recorded) != opts.plan_path.resolve():
                return "foreign"
        except (ValueError, OSError, RuntimeError) as exc:
            return f"plan_path cannot be resolved ({exc})"
    if author and author != _RUNTIME_AUTHOR:
        return f"unknown state_author {author!r}"
    return "this"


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


def _migrate_legacy_state_file(
    opts: ConductOptions, ci_owed: dict | None = None
) -> None:
    """Bootstrap from a legacy state file into the runtime-specific path.

    Non-destructive: legacy files are read only; never renamed or deleted.
    The other runtime may still need to bootstrap from the same file. Each
    runtime stamps `state_author` on its first runtime-specific write.

    No-op if the runtime-specific state file already exists, or every legacy
    path is empty or parses to another plan's or runtime's state. The copy is
    a save, so it carries the current ``schema_version`` (or the newer
    integer version the legacy file holds) and a fresh ``last_updated``.
    The copy is bound to this plan: an absent, null or empty ``plan_path``
    is set to the active plan path, so ``--resume`` accepts every copy this
    function saves.

    Raises ``LegacyStateMigrationError`` when a legacy entry not proven to
    belong elsewhere cannot be carried over (unreadable, not a JSON object,
    not attributable, past the read cap, or not savable as strict JSON
    within it), so the loader never falls through to fresh state and
    restarts completed phases.
    """
    sp = _state_path(opts)
    if sp.exists():
        return
    found = _bootstrap_from_legacy_state(opts)
    if found is None:
        return
    legacy, parsed = found
    if not parsed.get("plan_path"):
        parsed["plan_path"] = str(opts.plan_path)
    parsed["state_author"] = _RUNTIME_AUTHOR
    if ci_owed:
        parsed["ci_parity_owed"] = ci_owed
    _warn_if_unknown_schema_version(parsed)
    try:
        _persist_state(opts, parsed)
    except UnsafeConductPathError:
        raise
    except (OSError, RuntimeError) as exc:
        raise LegacyStateMigrationError(
            f"legacy conduct state {legacy} cannot be migrated: {exc}"
        ) from exc


def _compute_cross_runtime_plan_id(plan_path: Path) -> str:
    """Derive a stable 12-char plan-id from the absolute plan path.

    Renamed from ``_compute_plan_id`` to disambiguate from ``_state_path``'s
    rel-path digest used for state-file naming.

    Matches the convention re-used by ``_state_path`` (which digests the
    repo-relative path); the spec calls for ``sha1(abs(plan_path))[:12]`` so
    callers — including a future autonomous main-Claude orchestrator — can
    re-derive the id without re-loading state. Different formula from the
    existing state-file digest is intentional: state-file naming is scoped to
    a repo-root, while plan_id is scoped to the absolute filesystem path so
    cross-worktree main-Claude flows agree on the id.
    """
    abs_path = plan_path.resolve().as_posix()
    return hashlib.sha1(abs_path.encode("utf-8")).hexdigest()[:12]


def _maybe_warn_unknown_schema_version(version: int) -> None:
    """Emit the unknown-≥1 schema_version forward-compat warning at most once
    per Python process. A fresh ``--resume`` invocation re-fires the warning
    because module-level state resets at process start.
    """
    global _UNKNOWN_SCHEMA_VERSION_WARNED
    if _UNKNOWN_SCHEMA_VERSION_WARNED:
        return
    _UNKNOWN_SCHEMA_VERSION_WARNED = True
    warnings.warn(
        f"state file written by newer schema_version={version}; "
        "reading known fields only",
        RuntimeWarning,
        stacklevel=2,
    )


def _stored_schema_version(stored: object) -> int | None:
    """``stored`` when it is a version: an integer from 1 to
    ``_MAX_SCHEMA_VERSION`` (a bool is not one); otherwise ``None``."""
    if type(stored) is int and 1 <= stored <= _MAX_SCHEMA_VERSION:
        return stored
    return None


def _warn_if_unknown_schema_version(state: dict) -> None:
    """Warn for a stored ``schema_version`` outside the known set
    {absent, 1, 2, 3}, before any save restamps it."""
    sv = _stored_schema_version(state.get("schema_version"))
    if sv is not None and sv not in (1, 2, _STATE_SCHEMA_VERSION):
        _maybe_warn_unknown_schema_version(sv)


def _apply_v1_defaults(state: dict, opts: ConductOptions) -> bool:
    """Populate v1 default values for fields the loader is responsible for.

    Returns True iff the state dict was mutated (caller persists on True).
    Centralises forward-compat defaults: even when reading an unknown
    ``schema_version`` >=1, the loader still backfills known-field defaults
    so the in-memory state object satisfies the documented v1 contract.
    """
    mutated = False
    if "stall_signatures" not in state:
        state["stall_signatures"] = []
        mutated = True
    if "stall_count" not in state:
        state["stall_count"] = 0
        mutated = True
    if "plan_id" not in state:
        state["plan_id"] = _compute_cross_runtime_plan_id(opts.plan_path)
        mutated = True
    if "state_author" not in state:
        state["state_author"] = _RUNTIME_AUTHOR
        mutated = True
    if "schema_version" not in state:
        # Absent is treated as 1 per the forward-compat rule.
        state["schema_version"] = 1
        mutated = True
    return mutated


def _load_or_init_state(
    opts: ConductOptions, plan_hash: str | None = None, ci_owed: dict | None = None
) -> dict:
    """The saved state, or a new one.

    ``ci_owed`` is the CI debt of an invocation that asks for the gate. It goes
    into every save made here, so no saved run of that invocation lacks it."""
    plan_hash = plan_hash or compute_plan_hash(opts.plan_path)
    _migrate_legacy_state_file(opts, ci_owed)
    sp = _state_path(opts)
    if sp.exists():
        state = json.loads(_safe_read_state_text(sp))
        # Forward-compat hard-stop: a future schema may set
        # ``incompatible_with_pre_vN: true`` to signal that the file MUST NOT be
        # read by a loader older than vN. Honour it regardless of schema_version
        # so older readers reject the file cleanly rather than misreading it.
        incompat_marker = state.get("incompatible_with_pre_vN")
        if incompat_marker is True or (
            isinstance(incompat_marker, int) and incompat_marker > 0
        ):
            raise RuntimeError(
                "state file requires a newer conduct loader "
                f"(incompatible_with_pre_vN={incompat_marker!r}); "
                "upgrade /conduct or remove the state file to start fresh"
            )
        # Forward-compat: handle unknown schema_version BEFORE backfill so the
        # warning fires against the raw on-disk value.
        _warn_if_unknown_schema_version(state)
        # Backfill keys that older state files may be missing so the on-disk
        # schema converges to what SKILL.md documents. A non-resume load
        # persists the backfill here; a resume load leaves the file untouched
        # until conduct() has confirmed the state belongs to this plan.
        mutated = False
        if "plan_content_hash" not in state:
            state["plan_content_hash"] = plan_hash
            mutated = True
        if "last_summary" not in state:
            state["last_summary"] = ""
            mutated = True
        if _apply_v1_defaults(state, opts):
            mutated = True
        if opts.resume:
            state["resume_base_sha"] = _head_sha(opts.repo_root)
            # Preserve terminal / awaiting statuses so the resume entry points
            # (awaiting_ci_parity preflight, legacy post-consume early-return,
            # ci_failed handback) can observe them. Only transition to
            # "running" if the prior status was a mid-run / fresh-dispatch
            # value.
            if state.get("status") not in {
                "awaiting_ci_parity",
                "complete",
                "ci_failed",
            }:
                state["status"] = "running"
        elif mutated:
            if ci_owed:
                state["ci_parity_owed"] = ci_owed
            _persist_state(opts, state)
        return state
    state = {
        "plan_path": str(opts.plan_path),
        "plan_content_hash": plan_hash,
        "base_sha": _head_sha(opts.repo_root),
        "phase_index": 0,
        "completed_phases": [],
        "last_summary": "",
        "iteration_count": 0,
        "status": "running",
        "blocker": None,
        "stall_signatures": [],
        "stall_count": 0,
        "plan_id": _compute_cross_runtime_plan_id(opts.plan_path),
        "state_author": _RUNTIME_AUTHOR,
        "schema_version": _STATE_SCHEMA_VERSION,
    }
    if ci_owed:
        state["ci_parity_owed"] = ci_owed
    _persist_state(opts, state)
    return state


def _schema_version_to_stamp(stored: object) -> int:
    """The current version, or a newer integer version ``stored`` already
    carries: a save never relabels a newer writer's file as older, so its
    next load still warns. See ``_stored_schema_version`` for what counts as
    a version."""
    version = _stored_schema_version(stored)
    if version is not None and version > _STATE_SCHEMA_VERSION:
        return version
    return _STATE_SCHEMA_VERSION


def _persist_state(opts: ConductOptions, state: dict) -> None:
    state["schema_version"] = _schema_version_to_stamp(state.get("schema_version"))
    state["last_updated"] = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    session_id = os.environ.get("CLAUDE_CODE_SESSION_ID")
    if session_id:
        state["session_id"] = session_id
    text = _state_text_within_read_cap(state)
    sp = _state_path(opts)
    _ensure_safe_conduct_dir(opts.repo_root)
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
    """True for a recorded pass, and only one for ``head_sha`` when given."""
    record = state.get("app_check")
    return (
        isinstance(record, dict)
        and record.get("result") == _APP_CHECK_PASSED
        and (head_sha is None or record.get("head_sha") == head_sha)
    )


def app_check_is_open(state: dict) -> bool:
    """True while a required app check has no pass.

    ``state["app_check"]`` decides, not ``status`` or ``blocker``: a resume and
    every later stop overwrite those two.
    """
    return isinstance(state.get("app_check"), dict) and not app_check_passed(state)


def _load_app_check_attempt(opts: ConductOptions, attempt_id: str) -> dict:
    """The saved state, if ``attempt_id`` still owns the check it offers.

    Raises ``ValueError`` when the run was aborted, restarted, resumed or
    stopped for another reason since conduct offered that attempt.
    """
    sp = _state_path(opts)
    if not sp.exists():
        raise ValueError("app check run no longer exists")
    state = json.loads(_safe_read_state_text(sp))
    if (
        not isinstance(state, dict)
        or not _state_path_matches_plan(state, opts)
        or state.get("status") != "awaiting_user"
        or state.get("blocker") != _APP_CHECK_PENDING
        or not app_check_is_open(state)
        or not attempt_id
        or state["app_check"].get("attempt_id") != attempt_id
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
    """The outcome that the session of ``attempt_id`` wrote, as the arguments of
    ``finish_app_check``."""
    path = app_check_result_path(repo_root, attempt_id)
    _ensure_safe_fs_path(path.parent.parent, expect_dir=True)
    _ensure_safe_fs_path(path.parent, expect_dir=True)
    _ensure_safe_fs_path(path, expect_dir=False)
    with os.fdopen(open_regular_file(path), encoding="utf-8") as handle:
        return json.load(handle)


def _prepare_app_check_evidence(repo_root: Path, attempt_id: str) -> None:
    """Create ``.conduct/app-check/``, with this attempt's result ignored by git."""
    evidence = _ensure_safe_conduct_dir(repo_root) / "app-check"
    _ensure_safe_fs_path(evidence, expect_dir=True)
    ignore_file = evidence / ".gitignore"
    result_file = app_check_result_path(repo_root, attempt_id)
    _ensure_safe_fs_path(ignore_file, expect_dir=False)
    _ensure_safe_fs_path(result_file, expect_dir=False)
    if result_file.exists():
        raise ValueError(f"App Check result path already exists: {result_file}")
    evidence.mkdir(exist_ok=True)
    # A rule such as `*.json` covers the result but not the logs and screenshots.
    ignored = [
        _git(
            ["check-ignore", "-q", str(path.relative_to(repo_root))],
            repo_root,
            check=False,
        )
        for path in (result_file, evidence / "evidence")
    ]
    if any(check.returncode == 1 for check in ignored):
        try:
            with ignore_file.open("x", encoding="utf-8") as handle:
                handle.write("*\n")
        except FileExistsError:
            raise ValueError(
                f"App Check result or evidence is not ignored by {ignore_file}"
            ) from None
    for check in ignored:
        if check.returncode != 1:
            check.check_returncode()


def start_app_check(opts: ConductOptions, attempt_id: str) -> tuple[str, str]:
    """Claim the check that conduct offered as ``attempt_id``.

    Returns the ID that ``finish_app_check`` needs and the commit to check.
    Takes the state lock itself."""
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
    """Record the outcome of a started check and end or hold the run.

    ``outcome`` is ``passed``, ``failed`` or ``could not run``. The last two
    need a ``reason``. Takes the state lock itself."""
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
            # One read decides. The phases come from it too, because Progress
            # below the marker is not part of the hash.
            changed = "plan changed since the app check was offered; use --resume"
            try:
                text = opts.plan_path.read_bytes().decode("utf-8")
            except (OSError, UnicodeDecodeError):
                raise ValueError(changed) from None
            if not _is_reviewed_contract(text, state.get("plan_content_hash")):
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
    """Forget a pass when the app is about to change: a new phase starts, or CI
    failed and needs a fix. The check itself stays open."""
    record = state.get("app_check")
    if isinstance(record, dict) and record.get("result") == _APP_CHECK_PASSED:
        record["result"] = "pending"
        record.pop("head_sha", None)


def _prepare_app_check(state: dict, *, phases_done: bool, head_sha: str) -> None:
    """Open the required check, unless a pass still describes the finished run."""
    record = state.setdefault("app_check", {"result": "pending"})
    if not phases_done or record.get("head_sha") != head_sha:
        _drop_app_check_pass(state)
    if state.get("status") == "complete" and not app_check_passed(
        state, head_sha=head_sha
    ):
        state.update(status="running", blocker=None)


def _finish_or_hold(
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
    app_check_result: str = "pending",
) -> None:
    """End the run, or hold it for the app check that the plan requires.

    ``head_sha`` is the commit that the caller accepted, never a new read of
    HEAD. Only a recorded pass for it lets such a plan finish, and no plan
    finishes while CI is owed.
    """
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
    """Save that the gate is owed, with the command override to run it with."""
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
        was_settled = "ci_parity_dispatched" in state
        _record_ci_parity_debt(opts, state)
        _withdraw_ci_parity_request(state)
        if was_settled:
            # Not absent, as in ``_reset_ci_parity_for_phase``: the phase cap goes
            # before a gate that already ran once.
            state["ci_parity_dispatched"] = False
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
    """Decide what this run still needs from the CI-parity gate.

    Returns the options to go on with, and True when the gate needs nothing:
    its pass still describes ``head_sha``, or the user skipped it. Otherwise a
    gate that was asked for is owed. The debt goes into ``ci_parity_owed``, and
    the caller saves it before it goes on, because this run can stop before the
    gate writes a new request.
    """
    if opts.skip_ci_parity and phases_done:
        return opts, False

    request = state.get("ci_parity_request") or {}
    report = state.get("ci_parity_result") or {}
    owed = state.get("ci_parity_owed")
    asked = opts.run_ci_parity or opts.autonomous
    skipped = state.get("ci_parity_skipped") and not owed
    if skipped and not asked:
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

    if owed or (app_check_required and (request or asked)):
        ci_cmd = _record_ci_parity_debt(opts, state)
        if request and (state.get("status") != "awaiting_ci_parity" or not current):
            _withdraw_ci_parity_request(state)
        if not opts.skip_ci_parity:
            opts = replace(opts, run_ci_parity=True, ci_cmd=ci_cmd)
    return opts, False


# ---------------------------------------------------------------------------
# CI-parity result file (Phase 3)
# ---------------------------------------------------------------------------


def _write_ci_parity_result(path: Path, payload_text: str) -> None:
    """Conductor-owned adapter for ci-parity result persistence.

    Validates that ``path`` resolves underneath the repo's ``.conduct/``
    directory (defence-in-depth against a ``plan_id`` containing ``..``
    segments — see ``fileutil.ensure_under_directory``), ensures the parent
    exists, and delegates to ``fileutil.atomic_write_result_file``.
    Production orchestrators and tests both flow through this adapter so
    the atomic-write contract is a single invariant rather than a
    per-call-site convention.
    """
    parent = path.parent
    if not parent.exists():
        parent.mkdir(parents=True, exist_ok=True)
    # Resolved-path containment supersedes the previous ``parents``-name
    # check, which accepted ``.conduct/foo/../../escape.json``.
    try:
        ensure_under_directory(path, parent.parent)
    except ValueError as e:
        raise UnsafeConductPathError(str(e)) from e
    # Sanity: the immediate parent must itself be a ``.conduct`` directory,
    # because that is the only place preflight knows to look. The resolved
    # check above guarantees we have not escaped via ``..``; this check
    # guards against being passed a path inside a *different* ``.conduct``
    # parent (e.g. someone constructs an absolute path manually).
    if parent.name != ".conduct":
        raise UnsafeConductPathError(
            f"ci-parity result path must live directly under .conduct/: {path}"
        )
    _ensure_safe_fs_path(parent, expect_dir=True)
    _ensure_safe_fs_path(path, expect_dir=False)
    _atomic_write_result_file(path, payload_text)


def _ci_parity_result_path(opts: ConductOptions, plan_id: str) -> Path:
    # ``plan_id`` flows from on-disk state, so validate the shape before
    # interpolating it into a filesystem path. A malformed ``plan_id`` is
    # an upstream-state bug; raising here surfaces it at the first read or
    # write attempt rather than letting traversal silently succeed.
    validate_plan_id(plan_id)
    return opts.repo_root / ".conduct" / f"ci-parity-result-{plan_id}.json"


def load_ci_parity_request(opts: ConductOptions) -> dict:
    """The request that this plan's saved run waits for, for ``run_ci_parity``."""
    sp = _state_path(opts)
    _ensure_safe_fs_path(sp.parent, expect_dir=True)
    _ensure_safe_fs_path(sp, expect_dir=False)
    message = "no pending CI parity request for this plan; use --resume"
    if not sp.exists():
        raise ValueError(message)
    state = json.loads(_safe_read_state_text(sp))
    request = state.get("ci_parity_request") if isinstance(state, dict) else None
    if (
        not isinstance(request, dict)
        or state.get("status") != "awaiting_ci_parity"
        or not _state_path_matches_plan(state, opts)
        or not _state_path_matches_plan(request, opts)
        or request.get("plan_id") != state.get("plan_id")
        or not isinstance(request.get("repo_root"), str)
        or Path(request["repo_root"]).resolve() != opts.repo_root.resolve()
        or not isinstance(request.get("ci_cmd"), str)
        or not request["ci_cmd"].strip()
    ):
        raise ValueError(message)
    return request


def run_ci_parity(request: dict, *, timeout: float | None = None) -> Path:
    """Run the requested CI command and write its report.

    The report names the commit that the command ran on. Nothing is written when
    HEAD is not the requested commit, or moves meanwhile."""
    root = Path(request["repo_root"])
    plan_id = request["plan_id"]
    validate_plan_id(plan_id)
    path = root / ".conduct" / f"ci-parity-result-{plan_id}.json"
    head_sha = _head_sha(root)
    if head_sha != request.get("head_sha"):
        raise ValueError(
            "HEAD does not match the CI parity request; run conduct with --resume "
            "to request CI for the current commit"
        )
    result = run_tests(request["ci_cmd"], timeout=timeout, cwd=root)
    if _head_sha(root) != head_sha:
        raise ValueError("HEAD changed during CI parity; no result was written")
    passed = result.returncode == 0 and not result.timed_out
    payload = {
        "role": "ci-parity",
        "schema_version": 1,
        "plan_id": plan_id,
        "request_written_at_unix": request["request_written_at_unix"],
        "head_sha": head_sha,
        "status": "passed" if passed else "failed",
        "command_run": request["ci_cmd"],
        "duration_seconds": result.duration_seconds,
        "last_2000_bytes_of_output": result.output.encode("utf-8")[-2000:].decode(
            "utf-8", errors="replace"
        ),
    }
    _write_ci_parity_result(path, f"```json\n{json.dumps(payload)}\n```")
    return path


def _ci_parity_consumed_pattern(repo_root: Path, plan_id: str) -> list[Path]:
    """Return matching ``.consumed-<unix>.json`` files for this plan_id.

    ``plan_id`` is validated before being interpolated into the glob pattern
    so a malformed value cannot expand into a traversal pattern.
    """
    validate_plan_id(plan_id)
    conduct_dir = repo_root / ".conduct"
    if not conduct_dir.exists() or not conduct_dir.is_dir():
        return []
    prefix = f"ci-parity-result-{plan_id}.consumed-"
    return sorted(conduct_dir.glob(f"{prefix}*.json"))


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
    """Apply a parsed ci-parity report to state. Shared by test and prod paths.

    Test-injection path: called synchronously after ``opts.ci_parity_spawn``
    returns the worker JSON.
    Production path: called by preflight after reading the result file.

    Both paths produce byte-identical state mutations — this is the invariant
    behind ``ci-parity-injection-and-result-file-paths-share-consume-code``.
    """
    state["ci_parity_result"] = ci_parity_report
    state["ci_parity_dispatched"] = True
    # Counter resets on any non-absent outcome including consume.
    state["ci_parity_missing_resume_count"] = 0

    status = ci_parity_report.get("status")
    if status == "passed":
        if (app_check_required or state.get("ci_parity_owed")) and (
            state["ci_parity_request"].get("head_sha") != head_sha
        ):
            _withdraw_ci_parity_request(state)
            state["status"] = "blocked"
            state["blocker"] = (
                "HEAD changed during CI parity; use --resume to rerun the gate"
            )
            state["last_summary"] = state["blocker"]
            _persist_state(opts, state)
            return ConductResult(
                status="blocked",
                state=state,
                summary=state["blocker"],
                next_command=f"Run: {_resume_command(opts)}",
            )
        state.pop("ci_parity_owed", None)
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        summary_text = ci_parity_report.get("summary") or "ci-parity passed"
        state["last_summary"] = f"ci-parity: {summary_text}"
        _persist_state(opts, state)
        return _terminal_result(
            opts, state, f"All phases complete; ci-parity passed: {summary_text}"
        )
    # ``failed`` (or any other non-passed terminal status from the worker).
    _drop_app_check_pass(state)
    state["status"] = "ci_failed"
    blocker = (
        f"ci-parity failed: {ci_parity_report.get('summary') or 'see ci_parity_result'}"
    )
    state["blocker"] = blocker
    summary_text = ci_parity_report.get("summary") or "ci-parity failed"
    state["last_summary"] = f"ci-parity: {summary_text}"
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
    """Name the first field of ``report`` that does not match ``request``.

    ``require_head`` refuses a report that does not name the tested commit."""
    plan_id = request.get("plan_id")
    try:
        validate_plan_id(plan_id)
    except ValueError as exc:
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
    opts: ConductOptions, state: dict, detail: str, ci_owed: dict | None = None
) -> ConductResult:
    """Block on a completed-phase prefix the plan no longer fits.

    State with a pending ci-parity gate is not saved: overwriting its status
    would let a resume after the prefix is restored end ``complete`` without
    the requested or failed gate running again. ``ci_owed`` is the gate that this
    run asked for. It is saved with the block for the same reason."""
    blocker = "completed phase prefix no longer matches reviewed plan"
    if state.get("status") not in _GATE_PENDING_STATUSES:
        state["status"] = "blocked"
        state["blocker"] = blocker
        if ci_owed and not opts.skip_ci_parity:
            saved = state.get("ci_parity_owed") or {}
            state["ci_parity_owed"] = {
                "ci_cmd": ci_owed["ci_cmd"] or saved.get("ci_cmd")
            }
            state.pop("ci_parity_skipped", None)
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


def _move_result_to_consumed(result_path: Path) -> None:
    """Move ``ci-parity-result-<plan-id>.json`` to ``.consumed-<unix>.json``.

    Best-effort: on any OS error we leave the active file in place. Preflight
    on the next ``--resume`` will treat the file as present-and-valid again,
    which is idempotent because the consume code resets state to ``complete``.
    """
    try:
        consumed = result_path.with_name(
            result_path.stem + f".consumed-{int(time.time())}.json"
        )
        os.replace(str(result_path), str(consumed))
    except OSError:
        pass


def _dispatch_ci_parity_if_eligible(
    opts: ConductOptions,
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
) -> ConductResult:
    """End-of-plan ci-parity gate. Returns a ConductResult describing outcome.

    Called from both lifecycle points:
      - autonomous phase loop exit (after the ``while True:`` breaks),
      - legacy non-autonomous: top of ``conduct()`` when all phases are
        complete AND the gate has not yet dispatched, before the "All phases
        complete" early return.

    Logic (see SKILL.md "CI Parity Gate" section):
      * ``--skip-ci-parity`` → finish, or hold for the app check, with a skip
        summary.
      * Else (autonomous OR ``--run-ci-parity``): detect entrypoint OR use
        ``opts.ci_cmd``. If a ``ci_parity_spawn`` is injected, run the gate
        synchronously and consume the result inline (no lock release). Else
        (production) write the request to state, set
        ``status=awaiting_ci_parity``, and return a result the main runtime
        orchestrator dispatches against.
      * No entrypoint AND no override → blocked; user must pass ``--ci-cmd``
        or ``--skip-ci-parity``.
    """
    retrying_ci_failed = state.get("status") == "ci_failed"
    dispatch = (
        opts.autonomous
        or opts.run_ci_parity
        or retrying_ci_failed
        or state.get("ci_parity_owed")
    )
    if opts.skip_ci_parity or not dispatch:
        if app_check_required and head_sha is None:
            head_sha = _head_sha(opts.repo_root)
        summary = "All phases complete"
        if opts.skip_ci_parity:
            _skip_ci_parity(state, app_check_required)
            state["last_summary"] = "ci-parity: skipped (--skip-ci-parity)"
            summary += "; ci-parity skipped (--skip-ci-parity)"
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        _persist_state(opts, state)
        return _terminal_result(opts, state, summary)

    state.pop("ci_parity_skipped", None)
    # Resolve entrypoint: explicit override beats detection.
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
        state.pop("ci_parity_dispatched", None)
        state["ci_parity_missing_resume_count"] = 0
        state["blocker"] = None

    plan_id = state.get("plan_id") or _compute_cross_runtime_plan_id(opts.plan_path)

    # In-flight request idempotency: if state already carries a request, reuse
    # its ``request_written_at_unix`` rather than refreshing it. This is what
    # makes ``--ci-cmd`` overrides on a re-resume non-mutating (the live
    # request was already persisted at dispatch time).
    existing_request = state.get("ci_parity_request")
    head_sha = head_sha or _head_sha(opts.repo_root)
    if existing_request:
        request = dict(existing_request)
        if request.get("head_sha") != head_sha:
            request = _refresh_ci_parity_request(state, request, head_sha)
    else:
        written_at = time.time()
        request = {
            "plan_path": str(opts.plan_path),
            "base_sha": state.get("base_sha", ""),
            "head_sha": head_sha,
            "ci_entrypoint_kind": kind,
            "ci_cmd": cmd,
            "repo_root": str(opts.repo_root),
            "plan_id": plan_id,
            "request_written_at_unix": written_at,
        }
        state["ci_parity_request"] = request
        state["ci_parity_request_written_at"] = written_at
        state.setdefault("ci_parity_missing_resume_count", 0)

    # Test-injection seam: synchronous spawner, consume inline. No lock release
    # because we never leave this Python turn.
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
        require_head = app_check_required or bool(state.get("ci_parity_owed"))
        validation_error = _ci_parity_request_validation_error(
            request, report, require_head=require_head
        )
        if validation_error is not None:
            if validation_error.startswith("head_sha "):
                return _stale_ci_parity_result(opts, state, request, validation_error)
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
            # The worker ran since the last read.
            head_sha=_head_sha(opts.repo_root) if require_head else None,
        )

    # Production: main-runtime orchestrates the worker. Persist state and
    # return ``awaiting_ci_parity`` so ``conduct()`` releases the lock by
    # falling out of ``with lock:``.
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
    """Withdraw the request, so the next dispatch builds a new one for HEAD. Any
    debt stays."""
    for key in (
        "ci_parity_request",
        "ci_parity_request_written_at",
        "ci_parity_skipped",
        "ci_parity_dispatched",
    ):
        state.pop(key, None)
    state["ci_parity_missing_resume_count"] = 0
    state["status"] = "running"
    state["blocker"] = None


def _reset_ci_parity_for_phase(state: dict) -> None:
    """Forget the gate of the code before this phase. Any debt stays."""
    was_settled = "ci_parity_dispatched" in state
    _withdraw_ci_parity_request(state)
    state.pop("ci_parity_result", None)
    if was_settled:
        # ``False``, not absent: without the App Check field, the phase cap goes
        # before a gate that was settled once, but not before a first gate.
        state["ci_parity_dispatched"] = False


def _skip_ci_parity(state: dict, app_check_required: bool) -> None:
    """Record that the user skipped the gate, which also clears its debt. Without
    a required app check or a debt, the request stays for inspection."""
    if app_check_required or state.get("ci_parity_owed"):
        _withdraw_ci_parity_request(state)
    state.pop("ci_parity_owed", None)
    state["ci_parity_skipped"] = True
    state["ci_parity_dispatched"] = True


def _refresh_ci_parity_request(state: dict, request: dict, head_sha: str) -> dict:
    """Ask for ``head_sha`` instead, under a new time that no old report echoes."""
    written_at = time.time()
    request = request | {"head_sha": head_sha, "request_written_at_unix": written_at}
    state["ci_parity_request"] = request
    state["ci_parity_request_written_at"] = written_at
    state["ci_parity_missing_resume_count"] = 0
    return request


def _stale_ci_parity_result(
    opts: ConductOptions, state: dict, request: dict, reason: str
) -> ConductResult:
    """Ignore any report on disk, and ask again."""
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


def _awaiting_ci_parity_needs_resume_result(state: dict) -> ConductResult:
    """Non-resume invocation against awaiting_ci_parity state: hard-fail per
    the lock-release-contention contract, saving nothing."""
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
) -> ConductResult | None:
    """Handle ``awaiting_ci_parity`` state at re-invocation.

    Returns a ConductResult when one of the five sub-cases fires; returns None
    when the conductor should continue normal flow (only happens on consume +
    successful state transition, which already returns a ConductResult — so
    in practice this helper always returns a ConductResult when state is in
    ``awaiting_ci_parity``).

    A request for a commit other than HEAD is made again for HEAD first. Five
    sub-cases follow for a request that names HEAD (see plan Phase 3):
      1. Present + valid + matches state → consume, move file to .consumed.
      2. Present but stale (``_ci_parity_request_validation_error`` names a
         field) → re-emit awaiting_ci_parity; reset missing-counter.
      3. Present but malformed (json/schema fail) → schema_error, preserve.
      4. Absent active file BUT matching .consumed-<unix>.json with matching
         request_written_at_unix → TOCTOU recovery: consume via the
         consumed-file payload, skip the move.
      5. Absent (no consumed match) → increment counter; ≥3 → handback.
    """
    request = state.get("ci_parity_request") or {}
    plan_id = (
        request.get("plan_id")
        or state.get("plan_id")
        or _compute_cross_runtime_plan_id(opts.plan_path)
    )
    if not opts.resume and not opts.skip_ci_parity:
        return _awaiting_ci_parity_needs_resume_result(state)

    # ``--skip-ci-parity`` from awaiting state: short-circuit to complete and
    # leave the request + any on-disk result file untouched (artifact preserve
    # invariant — `ci-parity-skip-ci-parity-during-awaiting-preserves-artifacts`).
    if opts.skip_ci_parity:
        _skip_ci_parity(state, app_check_required)
        _finish_or_hold(state, app_check_required, head_sha=head_sha)
        state["last_summary"] = (
            "ci-parity: skipped from awaiting_ci_parity (--skip-ci-parity)"
        )
        _persist_state(opts, state)
        return _terminal_result(
            opts,
            state,
            "ci-parity skipped from awaiting_ci_parity (--skip-ci-parity)",
        )

    head_sha = head_sha or _head_sha(opts.repo_root)
    if request.get("head_sha") != head_sha:
        # A result for the requested commit says nothing about this one.
        request = _refresh_ci_parity_request(state, request, head_sha)
        return _stale_ci_parity_result(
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
        # Sub-case 1, 2, or 3.
        try:
            report = _parse_ci_parity_report(raw)
        except SchemaError as exc:
            # Sub-case 3: malformed — preserve the file for inspection.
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
        # Stale checks. Any non-absent outcome resets the missing counter.
        # Staleness is decided by request-binding fields
        # (``plan_id`` / ``request_written_at_unix`` / ``command_run`` /
        # ``head_sha`` in the report) via ``_ci_parity_request_validation_error``. The
        # filesystem mtime is intentionally NOT consulted: coarse-mtime
        # filesystems (HFS+, some NFS) round to whole seconds and a worker
        # that finishes within the same second as the request emission can
        # produce an mtime that compares equal-or-less, flagging a valid
        # result as stale. Field-equality is the only correct discriminator.
        mismatch = _ci_parity_request_validation_error(
            request, report, require_head=require_head
        )
        if mismatch is not None:
            # Sub-case 2: ignore, re-emit awaiting_ci_parity.
            return _stale_ci_parity_result(
                opts, state, request, f"stale file ignored: {mismatch}"
            )
        # Sub-case 1: consume.
        outcome = _consume_ci_parity_result(
            opts, state, report, app_check_required, head_sha=head_sha
        )
        _move_result_to_consumed(result_path)
        return outcome

    # File absent. Check for sub-case 4 (TOCTOU recovery) before incrementing.
    consumed_candidates = _ci_parity_consumed_pattern(opts.repo_root, plan_id)
    for cand in consumed_candidates:
        try:
            raw, _mtime = read_result_file(cand)
            report = _parse_ci_parity_report(raw)
        except (OSError, UnicodeDecodeError, SchemaError):
            continue
        if (
            _ci_parity_request_validation_error(
                request, report, require_head=require_head
            )
            is None
        ):
            # TOCTOU recovery: another process consumed the file already.
            # Apply the canonical consume path, skip the move (already moved).
            return _consume_ci_parity_result(
                opts, state, report, app_check_required, head_sha=head_sha
            )

    # Sub-case 5: truly absent. Increment counter and re-emit (or handback).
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
         (``pyproject.toml`` or any ``*.py`` file at the top level).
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
        (repo_root / "pyproject.toml").exists() or any(repo_root.glob("*.py"))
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
      3. ``Makefile`` with a ``test:`` rule (not an assignment) → ``make test``.
      4. ``justfile`` or ``Justfile`` with a callable ``test`` recipe and ``just``
         available to run it and its dependencies → ``just test`` from the repository root.

    Returns ``None`` if none match; the caller hands back before spawning
    unless ``--no-tests`` is set. If Make or Just times out, stop resolution
    and return ``None`` with a note. A Make timeout stops resolution before
    probing ``just test``.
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

    Per SKILL.md Step 8: ``resume_base_sha`` if this run started from --resume,
    otherwise the most recent completed phase with a concrete commit_sha (or
    base_sha for phase 1). Entries with ``commit_sha: None`` (no-op phases,
    rogue-commit handbacks) are skipped so they don't poison the baseline.
    """
    if state.get("resume_base_sha"):
        return state["resume_base_sha"]
    for entry in reversed(state.get("completed_phases") or []):
        sha = entry.get("commit_sha")
        if sha:
            return sha
    return state["base_sha"]


def _run_validation_if_present(
    opts: ConductOptions, state: dict, phase: Phase, warnings: list[str]
) -> ConductResult | None:
    """Step 5b: optional Validation cmd.

    Runs after tests pass or are skipped under ``--no-tests``, before the
    boundary commit. Failure = handback, NOT fix-loop — validation typically
    exercises live-data behaviour an implementer cannot auto-repair
    (reprocess a transcript, hit a staging API, etc.).
    """
    if not phase.validation_command:
        return None
    vresult = opts.test_runner(
        phase.validation_command, opts.test_timeout, opts.repo_root
    )
    if vresult.returncode != 0 or vresult.timed_out:
        state["status"] = "awaiting_user"
        state["blocker"] = f"Phase {phase.label} validation failed"
        _persist_state(opts, state)
        return ConductResult(
            status="awaiting_user",
            state=state,
            summary=state["blocker"],
            next_command=f"Run: {_resume_command(opts)}",
            diagnostic=vresult.output[-2000:],
        )
    warnings.append("validation passed")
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
    # Phase-start reset is guarded on entering a NEW phase (different title
    # from the one persisted in state). Without this guard, --resume mid-phase
    # would clobber the persisted iteration_count / stall_signatures and let
    # the fix-loop bound re-start at zero.
    if state.get("current_phase_title") != phase.title:
        state["iteration_count"] = 0
        state["stall_signatures"] = []
        state["stall_count"] = 0
    state["current_phase_title"] = phase.title
    # Keep on-disk phase_index aligned with the number of already-completed
    # phases so external readers see a live counter that matches SKILL.md's
    # documented schema.
    state["phase_index"] = len(state.get("completed_phases") or [])
    # SKILL.md Step 2b: resolve the test command once, before any worker
    # spawns. The hook-retry path reuses this value (carried on
    # ``_CommitHookFailure``); nothing is persisted, so every --resume
    # re-resolves. No command and no --no-tests → hand back now, so no
    # worker output is left staged and --resume spawns each worker once.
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
            # In an LLM-driven run the parallel-vs-sequential signal tells main
            # Claude whether to issue both Agent calls in one message (parallel)
            # or issue the implementer first and the test-writer after
            # (sequential, when paths overlap). From the harness's perspective
            # both calls still reach opts.spawn; the ordering distinction is an
            # LLM-layer concern, not a module-layer one.
            impl_text = opts.spawn(req)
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
                parse_report(test_text, "test-writer")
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

        # Step 5: run tests (or skip them under --no-tests when no command
        # resolved at phase start).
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
                # Autonomous mode: caller continues the phase loop without
                # handback. ``_commit_phase`` already appended to
                # ``state["completed_phases"]`` and persisted; return the
                # running result unchanged.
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

        # Step 6: fix loop. Signature is observed BEFORE the helper bumps the
        # counter — same ordering as today's pre-refactor code, where the
        # increment fired after the failure was visible to the conductor.
        failing_tests = _extract_failing_tests_from_output(result.output)
        signature = iteration_signature(
            failing_tests, compute_staged_diff_stat(opts.repo_root)
        )
        bound = _check_iteration_bound(state, opts, signature)
        _persist_state(opts, state)
        if bound is not None:
            bound.diagnostic = result.output[-2000:]
            return bound

        # Capture staged diff, reset index, then choose respawn role.
        prior_diff = _staged_diff(opts.repo_root)
        _reset_index(opts.repo_root)
        test_failures = result.output

        flag_mismatch = bool(
            impl_report
            and impl_report.get("flags", {}).get("test_contract_mismatch") is True
        )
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

    ``tests_status`` (``passed`` | ``skipped``) drives the ``tests`` field of
    the completed-phase entry and the ``Tests:`` trailer (skipped only).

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

    # Step 8 no-op branch: nothing staged → skip the commit (no
    # --allow-empty) and record the unchanged HEAD.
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

    # Step 8 item 3 boundary commit. The trailer paragraph is appended to the
    # message body (blank-line-separated) so downstream tooling can identify
    # which conductor runtime (claude vs codex) produced the commit. We embed
    # the trailers directly in the message text rather than using ``git
    # commit --trailer`` because older git versions lack that flag. Under
    # --no-tests the ``Tests:`` trailer sits in the same paragraph, before
    # ``Conducted-By``, which stays the last line.
    commit_subject = f"conduct: phase {phase.label} — {phase.title}"
    trailers = "Conducted-By: claude"
    if tests_status == "skipped":
        reason = (
            "test-command probe timed out"
            if probe_timed_out(warnings)
            else "no test command"
        )
        trailers = f"Tests: skipped ({reason})\n{trailers}"
    commit_msg = f"{commit_subject}\n\n{trailers}"
    proc = _git(["commit", "-m", commit_msg], opts.repo_root, check=False)

    # Formatter-hook retry: if a pre-commit hook modified tracked files in
    # place (black, ruff --fix, prettier), the tree now has unstaged
    # modifications on files we originally staged. Re-stage those paths and
    # retry the commit once before routing to the fix loop. Scope is limited
    # to tracked modifications ONLY — we do NOT sweep in untracked files the
    # hook may have created, because that would also sweep in unrelated
    # worktree artefacts (scratch files, log output, prior incomplete work)
    # and can silently produce commits the user did not intend. Hooks that
    # emit genuinely new artefacts (codegen, lockfile generation) fall
    # through to the fix loop and surface the hook output to the implementer,
    # which is the correct recovery path.
    if proc.returncode != 0:
        unstaged = _git(
            ["diff", "--name-only"], opts.repo_root, check=False
        ).stdout.strip()
        if unstaged:
            warnings.append(
                "pre-commit hook modified tracked files; re-staged and retrying"
            )
            _git(["add", "-u"], opts.repo_root, check=False)
            proc = _git(["commit", "-m", commit_msg], opts.repo_root, check=False)

    if proc.returncode != 0:
        # Pre-commit hook failure → route into fix loop. The hook output is
        # the failure signal here; extract the failing hook ids (e.g. ruff,
        # ruff-format) so a stuck formatter loop is recognised as a stall.
        hook_output = proc.stdout + proc.stderr
        failing_hook_ids = _extract_failing_hook_ids(hook_output)
        signature = iteration_signature(
            failing_hook_ids, compute_staged_diff_stat(opts.repo_root)
        )
        bound = _check_iteration_bound(state, opts, signature)
        _persist_state(opts, state)
        if bound is not None:
            bound.diagnostic = hook_output[-2000:]
            return bound
        # Signal the caller to re-enter the loop. We do this by returning a
        # special marker the caller checks. But simpler: raise a sentinel.
        raise _CommitHookFailure(
            output=hook_output, reviewer_findings=reviewer_findings
        )

    completed = {
        "index": phase.position,
        "label": phase.label,
        "title": phase.title,
        "commit_sha": _head_sha(opts.repo_root),
        "tests": tests_status,
        "iterations": state["iteration_count"],
    }
    record_completed_phase(state, completed, reviewer_findings)
    # Clear resume_base_sha after the first successful commit of a resumed
    # run. SKILL.md Step 8: subsequent phases in the same process use the
    # previous phase's commit_sha as their baseline. Leaving resume_base_sha
    # set across phases would make a clean phase 2 trip the rogue-commit check
    # (HEAD has advanced past the resume baseline by phase 1's own commit).
    state.pop("resume_base_sha", None)
    _persist_state(opts, state)
    return ConductResult(status="running", state=state, summary="")


class _CommitHookFailure(Exception):
    # Set by ``_run_phase`` before re-raising so the retry path reuses the
    # phase-start resolution instead of resolving again (SKILL.md Step 2b).
    test_cmd: str | None
    tests_status: TestsStatus
    probe_notes: list[str]

    def __init__(self, output: str, reviewer_findings: list | None = None) -> None:
        self.output = output
        # SKILL.md Step 7: the phase's review survives boundary hook retries.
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
    summary = (
        f"Phase {phase.label}: {phase.title}\n"
        f"  Spawn: {strategy} ({strategy_reason})\n"
        f"  Tests: {test_status}\n"
        f"  Iterations: {iteration}\n"
        + ("".join(f"  Warning: {w}\n" for w in warnings) if warnings else "")
    )
    state["status"] = "awaiting_user"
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
    opts: ConductOptions,
    state: dict,
    app_check_required: bool,
    *,
    head_sha: str | None,
) -> ConductResult:
    _finish_or_hold(state, app_check_required, head_sha=head_sha)
    _persist_state(opts, state)
    return _terminal_result(
        opts, state, "All phases complete (ci-parity already consumed)"
    )


def conduct(opts: ConductOptions) -> ConductResult:
    """Run preflight + the next unfinished phase, then hand back.

    Mirrors SKILL.md Step 9: every phase boundary returns control to the user.
    Tests drive multi-phase runs by re-invoking with ``resume=True``.
    """
    _validate_options(opts)
    sp = _state_path(opts)
    try:
        _ensure_safe_conduct_dir(opts.repo_root)
        _ensure_safe_fs_path(sp, expect_dir=False)
    except UnsafeConductPathError as exc:
        return ConductResult(
            status="preflight_fail",
            state={},
            summary="unsafe conduct state path",
            diagnostic=str(exc),
        )
    lock = StateLock(str(sp.with_suffix(sp.suffix + ".lock")))
    with lock:
        snapshot = _preflight_plan(opts)
        if isinstance(snapshot, ConductResult):
            return snapshot
        app_check_required = snapshot.app_check_required
        ci_owed = None
        if app_check_required and (opts.run_ci_parity or opts.autonomous):
            ci_owed = {"ci_cmd": opts.ci_cmd}
        try:
            state = _load_or_init_state(opts, snapshot.plan_hash, ci_owed)
        except LegacyStateMigrationError as exc:
            return ConductResult(
                status="blocked",
                state={},
                summary="legacy conduct state cannot be migrated",
                diagnostic=(
                    f"{exc}\n"
                    "It may record completed phases, so conduct will not start "
                    "over. Move the legacy file aside to start fresh, or make "
                    "it a readable JSON object under "
                    f"{_MAX_LEGACY_STATE_BYTES} bytes as indented JSON and "
                    "resume."
                ),
            )
        phases, prefix_error = _phase_window(state, parse_phases(snapshot.text))

        if opts.resume and not _state_path_matches_plan(state, opts):
            return ConductResult(
                status="blocked",
                state=state,
                summary="conduct state belongs to a different plan",
                diagnostic=(
                    f"Stored plan_path: {state.get('plan_path')}\n"
                    f"Current plan_path: {opts.plan_path}"
                ),
            )
        # Every later branch can end the run ``complete``, consume or skip the
        # ci-parity gate, run a phase or move a recorded index, and each one
        # trusts the window. So a prefix the plan no longer fits blocks here,
        # whatever the flags or stored status.
        if prefix_error is not None:
            return _phase_prefix_mismatch_result(opts, state, prefix_error, ci_owed)
        _rebind_completed_positions(state, phases)
        if opts.resume or app_check_required:
            state["plan_content_hash"] = snapshot.plan_hash

        phases_done = len(phases) <= len(state.get("completed_phases") or [])
        if state.get("status") == "awaiting_ci_parity" and not (
            opts.resume or opts.skip_ci_parity
        ):
            return _awaiting_ci_parity_needs_resume_result(state)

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
        if app_check_required or state.get("ci_parity_owed"):
            head_sha = _head_sha(opts.repo_root)
            if app_check_required:
                _prepare_app_check(state, phases_done=phases_done, head_sha=head_sha)
            opts, ci_settled = _reopen_ci_parity(
                opts,
                state,
                app_check_required=app_check_required,
                phases_done=phases_done,
                head_sha=head_sha,
            )
        if state.get("ci_parity_owed") and state.get("status") == "complete":
            state.update(status="running", blocker=None)
        if not app_check_required:
            state.pop("app_check", None)
        if opts.resume or app_check_required or state.get("ci_parity_owed"):
            _persist_state(opts, state)

        # A ci-parity request is made only when every phase is done, so it
        # stands only while the window still has no unfinished phase. A plan
        # edit or an unticked Progress entry since then withdraws it on a
        # resume or a skip: the phases run first, and the gate is requested
        # again at the end unless skipped. The result is consumed or the gate
        # skipped only while the window is finished.
        if state.get("status") == "awaiting_ci_parity":
            if phases_done:
                return _preflight_ci_parity_resume(
                    opts, state, app_check_required, head_sha=head_sha
                )
            _withdraw_ci_parity_request(state)
            if not opts.skip_ci_parity:
                opts = replace(opts, run_ci_parity=True)

        if ci_settled and app_check_is_open(state):
            return _ci_parity_already_consumed(
                opts, state, app_check_required, head_sha=head_sha
            )

        # The gate goes before the phase cap below in two cases: a first gate
        # without the App Check field, and an explicit skip with it.
        if phases_done and (
            opts.skip_ci_parity
            if app_check_required
            else "ci_parity_dispatched" not in state
            and (
                opts.autonomous
                or opts.run_ci_parity
                or opts.skip_ci_parity
                or state.get("status") == "ci_failed"
            )
        ):
            return _dispatch_ci_parity_if_eligible(
                opts, state, app_check_required, head_sha=head_sha
            )

        # Entry-time advisory: list every unfinished phase with no resolvable
        # test command, so an autonomous run learns about a later commandless
        # phase before spawning any worker. It is also folded into the
        # no-command handback summary (SKILL.md Step 2b).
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

        # Resolve max_phases inline at entry: parsed phase count is not known
        # in ``ConductOptions.__post_init__``. ``None`` → ``len(phases) + 1``
        # so a default-config run never trips the cap; explicit caps fire
        # when ``len(state["completed_phases"]) >= cap`` (post-commit count).
        max_phases_cap = (
            opts.max_phases if opts.max_phases is not None else len(phases) + 1
        )

        # Explicit phase loop. In legacy (non-autonomous) mode the loop runs
        # at most one full body iteration before ``_run_phase`` returns a
        # handback (status != "running") and we exit. In autonomous mode the
        # loop walks every unfinished phase under the single ``with lock:``
        # acquisition above — SKILL.md Step 9a documents this single-lock
        # property.
        while True:
            completed_count = len(state.get("completed_phases", []))
            if completed_count >= max_phases_cap:
                # Max-phases cap hit (hard-stop, autonomous-or-not). No phase
                # context yet for this iteration, so return a blocked result
                # directly rather than routing through ``_handback``.
                state["status"] = "blocked"
                state["blocker"] = f"max_phases ceiling hit ({max_phases_cap})"
                _persist_state(opts, state)
                return ConductResult(
                    status="blocked",
                    state=state,
                    summary=state["blocker"],
                )
            if completed_count >= len(phases):
                # All phases done; fall through to ci-parity gate.
                break
            phase = phases[completed_count]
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
            # Hard-stop or handback: return immediately.
            if result.status != "running":
                return result
            # Phase commit succeeded. Legacy (non-autonomous) mode: ``_run_phase``
            # already called ``_handback`` on the success path, so we never
            # observe ``running`` here. Autonomous mode: persist progress
            # (already done inside ``_commit_phase``) and continue the loop.
            if not opts.autonomous:
                # Defensive: a future refactor that changes ``_run_phase``'s
                # legacy return value would otherwise silently keep walking
                # phases under the single lock. Synthesise a handback so the
                # contract holds even if the assumption above is violated.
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

        # End-of-plan ci-parity gate. The helper handles all four paths:
        # skip, gate-not-requested → plain complete, test-injection consume,
        # production await. Idempotency: ``ci_parity_dispatched`` guards a
        # second invocation from re-dispatching (covered by
        # ``ci-parity-legacy-post-consume-resume-no-redispatch``).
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
    ``test_cmd`` and ``tests_status`` are the phase-start resolution carried
    on ``_CommitHookFailure``; this path never resolves again.
    ``reviewer_findings`` is the review the failed commit carried, recorded
    with whichever retry commits the phase.
    """
    base_sha = _phase_baseline(state)
    iteration = state["iteration_count"]
    prior_diff = _staged_diff(opts.repo_root)
    _reset_index(opts.repo_root)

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
            test_failures=hook_output,
        )
        text = opts.spawn(req)
        try:
            report = parse_report(text, respawn_role)
        except SchemaError as exc:
            state["status"] = "schema_error"
            state["blocker"] = str(exc)
            _persist_state(opts, state)
            return ConductResult(status="schema_error", state=state, summary=str(exc))
        # SKILL.md Step 6: if implementer flagged test_contract_mismatch, the
        # next iteration respawns the test-writer instead.
        if respawn_role == "implementer" and report.get("flags", {}).get(
            "test_contract_mismatch"
        ):
            respawn_role = "test-writer"
        else:
            respawn_role = "implementer"

        if test_cmd is not None:
            result = opts.test_runner(test_cmd, opts.test_timeout, opts.repo_root)
            if result.returncode != 0 or result.timed_out:
                failing_tests = _extract_failing_tests_from_output(result.output)
                signature = iteration_signature(
                    failing_tests, compute_staged_diff_stat(opts.repo_root)
                )
                bound = _check_iteration_bound(state, opts, signature)
                _persist_state(opts, state)
                if bound is not None:
                    bound.diagnostic = result.output[-2000:]
                    return bound
                prior_diff = _staged_diff(opts.repo_root)
                _reset_index(opts.repo_root)
                hook_output = result.output
                iteration = state["iteration_count"]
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
            hook_output = exc.output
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
        _ensure_safe_fs_path(sp, expect_dir=False)
    except UnsafeConductPathError as exc:
        return ConductResult(
            status="blocked",
            state={},
            summary="unsafe conduct state path",
            diagnostic=str(exc),
        )
    if not sp.exists():
        return ConductResult(status="awaiting_user", state={}, summary="no active run")
    lock = StateLock(str(sp.with_suffix(sp.suffix + ".lock")))
    with lock:
        state = json.loads(_safe_read_state_text(sp))
        label = state.get("current_phase_title", "?")
        msg = f"conduct-pause-phase-{label}"
        _git(["stash", "push", "-u", "-m", msg], opts.repo_root, check=False)
        state["status"] = "paused"
        _persist_state(opts, state)
        return ConductResult(status="paused", state=state, summary=f"paused: {msg}")


def abort_run(opts: ConductOptions) -> ConductResult:
    """`--abort-run`: delete the state under its lock. No git ops, no stash."""
    sp = _state_path(opts)
    lockfile = sp.with_suffix(sp.suffix + ".lock")
    lockdir = sp.with_suffix(sp.suffix + ".lock.lockdir")
    try:
        _ensure_safe_conduct_dir(opts.repo_root)
        _ensure_safe_fs_path(sp, expect_dir=False)
        _ensure_safe_fs_path(lockfile, expect_dir=False)
        _ensure_safe_fs_path(lockdir, expect_dir=True)
        with StateLock(str(lockfile)):
            sp.unlink(missing_ok=True)
            # Unlinked only while held: an acquirer that opened this inode
            # sees that the path no longer names it and tries again.
            lockfile.unlink(missing_ok=True)
    except UnsafeConductPathError as exc:
        return ConductResult(
            status="blocked",
            state={},
            summary="unsafe conduct state path",
            diagnostic=str(exc),
        )
    except LockError as exc:
        return ConductResult(
            status="blocked",
            state={},
            summary="conduct state lock unavailable",
            diagnostic=str(exc),
        )
    return ConductResult(status="aborted", state={}, summary="state deleted")
