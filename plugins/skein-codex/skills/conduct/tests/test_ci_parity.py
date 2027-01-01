"""Phase 3 end-of-plan CI-parity gate tests for the Codex conductor."""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import textwrap
import time
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any

import pytest

from conduct import conductor
from conduct.conductor import (
    CIParitySpawnRequest,
    ConductOptions,
    SpawnRequest,
    _state_path,
    conduct,
)
from conduct.marker import (
    compute_plan_hash,
    compute_unmasked_plan_hash,
    marker_is_stale,
    write_marker,
)
from conduct.runner import TestResult as _TestResult
from conduct.tests._scaffold import StubTestRunner


def _git(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args], cwd=str(cwd), capture_output=True, text=True, check=check
    )


def _init_repo(tmp_path: Path) -> Path:
    _git(["init", "-q"], tmp_path)
    _git(["config", "user.email", "harness@test"], tmp_path)
    _git(["config", "user.name", "Harness"], tmp_path)
    _git(["config", "commit.gpgsign", "false"], tmp_path)
    (tmp_path / "README.md").write_text("seed\n")
    _git(["add", "README.md"], tmp_path)
    _git(["commit", "-q", "-m", "seed"], tmp_path)
    return tmp_path


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    return _init_repo(tmp_path)


def _plan_with_phases(n: int) -> str:
    parts = ["# Scratch", "## Implementation Checklist", ""]
    for i in range(1, n + 1):
        parts.extend(
            [
                f"### Phase {i}: Phase {i}",
                "",
                f"**Impl files:** src/p{i}.py",
                f"**Test files:** tests/test_p{i}.py",
                "**Test command:** `true`",
                "",
                f"- [ ] task {i}",
                "",
            ]
        )
    return "\n".join(parts).rstrip() + "\n"


def _scratch_plan(repo: Path, body: str, name: str = "20260513-ci-parity.md") -> Path:
    plans_dir = repo / "docs" / "dev_plans"
    plans_dir.mkdir(parents=True, exist_ok=True)
    plan = plans_dir / name
    plan.write_text(textwrap.dedent(body))
    write_marker(plan)
    return plan


def _impl_report(label: str, files: list[str]) -> str:
    payload = {
        "role": "implementer",
        "phase_position": int(label) - 1,
        "phase_label": label,
        "iteration": 0,
        "files_changed": files,
        "summary": "stub",
        "flags": {
            "blocked": False,
            "test_contract_mismatch": False,
            "explanation": None,
            "needs_test_coverage": [],
        },
    }
    return f"prose\n```json\n{json.dumps(payload)}\n```"


def _test_report(label: str) -> str:
    payload = {
        "role": "test-writer",
        "phase_position": int(label) - 1,
        "phase_label": label,
        "iteration": 0,
        "test_files_added": [f"tests/test_p{label}.py"],
        "test_commands": ["true"],
        "coverage_summary": "stub",
        "flags": {"blocked": False, "needs_impl_clarification": None},
    }
    return f"```json\n{json.dumps(payload)}\n```"


def _stage(repo: Path, path: str, content: str) -> None:
    full = repo / path
    full.parent.mkdir(parents=True, exist_ok=True)
    full.write_text(content)
    _git(["add", path], repo)


@dataclass
class StubSpawner:
    repo: Path
    scripts: dict[tuple[str, str, int], Callable[[SpawnRequest, Path], str]] = field(
        default_factory=dict
    )
    calls: list[SpawnRequest] = field(default_factory=list)

    def script(
        self,
        role: str,
        phase_label: str,
        iteration: int,
        fn: Callable[[SpawnRequest, Path], str],
    ) -> None:
        self.scripts[(role, phase_label, iteration)] = fn

    def __call__(self, req: SpawnRequest) -> str:
        self.calls.append(req)
        key = (req.role, req.phase_label, req.iteration)
        if key not in self.scripts:
            raise AssertionError(f"no scripted reply for {key}")
        return self.scripts[key](req, self.repo)


def _wire_normal_phase(spawner: StubSpawner, label: str) -> None:
    def impl(req: SpawnRequest, r: Path) -> str:
        _stage(r, f"src/p{label}.py", f"v = {label}\n")
        return _impl_report(label, [f"src/p{label}.py"])

    spawner.script("implementer", label, 0, impl)
    spawner.script("test-writer", label, 0, lambda req, r: _test_report(label))


def _passing() -> _TestResult:
    return _TestResult(
        returncode=0, output="ok\n", timed_out=False, duration_seconds=0.01
    )


def _ci_parity_report(
    plan_id: str,
    written_at: float,
    status: str,
    **extra: Any,
) -> str:
    payload = {
        "role": "ci-parity",
        "schema_version": 1,
        "plan_id": plan_id,
        "request_written_at_unix": written_at,
        "status": status,
        "command_run": extra.pop("command_run", "echo ci"),
        "summary": extra.pop("summary", "ok"),
        **extra,
    }
    return f"```json\n{json.dumps(payload)}\n```"


def _scripted_ci_spawn(status: str = "passed", **extra: Any):
    captured: list[Any] = []

    def spawn(req: Any) -> str:
        captured.append(req)
        report_extra = dict(extra)
        report_extra.setdefault("command_run", req.ci_cmd)
        report_extra.setdefault("head_sha", req.head_sha)
        return _ci_parity_report(
            req.plan_id,
            req.request_written_at_unix,
            status,
            **report_extra,
        )

    spawn.captured = captured  # type: ignore[attr-defined]
    return spawn


def _result_path(repo: Path, plan: Path, plan_id: str | None = None) -> Path:
    plan_id = plan_id or conductor._compute_cross_runtime_plan_id(plan)
    return conductor._ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""), plan_id
    )


def _write_result(path: Path, text: str) -> None:
    conductor._write_ci_parity_result(path, text)


def _seed_awaiting_state(
    repo: Path,
    plan: Path,
    written_at: float,
    *,
    schema_version: int = conductor.STATE_SCHEMA_VERSION,
) -> str:
    plan_id = conductor._compute_cross_runtime_plan_id(plan)
    head = _git(["rev-parse", "HEAD"], repo).stdout.strip()
    opts = ConductOptions(
        plan_path=plan, repo_root=repo, spawn=lambda r: "", resume=True
    )
    sp = _state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    sp.write_text(
        json.dumps(
            {
                "schema_version": schema_version,
                "plan_path": str(plan),
                "plan_content_hash": compute_plan_hash(plan),
                "base_sha": head,
                "phase_index": 1,
                "current_phase_title": "",
                "completed_phases": [
                    {"index": 0, "label": "1", "title": "Phase 1", "commit_sha": head}
                ],
                "last_summary": "",
                "iteration_count": 0,
                "status": "awaiting_ci_parity",
                "blocker": None,
                "paused_stash_rev": None,
                "stall_signatures": [],
                "stall_count": 0,
                "autonomous": True,
                "plan_id": plan_id,
                "state_author": "codex",
                "ci_parity_request": {
                    "plan_path": str(plan),
                    "base_sha": head,
                    "head_sha": head,
                    "ci_entrypoint_kind": "override",
                    "ci_cmd": "echo ci",
                    "repo_root": str(repo),
                    "plan_id": plan_id,
                    "request_written_at_unix": written_at,
                },
                "ci_parity_request_written_at": written_at,
                "ci_parity_result": None,
                "ci_parity_dispatched": False,
                "ci_parity_missing_resume_count": 0,
            }
        )
    )
    return plan_id


def _resume_ci(repo: Path, plan: Path, **overrides: Any):
    return conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=StubSpawner(repo),
            test_runner=StubTestRunner(),
            resume=True,
            ci_cmd="echo ci",
            **overrides,
        )
    )


def _seed_makefile(repo: Path) -> None:
    (repo / "Makefile").write_text("ci:\n\techo ci\n")


def test_detect_ci_entrypoint_priority_and_empty(tmp_path: Path) -> None:
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "justfile").write_text("ci:\n\techo ci\n")
    (tmp_path / "Makefile").write_text("ci:\n\techo ci\n")
    assert detect_ci_entrypoint(tmp_path) == ("just", "just ci")

    tmp_path.joinpath("justfile").unlink()
    (tmp_path / "package.json").write_text(json.dumps({"scripts": {"ci": "echo ci"}}))
    notes = ["just probe timed out after 5s"]
    assert detect_ci_entrypoint(tmp_path, notes=notes) == ("make", "make ci")
    assert notes == ["just probe timed out after 5s"]

    tmp_path.joinpath("Makefile").unlink()
    (tmp_path / "Cargo.toml").write_text('[package]\nname = "p"\nversion = "0.1.0"\n')
    assert detect_ci_entrypoint(tmp_path) == ("npm", "npm run ci")

    tmp_path.joinpath("package.json").unlink()
    assert detect_ci_entrypoint(tmp_path) == ("cargo", "cargo test --all")

    tmp_path.joinpath("Cargo.toml").unlink()
    assert detect_ci_entrypoint(tmp_path) is None


@pytest.mark.parametrize("tool", ["just", "make"])
def test_detect_ci_entrypoint_stops_on_probe_timeout(tmp_path, monkeypatch, tool):
    from conduct.ci_parity import detect_ci_entrypoint

    if tool == "just":
        (tmp_path / "justfile").write_text("ci:\n  true\n")
    _seed_makefile(tmp_path)
    (tmp_path / "package.json").write_text('{"scripts": {"ci": "true"}}')
    (tmp_path / "Cargo.toml").write_text("[package]\n")
    probes = []

    def time_out(argv, **kwargs):
        probes.append(argv[0])
        if argv[0] == tool:
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        pytest.fail(f"unexpected probe: {argv}")

    monkeypatch.setattr(subprocess, "run", time_out)
    assert detect_ci_entrypoint(tmp_path) is None
    assert probes == [tool]
    notes: list[str] = []
    assert detect_ci_entrypoint(tmp_path, notes=notes) is None
    assert notes == [f"{tool} probe timed out after 5s"]


@pytest.mark.parametrize(
    ("package", "accepted"),
    [
        (b'{"scripts":{"TASK":"check"}}', True),
        (b'\xef\xbb\xbf{"scripts":{"TASK":"check"}}', True),
        (rb'{"scripts":{"ESCAPED_TASK":"check"}}', True),
        (b'{"scripts":{},"config":{"TASK":"check"}}', False),
        (b'{"config":{"scripts":{"TASK":"check"}}}', False),
        (b'{"scripts":["TASK"]}', False),
        (b'{"scripts":{"TASK":false}}', False),
        (b'{"scripts":{"TASK":""}}', False),
        (b'{"scripts":{"TASK":"check"}', False),
        (b'["scripts","TASK"]', False),
        (b'\xff{"scripts":{"TASK":"check"}}', False),
    ],
)
def test_npm_entrypoints_use_the_same_package_json_contract(
    tmp_path, monkeypatch, package, accepted
):
    from conduct.ci_parity import detect_ci_entrypoint

    monkeypatch.setattr(
        conductor.shutil, "which", lambda tool: tool if tool == "npm" else None
    )
    scripts = tmp_path / "package.json"
    (tmp_path / "Cargo.toml").touch()
    scripts.write_bytes(
        package.replace(b"ESCAPED_TASK", rb"c\u0069").replace(b"TASK", b"ci")
    )
    assert detect_ci_entrypoint(tmp_path) == (
        ("npm", "npm run ci") if accepted else ("cargo", "cargo test --all")
    )
    scripts.write_bytes(
        package.replace(b"ESCAPED_TASK", rb"t\u0065st").replace(b"TASK", b"test")
    )
    assert conductor._repo_default_test_cmd(tmp_path) == (
        "npm test" if accepted else None
    )
    scripts.write_bytes(
        package.replace(b"ESCAPED_TASK", rb"l\u0069nt").replace(b"TASK", b"lint")
    )
    assert conductor.detect_lint_command(tmp_path) == (
        ["npm", "run", "lint"] if accepted else None
    )


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
@pytest.mark.parametrize(
    ("target_line", "accepted"),
    [
        (None, False),
        ("{}:\n\ttrue\n", True),
        ("{} :\n\ttrue\n", True),
        ("{}: dep\n", True),
        ("{}:\n", True),
        ("{}::\n", True),
        ("{}::\n\ttrue\n", True),
        ("other {}:\n\ttrue\n", True),
        ("{} other::\n\ttrue\n", True),
        ("first\t{}\tlast : dep\n", True),
        (r"escaped\:name {}: dep" + "\n", True),
        (r"escaped\:name: {}" + "\n", False),
        ("{}: dep # FOO = value\n", True),
        ("{}: ; @FOO=value true\n", True),
        ("{}: %: %.c\n", True),
        (".PHONY: {}\nall:\n", False),
        (".PHONY: {}\n{}:\n", True),
        ("all: {}\n%: ; @touch unexpected\n", False),
        ("{} other: " + chr(92) + "\n    MODE = check\n", False),
        ("define HELP\n{}: run the tests\nendef\n", False),
        ("{}:\ninclude missing.mk\n", False),
        ("all:\n\t{}:\n", False),
        ("{}: ; +touch unexpected\n", True),
        ("{}: ; $(MAKE) -f unrelated.mk\n", True),
        ("$(warning using default compiler)\n{}: ; @true\n", True),
        ("{}: ; @false\n{}: ; @true\n", True),
        ("X := $(shell ls /skein-make-probe-missing-directory)\n{}: ; @true\n", True),
        ("{}: ; @true\n$(error early parse failure)\n", False),
        ("{}: FOO = value\n", False),
        ("{}\t: export FOO = value\n", False),
        ("{}: override FOO := value\n", False),
        ("{}: private FOO ?= value\n", False),
        ("{} other: private override FOO += value\n", False),
        ("other {}: unexport FOO != value\n", False),
        ("{}: FOO::= value\n", False),
        ("{}: FOO:::= value\n", False),
        ("{}: FOO = value\n%: ; @true\n", False),
        ("{}: FOO = value\n{} second: ; @true\n", True),
        ("{} FOO = url:value\n", False),
        (" {}:\n\ttrue\n", True),
        ("\t{}:\n\ttrue\n", False),
        ("{} = x\n", False),
        ("{} := x\n", False),
        ("{} ::= x\n", False),
        ("{} :::= x\n", False),
        ("{} ?= x\n", False),
        ("{} += x\n", False),
        ("{}:= x\n", False),
        ("{}::= x\n", False),
        ("{}:::= x\n", False),
        ("{}_other:\n\ttrue\n", False),
        ("# {}:\n", False),
    ],
)
def test_make_entrypoints_share_the_rule_probe(
    tmp_path, monkeypatch, target_line, accepted
):
    from conduct.ci_parity import detect_ci_entrypoint

    make = shutil.which("make")
    monkeypatch.setattr(
        conductor.shutil, "which", lambda tool: make if tool == "make" else None
    )
    makefile = tmp_path / "Makefile"
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "ci"))
    assert detect_ci_entrypoint(tmp_path) == (("make", "make ci") if accepted else None)
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "test"))
    assert conductor._repo_default_test_cmd(tmp_path) == (
        "make test" if accepted else None
    )
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "lint"))
    assert conductor.detect_lint_command(tmp_path) == (
        ["make", "lint"] if accepted else None
    )
    assert not (tmp_path / "unexpected").exists()


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
@pytest.mark.parametrize("shadow", ["GNUmakefile", "makefile"])
def test_make_entrypoints_refuse_shadowed_makefile(tmp_path, shadow):
    from conduct.ci_parity import detect_ci_entrypoint

    makefile = tmp_path / "Makefile"
    makefile.write_text("test lint ci: ; @touch suite-ran\n")
    higher_priority = tmp_path / shadow
    if higher_priority.exists() and higher_priority.samefile(makefile):
        assert conductor._repo_default_test_cmd(tmp_path) == "make test"
        subprocess.run(["make", "test"], cwd=tmp_path, check=True)
        assert (tmp_path / "suite-ran").exists()
        return
    higher_priority.write_text("test lint ci: ; @true\n")
    subprocess.run(["make", "test"], cwd=tmp_path, check=True)
    assert not (tmp_path / "suite-ran").exists()
    assert conductor._repo_default_test_cmd(tmp_path) is None
    assert conductor.detect_lint_command(tmp_path) is None
    assert detect_ci_entrypoint(tmp_path) is None


@pytest.mark.parametrize("returncode", [0, 2])
@pytest.mark.parametrize(
    "diagnostic", ["terminal marker", "wrong marker", "after marker"]
)
@pytest.mark.parametrize("file_section", [False, True])
def test_make_probe_needs_status_terminal_marker_and_database(
    tmp_path, monkeypatch, returncode, diagnostic, file_section
):
    from conduct.repo_probes import makefile_has_target

    (tmp_path / "Makefile").write_text("test:\n")

    def make_result(argv, **kwargs):
        stop = Path(argv[argv.index("Makefile") + 2])
        marker = f"{stop}:1: *** skein: end of Makefile probe.  Stop."
        stderr = {
            "terminal marker": f"earlier warning\n{marker}\n",
            "wrong marker": f"{stop}:1: *** other error.  Stop.\n",
            "after marker": f"{marker}\nlater diagnostic\n",
        }[diagnostic]
        stdout = ("\n# Files\n" if file_section else "\n") + "test:\n"
        return subprocess.CompletedProcess(argv, returncode, stdout, stderr)

    monkeypatch.setattr(subprocess, "run", make_result)
    assert makefile_has_target(tmp_path, "test") is (
        returncode == 2 and diagnostic == "terminal marker" and file_section
    )


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
@pytest.mark.parametrize(
    ("directive", "rule", "expected"),
    [
        ("include", "missing.mk: ; +touch missing.mk", True),
        ("include", "", False),
        ("-include", "missing.mk: ; +touch missing.mk", True),
        ("-include", "", True),
        ("include", "$(error broken)", False),
    ],
)
def test_make_probe_does_not_remake_includes(tmp_path, directive, rule, expected):
    from conduct.repo_probes import makefile_has_target

    (tmp_path / "Makefile").write_text(
        f"{directive} missing.mk\n{rule}\ntest lint ci: ; @touch suite-ran\n"
    )
    for target in ("test", "lint", "ci"):
        assert makefile_has_target(tmp_path, target) is expected
    assert not (tmp_path / "missing.mk").exists()
    assert not (tmp_path / "suite-ran").exists()

    result = subprocess.run(
        ["make", "test"], cwd=tmp_path, capture_output=True, check=False
    )
    assert (result.returncode == 0) is expected
    assert (tmp_path / "suite-ran").exists() is expected


def test_make_probe_fails_closed_without_make_or_on_timeout(tmp_path, monkeypatch):
    from conduct.repo_probes import makefile_has_target

    (tmp_path / "Makefile").write_text("test:\n")
    notes: list[str] = []
    with monkeypatch.context() as missing_make:
        missing_make.setenv("PATH", str(tmp_path))
        assert makefile_has_target(tmp_path, "test", notes=notes) is False
        assert notes == []

    run = subprocess.run

    def time_out(argv, **kwargs):
        if argv[0] != "make":
            return run(argv, **kwargs)
        assert kwargs["stdin"] == subprocess.DEVNULL
        assert kwargs["env"]["LC_ALL"] == "C"
        assert kwargs["timeout"] > 0
        raise subprocess.TimeoutExpired(argv, kwargs["timeout"])

    monkeypatch.setattr(subprocess, "run", time_out)
    assert makefile_has_target(tmp_path, "test", notes=notes) is False
    assert notes == ["make probe timed out after 5s"]


