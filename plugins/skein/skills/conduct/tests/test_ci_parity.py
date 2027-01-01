"""Phase 3 end-of-plan CI-parity gate tests.

Covers:
- ``detect_ci_entrypoint`` priority and None-on-empty cases.
- ``--ci-cmd`` override + autonomous / standalone cross-products.
- Pass / fail dispatch through the test-injection ``ci_parity_spawn`` seam.
- ``--skip-ci-parity`` short-circuit (eager + awaiting-state preserve-artifacts).
- Single-dispatch invariant (gate fires once at end-of-plan).
- 3-phase autonomous walk with the gate inline (LockAcquisitionCounter == 1)
  vs. via the production result-file path (LockAcquisitionCounter == 2).
- Five-sub-case result-file preflight (present-valid / stale / stale-by-timestamp
  / stale-by-request-written-at / malformed / missing / TOCTOU-recovery).
- Missing-counter reset rule on any non-absent outcome AND on consume.
- ``_write_ci_parity_result`` adapter is the single result-file write surface.
- ``ci-parity-prompt.md`` placeholder rendering (file-content check).

The CI-parity dispatch helper is exercised via the public ``conduct()`` entry
point + ``ConductOptions`` (no direct internal calls). Where a test needs the
result-file path's full contract (atomic write, consumed move, stale detection)
we write the file via the conductor-owned ``_write_ci_parity_result`` adapter
so the production write path is tested end-to-end.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import time
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import conductor as conductor_mod
import pytest
from _scaffold import (
    StubSpawner,
    StubTestRunner,
    _git,
    _passing,
    _plan_with_phases,
    _scratch_plan,
    _wire_normal_phase,
)
from ci_parity import detect_ci_entrypoint
from conductor import (
    _STATE_SCHEMA_VERSION,
    CIParitySpawnRequest,
    ConductOptions,
    _ci_parity_result_path,
    _compute_cross_runtime_plan_id,
    _state_path,
    _write_ci_parity_result,
    conduct,
)
from marker import compute_plan_hash, compute_unmasked_plan_hash, write_marker


def _ci_parity_report(plan_id: str, written_at: float, status: str, **extra) -> str:
    """Render a worker JSON-fenced report. Used by the scripted spawner."""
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


def _scripted_spawner(status: str = "passed", **extra):
    """Return a ci_parity_spawn function that returns a valid worker report."""
    captured: list[CIParitySpawnRequest] = []

    def spawn(req: CIParitySpawnRequest) -> str:
        captured.append(req)
        report_extra = dict(extra)
        report_extra.setdefault("command_run", req.ci_cmd)
        report_extra.setdefault("head_sha", req.head_sha)
        return _ci_parity_report(
            req.plan_id, req.request_written_at_unix, status, **report_extra
        )

    spawn.captured = captured  # type: ignore[attr-defined]
    return spawn


# ---------------------------------------------------------------------------
# detect_ci_entrypoint — priority rules
# ---------------------------------------------------------------------------


def _seed_justfile(repo: Path) -> None:
    (repo / "justfile").write_text("ci:\n\techo ci\n")


def _seed_makefile(repo: Path) -> None:
    (repo / "Makefile").write_text("ci:\n\techo ci\n")


def _seed_package_json_with_ci(repo: Path) -> None:
    (repo / "package.json").write_text(json.dumps({"scripts": {"ci": "echo ci"}}))


def _seed_cargo(repo: Path) -> None:
    (repo / "Cargo.toml").write_text('[package]\nname = "p"\nversion = "0.1.0"\n')


def test_detect_priority_just_over_make(tmp_path: Path) -> None:
    _seed_justfile(tmp_path)
    _seed_makefile(tmp_path)
    detected = detect_ci_entrypoint(tmp_path)
    assert detected == ("just", "just ci"), detected


def test_detect_priority_make_over_npm(tmp_path: Path) -> None:
    _seed_makefile(tmp_path)
    _seed_package_json_with_ci(tmp_path)
    detected = detect_ci_entrypoint(tmp_path)
    assert detected == ("make", "make ci"), detected


def test_detect_priority_npm_over_cargo(tmp_path: Path) -> None:
    _seed_package_json_with_ci(tmp_path)
    _seed_cargo(tmp_path)
    detected = detect_ci_entrypoint(tmp_path)
    assert detected == ("npm", "npm run ci"), detected


def test_detect_returns_none_on_empty_repo(tmp_path: Path) -> None:
    assert detect_ci_entrypoint(tmp_path) is None


def test_detect_ci_entrypoint_leaves_notes_unchanged_without_timeout(tmp_path):
    _seed_makefile(tmp_path)
    notes = ["just probe timed out after 5s"]
    assert detect_ci_entrypoint(tmp_path, notes=notes) == ("make", "make ci")
    assert notes == ["just probe timed out after 5s"]


@pytest.mark.parametrize("tool", ["just", "make"])
def test_detect_ci_entrypoint_stops_on_probe_timeout(tmp_path, monkeypatch, tool):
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


def test_detect_cargo_only_returns_cargo_test_all(tmp_path: Path) -> None:
    _seed_cargo(tmp_path)
    detected = detect_ci_entrypoint(tmp_path)
    assert detected == ("cargo", "cargo test --all"), detected


def test_detect_ignores_indented_targets(tmp_path: Path) -> None:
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
def test_detect_requires_a_callable_just_recipe(
    tmp_path: Path, contents: str, expected: bool
) -> None:
    (tmp_path / "Justfile").write_text(f"{contents}\n")
    _seed_makefile(tmp_path)
    assert detect_ci_entrypoint(tmp_path) == (
        ("just", "just ci") if expected else ("make", "make ci")
    )


def test_just_probe_never_evaluates_defaults_or_runs_recipes(tmp_path: Path) -> None:
    (tmp_path / "justfile").write_text("ci arg=`touch evaluated`:\n  touch ran\n")
    assert detect_ci_entrypoint(tmp_path) == ("just", "just ci")
    assert list(tmp_path.iterdir()) == [tmp_path / "justfile"]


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
    monkeypatch.setattr(
        conductor_mod.shutil, "which", lambda tool: tool if tool == "npm" else None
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
    assert conductor_mod._repo_default_test_cmd(tmp_path) == (
        "npm test" if accepted else None
    )
    scripts.write_bytes(
        package.replace(b"ESCAPED_TASK", rb"l\u0069nt").replace(b"TASK", b"lint")
    )
    assert conductor_mod.detect_lint_command(tmp_path) == (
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
    make = shutil.which("make")
    monkeypatch.setattr(
        conductor_mod.shutil, "which", lambda tool: make if tool == "make" else None
    )
    makefile = tmp_path / "Makefile"
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "ci"))
    assert detect_ci_entrypoint(tmp_path) == (("make", "make ci") if accepted else None)
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "test"))
    assert conductor_mod._repo_default_test_cmd(tmp_path) == (
        "make test" if accepted else None
    )
    if target_line is not None:
        makefile.write_text(target_line.replace("{}", "lint"))
    assert conductor_mod.detect_lint_command(tmp_path) == (
        ["make", "lint"] if accepted else None
    )
    assert not (tmp_path / "unexpected").exists()


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
@pytest.mark.parametrize("shadow", ["GNUmakefile", "makefile"])
def test_make_entrypoints_refuse_shadowed_makefile(tmp_path, shadow):
    makefile = tmp_path / "Makefile"
    makefile.write_text("test lint ci: ; @touch suite-ran\n")
    higher_priority = tmp_path / shadow
    if higher_priority.exists() and higher_priority.samefile(makefile):
        assert conductor_mod._repo_default_test_cmd(tmp_path) == "make test"
        subprocess.run(["make", "test"], cwd=tmp_path, check=True)
        assert (tmp_path / "suite-ran").exists()
        return
    higher_priority.write_text("test lint ci: ; @true\n")
    subprocess.run(["make", "test"], cwd=tmp_path, check=True)
    assert not (tmp_path / "suite-ran").exists()
    assert conductor_mod._repo_default_test_cmd(tmp_path) is None
    assert conductor_mod.detect_lint_command(tmp_path) is None
    assert detect_ci_entrypoint(tmp_path) is None


@pytest.mark.parametrize("returncode", [0, 2])
@pytest.mark.parametrize(
    "diagnostic", ["terminal marker", "wrong marker", "after marker"]
)
@pytest.mark.parametrize("file_section", [False, True])
def test_make_probe_needs_status_terminal_marker_and_database(
    tmp_path, monkeypatch, returncode, diagnostic, file_section
):
    from repo_probes import makefile_has_target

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
    from repo_probes import makefile_has_target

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
    from repo_probes import makefile_has_target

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
    from repo_probes import justfile_has_recipe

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
    assert conductor_mod._repo_default_test_cmd(tmp_path) is None


def test_just_probe_adds_no_guard_note_without_justfile(tmp_path, monkeypatch):
    from repo_probes import justfile_has_recipe

    monkeypatch.setenv("JUST_DRY_RUN", "true")
    notes: list[str] = []
    assert justfile_has_recipe(tmp_path, "ci", notes=notes) is False
    assert notes == []


def test_probe_timed_out_detects_marker_inside_a_warning():
    from repo_probes import PROBE_TIMEOUT_MARKER, probe_timed_out

    assert not probe_timed_out([])
    assert not probe_timed_out(["just probe skipped", "test command timed out"])
    assert probe_timed_out(
        ["validation passed", f"  Warning: make {PROBE_TIMEOUT_MARKER} after 5s"]
    )


@pytest.mark.parametrize(
    ("tool", "filename", "probe"),
    [
        ("make", "Makefile", conductor_mod.makefile_has_target),
        ("just", "justfile", conductor_mod.justfile_has_recipe),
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
    justfile = tmp_path / "justfile"
    justfile.write_text(graph.format(root="ci") + "\n")
    assert detect_ci_entrypoint(tmp_path) == (("just", "just ci") if accepted else None)
    justfile.write_text(graph.format(root="test") + "\n")
    assert conductor_mod._repo_default_test_cmd(tmp_path) == (
        "just test" if accepted else None
    )


def test_just_probe_visits_each_dump_entry_at_most_once(tmp_path, monkeypatch):
    import repo_probes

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
    from repo_probes import justfile_has_recipe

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
    (tmp_path / "justfile").write_text(
        f"alias test := {target}\nalias ci := {target}\nmod checks\n{body}"
    )
    (tmp_path / "checks.just").write_text(
        "[confirm]\nrun:\n" + ("[confirm]\ncheck:\n" if "::" in target else "")
    )
    assert conductor_mod._repo_default_test_cmd(tmp_path) == (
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
    command = conductor_mod._repo_default_test_cmd(tmp_path)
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
    # The root also defines a [confirm] ``helper``: a module-local ``helper``
    # dependency must resolve inside the module, not to the root recipe.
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
    assert conductor_mod._repo_default_test_cmd(tmp_path) == (
        "just test" if accepted else None
    )


def test_conduct_consumers_share_repo_root_probes(tmp_path):
    import ci_parity
    import repo_probes

    (tmp_path / "justfile").write_text("ci:\n")
    (tmp_path / "Makefile").write_text("ci:\n")
    (tmp_path / "package.json").write_text('{"scripts": {"ci": "true"}}')
    for name in (
        "justfile_has_recipe",
        "makefile_has_target",
        "package_json_has_script",
    ):
        probe = getattr(repo_probes, name)
        assert getattr(ci_parity, name) is getattr(conductor_mod, name) is probe
        assert probe(tmp_path, "ci")
        assert not probe(tmp_path, "missing")


@pytest.mark.skipif(shutil.which("make") is None, reason="requires make")
def test_ci_entrypoint_falls_back_when_just_is_unavailable(tmp_path, monkeypatch):
    make = shutil.which("make")
    (tmp_path / "make").symlink_to(make)
    monkeypatch.setenv("PATH", str(tmp_path))
    (tmp_path / "justfile").write_text("ci:\n  true\n")
    _seed_makefile(tmp_path)
    assert detect_ci_entrypoint(tmp_path) == ("make", "make ci")


# ---------------------------------------------------------------------------
# --ci-cmd override
# ---------------------------------------------------------------------------


def test_ci_cmd_override_bypasses_detection(repo, lock_counter):
    _seed_makefile(repo)
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    spawn = _scripted_spawner("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo custom",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert len(spawn.captured) == 1
    assert spawn.captured[0].ci_cmd == "echo custom"
    assert spawn.captured[0].ci_entrypoint_kind == "override"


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
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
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


def test_ci_cmd_override_with_autonomous_3_phase(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])
    spawn = _scripted_spawner("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="just ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert len(result.state["completed_phases"]) == 3
    assert len(spawn.captured) == 1
    assert spawn.captured[0].ci_cmd == "just ci"


def test_ci_cmd_override_with_run_ci_parity_only(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    spawn = _scripted_spawner("passed")

    # Non-autonomous, one-phase plan: phase 1 walks then hands back; --resume
    # fires the gate.
    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            run_ci_parity=True,
            ci_cmd="echo override",
            ci_parity_spawn=spawn,
        )
    )
    assert r1.status == "awaiting_user"
    assert len(spawn.captured) == 0

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            run_ci_parity=True,
            ci_cmd="echo override",
            ci_parity_spawn=spawn,
            resume=True,
        )
    )
    assert result.status == "complete"
    assert len(spawn.captured) == 1
    assert spawn.captured[0].ci_cmd == "echo override"


# ---------------------------------------------------------------------------
# pass/fail/skip outcomes
# ---------------------------------------------------------------------------


def test_ci_parity_pass_sets_complete(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    spawn = _scripted_spawner("passed", summary="green build")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert "green build" in result.state["last_summary"]
    assert result.state["ci_parity_dispatched"] is True


def test_ci_parity_fail_sets_ci_failed_and_handback(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    spawn = _scripted_spawner("failed", summary="3 tests failed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "ci_failed"
    assert "3 tests failed" in (result.state.get("blocker") or "")
    assert result.state["ci_parity_result"]["status"] == "failed"
    assert shlex.split(result.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(plan),
        "--autonomous",
        "--ci-cmd",
        "echo ci",
    ]


def test_ci_parity_failed_state_can_resume_and_rerun_gate(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    failed_spawn = _scripted_spawner("failed", summary="3 tests failed")

    failed = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=failed_spawn,
        )
    )
    assert failed.status == "ci_failed"

    passed = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(),
            resume=True,
            ci_cmd="echo ci",
            ci_parity_spawn=_scripted_spawner("passed", summary="green"),
        )
    )

    assert passed.status == "complete"
    assert passed.state["ci_parity_result"]["status"] == "passed"


def test_ci_parity_no_entrypoint_blocks(repo, lock_counter):
    """No entrypoint + no override → blocker with explicit escape hatches."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
        )
    )

    assert result.status == "blocked"
    assert "ci-parity entrypoint not detected" in result.summary
    assert "--ci-cmd" in (result.diagnostic or "")


