"""Tests for the documented state-file schema and lockfile semantics.

Lock tests exercise acquire, release, contention, flock safety, and stale
fallback-lockdir handling on ``lock.StateLock``.
"""

from __future__ import annotations

import json
import os
import subprocess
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
from conduct.parser import Phase
from conduct.schema import parse_report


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


@pytest.fixture
def boundary_state(tmp_path, monkeypatch):
    opts = conductor.ConductOptions(
        plan_path=tmp_path / "plan.md",
        repo_root=tmp_path,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
    )
    monkeypatch.setattr(conductor, "_head_sha", lambda _: "a" * 40)
    return opts, conductor._init_state(opts, "plan-hash")


def test_completion_reports_findings_against_each_phase_commit(
    boundary_state, monkeypatch
):
    opts, state = boundary_state
    base, first, second = (letter * 40 for letter in "abc")
    heads = iter([base, first, first, second])
    monkeypatch.setattr(conductor, "_head_sha", lambda _: next(heads))
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "staged diff")
    monkeypatch.setattr(conductor, "_staged_paths", lambda _: ["tracked.py"])

    def successful_commit(args, cwd, *, check):
        assert args[0] == "commit"
        return subprocess.CompletedProcess(args, 0, "", "")

    monkeypatch.setattr(conductor, "_git", successful_commit)
    reports = [
        [{"category": "Bug", "severity": "Important"}],
        [
            {"category": "Risk", "severity": "Critical"},
            {"category": "Scope", "severity": "Minor"},
        ],
    ]
    for position, original_findings in enumerate(reports):
        phase = Phase(position, str(position + 1), f"Title {position + 1}")
        report = {
            "role": "reviewer",
            "phase_label": phase.label,
            "phase_position": phase.position,
            "findings": original_findings,
        }
        parsed = parse_report(f"```json\n{json.dumps(report)}\n```", "reviewer")
        outcome = conductor._commit_phase(
            opts,
            state,
            phase,
            (base, first)[position],
            "passed",
            [],
            reviewer_findings=parsed["findings"],
        )
        assert outcome.status == "running"

    opts.plan_path.write_text(
        "## Implementation Checklist\n### Phase 1: Title 1\n### Phase 2: Title 2\n"
    )
    opts.resume = True
    monkeypatch.setattr(conductor, "run_preflight", lambda _: None)
    monkeypatch.setattr(conductor, "_head_sha", lambda _: second)
    completed = conductor.conduct(opts)
    assert completed.status == "complete"
    entries = completed.state["completed_phases"]
    assert [
        (row["label"], row["commit_sha"], row["reviewer_findings"]) for row in entries
    ] == [
        ("1", first, reports[0]),
        ("2", second, reports[1]),
    ]
    expected_table = (
        "| Phase | commit_sha | Count | Findings |\n"
        "| --- | --- | --- | --- |\n"
        f"| 1 | {first} | 1 | Bug (Important) |\n"
        f"| 2 | {second} | 2 | Risk (Critical), Scope (Minor) |"
    )
    assert conductor.render_reviewer_findings_table(completed.state) == expected_table
    assert completed.summary == f"All phases complete\n\n{expected_table}"


def test_no_op_phases_keep_distinct_reviews_and_replace_on_resume(
    boundary_state, monkeypatch
):
    opts, state = boundary_state
    sha = state["base_sha"]
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "")
    first = Phase(0, "1", "First")
    second = Phase(1, "2", "Second")
    conductor._commit_phase(opts, state, first, sha, "passed", [])
    original = [{"category": "Clarity", "severity": "Minor"}]
    conductor._commit_phase(opts, state, second, sha, "passed", [], original)

    assert "reviewer_findings" not in state["completed_phases"][0]
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        f"| 1 | {sha} | - | - |",
        f"| 2 | {sha} | 1 | Clarity (Minor) |",
    ]

    opts.resume = True
    resumed, exists = conductor._load_or_init_state(opts, "plan-hash")
    assert exists
    conductor._commit_phase(opts, resumed, second, sha, "passed", [], [])
    entries = resumed["completed_phases"]
    assert resumed["phase_index"] == len(entries) == 2
    assert [(row["label"], row["commit_sha"], row["no_op"]) for row in entries] == [
        ("1", sha, True),
        ("2", sha, True),
    ]
    assert entries[1]["reviewer_findings"] == []
    assert conductor.render_reviewer_findings_table(resumed).splitlines()[2:] == [
        f"| 1 | {sha} | - | - |",
        f"| 2 | {sha} | 0 | - |",
    ]


def test_reviewer_findings_are_null_when_boundary_has_no_commit(boundary_state):
    opts, state = boundary_state
    outcome = conductor._commit_phase(
        opts,
        state,
        Phase(0, "1", "First"),
        "b" * 40,
        "passed",
        [],
        reviewer_findings=[{"category": "Bug", "severity": "Critical"}],
    )
    assert outcome.status == "awaiting_user"
    recorded = state["completed_phases"][0]
    assert recorded["commit_sha"] is None
    assert recorded["reviewer_findings"] is None
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        "| 1 | - | - | - |"
    ]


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
