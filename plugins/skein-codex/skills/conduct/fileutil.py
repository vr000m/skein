"""Shared regular-file reads, atomic writes and result-file path guards for conduct."""

from __future__ import annotations

import os
import re
import stat
import tempfile
from pathlib import Path

_PLAN_ID_RE = re.compile(r"^[a-f0-9]{12}$")
MAX_RESULT_FILE_BYTES = 1024 * 1024


class InvalidPlanIdError(ValueError):
    """Raised when a ``plan_id`` is not the canonical 12-char lowercase hex."""


def validate_plan_id(plan_id: str) -> str:
    if not isinstance(plan_id, str) or not _PLAN_ID_RE.fullmatch(plan_id):
        raise InvalidPlanIdError(
            f"plan_id must match {_PLAN_ID_RE.pattern}; got {plan_id!r}"
        )
    return plan_id


def ensure_direct_child(path: Path, parent: Path) -> None:
    resolved_path = path.resolve(strict=False)
    resolved_parent = parent.resolve(strict=False)
    if resolved_path.parent != resolved_parent:
        raise ValueError(
            f"path must live directly under {resolved_parent}: {resolved_path}"
        )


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
