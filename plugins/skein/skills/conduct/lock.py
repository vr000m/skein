"""Advisory lockfile helper for the conduct skill.

Primary mechanism: ``fcntl.flock`` on a lockfile fd — portable across macOS and
Linux with no external dependency. ``flock(1)`` is not used because it is not
present on macOS by default. Fallback if ``fcntl`` is unavailable: atomic
``mkdir`` lockdir.

Fallback ``mkdir`` locks older than ``STALE_SECONDS`` are broken with a warning
printed to stderr. An flock ends with its holder, so a lockfile is never broken
by age.

CLI usage:

    python3 lock.py acquire <lockfile>   # exit 0 on acquire; prints pid
    python3 lock.py release <lockfile>   # exit 0 on release
    python3 lock.py status  <lockfile>   # exit 0 if free, 1 if held

Python usage::

    from lock import StateLock
    with StateLock(path) as lock:
        # ... exclusive section ...
"""

from __future__ import annotations

import errno
import os
import sys
import time
from pathlib import Path
from typing import Self

try:
    import fcntl  # POSIX only
except ImportError:  # pragma: no cover - Windows has no fcntl
    fcntl = None  # type: ignore[assignment]

STALE_SECONDS = 60 * 60  # 1 hour


class LockError(RuntimeError):
    pass


class StateLock:
    """Advisory lock on a given lockfile path.

    Prefers ``fcntl.flock``. Falls back to atomic ``mkdir`` of ``<path>.lockdir``
    when ``fcntl`` is unavailable.
    """

    def __init__(self, path: str | os.PathLike[str]):
        self.path = Path(path)
        self._fd: int | None = None
        self._lockdir: Path | None = None

    def acquire(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)

        if fcntl is not None:
            self._acquire_flock()
        else:
            self._break_stale_lockdir()
            self._acquire_mkdir()

    def release(self) -> None:
        # Do NOT unlink the lockfile after LOCK_UN: the next acquirer may
        # already hold it. Only a holder may unlink it, as abort_run does.
        if self._fd is not None:
            try:
                fcntl.flock(self._fd, fcntl.LOCK_UN)  # type: ignore[union-attr]
            finally:
                os.close(self._fd)
                self._fd = None
        if self._lockdir is not None:
            # Remove pid file first, then rmdir. Still racy in principle, but
            # the mkdir fallback only fires when fcntl is unavailable.
            try:
                (self._lockdir / "pid").unlink()
            except FileNotFoundError:
                pass
            try:
                self._lockdir.rmdir()
            except (FileNotFoundError, OSError):
                pass
            self._lockdir = None

    def __enter__(self) -> Self:
        self.acquire()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.release()

    def _acquire_flock(self) -> None:
        while True:
            fd = os.open(str(self.path), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # type: ignore[union-attr]
                # A previous holder may have unlinked this inode since the open.
                try:
                    named = self.path.stat(follow_symlinks=False)
                except FileNotFoundError:
                    continue
                if not os.path.samestat(os.fstat(fd), named):
                    continue
                os.ftruncate(fd, 0)
                os.write(fd, f"{os.getpid()}\n".encode())
                os.fsync(fd)
                self._fd = fd
                return
            except OSError as err:
                if err.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                    raise LockError(f"Lock held: {self.path}") from None
                raise
            finally:
                if self._fd != fd:
                    os.close(fd)

    def _acquire_mkdir(self) -> None:
        lockdir = self.path.with_suffix(self.path.suffix + ".lockdir")
        try:
            lockdir.mkdir()
        except FileExistsError:
            raise LockError(f"Lock held: {lockdir}") from None
        (lockdir / "pid").write_text(f"{os.getpid()}\n")
        self._lockdir = lockdir

    def _break_stale_lockdir(self) -> None:
        lockdir = self.path.with_suffix(self.path.suffix + ".lockdir")
        try:
            # lstat, so a symlink does not mask a live target.
            age = time.time() - lockdir.lstat().st_mtime
        except FileNotFoundError:
            return
        # A symlinked lock entry is an attack or a misconfigured workspace, not
        # a stale lock to remove silently.
        if lockdir.is_symlink():
            sys.stderr.write(
                f"conduct: refusing to break symlinked lock entry {lockdir}\n"
            )
            return
        if age <= STALE_SECONDS or not _holder_is_dead(lockdir):
            return
        sys.stderr.write(f"conduct: breaking stale lock {lockdir} (age={int(age)}s)\n")
        for child in lockdir.iterdir():
            if not child.is_symlink():
                child.unlink(missing_ok=True)
        try:
            lockdir.rmdir()
        except OSError:
            pass


def _holder_is_dead(lockdir: Path) -> bool:
    """Best-effort: True if no live process claims this ``mkdir`` lock."""
    try:
        pid = int((lockdir / "pid").read_text().strip())
        os.kill(pid, 0)
    except PermissionError:
        return False  # exists but owned by another user
    except (OSError, ValueError):
        return True
    return False


def _cli_acquire(path: str) -> int:
    lock = StateLock(path)
    try:
        lock.acquire()
    except LockError as err:
        sys.stderr.write(f"{err}\n")
        return 1
    sys.stdout.write(f"{os.getpid()}\n")
    return 0


def _cli_release(path: str) -> int:
    lock_path = Path(path)
    lockdir = lock_path.with_suffix(lock_path.suffix + ".lockdir")
    if lockdir.exists():
        if lockdir.is_symlink():
            sys.stderr.write(
                f"conduct: refusing to release symlinked lockdir {lockdir}\n"
            )
            return 1
        for child in lockdir.iterdir():
            if child.is_symlink():
                continue
            try:
                child.unlink()
            except FileNotFoundError:
                pass
        try:
            lockdir.rmdir()
        except OSError:
            pass
    elif lock_path.exists() and not lock_path.is_symlink():
        try:
            lock_path.unlink()
        except FileNotFoundError:
            pass
    return 0


def _cli_status(path: str) -> int:
    lock_path = Path(path)
    lockdir = lock_path.with_suffix(lock_path.suffix + ".lockdir")
    if lockdir.exists():
        return 1
    if not lock_path.exists():
        return 0
    if fcntl is None:
        return 1
    fd = os.open(str(lock_path), os.O_RDWR)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # type: ignore[union-attr]
        fcntl.flock(fd, fcntl.LOCK_UN)  # type: ignore[union-attr]
        return 0
    except OSError:
        return 1
    finally:
        os.close(fd)


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in {"acquire", "release", "status"}:
        sys.stderr.write("usage: lock.py {acquire|release|status} <lockfile>\n")
        return 2
    action, path = argv[1], argv[2]
    if action == "acquire":
        return _cli_acquire(path)
    if action == "release":
        return _cli_release(path)
    return _cli_status(path)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
