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
        [{"category": "Bug", "severity": "Important", "finding": "f"}],
        [
            {"category": "Risk", "severity": "Critical", "finding": "f"},
            {"category": "Scope", "severity": "Minor", "finding": "f"},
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
    original = [{"category": "Clarity", "severity": "Minor", "finding": "f"}]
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
        reviewer_findings=[{"category": "Bug", "severity": "Critical", "finding": "f"}],
    )
    assert outcome.status == "awaiting_user"
    recorded = state["completed_phases"][0]
    assert recorded["commit_sha"] is None
    assert recorded["reviewer_findings"] is None
    assert json.loads(conductor._state_path(opts).read_text())["completed_phases"] == [
        recorded
    ]
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        "| 1 | - | - | - |"
    ]


_SHA = "a" * 40
_VALID = [{"category": "Bug", "severity": "Important", "finding": "x"}]
_MALFORMED = {
    "not-a-list": "Bug",
    "null-row": [None],
    "int-row": [7],
    "missing-severity": [{"category": "Logic"}],
    "non-string-category": [{"category": 3, "severity": "Minor"}],
    "non-string-severity": [{"category": "Logic", "severity": 3}],
    "mixed": [_VALID[0], None],
    "missing-finding": [{"category": "Bug", "severity": "Minor"}],
    "non-string-finding": [{"category": "Bug", "severity": "Minor", "finding": 1}],
    "non-string-suggestion": [_VALID[0] | {"suggestion": 2}],
    "oversized": [_VALID[0] | {"finding": "x" * (64 * 1024)}],
}
# (findings, commit_sha) -> expected stored value; _ABSENT means no key.
_ABSENT = object()
_FINDINGS_CELLS = [
    ("none", None, _SHA, _ABSENT, "-", "-"),
    ("none-null-sha", None, None, _ABSENT, "-", "-"),
    ("empty", [], _SHA, [], "0", "-"),
    ("empty-null-sha", [], None, None, "-", "-"),
    ("valid", _VALID, _SHA, _VALID, "1", "Bug (Important)"),
    ("valid-null-sha", _VALID, None, None, "-", "-"),
    *(
        (f"valid-suggestion-{name}", rows, _SHA, rows, "1", "Bug (Important)")
        for name, rows in (
            ("string", [_VALID[0] | {"suggestion": "fix"}]),
            ("null", [_VALID[0] | {"suggestion": None}]),
        )
    ),
    *(
        (f"malformed-{name}", value, sha, _ABSENT, "-", "-")
        for name, value in _MALFORMED.items()
        for sha in (_SHA, None)
    ),
]


@pytest.mark.parametrize(
    ("findings", "sha", "stored", "count", "labels"),
    [cell[1:] for cell in _FINDINGS_CELLS],
    ids=[
        f"{cell[0]}-{'sha' if cell[2] else 'nosha'}"
        if cell[0].startswith("malformed")
        else cell[0]
        for cell in _FINDINGS_CELLS
    ],
)
def test_record_completed_phase_findings_state_space(
    findings, sha, stored, count, labels
):
    state: dict = {}
    entry = {"index": 0, "label": "1", "title": "One", "commit_sha": sha}
    conductor.record_completed_phase(state, entry, findings)
    recorded = state["completed_phases"][0]
    if stored is _ABSENT:
        assert "reviewer_findings" not in recorded
    else:
        assert recorded["reviewer_findings"] == stored
    sha_cell = sha or "-"
    assert conductor.render_reviewer_findings_table(state).splitlines()[2:] == [
        f"| 1 | {sha_cell} | {count} | {labels} |"
    ]


@pytest.mark.parametrize(
    ("existing", "expected_labels"),
    [
        ([], [(0, "1")]),
        ([(0, "1")], [(0, "1")]),  # resumed phase replaces its own entry
        ([(1, "1")], [(1, "1"), (0, "1")]),  # repeated label, other position
        ([(0, "2")], [(0, "2"), (0, "1")]),  # same position, other label
        ([(1, "2")], [(1, "2"), (0, "1")]),
    ],
)
def test_record_completed_phase_keys_by_position_and_label(existing, expected_labels):
    state = {
        "completed_phases": [
            {"index": i, "label": lbl, "title": "old", "commit_sha": "o" * 40}
            for i, lbl in existing
        ]
    }
    entry = {"index": 0, "label": "1", "title": "new", "commit_sha": _SHA}
    conductor.record_completed_phase(state, entry, [])
    entries = state["completed_phases"]
    assert state["phase_index"] == len(expected_labels)
    assert [(e["index"], e["label"]) for e in entries] == expected_labels
    replaced = [e for e in entries if (e["index"], e["label"]) == (0, "1")]
    assert replaced == [entry]


