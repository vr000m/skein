"""State-schema migration tests.

Covers the on-disk schema_version transitions exercised through a full
``conduct()`` resume round-trip (vs. the loader-only tests in
``test_conductor_harness.py``):

- absent ``schema_version`` resumes cleanly, next save emits v3.
- explicit ``schema_version: 1`` / ``2`` resume cleanly, next save emits v3
  with the old fields intact and no v3 field defaulted.
- v3 state is stamped on every save and read back unchanged.
- An unknown future ``schema_version`` resumes with the one-shot warning.
"""

from __future__ import annotations

import json
import subprocess
import warnings
from datetime import UTC, datetime
from pathlib import Path

import pytest
from conductor import (
    _STATE_SCHEMA_VERSION,
    ConductOptions,
    _load_or_init_state,
    _persist_state,
    _state_path,
)
from marker import write_marker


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


def _plan(repo: Path, n_phases: int = 1) -> Path:
    parts = ["# Scratch", "## Implementation Checklist", ""]
    for i in range(1, n_phases + 1):
        parts.append(f"### Phase {i}: Phase {i}")
        parts.append("")
        parts.append(f"**Impl files:** src/p{i}.py")
        parts.append(f"**Test files:** tests/test_p{i}.py")
        parts.append("**Test command:** `true`")
        parts.append("")
        parts.append(f"- [ ] task {i}")
    plan_dir = repo / "docs" / "dev_plans"
    plan_dir.mkdir(parents=True, exist_ok=True)
    plan = plan_dir / "20260513-schema-migration.md"
    plan.write_text("\n".join(parts) + "\n")
    write_marker(plan)
    return plan


def _opts(repo: Path, plan: Path, **kw) -> ConductOptions:
    return ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda r: "",
        **kw,
    )


def _seed_state(opts: ConductOptions, payload: dict) -> Path:
    """Write a hand-crafted state file at the runtime-specific path."""
    sp = _state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    sp.write_text(json.dumps(payload))
    return sp


# ---------------------------------------------------------------------------
# absent-schema-version-resumes-cleanly
# ---------------------------------------------------------------------------


def test_absent_schema_version_resumes_cleanly(repo):
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    sp = _seed_state(
        opts,
        {
            "plan_path": str(plan),
            "completed_phases": [],
            "iteration_count": 0,
        },
    )

    before = sp.read_text()
    state = _load_or_init_state(opts)
    # Absent is read as 1; resume backfills v1 defaults in memory and leaves
    # the file for conduct() to save once the state is accepted.
    assert sp.read_text() == before
    assert state["schema_version"] == 1
    assert state["stall_signatures"] == []
    assert state["stall_count"] == 0
    assert state["plan_id"]
    assert state["state_author"] == "claude"

    _persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3


# ---------------------------------------------------------------------------
# explicit-schema-version-1-resumes-cleanly
# ---------------------------------------------------------------------------


def test_explicit_schema_version_1_resumes_cleanly(repo):
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    sp = _seed_state(
        opts,
        {
            "plan_path": str(plan),
            "schema_version": 1,
            "completed_phases": [],
            "iteration_count": 0,
        },
    )

    before = sp.read_text()
    state = _load_or_init_state(opts)
    assert sp.read_text() == before
    assert state["stall_signatures"] == []

    state["ci_parity_request"] = {"plan_id": "x", "request_written_at_unix": 0.0}
    _persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3
    assert on_disk["ci_parity_request"]["plan_id"] == "x"


# ---------------------------------------------------------------------------
# v2-state-file-roundtrip
# ---------------------------------------------------------------------------


def test_v2_state_file_roundtrip(repo):
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    full_v2 = {
        "plan_path": str(plan),
        "schema_version": 2,
        "completed_phases": [],
        "iteration_count": 0,
        "stall_signatures": ["aaaa", "bbbb"],
        "stall_count": 1,
        "autonomous": True,
        "plan_id": "0123456789ab",
        "state_author": "claude",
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
        "ci_parity_result": None,
        "ci_parity_dispatched": False,
        "ci_parity_missing_resume_count": 0,
    }
    sp = _seed_state(opts, full_v2)

    state = _load_or_init_state(opts)
    for key, value in full_v2.items():
        assert key in state, key
        if key != "schema_version":
            assert state[key] == value, key

    _persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3
    # All Phase 3 fields survive the round-trip.
    for key in (
        "ci_parity_request",
        "ci_parity_request_written_at",
        "ci_parity_dispatched",
        "ci_parity_missing_resume_count",
    ):
        assert key in on_disk, key