def test_just_probe_timeout_adds_note(tmp_path, monkeypatch):
    from conduct.repo_probes import justfile_has_recipe

    (tmp_path / "justfile").write_text("test:\n")
    run = subprocess.run

    def time_out(argv, **kwargs):
        if argv[0] == "just":
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        return run(argv, **kwargs)

    monkeypatch.setattr(subprocess, "run", time_out)
    notes: list[str] = []
    assert justfile_has_recipe(tmp_path, "test", notes=notes) is False
    assert notes == ["just probe timed out after 5s"]
    assert conductor._repo_default_test_cmd(tmp_path) is None


def test_just_probe_adds_no_guard_note_without_justfile(tmp_path, monkeypatch):
    from conduct.repo_probes import justfile_has_recipe

    monkeypatch.setenv("JUST_DRY_RUN", "true")
    notes: list[str] = []
    assert justfile_has_recipe(tmp_path, "ci", notes=notes) is False
    assert notes == []


def test_probe_timed_out_detects_marker_inside_a_warning():
    from conduct.repo_probes import PROBE_TIMEOUT_MARKER, probe_timed_out

    assert not probe_timed_out([])
    assert not probe_timed_out(["just probe skipped", "test command timed out"])
    assert probe_timed_out(
        ["validation passed", f"  Warning: make {PROBE_TIMEOUT_MARKER} after 5s"]
    )


@pytest.mark.parametrize(
    ("tool", "filename", "probe"),
    [
        ("make", "Makefile", conductor.makefile_has_target),
        ("just", "justfile", conductor.justfile_has_recipe),
    ],
)
def test_probe_subprocess_errors_add_no_note(
    tmp_path, monkeypatch, tool, filename, probe
):
    (tmp_path / filename).write_text("test:\n")
    run = subprocess.run

    def fail(argv, **kwargs):
        if argv[0] == tool:
            raise subprocess.CalledProcessError(1, argv)
        return run(argv, **kwargs)

    monkeypatch.setattr(subprocess, "run", fail)
    notes: list[str] = []
    assert probe(tmp_path, "test", notes=notes) is False
    assert notes == []


def test_detect_ci_entrypoint_ignores_indented_targets(tmp_path: Path) -> None:
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "justfile").write_text("default:\n    ci:\n        echo nested\n")
    (tmp_path / "Makefile").write_text("outer:\n\tci:\n\t\techo nested\n")

    assert detect_ci_entrypoint(tmp_path) is None


@pytest.mark.parametrize(
    ("contents", "expected"),
    [
        ('ci profile="quick: smoke" *args: build\nbuild:', True),
        ("@ci *args:", True),
        ('ci +args="default":', True),
        ('ci arg="":', True),
        ("ci arg:", False),
        ("ci +args:", False),
        ("ci := 'value'", False),
        ("text := '''\nci:\n'''\nother:", False),
        ("[windows]\nci:\nother:", False),
        ("[confirm]\nci:", False),
        ('[confirm("Run the checks?")]\nci *args:', False),
        ('ci \\\n  profile="quick":', True),
        ("ci:\ninvalid !", False),
    ],
)
def test_detect_ci_entrypoint_requires_a_callable_just_recipe(
    tmp_path: Path, contents: str, expected: bool
) -> None:
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "Justfile").write_text(f"{contents}\n")
    _seed_makefile(tmp_path)
    assert detect_ci_entrypoint(tmp_path) == (
        ("just", "just ci") if expected else ("make", "make ci")
    )


def test_just_probe_never_evaluates_defaults_or_runs_recipes(tmp_path: Path) -> None:
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "justfile").write_text("ci arg=`touch evaluated`:\n  touch ran\n")
    assert detect_ci_entrypoint(tmp_path) == ("just", "just ci")
    assert list(tmp_path.iterdir()) == [tmp_path / "justfile"]


@pytest.mark.parametrize(
    ("graph", "accepted"),
    [
        ("[confirm]\n{root}:", False),
        ("{root}: build\n[confirm]\nbuild:", False),
        ('{root}: (build "qa")\nbuild mode: && check\n[confirm]\ncheck:', False),
        ("{root}: build\nbuild: {root}", False),
        ("{root}: build check\nmake-src:\nbuild: make-src\ncheck: make-src", True),
        ("{root}: build\nbuild:\n[confirm]\nunrelated:", True),
    ],
    ids=["direct", "dependency", "transitive-post", "cycle", "diamond", "unreachable"],
)
def test_just_entrypoints_reject_reachable_confirmations(tmp_path, graph, accepted):
    from conduct.ci_parity import detect_ci_entrypoint

    justfile = tmp_path / "justfile"
    justfile.write_text(graph.format(root="ci") + "\n")
    assert detect_ci_entrypoint(tmp_path) == (("just", "just ci") if accepted else None)
    justfile.write_text(graph.format(root="test") + "\n")
    assert conductor._repo_default_test_cmd(tmp_path) == (
        "just test" if accepted else None
    )


def test_just_probe_visits_each_dump_entry_at_most_once(tmp_path, monkeypatch):
    from conduct import repo_probes

    class Once(list):
        def __iter__(self):
            assert not getattr(self, "visited", False)
            self.visited = True
            return super().__iter__()

    (tmp_path / "justfile").touch()
    recipes = {
        "test": {
            "parameters": [],
            "attributes": [],
            "dependencies": Once([{"recipe": "a"}]),
        },
        "a": {
            "attributes": [],
            "dependencies": [{"recipe": "prompt"}, {"recipe": "test"}],
        },
        "prompt": {"attributes": [{"confirm": None}], "dependencies": []},
    }
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda *args, **kwargs: subprocess.CompletedProcess(args, 0, stdout=""),
    )
    monkeypatch.setattr(repo_probes.json, "loads", lambda _: {"recipes": recipes})
    assert not repo_probes.justfile_has_recipe(tmp_path, "test")


@pytest.mark.parametrize(
    ("aliases", "target_attributes", "expected"),
    [
        ({"test": "check"}, [], True),
        ({"test": {"target": "check"}}, [], True),
        ({"test": "check"}, [{"confirm": None}], False),
        ({"test": "missing"}, [], False),
        ({"test": "alias", "alias": "check"}, [], False),
        ({"test": "alias", "alias": "test"}, [], False),
        ({"test": "module::check"}, [], False),
        ({"test": {"target": ["check"]}}, [], False),
    ],
)
def test_just_aliases_in_dump(
    tmp_path, monkeypatch, aliases, target_attributes, expected
):
    from conduct.repo_probes import justfile_has_recipe

    (tmp_path / "justfile").touch()
    dump = {
        "aliases": aliases,
        "recipes": {
            "check": {
                "parameters": [],
                "attributes": target_attributes,
                "dependencies": [],
            }
        },
    }
    result = subprocess.CompletedProcess([], 0, stdout=json.dumps(dump))
    monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs: result)
    assert justfile_has_recipe(tmp_path, "test") is expected


@pytest.mark.skipif(shutil.which("just") is None, reason="requires just")
@pytest.mark.parametrize(
    ("body", "target", "expected"),
    [
        ("check:\n    @touch suite-ran\n", "check", True),
        ("check arg:\n", "check", False),
        ("[confirm]\ncheck:\n", "check", False),
        ("check: checks::run\n", "check", False),
        ("check:\n", "checks::check", False),
    ],
)
def test_just_alias_entrypoints_with_real_just(tmp_path, body, target, expected):
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "justfile").write_text(
        f"alias test := {target}\nalias ci := {target}\nmod checks\n{body}"
    )
    (tmp_path / "checks.just").write_text(
        "[confirm]\nrun:\n" + ("[confirm]\ncheck:\n" if "::" in target else "")
    )
    assert conductor._repo_default_test_cmd(tmp_path) == (
        "just test" if expected else None
    )
    assert detect_ci_entrypoint(tmp_path) == (("just", "just ci") if expected else None)
    if expected:
        subprocess.run(["just", "test"], cwd=tmp_path, check=True)
        assert (tmp_path / "suite-ran").exists()


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
@pytest.mark.parametrize(
    ("header", "runs_recipe"),
    [
        ("lint test: ; @touch make-ran", True),
        ("test:: ; @touch make-ran", True),
        ("test := fixture", False),
        ("test\t: export TEST_MODE = 1", False),
        ("test: override TEST_MODE := 1", False),
    ],
)
def test_make_rules_and_masked_assignments_against_make(tmp_path, header, runs_recipe):
    if not runs_recipe and shutil.which("just") is None:
        pytest.skip("requires just for the fallback")
    (tmp_path / "Makefile").write_text(header + "\n%:\n\t@true\n")
    (tmp_path / "justfile").write_text("test:\n  touch just-ran\n")
    subprocess.run(["make", "test"], cwd=tmp_path, check=True)
    assert (tmp_path / "make-ran").exists() == runs_recipe
    command = conductor._repo_default_test_cmd(tmp_path)
    assert command == ("make test" if runs_recipe else "just test")
    subprocess.run(shlex.split(command), cwd=tmp_path, check=True)
    assert (tmp_path / "just-ran").exists() == (not runs_recipe)


@pytest.mark.parametrize(
    ("dependency", "module_body", "nested_body", "missing", "accepted"),
    [
        ("checks::check-sync", "check-sync:", "", False, True),
        ("checks::check-sync", "[confirm]\ncheck-sync:", "", False, False),
        ("checks::check-sync", "check-sync: helper\nhelper:", "", False, True),
        (
            "checks::check-sync",
            "check-sync: helper\n[confirm]\nhelper:",
            "",
            False,
            False,
        ),
        ("checks::nested::run", "check-sync:", "run:", False, True),
        ("checks::check-sync", "check-sync: nested::run", "run:", False, True),
        (
            "checks::check-sync",
            "check-sync: nested::run",
            "[confirm]\nrun:",
            False,
            False,
        ),
        ("checks::check-sync", "check-sync:", "", True, False),
    ],
    ids=[
        "module",
        "module-confirm",
        "module-local",
        "module-local-confirm",
        "nested-from-root",
        "nested-from-module",
        "nested-confirm",
        "unresolvable",
    ],
)
def test_just_probe_walks_module_dependencies(
    tmp_path, monkeypatch, dependency, module_body, nested_body, missing, accepted
):
    from conduct.ci_parity import detect_ci_entrypoint

    (tmp_path / "justfile").write_text(
        f"mod checks\nci: {dependency}\ntest: {dependency}\n[confirm]\nhelper:\n"
    )
    checks = tmp_path / "checks"
    checks.mkdir()
    (checks / "mod.just").write_text(
        ("mod nested\n" if nested_body else "") + module_body + "\n"
    )
    if nested_body:
        nested = checks / "nested"
        nested.mkdir()
        (nested / "mod.just").write_text(nested_body + "\n")

    if missing:
        completed = subprocess.run(
            ["just", "--dump", "--dump-format", "json"],
            cwd=tmp_path,
            capture_output=True,
            text=True,
            check=True,
        )
        dump = json.loads(completed.stdout)
        del dump["modules"]["checks"]["recipes"]["check-sync"]
        completed.stdout = json.dumps(dump)
        monkeypatch.setattr(subprocess, "run", lambda *args, **kwargs: completed)

    assert detect_ci_entrypoint(tmp_path) == (("just", "just ci") if accepted else None)
    assert conductor._repo_default_test_cmd(tmp_path) == (
        "just test" if accepted else None
    )


def test_conduct_consumers_share_repo_root_probes(tmp_path):
    from conduct import ci_parity, repo_probes

    (tmp_path / "justfile").write_text("ci:\n")
    (tmp_path / "Makefile").write_text("ci:\n")
    (tmp_path / "package.json").write_text('{"scripts": {"ci": "true"}}')
    for name in (
        "justfile_has_recipe",
        "makefile_has_target",
        "package_json_has_script",
    ):
        probe = getattr(repo_probes, name)
        assert getattr(ci_parity, name) is getattr(conductor, name) is probe
        assert probe(tmp_path, "ci")
        assert not probe(tmp_path, "missing")


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
def test_ci_entrypoint_falls_back_when_just_is_unavailable(tmp_path, monkeypatch):
    from conduct.ci_parity import detect_ci_entrypoint

    make = shutil.which("make")
    (tmp_path / "make").symlink_to(make)
    monkeypatch.setenv("PATH", str(tmp_path))
    (tmp_path / "justfile").write_text("ci:\n  true\n")
    _seed_makefile(tmp_path)
    assert detect_ci_entrypoint(tmp_path) == ("make", "make ci")


def test_ci_cmd_override_bypasses_entrypoint_detection(repo, lock_counter) -> None:
    _seed_makefile(repo)
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    spawn = _scripted_ci_spawn("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo custom",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert len(spawn.captured) == 1
    assert spawn.captured[0].ci_entrypoint_kind == "override"
    assert spawn.captured[0].ci_cmd == "echo custom"


def test_ci_parity_gate_reports_probe_timeout(repo, monkeypatch):
    _seed_makefile(repo)
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    run = subprocess.run

    def time_out_make(argv, **kwargs):
        if argv[0] == "make":
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        return run(argv, **kwargs)

    monkeypatch.setattr(subprocess, "run", time_out_make)
    result = conduct(
        ConductOptions(
            plan,
            repo,
            spawner,
            StubTestRunner(queue=[_passing()]),
            autonomous=True,
        )
    )

    assert result.status == "blocked"
    assert result.state["blocker"].startswith(
        "ci-parity entrypoint not detected; pass --ci-cmd or --skip-ci-parity"
    )
    note = "make probe timed out after 5s"
    assert note in result.state["blocker"]
    assert note in (result.diagnostic or "")


def test_ci_parity_standalone_dispatches_only_after_final_resume(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(2))
    spawner = StubSpawner(repo)
    for label in ("1", "2"):
        _wire_normal_phase(spawner, label)
    spawn = _scripted_ci_spawn("passed")
    runner = StubTestRunner(queue=[_passing(), _passing()])

    first = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )
    assert first.status == "awaiting_user"
    assert len(spawn.captured) == 0

    second = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert second.status == "awaiting_user"
    assert len(spawn.captured) == 0

    final = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert final.status == "complete"
    assert len(spawn.captured) == 1


def test_autonomous_ci_parity_fires_once_at_end_of_plan(repo, lock_counter) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    spawn = _scripted_ci_spawn("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing(), _passing(), _passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert [p["label"] for p in result.state["completed_phases"]] == ["1", "2", "3"]
    assert len(spawn.captured) == 1
    assert lock_counter.count == 1


def test_autonomous_ci_parity_result_file_path_reacquires_lock(
    repo, lock_counter
) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)

    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing(), _passing(), _passing()]),
            autonomous=True,
            ci_cmd="echo ci",
        )
    )
    assert r1.status == "awaiting_ci_parity"
    assert r1.next_action == "dispatch_ci_parity"

    _write_result(
        _result_path(repo, plan, r1.request["plan_id"]),
        _ci_parity_report(
            r1.request["plan_id"],
            r1.request["request_written_at_unix"],
            "passed",
        ),
    )

    r2 = _resume_ci(repo, plan, autonomous=True)
    assert r2.status == "complete"
    assert len(r2.state["completed_phases"]) == 3
    assert lock_counter.count == 2


def test_ci_parity_pass_fail_and_no_entrypoint_blocks(repo, tmp_path: Path) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    passed_spawn = _scripted_ci_spawn("passed", summary="green build")

    passed = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=passed_spawn,
        )
    )
    assert passed.status == "complete"
    assert passed.state["ci_parity_dispatched"] is True

    failed_repo = tmp_path / "failed-repo"
    failed_repo.mkdir()
    _git(["init", "-q"], failed_repo)
    _git(["config", "user.email", "harness@test"], failed_repo)
    _git(["config", "user.name", "Harness"], failed_repo)
    _git(["config", "commit.gpgsign", "false"], failed_repo)
    (failed_repo / "README.md").write_text("seed\n")
    _git(["add", "README.md"], failed_repo)
    _git(["commit", "-q", "-m", "seed"], failed_repo)
    failed_plan = _scratch_plan(failed_repo, _plan_with_phases(1))
    failed_spawner = StubSpawner(failed_repo)
    _wire_normal_phase(failed_spawner, "1")
    fail_spawn = _scripted_ci_spawn("failed", summary="3 tests failed")
    failed_result = conduct(
        ConductOptions(
            plan_path=failed_plan,
            repo_root=failed_repo,
            spawn=failed_spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=fail_spawn,
        )
    )
    assert failed_result.status == "ci_failed"
    assert failed_result.state["ci_parity_result"]["status"] == "failed"
    assert shlex.split(failed_result.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(failed_plan),
        "--autonomous",
        "--ci-cmd",
        "echo ci",
    ]

    recovered = conduct(
        ConductOptions(
            plan_path=failed_plan,
            repo_root=failed_repo,
            spawn=failed_spawner,
            test_runner=StubTestRunner(),
            resume=True,
            ci_cmd="echo ci",
            ci_parity_spawn=_scripted_ci_spawn("passed", summary="green"),
        )
    )
    assert recovered.status == "complete"
    assert recovered.state["ci_parity_result"]["status"] == "passed"

    empty_repo = tmp_path / "empty-ci-repo"
    empty_repo.mkdir()
    _git(["init", "-q"], empty_repo)
    _git(["config", "user.email", "harness@test"], empty_repo)
    _git(["config", "user.name", "Harness"], empty_repo)
    _git(["config", "commit.gpgsign", "false"], empty_repo)
    (empty_repo / "README.md").write_text("seed\n")
    _git(["add", "README.md"], empty_repo)
    _git(["commit", "-q", "-m", "seed"], empty_repo)
    empty_plan = _scratch_plan(empty_repo, _plan_with_phases(1))
    empty_spawner = StubSpawner(empty_repo)
    _wire_normal_phase(empty_spawner, "1")
    blocked = conduct(
        ConductOptions(
            plan_path=empty_plan,
            repo_root=empty_repo,
            spawn=empty_spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
        )
    )
    assert blocked.status == "blocked"
    assert "ci-parity entrypoint not detected" in blocked.summary
    assert "--ci-cmd" in (blocked.diagnostic or "")


def test_skip_ci_parity_shortcuts_and_preserves_awaiting_artifacts(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    skipped = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            skip_ci_parity=True,
        )
    )
    assert skipped.status == "complete"
    assert "skip" in (skipped.state.get("last_summary") or "").lower()

    awaiting_plan = _scratch_plan(repo, _plan_with_phases(1), name="awaiting.md")
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, awaiting_plan, written_at)
    result_path = _result_path(repo, awaiting_plan, plan_id)
    _write_result(result_path, _ci_parity_report(plan_id, written_at, "passed"))

    resumed = _resume_ci(repo, awaiting_plan, skip_ci_parity=True)
    assert resumed.status == "complete"
    assert result_path.exists()


@pytest.mark.parametrize("schema_version", [2, conductor.STATE_SCHEMA_VERSION])
def test_ci_parity_result_file_present_valid_consumes_and_moves(
    repo, schema_version
) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(
        repo, plan, written_at, schema_version=schema_version
    )
    result_path = _result_path(repo, plan, plan_id)
    _write_result(result_path, _ci_parity_report(plan_id, written_at, "passed"))

    result = _resume_ci(repo, plan)

    assert result.status == "complete"
    assert result.state["ci_parity_result"]["status"] == "passed"
    assert result.state["ci_parity_missing_resume_count"] == 0
    saved = json.loads(next(result_path.parent.glob("state-codex-*.json")).read_text())
    assert saved["schema_version"] == 3
    assert "last_updated" in saved
    assert not result_path.exists()
    assert list(result_path.parent.glob(f"ci-parity-result-{plan_id}.consumed-*.json"))