def test_ci_parity_skip_ci_parity_flag_shortcuts_gate(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            skip_ci_parity=True,
        )
    )

    assert result.status == "complete"
    assert "skip" in (result.state.get("last_summary") or "").lower()


def test_ci_parity_skip_ci_parity_during_awaiting_preserves_artifacts(repo):
    """``--resume --skip-ci-parity`` from awaiting_ci_parity preserves files."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    plan_id = _compute_cross_runtime_plan_id(plan)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    result_path.parent.mkdir(parents=True, exist_ok=True)

    # Seed state directly into the runtime-specific state file as if the gate
    # had already dispatched.
    opts_seed = ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    sp = _state_path(opts_seed)
    sp.parent.mkdir(parents=True, exist_ok=True)
    written_at = time.time()
    state_seed = {
        "plan_path": str(plan),
        "schema_version": 2,
        "completed_phases": [{"label": "1", "title": "Phase 1", "commit_sha": "abc"}],
        "iteration_count": 0,
        "status": "awaiting_ci_parity",
        "ci_parity_request": {
            "plan_path": str(plan),
            "base_sha": "",
            "head_sha": conductor_mod._head_sha(repo),
            "ci_entrypoint_kind": "override",
            "ci_cmd": "echo ci",
            "repo_root": str(repo),
            "plan_id": plan_id,
            "request_written_at_unix": written_at,
        },
        "ci_parity_request_written_at": written_at,
        "ci_parity_dispatched": False,
        "ci_parity_missing_resume_count": 0,
        "plan_id": plan_id,
        "state_author": "claude",
        "stall_signatures": [],
        "stall_count": 0,
    }
    sp.write_text(json.dumps(state_seed))

    # And drop a stale result file on disk — we want to confirm it survives.
    payload = _ci_parity_report(plan_id, written_at, "passed")
    _write_ci_parity_result(result_path, payload)
    request_path_artifact = result_path  # preserve a reference for the assertion

    spawner = StubSpawner(repo)
    runner = StubTestRunner()
    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            resume=True,
            skip_ci_parity=True,
        )
    )
    assert result.status == "complete"
    assert request_path_artifact.exists(), (
        "result file must be preserved on --skip-ci-parity from awaiting state"
    )


# ---------------------------------------------------------------------------
# single-dispatch invariant
# ---------------------------------------------------------------------------


def test_ci_parity_standalone_no_autonomous(repo):
    """--run-ci-parity (no --autonomous): gate fires only at final --resume."""
    plan = _scratch_plan(repo, _plan_with_phases(2))
    spawn = _scripted_spawner("passed")

    spawner = StubSpawner(repo)
    for label in ("1", "2"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing()])

    # Phase 1 walk — no gate yet.
    r1 = conduct(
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
    assert r1.status == "awaiting_user"
    assert len(spawn.captured) == 0

    # Phase 2 walk via --resume — should hand back with phase_success.
    r2 = conduct(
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
    assert r2.status == "awaiting_user"
    assert len(spawn.captured) == 0

    # Final --resume after all phases complete → gate fires.
    r3 = conduct(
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
    assert r3.status == "complete"
    assert len(spawn.captured) == 1


def test_ci_parity_single_dispatch_no_fire_on_intermediate_resume_without_autonomous(
    repo,
):
    """Explicit: gate NOT dispatched after phase 1; IS dispatched after final."""
    plan = _scratch_plan(repo, _plan_with_phases(2))
    spawn = _scripted_spawner("passed")
    spawner = StubSpawner(repo)
    for label in ("1", "2"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing()])

    r1 = conduct(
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
    assert len(r1.state["completed_phases"]) == 1
    assert len(spawn.captured) == 0  # gate not dispatched after intermediate phase

    r2 = conduct(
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
    # The conductor returns awaiting_user after phase 2's boundary commit; the
    # final --resume below fires the gate.
    assert len(r2.state["completed_phases"]) == 2

    r3 = conduct(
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
    assert r3.status == "complete"
    assert len(spawn.captured) == 1


def test_ci_parity_single_dispatch_fires_once_with_autonomous(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])
    spawn = _scripted_spawner("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert len(spawn.captured) == 1
    assert len(result.state["completed_phases"]) == 3


# ---------------------------------------------------------------------------
# moved-from-Phase-2 lock-acquisition tests
# ---------------------------------------------------------------------------


def test_autonomous_3_phase_success_with_ci_parity_injection(repo, lock_counter):
    """Inline (test-injection) gate dispatch keeps the single-lock invariant."""
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])
    spawn = _scripted_spawner("passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
        )
    )

    assert result.status == "complete"
    assert len(result.state["completed_phases"]) == 3
    assert len(spawn.captured) == 1
    # The whole walk + inline gate consume happens in one lock acquisition.
    assert lock_counter.count == 1


def test_autonomous_3_phase_success_with_ci_parity_result_file(repo, lock_counter):
    """Production result-file path: conduct releases the lock before returning
    awaiting_ci_parity, then re-acquires on --resume to consume.
    """
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])

    # First invocation: no ci_parity_spawn → production path. Conduct should
    # complete the 3 phases and return awaiting_ci_parity.
    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
        )
    )
    assert r1.status == "awaiting_ci_parity"
    assert r1.request is not None
    plan_id = r1.request["plan_id"]
    written_at = r1.request["request_written_at_unix"]

    # Orchestrator writes the result file via the adapter. Sleep so the file
    # mtime is unambiguously >= state's ci_parity_request_written_at (HFS+ /
    # ext4 mtime resolution can otherwise tie at the same second and trip the
    # stale-by-timestamp guard).
    time.sleep(1.1)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda req: ""),
        plan_id,
    )
    payload = _ci_parity_report(plan_id, written_at, "passed")
    _write_ci_parity_result(result_path, payload)

    # --resume consumes the result file.
    r2 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            resume=True,
        )
    )
    assert r2.status == "complete"
    assert len(r2.state["completed_phases"]) == 3
    # Two acquisitions: dispatch + resume-consume.
    assert lock_counter.count == 2


def test_autonomous_ci_parity_not_fired_after_intermediate_phase(repo, lock_counter):
    """Scripted spawner counter asserts gate is not invoked between phases."""
    plan = _scratch_plan(repo, _plan_with_phases(3))
    spawner = StubSpawner(repo)
    for label in ("1", "2", "3"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])

    call_log: list[float] = []

    def counting_spawn(req: CIParitySpawnRequest) -> str:
        call_log.append(req.request_written_at_unix)
        return _ci_parity_report(req.plan_id, req.request_written_at_unix, "passed")

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=counting_spawn,
        )
    )
    assert result.status == "complete"
    # Exactly one ci-parity dispatch — and it happens after phase 3.
    assert len(call_log) == 1
    assert len(result.state["completed_phases"]) == 3


# ---------------------------------------------------------------------------
# Missing-counter reset rules
# ---------------------------------------------------------------------------


def _seed_awaiting_state(repo: Path, plan: Path, written_at: float, **overrides):
    plan_id = _compute_cross_runtime_plan_id(plan)
    opts = ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    sp = _state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)
    state = {
        "plan_path": str(plan),
        "schema_version": _STATE_SCHEMA_VERSION,
        "completed_phases": [{"label": "1", "title": "Phase 1", "commit_sha": "abc"}],
        "iteration_count": 0,
        "status": "awaiting_ci_parity",
        "ci_parity_request": {
            "plan_path": str(plan),
            "base_sha": "",
            "head_sha": conductor_mod._head_sha(repo),
            "ci_entrypoint_kind": "override",
            "ci_cmd": "echo ci",
            "repo_root": str(repo),
            "plan_id": plan_id,
            "request_written_at_unix": written_at,
        },
        "ci_parity_request_written_at": written_at,
        "ci_parity_dispatched": False,
        "ci_parity_missing_resume_count": 0,
        "plan_id": plan_id,
        "state_author": "claude",
        "stall_signatures": [],
        "stall_count": 0,
    }
    state.update(overrides)
    sp.write_text(json.dumps(state))
    return plan_id


def test_ci_parity_missing_counter_resets_on_non_absent_outcome(repo):
    """absent → stale → absent → absent → absent (handback on the 3rd post-reset)."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )

    def resume() -> tuple[str, dict]:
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
        return r.status, r.state

    # Absent (1st).
    status, state = resume()
    assert status == "awaiting_ci_parity"
    assert state["ci_parity_missing_resume_count"] == 1

    # Stale: write a result file with plan_id mismatch — preflight ignores AND
    # resets the missing counter to 0.
    stale_payload = _ci_parity_report("ffffffffffff", written_at, "passed")
    _write_ci_parity_result(result_path, stale_payload)
    status, state = resume()
    assert status == "awaiting_ci_parity"
    assert state["ci_parity_missing_resume_count"] == 0

    # Remove the stale file so the next resume sees absent again.
    result_path.unlink()

    # Three consecutive absent observations post-reset → handback at the 3rd.
    status, state = resume()
    assert status == "awaiting_ci_parity"
    assert state["ci_parity_missing_resume_count"] == 1

    status, state = resume()
    assert status == "awaiting_ci_parity"
    assert state["ci_parity_missing_resume_count"] == 2

    status, state = resume()
    assert status == "blocked"
    assert "3 resume attempts" in (state.get("blocker") or "")


def test_ci_parity_missing_counter_resets_on_consume(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )

    def resume() -> tuple[str, dict]:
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
        return r.status, r.state

    # absent, absent
    status, state = resume()
    assert state["ci_parity_missing_resume_count"] == 1
    status, state = resume()
    assert state["ci_parity_missing_resume_count"] == 2

    # consume: write a valid result file.
    payload = _ci_parity_report(plan_id, written_at, "passed")
    _write_ci_parity_result(result_path, payload)
    status, state = resume()
    assert status == "complete"
    assert state["ci_parity_missing_resume_count"] == 0


# ---------------------------------------------------------------------------
# Result-file robustness sub-cases
# ---------------------------------------------------------------------------