def _reviewer_report(**overrides) -> str:
    payload = {
        "role": "reviewer",
        "phase_position": 1,
        "phase_label": "2",
        "findings": _VALID,
    } | overrides
    return f"review\n```json\n{json.dumps(payload)}\n```"


def _raw_reviewer_report(row_extra: str = "", top_extra: str = "") -> str:
    """Report text spliced by hand, for values ``json.dumps`` cannot emit."""
    row = '{"category": "Bug", "severity": "Important", "finding": "x"' + row_extra
    return (
        "review\n```json\n"
        '{"role": "reviewer", "phase_position": 1, "phase_label": "2", '
        f'"findings": [{row}}}]{top_extra}}}\n```'
    )


def _nested(depth: int) -> str:
    return "[" * depth + "]" * depth


_DEPTH = conductor._MAX_REVIEWER_FINDINGS_DEPTH
_AT_DEPTH_LIMIT = [_VALID[0] | {"x": json.loads(_nested(_DEPTH - 2))}]


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        (_reviewer_report(), _VALID),
        (_reviewer_report(findings=[]), []),
        (_reviewer_report(phase_position=0), None),
        (_reviewer_report(phase_label="1"), None),
        (_reviewer_report(findings=[None, 7, {"category": "Logic"}]), None),
        (_reviewer_report(role="implementer"), None),
        ("no json block", None),
        ("```json\n[1, 2]\n```", None),
        ('```json\n{"role": \n```', None),
        (_raw_reviewer_report(row_extra=', "x": ' + "9" * 5000), None),
        (_raw_reviewer_report(top_extra=', "x": ' + "9" * 5000), None),
        (_raw_reviewer_report(row_extra=', "x": ' + _nested(100_000)), None),
        (_raw_reviewer_report(row_extra=', "x": ' + _nested(1_000)), None),
        (_raw_reviewer_report(row_extra=', "x": ' + _nested(_DEPTH - 1)), None),
        (
            _raw_reviewer_report(row_extra=', "x": ' + _nested(_DEPTH - 2)),
            _AT_DEPTH_LIMIT,
        ),
    ],
    ids=[
        "valid",
        "clean",
        "other-position",
        "other-label",
        "malformed-rows",
        "wrong-role",
        "unparseable",
        "not-an-object",
        "truncated-json",
        "row-int-too-long",
        "top-int-too-long",
        "nesting-past-parser-limit",
        "nesting-past-encoder-limit",
        "nesting-one-past-depth-cap",
        "nesting-at-depth-cap",
    ],
)
def test_reviewer_report_to_stored_entry(text, expected):
    findings = conductor.reviewer_findings_from_report(text, 1, "2")
    assert findings == expected
    state: dict = {}
    conductor.record_completed_phase(
        state, {"index": 1, "label": "2", "title": "Two", "commit_sha": _SHA}, findings
    )
    recorded = state["completed_phases"][0]
    if expected is None:
        assert "reviewer_findings" not in recorded
    else:
        assert recorded["reviewer_findings"] == expected
    # Whatever the report held, the phase entry must still save and reload.
    assert json.loads(conductor._state_text_within_read_cap(state)) == state
    conductor.render_reviewer_findings_table(state)


_SURROGATE_ESCAPES = {
    "lone-high": ("\\ud800", "�"),
    "lone-low": ("\\udfff", "�"),
    "reversed-pair": ("\\udc00\\ud800", "��"),
    "valid-pair": ("\\ud83d\\ude00", "\U0001f600"),
    "plain": ("ok", "ok"),
}


