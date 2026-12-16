"""Filesystem primitives for the conduct skill (stdlib only).

This module holds I/O helpers that are layered below ``conductor.py``: the
regular-file open policy and the atomic writer that conduct state and the
ci-parity result file share, and a ``plan_id`` shape validator that gates
any filesystem path derived from on-disk state. The helpers are stdlib-only
and have no conductor-specific
dependencies — they live here so they can be unit-tested without importing
the 1000+-line conductor module, and so future I/O primitives have an
obvious home.
"""

from __future__ import annotations

import os
import re
import stat
import tempfile
from pathlib import Path

_PLAN_ID_RE = re.compile(r"^[a-f0-9]{12}$")
MAX_RESULT_FILE_BYTES = 1024 * 1024


class InvalidPlanIdError(ValueError):
    """Raised when a value claiming to be a ``plan_id`` does not match the
    canonical 12-char lowercase-hex shape emitted by
    ``_compute_cross_runtime_plan_id``.

    A ``plan_id`` is used to construct filesystem paths under ``.conduct/``;
    accepting any string from on-disk state would let a state-file containing
    ``../`` segments escape the directory. Validating shape at the entry of
    every helper that touches the filesystem is the defence-in-depth check.
    """


def validate_plan_id(plan_id: str) -> str:
    """Return ``plan_id`` unchanged when it matches the canonical shape.

    Raises ``InvalidPlanIdError`` otherwise. Used by both the read-path
    (preflight) and write-path (orchestrator-owned result persistence) so
    that any path derived from ``plan_id`` is byte-bounded.
    """
    if not isinstance(plan_id, str) or not _PLAN_ID_RE.fullmatch(plan_id):
        raise InvalidPlanIdError(
            f"plan_id must match {_PLAN_ID_RE.pattern}; got {plan_id!r}"
        )
    return plan_id


def open_regular_file(path: Path, flags: int = os.O_RDONLY) -> int:
    """Open ``path`` only as a regular file, never through a symlink, and
    return the descriptor. Every conduct state read and every result-file
    read opens here.

    The lstat refuses a FIFO or device before any open; O_NONBLOCK keeps an
    open of a FIFO swapped in after it from waiting for the other end, and
    the fstat refuses that. Raises ``FileNotFoundError`` when nothing is at
    ``path`` and ``flags`` does not create, else ``OSError`` for any failure,
    including a file that is not regular."""
    try:
        st = path.lstat()
    except FileNotFoundError:
        if not flags & os.O_CREAT:
            raise
    else:
        if not stat.S_ISREG(st.st_mode):
            raise OSError(f"not a regular file: {path}")
    guard = getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(str(path), flags | guard, 0o644)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(f"not a regular file: {path}")
    except BaseException:
        os.close(fd)
        raise
    return fd


def _write_all(fd: int, data: bytes) -> None:
    view = memoryview(data)
    while view:
        written = os.write(fd, view)
        if written <= 0:
            raise OSError(f"write made no progress with {len(view)} bytes left")
        view = view[written:]


def atomic_write_text(path: Path, text: str) -> None:
    """Replace ``path`` with ``text`` so a failure leaves the previous file.

    Writes every byte to a tmp file in ``path``'s directory created via
    ``tempfile.mkstemp`` (``O_CREAT | O_EXCL``, unpredictable suffix), so it
    neither collides with nor overwrites a pre-placed file, ``fsync``s it and
    ``os.replace``s it onto ``path``. A short or failed write, fsync or
    replace raises and unlinks the tmp file; ``path`` is never truncated.
    The tmp name has a fixed short prefix, not ``path``'s name, so any name
    that fits the filesystem's component limit can be saved.
    """
    fd, tmp_name = tempfile.mkstemp(
        prefix=".conduct-write-",
        suffix=".tmp",
        dir=str(path.parent),
    )
    try:
        try:
            _write_all(fd, text.encode("utf-8"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp_name, str(path))
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def atomic_write_result_file(path: Path, text: str) -> None:
    """Crash-safe write for the ci-parity result file: creates the parent
    directory, then ``atomic_write_text``."""
    path.parent.mkdir(parents=True, exist_ok=True)
    atomic_write_text(path, text)


def read_result_file(
    path: Path, max_bytes: int = MAX_RESULT_FILE_BYTES
) -> tuple[str, float]:
    """Read a ci-parity result file through ``open_regular_file``.

    Returns ``(text, mtime)`` from the same opened file descriptor, avoiding
    the separate ``is_symlink`` / ``read_text`` / ``stat`` race. The size cap
    prevents a repo-local process from forcing unbounded memory use on resume.
    """
    fd = open_regular_file(path)
    try:
        info = os.fstat(fd)
        if info.st_size > max_bytes:
            raise OSError(f"ci-parity result file exceeds {max_bytes} bytes: {path}")
        data = os.read(fd, max_bytes + 1)
        if len(data) > max_bytes:
            raise OSError(f"ci-parity result file exceeds {max_bytes} bytes: {path}")
        return data.decode("utf-8"), info.st_mtime
    finally:
        os.close(fd)


def ensure_under_directory(path: Path, root: Path) -> None:
    """Raise ``ValueError`` if ``path`` (resolved) is not under ``root``.

    Resolves both sides and uses ``Path.is_relative_to`` (Python ≥ 3.9) so
    that ``..`` segments in ``path`` cannot escape ``root``. The previous
    parents-set check accepted ``.conduct/foo/../../escape.json`` because
    the literal ``.conduct`` component remained in ``path.parents``.
    """
    resolved_path = path.resolve(strict=False)
    resolved_root = root.resolve(strict=False)
    if not resolved_path.is_relative_to(resolved_root):
        raise ValueError(f"path must live under {resolved_root}: {resolved_path}")