def test_ci_parity_invalid_plan_id_in_state_is_schema_error(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    _seed_awaiting_state(repo, plan, written_at)
    state_path = _state_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    state = json.loads(state_path.read_text())
    state["plan_id"] = "../escape"
    state["ci_parity_request"]["plan_id"] = "../escape"
    state_path.write_text(json.dumps(state))

    result = _resume_ci(repo, plan)

    assert result.status == "schema_error"
    assert "plan_id must match" in (result.diagnostic or "")


def test_write_ci_parity_result_rejects_nested_conduct_escape(repo) -> None:
    escaped = repo / ".conduct" / "nested" / ".." / ".." / "escape.json"

    with pytest.raises(conductor.UnsafeConductPathError):
        _write_result(escaped, "{}")


def test_ci_parity_stale_result_file_reemits_and_resets_missing_counter(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    sp = _state_path(ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""))
    state = json.loads(sp.read_text())
    state["ci_parity_missing_resume_count"] = 2
    sp.write_text(json.dumps(state))
    _write_result(
        _result_path(repo, plan, plan_id),
        _ci_parity_report("wrong-plan-id", written_at, "passed"),
    )

    stale = _resume_ci(repo, plan)

    assert stale.status == "awaiting_ci_parity"
    assert stale.state["ci_parity_missing_resume_count"] == 0
    assert stale.request["request_written_at_unix"] == written_at


def test_ci_parity_wrong_command_run_is_stale(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    _write_result(
        _result_path(repo, plan, plan_id),
        _ci_parity_report(
            plan_id,
            written_at,
            "passed",
            command_run="wrong command",
        ),
    )

    stale = _resume_ci(repo, plan)

    assert stale.status == "awaiting_ci_parity"
    assert stale.state["ci_parity_missing_resume_count"] == 0


def test_ci_parity_injected_wrong_command_is_schema_error(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    spawn = _scripted_ci_spawn("passed", command_run="wrong command")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "schema_error"
    assert "command_run mismatch" in (result.diagnostic or "")


def test_ci_parity_malformed_result_file_handback_preserves_file(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _result_path(repo, plan, plan_id)
    result_path.parent.mkdir(parents=True, exist_ok=True)
    result_path.write_text("{not-json")

    result = _resume_ci(repo, plan)

    assert result.status == "schema_error"
    assert "malformed" in ((result.summary or "") + (result.diagnostic or "")).lower()
    assert result_path.exists()
    assert result.state["ci_parity_missing_resume_count"] == 0


# Extra report values, as raw JSON text, x whether conduct can store the report
# whole. Python's parser and the strict state encoder can each refuse a value.
_CI_PARITY_EXTRAS = {
    "overflow-float": ("1e309", False),
    "negative-overflow": ("-1e309", False),
    "nan": ("NaN", False),
    "infinity": ("Infinity", False),
    "lone-high-surrogate": ('"\\ud800"', False),
    "lone-low-surrogate": ('"\\udc00"', False),
    "lone-surrogate-key": ('{"\\ud800": 1}', False),
    "nested-overflow": ('[{"y": 1e309}]', False),
    "largest-finite-float": ("1e308", True),
    "valid-pair": ('"\\ud83d\\ude00"', True),
    "plain": ('"ok"', True),
    # The stored report's share of the state file's 1 MiB read cap is 64 KiB
    # as indented JSON; a compact array indents to several times its size.
    "wide-array": ("[" + ",".join(["0"] * 180_000) + "]", False),
    "long-string": ('"' + "a" * 70_000 + '"', False),
    "string-within-share": ('"' + "a" * 30_000 + '"', True),
    # Python's decoder refuses these outside JSONDecodeError.
    "over-long-integer": ("9" * 4_500, False),
    "nesting-past-recursion-limit": ("[" * 20_000 + "]" * 20_000, False),
}


def _ci_parity_report_with(
    plan_id: str, written_at: float, raw_extra: str, **extra: Any
) -> str:
    text = _ci_parity_report(plan_id, written_at, "passed", **extra)
    return text.replace("}\n```", f', "x": {raw_extra}}}\n```')


def _strict_state(repo: Path, plan: Path) -> dict:
    def reject(token):
        raise ValueError(f"non-strict token {token}")

    text = _state_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    ).read_text()
    assert not re.search(r"\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\u[dD][c-fC-F])", text)
    assert not re.search(r"(?<![0-9a-fA-F]{4})\\u[dD][c-fC-F][0-9a-fA-F]{2}", text)
    return json.loads(text, parse_constant=reject)


@pytest.mark.parametrize(
    ("raw_extra", "storable"), _CI_PARITY_EXTRAS.values(), ids=list(_CI_PARITY_EXTRAS)
)
def test_ci_parity_result_file_conduct_cannot_store_is_malformed(
    repo, raw_extra, storable
):
    """The resume returns a result and saves strict JSON; a report the state
    file cannot carry is malformed and stays for inspection."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _result_path(repo, plan, plan_id)
    _write_result(result_path, _ci_parity_report_with(plan_id, written_at, raw_extra))
    result = _resume_ci(repo, plan)
    _strict_state(repo, plan)
    if storable:
        assert result.status == "complete"
        assert not result_path.exists()
    else:
        assert result.status == "schema_error"
        assert "malformed" in result.summary
        assert result_path.exists()


@pytest.mark.parametrize(
    ("raw_extra", "storable"), _CI_PARITY_EXTRAS.values(), ids=list(_CI_PARITY_EXTRAS)
)
def test_ci_parity_injected_report_conduct_cannot_store_is_schema_error(
    repo, raw_extra, storable
):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    def spawn(req: CIParitySpawnRequest) -> str:
        return _ci_parity_report_with(
            req.plan_id, req.request_written_at_unix, raw_extra, command_run=req.ci_cmd
        )

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )
    _strict_state(repo, plan)
    assert result.status == ("complete" if storable else "schema_error")


# The request stores ``time.time()``; each value is the report's
# ``request_written_at_unix`` as raw JSON text ("{w}" is the request's own
# value), with the outcome a resume reaches: a value no finite float holds is
# malformed, any other number binds by numeric equality.
_WRITTEN_AT_SPACE = {
    "huge-integer": ("1" + "0" * 309, "malformed"),
    "negative-huge-integer": ("-1" + "0" * 309, "malformed"),
    "overflow-float": ("1e309", "malformed"),
    "nan": ("NaN", "malformed"),
    "bool": ("true", "malformed"),
    "nan-string": ('"NaN"', "malformed"),
    "null": ("null", "malformed"),
    "negative": ("-1.5", "stale"),
    "largest-integer-a-float-holds": (str(int(1.7976931348623157e308)), "stale"),
    "other-float": ("1.5", "stale"),
    "exact": ("{w}", "complete"),
}


def _report_with_written_at(plan_id: str, raw: str, **extra: Any) -> str:
    text = _ci_parity_report(plan_id, 0, "passed", **extra)
    return text.replace(
        '"request_written_at_unix": 0,', f'"request_written_at_unix": {raw},'
    )


@pytest.mark.parametrize(
    ("raw", "outcome"), _WRITTEN_AT_SPACE.values(), ids=list(_WRITTEN_AT_SPACE)
)
def test_ci_parity_result_file_written_at_space(repo, raw, outcome) -> None:
    """No report timestamp makes a resume raise: one no finite float holds
    is malformed and kept, any other number is consumed only when it equals
    the request's, and a stale one stays stale on the next resume."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _result_path(repo, plan, plan_id)
    _write_result(
        result_path,
        _report_with_written_at(plan_id, raw.replace("{w}", repr(written_at))),
    )
    result = _resume_ci(repo, plan)
    _strict_state(repo, plan)
    if outcome == "malformed":
        assert result.status == "schema_error"
        assert "malformed" in result.summary
        assert result_path.exists()
    elif outcome == "stale":
        assert result.status == "awaiting_ci_parity"
        assert _resume_ci(repo, plan).status == "awaiting_ci_parity"
        assert result_path.exists()
    else:
        assert result.status == "complete"
        assert not result_path.exists()


@pytest.mark.parametrize(
    ("raw", "outcome"), _WRITTEN_AT_SPACE.values(), ids=list(_WRITTEN_AT_SPACE)
)
def test_ci_parity_injected_report_written_at_space(repo, raw, outcome) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    def spawn(req: CIParitySpawnRequest) -> str:
        return _report_with_written_at(
            req.plan_id,
            raw.replace("{w}", repr(req.request_written_at_unix)),
            command_run=req.ci_cmd,
        )

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )
    _strict_state(repo, plan)
    assert result.status == ("complete" if outcome == "complete" else "schema_error")


@pytest.mark.parametrize(
    "stored",
    [10**309, -(10**309), True, "1.5"],
    ids=["huge-integer", "negative-huge-integer", "bool", "string"],
)
def test_ci_parity_stored_request_written_at_space(repo, stored) -> None:
    """A stored request timestamp the writer never produces matches no
    report, so a resume treats the result as stale instead of raising."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    sp = _state_path(ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""))
    state = json.loads(sp.read_text())
    state["ci_parity_request"]["request_written_at_unix"] = stored
    state["ci_parity_request_written_at"] = stored
    sp.write_text(json.dumps(state))
    result_path = _result_path(repo, plan, plan_id)
    _write_result(result_path, _ci_parity_report(plan_id, written_at, "passed"))
    result = _resume_ci(repo, plan)
    assert result.status == "awaiting_ci_parity"
    assert result_path.exists()


def test_ci_parity_result_file_symlink_is_schema_error(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _result_path(repo, plan, plan_id)
    result_path.parent.mkdir(parents=True, exist_ok=True)
    result_path.symlink_to(repo / "README.md")

    result = _resume_ci(repo, plan)

    assert result.status == "schema_error"
    assert "unreadable" in result.summary
    assert result.state["ci_parity_missing_resume_count"] == 0


def test_awaiting_ci_parity_resume_rechecks_review_marker(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    _write_result(
        _result_path(repo, plan, plan_id),
        _ci_parity_report(plan_id, written_at, "passed"),
    )
    plan.write_text(plan.read_text().replace("# Scratch", "# Changed Scratch", 1))

    result = _resume_ci(repo, plan)

    assert result.status == "complete"
    state_path = _state_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    assert json.loads(state_path.read_text())["plan_content_hash"] == compute_plan_hash(
        plan
    )


def test_ci_parity_consumed_toctou_recovers_when_active_file_absent(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    consumed = (
        repo
        / ".conduct"
        / f"ci-parity-result-{plan_id}.consumed-{int(time.time())}.json"
    )
    consumed.parent.mkdir(parents=True, exist_ok=True)
    consumed.write_text(_ci_parity_report(plan_id, written_at, "passed"))

    result = _resume_ci(repo, plan)

    assert result.status == "complete"
    assert result.state["ci_parity_dispatched"] is True
    assert result.state["ci_parity_result"]["status"] == "passed"


def test_ci_parity_absent_result_file_missing_counter_blocks_after_three(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    _seed_awaiting_state(repo, plan, time.time())

    assert _resume_ci(repo, plan).state["ci_parity_missing_resume_count"] == 1
    assert _resume_ci(repo, plan).state["ci_parity_missing_resume_count"] == 2
    result = _resume_ci(repo, plan, autonomous=True, no_tests=True)

    assert result.status == "blocked"
    assert "3 resume attempts" in (result.state.get("blocker") or "")
    assert shlex.split(result.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(plan),
        "--autonomous",
        "--no-tests",
        "--skip-ci-parity",
        "--ci-cmd",
        "echo ci",
    ]


def test_ci_parity_missing_counter_resets_on_consume(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)

    assert _resume_ci(repo, plan).state["ci_parity_missing_resume_count"] == 1
    assert _resume_ci(repo, plan).state["ci_parity_missing_resume_count"] == 2

    _write_result(
        _result_path(repo, plan, plan_id),
        _ci_parity_report(plan_id, written_at, "passed"),
    )
    consumed = _resume_ci(repo, plan)

    assert consumed.status == "complete"
    assert consumed.state["ci_parity_missing_resume_count"] == 0


def test_ci_parity_non_resume_against_awaiting_hard_fails(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    _seed_awaiting_state(repo, plan, time.time())

    result = conduct(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=StubSpawner(repo))
    )

    assert result.status == "blocked"
    text = (result.summary or "") + (result.diagnostic or "")
    assert "awaiting_ci_parity" in text
    assert "--resume" in text


def test_ci_parity_atomic_write_adapter_is_single_result_write_surface(
    repo,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    plan_id = conductor._compute_cross_runtime_plan_id(plan)
    result_path = _result_path(repo, plan, plan_id)

    adapter_calls: list[Path] = []
    atomic_calls: list[Path] = []
    safe_write_calls: list[Path] = []
    real_adapter = conductor._write_ci_parity_result
    real_atomic = conductor._atomic_write_result_file
    real_safe = conductor._safe_write_text

    def adapter(path: Path, text: str) -> None:
        adapter_calls.append(Path(path))
        real_adapter(path, text)

    def atomic(path: Path, text: str) -> None:
        atomic_calls.append(Path(path))
        real_atomic(path, text)

    def safe_write(path: Path, text: str) -> None:
        safe_write_calls.append(Path(path))
        real_safe(path, text)

    monkeypatch.setattr(conductor, "_write_ci_parity_result", adapter)
    monkeypatch.setattr(conductor, "_atomic_write_result_file", atomic)
    monkeypatch.setattr(conductor, "_safe_write_text", safe_write)

    conductor._write_ci_parity_result(
        result_path, _ci_parity_report(plan_id, 1.0, "passed")
    )

    assert result_path in adapter_calls
    assert result_path in atomic_calls
    assert result_path not in safe_write_calls


def test_ci_parity_partial_tmp_write_is_treated_as_absent(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _result_path(repo, plan, plan_id)
    result_path.parent.mkdir(parents=True, exist_ok=True)
    result_path.with_name(result_path.name + f".tmp-{os.getpid()}").write_text("{")

    result = _resume_ci(repo, plan)

    assert result.status == "awaiting_ci_parity"
    assert result.state["ci_parity_missing_resume_count"] == 1


def test_ci_parity_injection_and_result_file_paths_share_consume_code(
    repo,
    tmp_path_factory: pytest.TempPathFactory,
) -> None:
    plan_a = _scratch_plan(repo, _plan_with_phases(1), name="a.md")
    spawner_a = StubSpawner(repo)
    _wire_normal_phase(spawner_a, "1")
    spawn_a = _scripted_ci_spawn("passed", summary="same", command_run="echo ci")

    injected = conduct(
        ConductOptions(
            plan_path=plan_a,
            repo_root=repo,
            spawn=spawner_a,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn_a,
        )
    )
    assert injected.status == "complete"

    repo_b = tmp_path_factory.mktemp("repo-b")
    _git(["init", "-q"], repo_b)
    _git(["config", "user.email", "harness@test"], repo_b)
    _git(["config", "user.name", "Harness"], repo_b)
    _git(["config", "commit.gpgsign", "false"], repo_b)
    (repo_b / "README.md").write_text("seed\n")
    _git(["add", "README.md"], repo_b)
    _git(["commit", "-q", "-m", "seed"], repo_b)
    plan_b = _scratch_plan(repo_b, _plan_with_phases(1), name="a.md")
    spawner_b = StubSpawner(repo_b)
    _wire_normal_phase(spawner_b, "1")

    dispatched = conduct(
        ConductOptions(
            plan_path=plan_b,
            repo_root=repo_b,
            spawn=spawner_b,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
        )
    )
    assert dispatched.status == "awaiting_ci_parity"
    _write_result(
        _result_path(repo_b, plan_b, dispatched.request["plan_id"]),
        _ci_parity_report(
            dispatched.request["plan_id"],
            dispatched.request["request_written_at_unix"],
            "passed",
            summary="same",
            command_run="echo ci",
            head_sha=dispatched.request["head_sha"],
        ),
    )
    consumed = _resume_ci(repo_b, plan_b, autonomous=True)
    assert consumed.status == "complete"

    for key in ("status", "ci_parity_dispatched", "ci_parity_missing_resume_count"):
        assert injected.state[key] == consumed.state[key], key
    injected_report = dict(injected.state["ci_parity_result"])
    consumed_report = dict(consumed.state["ci_parity_result"])
    assert (
        injected_report.pop("head_sha")
        == _git(["rev-parse", "HEAD"], repo).stdout.strip()
    )
    assert consumed_report.pop("head_sha") == dispatched.request["head_sha"]
    for report in (injected_report, consumed_report):
        report.pop("plan_id")
        report.pop("request_written_at_unix")
    assert injected_report == consumed_report


def test_ci_parity_no_redispatch_after_consume(repo) -> None:
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    spawn = _scripted_ci_spawn("passed")

    first = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )
    assert first.status == "awaiting_user"

    consumed = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(),
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert consumed.status == "complete"

    after = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(),
            run_ci_parity=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert after.status == "complete"
    assert len(spawn.captured) == 1


def test_ci_parity_prompt_placeholder_rendering_if_prompt_exists() -> None:
    prompt_path = Path(__file__).resolve().parents[1] / "ci-parity-prompt.md"
    if not prompt_path.exists():
        pytest.skip("ci-parity-prompt.md has not landed in the Codex mirror yet")
    template = prompt_path.read_text()
    req = conductor.CIParitySpawnRequest(
        plan_path="/abs/plan.md",
        base_sha="aaaaaaaa",
        head_sha="bbbbbbbb",
        ci_entrypoint_kind="make",
        ci_cmd="make ci",
        repo_root="/abs/repo",
        plan_id="0123456789ab",
        request_written_at_unix=12345.0,
    )

    rendered = (
        template.replace("{{PLAN_PATH}}", req.plan_path)
        .replace("{{BASE_SHA}}", req.base_sha)
        .replace("{{HEAD_SHA}}", req.head_sha)
        .replace("{{CI_ENTRYPOINT_KIND}}", req.ci_entrypoint_kind)
        .replace("{{CI_CMD}}", req.ci_cmd)
        .replace("{{REPO_ROOT}}", req.repo_root)
        .replace("{{PLAN_ID}}", req.plan_id)
        .replace("{{REQUEST_WRITTEN_AT_UNIX}}", str(req.request_written_at_unix))
    )

    assert "{{" not in rendered
    for value in (
        req.plan_path,
        req.base_sha,
        req.head_sha,
        req.ci_entrypoint_kind,
        req.ci_cmd,
        req.repo_root,
        req.plan_id,
        str(req.request_written_at_unix),
    ):
        assert value in rendered


def _plan_with_progress(repo: Path, progress: list[str], body: str = "") -> Path:
    """A reviewed plan whose ``## Progress`` sits below the marker."""
    plan = _scratch_plan(repo, body or _plan_with_phases(2))
    with plan.open("a") as handle:
        handle.write("\n## Progress\n\n" + "".join(f"{line}\n" for line in progress))
    return plan


# (phase 2 unfinished, resume, skip) -> status. A ci-parity request stands
# only while every phase is done. A resume withdraws it when a phase is
# unfinished, and skipping the gate in that case still requires a resume.
_AWAITING_WINDOW_CELLS = {
    "done-resume": (False, True, False, "awaiting_ci_parity"),
    "done-resume-skip": (False, True, True, "complete"),
    "done-fresh": (False, False, False, "blocked"),
    "done-fresh-skip": (False, False, True, "complete"),
    "open-resume": (True, True, False, "awaiting_user"),
    "open-resume-skip": (True, True, True, "awaiting_user"),
    "open-fresh": (True, False, False, "blocked"),
    "open-fresh-skip": (True, False, True, "resume_required"),
}


@pytest.mark.parametrize(
    ("unfinished", "resume", "skip", "expected"),
    _AWAITING_WINDOW_CELLS.values(),
    ids=list(_AWAITING_WINDOW_CELLS),
)
def test_awaiting_ci_parity_never_completes_an_unfinished_phase(
    repo, unfinished, resume, skip, expected
):
    plan = _plan_with_progress(
        repo,
        [
            "- [x] Phase 1: Phase 1",
            f"- [{' ' if unfinished else 'x'}] Phase 2: Phase 2",
        ],
    )
    written_at = time.time()
    _seed_awaiting_state(repo, plan, written_at)
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "2")
    r = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            ci_cmd="echo ci",
            resume=resume,
            skip_ci_parity=skip,
        )
    )
    if expected == "resume_required":
        assert r.status == "awaiting_user"
        assert r.state["status"] == "awaiting_ci_parity"
        assert r.state["ci_parity_request_written_at"] == written_at
        assert "Existing conduct state found" in r.summary
        assert "--resume" in (r.next_command or "")
    else:
        assert r.status == expected
    ran_phase_two = len(r.state.get("completed_phases") or []) == 2
    assert ran_phase_two == (expected == "awaiting_user")
    if ran_phase_two:
        assert r.state["ci_parity_request"] is None
        assert r.state["ci_parity_request_written_at"] is None
        assert r.state["ci_parity_missing_resume_count"] == 0
        assert r.state["ci_parity_dispatched"] is False
        if not skip:
            assert "--run-ci-parity" in (r.next_command or "")