@pytest.mark.parametrize("field", ["category", "severity", "finding", "suggestion"])
@pytest.mark.parametrize(
    ("escape", "rendered"), _SURROGATE_ESCAPES.values(), ids=list(_SURROGATE_ESCAPES)
)
def test_accepted_finding_always_renders_as_utf8(field, escape, rendered):
    row = {"category": "Bug", "severity": "Important", "finding": "x"}
    row_text = json.dumps(row)[:-1] + f', "{field}": "{escape}"}}'
    text = (
        "review\n```json\n"
        '{"role": "reviewer", "phase_position": 1, "phase_label": "2", '
        f'"findings": [{row_text}]}}\n```'
    )
    findings = conductor.reviewer_findings_from_report(text, 1, "2")
    assert findings is not None
    decoded = json.loads('"' + escape + '"')
    assert findings[0][field] == decoded
    state: dict = {}
    entry = {"index": 1, "label": "2" + decoded, "commit_sha": _SHA}
    conductor.record_completed_phase(state, entry, findings)
    assert json.loads(conductor._state_text_within_read_cap(state)) == state
    table = conductor.render_reviewer_findings_table(state)
    table.encode("utf-8")
    row_line = table.splitlines()[2]
    assert row_line.startswith(f"| 2{rendered} |")
    if field in ("category", "severity"):
        assert rendered in row_line


@pytest.mark.parametrize("staged", [False, True], ids=["no-op", "commit"])
def test_boundary_branches_save_the_recorded_phase(boundary_state, monkeypatch, staged):
    opts, state = boundary_state
    base = state["base_sha"]
    new_head = "b" * 40
    heads = iter([base, new_head] if staged else [base])
    monkeypatch.setattr(conductor, "_head_sha", lambda _: next(heads))
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "diff" if staged else "")
    monkeypatch.setattr(conductor, "_staged_paths", lambda _: ["src.py"])

    def successful_commit(args, cwd, *, check):
        assert staged and args[0] == "commit"
        return subprocess.CompletedProcess(args, 0, "", "")

    monkeypatch.setattr(conductor, "_git", successful_commit)
    outcome = conductor._commit_phase(
        opts, state, Phase(0, "1", "Phase 1"), base, "passed", [], []
    )
    assert outcome.status == "running"
    on_disk = json.loads(conductor._state_path(opts).read_text())
    assert on_disk["phase_index"] == 1
    assert on_disk["completed_phases"] == state["completed_phases"]
    recorded = on_disk["completed_phases"][0]
    assert recorded["commit_sha"] == (new_head if staged else base)
    assert recorded["reviewer_findings"] == []
    assert recorded.get("no_op", False) is not staged


_CAP = conductor._MAX_LEGACY_STATE_BYTES
_ROW_TEXT = "y" * (60 * 1024)  # one row just under the per-phase budget


def _sized_state(phases: int, pad_to: int | None = None) -> dict:
    state: dict = {"last_summary": "", "status": "running"}
    for position in range(phases):
        conductor.record_completed_phase(
            state,
            {"index": position, "label": str(position), "commit_sha": _SHA},
            [_VALID[0] | {"finding": _ROW_TEXT}],
        )
    if pad_to is not None:
        state["schema_version"] = conductor.STATE_SCHEMA_VERSION
        state["last_updated"] = "2026-01-01T00:00:00Z"
        size = len(json.dumps(state, indent=2).encode())
        state["last_summary"] = "z" * (pad_to - size)
    return state


# (phases, pad_to) -> outcome. "kept": findings survive; "dropped": findings
# removed so the file fits; "refused": no write, prior file unchanged.
@pytest.mark.parametrize(
    ("phases", "pad_to", "outcome"),
    [
        (0, None, "kept"),
        (1, None, "kept"),
        (15, None, "kept"),
        (17, None, "dropped"),
        (40, None, "dropped"),
        (0, _CAP, "kept"),
        (0, _CAP + 1, "refused"),
        (2, _CAP + 1, "dropped"),
    ],
    ids=[
        "empty",
        "one-phase",
        "under-cap",
        "just-over-cap",
        "far-over-cap",
        "exactly-cap",
        "cap-plus-one-no-findings",
        "cap-plus-one-with-findings",
    ],
)
def test_saved_state_always_loads(tmp_path, phases, pad_to, outcome):
    opts = conductor.ConductOptions(
        plan_path=tmp_path / "plan.md",
        repo_root=tmp_path,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
    )
    conductor._persist_state(opts, {"status": "running"})
    sp = conductor._state_path(opts)
    prior = sp.read_bytes()
    state = _sized_state(phases, pad_to)
    if outcome == "refused":
        with pytest.raises(RuntimeError, match="read cap"):
            conductor._persist_state(opts, state)
        assert sp.read_bytes() == prior
        return
    conductor._persist_state(opts, state)
    assert sp.stat().st_size <= _CAP
    loaded = json.loads(conductor._safe_read_state_text(sp))
    assert loaded == state
    has_findings = [
        "reviewer_findings" in entry for entry in loaded.get("completed_phases", [])
    ]
    assert has_findings == [outcome == "kept"] * phases


