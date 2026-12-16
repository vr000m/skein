"""State-schema migration tests for the Codex conductor."""

from __future__ import annotations

import json
import subprocess
from datetime import UTC, datetime
from pathlib import Path

import pytest

from conduct import conductor
from conduct.conductor import ConductOptions, _state_path
from conduct.marker import compute_plan_hash, write_marker


def _git(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args], cwd=str(cwd), capture_output=True, text=True, check=check
    )


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    _git(["init", "-q"], tmp_path)
    _git(["config", "user.email", "harness@test"], tmp_path)
    _git(["config", "user.name", "Harness"], tmp_path)
    _git(["config", "commit.gpgsign", "false"], tmp_path)
    (tmp_path / "README.md").write_text("seed\n")
    _git(["add", "README.md"], tmp_path)
    _git(["commit", "-q", "-m", "seed"], tmp_path)
    return tmp_path


def _plan(repo: Path) -> Path:
    plan_dir = repo / "docs" / "dev_plans"
    plan_dir.mkdir(parents=True, exist_ok=True)
    plan = plan_dir / "20260513-schema-migration.md"
    plan.write_text(
        "# Scratch\n"
        "## Implementation Checklist\n"
        "\n"
        "### Phase 1: Phase 1\n"
        "\n"
        "**Impl files:** src/p1.py\n"
        "**Test files:** tests/test_p1.py\n"
        "**Test command:** `true`\n"
        "\n"
        "- [ ] task 1\n"
    )
    write_marker(plan)
    return plan


def _opts(repo: Path, plan: Path, **overrides) -> ConductOptions:
    return ConductOptions(
        plan_path=plan, repo_root=repo, spawn=lambda r: "", **overrides
    )


def _seed_state(opts: ConductOptions, payload: dict) -> Path:
    sp = _state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    sp.write_text(json.dumps(payload))
    return sp


def _base_state(repo: Path, plan: Path) -> dict:
    return {
        "plan_path": str(plan),
        "plan_content_hash": compute_plan_hash(plan),
        "base_sha": _git(["rev-parse", "HEAD"], repo).stdout.strip(),
        "completed_phases": [],
        "iteration_count": 0,
    }


def test_absent_schema_version_resumes_cleanly_and_persists_v3(repo) -> None:
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    sp = _seed_state(opts, _base_state(repo, plan))

    state, existed = conductor._load_or_init_state(opts, compute_plan_hash(plan))
    assert existed is True
    assert state["schema_version"] == 1
    assert state["state_author"] == "codex"
    assert state["stall_signatures"] == []
    assert state["stall_count"] == 0
    assert "plan_id" in state

    conductor._persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3
    assert on_disk["ci_parity_dispatched"] is False


@pytest.mark.parametrize("version", [1, 2])
def test_old_state_loads_and_saves_as_v3(repo, version, capsys) -> None:
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    old_state = _base_state(repo, plan) | {
        "schema_version": version,
        "phase_index": 1,
        "completed_phases": [
            {"index": 0, "label": "1", "title": "Phase 1", "commit_sha": "deadbeef"}
        ],
        "stall_signatures": ["aaaa", "bbbb"],
        "stall_count": 1,
        "autonomous": True,
        "plan_id": "0123456789ab",
        "state_author": "codex",
        "ci_parity_request": {
            "plan_path": str(plan),
            "base_sha": "deadbeef",
            "head_sha": "cafebabe",
            "ci_entrypoint_kind": "make",
            "ci_cmd": "make ci",
            "repo_root": str(repo),
            "plan_id": "0123456789ab",
            "request_written_at_unix": 12345.0,
        },
        "ci_parity_request_written_at": 12345.0,
        "ci_parity_result": {"status": "passed"},
        "ci_parity_dispatched": True,
        "ci_parity_missing_resume_count": 0,
    }
    sp = _seed_state(opts, old_state)
    original_text = sp.read_text()

    state, existed = conductor._load_or_init_state(opts, compute_plan_hash(plan))
    assert existed is True
    assert capsys.readouterr().err == ""
    assert sp.read_text() == original_text
    assert {key: state[key] for key in old_state} == old_state
    assert "last_updated" not in state
    assert "session_id" not in state
    assert "reviewer_findings" not in state["completed_phases"][0]

    conductor._persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert {key: on_disk[key] for key in old_state} == old_state | {"schema_version": 3}
    assert "last_updated" in on_disk
    assert "session_id" not in on_disk


