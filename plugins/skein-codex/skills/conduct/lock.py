"""Advisory lockfile helper for the conduct skill.

Primary mechanism: ``fcntl.flock`` on a lockfile fd — portable across macOS and
Linux with no external dependency. ``flock(1)`` is not used because it is not
present on macOS by default. Fallback if ``fcntl`` is unavailable: atomic
``mkdir`` lockdir.

Existing fallback lockdirs require manual removal after the owner exits.

CLI usage:

    python3 lock.py acquire <lockfile>   # exit 0 on acquire; prints pid
    python3 lock.py status  <lockfile>   # exit 0 if free, 1 if held

Python usage::

    from conduct.lock import StateLock
    with StateLock(path) as lock:
        # ... exclusive section ...
"""

from __future__ import annotations

import errno
import os
import sys
from pathlib import Path
from typing import Self

try:
    import fcntl  # POSIX only
except ImportError:  # pragma: no cover - Windows has no fcntl
    fcntl = None  # type: ignore[assignment]


class LockError(RuntimeError):
    pass


def _nofollow_flag() -> int:
    return getattr(os, "O_NOFOLLOW", 0)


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
            self._acquire_mkdir()

    def release(self) -> None:
        if self._fd is not None:
            try:
                # Retire the inode while held. Acquirers recheck its identity.
                self.path.unlink(missing_ok=True)
            finally:
                os.close(self._fd)
                self._fd = None
        if self._lockdir is not None:
            try:
                pid_file = self._lockdir / "pid"
                if pid_file.exists():
                    pid_file.unlink()
                self._lockdir.rmdir()
            except FileNotFoundError:
                pass
            self._lockdir = None

    def __enter__(self) -> Self:
        self.acquire()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.release()

    def _acquire_flock(self) -> None:
        while True:
            fd = os.open(
                str(self.path), os.O_CREAT | os.O_RDWR | _nofollow_flag(), 0o644
            )
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # type: ignore[union-attr]
                # A previous owner may have retired this inode since the open.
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
            pid = _read_lockdir_pid(lockdir)
            raise LockError(
                f"Lock held: {lockdir} (recorded pid: {pid or 'unknown'}). "
                "Check that the owning process is gone, then remove the lockdir by hand."
            ) from None
        self._lockdir = lockdir
        try:
            (lockdir / "pid").write_text(f"{os.getpid()}\n")
        except OSError:
            self.release()
            raise


def _read_lockdir_pid(lockdir: Path) -> int | None:
    pid_file = lockdir / "pid"
    if lockdir.is_symlink() or pid_file.is_symlink() or not pid_file.is_file():
        return None
    try:
        with pid_file.open() as handle:
            pid = int(handle.read(32))
    except (OSError, ValueError):
        return None
    return pid if pid > 0 else None


def lock_is_held(path: str | os.PathLike[str]) -> bool:
    lock_path = Path(path)
    if fcntl is None:
        lockdir = lock_path.with_suffix(lock_path.suffix + ".lockdir")
        return lockdir.exists() or lockdir.is_symlink()
    while True:
        try:
            fd = os.open(str(lock_path), os.O_RDWR | _nofollow_flag())
        except FileNotFoundError:
            return False
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # type: ignore[union-attr]
                held = False
            except OSError as err:
                if err.errno not in (errno.EAGAIN, errno.EWOULDBLOCK):
                    raise
                held = True
            try:
                named = lock_path.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            if os.path.samestat(os.fstat(fd), named):
                return held
        finally:
            os.close(fd)


def _cli_acquire(path: str) -> int:
    lock = StateLock(path)
    try:
        lock.acquire()
    except LockError as err:
        sys.stderr.write(f"{err}\n")
        return 1
    sys.stdout.write(f"{os.getpid()}\n")
    return 0


def _cli_status(path: str) -> int:
    return 1 if lock_is_held(path) else 0


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in {"acquire", "status"}:
        sys.stderr.write("usage: lock.py {acquire|status} <lockfile>\n")
        return 2
    action, path = argv[1], argv[2]
    if action == "acquire":
        return _cli_acquire(path)
    return _cli_status(path)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