def test_repeated_phase_label_completes_every_phase(boundary_state, monkeypatch):
    opts, state = boundary_state
    opts.plan_path.write_text(
        "# Scratch\n## Implementation Checklist\n\n"
        "### Phase 1: First\n\n**Test command:** `true`\n\n- [ ] a\n\n"
        "### Phase 1: Second\n\n**Test command:** `true`\n\n- [ ] b\n"
    )
    opts.autonomous = True
    opts.skip_ci_parity = True
    monkeypatch.setattr(conductor, "run_preflight", lambda _: None)
    head = state["base_sha"]
    commit_shas = iter(["b" * 40, "c" * 40])
    monkeypatch.setattr(conductor, "_head_sha", lambda _: head)
    monkeypatch.setattr(conductor, "_staged_diff", lambda _: "diff")
    monkeypatch.setattr(conductor, "_staged_paths", lambda _: ["src.py"])

    def successful_commit(args, cwd, *, check):
        nonlocal head
        assert args[0] == "commit"
        head = next(commit_shas)
        return subprocess.CompletedProcess(args, 0, "", "")

    def spawn(req):
        payload = {
            "role": req.role,
            "phase_position": req.phase_position,
            "phase_label": req.phase_label,
            "iteration": req.iteration,
        }
        if req.role == "implementer":
            payload.update(
                files_changed=[],
                summary="stub",
                flags={
                    "blocked": False,
                    "test_contract_mismatch": False,
                    "needs_test_coverage": [],
                },
            )
        else:
            assert req.role == "test-writer"
            payload.update(
                test_files_added=[],
                test_commands=["true"],
                coverage_summary="stub",
                flags={"blocked": False, "needs_impl_clarification": None},
            )
        return f"```json\n{json.dumps(payload)}\n```"

    monkeypatch.setattr(conductor, "_git", successful_commit)
    opts.spawn = spawn
    result = conductor.conduct(opts)
    assert result.status == "complete", result.summary
    entries = result.state["completed_phases"]
    assert result.state["phase_index"] == len(entries) == 2
    assert [(e["index"], e["label"], e["title"], e["commit_sha"]) for e in entries] == [
        (0, "1", "First", "b" * 40),
        (1, "1", "Second", "c" * 40),
    ]


@pytest.mark.parametrize(
    ("same_plan", "label", "status", "rewritten"),
    [
        (False, "1", "preflight_fail", False),
        (False, "9", "preflight_fail", False),
        (True, "9", "blocked", True),
        (True, "1", "complete", True),
    ],
    ids=["other-plan", "other-plan-bad-prefix", "bad-prefix", "usable"],
)
def test_resume_saves_only_after_state_is_accepted(
    boundary_state, monkeypatch, same_plan, label, status, rewritten
):
    opts, state = boundary_state
    opts.resume = True
    opts.plan_path.write_text("## Implementation Checklist\n### Phase 1: First\n")
    monkeypatch.setattr(conductor, "run_preflight", lambda _: None)
    stored_plan = opts.plan_path if same_plan else opts.plan_path.with_name("other.md")
    sp = conductor._state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    before = json.dumps(
        {
            "plan_path": str(stored_plan),
            "schema_version": 2,
            "status": "complete",
            "ci_parity_dispatched": True,
            "completed_phases": [
                {
                    "index": 0,
                    "label": label,
                    "title": "First",
                    "commit_sha": "c" * 40,
                }
            ],
        }
    )
    sp.write_text(before)
    result = conductor.conduct(opts)
    assert result.status == status, result.summary
    if not rewritten:
        assert sp.read_text() == before
        return
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3
    assert "last_updated" in on_disk
    assert on_disk["status"] == status
    if status == "blocked":
        assert "resume_base_sha" not in on_disk
    else:
        assert on_disk["resume_base_sha"] == state["base_sha"]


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