@pytest.mark.parametrize("session_fields", [{}, {"session_id": "already-recorded"}])
def test_v3_state_written_and_read(repo, session_fields, capsys, monkeypatch) -> None:
    monkeypatch.setenv("CLAUDE_CODE_SESSION_ID", "other-runtime-session")
    plan = _plan(repo)
    opts = _opts(repo, plan)
    plan_hash = compute_plan_hash(plan)
    state, existed = conductor._load_or_init_state(opts, plan_hash)
    assert existed is False
    assert "last_updated" not in state
    assert "session_id" not in state
    state.update(session_fields)
    state["completed_phases"] = [{"index": 0, "reviewer_findings": []}]

    conductor._persist_state(opts, state)
    written = json.loads(_state_path(opts).read_text())
    assert written["schema_version"] == 3
    timestamp_format = "%Y-%m-%dT%H:%M:%SZ"
    timestamp = written["last_updated"]
    assert (
        datetime.strptime(timestamp, timestamp_format)
        .replace(tzinfo=UTC)
        .strftime(timestamp_format)
        == timestamp
    )
    assert {key: written[key] for key in session_fields} == session_fields
    assert ("session_id" in written) == bool(session_fields)

    loaded, existed = conductor._load_or_init_state(opts, plan_hash)
    assert existed is True
    assert loaded == written == state
    assert capsys.readouterr().err == ""

    loaded["last_updated"] = "2000-01-01T00:00:00Z"
    conductor._persist_state(opts, loaded)
    assert loaded["last_updated"] != "2000-01-01T00:00:00Z"
    assert json.loads(_state_path(opts).read_text()) == loaded


def test_unknown_schema_version_99_resumes_with_one_shot_stderr_warning(
    repo,
    capsys: pytest.CaptureFixture[str],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    monkeypatch.setattr(conductor, "_UNKNOWN_SCHEMA_VERSION_WARNED", False)
    _seed_state(
        opts,
        _base_state(repo, plan)
        | {
            "schema_version": 99,
            "last_updated": "2026-12-13T00:00:00Z",
            "ci_parity_dispatched": True,
            "ci_parity_missing_resume_count": 2,
            "future_field": {"data": 1},
        },
    )

    state, existed = conductor._load_or_init_state(opts, compute_plan_hash(plan))
    assert existed is True
    assert state["schema_version"] == 99
    assert state["last_updated"] == "2026-12-13T00:00:00Z"
    assert state["ci_parity_dispatched"] is True
    assert state["ci_parity_missing_resume_count"] == 2

    err = capsys.readouterr().err
    warning = "state file written by newer schema_version=99; reading known fields only"
    assert err.count(warning) == 1

    conductor._load_or_init_state(opts, compute_plan_hash(plan))
    err = capsys.readouterr().err
    assert warning not in err

    conductor._persist_state(opts, state)
    saved = json.loads(_state_path(opts).read_text())
    assert saved["schema_version"] == 99
    assert saved["future_field"] == {"data": 1}


_ABSENT = object()


@pytest.mark.parametrize(
    ("stored", "saved"),
    [
        (_ABSENT, 3),
        (1, 3),
        (2, 3),
        (3, 3),
        (4, 4),
        (99, 99),
        (True, None),
        ("4", None),
        (4.0, None),
        (None, None),
        (10**15 - 1, 10**15 - 1),
        (10**15, 3),
        (10**4000, 3),
        (-4, 3),
    ],
    ids=[
        "absent",
        "1",
        "2",
        "3",
        "4",
        "99",
        "true",
        "string-4",
        "float-4",
        "null",
        "15-digits",
        "16-digits",
        "4001-digits",
        "negative",
    ],
)
def test_save_never_downgrades_a_newer_schema_version(
    repo, monkeypatch, capsys, stored, saved
):
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    plan_hash = compute_plan_hash(plan)
    seeded = _base_state(repo, plan)
    if stored is not _ABSENT:
        seeded["schema_version"] = stored
    sp = _seed_state(opts, seeded)

    if saved is None:
        original = sp.read_bytes()
        with pytest.raises(
            conductor.UnsafeConductPathError, match="schema_version must be an int"
        ):
            conductor._load_or_init_state(opts, plan_hash)
        assert sp.read_bytes() == original
        return

    expected_warning = (
        f"state file written by newer schema_version={saved}; reading known fields only\n"
        if saved > 3
        else ""
    )
    for _ in range(2):
        monkeypatch.setattr(conductor, "_UNKNOWN_SCHEMA_VERSION_WARNED", False)
        original = sp.read_bytes()
        state, existed = conductor._load_or_init_state(opts, plan_hash)
        assert existed is True
        assert capsys.readouterr().err == expected_warning
        assert sp.read_bytes() == original
        conductor._persist_state(opts, state)
        assert json.loads(sp.read_text())["schema_version"] == saved
