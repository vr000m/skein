"""Tests for state-file schema round-trip and lockfile semantics.

The schema test asserts the JSON round-trip for the documented keys; it does
not assert against any runtime code that writes the state file (main Claude
writes it via Bash in the skill flow). Lock tests exercise acquire, release,
contention, and stale-break behaviour on ``lock.StateLock``.
"""

from __future__ import annotations

import dataclasses
import json
import os
import stat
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
    one = [{"category": "Bug", "severity": "Important", "finding": "f"}]
    two = [
        {"category": "Risk", "severity": "Critical", "finding": "f"},
        {"category": "Scope", "severity": "Minor", "finding": "f"},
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
    original = [{"category": "Clarity", "severity": "Minor", "finding": "f"}]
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
        reviewer_findings=[{"category": "Bug", "severity": "Critical", "finding": "f"}],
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


_SHA = "a" * 40
_VALID = [{"category": "Bug", "severity": "Important", "finding": "x"}]
_MALFORMED = {
    "not-a-list": "Bug",
    "null-row": [None],
    "int-row": [7],
    "missing-severity": [{"category": "Logic"}],
    "non-string-category": [{"category": 3, "severity": "Minor"}],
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
    assert [(e["index"], e["label"]) for e in entries] == expected_labels
    replaced = [e for e in entries if (e["index"], e["label"]) == (0, "1")]
    assert replaced == [entry]
    assert state["phase_index"] == len(expected_labels)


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
def test_boundary_branches_save_the_recorded_phase(repo, staged):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    opts = conductor.ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
    )
    base = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    if staged:
        (repo / "src.py").write_text("x = 1\n")
        subprocess.run(["git", "add", "src.py"], cwd=repo, check=True)
    state = {"completed_phases": [], "iteration_count": 0}
    outcome = conductor._commit_phase(
        opts, state, Phase(0, "1", "Phase 1"), base, "passed", [], []
    )
    assert outcome.status == "running"
    on_disk = json.loads(conductor._state_path(opts).read_text())
    assert on_disk["completed_phases"] == state["completed_phases"]
    assert on_disk["completed_phases"][0]["reviewer_findings"] == []
    assert on_disk["completed_phases"][0].get("no_op", False) is not staged
    assert on_disk["phase_index"] == 1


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
        state["schema_version"] = conductor._STATE_SCHEMA_VERSION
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
def test_saved_state_always_loads(tmp_path, monkeypatch, phases, pad_to, outcome):
    monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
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


def _legacy_payload(plan: Path, kind: str, owner: str = "this-plan") -> dict:
    payload = {
        "plan_path": str(plan),
        "plan_content_hash": "a" * 40,
        "base_sha": "b" * 40,
        "phase_index": 1,
        "completed_phases": [
            {"index": 0, "label": "1", "title": "Phase 1", "commit_sha": _SHA}
        ],
        "last_summary": "",
        "iteration_count": 0,
        "status": "awaiting_user",
        "blocker": None,
    }
    if kind == "v2-all-keys":
        payload |= {
            "schema_version": 2,
            "stall_signatures": [],
            "stall_count": 0,
            "plan_id": conductor._compute_cross_runtime_plan_id(plan),
        }
    if owner == "other-plan":
        payload["plan_path"] = str(plan.with_name("other.md"))
    elif owner == "other-author":
        payload["state_author"] = "codex"
    elif owner == "no-owner":
        del payload["plan_path"]
    if kind in ("reindents-past-cap", "past-cap"):
        # Many short items: compact JSON fits the cap, indented JSON does not.
        payload["stall_signatures"] = ["s"] * 2000
        target = _CAP - 500 if kind == "reindents-past-cap" else _CAP + 1
        payload["last_summary"] = "z" * (target - len(json.dumps(payload)))
    return payload


# The single legacy policy: a legacy path is skipped only when nothing is
# there or it parses to a JSON object owned by another plan or runtime. Any
# other entry either migrates or blocks; it never silently restarts.
# Forms whose bytes carry an owner cross every owner; structural forms have
# no readable owner. Outcomes: "migrated" carries completed phases over,
# "fresh" starts a new run, "blocked" hands back, "kept" means an existing
# runtime file wins and the legacy file is not read.
_LEGACY_OWNERS = ("this-plan", "no-owner", "other-plan", "other-author")
_LEGACY_OWNED_FORMS = (
    "compact-under-cap",
    "reindents-past-cap",
    "past-cap",
    "corrupt",
    "unreadable",
    "symlink",
)
_LEGACY_STRUCTURAL_FORMS = {
    "absent": "fresh",
    "v2-all-keys": "migrated",
    "non-object": "blocked",
    "non-string-plan-path": "blocked",
    "non-string-state-author": "blocked",
    "dangling-symlink": "blocked",
    "directory": "blocked",
    "fifo": "blocked",
    "runtime-file-exists": "kept",
}


def _legacy_outcome(form: str, owner: str) -> str:
    foreign = owner in ("other-plan", "other-author")
    if form == "compact-under-cap":
        return "fresh" if foreign else "migrated"
    if form == "reindents-past-cap":
        # Parses, so ownership is known; only this plan's copy fails to save.
        return "fresh" if foreign else "blocked"
    # past-cap, corrupt, unreadable, symlink: the owner cannot be read.
    return "blocked"


_LEGACY_CELLS = [
    *(
        (form, owner, _legacy_outcome(form, owner))
        for form in _LEGACY_OWNED_FORMS
        for owner in _LEGACY_OWNERS
    ),
    *((form, "none", outcome) for form, outcome in _LEGACY_STRUCTURAL_FORMS.items()),
]


def _plant_legacy(legacy: Path, plan: Path, form: str, owner: str) -> None:
    if form == "absent":
        return
    if form == "directory":
        legacy.mkdir()
        return
    if form == "fifo":
        os.mkfifo(legacy)
        return
    if form == "dangling-symlink":
        legacy.symlink_to(legacy.with_name("missing-target.json"))
        return
    if form == "non-object":
        legacy.write_text("[]")
        return
    if form.startswith("non-string-"):
        key = form.removeprefix("non-string-").replace("-", "_")
        legacy.write_text(json.dumps(_legacy_payload(plan, "x") | {key: 7}))
        return
    derived = ("corrupt", "unreadable", "symlink", "runtime-file-exists")
    kind = "compact-under-cap" if form in derived else form
    text = json.dumps(
        _legacy_payload(plan, kind, owner if owner != "none" else "this-plan")
    )
    if form == "corrupt":
        text = text[: len(text) // 2]
    if form == "symlink":
        target = legacy.with_name("symlink-target.json")
        target.write_text(text)
        legacy.symlink_to(target)
        return
    legacy.write_text(text)
    if form == "unreadable":
        legacy.chmod(0)
    if form == "past-cap":
        assert legacy.stat().st_size > _CAP
    if form == "reindents-past-cap":
        assert legacy.stat().st_size <= _CAP


def _legacy_snapshot(legacy: Path) -> tuple:
    try:
        st = legacy.lstat()
    except FileNotFoundError:
        return ("absent",)
    if not stat.S_ISREG(st.st_mode):
        return (
            stat.S_IFMT(st.st_mode),
            os.readlink(legacy) if legacy.is_symlink() else None,
        )
    mode = stat.S_IMODE(st.st_mode)
    legacy.chmod(0o600)
    data = legacy.read_bytes()
    legacy.chmod(mode)
    return (mode, data)


@pytest.mark.parametrize("location", ["pre-partition", "pre-digest"])
@pytest.mark.parametrize(
    ("kind", "owner", "outcome"),
    _LEGACY_CELLS,
    ids=[f"{form}-{owner}" for form, owner, _ in _LEGACY_CELLS],
)
def test_legacy_state_never_restarts_completed_phases(
    repo, monkeypatch, location, kind, owner, outcome
):
    if kind == "unreadable" and os.geteuid() == 0:
        pytest.skip("root reads a mode-000 file")
    monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
    plan = _scratch_plan(repo, _plan_with_phases(2))
    opts = conductor.ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
    )
    legacy = (
        conductor._pre_partition_state_path(opts)
        if location == "pre-partition"
        else conductor._legacy_state_path(opts)
    )
    legacy.parent.mkdir(exist_ok=True)
    _plant_legacy(legacy, plan, kind, owner)
    sp = conductor._state_path(opts)
    if kind == "runtime-file-exists":
        conductor._persist_state(opts, {"plan_path": str(plan), "status": "running"})
    legacy_before = _legacy_snapshot(legacy)
    runtime_before = sp.read_bytes() if sp.exists() else None

    if outcome == "blocked":
        with pytest.raises(conductor.LegacyStateMigrationError, match=legacy.name):
            conductor._load_or_init_state(opts)
        assert not sp.exists()
        result = conductor.conduct(dataclasses.replace(opts, resume=True))
        assert result.status == "blocked"
        assert result.summary == "legacy conduct state cannot be migrated"
        assert str(legacy) in result.diagnostic
        assert not sp.exists()
    else:
        state = conductor._load_or_init_state(opts)
        on_disk = json.loads(sp.read_text())
        assert on_disk["schema_version"] == conductor._STATE_SCHEMA_VERSION
        assert on_disk["state_author"] == "claude"
        if outcome == "kept":
            assert runtime_before is not None
            assert "completed_phases" not in state
            assert "completed_phases" not in on_disk
        elif outcome == "migrated":
            assert "last_updated" in on_disk
            assert [e["label"] for e in on_disk["completed_phases"]] == ["1"]
            assert state["completed_phases"] == on_disk["completed_phases"]
        else:
            assert state["completed_phases"] == []
    assert _legacy_snapshot(legacy) == legacy_before


def test_repeated_phase_label_completes_every_phase(repo):
    body = (
        "# Scratch\n## Implementation Checklist\n\n"
        "### Phase 1: First\n\n**Test command:** `true`\n\n- [ ] a\n\n"
        "### Phase 1: Second\n\n**Test command:** `true`\n\n- [ ] b\n"
    )
    plan = _scratch_plan(repo, body)
    spawner = StubSpawner(repo)

    def impl(req, r):
        path = f"src/p{req.phase_position}.py"
        (r / "src").mkdir(exist_ok=True)
        (r / path).write_text(f"v={req.phase_position}\n")
        subprocess.run(["git", "add", path], cwd=r, check=True)
        return _impl_report_for(req)

    spawner.script("implementer", "1", 0, impl)
    spawner.script("test-writer", "1", 0, lambda req, r: _test_report_for(req))
    result = conductor.conduct(
        conductor.ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing(), _passing()]),
            autonomous=True,
            skip_ci_parity=True,
        )
    )
    assert result.status == "complete", result.summary
    entries = result.state["completed_phases"]
    assert [(e["index"], e["label"], e["title"]) for e in entries] == [
        (0, "1", "First"),
        (1, "1", "Second"),
    ]
    assert entries[0]["commit_sha"] != entries[1]["commit_sha"]


