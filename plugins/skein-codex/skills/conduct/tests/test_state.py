"""Tests for the documented state-file schema and lockfile semantics.

Lock tests exercise acquire, release, contention, flock safety, and stale
fallback-lockdir handling on ``lock.StateLock``.
"""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

import pytest

from conduct import conductor
from conduct.lock import (
    STALE_SECONDS,
    LockError,
    StateLock,
    lock_is_held,
)
from conduct.lock import (
    main as lock_main,
)


def test_documented_state_schema_matches_conductor():
    skill = Path(conductor.__file__).with_name("SKILL.md").read_text()
    state_section = skill.split("\n## State File\n", 1)[1].split("\n## ", 1)[0]
    state = json.loads(state_section.split("```json\n", 1)[1].split("\n```", 1)[0])
    fields_documented_in_prose = {
        "completed_phases[].reviewer_findings",
        "incompatible_with_pre_vN",
        "session_id",
    }
    assert set(state) | fields_documented_in_prose == conductor.STATE_FIELDS
    assert set(state["status"].split(" | ")) == conductor.PERSISTED_STATUSES
    assert state["schema_version"] == conductor.STATE_SCHEMA_VERSION
    for name in fields_documented_in_prose | conductor.RESULT_ONLY_STATUSES:
        assert f"`{name}`" in state_section


def test_lock_acquire_and_release_roundtrip(tmp_path: Path):
    lockfile = tmp_path / "state.json.lock"
    with StateLock(lockfile):
        assert lockfile.exists()
    # Released — second acquire must succeed.
    with StateLock(lockfile):
        pass


def test_lock_contention_raises(tmp_path: Path):
    lockfile = tmp_path / "state.json.lock"
    first = StateLock(lockfile)
    first.acquire()
    try:
        with pytest.raises(LockError):
            StateLock(lockfile).acquire()
    finally:
        first.release()


def test_old_flock_lockfile_does_not_split_lock_ownership(tmp_path: Path):
    lockfile = tmp_path / "state.json.lock"
    first = StateLock(lockfile)
    first.acquire()
    old = time.time() - (STALE_SECONDS + 60)
    os.utime(lockfile, (old, old))
    try:
        with pytest.raises(LockError):
            StateLock(lockfile).acquire()
    finally:
        first.release()


def test_stale_fallback_lockdir_breaks_when_owner_dead(tmp_path: Path, monkeypatch):
    monkeypatch.setattr("conduct.lock.fcntl", None)
    lockfile = tmp_path / "state.json.lock"
    lockdir = lockfile.with_suffix(lockfile.suffix + ".lockdir")
    lockdir.mkdir()
    (lockdir / "pid").write_text("999999\n")
    old = time.time() - (STALE_SECONDS + 60)
    os.utime(lockdir, (old, old))
    with StateLock(lockfile):
        pass


def test_lock_cli_rejects_release_action():
    assert lock_main(["lock.py", "release", "state.json.lock"]) == 2


def test_lock_is_held_returns_false_when_lockfile_disappears_before_open(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    lockfile = tmp_path / "state.json.lock"
    lockfile.write_text("")
    original_open = os.open

    def flaky_open(path: str, flags: int, mode: int = 0o777):
        if Path(path) == lockfile:
            raise FileNotFoundError
        return original_open(path, flags, mode)

    monkeypatch.setattr("conduct.lock.os.open", flaky_open)
    assert lock_is_held(lockfile) is False
