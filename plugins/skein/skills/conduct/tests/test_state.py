"""Tests for state-file schema round-trip and lockfile semantics.

The schema test asserts the JSON round-trip for the documented keys; it does
not assert against any runtime code that writes the state file (main Claude
writes it via Bash in the skill flow). Lock tests exercise acquire, release,
contention, and stale-break behaviour on ``lock.StateLock``.
"""

from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path

import conductor
import pytest
from _scaffold import (
    StubSpawner,
    StubTestRunner,
    _passing,
    _plan_with_phases,
    _scratch_plan,
    _wire_normal_phase,
)
from lock import STALE_SECONDS, LockError, StateLock
from parser import Phase

STATE_REQUIRED_KEYS = {
    "plan_path",
    "plan_content_hash",
    "base_sha",
    "phase_index",
    "current_phase_title",
    "completed_phases",
    "last_summary",
    "iteration_count",
    "status",
    "blocker",
}


def test_required_keys_are_known_state_fields():
    assert STATE_REQUIRED_KEYS <= conductor.STATE_FIELDS
    assert {"last_updated", "session_id"} <= conductor.STATE_FIELDS
    assert not hasattr(conductor, "_PHASE_3_STATE_FIELDS")


def test_state_schema_round_trip(tmp_path: Path):
    state = {
        "plan_path": "docs/dev_plans/example.md",
        "plan_content_hash": "a" * 40,
        "base_sha": "b" * 40,
        "phase_index": 2,
        "current_phase_title": "Scaffolding",
        "completed_phases": [
            {
                "index": 1,
                "label": "1",
                "title": "First",
                "commit_sha": "c" * 40,
                "tests": "passed",
                "iterations": 1,
            }
        ],
        "last_summary": "All good.",
        "iteration_count": 0,
        "status": "awaiting_user",
        "blocker": None,
    }
    assert STATE_REQUIRED_KEYS.issubset(state.keys())
    path = tmp_path / "state.json"
    path.write_text(json.dumps(state))
    loaded = json.loads(path.read_text())
    assert loaded == state


@pytest.fixture
def boundary(tmp_path, monkeypatch):
    opts = conductor.ConductOptions(
        plan_path=tmp_path / "plan.md",
        repo_root=tmp_path,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
    )
    state = {"completed_phases": [], "iteration_count": 1}
    monkeypatch.setattr(conductor, "_persist_state", lambda *_: None)
    return opts, state


def _commit_with_head(monkeypatch, opts, state, phase, base, new_head, findings):
    """Drive the boundary commit with a staged diff that commits to ``new_head``."""
    heads = iter([base, new_head])
    monkeypatch.setattr(conductor, "_head_sha", lambda _: next(heads))
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "staged diff")
    monkeypatch.setattr(
        conductor,
        "_git",
        lambda args, cwd, check=True: subprocess.CompletedProcess(args, 0, "", ""),
    )
    return conductor._commit_phase(
        opts, state, phase, base, "passed", [], reviewer_findings=findings
    )


def test_findings_attributed_to_each_phase_commit(boundary, monkeypatch):
    opts, state = boundary
    base, first, second = (c * 40 for c in "abc")
    one = [{"category": "Bug", "severity": "Important"}]
    two = [
        {"category": "Risk", "severity": "Critical"},
        {"category": "Scope", "severity": "Minor"},
    ]
    _commit_with_head(monkeypatch, opts, state, Phase(0, "1", "One"), base, first, one)
    _commit_with_head(
        monkeypatch, opts, state, Phase(1, "2", "Two"), first, second, two
    )
    entries = state["completed_phases"]
    assert [(e["label"], e["commit_sha"], e["reviewer_findings"]) for e in entries] == [
        ("1", first, one),
        ("2", second, two),
    ]
    assert conductor.render_reviewer_findings_table(state) == (
        "| Phase | commit_sha | Count | Findings |\n"
        "| --- | --- | --- | --- |\n"
        f"| 1 | {first} | 1 | Bug (Important) |\n"
        f"| 2 | {second} | 2 | Risk (Critical), Scope (Minor) |"
    )