def test_awaiting_ci_parity_withdrawn_request_reruns_gate_for_new_head(repo):
    """The withdrawn request's gate runs again, bound to the new HEAD, after
    the unfinished phase commits."""
    plan = _plan_with_progress(
        repo, ["- [x] Phase 1: Phase 1", "- [ ] Phase 2: Phase 2"]
    )
    _seed_awaiting_state(repo, plan, time.time())
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "2")
    spawn = _scripted_ci_spawn("passed")
    r = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert r.status == "complete"
    assert [p["label"] for p in r.state["completed_phases"]] == ["1", "2"]
    assert len(spawn.captured) == 1
    assert (
        spawn.captured[0].head_sha == _git(["rev-parse", "HEAD"], repo).stdout.strip()
    )


def test_awaiting_ci_parity_rebinds_moved_recorded_phase(repo):
    """A Progress-complete phase inserted before the recorded one moves it;
    the resume records the recorded phase's new position."""
    body = _plan_with_phases(2).replace(
        "### Phase 1: Phase 1",
        "### Phase 0: Setup\n\n**Test command:** `true`\n\n### Phase 1: Phase 1",
    )
    plan = _plan_with_progress(
        repo,
        ["- [x] Phase 0: Setup", "- [x] Phase 1: Phase 1", "- [x] Phase 2: Phase 2"],
        body,
    )
    _seed_awaiting_state(repo, plan, time.time())
    r = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=StubSpawner(repo),
            test_runner=StubTestRunner(),
            ci_cmd="echo ci",
            resume=True,
        )
    )
    assert r.status == "awaiting_ci_parity"
    assert r.state["completed_phases"][0]["index"] == 1


# The completion contract: a run ends ``complete`` (by consuming a passed
# result, skipping the gate or never requesting it) only when the completed
# phase prefix fits the plan and every phase in the window is recorded. A
# prefix the plan no longer fits blocks before any status branch, whatever the
# flags, and leaves a pending gate's state unsaved so a restored prefix
# resumes that gate. A failed phase validation never records its phase. An
# invocation without ``--resume`` against existing state that is not
# awaiting_ci_parity only asks for a resume and runs no phase.
_GATE_SPACE_STATUSES = ("awaiting_ci_parity", "ci_failed", "awaiting_user")


def _gate_space_expected(window, resume, skip, status):
    if window == "prefix-error":
        return "blocked"
    if status != "awaiting_ci_parity":
        if not resume:
            return "awaiting_user"
        if window == "done":
            return (
                "complete"
                if skip or status == "awaiting_user"
                else ("awaiting_ci_parity")
            )
        return "awaiting_user"
    if window == "done":
        if skip:
            return "complete"
        return "awaiting_ci_parity" if resume else "blocked"
    if resume or skip:
        return "awaiting_user"
    return "blocked"


@pytest.mark.parametrize("validation", ["validation-ok", "validation-failed"])
@pytest.mark.parametrize("status", _GATE_SPACE_STATUSES)
@pytest.mark.parametrize("skip", [False, True], ids=["gate", "skip"])
@pytest.mark.parametrize("resume", [False, True], ids=["fresh", "resume"])
@pytest.mark.parametrize("window", ["prefix-error", "done", "unfinished"])
def test_completion_contract_whole_space(
    repo, window, resume, skip, status, validation
):
    body = _plan_with_phases(2).replace(
        "- [ ] task 2", "**Validation cmd:** `check`\n\n- [ ] task 2"
    )
    plan = _plan_with_progress(
        repo,
        [
            "- [x] Phase 1: Phase 1",
            f"- [{'x' if window == 'done' else ' '}] Phase 2: Phase 2",
        ],
        body,
    )
    _seed_awaiting_state(repo, plan, time.time())
    sp = _state_path(ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""))
    seeded_state = json.loads(sp.read_text())
    seeded_state["status"] = status
    if window == "prefix-error":
        seeded_state["completed_phases"][0]["title"] = "Renamed"
    if status == "ci_failed":
        seeded_state["ci_parity_dispatched"] = True
        seeded_state["blocker"] = "ci-parity failed"
    elif status == "awaiting_user":
        seeded_state["ci_parity_request"] = None
        seeded_state["ci_parity_request_written_at"] = None
    sp.write_text(json.dumps(seeded_state))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "2")
    validation_result = _passing()
    if validation == "validation-failed":
        validation_result = replace(validation_result, returncode=1)
    r = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing(), validation_result]),
            ci_cmd="echo ci",
            resume=resume,
            skip_ci_parity=skip,
        )
    )
    expected = _gate_space_expected(window, resume, skip, status)
    ran_phase = window == "unfinished" and resume
    if ran_phase and validation == "validation-failed":
        assert "validation failed" in r.summary
    assert r.status == expected, r.summary
    recorded = r.state.get("completed_phases") or []
    ran_phase_two = any(entry.get("label") == "2" for entry in recorded)
    assert ran_phase_two == (ran_phase and validation == "validation-ok")
    if r.status == "complete":
        assert window == "done" or ran_phase_two
    if window == "prefix-error":
        assert not spawner.calls
        saved = json.loads(sp.read_text())
        if status in ("awaiting_ci_parity", "ci_failed"):
            kept = ("status", "blocker", "ci_parity_request", "ci_parity_dispatched")
            assert {k: saved.get(k) for k in kept} == {
                k: seeded_state.get(k) for k in kept
            }
        else:
            assert saved["status"] == "blocked"
    else:
        assert recorded[0]["index"] == 0


def test_resume_does_not_rerun_a_finished_twin_heading(repo):
    """Two Phase 1 headings differ only by parenthetical. Progress ticks the
    API one; conduct finishes the CLI one; the resume runs Phase 2 next."""
    body = (
        _plan_with_phases(2)
        .replace("### Phase 1: Phase 1", "### Phase 1: Verify (API)")
        .replace(
            "### Phase 2: Phase 2",
            "### Phase 1: Verify (CLI)\n\n**Test command:** `true`\n\n"
            "### Phase 2: Phase 2",
        )
    )
    plan = _plan_with_progress(
        repo,
        [
            "- [x] Phase 1: Verify (API)",
            "- [ ] Phase 1: Verify (CLI)",
            "- [ ] Phase 2: Phase 2",
        ],
        body,
    )
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    _wire_normal_phase(spawner, "2")

    def run(resume: bool):
        return conduct(
            ConductOptions(
                plan_path=plan,
                repo_root=repo,
                spawn=spawner,
                test_runner=StubTestRunner(queue=[_passing()]),
                resume=resume,
            )
        )

    first = run(False)
    assert first.status == "awaiting_user", first.summary
    assert [e["index"] for e in first.state["completed_phases"]] == [1]
    second = run(True)
    assert second.status == "awaiting_user", second.summary
    assert [(e["index"], e["label"]) for e in second.state["completed_phases"]] == [
        (1, "1"),
        (2, "2"),
    ]
    implementer_positions = [
        req.phase_position for req in spawner.calls if req.role == "implementer"
    ]
    assert implementer_positions == [1, 2]


# ---------------------------------------------------------------------------
# App Check: the run is not complete until the required check passes
# ---------------------------------------------------------------------------


def _app_check_run(repo: Path, field: str, **options):
    """A one-phase plan with a header line, run to its end."""
    body = _plan_with_phases(1).replace("# Scratch\n", f"# Scratch\n\n{field}\n\n")
    plan = _scratch_plan(repo, body)
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    options = {"autonomous": True, "ci_cmd": "echo ci"} | options
    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=spawner,
        test_runner=StubTestRunner(queue=[_passing()]),
        **options,
    )
    return opts, conduct(opts)


def _saved(opts: ConductOptions) -> dict:
    return json.loads(conductor._state_path(opts).read_text())


@pytest.mark.parametrize("gate", ["passed", "skipped", "not requested"])
def test_a_required_app_check_holds_the_run_open(repo, gate):
    options = {
        "passed": {"ci_parity_spawn": _scripted_ci_spawn("passed")},
        "skipped": {"skip_ci_parity": True},
        "not requested": {"autonomous": False},
    }[gate]
    opts, result = _app_check_run(repo, "**App Check:** required", **options)
    if gate == "not requested":
        result = conduct(replace(opts, resume=True))
    assert (result.status, result.next_action) == ("awaiting_user", "run_app_check")
    state = _saved(opts)
    assert (state["status"], state["blocker"]) == ("awaiting_user", "app check pending")

    _record(opts)
    # A finished run stays finished: a later resume does not ask for the check.
    again = conduct(replace(opts, resume=True, autonomous=False, skip_ci_parity=False))
    assert again.status == "complete"
    assert _saved(opts)["blocker"] is None


@pytest.mark.parametrize(
    "field",
    [
        "**App Check**: none | required (optional)",
        "**App Check:** none",
        "**App Check:** requierd",
        "",
    ],
)
def test_without_a_required_app_check_the_run_completes(repo, field, capsys):
    _, result = _app_check_run(
        repo, field, ci_parity_spawn=_scripted_ci_spawn("passed")
    )
    assert result.status == "complete"
    assert ("unknown App Check value" in capsys.readouterr().err) == (
        "requierd" in field
    )


def test_plan_without_app_check_blocks_at_a_cap_equal_to_its_phase_count(repo):
    opts, result = _app_check_run(
        repo, "", max_phases=1, ci_parity_spawn=_scripted_ci_spawn("passed")
    )
    assert result.status == "blocked"
    state = _saved(opts)
    assert len(state["completed_phases"]) == 1
    assert state["blocker"] == "max_phases ceiling hit (1)"
    assert state["ci_parity_request"] is None


def test_a_fix_after_a_failed_app_check_goes_through_ci_again(repo):
    opts, waiting = _app_check_run(repo, "**App Check**: required")
    assert waiting.status == "awaiting_ci_parity"
    old = waiting.request
    path = conductor._ci_parity_result_path(opts, old["plan_id"])
    report = _ci_parity_report(
        old["plan_id"],
        old["request_written_at_unix"],
        "passed",
        command_run="echo ci",
        head_sha=old["head_sha"],
    )
    conductor._write_ci_parity_result(path, report)
    held = conduct(replace(opts, resume=True))
    assert held.next_action == "run_app_check"

    _record(opts, "failed: the page is blank")
    assert _saved(opts)["blocker"] == "app check failed: the page is blank"
    (repo / "README.md").write_text("fixed\n")
    _git(["commit", "-qam", "fix"], repo)

    # The old result is still on disk and must not stand for the fixed code, also
    # when the option that asked for the gate is not repeated.
    resumed = conduct(replace(opts, resume=True, autonomous=False))
    assert resumed.status == "awaiting_ci_parity"
    assert resumed.request["head_sha"] != old["head_sha"]
    assert resumed.request["request_written_at_unix"] != old["request_written_at_unix"]
    assert conduct(replace(opts, resume=True)).status == "awaiting_ci_parity"


@pytest.mark.parametrize(
    "field",
    [
        "| Field | Value |\n| --- | --- |\n| **App Check** | required |",
        "- **App Check:** required",
        "**App check:** `required` (it has a UI)",
    ],
)
def test_other_header_forms_also_require_the_app_check(repo, field):
    _, result = _app_check_run(repo, field, skip_ci_parity=True)
    assert result.next_action == "run_app_check"


def _record(opts: ConductOptions, problem: str | None = None) -> None:
    attempt_id, _ = conductor.start_app_check(
        opts, _saved(opts)["app_check"]["attempt_id"]
    )
    outcome, _, reason = (problem or "passed").partition(": ")
    conductor.finish_app_check(opts, attempt_id, outcome, reason if problem else None)


def _resume(opts: ConductOptions, **options):
    plain = {
        "resume": True,
        "autonomous": False,
        "ci_cmd": None,
        "skip_ci_parity": False,
        "ci_parity_spawn": None,
        "test_runner": StubTestRunner(queue=[_passing()]),
    }
    return conduct(replace(opts, **(plain | options)))


def _edit_plan(opts: ConductOptions, old: str, new: str) -> None:
    text = opts.plan_path.read_text()
    assert old in text
    opts.plan_path.write_text(text.replace(old, new))
    write_marker(opts.plan_path)


def test_ci_owed_after_a_failed_app_check_survives_a_blocked_resume(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_ci_spawn("passed")
    )
    _record(opts, "failed: blank page")
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    # A completed phase that no longer matches stops this resume early.
    _edit_plan(opts, "Phase 1", "Phase One")
    assert _resume(opts).status == "blocked"
    _edit_plan(opts, "Phase One", "Phase 1")
    # The command given for the first run is used again.
    resumed = _resume(opts)
    assert resumed.status == "awaiting_ci_parity"
    assert resumed.request["ci_cmd"] == "echo ci"


def test_ci_owed_survives_until_a_new_request_is_written(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_ci_spawn("passed")
    )
    _record(opts, "failed: blank page")
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    first = "- [ ] task 1"
    extended = first + _plan_with_phases(2).partition(first)[2]
    _edit_plan(opts, first, extended)
    capped = _resume(opts, max_phases=1)
    assert capped.status == "blocked"
    saved = _saved(opts)
    assert saved["ci_parity_request"] is None
    assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    _edit_plan(opts, extended, first)
    assert _resume(opts).status == "awaiting_ci_parity"