# ---------------------------------------------------------------------------
# unknown-schema-version-99-resumes-with-warning
# ---------------------------------------------------------------------------


def test_unknown_schema_version_99_resumes_with_warning(repo, monkeypatch):
    plan = _plan(repo)
    opts = _opts(repo, plan, resume=True)
    _seed_state(
        opts,
        {
            "plan_path": str(plan),
            "schema_version": 99,
            "completed_phases": [],
            "iteration_count": 0,
        },
    )

    # Reset the one-shot suppression flag so this test sees the warning even
    # if a sibling test already triggered it in the same process.
    monkeypatch.setattr("conductor._UNKNOWN_SCHEMA_VERSION_WARNED", False)

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        state = _load_or_init_state(opts)

    msgs = [str(w.message) for w in caught]
    assert any("schema_version=99" in m for m in msgs), msgs
    # The known-subset backfill ran: v1 defaults are populated.
    assert state["stall_signatures"] == []
    assert state["plan_id"]


# ---------------------------------------------------------------------------
# v1 / v2 -> v3 on save; v3 write and read; future version
# ---------------------------------------------------------------------------


def _complete_old_state(plan: Path, version: int) -> dict:
    """A state with every v1 loader default present, so loading it is a no-op."""
    return {
        "plan_path": str(plan),
        "plan_content_hash": "a" * 40,
        "last_summary": "kept",
        "schema_version": version,
        "phase_index": 1,
        "completed_phases": [
            {"index": 0, "label": "1", "title": "Phase 1", "commit_sha": "deadbeef"}
        ],
        "iteration_count": 0,
        "status": "awaiting_user",
        "stall_signatures": [],
        "stall_count": 0,
        "plan_id": "0123456789ab",
        "state_author": "claude",
    }


@pytest.mark.parametrize("version", [1, 2])
def test_old_state_loads_unchanged_and_saves_as_v3(repo, version, monkeypatch):
    monkeypatch.setenv("CLAUDE_CODE_SESSION_ID", "sess-1")
    plan = _plan(repo)
    opts = _opts(repo, plan)
    old_state = _complete_old_state(plan, version)
    sp = _seed_state(opts, old_state)
    original_text = sp.read_text()

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        state = _load_or_init_state(opts)
    assert not caught
    assert sp.read_text() == original_text
    assert state == old_state
    assert "last_updated" not in state
    assert "session_id" not in state
    assert "reviewer_findings" not in state["completed_phases"][0]

    _persist_state(opts, state)
    on_disk = json.loads(sp.read_text())
    assert {k: on_disk[k] for k in old_state} == old_state | {"schema_version": 3}
    assert "last_updated" in on_disk


def test_state_schema_version_constant_is_3():
    assert _STATE_SCHEMA_VERSION == 3


def test_v3_written_on_every_save_and_read_back(repo, monkeypatch):
    monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
    plan = _plan(repo)
    opts = _opts(repo, plan)
    state = _load_or_init_state(opts)
    assert "session_id" not in state
    state["completed_phases"] = [{"index": 0, "reviewer_findings": []}]

    _persist_state(opts, state)
    written = json.loads(_state_path(opts).read_text())
    assert written["schema_version"] == 3
    assert written["completed_phases"] == [{"index": 0, "reviewer_findings": []}]

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        loaded = _load_or_init_state(opts)
    assert not caught
    assert loaded["schema_version"] == 3
    assert loaded["last_updated"] == written["last_updated"]
    assert loaded["completed_phases"] == written["completed_phases"]

    # Stamped again on a later save even though the version is already 3.
    loaded["last_updated"] = "2000-01-01T00:00:00Z"
    _persist_state(opts, loaded)
    assert json.loads(_state_path(opts).read_text())["last_updated"] != (
        "2000-01-01T00:00:00Z"
    )