def test_no_reviewer_and_clean_review_are_distinct(boundary, monkeypatch):
    opts, state = boundary
    base, first, second = (c * 40 for c in "abc")
    _commit_with_head(monkeypatch, opts, state, Phase(0, "1", "One"), base, first, None)
    _commit_with_head(monkeypatch, opts, state, Phase(1, "2", "Two"), first, second, [])
    assert "reviewer_findings" not in state["completed_phases"][0]
    assert state["completed_phases"][1]["reviewer_findings"] == []
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        f"| 1 | {first} | - | - |",
        f"| 2 | {second} | 0 | - |",
    ]


def test_no_op_phases_sharing_a_sha_stay_distinct_and_resume_replaces(
    boundary, monkeypatch
):
    opts, state = boundary
    sha = "d" * 40
    monkeypatch.setattr(conductor, "_head_sha", lambda _: sha)
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "")
    first, second = Phase(0, "1", "One"), Phase(1, "2", "Two")
    conductor._commit_phase(opts, state, first, sha, "passed", [], [])
    original = [{"category": "Clarity", "severity": "Minor"}]
    conductor._commit_phase(opts, state, second, sha, "passed", [], original)
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        f"| 1 | {sha} | 0 | - |",
        f"| 2 | {sha} | 1 | Clarity (Minor) |",
    ]

    conductor._commit_phase(opts, state, second, sha, "passed", [], [])
    entries = state["completed_phases"]
    assert [(e["label"], e["commit_sha"]) for e in entries] == [("1", sha), ("2", sha)]
    assert entries[1]["reviewer_findings"] == []


def test_reviewer_findings_null_without_commit_sha(boundary, monkeypatch):
    opts, state = boundary
    monkeypatch.setattr(conductor, "_head_sha", lambda _: "e" * 40)
    outcome = conductor._commit_phase(
        opts,
        state,
        Phase(0, "1", "One"),
        "f" * 40,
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


def test_complete_summary_appends_findings_table(repo):
    plan = _scratch_plan(repo, _plan_with_phases(2))
    spawner = StubSpawner(repo)
    for label in ("1", "2"):
        _wire_normal_phase(spawner, label)

    def opts(**kw):
        return conductor.ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing(), _passing()]),
            autonomous=True,
            skip_ci_parity=True,
            **kw,
        )

    first = conductor.conduct(opts())
    assert first.status == "complete", first.summary
    shas = [p["commit_sha"] for p in first.state["completed_phases"]]
    # No reviewer data recorded: every row is a placeholder, not a findings count.
    assert first.summary.endswith(
        "\n\n| Phase | commit_sha | Count | Findings |\n"
        "| --- | --- | --- | --- |\n"
        f"| 1 | {shas[0]} | - | - |\n"
        f"| 2 | {shas[1]} | - | - |"
    )

    state_file = conductor._state_path(opts())
    state = json.loads(state_file.read_text())
    state["completed_phases"][0]["reviewer_findings"] = [
        {"category": "Bug", "severity": "Important"}
    ]
    state["completed_phases"][1]["reviewer_findings"] = []
    state_file.write_text(json.dumps(state))

    resumed = conductor.conduct(opts(resume=True))
    assert resumed.status == "complete", resumed.summary
    table = conductor.render_reviewer_findings_table(resumed.state)
    assert table.splitlines()[2:] == [
        f"| 1 | {shas[0]} | 1 | Bug (Important) |",
        f"| 2 | {shas[1]} | 0 | - |",
    ]
    assert resumed.summary.endswith(f"\n\n{table}")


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


def test_lock_stale_break(tmp_path: Path):
    lockfile = tmp_path / "state.json.lock"
    # Manually plant a stale lockfile.
    lockfile.write_text(f"{os.getpid() ^ 0xDEAD}\n")
    old = time.time() - (STALE_SECONDS + 60)
    os.utime(lockfile, (old, old))
    # Acquire should break the stale lock rather than raise.
    with StateLock(lockfile):
        pass