def test_a_skipped_ci_gate_is_not_owed_after_a_failed_app_check(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    assert _resume(opts, skip_ci_parity=True).next_action == "run_app_check"
    _record(opts, "failed: blank page")
    assert _resume(opts).next_action == "run_app_check"


def test_a_phase_added_after_a_pass_needs_the_app_check_again(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    _record(opts)
    phase = _plan_with_phases(2)
    _edit_plan(
        opts, opts.plan_path.read_text().split("### Phase 1", 1)[1], "PLACEHOLDER"
    )
    _edit_plan(opts, "PLACEHOLDER", phase.split("### Phase 1", 1)[1])
    _wire_normal_phase(opts.spawn, "2")
    result = _resume(opts, autonomous=True, skip_ci_parity=True)
    assert len(result.state["completed_phases"]) == 2
    assert result.next_action == "run_app_check"


@pytest.mark.parametrize(
    ("gate", "status"),
    [
        ("never requested", "awaiting_user"),
        ("skipped before dispatch", "complete"),
        ("pending", "awaiting_ci_parity"),
        ("failed", "ci_failed"),
        ("schema error", "schema_error"),
        ("missing result", "awaiting_ci_parity"),
        ("passed", "complete"),
    ],
)
def test_a_field_corrected_after_the_run_holds_it_open(repo, gate, status):
    options = {
        "never requested": {"autonomous": False},
        "skipped before dispatch": {"skip_ci_parity": True},
        "failed": {"ci_parity_spawn": _scripted_ci_spawn("failed")},
        "schema error": {"ci_parity_spawn": lambda _: "invalid worker report"},
        "passed": {"ci_parity_spawn": _scripted_ci_spawn("passed")},
    }
    opts, result = _app_check_run(
        repo, "**App Check:** requierd", **options.get(gate, {})
    )
    assert result.status == status
    if gate == "missing result":
        for _ in range(3):
            result = _resume(opts)
        assert result.status == "blocked"
    if result.status not in {"complete", "awaiting_user"}:
        result = _resume(opts, skip_ci_parity=True)
        assert result.state["ci_parity_request"] is not None
    elif gate == "never requested":
        result = _resume(opts)
    assert result.status == "complete"
    previous_request = result.state["ci_parity_request"]
    previous_result = result.state["ci_parity_result"]
    _edit_plan(opts, "requierd", "required")
    resumed = _resume(opts)
    assert resumed.next_action == "run_app_check"
    saved = _saved(opts)
    assert saved["status"] == "awaiting_user"
    assert "ci_parity_owed" not in saved
    assert saved["ci_parity_request"] == (
        previous_request if gate == "passed" else None
    )
    assert saved["ci_parity_result"] == previous_result


def test_ci_requested_after_a_passed_app_check_does_not_reopen_it(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    _record(opts)
    done = _resume(
        opts,
        run_ci_parity=True,
        ci_cmd="echo ci",
        ci_parity_spawn=_scripted_ci_spawn("passed"),
    )
    assert done.status == "complete"


def test_an_open_app_check_outlives_another_blocker(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    state = _saved(opts)
    state["blocker"] = "review-gauntlet stopped"
    conductor._persist_state(opts, state)
    assert _resume(opts).next_action == "run_app_check"


def test_a_fix_after_failed_ci_needs_the_app_check_again(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    _resume(opts)
    _record(opts)
    gate = {"run_ci_parity": True, "ci_cmd": "echo ci"}
    failed = _resume(opts, ci_parity_spawn=_scripted_ci_spawn("failed"), **gate)
    assert failed.status == "ci_failed"
    fixed = _resume(opts, ci_parity_spawn=_scripted_ci_spawn("passed"), **gate)
    assert fixed.next_action == "run_app_check"


def test_a_failed_ci_gate_that_was_skipped_is_not_owed(repo):
    opts, failed = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_ci_spawn("failed")
    )
    assert failed.status == "ci_failed"
    assert _resume(opts, skip_ci_parity=True).next_action == "run_app_check"
    assert _resume(opts).next_action == "run_app_check"


@pytest.mark.parametrize(
    ("outcome", "reason"), [("failed", ""), ("failed", " "), ("passed", "passed")]
)
def test_a_problem_that_says_nothing_is_refused(repo, outcome, reason):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt_id, _ = conductor.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    before = _saved(opts)
    with pytest.raises(ValueError):
        conductor.finish_app_check(opts, attempt_id, outcome, reason)
    assert _saved(opts) == before


@pytest.mark.parametrize("plan_change", ["edit", "remove"])
def test_app_check_uses_preflight_header_during_phase(repo, plan_change):
    plan = _scratch_plan(
        repo,
        _plan_with_phases(1).replace("# Scratch", "# Scratch\n**App Check:** required"),
    )
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    def spawn(request):
        if request.role == "implementer":
            if plan_change == "remove":
                plan.unlink()
            else:
                plan.write_text(plan.read_text().replace("required", "none"))
        return spawner(request)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawn,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            skip_ci_parity=True,
        )
    )
    assert result.next_action == "run_app_check"


def test_plain_resume_retries_failed_ci_with_an_open_app_check(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    _record(opts, "failed: blank page")
    failed = _resume(
        opts,
        run_ci_parity=True,
        ci_cmd="echo different ci",
        ci_parity_spawn=_scripted_ci_spawn("failed"),
    )
    assert failed.status == "ci_failed"
    retry = _resume(opts)
    assert retry.status == "awaiting_ci_parity"
    assert retry.request["ci_cmd"] == "echo different ci"
    assert retry.request != failed.state["ci_parity_request"]


def test_passed_ci_is_reused_for_an_open_app_check_at_the_same_head(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_ci_spawn("passed")
    )
    _record(opts, "could not run: no display")
    request = _saved(opts)["ci_parity_request"]
    resumed = _resume(opts)
    assert resumed.next_action == "run_app_check"
    assert resumed.state["ci_parity_request"] == request


def test_new_head_needs_a_new_app_check_pass(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    _record(opts)
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    assert _resume(opts).next_action == "run_app_check"


@pytest.mark.parametrize(
    ("header", "expected"),
    [
        ("<!--\n**App Check:** required\n-->\n**App Check:** none", "required"),
        ("    **App Check:** required\n**App Check:** none", "required"),
        (
            "````text\n```\n**App Check:** required\n````\n**App Check:** none",
            "required",
        ),
        ("<!--\n## Comment heading\n-->\n**App Check:** required", "none"),
    ],
)
def test_app_check_header_does_not_interpret_markdown_visibility(header, expected):
    assert conductor.parse_app_check(header) == expected


def test_app_check_ignores_field_in_unsigned_workspace():
    text = (
        "# Plan\n<!-- reviewed: 2026-12-30 @ "
        + "a" * 40
        + " -->\n**App Check:** required\n## Progress\n"
    )
    assert conductor.parse_app_check(text) == "none"


@pytest.mark.parametrize(
    ("heading", "expected"), [("## Objective", "none"), ("   ## Objective", "required")]
)
def test_app_check_ignores_field_below_the_first_heading(heading, expected):
    assert (
        conductor.parse_app_check(f"# Plan\n{heading}\n**App Check:** required")
        == expected
    )


@pytest.mark.parametrize(
    ("gate", "change", "expected"),
    [
        ("pending", "same", "keep request"),
        ("pending", "head", "new request"),
        ("pending", "command", "new request"),
        ("pending", "skip", "app check"),
        ("failed", "same", "new request"),
        ("schema error", "same", "new request"),
        ("passed", "same", "app check"),
        ("passed", "cap", "app check"),
        ("passed", "same command", "app check"),
        ("passed", "head", "new request"),
        ("passed", "head and cap", "blocked with debt"),
        ("passed", "command", "new request"),
        ("passed", "unfinished", "blocked with debt"),
        ("skipped", "cap", "app check"),
        ("skipped", "head", "app check"),
        ("never requested", "same", "app check"),
        ("never requested", "cap", "blocked without debt"),
        ("debt only", "same", "new request"),
        ("debt only", "skip", "app check"),
    ],
)
def test_app_check_ci_debt_table(repo, gate, change, expected):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    if gate in {"pending", "failed", "schema error", "passed", "debt only"}:
        spawn = {
            "failed": _scripted_ci_spawn("failed"),
            "schema error": lambda _: "invalid worker report",
            "passed": _scripted_ci_spawn("passed"),
            "debt only": _pass_ci_after_head_moves(repo),
        }.get(gate)
        result = _resume(
            opts, run_ci_parity=True, ci_cmd="echo ci", ci_parity_spawn=spawn
        )
        if gate == "debt only":
            assert result.status == "blocked"
            assert result.state["ci_parity_request"] is None
            assert result.state["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    elif gate == "skipped":
        _resume(opts, skip_ci_parity=True)

    before = _saved(opts)
    old_request = before["ci_parity_request"]
    flags = {}
    if change in {"cap", "head and cap"}:
        flags["max_phases"] = 1
    if change in {"head", "head and cap"}:
        _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    elif change in {"command", "same command"}:
        flags["ci_cmd"] = "echo other ci" if change == "command" else "echo ci"
    elif change == "skip":
        flags["skip_ci_parity"] = True
    elif change == "unfinished":
        added = _plan_with_phases(2).partition("- [ ] task 1")[2]
        _edit_plan(opts, "- [ ] task 1", "- [ ] task 1" + added)
        flags["max_phases"] = 1

    resumed = _resume(opts, **flags)
    saved = _saved(opts)
    if expected.startswith("blocked"):
        assert resumed.status == "blocked"
        assert saved["blocker"] == "max_phases ceiling hit (1)"
        assert saved["ci_parity_request"] is None
    if expected == "app check":
        assert resumed.next_action == "run_app_check"
        assert "ci_parity_owed" not in saved
        if gate == "passed":
            assert saved["ci_parity_request"] == old_request
    elif expected == "blocked without debt":
        assert "ci_parity_owed" not in saved
    else:
        expected_debt = {"ci_cmd": flags.get("ci_cmd", "echo ci")}
        assert saved["ci_parity_owed"] == expected_debt
        if expected != "blocked with debt":
            assert resumed.status == "awaiting_ci_parity"
            assert (
                resumed.request["head_sha"]
                == _git(["rev-parse", "HEAD"], repo).stdout.strip()
            )
            assert resumed.request["ci_cmd"] == expected_debt["ci_cmd"]
            assert (resumed.request == old_request) == (expected == "keep request")


@pytest.mark.parametrize("binding", ["current", "old", "missing"])
@pytest.mark.parametrize("extra_key", [False, True])
def test_app_check_pass_validity_table(repo, binding, extra_key):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    _record(opts)
    state = _saved(opts)
    assert state["app_check"]["head_sha"] == held.state["app_check"]["head_sha"]
    if binding == "old":
        state["app_check"]["head_sha"] = state["base_sha"]
    elif binding == "missing":
        del state["app_check"]["head_sha"]
    if extra_key:
        state["app_check"]["evidence"] = "verified"
    conductor._persist_state(opts, state)
    result = _resume(opts)
    if binding == "current":
        assert result.status == "complete"
        assert result.state["app_check"] == state["app_check"]
    else:
        assert result.next_action == "run_app_check"
        assert result.state["app_check"]["result"] == "pending"


def test_app_check_pass_refuses_head_movement(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    old_id = held.state["app_check"]["attempt_id"]
    attempt_id, _ = conductor.start_app_check(opts, old_id)
    before = _saved(opts)
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    with pytest.raises(ValueError, match="run the app check again"):
        conductor.finish_app_check(opts, attempt_id, "passed")
    assert _saved(opts) == before
    resumed = _resume(opts)
    assert resumed.next_action == "run_app_check"
    _record(opts)
    assert (
        _saved(opts)["app_check"]["head_sha"]
        == _git(["rev-parse", "HEAD"], repo).stdout.strip()
    )


@pytest.mark.parametrize("interruption", ["abort", "restart", "resume", "finish"])
def test_app_check_recorder_requires_live_attempt(repo, interruption):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    offer = held.state["app_check"]["attempt_id"]
    with pytest.raises(ValueError, match="start the app check"):
        conductor.finish_app_check(opts, offer, "passed")
    attempt, _ = conductor.start_app_check(opts, offer)
    with pytest.raises(ValueError, match="no longer owns"):
        conductor.start_app_check(opts, offer)
    if interruption in {"abort", "restart"}:
        assert conductor.abort_run(opts).status == "aborted"
    if interruption == "restart":
        opts.plan_path.write_text("# Scratch\n**App Check:** required\n")
        write_marker(opts.plan_path)
        assert conduct(opts).next_action == "run_app_check"
    elif interruption == "resume":
        assert _resume(opts).next_action == "run_app_check"
    elif interruption == "finish":
        conductor.finish_app_check(opts, attempt, "passed")
    path = _state_path(opts)
    before = path.read_bytes() if path.exists() else None
    with pytest.raises(ValueError, match="no longer"):
        conductor.finish_app_check(opts, attempt, "failed", "stale result")
    with pytest.raises(ValueError, match="no longer"):
        conductor.start_app_check(opts, offer)
    assert (path.read_bytes() if path.exists() else None) == before


@pytest.mark.parametrize("operation", ["start", "finish"])
def test_app_check_recorder_uses_conduct_lock(repo, operation):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt = held.state["app_check"]["attempt_id"]
    if operation == "finish":
        attempt, _ = conductor.start_app_check(opts, attempt)
    path = _state_path(opts)
    before = path.read_bytes()
    with (
        conductor.StateLock(path.with_suffix(path.suffix + ".lock")),
        pytest.raises(conductor.LockError),
    ):
        if operation == "start":
            conductor.start_app_check(opts, attempt)
        else:
            conductor.finish_app_check(opts, attempt, "passed")
    assert path.read_bytes() == before


@pytest.mark.parametrize(
    "field", ["**App Check:** required", ""], ids=["required", "absent"]
)
@pytest.mark.parametrize(
    ("gate", "dispatched"),
    [
        ("passed", True),
        ("failed", True),
        ("pending", False),
        ("schema error", False),
        ("missing result", False),
        ("skipped", True),
        ("never requested", False),
    ],
)
def test_phase_start_saves_running_and_withdraws_old_ci_request(
    repo, field, gate, dispatched
):
    options = {
        "passed": {"ci_parity_spawn": _scripted_ci_spawn("passed")},
        "failed": {"ci_parity_spawn": _scripted_ci_spawn("failed")},
        "schema error": {"ci_parity_spawn": lambda _: "invalid worker report"},
        "skipped": {"skip_ci_parity": True},
        "never requested": {"autonomous": False},
    }
    opts, result = _app_check_run(repo, field, **options.get(gate, {}))
    if gate == "missing result":
        for _ in range(3):
            result = _resume(opts)
        assert result.status == "blocked"
    elif gate == "never requested":
        result = _resume(opts)
    if result.next_action == "run_app_check":
        _record(opts)
    old = _saved(opts)
    had_request = gate not in {"skipped", "never requested"}
    assert (old["ci_parity_request"] is not None) == had_request
    assert old["ci_parity_dispatched"] is dispatched
    added = _plan_with_phases(2).partition("- [ ] task 1")[2]
    _edit_plan(opts, "- [ ] task 1", "- [ ] task 1" + added)
    _wire_normal_phase(opts.spawn, "2")
    spawn = opts.spawn

    def observe_phase(request):
        if request.role == "implementer":
            saved = _saved(opts)
            assert (saved["status"], saved["blocker"]) == ("running", None)
            assert not conductor.app_check_passed(saved)
            assert "ci_parity_skipped" not in saved
            assert saved.get("ci_parity_request") is None
            assert saved["ci_parity_request_written_at"] is None
            assert saved["ci_parity_result"] is None
            assert not saved["ci_parity_dispatched"]
            assert "ci_parity_skipped" not in saved
            assert saved["ci_parity_missing_resume_count"] == 0
            if field and had_request:
                assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
        return spawn(request)

    autonomous = gate != "never requested"
    result = _resume(opts, spawn=observe_phase, autonomous=autonomous, ci_cmd="echo ci")
    if autonomous:
        assert result.status == "awaiting_ci_parity"
        assert (
            result.request["head_sha"]
            == result.state["completed_phases"][-1]["commit_sha"]
        )
        if had_request:
            assert result.request["head_sha"] != old["ci_parity_request"]["head_sha"]
            assert (
                result.request["request_written_at_unix"]
                != old["ci_parity_request_written_at"]
            )
    else:
        assert result.status == "awaiting_user"
        terminal = _resume(opts)
        if field:
            assert terminal.next_action == "run_app_check"
        else:
            assert terminal.status == "complete"


def _pass_ci_after_head_moves(repo):
    ci_pass = _scripted_ci_spawn("passed")

    def move_head(request):
        _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
        return ci_pass(request)

    return move_head


def test_ci_result_for_a_head_that_moved_cannot_offer_the_app_check(repo):
    opts, stopped = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_pass_ci_after_head_moves(repo)
    )
    assert stopped.status == "blocked"
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    assert _resume(opts).status == "awaiting_ci_parity"


def test_user_can_disable_an_open_app_check(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    _edit_plan(opts, "**App Check:** required", "**App Check:** none")
    assert _resume(opts).status == "complete"
    assert "app_check" not in _saved(opts)
    with pytest.raises(ValueError, match="no longer owns"):
        conductor.finish_app_check(opts, attempt, "passed")


def test_unreviewed_edit_cannot_disable_an_open_app_check(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    before = _saved(opts)
    opts.plan_path.write_text(opts.plan_path.read_text().replace("required", "none"))
    assert _resume(opts).status == "preflight_fail"
    assert _saved(opts) == before


def test_direct_preflight_cannot_auto_review_an_edit_disabling_app_check(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    edited = opts.plan_path.read_text().replace("required", "none")
    opts.plan_path.write_text(edited)
    result = conductor.run_preflight(replace(opts, resume=True))
    assert result is not None
    assert (result.status, result.summary) == ("preflight_fail", "stale review marker")
    assert opts.plan_path.read_text() == edited


@pytest.fixture
def app_check_commands(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    skill_dir = Path(conductor.__file__).parent
    protocol = (skill_dir / "references/app-check.md").read_text()
    start, finish = re.findall(r"```bash\n(.*?)```", protocol, re.DOTALL)
    offer = held.state["app_check"]["attempt_id"]
    start = start.replace("'<attempt_id from the handback>'", shlex.quote(offer))

    def run(command, *, check=True):
        env = os.environ.copy()
        env.pop("PYTHONSAFEPATH", None)
        env.pop("APP_CHECK_ID", None)
        env.pop("PLAN_PATH", None)
        env["SKILL_DIR"] = str(skill_dir)
        command = command.replace("'<plan path>'", shlex.quote(str(opts.plan_path)))
        completed = subprocess.run(
            ["bash", "-ec", command],
            cwd=repo,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        if check:
            assert completed.returncode == 0, completed.stderr
            return completed.stdout.strip()
        return completed

    return opts, offer, run, start, finish


def test_superseded_app_check_writes_only_its_own_result(repo, app_check_commands):
    opts, _, run, start, finish = app_check_commands
    id_slot = "'<ID printed by the start command>'"
    first, _, first_path = run(start).splitlines()
    held = _resume(opts)
    second, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    second_path = conductor.app_check_result_path(repo, second)
    second_path.write_text(
        json.dumps({"outcome": "failed", "reason": "current problem"})
    )
    Path(first_path).write_text(json.dumps({"outcome": "passed"}))
    assert run(finish.replace(id_slot, shlex.quote(first)), check=False).returncode != 0
    run(finish.replace(id_slot, shlex.quote(second)))
    assert _saved(opts)["app_check"]["result"] == "failed: current problem"
    assert Path(first_path).exists()


def test_documented_app_check_commands_preserve_problem_text(repo, app_check_commands):
    opts, offer, run, start, finish = app_check_commands
    reason = "a filename with 'quotes', `printf expanded`, $(printf expanded)\nAPP_CHECK_RESULT\nand a newline"
    attempt, head, path = run(start).splitlines()
    assert Path(path) == conductor.app_check_result_path(repo, attempt)
    assert _saved(opts)["app_check"]["head_sha"] == head
    assert attempt == _saved(opts)["app_check"]["attempt_id"]
    assert attempt != offer
    conductor.app_check_result_path(repo, attempt).write_text(
        json.dumps({"outcome": "failed", "reason": reason})
    )
    output = run(
        finish.replace("'<ID printed by the start command>'", shlex.quote(attempt))
    )
    assert f"failed: {reason}" in output
    assert "Run: /conduct --resume" in output
    assert _saved(opts)["app_check"]["result"] == f"failed: {reason}"
    assert (repo / ".conduct/app-check/.gitignore").read_text() == "*\n"
    _git(["check-ignore", "-q", ".conduct/app-check/x"], repo)

    retry_offer = _resume(opts).state["app_check"]["attempt_id"]
    retry_start = start.replace(shlex.quote(offer), shlex.quote(retry_offer))
    attempt, _, path = run(retry_start).splitlines()
    Path(path).write_text(json.dumps({"outcome": "passed"}))
    output = run(
        finish.replace("'<ID printed by the start command>'", shlex.quote(attempt))
    )
    assert _saved(opts)["status"] == "complete"
    assert output and "Next:" not in output


@pytest.mark.parametrize("operation", ["start", "finish"])
def test_documented_app_check_commands_ignore_checkout_module(
    repo, app_check_commands, operation
):
    opts, offer, run, start, finish = app_check_commands
    (repo / "uuid.py").write_text("raise RuntimeError('imported the checkout decoy')\n")
    if operation == "start":
        run(start)
        assert _saved(opts)["app_check"]["started"] is True
    else:
        attempt, _ = conductor.start_app_check(opts, offer)
        conductor.app_check_result_path(repo, attempt).write_text(
            json.dumps({"outcome": "failed", "reason": "the page is blank"})
        )
        run(finish.replace("'<ID printed by the start command>'", shlex.quote(attempt)))
        assert _saved(opts)["app_check"]["result"] == "failed: the page is blank"


def test_app_check_handoffs_cover_fresh_conduct_and_fan_out():
    skill_dir = Path(conductor.__file__).parent
    fallbacks = (skill_dir / "SKILL.md").read_text().partition("## Fallbacks")[2]
    zero_phases = next(
        line for line in fallbacks.splitlines() if "zero unfinished" in line
    )
    assert "fresh run or `--resume`" in zero_phases
    assert 'next_action = "run_app_check"' in zero_phases
    fan_out = (skill_dir.parent / "fan-out" / "SKILL.md").read_text()
    assert "`**App Check:** required`" in fan_out
    assert "The required app check was not run and is still to do." in fan_out


@pytest.mark.parametrize(
    "form",
    [
        "**App Check:** {}",
        "- **App Check:** {}",
        "| **App Check:** | {} |",
        "| App Check | : {} |",
        "| App Check | {} |",
    ],
)
@pytest.mark.parametrize(
    "wrapper",
    ["{}", "<!--\n{}\n-->", "```text\n{}\n```", "- ```\n  {}\n  ```", "    {}"],
)
@pytest.mark.parametrize("other", ["required", "none", "", "unknown"])
def test_app_check_header_field_matrix(form, wrapper, other, capsys):
    header = f"**App Check:** {other}\n" + wrapper.format(form.format("required"))
    assert conductor.parse_app_check(header) == "required"
    warning = capsys.readouterr().err
    assert bool(warning) == (other != "required")
    if warning:
        required_line = 2 if "\n" not in wrapper else 3
        assert f"line 1: {other!r}" in warning
        assert f"line {required_line}: 'required'" in warning


def test_inline_comment_opener_does_not_hide_required_field():
    assert conductor.parse_app_check("Explain `<!--`.\n**App Check:** required") == (
        "required"
    )


@pytest.mark.parametrize(
    "gate",
    [
        "none",
        "outstanding",
        "failed",
        "schema error",
        "three misses",
        "no entrypoint",
        "wrong head",
        "missing head",
        "current pass",
        "old pass",
        "skipped",
    ],
)
@pytest.mark.parametrize("check", ["absent", "open", "passed", "turned off"])
@pytest.mark.parametrize("route", ["resume", "run", "skip", "cap"])
def test_required_app_check_ci_resume_matrix(repo, monkeypatch, gate, check, route):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    if gate != "no entrypoint":
        monkeypatch.setattr(
            conductor,
            "detect_ci_entrypoint",
            lambda *args, **kwargs: ("just", "just ci"),
        )
    if gate == "skipped":
        result = _resume(opts, skip_ci_parity=True)
        assert _saved(opts)["ci_parity_skipped"] is True
        assert result.next_action == "run_app_check"
    elif gate != "none":
        if gate == "no entrypoint":
            monkeypatch.setattr(
                conductor, "detect_ci_entrypoint", lambda *a, **kw: None
            )
        spawn = {
            "failed": _scripted_ci_spawn("failed"),
            "schema error": lambda _: "bad report",
            "current pass": _scripted_ci_spawn("passed"),
            "old pass": _scripted_ci_spawn("passed"),
        }.get(gate)
        result = _resume(
            opts,
            run_ci_parity=True,
            ci_parity_spawn=spawn,
            ci_cmd=None if gate == "no entrypoint" else "echo ci",
        )
        if gate in {"wrong head", "missing head"}:
            req = result.request
            report = _ci_parity_report(
                req["plan_id"],
                req["request_written_at_unix"],
                "passed",
                **({"head_sha": "wrong"} if gate == "wrong head" else {}),
            )
            conductor._write_ci_parity_result(
                conductor._ci_parity_result_path(opts, req["plan_id"]), report
            )
            result = _resume(opts)
            assert "head_sha" in result.summary
        if gate == "three misses":
            for _ in range(3):
                result = _resume(opts)
        assert (
            result.status
            == {
                "outstanding": "awaiting_ci_parity",
                "wrong head": "awaiting_ci_parity",
                "missing head": "awaiting_ci_parity",
                "failed": "ci_failed",
                "schema error": "schema_error",
                "three misses": "blocked",
                "no entrypoint": "blocked",
                "current pass": "awaiting_user",
                "old pass": "awaiting_user",
            }[gate]
        )
        if gate == "old pass":
            _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)

    state = _saved(opts)
    head = _git(["rev-parse", "HEAD"], repo).stdout.strip()
    if check == "absent":
        state.pop("app_check", None)
    elif check == "passed":
        state["app_check"].update(result="passed", head_sha=head)
    conductor._persist_state(opts, state)
    if check == "turned off":
        _edit_plan(opts, "**App Check:** required", "**App Check:** none")

    options = {
        "run": {"run_ci_parity": True},
        "skip": {"skip_ci_parity": True},
        "resume": {},
        "cap": {"max_phases": 1},
    }[route]
    resumed = _resume(opts, **options)
    saved = _saved(opts)
    if route == "cap":
        if gate in {"outstanding", "wrong head", "missing head"}:
            assert resumed.status == "awaiting_ci_parity"
        elif check in {"absent", "open"} and gate in {"current pass", "skipped"}:
            assert resumed.next_action == "run_app_check"
        else:
            assert saved["blocker"] == "max_phases ceiling hit (1)"
        if state.get("ci_parity_owed"):
            assert saved["ci_parity_owed"] == state["ci_parity_owed"]
        return
    if check == "turned off" and (route == "skip" or not state.get("ci_parity_owed")):
        assert resumed.status == (
            "awaiting_ci_parity" if route == "run" else "complete"
        )
        assert "ci_parity_owed" not in saved
        return
    retry = route != "skip" and (
        (gate not in {"none", "current pass", "skipped"})
        or (route == "run" and gate != "current pass")
    )
    if retry:
        assert resumed.status == (
            "blocked" if gate == "no entrypoint" else "awaiting_ci_parity"
        )
        assert saved["ci_parity_owed"] == {
            "ci_cmd": None
            if gate in {"none", "skipped", "no entrypoint"}
            else "echo ci"
        }
        assert not saved.get("ci_parity_skipped")
        if gate == "outstanding":
            assert resumed.request == state["ci_parity_request"]
    else:
        assert "ci_parity_owed" not in saved
        assert resumed.status == ("complete" if check == "passed" else "awaiting_user")
        assert resumed.next_action == (None if check == "passed" else "run_app_check")
        assert bool(saved.get("ci_parity_skipped")) == (
            route == "skip" or gate == "skipped"
        )


def test_app_check_protocol_binds_the_observation_and_uses_json_file():
    protocol = (Path(conductor.__file__).parent / "references/app-check.md").read_text()
    assert protocol.count("git rev-parse HEAD") == 2
    assert protocol.count("git status --porcelain") == 2
    assert "could not run: HEAD changed" in protocol
    assert "Do not switch commits" in protocol
    assert "file-write tool" in protocol
    assert "result-<attempt_id>.json" in protocol
    assert "APP_CHECK_RESULT" not in protocol
    assert "mkdir -p .conduct/app-check" not in protocol
    assert protocol.count("${SKILL_DIR:?") == 2


@pytest.mark.parametrize("resume", [False, True])
def test_awaiting_ci_skip_requires_reviewed_app_check_edit(repo, resume):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    before = _saved(opts)
    opts.plan_path.write_text(opts.plan_path.read_text().replace("required", "none"))
    result = conduct(replace(opts, resume=resume, skip_ci_parity=True))
    assert (result.status, result.summary) == ("preflight_fail", "stale review marker")
    assert _saved(opts) == before
    write_marker(opts.plan_path)
    assert _resume(opts, skip_ci_parity=True).status == "complete"


@pytest.mark.parametrize("resume", [False, True])
@pytest.mark.parametrize("field", ["", "**App Check:** required"])
def test_awaiting_ci_skip_refreshes_ordinary_plan_edits_only_on_resume(
    repo, field, resume
):
    opts, waiting = _app_check_run(repo, field)
    assert waiting.status == "awaiting_ci_parity"
    opts.plan_path.write_text(
        opts.plan_path.read_text().replace("# Scratch", "# Revised")
    )
    assert marker_is_stale(opts.plan_path) is True
    result = conduct(replace(opts, resume=resume, skip_ci_parity=True))
    if resume:
        assert result.status == ("awaiting_user" if field else "complete")
        assert result.next_action == ("run_app_check" if field else None)
        assert marker_is_stale(opts.plan_path) is False
    else:
        assert result.status == ("preflight_fail" if field else "complete")
        assert marker_is_stale(opts.plan_path) is True


@pytest.mark.parametrize(
    "edit",
    [
        "none",
        "below marker",
        "lifecycle values",
        "finished phase scope",
        "field removed",
        "marker removed",
        "marker stale",
        "plan deleted",
        "not UTF-8",
        "signed contract edit",
    ],
)
@pytest.mark.parametrize("outcome", ["passed", "failed", "could not run"])
def test_app_check_pass_requires_the_offered_reviewed_plan(repo, edit, outcome):
    header = "**Status**: active\n**Completed**: -\n**App Check:** required"
    opts, held = _app_check_run(repo, header, skip_ci_parity=True)
    attempt, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    plan = opts.plan_path
    original = plan.read_text()
    if edit == "below marker":
        plan.write_text(original + "\n## Progress\n\nA note after the check started.\n")
    elif edit == "lifecycle values":
        plan.write_text(
            original.replace("**Status**: active", "**Status**: done").replace(
                "**Completed**: -", "**Completed**: 2026-12-31"
            )
        )
    elif edit == "finished phase scope":
        plan.write_text(original.replace("- [ ] task 1", "- [ ] task 1 and more work"))
    elif edit == "field removed":
        plan.write_text(original.replace("**App Check:** required\n", ""))
    elif edit == "marker removed":
        plan.write_text(original.partition("<!-- reviewed:")[0])
        assert compute_plan_hash(plan) == held.state["plan_content_hash"]
    elif edit == "marker stale":
        plan.write_text(original.replace(held.state["plan_content_hash"], "0" * 40))
    elif edit == "plan deleted":
        plan.unlink()
    elif edit == "not UTF-8":
        plan.write_bytes(original.encode("utf-8") + b"\xff")
    elif edit == "signed contract edit":
        _edit_plan(opts, "- [ ] task 1", "- [ ] task 1 and more work")

    if outcome != "passed":
        result = conductor.finish_app_check(opts, attempt, outcome, "app problem")
        assert result.status == "awaiting_user"
        assert _saved(opts)["app_check"]["result"] == f"{outcome}: app problem"
    elif edit in {"none", "below marker", "lifecycle values"}:
        assert conductor.finish_app_check(opts, attempt, outcome).status == "complete"
    else:
        before = _state_path(opts).read_bytes()
        with pytest.raises(
            ValueError,
            match=r"^plan changed since the app check was offered; use --resume$",
        ):
            conductor.finish_app_check(opts, attempt, outcome)
        assert _state_path(opts).read_bytes() == before
        if edit == "field removed":
            resumed = _resume(opts)
            assert (resumed.status, resumed.summary) == (
                "preflight_fail",
                "stale review marker",
            )
            assert _state_path(opts).read_bytes() == before
            return
        if edit in {"marker removed", "plan deleted", "not UTF-8"}:
            plan.write_text(original)
        resumed = _resume(opts)
        assert resumed.next_action == "run_app_check"
        assert resumed.state["app_check"]["attempt_id"] != attempt
        _record(opts)
        assert _saved(opts)["status"] == "complete"


@pytest.mark.parametrize("resume", [False, True])
def test_awaiting_ci_skip_offers_app_check_with_the_masked_plan_hash(repo, resume):
    header = "**Status**: active\n**Completed**: -\n**App Check:** required"
    opts, waiting = _app_check_run(repo, header)
    assert waiting.status == "awaiting_ci_parity"
    plan = opts.plan_path
    masked = compute_plan_hash(plan)
    unmasked = compute_unmasked_plan_hash(plan)
    assert masked != unmasked
    state = _saved(opts)
    state["plan_content_hash"] = unmasked
    conductor._persist_state(opts, state)
    plan.write_text(plan.read_text().replace(masked, unmasked))
    if resume:
        _edit_plan(opts, "# Scratch", "# Revised")
        masked = compute_plan_hash(plan)

    held = conduct(replace(opts, resume=resume, skip_ci_parity=True))
    assert held.next_action == "run_app_check"
    assert _saved(opts)["plan_content_hash"] == masked
    _record(opts)
    assert _saved(opts)["status"] == "complete"


def test_app_check_pass_refuses_a_phase_reopened_below_the_marker(repo):
    body = _plan_with_phases(2).replace(
        "# Scratch", "# Scratch\n**App Check:** required"
    )
    plan = _plan_with_progress(
        repo, ["- [ ] Phase 1: Phase 1", "- [x] Phase 2: Phase 2"], body
    )
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=spawner,
        test_runner=StubTestRunner(queue=[_passing()]),
        autonomous=True,
        skip_ci_parity=True,
    )
    held = conduct(opts)
    assert held.next_action == "run_app_check"
    attempt, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    before = _state_path(opts).read_bytes()
    plan.write_text(plan.read_text().replace("- [x] Phase 2:", "- [ ] Phase 2:"))
    with pytest.raises(
        ValueError, match=r"^plan phases changed or are unfinished; use --resume$"
    ):
        conductor.finish_app_check(opts, attempt, "passed")
    assert _state_path(opts).read_bytes() == before


@pytest.mark.parametrize("plan_edit", ["add phase", "rename phase"])
@pytest.mark.parametrize("outcome", ["passed", "failed", "could not run"])
def test_app_check_pass_refuses_signed_phase_edits(repo, plan_edit, outcome):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    if plan_edit == "add phase":
        first = "- [ ] task 1"
        _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    else:
        _edit_plan(opts, "Phase 1", "Phase One")
    assert marker_is_stale(opts.plan_path) is False

    if outcome != "passed":
        result = conductor.finish_app_check(opts, attempt, outcome, "app problem")
        assert result.status == "awaiting_user"
        assert _saved(opts)["app_check"]["result"] == f"{outcome}: app problem"
        return

    before = _state_path(opts).read_bytes()
    with pytest.raises(
        ValueError,
        match=r"^plan changed since the app check was offered; use --resume$",
    ):
        conductor.finish_app_check(opts, attempt, outcome)
    assert _state_path(opts).read_bytes() == before
    if plan_edit == "add phase":
        _wire_normal_phase(opts.spawn, "2")
        resumed = _resume(opts, autonomous=True, skip_ci_parity=True)
        assert len(resumed.state["completed_phases"]) == 2
        assert resumed.next_action == "run_app_check"


@pytest.mark.parametrize("saved_pass", [False, True])
def test_ci_acceptance_offers_only_the_accepted_head(repo, monkeypatch, saved_pass):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    request = waiting.request
    conductor._write_ci_parity_result(
        conductor._ci_parity_result_path(opts, request["plan_id"]),
        _ci_parity_report(
            request["plan_id"],
            request["request_written_at_unix"],
            "passed",
            command_run="echo ci",
            head_sha=request["head_sha"],
        ),
    )
    if saved_pass:
        assert _resume(opts).next_action == "run_app_check"
    read_head = conductor._head_sha
    moved = False

    def move_after_comparison(root):
        nonlocal moved
        sha = read_head(root)
        if not moved:
            moved = True
            _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
        return sha

    monkeypatch.setattr(conductor, "_head_sha", move_after_comparison)
    held = _resume(opts)
    assert moved
    assert held.next_action == "run_app_check"
    assert held.state["app_check"]["head_sha"] == request["head_sha"]
    with pytest.raises(ValueError, match="HEAD changed"):
        conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    assert _resume(opts).status == "awaiting_ci_parity"


def test_recorder_preserves_checked_head_if_it_moves_during_save(repo, monkeypatch):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, checked_head = conductor.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    persist = conductor._persist_state

    def move_head_before_saving(options, state):
        _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
        persist(options, state)

    with monkeypatch.context() as context:
        context.setattr(conductor, "_persist_state", move_head_before_saving)
        assert conductor.finish_app_check(opts, attempt, "passed").status == "complete"

    assert _saved(opts)["app_check"]["head_sha"] == checked_head
    reopened = _resume(opts)
    assert reopened.next_action == "run_app_check"
    assert reopened.state["app_check"]["head_sha"] != checked_head


@pytest.mark.parametrize(
    "dangerous_path",
    [
        ".conduct",
        ".conduct/app-check",
        ".conduct/app-check/.gitignore",
        ".conduct/app-check/result-00000000000000000000000000000000.json",
    ],
)
def test_start_app_check_refuses_symlink_evidence_paths(
    repo, dangerous_path, monkeypatch
):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt_id = "00000000000000000000000000000000"
    monkeypatch.setattr(
        conductor, "uuid4", lambda: type("ID", (), {"hex": attempt_id})()
    )
    path = repo / dangerous_path
    target = repo / "symlink-target"
    if path.is_dir():
        path.rename(target)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.name == ".gitignore" or path.name.startswith("result-"):
            target.write_text("keep\n")
        else:
            target.mkdir()
    path.symlink_to(target, target_is_directory=target.is_dir())
    with pytest.raises(conductor.UnsafeConductPathError):
        conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    assert path.is_symlink()
    if target.is_file():
        assert target.read_text() == "keep\n"


def test_start_app_check_keeps_existing_ignore_rule(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    with (repo / ".git/info/exclude").open("a") as exclude:
        exclude.write("\n/.conduct/app-check/\n")
    conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    evidence = repo / ".conduct/app-check"
    assert evidence.is_dir()
    assert not (evidence / ".gitignore").exists()


@pytest.mark.parametrize("gate", ["schema error", "three misses"])
def test_legacy_complete_without_a_valid_ci_result_is_still_owed(repo, gate):
    opts, result = _app_check_run(
        repo,
        "**App Check:** none",
        **(
            {"ci_parity_spawn": lambda _: "bad report"}
            if gate == "schema error"
            else {}
        ),
    )
    if gate == "three misses":
        for _ in range(3):
            result = _resume(opts)
    assert result.status == ("schema_error" if gate == "schema error" else "blocked")
    # Older versions ended the run on a plain resume here, without CI.
    conductor._persist_state(opts, _saved(opts) | {"status": "complete"})
    assert "ci_parity_skipped" not in _saved(opts)
    _edit_plan(opts, "**App Check:** none", "**App Check:** required")
    assert _resume(opts).status == "awaiting_ci_parity"
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}


def test_legacy_ci_debt_survives_skip_requested_before_unfinished_phase(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    state = _saved(opts)
    del state["app_check"]
    conductor._persist_state(opts, state)
    first = "- [ ] task 1"
    _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    _wire_normal_phase(opts.spawn, "2")

    phase = _resume(opts, skip_ci_parity=True)
    assert phase.status == "awaiting_user"
    assert len(phase.state["completed_phases"]) == 2
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    assert _resume(opts).status == "awaiting_ci_parity"


@pytest.mark.parametrize("gate", ["passed", "skipped"])
def test_phase_ceiling_precedes_handback_of_a_saved_app_pass(repo, gate):
    options = (
        {"ci_parity_spawn": _scripted_ci_spawn("passed")}
        if gate == "passed"
        else {"skip_ci_parity": True}
    )
    opts, held = _app_check_run(repo, "**App Check:** required", **options)
    assert held.next_action == "run_app_check"
    _record(opts)
    capped = _resume(opts, max_phases=1)
    assert capped.status == "blocked"
    assert capped.state["blocker"] == "max_phases ceiling hit (1)"
    assert conductor.app_check_passed(capped.state)
    assert _resume(opts).status == "complete"


def test_passed_app_check_has_durable_debt_before_entrypoint_detection(
    repo, monkeypatch
):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    _record(opts)

    def no_entrypoint(*args, **kwargs):
        state = _saved(opts)
        assert state["status"] != "complete"
        assert state["app_check"]["result"] == "passed"
        assert state["ci_parity_owed"] == {"ci_cmd": None}
        assert conductor.app_check_passed(state)

    monkeypatch.setattr(conductor, "detect_ci_entrypoint", no_entrypoint)
    assert _resume(opts, run_ci_parity=True).status == "blocked"
    assert _resume(opts).status == "blocked"
    assert _resume(opts, skip_ci_parity=True).status == "complete"


@pytest.mark.parametrize(
    ("outcome", "reason", "stored"),
    [
        ("passed", None, "passed"),
        ("failed", "blank page", "failed: blank page"),
        ("could not run", "HEAD changed", "could not run: HEAD changed"),
        ("passed", "", None),
        ("passed", "unexpected reason", None),
        ("failed", None, None),
        ("failed", "   ", None),
        ("could not run", None, None),
        ("could not run", "", None),
        ("pending", "wrong outcome", None),
    ],
)
def test_app_check_recorder_outcomes_and_terminal_handback(
    repo, outcome, reason, stored
):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    state = _saved(opts)
    state["completed_phases"][0]["reviewer_findings"] = [
        {"category": "Logic", "severity": "Minor"}
    ]
    conductor._persist_state(opts, state)
    attempt, _ = conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    with pytest.raises(TypeError):
        conductor.finish_app_check(opts, attempt)
    before = _saved(opts)
    if stored is None:
        with pytest.raises(ValueError):
            conductor.finish_app_check(opts, attempt, outcome, reason)
        assert _saved(opts) == before
        return
    result = conductor.finish_app_check(opts, attempt, outcome, reason)
    record = _saved(opts)["app_check"]
    assert record["result"] == stored
    assert "attempt_id" not in record and "started" not in record
    if outcome == "passed":
        assert result.status == "complete"
        assert "| Phase | commit_sha | Count | Findings |" in result.summary
        assert "Logic (Minor)" in result.summary
        assert result.next_command.startswith("Next: run /update-docs")
    else:
        assert result.status == "awaiting_user"
        assert "--resume" in result.next_command
        assert stored in result.summary


def test_plan_edit_during_health_check_cannot_disable_app_check(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    before = _state_path(opts).read_bytes()

    def edit():
        opts.plan_path.write_text(
            opts.plan_path.read_text().replace("required", "none")
        )

    result = _resume(opts, lint_check=edit)
    assert (result.status, result.summary) == (
        "preflight_fail",
        "plan changed during preflight",
    )
    assert _state_path(opts).read_bytes() == before


def test_ci_debt_survives_disabling_app_check_after_detection_fails(repo, monkeypatch):
    monkeypatch.setattr(conductor, "detect_ci_entrypoint", lambda *a, **kw: None)
    opts, blocked = _app_check_run(repo, "**App Check:** required", ci_cmd=None)
    assert blocked.status == "blocked"
    _edit_plan(opts, "**App Check:** required", "**App Check:** none")
    assert _resume(opts).status == "blocked"
    assert _resume(opts, skip_ci_parity=True).status == "complete"


def test_required_app_check_explicit_skip_precedes_cap(repo):
    opts, failed = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_ci_spawn("failed")
    )
    assert failed.status == "ci_failed"
    assert (
        _resume(opts, skip_ci_parity=True, max_phases=1).next_action == "run_app_check"
    )


def test_app_check_ordered_quote_and_task_prefixes():
    assert (
        conductor.parse_app_check("> 1) - [x] ### **App Check:** required")
        == "required"
    )


def test_app_check_existing_unusable_ignore_file_is_preserved(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    ignore = repo / ".conduct/app-check/.gitignore"
    ignore.parent.mkdir()
    ignore.write_text("*.log\n")
    with pytest.raises(ValueError, match=r"\.gitignore"):
        conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    assert ignore.read_text() == "*.log\n"


def test_app_check_report_rejects_wrong_observed_head(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    request = waiting.request
    text = _ci_parity_report(
        request["plan_id"],
        request["request_written_at_unix"],
        "passed",
        command_run="echo ci",
    )
    text = text.replace('"status":', '"head_sha": "wrong", "status":')
    conductor._write_ci_parity_result(
        conductor._ci_parity_result_path(opts, request["plan_id"]), text
    )
    resumed = _resume(opts)
    assert resumed.status == "awaiting_ci_parity"
    assert "head_sha mismatch" in resumed.summary
    assert resumed.request == request


def test_legacy_fresh_ci_skip_accepts_ordinary_stale_plan(repo):
    opts, waiting = _app_check_run(repo, "")
    assert waiting.status == "awaiting_ci_parity"
    opts.plan_path.write_text(
        opts.plan_path.read_text().replace("# Scratch", "# Revised")
    )
    assert conduct(replace(opts, skip_ci_parity=True)).status == "complete"


def test_ci_debt_is_durable_at_each_phase_save(repo, monkeypatch, tmp_path_factory):
    original = conductor._persist_state
    phase_saves = []
    stop_after = None

    class Interrupted(BaseException):
        pass

    def save(opts, state):
        original(opts, state)
        if not state["ci_parity_request"]:
            saved = _saved(opts)
            assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
            phase_saves.append(saved["phase_index"])
            if len(phase_saves) == stop_after:
                raise Interrupted(opts)

    with monkeypatch.context() as patch:
        patch.setattr(conductor, "_persist_state", save)
        _, waiting = _app_check_run(repo, "**App Check:** required")
        assert waiting.status == "awaiting_ci_parity"
    save_count = len(phase_saves)
    assert save_count > 1

    for stop_after in range(1, save_count + 1):
        phase_saves.clear()
        interrupted_repo = _init_repo(tmp_path_factory.mktemp("ci-interrupted"))
        with monkeypatch.context() as patch:
            patch.setattr(conductor, "_persist_state", save)
            with pytest.raises(Interrupted) as interrupted:
                _app_check_run(interrupted_repo, "**App Check:** required")
        opts = interrupted.value.args[0]
        saved = _saved(opts)
        assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
        if saved["completed_phases"]:
            assert _resume(opts).status == "awaiting_ci_parity"


@pytest.mark.parametrize("moves", [False, True])
def test_ci_runner_samples_head_around_command(repo, monkeypatch, moves):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    observed = _git(["rev-parse", "HEAD"], repo).stdout.strip()

    def run(ci_cmd, *, timeout, cwd):
        assert ci_cmd == "echo ci" and cwd == repo
        if moves:
            _git(["commit", "--allow-empty", "-qm", "CI moved HEAD"], repo)
        return _passing()

    monkeypatch.setattr(conductor, "run_tests", run)
    if moves:
        with pytest.raises(ValueError, match="HEAD changed during CI parity"):
            conductor.run_ci_parity(waiting.request)
        assert not conductor._ci_parity_result_path(
            opts, waiting.request["plan_id"]
        ).exists()
    else:
        path = conductor.run_ci_parity(waiting.request)
        assert (
            conductor._parse_ci_parity_report(path.read_text())["head_sha"] == observed
        )
        assert _resume(opts).next_action == "run_app_check"


def test_a_skip_before_an_added_phase_keeps_the_phase_cap_without_the_field(repo):
    opts, done = _app_check_run(repo, "", skip_ci_parity=True)
    assert done.status == "complete"
    first = "- [ ] task 1"
    _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    _wire_normal_phase(opts.spawn, "2")
    assert _resume(opts).status == "awaiting_user"
    assert "ci_parity_skipped" not in _saved(opts)
    capped = _resume(opts, run_ci_parity=True, ci_cmd="echo ci", max_phases=1)
    assert capped.state["blocker"] == "max_phases ceiling hit (1)"
    assert _resume(opts).status == "complete"
    assert (
        _resume(opts, run_ci_parity=True, ci_cmd="echo ci").status
        == "awaiting_ci_parity"
    )


def test_app_check_malformed_field_warns_but_prose_does_not(capsys):
    assert (
        conductor.parse_app_check("The App Check is optional.\nApp Check: required")
        == "required"
    )
    warning = capsys.readouterr().err
    assert "line 2" in warning and "line 1" not in warning


def test_restored_stash_is_saved_before_health_check_refuses(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    (repo / "README.md").write_text("paused tree\n")
    assert conductor.pause_phase(opts).status == "paused"
    paused = _saved(opts)

    def refuse():
        assert (repo / "README.md").read_text() == "paused tree\n"
        assert _saved(opts) == paused | {"paused_stash_rev": ""}
        return "lint failure"

    assert _resume(opts, lint_check=refuse, autonomous=True).status == "preflight_fail"
    assert _git(["stash", "list"], repo).stdout == ""
    assert _resume(opts).next_action == "run_app_check"


@pytest.mark.parametrize("head", [{}, {"head_sha": "wrong"}], ids=["missing", "wrong"])
def test_ci_injected_head_mismatch_keeps_debt(repo, head):
    def spawn(req):
        return _ci_parity_report(
            req.plan_id, req.request_written_at_unix, "passed", **head
        )

    opts, result = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=spawn
    )
    assert result.status == "awaiting_ci_parity"
    assert result.next_action == "dispatch_ci_parity"
    assert "head_sha" in result.summary
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}


def test_ci_dispatch_clears_pending_app_check_blocker(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    assert _saved(opts)["blocker"] == "app check pending"

    waiting = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert waiting.next_action == "dispatch_ci_parity"
    saved = _saved(opts)
    assert saved["status"] == "awaiting_ci_parity"
    assert saved["blocker"] is None


def test_ci_redispatch_after_head_mismatch_clears_schema_error_blocker(repo):
    opts, failed = _app_check_run(repo, "", ci_parity_spawn=lambda _: "invalid report")
    assert failed.status == "schema_error"
    assert _saved(opts)["blocker"].startswith("ci-parity worker schema error:")

    waiting = _resume(
        opts,
        run_ci_parity=True,
        ci_cmd="echo ci",
        ci_parity_spawn=_scripted_ci_spawn(head_sha="wrong"),
    )
    assert "head_sha mismatch" in waiting.summary
    saved = _saved(opts)
    assert saved["status"] == "awaiting_ci_parity"
    assert saved["blocker"] is None


def test_ci_missing_report_clears_blocker_left_by_old_dispatch(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    conductor._persist_state(opts, _saved(opts) | {"blocker": "app check pending"})

    assert "file absent" in _resume(opts).summary
    saved = _saved(opts)
    assert saved["status"] == "awaiting_ci_parity"
    assert saved["blocker"] is None


def test_new_ci_debt_supersedes_previous_skip_before_dispatch(repo, monkeypatch):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    original = conductor._persist_state

    class Interrupted(BaseException):
        pass

    def stop_on_first_debt(options, state):
        original(options, state)
        if state.get("ci_parity_owed"):
            raise Interrupted

    with monkeypatch.context() as patch:
        patch.setattr(conductor, "_persist_state", stop_on_first_debt)
        with pytest.raises(Interrupted):
            _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert "ci_parity_skipped" not in _saved(opts)
    assert _resume(opts).request["ci_cmd"] == "echo ci"


def test_saved_autonomous_counts_only_after_an_added_phase_clears_the_skip(
    repo, monkeypatch
):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    first = "- [ ] task 1"
    _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    _wire_normal_phase(opts.spawn, "2")
    original = conductor._persist_state
    phase_states = []

    def record(options, state):
        original(options, state)
        phase_states.append(_saved(opts))

    with monkeypatch.context() as patch:
        patch.setattr(conductor, "_persist_state", record)
        assert _resume(opts, max_phases=1).status == "blocked"
        assert _saved(opts)["ci_parity_skipped"] is True
        assert _resume(opts).status == "awaiting_user"
    assert phase_states and all("ci_parity_owed" not in state for state in phase_states)
    assert "ci_parity_skipped" not in _saved(opts)
    assert _resume(opts, ci_cmd="echo ci").status == "awaiting_ci_parity"


def test_plan_deleted_before_marker_refresh_fails_preflight(repo, monkeypatch):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    opts.plan_path.write_text(
        opts.plan_path.read_text().replace("# Scratch", "# Revised")
    )
    original = conductor._unmasked_hash

    def remove_plan(text):
        opts.plan_path.unlink()
        return original(text)

    monkeypatch.setattr(conductor, "_unmasked_hash", remove_plan)
    result = _resume(opts)
    assert (result.status, result.summary) == (
        "preflight_fail",
        "plan changed during preflight",
    )


@pytest.mark.parametrize("timeout", [None, 17.0])
def test_ci_runner_has_no_default_time_limit(repo, monkeypatch, timeout):
    _, waiting = _app_check_run(repo, "**App Check:** required")
    observed = []

    def run(command, *, timeout, cwd):
        observed.append((command, timeout, cwd))
        return _passing()

    monkeypatch.setattr(conductor, "run_tests", run)
    options = {} if timeout is None else {"timeout": timeout}
    conductor.run_ci_parity(waiting.request, **options)
    assert observed == [("echo ci", timeout, repo)]


@pytest.mark.parametrize(
    "scenario", ["stable", "moves", "already moved", "missing skill", "skipped"]
)
def test_documented_ci_runner_command_loads_the_live_request(repo, scenario):
    command = (
        "git commit --allow-empty -qm 'CI moved HEAD'"
        if scenario == "moves"
        else """printf '%s\\n' 'command from live state: "$HOME"'; printenv PYTHONPATH"""
    )
    opts, waiting = _app_check_run(repo, "**App Check:** required", ci_cmd=command)
    assert waiting.status == "awaiting_ci_parity"
    if scenario == "already moved":
        _git(["commit", "--allow-empty", "-qm", "CI request is stale"], repo)
    if scenario == "skipped":
        assert _resume(opts, skip_ci_parity=True).next_action == "run_app_check"

    skill = Path(conductor.__file__).parent
    reference = (skill / "references/ci-parity.md").read_text()
    (block,) = re.findall(r"```bash\n(.*?)```", reference, re.DOTALL)
    block = block.replace("'<plan path>'", shlex.quote(str(opts.plan_path)))
    env = os.environ.copy()
    env.pop("SKILL_DIR", None)
    env["PYTHONPATH"] = str(repo / "caller-python-path")
    if scenario != "missing skill":
        env["SKILL_DIR"] = str(skill)
    result = subprocess.run(
        ["bash", "-ec", block],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    result_path = conductor._ci_parity_result_path(opts, waiting.request["plan_id"])
    if scenario != "stable":
        assert result.returncode != 0
        message = {
            "moves": "HEAD changed during CI parity",
            "already moved": "run conduct with --resume to request CI for the current commit",
            "missing skill": "SKILL_DIR",
            "skipped": "no pending CI parity request for this plan",
        }[scenario]
        assert message in result.stderr
        assert not result_path.exists()
        return
    assert result.returncode == 0, result.stderr
    assert Path(result.stdout.strip()) == result_path
    report = conductor._parse_ci_parity_report(result_path.read_text())
    assert report["command_run"] == command
    assert report["head_sha"] == waiting.request["head_sha"]
    assert 'command from live state: "$HOME"' in report["last_2000_bytes_of_output"]
    assert env["PYTHONPATH"] in report["last_2000_bytes_of_output"].splitlines()
    assert _resume(opts).next_action == "run_app_check"


@pytest.mark.parametrize("tracked", [True, False], ids=["tracked", "untracked"])
@pytest.mark.parametrize("edit", ["note", "objective", "unsigned off", "signed off"])
def test_resume_preflights_the_restored_plan(repo, tracked, edit):
    body = _plan_with_phases(2).replace(
        "# Scratch", "# Scratch\n\n**App Check:** required"
    )
    plan = _scratch_plan(repo, body)
    if tracked:
        _git(["add", "--", str(plan)], repo)
        _git(["commit", "-qm", "track plan"], repo)
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    _wire_normal_phase(spawner, "2")
    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=spawner,
        test_runner=StubTestRunner(queue=[_passing()]),
    )
    first = conduct(opts)
    assert [phase["label"] for phase in first.state["completed_phases"]] == ["1"]
    original = plan.read_text()
    if edit == "note":
        plan.write_text(original + "\n## Progress\n\nA note from before pausing.\n")
    elif edit == "objective":
        plan.write_text(original.replace("# Scratch", "# Revised objective"))
    else:
        plan.write_text(original.replace("required", "none"))
        if edit == "signed off":
            write_marker(plan)
    edited = plan.read_text()
    assert conductor.pause_phase(opts).status == "paused"
    paused = _saved(opts)

    resumed = _resume(opts)
    if edit == "unsigned off":
        assert (resumed.status, resumed.summary) == (
            "preflight_fail",
            "stale review marker",
        )
        assert plan.read_text() == edited
        assert _git(["stash", "list"], repo).stdout == ""
        assert _saved(opts) == paused | {"paused_stash_rev": ""}
        assert not (repo / "src/p2.py").exists()
        write_marker(plan)
        resumed = _resume(opts)
    assert resumed.status == "awaiting_user", resumed.summary
    assert [phase["label"] for phase in resumed.state["completed_phases"]] == ["1", "2"]
    assert (repo / "src/p2.py").exists()
    assert _git(["stash", "list"], repo).stdout == ""
    if edit == "objective":
        assert "# Revised objective" in plan.read_text()
        assert marker_is_stale(plan) is False
    elif edit != "unsigned off":
        assert plan.read_text() == edited


@pytest.mark.parametrize("stash_has_plan_edit", [True, False])
def test_resume_preserves_a_plan_edit_made_after_pause(repo, stash_has_plan_edit):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    plan = opts.plan_path
    original = plan.read_text()
    _git(["add", "--", str(plan)], repo)
    _git(["commit", "-qm", "track plan"], repo)
    stashed = original + "\n## Progress\n\nEdit before the pause.\n"
    if stash_has_plan_edit:
        plan.write_text(stashed)
    (repo / "README.md").write_text("work before pausing\n")
    assert conductor.pause_phase(opts).status == "paused"
    paused = _saved(opts)
    rev = paused["paused_stash_rev"]
    on_disk = original + "\n## Progress\n\nEdit after the pause.\n"
    plan.write_text(on_disk)

    resumed = _resume(opts)
    assert plan.read_text() == on_disk
    if stash_has_plan_edit:
        assert resumed.summary == "failed to restore paused stash"
        assert _saved(opts) == paused
        assert rev in _git(["stash", "list", "--format=%H"], repo).stdout.splitlines()
        relative = plan.relative_to(repo).as_posix()
        assert _git(["show", f"{rev}:{relative}"], repo).stdout == stashed
    else:
        assert resumed.next_action == "run_app_check"
        assert (repo / "README.md").read_text() == "work before pausing\n"


def test_resume_for_another_plan_does_not_touch_paused_stash(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    _git(["add", "--", str(opts.plan_path)], repo)
    _git(["commit", "-qm", "track plan"], repo)
    (repo / "README.md").write_text("paused work\n")
    assert conductor.pause_phase(opts).status == "paused"
    paused = _saved(opts)
    state_path = _state_path(opts)
    state_path.write_text(json.dumps(paused | {"plan_path": str(repo / "other.md")}))
    before = state_path.read_bytes()

    result = _resume(opts)

    assert result.summary == "state does not match current reviewed plan"
    assert state_path.read_bytes() == before
    assert (
        paused["paused_stash_rev"]
        in _git(["stash", "list", "--format=%H"], repo).stdout.splitlines()
    )
    assert (repo / "README.md").read_text() == "seed\n"


@pytest.mark.parametrize("saved_autonomous", [False, True])
def test_a_skipped_request_is_not_owed_before_an_added_phase(repo, saved_autonomous):
    opts, waiting = _app_check_run(repo, "**App Check:** requierd")
    assert waiting.status == "awaiting_ci_parity"
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    state = _saved(opts)
    assert state["ci_parity_request"] == waiting.request
    state["autonomous"] = saved_autonomous
    conductor._persist_state(opts, state)
    _edit_plan(opts, "requierd", "required")
    first = "- [ ] task 1"
    _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    _wire_normal_phase(opts.spawn, "2")

    assert _resume(opts, max_phases=1).status == "blocked"
    state = _saved(opts)
    assert "ci_parity_owed" not in state
    assert state["ci_parity_skipped"] is True
    assert state["ci_parity_request"] is None

    assert _resume(opts).status == "awaiting_user"
    assert "ci_parity_skipped" not in _saved(opts)
    resumed = _resume(opts, ci_cmd="echo ci")
    assert resumed.next_action == (
        "dispatch_ci_parity" if saved_autonomous else "run_app_check"
    )


@pytest.mark.parametrize("field", ["", "**App Check:** required"])
def test_ci_run_on_a_commit_made_after_the_request_can_finish(repo, field):
    opts, waiting = _app_check_run(repo, field)
    _git(["commit", "--allow-empty", "-qm", "after dispatch"], repo)
    with pytest.raises(ValueError, match=r"run conduct with --resume"):
        conductor.run_ci_parity(waiting.request)
    again = _resume(opts)
    assert again.status == "awaiting_ci_parity"
    assert again.request["head_sha"] == conductor._head_sha(repo)
    assert (
        again.request["request_written_at_unix"]
        != waiting.request["request_written_at_unix"]
    )
    assert (
        _saved(opts)["ci_parity_request_written_at"]
        == again.request["request_written_at_unix"]
    )

    conductor.run_ci_parity(conductor.load_ci_parity_request(opts))
    done = _resume(opts)
    assert done.status == ("awaiting_user" if field else "complete")
    if field:
        assert done.next_action == "run_app_check"


def test_wrong_ci_command_keeps_the_request_when_head_is_current(repo):
    opts, waiting = _app_check_run(repo, "")
    request = waiting.request
    conductor._write_ci_parity_result(
        conductor._ci_parity_result_path(opts, request["plan_id"]),
        _ci_parity_report(
            request["plan_id"],
            request["request_written_at_unix"],
            "passed",
            command_run="wrong command",
            head_sha=conductor._head_sha(repo),
        ),
    )
    resumed = _resume(opts)
    assert "command_run mismatch" in resumed.summary
    assert resumed.request == request
    assert _saved(opts)["ci_parity_request"] == request


@pytest.mark.parametrize(
    ("line", "value"),
    [
        ("App Check: required", "required"),
        ("*App Check:* required", "none"),
        ("***App Check:*** required", "none"),
        ("__App Check:__ required", "none"),
        ("`App Check`: required", "none"),
        ("**App-Check:** required", "none"),
        ("**App Check** required", "none"),
        ("**App Check** = required", "none"),
        ("### App Check", "none"),
        ("| App Check: required |", "none"),
        ("| `App Check` | required |", "none"),
        ("<!-- **App Check:** required -->", "none"),
        ("~~**App Check:** required~~", "none"),
    ],
)
def test_a_nonstandard_app_check_field_warns_with_its_line(line, value, capsys):
    assert conductor.parse_app_check(f"# Plan\n\n{line}\n") == value
    assert "nonstandard App Check field on line 3" in capsys.readouterr().err


@pytest.mark.parametrize(
    "line",
    [
        "The App Check is optional.",
        "App Check is optional for libraries.",
        "App Check required for UI plans only.",
        "**App Check** runs last.",
        "`app_check` is a state key.",
        "See App Check: it is good",
        "- App Checks: many",
    ],
)
def test_app_check_prose_does_not_warn(line, capsys):
    assert conductor.parse_app_check(f"# Plan\n{line}\n") == "none"
    assert capsys.readouterr().err == ""


@pytest.mark.parametrize("fill", [" ", " -", " *", " _"])
def test_a_long_app_check_line_is_read_in_linear_time(fill):
    started = time.perf_counter()
    assert conductor.parse_app_check(f"# Plan\nApp Check{fill * 40000}x\n") == "none"
    assert time.perf_counter() - started < 2


@pytest.mark.parametrize("pending", [False, True])
@pytest.mark.parametrize(
    "flags", ["run", "autonomous", "autonomous skip", "skip", "neither"]
)
def test_phase_prefix_refusal_saves_new_ci_debt_only_when_requested(
    repo, pending, flags
):
    field = "**App Check:** required"
    opts, _ = _app_check_run(repo, field, skip_ci_parity=not pending)
    if not pending:
        _record(opts)
        assert _saved(opts)["status"] == "complete"
    before = _state_path(opts).read_bytes()
    _edit_plan(opts, "### Phase 1: Phase 1", "### Phase 1: Other title")
    result = _resume(
        opts,
        run_ci_parity=flags == "run",
        autonomous=flags.startswith("autonomous"),
        skip_ci_parity=flags.endswith("skip"),
        ci_cmd="echo new",
    )
    assert result.summary == "completed phase prefix no longer matches reviewed plan"
    if pending:
        assert _state_path(opts).read_bytes() == before
    else:
        saved = _saved(opts)
        assert saved["status"] == "blocked"
        if flags in {"run", "autonomous"}:
            assert saved["ci_parity_owed"] == {"ci_cmd": "echo new"}
            assert "ci_parity_skipped" not in saved
            _edit_plan(opts, "### Phase 1: Other title", "### Phase 1: Phase 1")
            assert _resume(opts).request["ci_cmd"] == "echo new"
        else:
            assert "ci_parity_owed" not in saved


@pytest.mark.parametrize("field", ["", "**App Check:** required"])
@pytest.mark.parametrize(
    "report", ["absent", "passed", "failed", "malformed", "consumed", "legacy"]
)
def test_ci_resume_refreshes_old_head_before_reading_reports(
    repo, monkeypatch, field, report
):
    opts, waiting = _app_check_run(repo, field)
    request = waiting.request
    path = _result_path(repo, opts.plan_path)
    if report == "consumed":
        path = path.with_name(f"{path.stem}.consumed-1.json")
    if report != "absent":
        path.write_text(
            "not a report"
            if report == "malformed"
            else _ci_parity_report(
                request["plan_id"],
                request["request_written_at_unix"],
                "failed" if report == "failed" else "passed",
                **({} if report == "legacy" else {"head_sha": request["head_sha"]}),
            )
        )
    saved = _saved(opts)
    conductor._persist_state(
        opts, saved | {"blocker": "old blocker", "ci_parity_missing_resume_count": 2}
    )
    _git(["commit", "--allow-empty", "-qm", "move HEAD"], repo)
    with monkeypatch.context() as patch:
        if not field:
            patch.setattr(
                conductor.time, "time", lambda: request["request_written_at_unix"]
            )

        def unexpected_read(*args, **kwargs):
            pytest.fail("CI report read before refreshing the request")

        patch.setattr(conductor, "read_result_file", unexpected_read)
        refreshed = _resume(opts)
    assert (refreshed.status, refreshed.next_action) == (
        "awaiting_ci_parity",
        "dispatch_ci_parity",
    )
    assert refreshed.summary == (
        "awaiting ci-parity result"
        if field
        else "awaiting ci-parity result (HEAD changed; request refreshed)"
    )
    written_at = refreshed.request["request_written_at_unix"]
    assert written_at != request["request_written_at_unix"]
    assert refreshed.request == request | {
        "head_sha": conductor._head_sha(repo),
        "request_written_at_unix": written_at,
    }
    saved = _saved(opts)
    assert saved["ci_parity_request"] == refreshed.request
    assert saved["ci_parity_request_written_at"] == written_at
    assert saved["ci_parity_missing_resume_count"] == 0
    assert saved["blocker"] is None
    assert path.exists() == (report != "absent")
    conductor.run_ci_parity(refreshed.request)
    assert _resume(opts).status == ("awaiting_user" if field else "complete")


@pytest.mark.parametrize("max_phases", [None, 1])
def test_app_check_ci_replaces_old_head_request_with_command_override(repo, max_phases):
    opts, waiting = _app_check_run(repo, "**App Check:** required", ci_cmd="echo old")
    assert waiting.request["ci_cmd"] == "echo old"
    _git(["commit", "--allow-empty", "-qm", "move HEAD"], repo)
    command = "echo other"
    result = _resume(opts, run_ci_parity=True, ci_cmd=command, max_phases=max_phases)
    saved = _saved(opts)
    assert saved["ci_parity_owed"] == {"ci_cmd": command}
    if max_phases == 1:
        assert result.status == "blocked"
        assert result.summary == "max_phases ceiling hit (1)"
        assert saved["ci_parity_request"] is None
        result = _resume(opts)

    assert (result.status, result.next_action) == (
        "awaiting_ci_parity",
        "dispatch_ci_parity",
    )
    request = result.request
    assert request["head_sha"] == conductor._head_sha(repo)
    assert request["ci_cmd"] == command
    path = conductor.run_ci_parity(request)
    report = conductor._parse_ci_parity_report(path.read_text())
    assert report["last_2000_bytes_of_output"] == "other\n"
    assert _resume(opts).next_action == "run_app_check"
    assert "ci_parity_owed" not in _saved(opts)


def test_ci_runner_refuses_old_head_before_running_command(repo, monkeypatch):
    opts, waiting = _app_check_run(repo, "")
    _git(["commit", "--allow-empty", "-qm", "move HEAD"], repo)

    def unexpected_command(*args, **kwargs):
        pytest.fail("CI command ran for the wrong commit")

    monkeypatch.setattr(conductor, "run_tests", unexpected_command)
    with pytest.raises(ValueError, match=r"run conduct with --resume"):
        conductor.run_ci_parity(waiting.request)
    assert not _result_path(repo, opts.plan_path).exists()


@pytest.mark.parametrize("stop", ["schema error", "missing report"])
def test_ci_retry_replaces_saved_request_for_old_head(repo, monkeypatch, stop):
    options = (
        {"ci_parity_spawn": lambda _: "bad report"} if stop == "schema error" else {}
    )
    opts, result = _app_check_run(repo, "", **options)
    if stop == "missing report":
        for _ in range(3):
            result = _resume(opts)
    assert result.status == ("schema_error" if stop == "schema error" else "blocked")
    old = _saved(opts)["ci_parity_request"]
    _git(["commit", "--allow-empty", "-qm", "move HEAD"], repo)
    with monkeypatch.context() as patch:
        patch.setattr(conductor.time, "time", lambda: old["request_written_at_unix"])
        retried = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert retried.next_action == "dispatch_ci_parity"
    assert retried.request["head_sha"] == conductor._head_sha(repo)
    assert retried.request["request_written_at_unix"] != old["request_written_at_unix"]
    assert _saved(opts)["ci_parity_request"] == retried.request
    assert _saved(opts)["ci_parity_missing_resume_count"] == 0
    conductor.run_ci_parity(retried.request)
    assert _resume(opts).status == "complete"


@pytest.mark.parametrize("location", ["active", "consumed", "injected"])
@pytest.mark.parametrize("mode", ["legacy", "app check", "CI debt only"])
def test_ci_report_without_head_is_accepted_only_without_app_check_or_debt(
    repo, location, mode
):
    def report(req):
        return _ci_parity_report(req.plan_id, req.request_written_at_unix, "passed")

    field = "" if mode == "legacy" else "**App Check:** required"
    if location == "injected" and mode != "CI debt only":
        _, result = _app_check_run(repo, field, ci_parity_spawn=report)
    elif location == "injected":
        opts, stopped = _app_check_run(
            repo, field, ci_parity_spawn=lambda _: "bad report"
        )
        assert stopped.status == "schema_error"
        _edit_plan(opts, field, "**App Check:** none")
        result = _resume(opts, ci_parity_spawn=report)
    else:
        opts, waiting = _app_check_run(repo, field)
        if mode == "CI debt only":
            _edit_plan(opts, field, "**App Check:** none")
        request = waiting.request
        path = _result_path(repo, opts.plan_path)
        if location == "consumed":
            path = path.with_name(f"{path.stem}.consumed-1.json")
        path.write_text(
            _ci_parity_report(
                request["plan_id"], request["request_written_at_unix"], "passed"
            )
        )
        result = _resume(opts)
    if mode == "legacy":
        assert result.status == "complete"
    else:
        assert (result.status, result.next_action) == (
            "awaiting_ci_parity",
            "dispatch_ci_parity",
        )
        expected = "file absent" if location == "consumed" else "head_sha missing"
        assert expected in result.summary
        assert result.state["ci_parity_owed"] == {"ci_cmd": "echo ci"}


@pytest.mark.parametrize("moves", [False, True])
@pytest.mark.parametrize("override", [None, "echo new"])
def test_fresh_conduct_cannot_change_an_awaiting_ci_request(repo, moves, override):
    opts, _ = _app_check_run(repo, "**App Check:** required")
    before = _state_path(opts).read_bytes()
    if moves:
        _git(["commit", "--allow-empty", "-qm", "move HEAD"], repo)
    result = conduct(replace(opts, autonomous=False, ci_cmd=override))
    assert result.status == "blocked"
    assert result.summary.startswith("state shows awaiting_ci_parity; use --resume")
    assert _state_path(opts).read_bytes() == before


@pytest.mark.parametrize("code", [0, 1])
def test_ci_report_status_uses_exit_code_even_with_invalid_utf8(repo, code):
    opts, waiting = _app_check_run(repo, "", ci_cmd=f"printf '\\377' >&2; exit {code}")
    path = conductor.run_ci_parity(waiting.request)
    report = conductor._parse_ci_parity_report(path.read_text())
    assert report["status"] == ("passed" if code == 0 else "failed")
    assert report["last_2000_bytes_of_output"] == "\ufffd"
    assert _resume(opts).status == ("complete" if code == 0 else "ci_failed")


def test_start_app_check_ignores_evidence_when_only_json_is_ignored(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    with (repo / ".git/info/exclude").open("a") as exclude:
        exclude.write("\n*.json\n")
    conductor.start_app_check(opts, held.state["app_check"]["attempt_id"])
    assert (repo / ".conduct/app-check/.gitignore").read_text() == "*\n"
    _git(["check-ignore", "-q", ".conduct/app-check/evidence"], repo)


@pytest.mark.parametrize(
    ("line", "value", "warning"),
    [
        ("**App Check:** required later", "required", True),
        ("| App Check | none later |", "none", True),
        ("**App Check:** required <!-- note -->", "required", False),
        ("**App Check:** required<!-- note -->", "required", False),
        ("**App Check:** required (needs a browser)", "required", False),
        ("**App Check:** required(needs a browser)", "required", False),
        (
            "**App Check:** required (test login (including SSO)) <!-- note -->",
            "required",
            False,
        ),
        ("**App Check:** required (run locally) later", "required", True),
        ("**App Check:** required <!-- note --> later <!-- more -->", "required", True),
        ("**App Check:** none | required (wording may change)", "none", False),
        ("| App Check | required | comments |", "required", False),
        ("| App Check | required (needs a browser) |", "required", False),
        ("| App Check | none |", "none", False),
        ("| App Check | none | <!-- note -->", "none", False),
    ],
)
def test_app_check_reports_text_after_the_value(line, value, warning, capsys):
    assert conductor.parse_app_check(line) == value
    stderr = capsys.readouterr().err
    if warning:
        assert "unknown App Check value" in stderr and "later" in stderr
    else:
        assert stderr == ""


def test_app_check_template_field_does_not_warn(capsys):
    template = Path(conductor.__file__).parent.parent / "dev-plan/template.md"
    assert conductor.parse_app_check(template.read_text()) == "none"
    assert capsys.readouterr().err == ""


def test_run_preflight_returns_lock_contention_as_a_result(repo):
    opts, _ = _app_check_run(repo, "")
    path = _state_path(opts)
    before = path.read_bytes()
    lock = path.with_suffix(path.suffix + ".lock")
    with conductor.StateLock(lock):
        result = conductor.run_preflight(opts)
    assert result.status == "preflight_fail"
    assert result.diagnostic == f"Lock held: {lock}"
    assert path.read_bytes() == before


@pytest.mark.parametrize("operation", ["start", "finish"])
def test_documented_app_check_commands_preserve_child_pythonpath(
    repo, app_check_commands, monkeypatch, operation
):
    opts, offer, run, start, finish = app_check_commands
    if operation == "finish":
        attempt, _ = conductor.start_app_check(opts, offer)
        conductor.app_check_result_path(repo, attempt).write_text(
            '{"outcome": "passed"}'
        )
        finish = finish.replace(
            "'<ID printed by the start command>'", shlex.quote(attempt)
        )
    real_git = shutil.which("git")
    assert real_git is not None
    bin_dir = repo / "bin"
    bin_dir.mkdir()
    git = bin_dir / "git"
    log = repo / "child-pythonpath"
    git.write_text(
        f'#!/bin/sh\nprintf "%s\\n" "$PYTHONPATH" >> {shlex.quote(str(log))}\nexec {shlex.quote(real_git)} "$@"\n'
    )
    git.chmod(0o755)
    caller_path = str(repo / "caller-python-path")
    monkeypatch.setenv("PYTHONPATH", caller_path)
    monkeypatch.setenv("PATH", str(bin_dir), prepend=os.pathsep)
    run(start if operation == "start" else finish)
    assert set(log.read_text().splitlines()) == {caller_path}


def _report_for(request: dict, status: str = "passed", **extra: Any) -> str:
    return _ci_parity_report(
        request["plan_id"],
        request["request_written_at_unix"],
        status,
        command_run=request["ci_cmd"],
        **extra,
    )


def _stop_waiting_gate(opts: ConductOptions, request: dict, stop: str) -> None:
    """Take a run that waits for CI to a stop that leaves no accepted pass."""
    path = _result_path(opts.repo_root, opts.plan_path, request["plan_id"])
    if stop == "no result":
        stopped = [_resume(opts).status for _ in range(3)][-1]
        assert stopped == "blocked"
    elif stop == "malformed":
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("not a report")
        assert _resume(opts).status == "schema_error"
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_report_for(request, status="failed"))
        assert _resume(opts).status == "ci_failed"
        assert _resume(opts, max_phases=1).status == "blocked"


@pytest.mark.parametrize("command", ["echo ci", None])
@pytest.mark.parametrize("stop", ["no result", "malformed", "failed, then capped"])
def test_a_plain_resume_does_not_drop_a_gate_without_a_pass(
    repo, monkeypatch, stop, command
):
    monkeypatch.setattr(
        conductor, "detect_ci_entrypoint", lambda *_, **__: ("just", "just ci")
    )
    opts, waiting = _app_check_run(repo, "", ci_cmd=command)
    assert waiting.status == "awaiting_ci_parity"
    _stop_waiting_gate(opts, waiting.request, stop)

    again = _resume(opts)
    assert (again.status, again.next_action) == (
        "awaiting_ci_parity",
        "dispatch_ci_parity",
    )
    assert again.request["ci_cmd"] == (command or "just ci")
    path = _result_path(opts.repo_root, opts.plan_path, again.request["plan_id"])
    path.write_text(_report_for(again.request, head_sha=again.request["head_sha"]))
    assert _resume(opts).status == "complete"
    assert "ci_parity_owed" not in _saved(opts)
    assert _resume(opts).status == "complete"


@pytest.mark.parametrize("stop", ["no result", "malformed"])
def test_a_skip_settles_a_gate_that_stopped_without_a_result(repo, stop):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, stop)
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    assert _resume(opts).status == "complete"
    assert "ci_parity_owed" not in _saved(opts)


def test_a_plain_resume_does_not_drop_a_gate_without_an_entrypoint(repo, monkeypatch):
    monkeypatch.setattr(conductor, "detect_ci_entrypoint", lambda *_, **__: None)
    opts, blocked = _app_check_run(repo, "", ci_cmd=None)
    assert blocked.status == "blocked"
    assert "entrypoint not detected" in _resume(opts).summary
    assert _resume(opts, ci_cmd="echo ci").status == "awaiting_ci_parity"


@pytest.mark.parametrize("stop", ["waiting", "failed"])
def test_a_phase_added_before_the_gate_passed_does_not_drop_it(repo, stop):
    opts, waiting = _app_check_run(repo, "")
    if stop == "failed":
        path = _result_path(repo, opts.plan_path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_report_for(waiting.request, status="failed"))
        assert _resume(opts).status == "ci_failed"
    first = "- [ ] task 1"
    _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    _wire_normal_phase(opts.spawn, "2")
    assert _resume(opts).status == "awaiting_user"
    again = _resume(opts)
    assert again.status == "awaiting_ci_parity"
    assert again.request["ci_cmd"] == "echo ci"


def test_a_result_that_arrives_after_three_misses_still_counts(repo):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, "no result")
    path = _result_path(opts.repo_root, opts.plan_path, waiting.request["plan_id"])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(_report_for(waiting.request))
    assert _resume(opts).status == "complete"
    assert _saved(opts)["ci_parity_result"]["status"] == "passed"


def test_a_malformed_result_stops_the_gate_only_once(repo):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, "malformed")
    path = _result_path(opts.repo_root, opts.plan_path, waiting.request["plan_id"])
    for _ in range(2):
        again = _resume(opts)
        assert (again.status, again.request) == ("awaiting_ci_parity", waiting.request)
    (kept,) = path.parent.glob(f"{path.stem}.malformed-*.json")
    assert kept.read_text() == "not a report"


def test_an_older_pass_does_not_settle_a_newer_request(repo):
    opts, waiting = _app_check_run(repo, "")
    path = _result_path(opts.repo_root, opts.plan_path, waiting.request["plan_id"])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(_report_for(waiting.request))
    assert _resume(opts).status == "complete"
    assert _resume(opts, max_phases=1).status == "blocked"
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    newer = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert newer.status == "awaiting_ci_parity"
    _stop_waiting_gate(opts, newer.request, "no result")
    assert _resume(opts).status == "awaiting_ci_parity"


@pytest.mark.parametrize("stop", ["no result", "malformed"])
def test_a_resume_after_a_stop_can_change_the_ci_command(repo, stop):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, stop)
    again = _resume(opts, ci_cmd="echo other")
    assert again.status == "awaiting_ci_parity"
    assert again.request["ci_cmd"] == "echo other"


def test_an_older_failure_does_not_discard_a_late_pass(repo):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, "failed, then capped")
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)
    newer = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    _stop_waiting_gate(opts, newer.request, "no result")
    path = _result_path(opts.repo_root, opts.plan_path, newer.request["plan_id"])
    path.write_text(_report_for(newer.request, head_sha=newer.request["head_sha"]))
    assert _resume(opts).status == "complete"


def test_a_failed_gate_still_waits_for_the_phase_cap(repo):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, "failed, then capped")
    for _ in range(2):
        capped = _resume(opts, max_phases=1)
        assert capped.summary == "max_phases ceiling hit (1)"
    again = _resume(opts)
    assert (again.status, again.request["ci_cmd"]) == ("awaiting_ci_parity", "echo ci")
