"""Regular-file reads shared by the Pi state adapters."""

from __future__ import annotations

import os
import stat
from pathlib import Path


def read_regular_text(path: Path) -> str:
    """Read ``path`` as UTF-8 text, only when it is a regular file.

    The open never blocks and never follows a final symlink, so a FIFO or a
    device planted at a state path raises ``ValueError`` instead of hanging
    the reader. Raises ``FileNotFoundError`` when nothing is there. Callers
    run their own ancestor symlink guard first.
    """
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("Pi gauntlet state path is not a regular file")
        os.set_blocking(fd, True)
        with os.fdopen(fd, "r", encoding="utf-8", closefd=False) as stream:
            return stream.read()
    finally:
        os.close(fd)