def test_last_updated_is_utc_iso8601_after_save(repo):
    plan = _plan(repo)
    opts = _opts(repo, plan)
    state = _load_or_init_state(opts)
    _persist_state(opts, state)
    stamp = json.loads(_state_path(opts).read_text())["last_updated"]
    fmt = "%Y-%m-%dT%H:%M:%SZ"
    assert datetime.strptime(stamp, fmt).replace(tzinfo=UTC).strftime(fmt) == stamp


def test_session_id_copied_from_env_when_set(repo, monkeypatch):
    monkeypatch.setenv("CLAUDE_CODE_SESSION_ID", "sess-abc")
    plan = _plan(repo)
    opts = _opts(repo, plan)
    _seed_state(opts, _complete_old_state(plan, 2))
    state = _load_or_init_state(opts)
    assert "session_id" not in state
    _persist_state(opts, state)
    assert json.loads(_state_path(opts).read_text())["session_id"] == "sess-abc"


@pytest.mark.parametrize("env", [None, ""])
def test_session_id_absent_when_env_unset_or_empty(repo, monkeypatch, env):
    if env is None:
        monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
    else:
        monkeypatch.setenv("CLAUDE_CODE_SESSION_ID", env)
    plan = _plan(repo)
    opts = _opts(repo, plan)
    state = _load_or_init_state(opts)
    _persist_state(opts, state)
    assert "session_id" not in json.loads(_state_path(opts).read_text())


def test_unknown_future_version_warns_once_reads_known_fields(repo, monkeypatch):
    plan = _plan(repo)
    opts = _opts(repo, plan)
    _seed_state(
        opts,
        _complete_old_state(plan, 4)
        | {"last_updated": "2026-12-13T00:00:00Z", "future_field": {"data": 1}},
    )
    monkeypatch.setattr("conductor._UNKNOWN_SCHEMA_VERSION_WARNED", False)

    with warnings.catch_warnings(record=True) as first:
        warnings.simplefilter("always")
        state = _load_or_init_state(opts)
    with warnings.catch_warnings(record=True) as second:
        warnings.simplefilter("always")
        _load_or_init_state(opts)

    assert sum("schema_version=4" in str(w.message) for w in first) == 1
    assert not any("schema_version=4" in str(w.message) for w in second)
    assert state["last_summary"] == "kept"
    assert state["last_updated"] == "2026-12-13T00:00:00Z"


@pytest.mark.parametrize("version", [1, 2, 3])
def test_known_versions_do_not_warn(repo, monkeypatch, version):
    plan = _plan(repo)
    opts = _opts(repo, plan)
    _seed_state(opts, _complete_old_state(plan, version))
    monkeypatch.setattr("conductor._UNKNOWN_SCHEMA_VERSION_WARNED", False)
    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter("always")
        _load_or_init_state(opts)
    assert not caught


_ABSENT = object()


# stored schema_version -> version every later save writes. Only a genuine
# integer above the current version, of at most 15 digits, survives: a save
# never relabels a newer writer's file as older.
@pytest.mark.parametrize(
    ("stored", "saved"),
    [
        (_ABSENT, 3),
        (1, 3),
        (2, 3),
        (3, 3),
        (4, 4),
        (99, 99),
        (True, 3),
        ("4", 3),
        (4.0, 3),
        (None, 3),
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
def test_save_never_downgrades_a_newer_schema_version(repo, monkeypatch, stored, saved):
    plan = _plan(repo)
    opts = _opts(repo, plan)
    seeded = _complete_old_state(plan, 1)
    del seeded["last_summary"]  # backfill makes the load save the file
    if stored is _ABSENT:
        del seeded["schema_version"]
    else:
        seeded["schema_version"] = stored
    sp = _seed_state(opts, seeded)

    warning = f"newer schema_version={saved}; reading known fields only"
    for _ in range(2):
        monkeypatch.setattr("conductor._UNKNOWN_SCHEMA_VERSION_WARNED", False)
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always")
            state = _load_or_init_state(opts)
        warned = [str(w.message) for w in caught if "newer schema_version" in str(w)]
        assert warned == [f"state file written by {warning}"] * (saved > 3)
        assert json.loads(sp.read_text())["schema_version"] == saved
        _persist_state(opts, state)
        assert json.loads(sp.read_text())["schema_version"] == saved