def test_ci_parity_result_file_present_and_valid_consumes(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    _write_ci_parity_result(
        result_path, _ci_parity_report(plan_id, written_at, "passed")
    )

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
    assert r.status == "complete"
    # File moved to .consumed-<unix>.json — active file gone.
    assert not result_path.exists()
    consumed = list(
        (repo / ".conduct").glob(f"ci-parity-result-{plan_id}.consumed-*.json")
    )
    assert consumed, "expected consumed result file on disk"


def test_ci_parity_stale_result_file_rejected(repo):
    """plan_id mismatch → preflight ignores, re-emits awaiting_ci_parity."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    # plan_id intentionally wrong.
    _write_ci_parity_result(
        result_path, _ci_parity_report("0" * 12, written_at, "passed")
    )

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
    assert result_path.exists()  # stale file is preserved (just ignored)


def test_ci_parity_stale_by_timestamp_result_file_rejected(repo):
    """mtime older than state's ci_parity_request_written_at → stale."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    request_written_at = (
        time.time() + 60
    )  # state says "request was written in the future"
    plan_id = _seed_awaiting_state(repo, plan, request_written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    # File reports the (correct) request_written_at but mtime is now (< state).
    # The mismatch in request_written_at also triggers stale.
    _write_ci_parity_result(
        result_path, _ci_parity_report(plan_id, time.time() - 120, "passed")
    )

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


def test_ci_parity_stale_by_request_written_at_mismatch(repo):
    """request_written_at_unix mismatch between file and state → stale."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    state_written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, state_written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    # File reports a different request_written_at.
    _write_ci_parity_result(
        result_path,
        _ci_parity_report(plan_id, state_written_at - 999, "passed"),
    )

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


def test_ci_parity_wrong_command_run_is_stale(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    _write_ci_parity_result(
        result_path,
        _ci_parity_report(
            plan_id,
            written_at,
            "passed",
            command_run="wrong command",
        ),
    )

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
    assert r.state["ci_parity_missing_resume_count"] == 0


def test_ci_parity_injected_wrong_command_is_schema_error(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    spawn = _scripted_spawner("passed", command_run="wrong command")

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


def test_ci_parity_malformed_result_file_handback(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    # Write garbage that the parser will reject.
    _write_ci_parity_result(result_path, "{not valid json")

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
    assert r.status == "schema_error"
    assert result_path.exists()  # malformed file is preserved for inspection


# Extra report values, as raw JSON text, x whether conduct can store the report
# whole: Python's parser accepts all of them, but strict JSON readers refuse
# NaN, infinities and a lone surrogate escape (jq rejects a lone high one).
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


def _ci_parity_report_with(plan_id: str, written_at: float, raw_extra: str) -> str:
    text = _ci_parity_report(plan_id, written_at, "passed")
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
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    _write_ci_parity_result(
        result_path, _ci_parity_report_with(plan_id, written_at, raw_extra)
    )
    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=StubSpawner(repo),
        test_runner=StubTestRunner(),
        ci_cmd="echo ci",
        resume=True,
    )
    r = conduct(opts)
    _strict_state(repo, plan)
    if storable:
        assert r.status == "complete"
        assert not result_path.exists()
    else:
        assert r.status == "schema_error"
        assert "malformed" in r.summary
        assert result_path.exists()


@pytest.mark.parametrize(
    ("raw_extra", "storable"), _CI_PARITY_EXTRAS.values(), ids=list(_CI_PARITY_EXTRAS)
)
def test_ci_parity_injected_report_conduct_cannot_store_is_schema_error(
    repo, lock_counter, raw_extra, storable
):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    def spawn(req: CIParitySpawnRequest) -> str:
        text = _ci_parity_report_with(
            req.plan_id, req.request_written_at_unix, raw_extra
        )
        return text.replace(
            '"command_run": "echo ci"', f'"command_run": "{req.ci_cmd}"'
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


def _report_with_written_at(plan_id: str, raw: str) -> str:
    text = _ci_parity_report(plan_id, 0, "passed")
    return text.replace(
        '"request_written_at_unix": 0,', f'"request_written_at_unix": {raw},'
    )


@pytest.mark.parametrize(
    ("raw", "outcome"), _WRITTEN_AT_SPACE.values(), ids=list(_WRITTEN_AT_SPACE)
)
def test_ci_parity_result_file_written_at_space(repo, raw, outcome):
    """No report timestamp makes a resume raise: one no finite float holds
    is malformed and kept, any other number is consumed only when it equals
    the request's, and a stale one stays stale on the next resume."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    _write_ci_parity_result(
        result_path,
        _report_with_written_at(plan_id, raw.replace("{w}", repr(written_at))),
    )
    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=StubSpawner(repo),
        test_runner=StubTestRunner(),
        ci_cmd="echo ci",
        resume=True,
    )
    r = conduct(opts)
    _strict_state(repo, plan)
    if outcome == "malformed":
        assert r.status == "schema_error"
        assert "malformed" in r.summary
        assert result_path.exists()
    elif outcome == "stale":
        assert r.status == "awaiting_ci_parity"
        assert conduct(opts).status == "awaiting_ci_parity"
        assert result_path.exists()
    else:
        assert r.status == "complete"
        assert not result_path.exists()