def _impl_report_for(req) -> str:
    payload = {
        "role": "implementer",
        "phase_position": req.phase_position,
        "phase_label": req.phase_label,
        "iteration": 0,
        "files_changed": [],
        "summary": "stub",
        "flags": {
            "blocked": False,
            "test_contract_mismatch": False,
            "explanation": None,
            "needs_test_coverage": [],
        },
    }
    return f"```json\n{json.dumps(payload)}\n```"


def _test_report_for(req) -> str:
    payload = {
        "role": "test-writer",
        "phase_position": req.phase_position,
        "phase_label": req.phase_label,
        "iteration": 0,
        "test_files_added": [],
        "test_commands": ["true"],
        "coverage_summary": "stub",
        "flags": {"blocked": False, "needs_impl_clarification": None},
    }
    return f"```json\n{json.dumps(payload)}\n```"


def _seed_v2_state(opts, plan_path: str, label: str) -> Path:
    sp = conductor._state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    sp.write_text(
        json.dumps(
            {
                "plan_path": plan_path,
                "schema_version": 2,
                "status": "complete",
                "ci_parity_dispatched": True,
                "completed_phases": [
                    {
                        "index": 0,
                        "label": label,
                        "title": "Phase 1",
                        "commit_sha": "c" * 40,
                    }
                ],
                "iteration_count": 0,
            }
        )
    )
    return sp


@pytest.mark.parametrize(
    ("same_plan", "label", "status", "rewritten"),
    [
        (False, "1", "blocked", False),
        (False, "9", "blocked", False),
        (True, "9", "blocked", True),
        (True, "1", "complete", True),
    ],
    ids=["other-plan", "other-plan-bad-prefix", "bad-prefix", "usable"],
)
def test_resume_saves_only_after_state_is_accepted(
    repo, same_plan, label, status, rewritten
):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    opts = conductor.ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda req: pytest.fail(f"unexpected spawn: {req.role}"),
        resume=True,
    )
    stored_plan = str(plan) if same_plan else str(plan.with_name("other.md"))
    sp = _seed_v2_state(opts, stored_plan, label)
    before = sp.read_text()
    result = conductor.conduct(opts)
    assert result.status == status, result.summary
    if not rewritten:
        assert sp.read_text() == before
        return
    on_disk = json.loads(sp.read_text())
    assert on_disk["schema_version"] == 3
    assert "last_updated" in on_disk
    assert on_disk["status"] == status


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