@pytest.mark.parametrize(
    ("raw", "outcome"), _WRITTEN_AT_SPACE.values(), ids=list(_WRITTEN_AT_SPACE)
)
def test_ci_parity_injected_report_written_at_space(repo, lock_counter, raw, outcome):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")

    def spawn(req: CIParitySpawnRequest) -> str:
        text = _report_with_written_at(
            req.plan_id, raw.replace("{w}", repr(req.request_written_at_unix))
        )
        return text.replace(
            '"command_run": "echo ci"', f'"command_run": "{req.ci_cmd}"'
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
def test_ci_parity_stored_request_written_at_space(repo, stored):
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
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    _write_ci_parity_result(
        result_path, _ci_parity_report(plan_id, written_at, "passed")
    )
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
    assert result_path.exists()


def test_ci_parity_result_file_symlink_is_schema_error(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )
    result_path.parent.mkdir(parents=True, exist_ok=True)
    result_path.symlink_to(repo / "README.md")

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

    assert r.status == "schema_error"
    assert "unreadable" in r.summary


def test_ci_parity_missing_result_file_at_resume_counter_increments(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    _seed_awaiting_state(repo, plan, written_at)

    def resume_once(**options):
        return conduct(
            ConductOptions(
                plan_path=plan,
                repo_root=repo,
                spawn=StubSpawner(repo),
                test_runner=StubTestRunner(),
                ci_cmd="echo ci",
                resume=True,
                **options,
            )
        )

    r1 = resume_once()
    assert r1.status == "awaiting_ci_parity"
    assert r1.state["ci_parity_missing_resume_count"] == 1
    r2 = resume_once()
    assert r2.state["ci_parity_missing_resume_count"] == 2
    r3 = resume_once(autonomous=True, no_tests=True)
    assert r3.status == "blocked"
    assert "3 resume attempts" in (r3.state.get("blocker") or "")
    assert shlex.split(r3.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(plan),
        "--autonomous",
        "--no-tests",
        "--skip-ci-parity",
        "--ci-cmd",
        "echo ci",
    ]


def test_ci_parity_resume_during_awaiting_without_result_file(repo):
    """Idempotent re-emit when --resume hits awaiting + missing file."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    _seed_awaiting_state(repo, plan, written_at)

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
    assert r.request is not None
    assert r.request["request_written_at_unix"] == written_at


def test_ci_parity_non_resume_against_awaiting_hard_fails(repo):
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    _seed_awaiting_state(repo, plan, written_at)

    r = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=StubSpawner(repo),
            test_runner=StubTestRunner(),
            ci_cmd="echo ci",
            # NOT resume=True
        )
    )
    assert r.status == "blocked"
    assert "awaiting_ci_parity" in (r.summary or "")
    assert "--resume" in (r.summary or "")


def test_ci_parity_atomic_write_survives_tmp_cleanup(repo):
    """Partial write before os.replace → preflight sees absent (not corrupt)."""
    plan = _scratch_plan(repo, _plan_with_phases(1))
    written_at = time.time()
    plan_id = _seed_awaiting_state(repo, plan, written_at)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )

    # Simulate: a tmp file landed but the rename never happened. The adapter's
    # contract is that callers either see the final file or no file — and any
    # tmp residue must not be picked up by preflight.
    result_path.parent.mkdir(parents=True, exist_ok=True)
    leftover_tmp = result_path.with_name(
        result_path.name + f".tmp-12345-{int(time.time())}"
    )
    leftover_tmp.write_text("{")  # corrupt-looking residue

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
    # Preflight sees the active result_path as absent and re-emits.
    assert r.status == "awaiting_ci_parity"
    assert r.state["ci_parity_missing_resume_count"] == 1


def test_ci_parity_absent_active_but_matching_consumed_recovers(repo):
    """TOCTOU recovery: orchestrator consumed file already, no active file."""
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
    assert r.status == "complete"
    assert r.state["ci_parity_dispatched"] is True


# ---------------------------------------------------------------------------
# Test/production code-path parity
# ---------------------------------------------------------------------------


def _normalised_state_for_diff(state: dict) -> dict:
    """Strip fields that legitimately differ between the two paths (e.g. mtime-
    derived markers, last_summary phrasing variants) so the remaining fields
    are byte-identical when both paths consume the same scripted report.
    """
    out = dict(state)
    # ci_parity_request_written_at and request payload depend on dispatch time
    # — keep them but the test seeds the same written_at on both sides.
    out.pop("resume_base_sha", None)
    out.pop("_internal", None)
    return out


def test_ci_parity_injection_and_result_file_paths_share_consume_code(
    repo, tmp_path_factory
):
    """Identical scripted report through both consume paths → byte-identical
    state mutations on the ci_parity_* fields and on status.
    """
    # Path A: injection (synchronous spawner consumes inline).
    repo_a = repo
    plan_a = _scratch_plan(repo_a, _plan_with_phases(1), name="a.md")
    spawner_a = StubSpawner(repo_a)
    _wire_normal_phase(spawner_a, "1")
    runner_a = StubTestRunner(queue=[_passing()])

    # Capture the dispatched request so Path B uses the same written_at.
    captured_a: list[CIParitySpawnRequest] = []

    def spawn_a(req: CIParitySpawnRequest) -> str:
        captured_a.append(req)
        return _ci_parity_report(
            req.plan_id,
            req.request_written_at_unix,
            "passed",
            summary="ok",
            command_run="echo ci",
            head_sha=req.head_sha,
        )

    result_a = conduct(
        ConductOptions(
            plan_path=plan_a,
            repo_root=repo_a,
            spawn=spawner_a,
            test_runner=runner_a,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn_a,
        )
    )
    assert result_a.status == "complete"

    # Path B: production result file.
    repo_b = tmp_path_factory.mktemp("repo_b")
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
    runner_b = StubTestRunner(queue=[_passing()])

    r1 = conduct(
        ConductOptions(
            plan_path=plan_b,
            repo_root=repo_b,
            spawn=spawner_b,
            test_runner=runner_b,
            autonomous=True,
            ci_cmd="echo ci",
        )
    )
    assert r1.status == "awaiting_ci_parity"
    plan_id_b = r1.request["plan_id"]
    written_at_b = r1.request["request_written_at_unix"]

    result_path_b = _ci_parity_result_path(
        ConductOptions(plan_path=plan_b, repo_root=repo_b, spawn=lambda r: ""),
        plan_id_b,
    )
    _write_ci_parity_result(
        result_path_b,
        _ci_parity_report(
            plan_id_b,
            written_at_b,
            "passed",
            summary="ok",
            command_run="echo ci",
            head_sha=r1.request["head_sha"],
        ),
    )

    r2 = conduct(
        ConductOptions(
            plan_path=plan_b,
            repo_root=repo_b,
            spawn=spawner_b,
            test_runner=runner_b,
            autonomous=True,
            ci_cmd="echo ci",
            resume=True,
        )
    )
    assert r2.status == "complete"

    # Compare the post-consume ci_parity_* fields. Both consume paths flow
    # through _consume_ci_parity_result, so these MUST match.
    a = result_a.state
    b = r2.state
    for key in ("status", "ci_parity_dispatched", "ci_parity_missing_resume_count"):
        assert a[key] == b[key], (key, a.get(key), b.get(key))
    # The reports compare equal modulo plan_id / written_at (which obviously
    # differ between repos). Strip those.
    rep_a = dict(a["ci_parity_result"])
    rep_b = dict(b["ci_parity_result"])
    assert rep_a.pop("head_sha") == captured_a[0].head_sha
    assert rep_b.pop("head_sha") == r1.request["head_sha"]
    rep_a.pop("plan_id")
    rep_b.pop("plan_id")
    rep_a.pop("request_written_at_unix")
    rep_b.pop("request_written_at_unix")
    assert rep_a == rep_b
    # last_summary is set from the same source.
    assert a["last_summary"] == b["last_summary"]


# ---------------------------------------------------------------------------
# Adapter invariant — result file always written through _write_ci_parity_result
# ---------------------------------------------------------------------------


def test_ci_parity_result_write_path_uses_adapter(repo, monkeypatch):
    """The ci-parity result file is written via _write_ci_parity_result →
    _atomic_write_result_file, and NOT via _safe_write_text directly.
    """
    plan = _scratch_plan(repo, _plan_with_phases(1))
    plan_id = _compute_cross_runtime_plan_id(plan)
    result_path = _ci_parity_result_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""),
        plan_id,
    )

    write_calls: list[Path] = []
    atomic_calls: list[Path] = []
    safe_write_calls: list[Path] = []

    real_atomic = conductor_mod._atomic_write_result_file
    real_safe = conductor_mod._safe_write_text
    real_adapter = conductor_mod._write_ci_parity_result

    def fake_adapter(path: Path, text: str) -> None:
        write_calls.append(Path(path))
        real_adapter(path, text)

    def fake_atomic(path: Path, text: str) -> None:
        atomic_calls.append(Path(path))
        real_atomic(path, text)

    def fake_safe_write(path: Path, text: str) -> None:
        safe_write_calls.append(Path(path))
        real_safe(path, text)

    monkeypatch.setattr(conductor_mod, "_write_ci_parity_result", fake_adapter)
    monkeypatch.setattr(conductor_mod, "_atomic_write_result_file", fake_atomic)
    monkeypatch.setattr(conductor_mod, "_safe_write_text", fake_safe_write)

    # Drive the full cycle: dispatch → orchestrator-write → consume.
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
        )
    )
    assert r1.status == "awaiting_ci_parity"

    # Orchestrator writes the result through the adapter.
    conductor_mod._write_ci_parity_result(
        result_path,
        _ci_parity_report(plan_id, r1.request["request_written_at_unix"], "passed"),
    )

    spawner2 = StubSpawner(repo)
    _wire_normal_phase(spawner2, "1")
    r2 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner2,
            test_runner=StubTestRunner(),
            autonomous=True,
            ci_cmd="echo ci",
            resume=True,
        )
    )
    assert r2.status == "complete"

    # _write_ci_parity_result was called on the result-file path.
    assert any(p == result_path for p in write_calls), write_calls
    # _atomic_write_result_file was called for the same path.
    assert any(p == result_path for p in atomic_calls), atomic_calls
    # _safe_write_text was NOT called on the result-file path directly — only
    # on its tmp sibling via the adapter, and on state-file writes elsewhere.
    direct_result_writes = [p for p in safe_write_calls if p == result_path]
    assert direct_result_writes == [], direct_result_writes


# ---------------------------------------------------------------------------
# Miscellaneous acceptance
# ---------------------------------------------------------------------------


def test_max_phases_default_resolves_to_phases_plus_one(repo, lock_counter):
    plan = _scratch_plan(repo, _plan_with_phases(2))
    spawner = StubSpawner(repo)
    for label in ("1", "2"):
        _wire_normal_phase(spawner, label)
    runner = StubTestRunner(queue=[_passing(), _passing()])
    spawn = _scripted_spawner("passed")

    # max_phases=None must resolve to len(phases)+1 = 3 — so 2 phases walk
    # under the cap and the gate fires.
    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo ci",
            ci_parity_spawn=spawn,
            max_phases=None,
        )
    )
    assert result.status == "complete"
    assert len(result.state["completed_phases"]) == 2


def test_incompatible_with_pre_vn_loader_passes_on_falsy_values(repo):
    """``incompatible_with_pre_vN: false`` / 0 → loader must NOT hard-fail."""
    from conductor import _load_or_init_state

    plan = _scratch_plan(repo, _plan_with_phases(1))
    opts = ConductOptions(
        plan_path=plan, repo_root=repo, spawn=lambda r: "", resume=True
    )
    sp = _state_path(opts)
    sp.parent.mkdir(parents=True, exist_ok=True)

    for falsy in (False, 0):
        sp.write_text(
            json.dumps(
                {
                    "plan_path": str(plan),
                    "schema_version": 2,
                    "completed_phases": [],
                    "iteration_count": 0,
                    "incompatible_with_pre_vN": falsy,
                }
            )
        )
        # Must not raise.
        state = _load_or_init_state(opts)
        assert state["plan_path"] == str(plan)


def test_ci_parity_resume_different_plan_id_unaffected(repo, tmp_path_factory):
    """Two distinct plans on disk; one awaiting; resume against the OTHER plan
    must not consume / interact with the first one's request.
    """
    plan_a = _scratch_plan(repo, _plan_with_phases(1), name="a.md")
    written_at = time.time()
    _seed_awaiting_state(repo, plan_a, written_at)

    # A second, independent plan in the same repo.
    plan_b = _scratch_plan(repo, _plan_with_phases(1), name="b.md")
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])

    # Walk plan B once — should complete its phase without touching plan A's
    # awaiting state.
    r = conduct(
        ConductOptions(
            plan_path=plan_b,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
        )
    )
    # plan B has no autonomous → after phase 1 it hands back.
    assert r.status == "awaiting_user"

    # Plan A's state file untouched: still in awaiting_ci_parity.
    opts_a = ConductOptions(
        plan_path=plan_a, repo_root=repo, spawn=lambda r: "", resume=True
    )
    sp_a = _state_path(opts_a)
    state_a = json.loads(sp_a.read_text())
    assert state_a["status"] == "awaiting_ci_parity"
    assert state_a["ci_parity_request"]["request_written_at_unix"] == written_at


def test_ci_parity_prompt_placeholder_rendering(repo):
    """A fully-populated CIParitySpawnRequest can substitute every placeholder.

    The CI-parity prompt template lives at ``plugins/skein/skills/conduct/ci-parity-prompt.md``.
    Substituting each ``{{NAME}}`` with the matching request field must remove
    every ``{{`` substring from the rendered output.
    """
    prompt_path = Path(__file__).resolve().parent.parent / "ci-parity-prompt.md"
    template = prompt_path.read_text()
    # The plan documents these as the placeholders supported by the template.
    assert "{{PLAN_PATH}}" in template
    assert "{{BASE_SHA}}" in template
    assert "{{HEAD_SHA}}" in template
    assert "{{CI_ENTRYPOINT_KIND}}" in template
    assert "{{CI_CMD}}" in template
    assert "{{REPO_ROOT}}" in template
    assert "{{PLAN_ID}}" in template
    assert "{{REQUEST_WRITTEN_AT_UNIX}}" in template

    req = CIParitySpawnRequest(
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
    # Each value appears at least once in the rendered output.
    for value in (
        req.plan_path,
        req.base_sha,
        req.head_sha,
        req.ci_entrypoint_kind,
        req.ci_cmd,
        req.repo_root,
        req.plan_id,
    ):
        assert value in rendered, value


def test_ci_parity_legacy_post_consume_resume_no_redispatch(repo):
    """Legacy non-autonomous: after the gate has consumed, a further --resume
    does NOT re-dispatch (guarded by state["ci_parity_dispatched"]).
    """
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])
    spawn = _scripted_spawner("passed")

    # First invocation: walks phase 1 then hands back (non-autonomous).
    r1 = conduct(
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
    assert r1.status == "awaiting_user"
    assert len(spawn.captured) == 0

    # Resume: phases complete → gate fires, consumes.
    r2 = conduct(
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
    assert r2.status == "complete"
    assert len(spawn.captured) == 1

    # Resume again: must NOT re-dispatch.
    r3 = conduct(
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
    assert r3.status == "complete"
    assert len(spawn.captured) == 1  # NO second call


def test_ci_parity_cicmd_override_during_resume_keeps_request_stable(repo):
    """After dispatch, a --resume with a different --ci-cmd must not mutate the
    persisted in-flight ci_parity_request payload.
    """
    plan = _scratch_plan(repo, _plan_with_phases(1))
    spawner = StubSpawner(repo)
    _wire_normal_phase(spawner, "1")
    runner = StubTestRunner(queue=[_passing()])

    # Dispatch with detected entrypoint = "make ci".
    _seed_makefile(repo)
    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
        )
    )
    assert r1.status == "awaiting_ci_parity"
    original_cmd = r1.request["ci_cmd"]
    original_written_at = r1.request["request_written_at_unix"]

    # Resume with a different --ci-cmd; no result file. Request must be stable.
    r2 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=True,
            ci_cmd="echo override",
            resume=True,
        )
    )
    assert r2.status == "awaiting_ci_parity"
    assert r2.state["ci_parity_request"]["ci_cmd"] == original_cmd
    assert (
        r2.state["ci_parity_request"]["request_written_at_unix"] == original_written_at
    )


def _plan_with_progress(repo: Path, progress: list[str], body: str = "") -> Path:
    """A reviewed plan whose ``## Progress`` sits below the marker."""
    plan = _scratch_plan(repo, body or _plan_with_phases(2))
    with plan.open("a") as handle:
        handle.write("\n## Progress\n\n" + "".join(f"{line}\n" for line in progress))
    return plan


# (phase 2 unfinished, resume, skip) -> status. A ci-parity request stands
# only while every phase is done; an unticked phase withdraws it on a resume
# or a skip, so the phase runs before any complete.
_AWAITING_WINDOW_CELLS = {
    "done-resume": (False, True, False, "awaiting_ci_parity"),
    "done-resume-skip": (False, True, True, "complete"),
    "done-fresh": (False, False, False, "blocked"),
    "done-fresh-skip": (False, False, True, "complete"),
    "open-resume": (True, True, False, "awaiting_user"),
    "open-resume-skip": (True, True, True, "awaiting_user"),
    "open-fresh": (True, False, False, "blocked"),
    "open-fresh-skip": (True, False, True, "awaiting_user"),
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
    assert r.status == expected
    ran_phase_two = len(r.state.get("completed_phases") or []) == 2
    assert ran_phase_two == (expected == "awaiting_user")
    if ran_phase_two:
        assert "ci_parity_request" not in r.state
        assert not r.state.get("ci_parity_dispatched")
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
    spawn = _scripted_spawner("passed")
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
    _seed_awaiting_state(
        repo,
        plan,
        time.time(),
        completed_phases=[
            {"index": 0, "label": "1", "title": "Phase 1", "commit_sha": "abc"}
        ],
    )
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
# resumes that gate. A failed phase validation never records its phase.
_GATE_SPACE_STATUSES = ("awaiting_ci_parity", "ci_failed", "awaiting_user")


def _gate_space_expected(window, resume, skip, status, validation):
    if window == "prefix-error":
        return "blocked"
    if window == "done":
        if status == "awaiting_ci_parity":
            if skip:
                return "complete"
            return "awaiting_ci_parity" if resume else "blocked"
        if skip or status == "awaiting_user":
            return "complete"
        return "awaiting_ci_parity"
    if status == "awaiting_ci_parity" and not (resume or skip):
        return "blocked"
    return "awaiting_user"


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
    title = "Renamed" if window == "prefix-error" else "Phase 1"
    overrides: dict = {
        "status": status,
        "completed_phases": [
            {"index": 0, "label": "1", "title": title, "commit_sha": "abc"}
        ],
    }
    if status == "ci_failed":
        overrides |= {"ci_parity_dispatched": True, "blocker": "ci-parity failed"}
    elif status == "awaiting_user":
        overrides |= {"ci_parity_request": None, "ci_parity_request_written_at": None}
    _seed_awaiting_state(repo, plan, time.time(), **overrides)
    sp = _state_path(ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: ""))
    seeded = sp.read_text()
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
    expected = _gate_space_expected(window, resume, skip, status, validation)
    if expected == "awaiting_user" and validation == "validation-failed":
        assert "validation failed" in r.summary
    assert r.status == expected, r.summary
    recorded = r.state.get("completed_phases") or []
    ran_phase_two = any(entry.get("label") == "2" for entry in recorded)
    assert ran_phase_two == (
        expected == "awaiting_user" and validation == "validation-ok"
    )
    if r.status == "complete":
        assert window == "done" or ran_phase_two
    if window == "prefix-error":
        assert not spawner.calls
        if status in ("awaiting_ci_parity", "ci_failed"):
            kept = ("status", "blocker", "ci_parity_request", "ci_parity_dispatched")
            saved = json.loads(sp.read_text())
            assert {k: saved.get(k) for k in kept} == {
                k: json.loads(seeded).get(k) for k in kept
            }
        else:
            assert json.loads(sp.read_text())["status"] == "blocked"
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
    return json.loads(conductor_mod._state_path(opts).read_text())


@pytest.mark.parametrize("gate", ["passed", "skipped", "not requested"])
def test_a_required_app_check_holds_the_run_open(repo, gate):
    options = {
        "passed": {"ci_parity_spawn": _scripted_spawner("passed")},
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
    _, result = _app_check_run(repo, field, ci_parity_spawn=_scripted_spawner("passed"))
    assert result.status == "complete"
    assert ("unknown App Check value" in capsys.readouterr().err) == (
        "requierd" in field
    )


def test_a_fix_after_a_failed_app_check_goes_through_ci_again(repo):
    opts, waiting = _app_check_run(repo, "**App Check**: required")
    assert waiting.status == "awaiting_ci_parity"
    old = waiting.request
    path = conductor_mod._ci_parity_result_path(opts, old["plan_id"])
    report = _ci_parity_report(
        old["plan_id"],
        old["request_written_at_unix"],
        "passed",
        command_run="echo ci",
        head_sha=old["head_sha"],
    )
    conductor_mod._write_ci_parity_result(path, report)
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
    attempt_id, _ = conductor_mod.start_app_check(
        opts, _saved(opts)["app_check"]["attempt_id"]
    )
    outcome, _, reason = (problem or "passed").partition(": ")
    conductor_mod.finish_app_check(
        opts, attempt_id, outcome, reason if problem else None
    )


def _new_head(repo: Path) -> None:
    _git(["commit", "--allow-empty", "-qm", "new HEAD"], repo)


def _killed_ci(_request) -> str:
    raise InterruptedError("the session died before the gate wrote its request")


def _add_phase(opts: ConductOptions) -> None:
    added = _plan_with_phases(2).partition("- [ ] task 1")[2]
    _edit_plan(opts, "- [ ] task 1", "- [ ] task 1" + added)
    _wire_normal_phase(opts.spawn, "2")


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
        ci_parity_spawn=_scripted_spawner("passed", head_sha="wrong"),
    )
    assert "head_sha mismatch" in waiting.summary
    saved = _saved(opts)
    assert saved["status"] == "awaiting_ci_parity"
    assert saved["blocker"] is None


def test_ci_missing_report_clears_blocker_left_by_old_dispatch(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    conductor_mod._persist_state(opts, _saved(opts) | {"blocker": "app check pending"})

    assert "file absent" in _resume(opts).summary
    saved = _saved(opts)
    assert saved["status"] == "awaiting_ci_parity"
    assert saved["blocker"] is None


def test_ci_owed_after_a_failed_app_check_survives_a_blocked_resume(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_spawner("passed")
    )
    _record(opts, "failed: blank page")
    _new_head(repo)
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
        repo, "**App Check:** required", ci_parity_spawn=_scripted_spawner("passed")
    )
    _record(opts, "failed: blank page")
    _new_head(repo)
    with pytest.raises(InterruptedError):
        _resume(opts, ci_parity_spawn=_killed_ci)
    saved = _saved(opts)
    assert saved.get("ci_parity_request") is None
    assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    resumed = _resume(opts)
    assert resumed.status == "awaiting_ci_parity"
    assert resumed.request["ci_cmd"] == "echo ci"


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
    "gate", [{"skip_ci_parity": True}, {"ci_parity_spawn": _scripted_spawner("passed")}]
)
def test_a_field_corrected_after_the_run_holds_it_open(repo, gate):
    opts, result = _app_check_run(repo, "**App Check:** requierd", **gate)
    assert result.status == "complete"
    _edit_plan(opts, "requierd", "required")
    assert _resume(opts).next_action == "run_app_check"
    assert _saved(opts)["status"] == "awaiting_user"


def test_ci_requested_after_a_passed_app_check_does_not_reopen_it(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    _record(opts)
    done = _resume(
        opts,
        run_ci_parity=True,
        ci_cmd="echo ci",
        ci_parity_spawn=_scripted_spawner("passed"),
    )
    assert done.status == "complete"


def test_an_open_app_check_outlives_another_blocker(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    state = _saved(opts)
    state["blocker"] = "review-gauntlet stopped"
    conductor_mod._persist_state(opts, state)
    assert _resume(opts).next_action == "run_app_check"


def test_a_fix_after_failed_ci_needs_the_app_check_again(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    _resume(opts)
    _record(opts)
    gate = {"run_ci_parity": True, "ci_cmd": "echo ci"}
    failed = _resume(opts, ci_parity_spawn=_scripted_spawner("failed"), **gate)
    assert failed.status == "ci_failed"
    fixed = _resume(opts, ci_parity_spawn=_scripted_spawner("passed"), **gate)
    assert fixed.next_action == "run_app_check"


def test_a_failed_ci_gate_that_was_skipped_is_not_owed(repo):
    opts, failed = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_spawner("failed")
    )
    assert failed.status == "ci_failed"
    assert _resume(opts, skip_ci_parity=True).next_action == "run_app_check"
    assert _resume(opts).next_action == "run_app_check"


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
        ci_parity_spawn=_scripted_spawner("failed"),
    )
    assert failed.status == "ci_failed"
    retry = _resume(opts)
    assert retry.status == "awaiting_ci_parity"
    assert retry.request["ci_cmd"] == "echo different ci"
    assert retry.request != failed.state["ci_parity_request"]


def test_passed_ci_is_reused_for_an_open_app_check_at_the_same_head(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_spawner("passed")
    )
    _record(opts, "could not run: no display")
    request = _saved(opts)["ci_parity_request"]
    resumed = _resume(opts)
    assert resumed.next_action == "run_app_check"
    assert resumed.state["ci_parity_request"] == request


def test_new_head_needs_a_new_app_check_pass(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    _record(opts)
    _new_head(repo)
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
    assert conductor_mod.parse_app_check(header) == expected


def test_app_check_ignores_field_in_unsigned_workspace():
    text = (
        "# Plan\n<!-- reviewed: 2026-12-30 @ "
        + "a" * 40
        + " -->\n**App Check:** required\n## Progress\n"
    )
    assert conductor_mod.parse_app_check(text) == "none"


@pytest.mark.parametrize(
    ("heading", "expected"), [("## Objective", "none"), ("   ## Objective", "required")]
)
def test_app_check_ignores_field_below_the_first_heading(heading, expected):
    assert (
        conductor_mod.parse_app_check(f"# Plan\n{heading}\n**App Check:** required")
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
        ("passed", "same command", "app check"),
        ("passed", "head", "new request"),
        ("passed", "command", "new request"),
        ("passed", "unfinished", "debt before phase"),
        ("skipped", "head", "app check"),
        ("never requested", "same", "app check"),
        ("debt only", "same", "new request"),
        ("debt only", "skip", "app check"),
    ],
)
def test_app_check_ci_debt_table(repo, gate, change, expected):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    if gate in {"pending", "failed", "schema error", "passed", "debt only"}:
        spawn = {
            "failed": _scripted_spawner("failed"),
            "schema error": lambda _: "invalid worker report",
            "passed": _scripted_spawner("passed"),
        }.get(gate)
        _resume(opts, run_ci_parity=True, ci_cmd="echo ci", ci_parity_spawn=spawn)
    elif gate == "skipped":
        _resume(opts, skip_ci_parity=True)

    if gate == "debt only":
        _new_head(repo)
        with pytest.raises(InterruptedError):
            _resume(opts, ci_parity_spawn=_killed_ci)
        assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    before = _saved(opts)
    old_request = before.get("ci_parity_request")
    flags = {}
    if change == "head":
        _new_head(repo)
    elif change in {"command", "same command"}:
        flags["ci_cmd"] = "echo other ci" if change == "command" else "echo ci"
    elif change == "skip":
        flags["skip_ci_parity"] = True
    elif change == "unfinished":
        _add_phase(opts)
        flags["max_phases"] = 1

    resumed = _resume(opts, **flags)
    saved = _saved(opts)
    if expected == "app check":
        assert resumed.next_action == "run_app_check"
        assert "ci_parity_owed" not in saved
        if gate == "passed":
            assert saved["ci_parity_request"] == old_request
    else:
        expected_debt = {"ci_cmd": flags.get("ci_cmd", "echo ci")}
        assert saved["ci_parity_owed"] == expected_debt
        if expected == "debt before phase":
            assert resumed.status == "blocked"
            assert saved.get("ci_parity_request") is None
        else:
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
    conductor_mod._persist_state(opts, state)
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
    attempt_id, _ = conductor_mod.start_app_check(opts, old_id)
    before = _saved(opts)
    _new_head(repo)
    with pytest.raises(ValueError, match="run the app check again"):
        conductor_mod.finish_app_check(opts, attempt_id, "passed")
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
        conductor_mod.finish_app_check(opts, offer, "passed")
    attempt, _ = conductor_mod.start_app_check(opts, offer)
    with pytest.raises(ValueError, match="no longer owns"):
        conductor_mod.start_app_check(opts, offer)
    if interruption in {"abort", "restart"}:
        assert conductor_mod.abort_run(opts).status == "aborted"
    if interruption == "restart":
        opts.plan_path.write_text("# Scratch\n**App Check:** required\n")
        write_marker(opts.plan_path)
        assert conduct(opts).next_action == "run_app_check"
    elif interruption == "resume":
        assert _resume(opts).next_action == "run_app_check"
    elif interruption == "finish":
        conductor_mod.finish_app_check(opts, attempt, "passed")
    path = _state_path(opts)
    before = path.read_bytes() if path.exists() else None
    with pytest.raises(ValueError, match="no longer"):
        conductor_mod.finish_app_check(opts, attempt, "failed", "stale result")
    with pytest.raises(ValueError, match="no longer"):
        conductor_mod.start_app_check(opts, offer)
    assert (path.read_bytes() if path.exists() else None) == before


@pytest.mark.parametrize("operation", ["start", "finish"])
def test_app_check_recorder_uses_conduct_lock(repo, operation):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt = held.state["app_check"]["attempt_id"]
    if operation == "finish":
        attempt, _ = conductor_mod.start_app_check(opts, attempt)
    path = _state_path(opts)
    before = path.read_bytes()
    with (
        conductor_mod.StateLock(path.with_suffix(path.suffix + ".lock")),
        pytest.raises(conductor_mod.LockError),
    ):
        if operation == "start":
            conductor_mod.start_app_check(opts, attempt)
        else:
            conductor_mod.finish_app_check(opts, attempt, "passed")
    assert path.read_bytes() == before


@pytest.mark.parametrize("gate", ["passed", "never requested", "skipped"])
def test_phase_start_saves_running_and_withdraws_old_ci_request(repo, gate):
    if gate == "passed":
        opts, _ = _app_check_run(
            repo,
            "**App Check:** required",
            ci_parity_spawn=_scripted_spawner("passed"),
        )
    else:
        opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
        held = _resume(opts, skip_ci_parity=gate == "skipped")
        assert held.next_action == "run_app_check"
    _record(opts)
    assert bool(_saved(opts).get("ci_parity_skipped")) == (gate == "skipped")
    _new_head(repo)
    _add_phase(opts)
    spawn = opts.spawn

    def observe_phase(request):
        if request.role == "implementer":
            saved = _saved(opts)
            assert (saved["status"], saved["blocker"]) == ("running", None)
            assert not conductor_mod.app_check_passed(saved)
            assert "ci_parity_skipped" not in saved
            assert saved.get("ci_parity_request") is None
            assert saved.get("ci_parity_result") is None
            assert not saved.get("ci_parity_dispatched")
            if gate == "passed":
                assert saved["ci_parity_owed"] == {"ci_cmd": "echo ci"}
        return spawn(request)

    result = _resume(opts, spawn=observe_phase, autonomous=gate == "passed")
    if gate == "passed":
        assert result.status == "awaiting_ci_parity"
        assert (
            result.request["head_sha"]
            == result.state["completed_phases"][-1]["commit_sha"]
        )
    else:
        assert result.status == "awaiting_user"
        assert _resume(opts).next_action == "run_app_check"


def test_phase_added_to_a_finished_plan_starts_as_running_without_the_field(repo):
    opts, _ = _app_check_run(repo, "", autonomous=False)
    assert _resume(opts).status == "complete"
    _add_phase(opts)
    spawn = opts.spawn
    seen = []

    def observe_phase(request):
        seen.append((_saved(opts)["status"], _saved(opts)["blocker"]))
        return spawn(request)

    assert _resume(opts, spawn=observe_phase).status == "awaiting_user"
    assert set(seen) == {("running", None)}


def test_a_void_pass_is_never_saved_as_complete(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert _resume(opts).next_action == "run_app_check"
    _record(opts)
    assert _saved(opts)["status"] == "complete"
    _new_head(repo)
    with pytest.raises(InterruptedError):
        _resume(opts, run_ci_parity=True, ci_cmd="echo ci", ci_parity_spawn=_killed_ci)
    assert _saved(opts)["status"] == "running"


def test_skip_before_an_added_phase_clears_the_ci_debt_once_it_takes_effect(repo):
    opts, _ = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=_scripted_spawner("passed")
    )
    _record(opts)
    _add_phase(opts)
    for skip in (False, True):
        blocked = _resume(opts, max_phases=1, skip_ci_parity=skip)
        assert blocked.status == "blocked"
        assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    done = _resume(opts, autonomous=True, skip_ci_parity=True)
    assert done.next_action == "run_app_check"
    assert "ci_parity_owed" not in _saved(opts)


def test_ci_result_for_a_head_that_moved_cannot_offer_the_app_check(repo):
    ci_pass = _scripted_spawner("passed")

    def move_head(request):
        _new_head(repo)
        return ci_pass(request)

    opts, stopped = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=move_head
    )
    assert stopped.status == "blocked"
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    assert _resume(opts).status == "awaiting_ci_parity"


@pytest.mark.parametrize("gate", ["passed", "schema_error", "blocked"])
def test_ci_request_of_an_older_head_is_not_reused_after_an_added_phase(repo, gate):
    spawn = {
        "passed": _scripted_spawner("passed"),
        "schema_error": lambda _: "invalid worker report",
        "blocked": None,
    }[gate]
    opts, done = _app_check_run(repo, "", ci_parity_spawn=spawn)
    if gate == "blocked":
        for _ in range(3):
            done = _resume(opts)
    assert done.status == ("complete" if gate == "passed" else gate)
    old = done.state["ci_parity_request"]
    _add_phase(opts)
    again = _resume(opts, autonomous=True, ci_cmd="echo ci")
    assert again.status == "awaiting_ci_parity"
    assert again.request["head_sha"] != old["head_sha"]


@pytest.mark.parametrize("gate", ["passed", "skipped"])
def test_a_settled_gate_returns_to_the_app_check_under_a_phase_cap(repo, gate):
    options = {
        "passed": {"ci_parity_spawn": _scripted_spawner("passed")},
        "skipped": {"skip_ci_parity": True},
    }[gate]
    opts, _ = _app_check_run(repo, "**App Check:** required", **options)
    _record(opts, "could not run: no display")
    assert _resume(opts, max_phases=1).next_action == "run_app_check"


def test_ci_skipped_before_the_field_was_corrected_is_not_owed(repo):
    opts, failed = _app_check_run(
        repo, "**App Check:** requierd", ci_parity_spawn=_scripted_spawner("failed")
    )
    assert failed.status == "ci_failed"
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    _edit_plan(opts, "requierd", "required")
    assert _resume(opts).next_action == "run_app_check"
    assert "ci_parity_owed" not in _saved(opts)
    assert _saved(opts)["ci_parity_skipped"] is True


def test_user_can_disable_an_open_app_check(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    _edit_plan(opts, "**App Check:** required", "**App Check:** none")
    assert _resume(opts).status == "complete"
    assert "app_check" not in _saved(opts)
    with pytest.raises(ValueError, match="no longer owns"):
        conductor_mod.finish_app_check(opts, attempt, "passed")


def test_unreviewed_edit_cannot_disable_an_open_app_check(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    before = _saved(opts)
    opts.plan_path.write_text(opts.plan_path.read_text().replace("required", "none"))
    assert _resume(opts).status == "preflight_fail"
    assert _saved(opts) == before


def test_documented_app_check_commands_preserve_problem_text(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    skill_dir = Path(conductor_mod.__file__).parent
    protocol = (skill_dir / "references/app-check.md").read_text()
    start, finish = re.findall(r"```bash\n(.*?)```", protocol, re.DOTALL)
    reason = (
        "a filename with 'quotes', `printf expanded`, "
        "$(printf expanded)\nAPP_CHECK_RESULT\nand a newline"
    )
    # A module of the checked repository must not stand in for conduct's own.
    (repo / "conductor.py").write_text("raise SystemExit('wrong conductor')\n")

    def run(block: str, **values: str) -> str:
        for placeholder, value in values.items():
            old = f"{placeholder}='<"
            assert old in block
            line = next(ln for ln in block.splitlines() if ln.startswith(old))
            block = block.replace(line, f"{placeholder}={shlex.quote(value)}")
        return subprocess.run(
            ["bash", "-c", "set -e\n" + block],
            cwd=repo,
            check=True,
            capture_output=True,
            text=True,
            env={**os.environ, "CLAUDE_PLUGIN_ROOT": str(skill_dir.parents[1])},
        ).stdout.strip()

    plan = str(opts.plan_path)
    # Each command is its own Bash call, so the ID must reach the output.
    offer = held.state["app_check"]["attempt_id"]
    attempt, head, path = run(start, PLAN_PATH=plan, APP_CHECK_ID=offer).splitlines()
    assert Path(path) == conductor_mod.app_check_result_path(repo, attempt)
    assert attempt == _saved(opts)["app_check"]["attempt_id"] != offer
    assert head == _saved(opts)["app_check"]["head_sha"]
    Path(path).write_text(json.dumps({"outcome": "failed", "reason": reason}))
    output = run(finish, PLAN_PATH=plan, APP_CHECK_ID=attempt)
    assert f"failed: {reason}" in output
    assert "Run: /conduct --resume" in output
    assert _saved(opts)["app_check"]["result"] == f"failed: {reason}"
    assert (repo / ".conduct/app-check/.gitignore").read_text() == "*\n"
    _git(["check-ignore", "-q", ".conduct/app-check/x"], repo)

    offer = _resume(opts).state["app_check"]["attempt_id"]
    attempt, _, path = run(start, PLAN_PATH=plan, APP_CHECK_ID=offer).splitlines()
    Path(path).write_text(json.dumps({"outcome": "passed"}))
    output = run(finish, PLAN_PATH=plan, APP_CHECK_ID=attempt)
    assert _saved(opts)["status"] == "complete"
    assert output and "Next:" not in output


def test_app_check_handoffs_cover_fresh_conduct_and_fan_out():
    skill_dir = Path(conductor_mod.__file__).parent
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
    assert conductor_mod.parse_app_check(header) == "required"
    warning = capsys.readouterr().err
    assert bool(warning) == (other != "required")
    if warning:
        required_line = 2 if "\n" not in wrapper else 3
        assert f"line 1: {other!r}" in warning
        assert f"line {required_line}: 'required'" in warning


@pytest.mark.parametrize(
    "prefix",
    ["> ", ">", "1. ", "2) ", "* ", "+ ", "- [ ] ", "- [x] ", "### ", "> 1. - [X] "],
)
def test_app_check_field_is_read_behind_markdown_prefixes(prefix, capsys):
    header = f"{prefix}**App Check:** required\n**App Check:** required"
    assert conductor_mod.parse_app_check(header.partition("\n")[0]) == "required"
    assert capsys.readouterr().err == ""


@pytest.mark.parametrize(
    "line",
    [
        "App Check: required",
        "*App Check:* required",
        "***App Check:*** required",
        "__App Check:__ required",
        "`App Check`: required",
        "**App-Check:** required",
        "**App Check** required",
        "**App Check** = required",
        "### App Check",
        "| App Check: required |",
        "| `App Check` | required |",
        "<!-- **App Check:** required -->",
        "~~**App Check:** required~~",
    ],
)
def test_a_nonstandard_app_check_field_warns_with_its_line(line, capsys):
    conductor_mod.parse_app_check(f"# Plan\n\n{line}\n")
    warning = capsys.readouterr().err
    assert "nonstandard App Check field on line 3" in warning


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
    assert conductor_mod.parse_app_check(f"# Plan\n{line}\n") == "none"
    assert capsys.readouterr().err == ""


@pytest.mark.parametrize("fill", [" ", " -", " *", " _"])
def test_a_long_app_check_line_is_read_in_linear_time(fill):
    started = time.perf_counter()
    conductor_mod.parse_app_check(f"# Plan\nApp Check{fill * 40000}x\n")
    assert time.perf_counter() - started < 2


def test_inline_comment_opener_does_not_hide_required_field():
    assert conductor_mod.parse_app_check(
        "Explain `<!--`.\n**App Check:** required"
    ) == ("required")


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
            conductor_mod,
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
                conductor_mod, "detect_ci_entrypoint", lambda *a, **kw: None
            )
        spawn = {
            "failed": _scripted_spawner("failed"),
            "schema error": lambda _: "bad report",
            "current pass": _scripted_spawner("passed"),
            "old pass": _scripted_spawner("passed"),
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
            conductor_mod._write_ci_parity_result(
                conductor_mod._ci_parity_result_path(opts, req["plan_id"]), report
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
            _new_head(repo)

    state = _saved(opts)
    head = _git(["rev-parse", "HEAD"], repo).stdout.strip()
    if check == "absent":
        state.pop("app_check", None)
    elif check == "passed":
        state["app_check"].update(result="passed", head_sha=head)
    conductor_mod._persist_state(opts, state)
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
    owed = state.get("ci_parity_owed")
    assert bool(owed) == (gate not in {"none", "current pass", "old pass", "skipped"})
    if route == "cap":
        if gate in {"outstanding", "wrong head", "missing head"}:
            assert resumed.status == "awaiting_ci_parity"
        elif check == "turned off" and owed:
            # Without the field the gate goes before the phase cap.
            assert resumed.status == (
                "blocked" if gate == "no entrypoint" else "awaiting_ci_parity"
            )
            assert "max_phases" not in (saved["blocker"] or "")
        elif check in {"absent", "open"} and gate in {"current pass", "skipped"}:
            assert resumed.next_action == "run_app_check"
        else:
            assert saved["blocker"] == "max_phases ceiling hit (1)"
        if owed:
            assert saved["ci_parity_owed"] == owed
        return
    if check == "turned off" and (route == "skip" or not owed):
        assert resumed.status == (
            "awaiting_ci_parity" if route == "run" else "complete"
        )
        assert "ci_parity_owed" not in saved
        return
    retry = route != "skip" and (
        gate not in {"none", "current pass", "skipped"}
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
    protocol = (
        Path(conductor_mod.__file__).parent / "references/app-check.md"
    ).read_text()
    assert protocol.count("git rev-parse HEAD") == 2
    assert protocol.count("git status --porcelain") == 2
    assert "could not run: HEAD changed" in protocol
    assert "Do not switch commits" in protocol
    assert "file-write tool" in protocol
    assert "result-<attempt_id>.json" in protocol
    assert "app-check/result.json" not in protocol
    assert "APP_CHECK_RESULT" not in protocol
    assert "mkdir -p .conduct/app-check" not in protocol
    assert protocol.count("CLAUDE_PLUGIN_ROOT: not set") == 2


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


@pytest.mark.parametrize("saved_pass", [False, True])
def test_ci_acceptance_offers_only_the_accepted_head(repo, monkeypatch, saved_pass):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    request = waiting.request
    conductor_mod._write_ci_parity_result(
        conductor_mod._ci_parity_result_path(opts, request["plan_id"]),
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
    read_head = conductor_mod._head_sha
    reads = 0

    def move_after_comparison(root):
        nonlocal reads
        sha = read_head(root)
        reads += 1
        # The first read of a resume is the phase baseline, the second decides.
        if reads == 2:
            _new_head(repo)
        return sha

    monkeypatch.setattr(conductor_mod, "_head_sha", move_after_comparison)
    held = _resume(opts)
    assert reads == 2
    assert held.next_action == "run_app_check"
    assert held.state["app_check"]["head_sha"] == request["head_sha"]
    with pytest.raises(ValueError, match="HEAD changed"):
        conductor_mod.start_app_check(opts, held.state["app_check"]["attempt_id"])
    assert _resume(opts).status == "awaiting_ci_parity"


def test_recorder_preserves_checked_head_if_it_moves_during_save(repo, monkeypatch):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, checked_head = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    persist = conductor_mod._persist_state

    def move_head_before_saving(options, state):
        _new_head(repo)
        persist(options, state)

    with monkeypatch.context() as context:
        context.setattr(conductor_mod, "_persist_state", move_head_before_saving)
        assert (
            conductor_mod.finish_app_check(opts, attempt, "passed").status == "complete"
        )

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
    monkeypatch.setattr(conductor_mod, "uuid4", lambda: SimpleNamespace(hex="0" * 32))
    path = repo / dangerous_path
    target = repo / "symlink-target"
    if path.is_dir():
        path.rename(target)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix == ".json" or path.name == ".gitignore":
            target.write_text("keep\n")
        else:
            target.mkdir()
    path.symlink_to(target, target_is_directory=target.is_dir())
    with pytest.raises(conductor_mod.UnsafeConductPathError):
        conductor_mod.start_app_check(opts, held.state["app_check"]["attempt_id"])
    if target.is_file():
        assert target.read_text() == "keep\n"


def test_start_app_check_keeps_existing_ignore_rule(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    with (repo / ".git/info/exclude").open("a") as exclude:
        exclude.write("\n/.conduct/app-check/\n")
    conductor_mod.start_app_check(opts, held.state["app_check"]["attempt_id"])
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
    conductor_mod._persist_state(opts, _saved(opts) | {"status": "complete"})
    assert "ci_parity_skipped" not in _saved(opts)
    _edit_plan(opts, "**App Check:** none", "**App Check:** required")
    assert _resume(opts).status == "awaiting_ci_parity"
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}


def test_legacy_ci_debt_survives_skip_requested_before_unfinished_phase(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    assert waiting.status == "awaiting_ci_parity"
    state = _saved(opts)
    del state["app_check"]
    conductor_mod._persist_state(opts, state)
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
        {"ci_parity_spawn": _scripted_spawner("passed")}
        if gate == "passed"
        else {"skip_ci_parity": True}
    )
    opts, held = _app_check_run(repo, "**App Check:** required", **options)
    assert held.next_action == "run_app_check"
    _record(opts)
    capped = _resume(opts, max_phases=1)
    assert capped.status == "blocked"
    assert capped.state["blocker"] == "max_phases ceiling hit (1)"
    assert conductor_mod.app_check_passed(capped.state)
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
        assert conductor_mod.app_check_passed(state)

    monkeypatch.setattr(conductor_mod, "detect_ci_entrypoint", no_entrypoint)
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
    conductor_mod._persist_state(opts, state)
    attempt, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    with pytest.raises(TypeError):
        conductor_mod.finish_app_check(opts, attempt)
    before = _saved(opts)
    if stored is None:
        with pytest.raises(ValueError):
            conductor_mod.finish_app_check(opts, attempt, outcome, reason)
        assert _saved(opts) == before
        return
    result = conductor_mod.finish_app_check(opts, attempt, outcome, reason)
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


def test_a_superseded_session_writes_only_its_own_result(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    first, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    held = _resume(opts)
    second, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    first_path, second_path = (
        conductor_mod.app_check_result_path(repo, attempt)
        for attempt in (first, second)
    )
    second_path.write_text(json.dumps({"outcome": "failed", "reason": "blank page"}))
    first_path.write_text(json.dumps({"outcome": "passed"}))

    def finish(attempt: str):
        result = conductor_mod.read_app_check_result(repo, attempt)
        return conductor_mod.finish_app_check(opts, attempt, **result)

    with pytest.raises(ValueError, match="no longer owns"):
        finish(first)
    assert finish(second).status == "awaiting_user"
    assert _saved(opts)["app_check"]["result"] == "failed: blank page"
    assert first_path.exists()
    with pytest.raises(ValueError, match="invalid app check attempt ID"):
        conductor_mod.read_app_check_result(repo, "../state")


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
    attempt, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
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
        result = conductor_mod.finish_app_check(opts, attempt, outcome, "app problem")
        assert result.status == "awaiting_user"
        assert _saved(opts)["app_check"]["result"] == f"{outcome}: app problem"
    elif edit in {"none", "below marker", "lifecycle values"}:
        assert (
            conductor_mod.finish_app_check(opts, attempt, outcome).status == "complete"
        )
    else:
        before = conductor_mod._state_path(opts).read_bytes()
        with pytest.raises(
            ValueError,
            match=r"^plan changed since the app check was offered; use --resume$",
        ):
            conductor_mod.finish_app_check(opts, attempt, outcome)
        assert conductor_mod._state_path(opts).read_bytes() == before
        if edit == "field removed":
            resumed = _resume(opts)
            assert (resumed.status, resumed.summary) == (
                "preflight_fail",
                "stale review marker",
            )
            assert conductor_mod._state_path(opts).read_bytes() == before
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
    conductor_mod._persist_state(opts, state)
    plan.write_text(plan.read_text().replace(masked, unmasked))
    if resume:
        _edit_plan(opts, "# Scratch", "# Revised")
        masked = compute_plan_hash(plan)

    held = conductor_mod.conduct(replace(opts, resume=resume, skip_ci_parity=True))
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
    held = conductor_mod.conduct(opts)
    assert held.next_action == "run_app_check"
    attempt, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    before = conductor_mod._state_path(opts).read_bytes()
    plan.write_text(plan.read_text().replace("- [x] Phase 2:", "- [ ] Phase 2:"))
    with pytest.raises(
        ValueError, match=r"^plan phases changed or are unfinished; use --resume$"
    ):
        conductor_mod.finish_app_check(opts, attempt, "passed")
    assert conductor_mod._state_path(opts).read_bytes() == before


@pytest.mark.parametrize("plan_edit", ["add phase", "rename phase"])
@pytest.mark.parametrize("outcome", ["passed", "failed", "could not run"])
def test_app_check_pass_refuses_signed_phase_edits(repo, plan_edit, outcome):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    attempt, _ = conductor_mod.start_app_check(
        opts, held.state["app_check"]["attempt_id"]
    )
    if plan_edit == "add phase":
        first = "- [ ] task 1"
        _edit_plan(opts, first, first + _plan_with_phases(2).partition(first)[2])
    else:
        _edit_plan(opts, "Phase 1", "Phase One")
    assert conductor_mod.marker_is_stale(opts.plan_path) is False

    if outcome != "passed":
        result = conductor_mod.finish_app_check(opts, attempt, outcome, "app problem")
        assert result.status == "awaiting_user"
        assert _saved(opts)["app_check"]["result"] == f"{outcome}: app problem"
        return

    before = conductor_mod._state_path(opts).read_bytes()
    with pytest.raises(
        ValueError,
        match=r"^plan changed since the app check was offered; use --resume$",
    ):
        conductor_mod.finish_app_check(opts, attempt, outcome)
    assert conductor_mod._state_path(opts).read_bytes() == before
    if plan_edit == "add phase":
        _wire_normal_phase(opts.spawn, "2")
        resumed = _resume(opts, autonomous=True, skip_ci_parity=True)
        assert len(resumed.state["completed_phases"]) == 2
        assert resumed.next_action == "run_app_check"


def test_a_reviewed_run_keeps_the_marker_refresh_for_other_edits(repo):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    text = opts.plan_path.read_text()
    opts.plan_path.write_text(text.replace("# Scratch", "# Changed scratch"))
    lock = conductor_mod._state_lock(opts)
    with lock, pytest.raises(conductor_mod.LockError):
        _resume(opts)
    # Another session holds the run, so its marker is not touched.
    assert conductor_mod.marker_is_stale(opts.plan_path)
    assert _resume(opts).next_action == "run_app_check"
    assert not conductor_mod.marker_is_stale(opts.plan_path)


def test_skip_without_the_field_still_refreshes_the_marker_on_resume(repo):
    opts, waiting = _app_check_run(repo, "")
    assert waiting.status == "awaiting_ci_parity"
    text = opts.plan_path.read_text()
    opts.plan_path.write_text(text.replace("# Scratch", "# Changed scratch"))
    assert conduct(replace(opts, skip_ci_parity=True)).status == "preflight_fail"
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    assert _saved(opts)["ci_parity_skipped"] is True


@pytest.mark.parametrize("gate", ["failed", "schema error"])
def test_a_skip_under_an_open_app_check_is_not_held_back_by_a_phase_cap(repo, gate):
    spawn = _scripted_spawner("failed") if gate == "failed" else lambda _: "bad report"
    opts, _ = _app_check_run(repo, "**App Check:** required", ci_parity_spawn=spawn)
    held = _resume(opts, skip_ci_parity=True, max_phases=1)
    assert held.next_action == "run_app_check"
    assert "ci_parity_owed" not in _saved(opts)


def test_a_skip_before_an_added_phase_keeps_the_phase_cap_without_the_field(repo):
    opts, done = _app_check_run(repo, "", skip_ci_parity=True)
    assert done.status == "complete"
    _add_phase(opts)
    assert _resume(opts).status == "awaiting_user"
    assert "ci_parity_skipped" not in _saved(opts)
    capped = _resume(opts, run_ci_parity=True, ci_cmd="echo ci", max_phases=1)
    assert capped.state["blocker"] == "max_phases ceiling hit (1)"
    assert _resume(opts).status == "complete"
    # The skip covered the commit before the added phase.
    rerun = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert rerun.status == "awaiting_ci_parity"


def test_a_first_gate_without_the_field_goes_before_the_phase_cap(repo):
    opts, _ = _app_check_run(repo, "", autonomous=False)
    gate = {"run_ci_parity": True, "ci_cmd": "echo ci", "max_phases": 1}
    assert _resume(opts, **gate).status == "awaiting_ci_parity"


@pytest.mark.parametrize("resume", [False, True])
def test_a_plan_edit_during_the_health_check_is_not_used(repo, resume):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    assert held.next_action == "run_app_check"
    before = _state_path(opts).read_bytes()

    def edit():
        text = opts.plan_path.read_text()
        opts.plan_path.write_text(text.replace("required", "none"))

    result = conduct(replace(opts, resume=resume, lint_check=edit))
    assert (result.status, result.summary) == (
        "preflight_fail",
        "plan changed during preflight",
    )
    assert _state_path(opts).read_bytes() == before


@pytest.mark.parametrize("change", ["edit", "delete"])
def test_a_plan_edit_before_the_marker_refresh_is_not_signed(repo, monkeypatch, change):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    text = opts.plan_path.read_text().replace("# Scratch", "# Revised")
    opts.plan_path.write_text(text)
    refresh = conductor_mod.write_marker

    def edit_first(path):
        if change == "delete":
            opts.plan_path.unlink()
        else:
            opts.plan_path.write_text(text.replace("required", "none"))
        return refresh(path)

    monkeypatch.setattr(conductor_mod, "write_marker", edit_first)
    assert _resume(opts).summary == "plan changed during preflight"
    if change == "edit":
        assert conductor_mod.marker_is_stale(opts.plan_path) is True
        assert "**App Check:** none" in opts.plan_path.read_text()


def test_turning_the_app_check_off_keeps_the_ci_debt(repo, monkeypatch):
    monkeypatch.setattr(conductor_mod, "detect_ci_entrypoint", lambda *a, **kw: None)
    opts, blocked = _app_check_run(repo, "**App Check:** required", ci_cmd=None)
    assert blocked.status == "blocked"
    _edit_plan(opts, "**App Check:** required", "**App Check:** none")
    assert _resume(opts).status == "blocked"
    assert "app_check" not in _saved(opts)
    retried = _resume(opts, ci_cmd="echo ci")
    assert retried.status == "awaiting_ci_parity"
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    assert "ci_parity_owed" not in _saved(opts)


class _Interrupted(BaseException):
    pass


@pytest.mark.parametrize("gate", ["autonomous", "run_ci_parity"])
def test_ci_debt_is_in_every_save_of_a_run_that_asks_for_the_gate(
    repo, monkeypatch, gate
):
    persist = conductor_mod._persist_state
    body = _plan_with_phases(1).replace(
        "# Scratch\n", "# Scratch\n\n**App Check:** required\n"
    )
    plan = _scratch_plan(repo, body)
    start = _git(["rev-parse", "HEAD"], repo).stdout.strip()

    def run(stop_after: int | None):
        """Run the only phase, and stop after save number ``stop_after``."""
        saves = 0

        def save(options, state):
            nonlocal saves
            persist(options, state)
            saves += 1
            assert _saved(options)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
            if saves == stop_after:
                raise _Interrupted

        spawner = StubSpawner(repo)
        _wire_normal_phase(spawner, "1")
        opts = ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
            ci_cmd="echo ci",
            **{gate: True},
        )
        with monkeypatch.context() as patch:
            patch.setattr(conductor_mod, "_persist_state", save)
            if stop_after is None:
                conduct(opts)
            else:
                with pytest.raises(_Interrupted):
                    conduct(opts)
        return opts, saves

    opts, total = run(None)
    assert total > 2
    for stop_after in range(1, total + 1):
        assert conductor_mod.abort_run(opts).status == "aborted"
        _git(["reset", "-q", "--hard", start], repo)
        opts, _ = run(stop_after)
        resumed = _resume(opts)
        if len(resumed.state["completed_phases"]) == 1 and resumed.request is None:
            resumed = _resume(opts)
        assert resumed.status == "awaiting_ci_parity", stop_after
        assert resumed.request["ci_cmd"] == "echo ci"


def test_ci_debt_is_in_the_copy_of_a_legacy_state_file(repo, monkeypatch):
    opts, _ = _app_check_run(repo, "**App Check:** required", autonomous=False)
    legacy = _saved(opts)
    for key in ("app_check", "state_author"):
        legacy.pop(key, None)
    _state_path(opts).unlink()
    conductor_mod._legacy_state_path(opts).write_text(json.dumps(legacy))
    persist = conductor_mod._persist_state

    def stop_after_first_save(options, state):
        persist(options, state)
        raise _Interrupted

    with monkeypatch.context() as patch:
        patch.setattr(conductor_mod, "_persist_state", stop_after_first_save)
        with pytest.raises(_Interrupted):
            _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert _resume(opts).request["ci_cmd"] == "echo ci"


def test_a_plan_without_the_field_never_gets_ci_debt(repo, monkeypatch):
    persist = conductor_mod._persist_state

    def save(options, state):
        persist(options, state)
        assert "ci_parity_owed" not in state

    monkeypatch.setattr(conductor_mod, "_persist_state", save)
    opts, failed = _app_check_run(repo, "", ci_parity_spawn=_scripted_spawner("failed"))
    assert failed.status == "ci_failed"
    assert _resume(opts, ci_cmd="echo ci").status == "awaiting_ci_parity"
    assert _resume(opts, skip_ci_parity=True).status == "complete"


def test_a_skipped_request_is_not_owed_after_an_added_phase(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** requierd")
    assert waiting.status == "awaiting_ci_parity"
    assert _resume(opts, skip_ci_parity=True).status == "complete"
    assert _saved(opts)["ci_parity_request"] == waiting.request
    _edit_plan(opts, "requierd", "required")
    _add_phase(opts)
    assert _resume(opts, max_phases=1).status == "blocked"
    assert "ci_parity_owed" not in _saved(opts)
    assert _resume(opts).status == "awaiting_user"
    assert _resume(opts).next_action == "run_app_check"


def test_a_new_ci_request_replaces_a_skip_before_dispatch(repo, monkeypatch):
    opts, _ = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    persist = conductor_mod._persist_state

    def stop_after_first_save(options, state):
        persist(options, state)
        raise _Interrupted

    with monkeypatch.context() as patch:
        patch.setattr(conductor_mod, "_persist_state", stop_after_first_save)
        with pytest.raises(_Interrupted):
            _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert "ci_parity_skipped" not in _saved(opts)
    assert _resume(opts).request["ci_cmd"] == "echo ci"


def _report_for(request: dict, *, status: str = "passed", **extra) -> str:
    return _ci_parity_report(
        request["plan_id"],
        request["request_written_at_unix"],
        status,
        command_run=request["ci_cmd"],
        **extra,
    )


@pytest.mark.parametrize("route", ["result file", "injected"])
@pytest.mark.parametrize(
    ("head", "mismatch"),
    [({}, "head_sha missing"), ({"head_sha": "0" * 40}, "head_sha mismatch")],
)
def test_a_report_for_another_commit_is_ignored(repo, route, head, mismatch):
    spawn = None
    if route == "injected":

        def spawn(req):
            return _report_for(vars(req), **head)

    opts, result = _app_check_run(
        repo, "**App Check:** required", ci_parity_spawn=spawn
    )
    if route == "result file":
        path = _ci_parity_result_path(opts, result.request["plan_id"])
        _write_ci_parity_result(path, _report_for(result.request, **head))
        result = _resume(opts)
    assert (result.status, result.next_action) == (
        "awaiting_ci_parity",
        "dispatch_ci_parity",
    )
    assert mismatch in result.summary
    assert _saved(opts)["ci_parity_owed"] == {"ci_cmd": "echo ci"}
    assert _saved(opts)["ci_parity_request"] == result.request


def test_a_consumed_report_for_another_commit_is_not_recovered(repo):
    opts, waiting = _app_check_run(repo, "**App Check:** required")
    path = _ci_parity_result_path(opts, waiting.request["plan_id"])
    path.with_name(path.stem + ".consumed-1.json").write_text(
        _report_for(waiting.request, head_sha="0" * 40)
    )
    assert "file absent" in _resume(opts).summary


def test_a_report_without_a_head_finishes_a_plan_without_the_field(repo):
    opts, waiting = _app_check_run(repo, "")
    _write_ci_parity_result(
        _ci_parity_result_path(opts, waiting.request["plan_id"]),
        _report_for(waiting.request),
    )
    assert _resume(opts).status == "complete"


def test_a_ci_report_head_must_be_a_string(repo):
    _, result = _app_check_run(
        repo, "", ci_parity_spawn=_scripted_spawner("passed", head_sha=7)
    )
    assert result.status == "schema_error"
    assert "head_sha must be a string" in result.summary


@pytest.mark.parametrize("field", ["", "**App Check:** required"])
def test_ci_does_not_start_for_a_commit_that_head_left(repo, field):
    opts, waiting = _app_check_run(repo, field, ci_cmd="touch ci-ran")
    _new_head(repo)
    with pytest.raises(ValueError, match="HEAD does not match the CI parity request"):
        conductor_mod.run_ci_parity(waiting.request)
    assert not (repo / "ci-ran").exists()
    assert not _ci_parity_result_path(opts, waiting.request["plan_id"]).exists()
    assert _resume(opts).status == "awaiting_ci_parity"
    conductor_mod.run_ci_parity(conductor_mod.load_ci_parity_request(opts))
    done = _resume(opts)
    assert done.status == ("awaiting_user" if field else "complete")


@pytest.mark.parametrize("field", ["", "**App Check:** required"])
@pytest.mark.parametrize(
    "result", ["absent", "passed", "failed", "malformed", "consumed"]
)
def test_a_resume_asks_for_ci_again_when_head_moved(repo, field, result):
    opts, waiting = _app_check_run(repo, field)
    request = waiting.request
    path = _ci_parity_result_path(opts, request["plan_id"])
    status = result if result == "failed" else "passed"
    report = _report_for(request, status=status, head_sha=request["head_sha"])
    if result == "malformed":
        path.write_text("not a report")
    elif result == "consumed":
        path.with_name(path.stem + ".consumed-1.json").write_text(report)
    elif result != "absent":
        _write_ci_parity_result(path, report)
    _new_head(repo)
    again = _resume(opts)
    assert (again.status, again.next_action) == (
        "awaiting_ci_parity",
        "dispatch_ci_parity",
    )
    saved = _saved(opts)
    assert saved["ci_parity_request"] == again.request
    assert again.request["head_sha"] == conductor_mod._head_sha(repo)
    assert (
        saved["ci_parity_request_written_at"]
        == again.request["request_written_at_unix"]
        != request["request_written_at_unix"]
    )
    assert saved["ci_parity_missing_resume_count"] == 0
    assert saved["blocker"] is None


def test_a_gate_reopened_after_missing_results_asks_for_head(repo):
    opts, _ = _app_check_run(repo, "")
    assert [_resume(opts).status for _ in range(3)][-1] == "blocked"
    _new_head(repo)
    again = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    assert again.status == "awaiting_ci_parity", again.summary
    assert again.request["head_sha"] == conductor_mod._head_sha(repo)


@pytest.mark.parametrize("change", ["HEAD", "command"])
def test_without_resume_a_waiting_gate_keeps_its_request(repo, change):
    opts, _ = _app_check_run(repo, "**App Check:** required")
    before = _state_path(opts).read_bytes()
    if change == "HEAD":
        _new_head(repo)
    else:
        opts = replace(opts, ci_cmd="echo other")
    result = conduct(opts)
    assert result.status == "blocked"
    assert "state shows awaiting_ci_parity" in result.summary
    assert _state_path(opts).read_bytes() == before


@pytest.mark.parametrize("skip", [False, True])
def test_a_phase_prefix_block_keeps_the_ci_that_was_asked_for(repo, skip):
    opts, held = _app_check_run(repo, "**App Check:** required", autonomous=False)
    assert held.status == "awaiting_user"
    text = opts.plan_path.read_text()
    assert "### Phase 1: Phase 1" in text
    opts.plan_path.write_text(
        text.replace("### Phase 1: Phase 1", "### Phase 1: Renamed")
    )
    blocked = _resume(
        opts, run_ci_parity=True, ci_cmd="echo asked", skip_ci_parity=skip
    )
    assert blocked.summary.startswith("completed phase prefix no longer matches")
    opts.plan_path.write_text(text)
    resumed = _resume(opts, ci_cmd=None)
    if skip:
        assert resumed.next_action == "run_app_check"
        assert "ci_parity_owed" not in _saved(opts)
    else:
        assert resumed.status == "awaiting_ci_parity"
        assert resumed.request["ci_cmd"] == "echo asked"


@pytest.mark.parametrize(("code", "status"), [(0, "passed"), (3, "failed")])
def test_ci_output_that_is_not_utf8_still_gets_a_report(repo, code, status):
    _, waiting = _app_check_run(repo, "", ci_cmd=f"printf 'caf\\351\\n'; exit {code}")
    path = conductor_mod.run_ci_parity(waiting.request)
    report = conductor_mod._parse_ci_parity_report(path.read_text())
    assert report["status"] == status
    assert report["last_2000_bytes_of_output"] == "caf\ufffd\n"


def test_app_check_evidence_is_ignored_when_only_json_was(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    (repo / ".git/info/exclude").write_text("*.json\n")
    conductor_mod.start_app_check(opts, held.state["app_check"]["attempt_id"])
    (repo / ".conduct/app-check/shot.png").write_text("")
    _git(["check-ignore", "-q", ".conduct/app-check/shot.png"], repo)


@pytest.mark.parametrize(
    ("line", "value"),
    [
        ("**App Check:** required later", "required"),
        ("| App Check | required later |", "required"),
        ("| App Check | none later |", "none"),
    ],
)
def test_text_after_an_app_check_value_is_reported(line, value, capsys):
    assert conductor_mod.parse_app_check(f"# Plan\n{line}\n") == value
    assert "unknown App Check value (line 2: '" in capsys.readouterr().err


@pytest.mark.parametrize(
    "line",
    [
        "| **App Check** | required |",
        "**App Check:** required <!-- none | required -->",
        "**App Check:** `required` (needs a browser)",
    ],
)
def test_a_remark_after_an_app_check_value_is_silent(line, capsys):
    assert conductor_mod.parse_app_check(f"# Plan\n{line}\n") == "required"
    assert capsys.readouterr().err == ""


def test_run_preflight_reports_a_held_lock_and_an_unsafe_path(repo):
    opts, _ = _app_check_run(repo, "")
    with conductor_mod._state_lock(opts):
        held = conductor_mod.run_preflight(opts)
    assert (held.status, held.summary) == (
        "preflight_fail",
        "conduct state is locked",
    )
    assert held.diagnostic
    assert conductor_mod.run_preflight(opts) is None
    (repo / ".conduct").rename(repo / "moved")
    (repo / ".conduct").symlink_to(repo / "moved")
    unsafe = conductor_mod.run_preflight(opts)
    assert (unsafe.status, unsafe.summary) == (
        "preflight_fail",
        "unsafe conduct state path",
    )


@pytest.mark.parametrize("timeout", [None, 17.0])
def test_ci_runner_has_no_default_time_limit(repo, monkeypatch, timeout):
    _, waiting = _app_check_run(repo, "")
    calls = []

    def run(command, *, timeout, cwd):
        calls.append((command, timeout, cwd))
        return _passing()

    monkeypatch.setattr(conductor_mod, "run_tests", run)
    options = {} if timeout is None else {"timeout": timeout}
    conductor_mod.run_ci_parity(waiting.request, **options)
    assert calls == [("echo ci", timeout, repo)]


@pytest.mark.parametrize(
    "scenario", ["passes", "fails", "moves HEAD", "no plugin root", "skipped"]
)
def test_documented_ci_command_runs_the_live_request(repo, monkeypatch, scenario):
    command = {
        "moves HEAD": "git commit --allow-empty -qm 'CI moved HEAD'",
        "fails": "exit 3",
    }.get(scenario, """printf '%s\\n' "path=$PYTHONPATH" 'text "$HOME"'""")
    opts, waiting = _app_check_run(repo, "**App Check:** required", ci_cmd=command)
    if scenario == "skipped":
        assert _resume(opts, skip_ci_parity=True).next_action == "run_app_check"
    skill_dir = Path(conductor_mod.__file__).parent
    reference = (skill_dir / "references/ci-parity.md").read_text()
    (block,) = re.findall(r"^```bash\n(.*?)^```", reference, re.DOTALL | re.MULTILINE)
    assert "'<plan path>'" in block
    block = block.replace("'<plan path>'", shlex.quote(str(opts.plan_path)))
    (repo / "conductor.py").write_text("raise SystemExit('wrong conductor')\n")
    monkeypatch.setenv("PYTHONPATH", "/the/repo/own/path")
    monkeypatch.setenv("CLAUDE_PLUGIN_ROOT", str(skill_dir.parents[1]))
    if scenario == "no plugin root":
        monkeypatch.delenv("CLAUDE_PLUGIN_ROOT")
    result = subprocess.run(
        ["bash", "-c", block], cwd=repo, capture_output=True, text=True, check=False
    )
    result_path = _ci_parity_result_path(opts, waiting.request["plan_id"])
    refused = {
        "moves HEAD": "HEAD changed during CI parity; no result was written",
        "no plugin root": "CLAUDE_PLUGIN_ROOT: not set",
        "skipped": "no pending CI parity request for this plan; use --resume",
    }.get(scenario)
    if refused:
        assert result.returncode != 0
        assert refused in result.stderr
        assert not result_path.exists()
        return
    assert result.returncode == 0, result.stderr
    assert Path(result.stdout.strip()) == result_path
    report = conductor_mod._parse_ci_parity_report(result_path.read_text())
    assert report["command_run"] == command
    assert report["head_sha"] == waiting.request["head_sha"]
    if scenario == "fails":
        assert _resume(opts).status == "ci_failed"
        return
    # The checkout's CI must not import conduct's modules.
    assert report["last_2000_bytes_of_output"] == (
        'path=/the/repo/own/path\ntext "$HOME"\n'
    )
    assert _resume(opts).next_action == "run_app_check"


def test_start_app_check_never_changes_an_existing_ignore_file(repo):
    opts, held = _app_check_run(repo, "**App Check:** required", skip_ci_parity=True)
    ignore = repo / ".conduct/app-check/.gitignore"
    ignore.parent.mkdir()
    before = _saved(opts)
    attempt = held.state["app_check"]["attempt_id"]
    for rules in ("*.log\n", "*.log\nresult-*.json\n"):
        ignore.write_text(rules)
        with pytest.raises(ValueError, match=re.escape(str(ignore))):
            conductor_mod.start_app_check(opts, attempt)
        assert ignore.read_text() == rules
        assert _saved(opts) == before
    ignore.write_text("/*\n")
    conductor_mod.start_app_check(opts, attempt)
    assert ignore.read_text() == "/*\n"


@pytest.mark.parametrize("field", ["", "**App Check:** required"])
@pytest.mark.parametrize("settled", ["passed", "skipped"])
def test_a_phase_start_resets_the_whole_ci_gate(repo, field, settled):
    options = (
        {"ci_parity_spawn": _scripted_spawner("passed")}
        if settled == "passed"
        else {"skip_ci_parity": True}
    )
    opts, _ = _app_check_run(repo, field, **options)
    _add_phase(opts)
    spawn = opts.spawn

    def observe_phase(request):
        saved = _saved(opts)
        for key in ("request", "request_written_at", "result", "skipped", "dispatched"):
            assert not saved.get(f"ci_parity_{key}"), key
        return spawn(request)

    assert _resume(opts, spawn=observe_phase).status == "awaiting_user"


def _stop_waiting_gate(opts: ConductOptions, request: dict, stop: str) -> None:
    """Take a run that waits for CI to a stop that leaves no accepted pass."""
    path = _ci_parity_result_path(opts, request["plan_id"])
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
        conductor_mod, "detect_ci_entrypoint", lambda *_, **__: ("just", "just ci")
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
    path = _ci_parity_result_path(opts, again.request["plan_id"])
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
    monkeypatch.setattr(conductor_mod, "detect_ci_entrypoint", lambda *_, **__: None)
    opts, blocked = _app_check_run(repo, "", ci_cmd=None)
    assert blocked.status == "blocked"
    assert "entrypoint not detected" in _resume(opts).summary
    assert _resume(opts, ci_cmd="echo ci").status == "awaiting_ci_parity"


@pytest.mark.parametrize("stop", ["waiting", "failed"])
def test_a_phase_added_before_the_gate_passed_does_not_drop_it(repo, stop):
    opts, waiting = _app_check_run(repo, "")
    if stop == "failed":
        path = _ci_parity_result_path(opts, waiting.request["plan_id"])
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
    path = _ci_parity_result_path(opts, waiting.request["plan_id"])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(_report_for(waiting.request))
    assert _resume(opts).status == "complete"
    assert _saved(opts)["ci_parity_result"]["status"] == "passed"


def test_a_malformed_result_stops_the_gate_only_once(repo):
    opts, waiting = _app_check_run(repo, "")
    _stop_waiting_gate(opts, waiting.request, "malformed")
    path = _ci_parity_result_path(opts, waiting.request["plan_id"])
    for _ in range(2):
        again = _resume(opts)
        assert (again.status, again.request) == ("awaiting_ci_parity", waiting.request)
    (kept,) = path.parent.glob(f"{path.stem}.malformed-*.json")
    assert kept.read_text() == "not a report"


def test_an_older_pass_does_not_settle_a_newer_request(repo):
    opts, waiting = _app_check_run(repo, "")
    path = _ci_parity_result_path(opts, waiting.request["plan_id"])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(_report_for(waiting.request))
    assert _resume(opts).status == "complete"
    assert _resume(opts, max_phases=1).status == "blocked"
    _new_head(repo)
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
    _new_head(repo)
    newer = _resume(opts, run_ci_parity=True, ci_cmd="echo ci")
    _stop_waiting_gate(opts, newer.request, "no result")
    path = _ci_parity_result_path(opts, newer.request["plan_id"])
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
