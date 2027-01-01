"""Stub-spawner harness tests for the conductor algorithm.

Covers Phase 6 scenarios that depend on subagent branching but don't require
spawning real Agent-tool subagents:

- Happy path (single phase, both subagents succeed first try)
- Multi-phase happy path via --resume
- Assertion failure → implementer respawn → pass on iteration 1
- Test contract mismatch → test-writer respawn on iteration 1
- Fix-loop cap (3 iterations → blocked)
- Pre-existing lint failure (preflight hard stop)
- Missing test command hands back before spawning unless explicitly allowed
- Pre-commit hook failure routed to fix loop (counts as iteration, not error)
- Pause / abort flag behaviour
- Rogue commit detection (subagent committed during its own work)
- Schema error → no respawn, hard stop with status='schema_error'
- Context isolation (sentinel from parent context never leaks into prompts)

The conductor algorithm and the spawn seam are exercised inside a real ``git
init`` repo under ``tmp_path`` so commit / diff / rev-parse paths are real.
Subagent replies are scripted by ``StubSpawner`` per (role, iteration).
"""

from __future__ import annotations

import ast
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import textwrap
from collections.abc import Callable
from dataclasses import dataclass, field, fields
from pathlib import Path

import conductor as conductor_mod
import pytest
from _scaffold import StubTestRunner
from conductor import (
    ConductOptions,
    SpawnRequest,
    _repo_default_test_cmd,
    _state_path,
    abort_run,
    conduct,
    default_lint_check,
    detect_lint_command,
    pause_phase,
)
from lock import StateLock
from marker import marker_is_stale, write_marker
from runner import (
    TestResult as _TestResult,
)  # rename — pytest tries to collect any class named Test*


def _assembled_skill() -> str:
    """SKILL.md with its split-out references expanded in place."""
    root = Path(__file__).resolve().parents[5]
    return subprocess.check_output(
        [
            sys.executable,
            root / "scripts/assemble-skill.py",
            Path(__file__).resolve().parents[1] / "SKILL.md",
        ],
        text=True,
    )


def _state_file_for(plan: Path, repo: Path) -> Path:
    return _state_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------


def _git(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args], cwd=str(cwd), capture_output=True, text=True, check=check
    )


@pytest.fixture
def repo(tmp_path: Path) -> Path:
    """Real git repo with one initial commit so HEAD is valid."""
    _git(["init", "-q"], tmp_path)
    _git(["config", "user.email", "harness@test"], tmp_path)
    _git(["config", "user.name", "Harness"], tmp_path)
    _git(["config", "commit.gpgsign", "false"], tmp_path)
    (tmp_path / "README.md").write_text("seed\n")
    _git(["add", "README.md"], tmp_path)
    _git(["commit", "-q", "-m", "seed"], tmp_path)
    return tmp_path


def _scratch_plan(repo: Path, body: str, name: str = "20260422-scratch.md") -> Path:
    plans_dir = repo / "docs" / "dev_plans"
    plans_dir.mkdir(parents=True)
    plan = plans_dir / name
    plan.write_text(textwrap.dedent(body))
    write_marker(plan)
    return plan


PLAN_ONE_PHASE = """\
# Scratch
## Implementation Checklist

### Phase 1: Add a file

**Impl files:** src/a.py
**Test files:** tests/test_a.py
**Test command:** `true`

- [ ] do it
"""

PLAN_TWO_PHASES = """\
# Scratch
## Implementation Checklist

### Phase 1: First

**Impl files:** src/a.py
**Test files:** tests/test_a.py
**Test command:** `true`

- [ ] one

### Phase 2: Second

**Impl files:** src/b.py
**Test files:** tests/test_b.py
**Test command:** `true`

- [ ] two
"""

PLAN_NO_TEST_CMD = """\
# Scratch
## Implementation Checklist

### Phase 1: No test command

**Impl files:** src/a.py
**Test files:** tests/test_a.py

- [ ] do it
"""

PLAN_VALIDATION_ONLY = """\
# Scratch
## Implementation Checklist

### Phase 1: Validate without tests

**Impl files:** src/a.py
**Test files:** tests/test_a.py
**Validation cmd:** `python scripts/validate.py`

- [ ] do it
"""


# ---------------------------------------------------------------------------
# Stub spawner
# ---------------------------------------------------------------------------


def _impl_report(iteration: int, files: list[str], **flags: object) -> str:
    """A valid implementer JSON report wrapped in the trailing fence."""
    payload = {
        "role": "implementer",
        "phase_position": 0,
        "phase_label": "1",
        "iteration": iteration,
        "files_changed": files,
        "summary": "stub",
        "flags": {
            "blocked": False,
            "test_contract_mismatch": False,
            "explanation": None,
            "needs_test_coverage": [],
            **flags,
        },
    }
    return f"prose\n```json\n{json.dumps(payload)}\n```"


def _test_report() -> str:
    payload = {
        "role": "test-writer",
        "phase_position": 0,
        "phase_label": "1",
        "iteration": 0,
        "test_files_added": ["tests/test_a.py"],
        "test_commands": ["true"],
        "coverage_summary": "stub",
        "flags": {"blocked": False, "needs_impl_clarification": None},
    }
    return f"```json\n{json.dumps(payload)}\n```"


@dataclass
class StubSpawner:
    """Scripts subagent replies and stages files on the implementer's behalf.

    Each (role, iteration) key maps to a callable that:
      - takes the SpawnRequest + the repo path
      - performs whatever filesystem mutation a real subagent would have done
        (e.g. write source files, ``git add`` them)
      - returns the raw text the subagent would have printed
    """

    repo: Path
    scripts: dict[tuple[str, int], Callable[[SpawnRequest, Path], str]] = field(
        default_factory=dict
    )
    calls: list[SpawnRequest] = field(default_factory=list)
    rendered_prompts: list[str] = field(default_factory=list)

    def script(
        self, role: str, iteration: int, fn: Callable[[SpawnRequest, Path], str]
    ) -> None:
        self.scripts[(role, iteration)] = fn

    def __call__(self, req: SpawnRequest) -> str:
        self.calls.append(req)
        # Synthesise the rendered prompt the way a real conductor would, so
        # the context-isolation test can grep for sentinels across all fields.
        rendered = "\n".join(
            [
                f"role={req.role}",
                f"plan={req.plan_path}",
                f"iteration={req.iteration}",
                f"base={req.base_sha}",
                f"prior_diff={req.prior_diff}",
                f"test_failures={req.test_failures}",
            ]
        )
        self.rendered_prompts.append(rendered)
        key = (req.role, req.iteration)
        if key not in self.scripts:
            raise AssertionError(f"no scripted reply for {key}")
        return self.scripts[key](req, self.repo)


def _stage(repo: Path, path: str, content: str) -> None:
    full = repo / path
    full.parent.mkdir(parents=True, exist_ok=True)
    full.write_text(content)
    _git(["add", path], repo)


# ---------------------------------------------------------------------------
# Test result fixtures
# ---------------------------------------------------------------------------


def _passing() -> _TestResult:
    return _TestResult(
        returncode=0, output="ok\n", timed_out=False, duration_seconds=0.01
    )


def _failing(msg: str = "AssertionError: 1 != 2") -> _TestResult:
    return _TestResult(
        returncode=1, output=msg + "\n", timed_out=False, duration_seconds=0.01
    )


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------


def test_happy_path_single_phase_commits_and_hands_back(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x = 1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
        )
    )

    assert result.status == "awaiting_user"
    assert "Phase 1" in result.summary
    assert result.next_command and "--resume" in result.next_command

    log = _git(["log", "--oneline"], repo).stdout
    assert "conduct: phase 1 — Add a file" in log
    state = json.loads(_state_file_for(plan, repo).read_text())
    assert state["completed_phases"][0]["tests"] == "passed"
    assert state["completed_phases"][0]["iterations"] == 0


def test_multi_phase_via_resume_advances_one_phase_at_a_time(repo):
    plan = _scratch_plan(repo, PLAN_TWO_PHASES)
    spawner = StubSpawner(repo)
    # Phase 1
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n")
            if req.phase_label == "1"
            else _stage(r, "src/b.py", "y=2\n"),
            _impl_report(0, [f"src/{'a' if req.phase_label == '1' else 'b'}.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing(), _passing()])

    first = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert first.status == "awaiting_user"
    assert len(first.state["completed_phases"]) == 1

    second = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            resume=True,
        )
    )
    assert second.status == "awaiting_user"
    assert len(second.state["completed_phases"]) == 2
    assert [p["label"] for p in second.state["completed_phases"]] == ["1", "2"]


def test_assertion_failure_respawns_implementer_and_passes_on_iteration_1(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    def first_attempt(req, r):
        _stage(r, "src/a.py", "buggy=1\n")
        return _impl_report(0, ["src/a.py"])

    def second_attempt(req, r):
        # Conductor must have reset the index and provided the prior diff.
        assert "buggy" in req.prior_diff
        assert "AssertionError" in req.test_failures
        _stage(r, "src/a.py", "fixed=1\n")
        return _impl_report(1, ["src/a.py"])

    spawner.script("implementer", 0, first_attempt)
    spawner.script("implementer", 1, second_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing(), _passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "awaiting_user"
    assert result.state["iteration_count"] == 1
    impl_calls = [c for c in spawner.calls if c.role == "implementer"]
    assert [c.iteration for c in impl_calls] == [0, 1]


def test_test_contract_mismatch_routes_iteration_1_to_test_writer(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    def impl_first(req, r):
        _stage(r, "src/a.py", "x=1\n")
        return _impl_report(
            0, ["src/a.py"], test_contract_mismatch=True, explanation="tests wrong"
        )

    def test_writer_second(req, r):
        # Conductor flipped to test-writer because of the mismatch flag.
        _stage(r, "tests/test_a.py", "def test_a(): assert True\n")
        payload = {
            "role": "test-writer",
            "phase_position": 0,
            "phase_label": "1",
            "iteration": 1,
            "test_files_added": ["tests/test_a.py"],
            "test_commands": ["true"],
            "coverage_summary": "fixed",
            "flags": {"blocked": False, "needs_impl_clarification": None},
        }
        return f"```json\n{json.dumps(payload)}\n```"

    spawner.script("implementer", 0, impl_first)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    spawner.script("test-writer", 1, test_writer_second)
    runner = StubTestRunner(queue=[_failing(), _passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "awaiting_user"
    # Iteration-1 spawn was the test-writer, not the implementer.
    iter1 = [c for c in spawner.calls if c.iteration == 1]
    assert len(iter1) == 1
    assert iter1[0].role == "test-writer"


# NOTE: the previous flat-cap test ``test_fix_loop_cap_blocks_after_three_iterations``
# is replaced by the progress-aware bound suite at the bottom of this file
# (``test_stall_blocks_at_threshold`` and the two
# ``test_legacy_max_iterations_default_3_*`` cases). Under the new default
# ``stall_threshold=2`` the stall detector fires first with blocker
# ``stall_threshold exceeded``; the legacy cap is exercised explicitly under
# ``no_progress_detection=True`` so its dominance is still asserted.


def test_preflight_lint_failure_hard_stops_before_any_spawn(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    runner = StubTestRunner()

    def lint_fails():
        return "src/foo.py:1: E501 line too long"

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            lint_check=lint_fails,
        )
    )
    assert result.status == "preflight_fail"
    assert "lint" in result.diagnostic.lower()
    assert spawner.calls == []
    assert runner.calls == []


def _phase_spawner(repo: Path) -> StubSpawner:
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (_stage(r, "src/a.py", "x=1\n"), _impl_report(0, ["src/a.py"]))[
            1
        ],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    return spawner


@pytest.mark.parametrize("autonomous", [False, True], ids=["legacy", "autonomous"])
def test_missing_test_command_hands_back_before_spawning(repo, autonomous, capsys):
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = StubSpawner(repo)
    runner = StubTestRunner()
    head = _git(["rev-parse", "HEAD"], repo).stdout

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            autonomous=autonomous,
        )
    )
    assert result.status == "awaiting_user"
    assert spawner.calls == []
    assert runner.calls == []
    assert _git(["diff", "--cached"], repo).stdout == ""
    assert _git(["rev-parse", "HEAD"], repo).stdout == head
    state = json.loads(_state_file_for(plan, repo).read_text())
    assert state["status"] == "awaiting_user"
    assert state["completed_phases"] == []
    assert state["phase_index"] == 0
    resume = f"/conduct --resume {plan}" + (" --autonomous" if autonomous else "")
    assert result.next_command == f"Run: {resume}"
    skill = _assembled_skill()
    step = skill.split("### Step 2b", 1)[1].split("### Step 3", 1)[0]
    example = re.findall(r"^```text\n(.*?)\n```$", step, re.MULTILINE | re.DOTALL)
    assert len(example) == 1
    assert state["blocker"] == example[0].replace("<label>", "1").replace(
        "/conduct --resume <plan-path>", resume
    )
    advisory = "Unfinished phases with no test command: 1 (No test command)"
    assert advisory in capsys.readouterr().err
    assert advisory in result.summary


@pytest.mark.parametrize("autonomous", [False, True], ids=["legacy", "autonomous"])
def test_missing_test_command_calls_handback_after_persisting(repo, autonomous):
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    calls = []

    def on_handback(state):
        assert state == json.loads(_state_file_for(plan, repo).read_text())
        calls.append(state)

    result = conduct(
        ConductOptions(
            plan,
            repo,
            StubSpawner(repo),
            StubTestRunner(),
            autonomous=autonomous,
            on_handback=on_handback,
        )
    )

    assert result.status == "awaiting_user"
    assert "has no test command" in result.state["blocker"]
    assert calls == [result.state]


def test_completed_phase_calls_plain_handback_once(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    calls = []

    def on_handback(state):
        assert state == json.loads(_state_file_for(plan, repo).read_text())
        calls.append(state)

    result = conduct(
        ConductOptions(
            plan,
            repo,
            _phase_spawner(repo),
            StubTestRunner(queue=[_passing()]),
            on_handback=on_handback,
        )
    )

    assert result.status == "awaiting_user"
    assert result.state["completed_phases"][0]["tests"] == "passed"
    assert calls == [result.state]


@pytest.mark.parametrize(
    ("line", "allowed"),
    [
        (
            "- Choose a new check: /conduct --resume <plan-path> --test-cmd '<cmd>'",
            True,
        ),
        ("- Continue: /conduct --resume <plan-path>", True),
        ("- Start another run: /conduct <plan-path>", False),
        ("- Continue: /conduct --resume <plan-path> then /deep-review", False),
    ],
)
def test_skill_spawn_guard_accepts_resume_handoff_shape(tmp_path, line, allowed):
    tests_dir = tmp_path / "tests"
    tests_dir.mkdir()
    script = tests_dir / "test_skill_spawn_grep.sh"
    shutil.copyfile(Path(__file__).with_name(script.name), script)
    (tmp_path / "SKILL.md").write_text(f"{line}\n")
    result = subprocess.run(
        ["bash", script], capture_output=True, text=True, check=False
    )
    assert result.returncode == (0 if allowed else 1), result.stdout + result.stderr


@pytest.mark.parametrize(
    ("options", "run_args"),
    [
        ({}, []),
        ({"autonomous": True, "max_phases": 2}, ["--autonomous", "--max-phases", "2"]),
        (
            {
                "test_timeout": 12.5,
                "max_iterations": 4,
                "max_iterations_ceiling": 10,
                "stall_threshold": 3,
                "no_progress_detection": True,
            },
            [
                "--no-progress-detection",
                "--test-timeout",
                "12.5",
                "--max-iterations",
                "4",
                "--max-iterations-ceiling",
                "10",
                "--stall-threshold",
                "3",
            ],
        ),
        (
            {"run_ci_parity": True, "ci_cmd": "make ci TARGET='fast path'"},
            ["--run-ci-parity", "--ci-cmd", "make ci TARGET='fast path'"],
        ),
        ({"skip_ci_parity": True}, ["--skip-ci-parity"]),
        ({"test_cmd_override": ""}, []),
    ],
)
def test_missing_test_command_resume_options_round_trip(repo, options, run_args):
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD, name="plan with 'quotes'.md")
    result = conduct(ConductOptions(plan, repo, StubSpawner(repo), **options))

    resume = ["/conduct", "--resume", str(plan), *run_args]
    assert shlex.split(result.next_command.removeprefix("Run: ")) == resume
    suggestions = [
        shlex.split(line[line.index("/conduct") :])
        for line in result.state["blocker"].splitlines()[1:]
    ]
    assert suggestions == [
        [*resume, "--test-cmd", "<cmd>"],
        resume,
        [*resume, "--no-tests"],
    ]


RESUME_OPTION_CASES = [
    ("autonomous", True, ["--autonomous"]),
    ("no_tests", True, ["--no-tests"]),
    ("no_progress_detection", True, ["--no-progress-detection"]),
    ("run_ci_parity", True, ["--run-ci-parity"]),
    ("skip_ci_parity", True, ["--skip-ci-parity"]),
    (
        "test_cmd_override",
        "make test TARGET='fast path'",
        ["--test-cmd", "make test TARGET='fast path'"],
    ),
    ("test_timeout", 12.5, ["--test-timeout", "12.5"]),
    ("max_iterations", 4, ["--max-iterations", "4"]),
    ("max_iterations_ceiling", 10, ["--max-iterations-ceiling", "10"]),
    ("stall_threshold", 3, ["--stall-threshold", "3"]),
    ("max_phases", 2, ["--max-phases", "2"]),
    (
        "ci_cmd",
        "make ci TARGET='fast path'",
        ["--ci-cmd", "make ci TARGET='fast path'"],
    ),
]


def test_resume_option_cases_cover_dataclass_and_cli_contract():
    serialized = {name for name, _, _ in RESUME_OPTION_CASES}
    positional_or_forced = {"plan_path", "resume"}
    internal = {
        "repo_root",
        "spawn",
        "test_runner",
        "lint_check",
        "ci_parity_spawn",
        "on_handback",
    }
    assert {
        field.name for field in fields(ConductOptions)
    } == serialized | positional_or_forced | internal

    skill = _assembled_skill()
    documented = set(re.findall(r"^\| `(--[a-z-]+)[ `]", skill, re.MULTILINE))
    hint = next(
        line for line in skill.splitlines() if line.startswith("argument-hint:")
    )
    action_flags = {"--resume", "--status", "--pause-phase", "--abort-run"}
    assert documented == action_flags | {args[0] for _, _, args in RESUME_OPTION_CASES}
    assert set(re.findall(r"--[a-z-]+", hint)) == documented


@pytest.mark.parametrize("name", ["plan.md", "a plan with 'quotes' & $meta.md"])
def test_conduct_handback_commands_round_trip_all_option_combinations(tmp_path, name):
    plan = tmp_path / name
    n = len(RESUME_OPTION_CASES)
    enabled_sets = [
        tuple([False] * n),
        tuple([True] * n),
        *[tuple(i == j for i in range(n)) for j in range(n)],
    ]
    for enabled in enabled_sets:
        selected = [case for case, on in zip(RESUME_OPTION_CASES, enabled) if on]
        opts = ConductOptions(
            plan,
            tmp_path,
            lambda req: "",
            **{name: value for name, value, _ in selected},
        )
        argv = shlex.split(conductor_mod._resume_command(opts))
        expected_flags = [arg for _, _, args in selected for arg in args]
        assert argv == ["/conduct", "--resume", str(plan), *expected_flags]
        abort = conductor_mod._phase_prefix_mismatch_result(opts, {}, "detail")
        assert shlex.split(abort.diagnostic.splitlines()[-1].removeprefix("Run: ")) == [
            "/conduct",
            "--abort-run",
            str(plan),
        ]


def test_conduct_test_modules_use_one_cwd_recording_runner(tmp_path):
    import test_autonomous_mode
    import test_ci_parity

    assert (
        test_autonomous_mode.StubTestRunner
        is test_ci_parity.StubTestRunner
        is StubTestRunner
    )
    runner = StubTestRunner(queue=[_passing()])
    with pytest.raises(TypeError):
        runner("check", 3.0)
    runner("check", 3.0, tmp_path)
    assert runner.calls == [("check", 3.0)]
    assert runner.working_dirs == [tmp_path]


def _assert_skipped_trailers(repo: Path, reason: str = "no test command") -> None:
    body = _git(["show", "-s", "--format=%B", "HEAD"], repo).stdout
    expected = [f"Tests: skipped ({reason})", "Conducted-By: claude"]
    assert body.rstrip().splitlines()[-2:] == expected
    parsed = subprocess.run(
        ["git", "interpret-trailers", "--parse"],
        cwd=repo,
        text=True,
        input=body,
        capture_output=True,
        check=True,
    )
    assert parsed.stdout.splitlines() == expected


def test_validation_only_hands_back_before_spawning_or_running_validation(repo):
    plan = _scratch_plan(repo, PLAN_VALIDATION_ONLY)
    spawner = StubSpawner(repo)
    runner = StubTestRunner()
    head = _git(["rev-parse", "HEAD"], repo).stdout
    result = conduct(ConductOptions(plan, repo, spawner, runner))
    assert result.status == "awaiting_user"
    assert "Phase 1 has no test command" in result.state["blocker"]
    assert spawner.calls == runner.calls == []
    assert _git(["rev-parse", "HEAD"], repo).stdout == head
    assert result.state["completed_phases"] == []


def test_no_tests_runs_passing_validation_and_commits(repo):
    plan = _scratch_plan(repo, PLAN_VALIDATION_ONLY)
    spawner = _phase_spawner(repo)
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(ConductOptions(plan, repo, spawner, runner, no_tests=True))
    assert result.status == "awaiting_user"
    assert "Tests: skipped" in result.summary
    assert "validation passed" in result.summary
    assert runner.calls == [("python scripts/validate.py", 300.0)]
    assert result.state["completed_phases"][0]["tests"] == "skipped"
    assert shlex.split(result.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(plan),
        "--no-tests",
    ]
    _assert_skipped_trailers(repo)


@pytest.mark.parametrize("hook_retry", [False, True])
@pytest.mark.parametrize("timed_out", [False, True])
def test_no_tests_with_failing_validation_hands_back_before_commit(
    repo, hook_retry, timed_out
):
    plan = _scratch_plan(repo, PLAN_VALIDATION_ONLY, name="a plan with 'quotes'.md")
    spawner = _phase_spawner(repo)
    failure = _TestResult(
        returncode=-1 if timed_out else 1,
        output="validation failed",
        timed_out=timed_out,
        duration_seconds=0.01,
    )
    queue = [failure]
    if hook_retry:
        hook = repo / ".git" / "hooks" / "pre-commit"
        hook.write_text('#!/bin/sh\necho "hook says no" >&2\nexit 1\n')
        hook.chmod(0o755)
        spawner.script("implementer", 1, lambda req, r: _impl_report(1, ["src/a.py"]))
        queue.insert(0, _passing())
    runner = StubTestRunner(queue=queue)
    head = _git(["rev-parse", "HEAD"], repo).stdout

    result = conduct(ConductOptions(plan, repo, spawner, runner, no_tests=True))
    assert result.status == "awaiting_user"
    assert result.summary == "Phase 1 validation failed"
    assert runner.calls == [("python scripts/validate.py", 300.0)] * (1 + hook_retry)
    assert shlex.split(result.next_command.removeprefix("Run: ")) == [
        "/conduct",
        "--resume",
        str(plan),
        "--no-tests",
    ]
    assert result.state["completed_phases"] == []
    assert _git(["rev-parse", "HEAD"], repo).stdout == head


def test_autonomous_entry_advises_about_later_commandless_phase(repo, capsys):
    first, second = PLAN_TWO_PHASES.rsplit("**Test command:** `true`\n", 1)
    plan = _scratch_plan(repo, first + second)
    spawner = _phase_spawner(repo)
    runner = StubTestRunner(queue=[_passing()])
    advisory = "Unfinished phases with no test command: 2 (Second)"

    def spawn(req: SpawnRequest) -> str:
        if not spawner.calls:
            assert advisory in capsys.readouterr().err
        return spawner(req)

    result = conduct(ConductOptions(plan, repo, spawn, runner, autonomous=True))
    assert result.status == "awaiting_user"
    assert advisory in result.summary
    assert "Phase 2 has no test command" in result.state["blocker"]
    assert [(c.phase_label, c.role) for c in spawner.calls] == [
        ("1", "implementer"),
        ("1", "test-writer"),
    ]
    assert runner.calls == [("true", 300.0)]
    assert [p["label"] for p in result.state["completed_phases"]] == ["1"]
    assert _git(["diff", "--cached"], repo).stdout == ""


@pytest.mark.parametrize("resume_with", ["override", "no-tests", "slot", "unchanged"])
def test_resume_reresolves_after_missing_test_command(repo, resume_with):
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = _phase_spawner(repo)
    initial_runner = StubTestRunner()
    options = ConductOptions(plan, repo, spawner, initial_runner)
    first = conduct(options)
    assert first.status == "awaiting_user"
    assert spawner.calls == initial_runner.calls == []
    head = _git(["rev-parse", "HEAD"], repo).stdout

    options.resume = True
    command = None
    if resume_with == "override":
        command = options.test_cmd_override = "pytest -q"
    elif resume_with == "no-tests":
        options.no_tests = True
    elif resume_with == "slot":
        command = "make verify"
        plan.write_text(
            plan.read_text().replace(
                "- [ ] do it", f"**Test command:** `{command}`\n\n- [ ] do it"
            )
        )
        assert marker_is_stale(plan) is True
    runner = StubTestRunner(queue=[_passing()] if command else [])
    options.test_runner = runner

    resumed = conduct(options)
    assert resumed.status == "awaiting_user"
    state = json.loads(_state_file_for(plan, repo).read_text())
    assert not {"no_tests", "test_cmd", "test_cmd_override"} & state.keys()
    assert _git(["diff", "--cached"], repo).stdout == ""
    if resume_with == "unchanged":
        assert resumed.state["blocker"] == first.state["blocker"]
        assert state["completed_phases"] == []
        assert _git(["rev-parse", "HEAD"], repo).stdout == head
        assert spawner.calls == runner.calls == []
    else:
        assert resumed.state["blocker"] is None
        assert [(c.role, c.iteration) for c in spawner.calls] == [
            ("implementer", 0),
            ("test-writer", 0),
        ]
        assert runner.calls == ([(command, 300.0)] if command else [])
        assert state["completed_phases"][0]["tests"] == (
            "passed" if command else "skipped"
        )
        assert _git(["rev-parse", "HEAD"], repo).stdout != head
        if resume_with == "slot":
            assert marker_is_stale(plan) is False
        if command is None:
            _assert_skipped_trailers(repo)


@pytest.mark.parametrize(
    ("plan_body", "override", "expected"),
    [
        (PLAN_ONE_PHASE, "make verify", "make verify"),
        (PLAN_ONE_PHASE, None, "true"),
        (PLAN_NO_TEST_CMD, None, "make test"),
    ],
    ids=["override", "plan-slot", "repo-default"],
)
def test_no_tests_still_runs_resolved_command(repo, plan_body, override, expected):
    plan = _scratch_plan(repo, plan_body)
    (repo / "Makefile").write_text("test:\n\ttrue\n")
    runner = StubTestRunner(queue=[_passing()])
    result = conduct(
        ConductOptions(
            plan,
            repo,
            _phase_spawner(repo),
            runner,
            test_cmd_override=override,
            no_tests=True,
        )
    )
    assert result.status == "awaiting_user"
    assert runner.calls == [(expected, 300.0)]
    assert result.state["completed_phases"][0]["tests"] == "passed"
    assert "Tests:" not in _git(["show", "-s", "--format=%B", "HEAD"], repo).stdout


def test_noop_phase_under_no_tests_records_skipped_without_commit(repo):
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = StubSpawner(repo)
    spawner.script("implementer", 0, lambda req, r: _impl_report(0, []))
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner()
    head = _git(["rev-parse", "HEAD"], repo).stdout.strip()
    result = conduct(ConductOptions(plan, repo, spawner, runner, no_tests=True))

    assert result.status == "awaiting_user"
    assert runner.calls == []
    entry = result.state["completed_phases"][0]
    assert entry["no_op"] is True
    assert entry["tests"] == "skipped"
    assert entry["commit_sha"] == head
    assert _git(["rev-parse", "HEAD"], repo).stdout.strip() == head
    assert "Tests:" not in _git(["show", "-s", "--format=%B", "HEAD"], repo).stdout


@pytest.mark.parametrize(
    "validation", [False, True], ids=["no-validation", "validation"]
)
def test_hook_retry_reuses_skipped_status_after_worker_adds_test_defaults(
    repo, monkeypatch, validation
):
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"just"}))
    hook = repo / ".git" / "hooks" / "pre-commit"
    hook.write_text('#!/bin/sh\necho "hook says no" >&2\nexit 1\n')
    hook.chmod(0o755)
    plan = _scratch_plan(repo, PLAN_VALIDATION_ONLY if validation else PLAN_NO_TEST_CMD)
    spawner = _phase_spawner(repo)

    def stage_defaults(req: SpawnRequest, root: Path) -> str:
        if req.iteration == 1:
            assert "hook says no" in req.test_failures
            assert _repo_default_test_cmd(root) == "make test"
            hook.write_text("#!/bin/sh\nexit 0\n")
        _stage(root, "Makefile", "test:\n\ttrue\n")
        _stage(root, "justfile", "test:\n\ttrue\n")
        return _impl_report(req.iteration, ["Makefile", "justfile"])

    spawner.script("implementer", 0, stage_defaults)
    spawner.script("implementer", 1, stage_defaults)
    runner = StubTestRunner(queue=[_passing(), _passing()] if validation else [])
    result = conduct(ConductOptions(plan, repo, spawner, runner, no_tests=True))

    assert result.status == "awaiting_user"
    assert "Tests: skipped\n" in result.summary
    assert result.state["iteration_count"] == 1
    assert result.state["completed_phases"][0]["tests"] == "skipped"
    assert runner.calls == (
        [("python scripts/validate.py", 300.0)] * 2 if validation else []
    )
    assert runner.working_dirs == ([repo, repo] if validation else [])
    assert _git(
        ["diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD"], repo
    ).stdout.splitlines() == ["Makefile", "justfile"]
    _assert_skipped_trailers(repo)


def test_hook_retry_does_not_resolve_test_command():
    tree = ast.parse(Path(conductor_mod.__file__).read_text())
    retry = next(
        node
        for node in tree.body
        if isinstance(node, ast.FunctionDef)
        and node.name == "_retry_after_hook_failure"
    )
    assert not any(
        isinstance(node, ast.Call)
        and isinstance(node.func, ast.Name)
        and node.func.id == "_resolve_test_cmd"
        for node in ast.walk(retry)
    )


@pytest.mark.parametrize(
    ("slot", "no_tests", "override", "repo_default", "advises"),
    [
        (False, False, None, None, True),
        (False, False, None, "make test", False),
        (False, False, "custom-test", None, False),
        (False, True, None, None, False),
        (False, True, None, "make test", False),
        (True, False, None, None, False),
        (True, True, "custom-test", "make test", False),
    ],
)
def test_advisory_and_phase_share_test_command_resolution(
    repo, monkeypatch, capsys, slot, no_tests, override, repo_default, advises
):
    content = PLAN_NO_TEST_CMD
    if slot:
        content = content.replace("- [ ]", "**Test command:** `slot-test`\n\n- [ ]", 1)
    if repo_default:
        (repo / "Makefile").write_text("test:\n\ttrue\n")
    plan = _scratch_plan(repo, content)
    spawner = _phase_spawner(repo)
    runner = StubTestRunner(queue=[_passing()])
    calls = []
    resolve = conductor_mod._resolve_test_cmd

    def track_resolution(options, phase=None, notes=None):
        value = resolve(options, phase, notes=notes)
        calls.append((phase.label if phase else None, value))
        return value

    monkeypatch.setattr(conductor_mod, "_resolve_test_cmd", track_resolution)
    conduct(
        ConductOptions(
            plan, repo, spawner, runner, no_tests=no_tests, test_cmd_override=override
        )
    )

    phase_command = override or ("slot-test" if slot else repo_default)
    entry_probe = [] if no_tests or slot else [(None, override or repo_default)]
    assert calls == [*entry_probe, ("1", phase_command)]
    assert runner.calls == ([(phase_command, 300.0)] if phase_command else [])
    assert (
        "Unfinished phases with no test command" in capsys.readouterr().err
    ) == advises


@pytest.mark.parametrize(
    ("no_tests", "autonomous", "hook_retry"),
    [
        pytest.param(False, False, False, id="handback"),
        pytest.param(False, True, False, id="autonomous-handback"),
        pytest.param(True, False, False, id="skip"),
        pytest.param(True, False, True, id="skip-hook-retry"),
    ],
)
def test_make_probe_timeout_stops_resolution_before_just(
    repo, monkeypatch, capsys, no_tests, autonomous, hook_retry
):
    (repo / "Makefile").write_text("check:\n\ttrue\n")
    (repo / "justfile").write_text("test:\n  true\n")
    assert _repo_default_test_cmd(repo) == "just test"
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = _phase_spawner(repo)
    counter = repo / ".git" / "hook-counter"
    if hook_retry:
        hook = repo / ".git" / "hooks" / "pre-commit"
        hook.write_text(
            "#!/bin/sh\n"
            "if [ ! -f .git/hook-counter ]; then\n"
            "  echo failed > .git/hook-counter\n"
            '  echo "hook says no" >&2\n'
            "  exit 1\n"
            "fi\n"
            "echo passed >> .git/hook-counter\n"
        )
        hook.chmod(0o755)

        def retry(req, r):
            _stage(r, "src/a.py", "x=2\n")
            return _impl_report(req.iteration, ["src/a.py"])

        spawner.script("implementer", 1, retry)
    runner = StubTestRunner()
    run = subprocess.run
    probes = []

    def time_out_make(argv, **kwargs):
        if argv[0] in ("make", "just"):
            probes.append(argv[0])
        if argv[0] == "make":
            raise subprocess.TimeoutExpired(argv, kwargs["timeout"])
        return run(argv, **kwargs)

    monkeypatch.setattr(subprocess, "run", time_out_make)
    assert _repo_default_test_cmd(repo) is None
    assert probes == ["make"]
    probes.clear()

    handbacks = []
    result = conduct(
        ConductOptions(
            plan,
            repo,
            spawner,
            runner,
            no_tests=no_tests,
            autonomous=autonomous,
            on_handback=handbacks.append,
            lint_check=lambda: None,
        )
    )

    warning = "  Warning: make probe timed out after 5s"
    stderr = capsys.readouterr().err
    assert result.status == "awaiting_user"
    assert result.summary.count(warning) == stderr.count(warning) == 1
    assert runner.calls == []
    if no_tests:
        assert probes == ["make"]
        assert result.state["completed_phases"][0]["tests"] == "skipped"
        if hook_retry:
            assert counter.read_text() == "failed\npassed\n"
            assert "hook says no" in spawner.calls[-1].test_failures
        _assert_skipped_trailers(repo, "test-command probe timed out")
    else:
        assert probes == ["make", "make"]
        advisory = "Unfinished phases with no test command: 1 (No test command)"
        assert stderr.endswith(f"{advisory}\n{warning}\n")
        blocker = result.state["blocker"]
        assert blocker.startswith(f"{warning}\nPhase 1 has no test command")
        assert result.summary == f"{advisory}\n{blocker}"
        assert handbacks == [json.loads(_state_file_for(plan, repo).read_text())]
        assert handbacks[0]["blocker"] == blocker
        assert result.state["completed_phases"] == [] and not spawner.calls


@pytest.mark.parametrize(
    ("filename", "contents", "override", "command"),
    [
        (None, None, "override-test", "override-test"),
        (None, None, None, "true"),
        ("package.json", '{"scripts":{"test":"verify"}}', None, "npm test"),
        ("pyproject.toml", "[tool.pytest.ini_options]\n", None, "uvx pytest"),
        ("Makefile", "test:\n\ttrue\n", None, "make test"),
        ("justfile", "test:\n  true\n", None, "just test"),
    ],
    ids=["override", "slot", "npm", "pytest", "make", "just"],
)
def test_precommit_hook_failure_routes_to_fix_loop(
    repo, monkeypatch, filename, contents, override, command
):
    """Install a hook that fails the first commit attempt and passes the second.

    The conductor must treat the first failure as a fix-loop iteration (not a
    hard error), respawn the implementer with the hook output as test_failures,
    and complete the phase on the next attempt.
    """
    hooks_dir = repo / ".git" / "hooks"
    counter = repo / ".git" / "hook-counter"
    counter.write_text("0\n")
    hook = hooks_dir / "pre-commit"
    hook.write_text(
        textwrap.dedent(
            f"""\
            #!/bin/sh
            n=$(cat {counter})
            echo $((n+1)) > {counter}
            if [ "$n" = "0" ]; then
              echo "hook says no" >&2
              exit 1
            fi
            exit 0
            """
        )
    )
    hook.chmod(0o755)

    nested = repo / "nested"
    nested.mkdir()
    monkeypatch.chdir(nested)
    if filename:
        (repo / filename).write_text(contents)
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD if filename else PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    def attempt(req, r):
        _stage(r, "src/a.py", f"v={req.iteration}\n")
        return _impl_report(req.iteration, ["src/a.py"])

    spawner.script("implementer", 0, attempt)
    spawner.script("implementer", 1, attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing(), _passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            test_cmd_override=override,
        )
    )
    assert result.status == "awaiting_user"
    assert result.state["iteration_count"] == 1
    assert runner.calls == [(command, 300.0)] * 2
    assert runner.working_dirs == [repo, repo]
    assert Path.cwd() == nested.resolve()
    log = _git(["log", "--oneline"], repo).stdout
    assert "phase 1" in log
    impl_calls = [c for c in spawner.calls if c.role == "implementer"]
    assert any("hook says no" in c.test_failures for c in impl_calls)


@pytest.mark.parametrize("no_tests", [False, True], ids=["tests-pass", "no-tests"])
def test_nested_precommit_hook_failure_respawns_implementer_after_mismatch(
    repo, no_tests
):
    counter = repo / ".git" / "hook-counter"
    counter.write_text("0\n")
    hook = repo / ".git" / "hooks" / "pre-commit"
    hook.write_text(
        textwrap.dedent(
            """\
            #!/bin/sh
            n=$(cat .git/hook-counter)
            echo $((n+1)) > .git/hook-counter
            if [ "$n" -lt 2 ]; then
              echo "hook failure $n" >&2
              exit 1
            fi
            """
        )
    )
    hook.chmod(0o755)

    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD if no_tests else PLAN_ONE_PHASE)
    spawner = _phase_spawner(repo)

    def retry(req, r):
        _stage(r, "src/a.py", f"v={req.iteration}\n")
        return _impl_report(
            req.iteration, ["src/a.py"], test_contract_mismatch=req.iteration == 1
        )

    spawner.script("implementer", 1, retry)
    spawner.script("implementer", 2, retry)
    runner = StubTestRunner(queue=[] if no_tests else [_passing() for _ in range(3)])

    result = conduct(ConductOptions(plan, repo, spawner, runner, no_tests=no_tests))

    assert [(call.role, call.iteration) for call in spawner.calls] == [
        ("implementer", 0),
        ("test-writer", 0),
        ("implementer", 1),
        ("implementer", 2),
    ]
    assert "hook failure 0" in spawner.calls[2].test_failures
    assert "hook failure 1" in spawner.calls[3].test_failures
    assert runner.calls == ([] if no_tests else [("true", 300.0)] * 3)
    assert counter.read_text() == "3\n"
    assert result.status == "awaiting_user", result.summary
    expected = "skipped" if no_tests else "passed"
    assert result.state["completed_phases"][0]["tests"] == expected


def test_pause_phase_stashes_and_marks_state(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    # Pre-create state so pause has something to mark.
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    state_file = _state_file_for(plan, repo)
    state_file.write_text(
        json.dumps({"plan_path": str(plan), "current_phase_title": "Add a file"})
    )
    # Make a dirty file so stash actually has something to push.
    (repo / "scratch.txt").write_text("wip\n")

    result = pause_phase(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    assert result.status == "paused"
    state = json.loads(state_file.read_text())
    assert state["status"] == "paused"
    assert state["schema_version"] == 3
    assert "last_updated" in state
    stash = _git(["stash", "list"], repo).stdout
    assert "conduct-pause-phase" in stash


def test_abort_run_deletes_state_without_touching_tree(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    state_file = _state_file_for(plan, repo)
    state_file.write_text("{}")
    (repo / "scratch.txt").write_text("wip\n")

    result = abort_run(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    assert result.status == "aborted"
    assert not state_file.exists()
    # User's working tree files are preserved — abort only drops state, never
    # runs git reset / clean / stash.
    assert (repo / "scratch.txt").read_text() == "wip\n"
    assert plan.exists()
    stash = _git(["stash", "list"], repo).stdout
    assert "conduct-" not in stash


def test_abort_run_refuses_when_state_lock_held(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    (repo / ".conduct").mkdir()
    state_file = _state_file_for(plan, repo)
    state_file.write_text("{}")
    opts = ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    lockfile = state_file.with_suffix(state_file.suffix + ".lock")
    with StateLock(lockfile):
        result = abort_run(opts)
        assert result.status == "blocked"
        assert result.summary == "conduct state lock unavailable"
        assert state_file.exists()
        assert lockfile.exists()
    assert abort_run(opts).status == "aborted"
    assert not state_file.exists()
    assert not lockfile.exists()


@pytest.mark.parametrize("owner_written", [True, False])
def test_abort_run_cannot_remove_fallback_lock_before_state(
    repo, monkeypatch, owner_written
):
    monkeypatch.setattr("lock.fcntl", None)
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_file = _state_file_for(plan, repo)
    lockfile = state_file.with_suffix(state_file.suffix + ".lock")
    lockdir = lockfile.with_suffix(lockfile.suffix + ".lockdir")
    with StateLock(lockfile):
        if not owner_written:
            (lockdir / "pid").unlink()
        result = abort_run(
            ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
        )
        assert result.status == "blocked"
        assert "remove" in result.diagnostic
        assert lockdir.is_dir()
        assert not state_file.exists()
    assert not lockdir.exists()


def test_abort_run_leaves_next_fallback_owner_lock_intact(repo, monkeypatch):
    monkeypatch.setattr("lock.fcntl", None)
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_file = _state_file_for(plan, repo)
    lockfile = state_file.with_suffix(state_file.suffix + ".lock")
    lockdir = lockfile.with_suffix(lockfile.suffix + ".lockdir")
    next_owner = StateLock(lockfile)
    release = StateLock.release

    def release_and_acquire(lock):
        release(lock)
        next_owner.acquire()

    try:
        with monkeypatch.context() as context:
            context.setattr(StateLock, "release", release_and_acquire)
            assert (
                abort_run(
                    ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
                ).status
                == "aborted"
            )
        assert (lockdir / "pid").is_file()
    finally:
        next_owner.release()


@pytest.mark.parametrize("no_tests", [False, True])
def test_rogue_commit_detection_does_not_stack_a_second_commit(repo, no_tests):
    """Subagent commits during its own work; conductor must detect and refuse."""
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD if no_tests else PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    def rogue_impl(req, r):
        _stage(r, "src/a.py", "x=1\n")
        # Simulate the prompt-violation: subagent runs git commit itself.
        _git(["commit", "-q", "-m", "rogue subagent commit"], r)
        return _impl_report(0, ["src/a.py"])

    spawner.script("implementer", 0, rogue_impl)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[] if no_tests else [_passing()])

    sha_before = _git(["rev-parse", "HEAD"], repo).stdout.strip()
    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            no_tests=no_tests,
        )
    )
    assert result.status == "awaiting_user"
    assert result.state["completed_phases"][0]["rogue_commit_sha"] is not None
    assert result.state["completed_phases"][0]["commit_sha"] is None
    expected = "skipped-but-rogue" if no_tests else "passed-but-rogue"
    assert result.state["completed_phases"][0]["tests"] == expected
    assert runner.calls == ([] if no_tests else [("true", 300.0)])
    # Exactly one new commit (the rogue one), not two.
    log = _git(["log", "--oneline"], repo).stdout.splitlines()
    assert "conduct: phase" not in "\n".join(log)
    assert sha_before not in _git(["rev-parse", "HEAD"], repo).stdout.strip()


def test_schema_error_does_not_respawn_and_marks_state_schema_error(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n"),
            "no json fence here, just prose",
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner()

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "schema_error"
    # Only one implementer spawn — no respawn after schema error.
    assert (
        len([c for c in spawner.calls if c.role == "implementer" and c.iteration > 0])
        == 0
    )


def test_context_isolation_no_sentinel_leaks_into_rendered_prompts(repo):
    """The conductor must not thread parent-conversation strings into prompts.

    We verify this by setting a sentinel in this test's environment AND in the
    plan file, then asserting the rendered prompts only contain plan content
    (which is permitted) but not any environment / random scope leakage.
    """
    sentinel = "SENTINEL_LEAK_7f3a"
    os.environ["CONDUCT_TEST_SENTINEL"] = sentinel
    try:
        plan = _scratch_plan(repo, PLAN_ONE_PHASE)
        spawner = StubSpawner(repo)
        spawner.script(
            "implementer",
            0,
            lambda req, r: (
                _stage(r, "src/a.py", "x=1\n"),
                _impl_report(0, ["src/a.py"]),
            )[1],
        )
        spawner.script("test-writer", 0, lambda req, r: _test_report())
        runner = StubTestRunner(queue=[_passing()])

        conduct(
            ConductOptions(
                plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
            )
        )
        for prompt in spawner.rendered_prompts:
            assert sentinel not in prompt, "parent context leaked into subagent prompt"
    finally:
        del os.environ["CONDUCT_TEST_SENTINEL"]


def test_resume_across_simulated_restart_picks_up_at_next_phase(repo):
    """Phase 1 completes; we discard the in-process state object and re-invoke.

    The fresh ConductOptions has no in-memory carry-over — the only continuity
    is the on-disk state file. This is the same shape as a process restart.
    """
    plan = _scratch_plan(repo, PLAN_TWO_PHASES)

    def make_spawner():
        s = StubSpawner(repo)
        s.script(
            "implementer",
            0,
            lambda req, r: (
                _stage(r, f"src/{'a' if req.phase_label == '1' else 'b'}.py", "v=1\n"),
                _impl_report(0, [f"src/{'a' if req.phase_label == '1' else 'b'}.py"]),
            )[1],
        )
        s.script("test-writer", 0, lambda req, r: _test_report())
        return s

    runner1 = StubTestRunner(queue=[_passing()])
    r1 = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=make_spawner(), test_runner=runner1
        )
    )
    assert r1.status == "awaiting_user"

    # Simulated restart: brand-new options, brand-new spawner, --resume on.
    runner2 = StubTestRunner(queue=[_passing()])
    r2 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=make_spawner(),
            test_runner=runner2,
            resume=True,
        )
    )
    assert r2.status == "awaiting_user"
    labels = [p["label"] for p in r2.state["completed_phases"]]
    assert labels == ["1", "2"]


# ---------------------------------------------------------------------------
# C1: repo-default test-cmd fallback (SKILL.md Step 2b)
# ---------------------------------------------------------------------------


def test_repo_default_test_cmd_returns_none_for_bare_repo(tmp_path):
    assert _repo_default_test_cmd(tmp_path) is None


def test_repo_default_test_cmd_picks_npm_when_package_json_has_scripts_test(tmp_path):
    (tmp_path / "package.json").write_text('{"scripts": {"test": "jest"}}\n')
    assert _repo_default_test_cmd(tmp_path) == "npm test"


def test_repo_default_test_cmd_skips_package_json_without_scripts_test(tmp_path):
    (tmp_path / "package.json").write_text('{"name": "x"}\n')
    assert _repo_default_test_cmd(tmp_path) is None


def test_repo_default_test_cmd_picks_pytest_when_pyproject_has_pytest_section(tmp_path):
    (tmp_path / "pyproject.toml").write_text(
        "[tool.pytest.ini_options]\ntestpaths = ['tests']\n"
    )
    assert _repo_default_test_cmd(tmp_path) == "uvx pytest"


def test_repo_default_test_cmd_picks_make_test_target(tmp_path):
    (tmp_path / "Makefile").write_text("build:\n\techo build\ntest:\n\tpytest -q\n")
    assert _repo_default_test_cmd(tmp_path) == "make test"


def test_repo_default_test_cmd_ignores_indented_make_test_target(tmp_path):
    (tmp_path / "Makefile").write_text("build:\n\ttest:\n\t\tpytest -q\n")
    assert _repo_default_test_cmd(tmp_path) is None


def test_repo_default_test_cmd_probe_order_prefers_package_json(tmp_path):
    """All four present → npm wins per SKILL.md Step 2b; then each in order."""
    (tmp_path / "package.json").write_text('{"scripts": {"test": "jest"}}\n')
    (tmp_path / "pyproject.toml").write_text("[tool.pytest.ini_options]\n")
    (tmp_path / "Makefile").write_text("test:\n\tpytest\n")
    (tmp_path / "justfile").write_text("test:\n\ttrue\n")
    assert _repo_default_test_cmd(tmp_path) == "npm test"
    (tmp_path / "package.json").unlink()
    assert _repo_default_test_cmd(tmp_path) == "uvx pytest"
    (tmp_path / "pyproject.toml").unlink()
    assert _repo_default_test_cmd(tmp_path) == "make test"
    (tmp_path / "Makefile").unlink()
    assert _repo_default_test_cmd(tmp_path) == "just test"


@pytest.mark.parametrize(
    "recipe", ["test:\n  @echo root", "[confirm]\ntest:\n  @echo root", "ci:", None]
)
@pytest.mark.parametrize("make", [False, True])
@pytest.mark.parametrize("pyproject", [False, True])
@pytest.mark.parametrize(
    ("package", "has_test_script"),
    [
        (None, False),
        ('{"scripts":{"test":"jest"}}', True),
        (r'{"scripts":{"t\u0065st":"jest"}}', True),
        ('{"scripts":{"lint":"true"},"directories":{"test":"tests"}}', False),
        ('{"config":{"scripts":{"test":"true"}}}', False),
        ('{"scripts":["test"]}', False),
        ('{"scripts":{"test":false}}', False),
        ('{"scripts":{"test":""}}', False),
        ('{"scripts":{"test":', False),
        ("[]", False),
    ],
)
def test_repo_default_test_command_resolution_matrix(
    tmp_path, package, has_test_script, pyproject, make, recipe
):
    if package is not None:
        (tmp_path / "package.json").write_text(package)
    if pyproject:
        (tmp_path / "pyproject.toml").write_text("[tool.pytest.ini_options]\n")
    if make:
        (tmp_path / "Makefile").write_text("test:\n\ttrue\n")
    if recipe is not None:
        (tmp_path / "justfile").write_text(f"{recipe}\n")

    expected = next(
        (
            command
            for present, command in (
                (has_test_script, "npm test"),
                (pyproject, "uvx pytest"),
                (make, "make test"),
                (recipe == "test:\n  @echo root", "just test"),
            )
            if present
        ),
        None,
    )
    assert _repo_default_test_cmd(tmp_path) == expected


@pytest.mark.parametrize("nested_recipe", [False, True])
@pytest.mark.parametrize("root_recipe", [False, True])
def test_repo_default_just_runs_the_recipe_it_probed_from_nested_cwd(
    tmp_path, monkeypatch, root_recipe, nested_recipe
):
    root = tmp_path / "repo with 'quotes'"
    nested = root / "nested"
    nested.mkdir(parents=True)
    if root_recipe:
        (root / "justfile").write_text("test:\n  @echo root\n")
    if nested_recipe:
        (nested / "justfile").write_text("test:\n  @echo nested\n")
    monkeypatch.chdir(nested)

    cmd = _repo_default_test_cmd(root)
    if root_recipe:
        assert cmd is not None
        result = conductor_mod.run_tests(cmd, timeout=5, cwd=root)
        assert result.returncode == 0
        assert result.output.strip() == "root"
    else:
        assert cmd is None


@pytest.mark.parametrize(
    ("filename", "contents", "expected"),
    [
        ("justfile", "test:", "just test"),
        ("Justfile", "test:", "just test"),
        ("justfile", "@test:", "just test"),
        (
            "justfile",
            'test profile="qa: smoke" mode = "quick": build\nbuild:',
            "just test",
        ),
        ("justfile", 'test profile=("qa: " + env_var("PROFILE")):', "just test"),
        ("justfile", "test *args: build\nbuild:", "just test"),
        ("justfile", 'test +args="smoke":', "just test"),
        ("justfile", "test profile:", None),
        ("justfile", 'test profile mode="quick":', None),
        ("justfile", "test +args:", None),
        ("justfile", "build:\n  test:", None),
        ("justfile", "test := 'value'", None),
        ("justfile", "test-foo:", None),
        ("justfile", "text := '''\ntest:\n'''\nother:", None),
        ("justfile", "[windows]\ntest:\nother:", None),
        ("justfile", 'test \\\n  profile="quick":', "just test"),
        ("justfile", "test:\ninvalid !", None),
        ("justfile", "alias test := other\nother:", "just test"),
    ],
)
def test_repo_default_test_cmd_recognizes_callable_just_recipe(
    tmp_path, filename, contents, expected
):
    (tmp_path / filename).write_text(f"{contents}\n")
    assert _repo_default_test_cmd(tmp_path) == expected


def test_repo_default_test_cmd_requires_just_on_path(tmp_path, monkeypatch):
    monkeypatch.setenv("PATH", str(tmp_path))
    (tmp_path / "justfile").write_text("test:\n\ttrue\n")
    assert _repo_default_test_cmd(tmp_path) is None


@pytest.mark.parametrize("recipe", ["test", "ci"])
def test_phase_with_justfile_only_uses_test_recipe_or_hands_back(repo, recipe):
    (repo / "justfile").write_text(f"{recipe}:\n\ttrue\n")
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = _phase_spawner(repo)
    runner = StubTestRunner(queue=[_passing()] if recipe == "test" else [])
    result = conduct(ConductOptions(plan, repo, spawner, runner))
    assert result.status == "awaiting_user"
    if recipe == "test":
        assert runner.calls == [("just test", 300.0)]
        assert runner.working_dirs == [repo]
        assert result.state["completed_phases"][0]["tests"] == "passed"
    else:
        assert spawner.calls == runner.calls == []
        assert "no test command" in result.state["blocker"]
        assert result.state["completed_phases"] == []


@pytest.mark.parametrize(
    "guard", ["JUST_DRY_RUN", "JUST_NO_DEPS", "JUST_ALLOW_MISSING"]
)
@pytest.mark.parametrize("setting", [None, "false", "true"])
@pytest.mark.parametrize("no_tests", [False, True])
def test_automatic_just_test_honours_the_test_gate(
    repo, monkeypatch, capsys, guard, setting, no_tests
):
    from runner import run_tests

    if setting is not None:
        monkeypatch.setenv(guard, setting)
    (repo / "justfile").write_text(
        "default:\n  touch default-ran\ntest: suite\nsuite:\n  touch suite-ran\n"
    )
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    spawner = _phase_spawner(repo)
    before = _git(["rev-parse", "HEAD"], repo).stdout

    result = conduct(ConductOptions(plan, repo, spawner, run_tests, no_tests=no_tests))

    warning = "just probe skipped because"
    expected_notes = int(setting == "true")
    assert result.summary.count(warning) == expected_notes
    assert capsys.readouterr().err.count(warning) == expected_notes
    assert not (repo / "default-ran").exists()
    if setting == "true" and not no_tests:
        assert result.status == "awaiting_user"
        assert "no test command" in result.state["blocker"]
        assert result.state["completed_phases"] == [] and not spawner.calls
        assert _git(["rev-parse", "HEAD"], repo).stdout == before
    else:
        expected = "skipped" if setting == "true" else "passed"
        assert result.state["completed_phases"][0]["tests"] == expected
        if expected == "skipped":
            _assert_skipped_trailers(repo)
        else:
            assert "Tests: passed" in result.summary
            assert (
                "Tests: skipped" not in _git(["log", "-1", "--format=%B"], repo).stdout
            )
    assert (repo / "suite-ran").exists() is (setting != "true")


def test_resume_base_sha_is_cleared_after_phase_commits(repo):
    """C2 regression: leaving resume_base_sha set across phases would make a
    clean phase 2 trip the rogue-commit check on a multi-phase resumed run.

    Reproduces the failure shape directly: resume on a 2-phase plan with phase
    1 already marked complete in state, run phase 2, assert state.resume_base_sha
    is gone afterwards (so any subsequent phase falls through to last-completed
    commit_sha as baseline).
    """
    plan = _scratch_plan(repo, PLAN_TWO_PHASES)

    # Simulate phase 1 having already shipped in a prior run by committing it
    # here and pre-populating the state file the way conduct() would have.
    _stage(repo, "src/a.py", "x=1\n")
    _git(["commit", "-q", "-m", "conduct: phase 1 — First"], repo)
    phase1_sha = _git(["rev-parse", "HEAD"], repo).stdout.strip()

    state_dir = repo / ".conduct"
    state_dir.mkdir()
    _state_file_for(plan, repo).write_text(
        json.dumps(
            {
                "plan_path": str(plan),
                "base_sha": phase1_sha,  # arbitrary prior baseline
                "completed_phases": [
                    {
                        "index": 0,
                        "label": "1",
                        "title": "First",
                        "commit_sha": phase1_sha,
                        "tests": "passed",
                        "iterations": 0,
                    }
                ],
                "iteration_count": 0,
                "status": "awaiting_user",
                "blocker": None,
            }
        )
    )

    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (_stage(r, "src/b.py", "y=2\n"), _impl_report(0, ["src/b.py"]))[
            1
        ],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            resume=True,
        )
    )
    assert result.status == "awaiting_user", result.summary
    assert "resume_base_sha" not in result.state
    # Phase 2 was committed normally, no rogue-commit annotation.
    completed = result.state["completed_phases"]
    assert [p["label"] for p in completed] == ["1", "2"]
    assert completed[1]["commit_sha"] is not None
    assert completed[1].get("rogue_commit_sha") is None


# ---------------------------------------------------------------------------
# C3: default_lint_check probe (SKILL.md Preflight Step 3)
# ---------------------------------------------------------------------------


def _which_stub(present: set[str]):
    """Returns a shutil.which replacement that reports only ``present``.

    ``git`` is always resolvable because preflight hard-stops without it and
    these lint-detection tests want to exercise the lint-check branch, not
    the git-missing branch.
    """
    present_with_git = present | {"git"}
    return lambda name: f"/usr/bin/{name}" if name in present_with_git else None


def test_detect_lint_command_returns_none_when_nothing_available(tmp_path, monkeypatch):
    monkeypatch.setattr("conductor.shutil.which", _which_stub(set()))
    assert detect_lint_command(tmp_path) is None


def test_detect_lint_command_prefers_pre_commit(tmp_path, monkeypatch):
    (tmp_path / ".pre-commit-config.yaml").write_text("repos: []\n")
    (tmp_path / "Makefile").write_text("lint:\n\tpython -m flake8\n")
    (tmp_path / "package.json").write_text('{"scripts": {"lint": "eslint ."}}\n')
    monkeypatch.setattr(
        "conductor.shutil.which", _which_stub({"pre-commit", "make", "npm", "ruff"})
    )
    assert detect_lint_command(tmp_path) == ["pre-commit", "run", "--all-files"]


def test_detect_lint_command_skips_pre_commit_when_binary_missing(
    tmp_path, monkeypatch
):
    (tmp_path / ".pre-commit-config.yaml").write_text("repos: []\n")
    (tmp_path / "Makefile").write_text("lint:\n\tflake8\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))
    assert detect_lint_command(tmp_path) == ["make", "lint"]


def test_detect_lint_command_ignores_indented_make_lint_target(tmp_path, monkeypatch):
    (tmp_path / "Makefile").write_text("build:\n\tlint:\n\t\tflake8\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))
    assert detect_lint_command(tmp_path) is None


@pytest.mark.parametrize("fallback", ["npm", "ruff"])
def test_detect_lint_command_stops_on_make_probe_timeout(
    tmp_path, monkeypatch, fallback
):
    (tmp_path / "Makefile").write_text("lint:\n\ttrue\n")
    (tmp_path / "package.json").write_text('{"scripts": {"lint": "eslint ."}}\n')
    (tmp_path / "pyproject.toml").write_text("[project]\nname='x'\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make", fallback}))

    def time_out(argv, **kwargs):
        assert argv[-1] == "lint"
        raise subprocess.TimeoutExpired(argv, kwargs["timeout"])

    monkeypatch.setattr(subprocess, "run", time_out)
    assert detect_lint_command(tmp_path) is None
    notes: list[str] = []
    assert detect_lint_command(tmp_path, notes=notes) is None
    assert notes == ["make probe timed out after 5s"]


def test_detect_lint_command_falls_through_to_npm_run_lint(tmp_path, monkeypatch):
    (tmp_path / "package.json").write_text('{"scripts": {"lint": "eslint ."}}\n')
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"npm"}))
    assert detect_lint_command(tmp_path) == ["npm", "run", "lint"]


def test_detect_lint_command_falls_through_to_ruff_for_python_repo(
    tmp_path, monkeypatch
):
    (tmp_path / "pyproject.toml").write_text("[project]\nname='x'\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"ruff"}))
    assert detect_lint_command(tmp_path) == ["ruff", "check", "."]


def test_detect_lint_command_skips_ruff_when_no_python_signal(tmp_path, monkeypatch):
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"ruff"}))
    assert detect_lint_command(tmp_path) is None


def test_default_lint_check_returns_none_when_no_tool_available(tmp_path, monkeypatch):
    monkeypatch.setattr("conductor.shutil.which", _which_stub(set()))
    assert default_lint_check(tmp_path) is None


def test_default_lint_check_warns_on_make_probe_timeout(tmp_path, monkeypatch, capsys):
    (tmp_path / "Makefile").write_text("lint:\n\ttrue\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))

    def time_out(argv, **kwargs):
        raise subprocess.TimeoutExpired(argv, kwargs["timeout"])

    monkeypatch.setattr(subprocess, "run", time_out)
    assert default_lint_check(tmp_path) is None
    assert capsys.readouterr().err == "  Warning: make probe timed out after 5s\n"


def test_default_lint_check_runs_detected_command_and_reports_failure(
    tmp_path, monkeypatch
):
    """Use a Makefile + real ``make`` (the test harness already depends on
    Unix make presence for git, so this is portable). The lint target exits 1
    with an identifiable diagnostic that we expect surfaced in the result.
    """
    if shutil.which("make") is None:
        pytest.skip("make not available")
    (tmp_path / "Makefile").write_text(
        "lint:\n\t@echo 'fake lint failure: line too long'; exit 1\n"
    )
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))
    diag = default_lint_check(tmp_path)
    assert diag is not None
    assert "make lint" in diag
    assert "fake lint failure" in diag


def test_default_lint_check_returns_none_on_passing_check(tmp_path, monkeypatch):
    if shutil.which("make") is None:
        pytest.skip("make not available")
    (tmp_path / "Makefile").write_text("lint:\n\t@true\n")
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))
    assert default_lint_check(tmp_path) is None


def test_run_preflight_invokes_default_lint_check_when_no_override(repo, monkeypatch):
    """End-to-end: preflight without a stub uses default_lint_check, which
    detects the seeded Makefile lint failure and hard-stops before any spawn.
    """
    if shutil.which("make") is None:
        pytest.skip("make not available")
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    (repo / "Makefile").write_text(
        "lint:\n\t@echo 'preflight diagnostic seeded'; exit 1\n"
    )
    monkeypatch.setattr("conductor.shutil.which", _which_stub({"make"}))
    spawner = StubSpawner(repo)
    runner = StubTestRunner()

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "preflight_fail"
    assert "preflight diagnostic seeded" in result.diagnostic
    assert spawner.calls == []


def test_phase_with_no_slot_falls_back_to_repo_default(repo, capsys):
    """End-to-end: phase has no Test command, repo has pyproject pytest section.

    The conductor must resolve to ``uvx pytest`` and call the test runner with
    that command. We stub the runner to record the call, so the test does not
    actually invoke pytest.
    """
    plan = _scratch_plan(repo, PLAN_NO_TEST_CMD)
    (repo / "pyproject.toml").write_text("[tool.pytest.ini_options]\n")
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (_stage(r, "src/a.py", "x=1\n"), _impl_report(0, ["src/a.py"]))[
            1
        ],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "awaiting_user"
    assert runner.calls and runner.calls[0][0] == "uvx pytest"
    assert "Unfinished phases with no test command" not in capsys.readouterr().err


def test_state_file_written_by_conduct_matches_documented_schema(repo, monkeypatch):
    """Round-trip through conduct() and assert the on-disk state has the
    documented keys. Guards against drift between SKILL.md's schema block,
    STATE_REQUIRED_KEYS, and what conductor.py actually persists.
    """
    from tests.test_state import STATE_REQUIRED_KEYS  # type: ignore

    monkeypatch.delenv("CLAUDE_CODE_SESSION_ID", raising=False)
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (_stage(r, "src/a.py", "x=1\n"), _impl_report(0, ["src/a.py"]))[
            1
        ],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "awaiting_user"
    state_path = _state_file_for(plan, repo)
    on_disk = json.loads(state_path.read_text())
    missing = STATE_REQUIRED_KEYS - on_disk.keys()
    assert not missing, f"conductor-written state missing keys: {missing}"
    assert on_disk["last_summary"], "last_summary should be populated on handback"
    assert len(on_disk["plan_content_hash"]) == 40
    assert set(on_disk) <= conductor_mod.STATE_FIELDS
    assert on_disk["schema_version"] == 3
    assert "last_updated" in on_disk
    assert "session_id" not in on_disk


def test_status_constants_match_conductor_literals():
    tree = ast.parse(Path(conductor_mod.__file__).read_text())
    persisted = set()
    results = set()
    for node in ast.walk(tree):
        match node:
            case ast.Assign(
                targets=[
                    ast.Subscript(
                        value=ast.Name(id="state"), slice=ast.Constant(value="status")
                    )
                ],
                value=ast.Constant(value=status),
            ):
                persisted.add(status)
            case ast.Call(func=ast.Name(id="ConductResult"), keywords=keywords):
                results.update(
                    kw.value.value
                    for kw in keywords
                    if kw.arg == "status" and isinstance(kw.value, ast.Constant)
                )

    assert persisted == conductor_mod.PERSISTED_STATUSES
    assert results - persisted == conductor_mod.RESULT_ONLY_STATUSES


def test_nested_precommit_hook_failure_inside_retry_loop_recovers(repo):
    """Chain two hook failures: first commit fails, retry loop attempts a
    second commit, hook fails again, third attempt succeeds. Exercises the
    inner ``except _CommitHookFailure`` in ``_retry_after_hook_failure`` —
    the code path that handles a hook-fail inside a hook-retry iteration.
    """
    hooks_dir = repo / ".git" / "hooks"
    counter = repo / ".git" / "hook-counter"
    counter.write_text("0\n")
    hook = hooks_dir / "pre-commit"
    hook.write_text(
        textwrap.dedent(
            f"""\
            #!/bin/sh
            n=$(cat {counter})
            echo $((n+1)) > {counter}
            if [ "$n" = "0" ] || [ "$n" = "1" ]; then
              echo "hook failure $n" >&2
              exit 1
            fi
            exit 0
            """
        )
    )
    hook.chmod(0o755)

    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    def attempt(req, r):
        _stage(r, "src/a.py", f"v={req.iteration}\n")
        return _impl_report(req.iteration, ["src/a.py"])

    spawner.script("implementer", 0, attempt)
    spawner.script("implementer", 1, attempt)
    spawner.script("implementer", 2, attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    # Three _passing() results so every test invocation (initial + two retries)
    # returns success and the failure mode under test is the hook, not tests.
    runner = StubTestRunner(queue=[_passing(), _passing(), _passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert result.status == "awaiting_user", result
    # Two hook failures consumed two fix-loop iterations.
    assert result.state["iteration_count"] == 2
    log = _git(["log", "--oneline"], repo).stdout
    assert "phase 1" in log
    impl_calls = [c for c in spawner.calls if c.role == "implementer"]
    # Every hook failure should have been surfaced to a respawned implementer.
    hook_failures_seen = [c for c in impl_calls if "hook failure" in c.test_failures]
    assert len(hook_failures_seen) >= 2


def test_state_path_disambiguates_same_basename_plans(repo):
    """Two plans sharing a basename at different paths must not collide."""
    plans_a = repo / "docs" / "dev_plans"
    plans_a.mkdir(parents=True)
    plan_a = plans_a / "shared.md"
    plan_a.write_text("# A\n")

    plans_b = repo / "archive"
    plans_b.mkdir()
    plan_b = plans_b / "shared.md"
    plan_b.write_text("# B\n")

    sp_a = _state_file_for(plan_a, repo)
    sp_b = _state_file_for(plan_b, repo)
    assert sp_a != sp_b
    assert sp_a.parent == sp_b.parent
    assert sp_a.name.startswith("state-claude-shared-") and sp_a.suffix == ".json"
    assert sp_b.name.startswith("state-claude-shared-") and sp_b.suffix == ".json"


def test_legacy_state_file_migrates_on_load(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    legacy = state_dir / f"state-{plan.stem}.json"
    legacy_payload = {
        "plan_path": str(plan),
        "plan_content_hash": "a" * 40,
        "base_sha": "b" * 40,
        "phase_index": 0,
        "completed_phases": [],
        "last_summary": "",
        "iteration_count": 0,
        "status": "running",
        "blocker": None,
    }
    legacy.write_text(json.dumps(legacy_payload))

    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (_stage(r, "src/a.py", "x=1\n"), _impl_report(0, ["src/a.py"]))[
            1
        ],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )

    new_path = _state_file_for(plan, repo)
    assert new_path.exists()
    # Non-destructive bootstrap: legacy file preserved so the other runtime
    # (e.g. codex) can still bootstrap from it.
    assert legacy.exists()


def test_legacy_state_file_not_migrated_when_plan_path_differs(repo):
    """A same-basename neighbour's legacy state must not be hijacked."""
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    legacy = state_dir / f"state-{plan.stem}.json"
    # Recorded plan_path points at a different file with the same basename.
    other = repo / "archive" / f"{plan.stem}.md"
    other.parent.mkdir(parents=True)
    other.write_text("# other\n")
    legacy.write_text(json.dumps({"plan_path": str(other)}))

    from conductor import _migrate_legacy_state_file

    _migrate_legacy_state_file(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    assert legacy.exists()
    assert not _state_file_for(plan, repo).exists()


def test_legacy_state_file_migrates_optimistically_when_plan_path_missing(repo):
    """If the legacy file lacks a plan_path field, migrate optimistically."""
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    legacy = state_dir / f"state-{plan.stem}.json"
    legacy.write_text(json.dumps({"phase_index": 0, "iteration_count": 0}))

    from conductor import _migrate_legacy_state_file

    _migrate_legacy_state_file(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    # Non-destructive: legacy preserved for the other runtime's bootstrap.
    assert legacy.exists()
    assert _state_file_for(plan, repo).exists()


def test_conduct_refuses_symlinked_state_path(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    victim = repo / "victim.txt"
    victim.write_text("keep me\n")
    sp = _state_file_for(plan, repo)
    sp.symlink_to(victim)

    spawner = StubSpawner(repo)
    result = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=StubTestRunner()
        )
    )
    assert result.status == "preflight_fail"
    assert "unsafe conduct state path" in result.summary
    assert victim.read_text() == "keep me\n"
    assert spawner.calls == []


def test_safe_read_state_text_refuses_symlink(tmp_path):
    import conductor as _conductor

    state_path = tmp_path / "state.json"
    victim = tmp_path / "victim.json"
    victim.write_text('{"status": "running"}\n')
    state_path.symlink_to(victim)

    with pytest.raises(RuntimeError):
        _conductor._safe_read_state_text(state_path)


def test_abort_run_refuses_symlinked_state_path(repo):
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    victim = repo / "victim.txt"
    victim.write_text("keep me\n")
    sp = _state_file_for(plan, repo)
    sp.symlink_to(victim)

    result = abort_run(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    assert result.status == "blocked"
    assert victim.read_text() == "keep me\n"
    assert sp.is_symlink()


def test_legacy_state_migration_blocks_without_following_symlink(repo):
    """A symlinked legacy state file must not be followed during migration;
    its owner is unknown, so it blocks rather than starting over."""
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    victim = repo / "victim.json"
    victim.write_text(json.dumps({"plan_path": str(plan)}))
    legacy = state_dir / f"state-{plan.stem}.json"
    legacy.symlink_to(victim)

    from conductor import LegacyStateMigrationError, _migrate_legacy_state_file

    with pytest.raises(LegacyStateMigrationError, match="not a regular file"):
        _migrate_legacy_state_file(
            ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
        )
    assert legacy.is_symlink()
    assert victim.exists()
    assert not _state_file_for(plan, repo).exists()


def test_state_path_includes_runtime_author(repo):
    """Phase 1: state path MUST embed the runtime author prefix.

    Codex-side mirror will use `state-codex-...`; the two runtimes are forbidden
    from sharing the same state file.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    sp = _state_file_for(plan, repo)
    assert sp.name.startswith("state-claude-"), sp.name
    # The plan stem and digest are preserved after the runtime prefix.
    assert plan.stem in sp.name


def test_legacy_shared_state_does_not_skip_other_runtime(repo):
    """Bootstrap from a legacy file MUST NOT delete/rename it.

    Both runtimes need to be able to bootstrap from the same legacy snapshot.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    state_dir = repo / ".conduct"
    state_dir.mkdir()
    # Pre-runtime-partition legacy: state-<stem>-<digest>.json
    from conductor import _pre_partition_state_path

    legacy = _pre_partition_state_path(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    legacy_payload = {
        "plan_path": str(plan),
        "plan_content_hash": "a" * 40,
        "base_sha": "b" * 40,
        "phase_index": 0,
        "completed_phases": [],
        "last_summary": "",
        "iteration_count": 0,
        "status": "running",
        "blocker": None,
    }
    legacy.write_text(json.dumps(legacy_payload))

    from conductor import _migrate_legacy_state_file

    _migrate_legacy_state_file(
        ConductOptions(plan_path=plan, repo_root=repo, spawn=lambda r: "")
    )
    # Bootstrap populated the runtime-specific path...
    sp = _state_file_for(plan, repo)
    assert sp.exists()
    bootstrapped = json.loads(sp.read_text())
    assert bootstrapped["state_author"] == "claude"
    # ...and left the legacy file untouched so codex can bootstrap from it too.
    assert legacy.exists()


def test_runtime_specific_locks_do_not_collide(repo):
    """The lock filename is derived from the state path, so the runtime prefix
    propagates to the lock. A hypothetical codex-side path MUST yield a
    distinct lock filename from the claude-side path.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    claude_sp = _state_file_for(plan, repo)
    claude_lock = claude_sp.with_suffix(claude_sp.suffix + ".lock")
    # Simulate the codex-side path by substituting the prefix in the same
    # directory; the codex mirror's `_state_path` produces this name.
    codex_sp = claude_sp.parent / claude_sp.name.replace(
        "state-claude-", "state-codex-", 1
    )
    codex_lock = codex_sp.with_suffix(codex_sp.suffix + ".lock")
    assert claude_sp != codex_sp
    assert claude_lock != codex_lock
    assert "state-claude-" in claude_lock.name
    assert "state-codex-" in codex_lock.name


def test_resume_after_above_marker_edit_refreshes_marker_and_resyncs_state_hash(
    repo, capsys
):
    """End-to-end: complete phase 1 → edit the contract section above the marker
    (simulating a phase that legitimately amended the plan) → /conduct --resume
    should auto-refresh the marker AND resync state.plan_content_hash to the
    new value rather than leaving it pointing at the pre-edit hash.
    """
    from marker import compute_plan_hash

    plan = _scratch_plan(repo, PLAN_TWO_PHASES)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n")
            if req.phase_label == "1"
            else _stage(r, "src/b.py", "y=2\n"),
            _impl_report(0, [f"src/{'a' if req.phase_label == '1' else 'b'}.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing(), _passing()])

    first = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert first.status == "awaiting_user"
    pre_state = json.loads(_state_file_for(plan, repo).read_text())
    pre_hash = pre_state["plan_content_hash"]

    # Phase 2 amends the contract section above the marker. The marker hash is
    # now stale; the workspace below the marker is untouched.
    text = plan.read_text()
    assert "Phase 2: Second" in text
    plan.write_text(text.replace("Phase 2: Second", "Phase 2: Second (refined)"))
    new_plan_hash = compute_plan_hash(plan)
    assert new_plan_hash != pre_hash  # sanity

    second = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            resume=True,
        )
    )
    assert second.status == "awaiting_user"
    # Marker line itself was rewritten; state's recorded hash matches it.
    post_state = json.loads(_state_file_for(plan, repo).read_text())
    assert post_state["plan_content_hash"] == compute_plan_hash(plan)
    assert post_state["plan_content_hash"] != pre_hash
    # Stderr trail confirms preflight took the auto-refresh path, not the
    # hard-stop path.
    assert "auto-refreshed on resume" in capsys.readouterr().err


def test_lifecycle_edit_keeps_marker_valid_and_resume_accepts_unmasked_state_hash(repo):
    """A Status edit does not stale a masked-signed plan, and a conduct state
    recorded under the old (unmasked) hash resumes without a hard stop."""
    from marker import compute_plan_hash, compute_unmasked_plan_hash

    body = PLAN_TWO_PHASES.replace(
        "# Scratch\n", "# Scratch\n\n**Status**: In Progress\n\n", 1
    )
    plan = _scratch_plan(repo, body)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing(), _passing()])

    first = conduct(
        ConductOptions(
            plan_path=plan, repo_root=repo, spawn=spawner, test_runner=runner
        )
    )
    assert first.status == "awaiting_user"

    # A lifecycle edit above the marker leaves the marker valid.
    plan.write_text(plan.read_text().replace("In Progress", "Shipped"))
    assert marker_is_stale(plan) is False

    # A state written by 0.14.0 holds the unmasked hash.
    state_file = _state_file_for(plan, repo)
    state = json.loads(state_file.read_text())
    unmasked = compute_unmasked_plan_hash(plan)
    assert unmasked != compute_plan_hash(plan)
    state["plan_content_hash"] = unmasked
    state_file.write_text(json.dumps(state))

    second = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            resume=True,
        )
    )
    assert second.status == "awaiting_user"
    post_state = json.loads(state_file.read_text())
    assert post_state["plan_content_hash"] == compute_plan_hash(plan)


def test_resume_blocks_when_reviewed_edit_changes_completed_phase_prefix(repo):
    plan = _scratch_plan(repo, PLAN_TWO_PHASES, name="a plan with 'quotes'.md")
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())

    first = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(queue=[_passing()]),
        )
    )
    assert first.status == "awaiting_user"

    plan.write_text(
        plan.read_text().replace(
            "### Phase 1: First",
            "### Phase 0: Inserted\n\n- [ ] new task\n\n### Phase 1: First",
            1,
        )
    )
    write_marker(plan)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=StubTestRunner(),
            resume=True,
        )
    )

    assert result.status == "blocked"
    assert "completed phase prefix" in result.summary
    assert "position 1" in (result.diagnostic or "")
    abort = result.diagnostic.splitlines()[-1].removeprefix("Run: ")
    assert shlex.split(abort) == ["/conduct", "--abort-run", str(plan)]


# ---------------------------------------------------------------------------
# Phase 1: progress-aware iteration bound + forward-compat loader
# ---------------------------------------------------------------------------

import inspect
import warnings as _warnings

import conductor as _conductor_mod


def _stalling_attempt(req, r):
    """Each respawn re-stages the same content. Produces an identical staged
    diff stat across iterations → identical signature → stall detector fires.
    """
    _stage(r, "src/a.py", "STALLED=1\n")
    return _impl_report(req.iteration, ["src/a.py"])


def _progressing_attempt(req, r):
    """Each respawn stages a different number of lines, so the canonical
    ``--stat`` summary (insertions/deletions counts) differs every iteration
    and the signature never repeats — the stall detector therefore never
    fires.
    """
    # Each iteration produces a strictly different line count, which is what
    # ``git diff --cached --stat`` keys on.
    body = "\n".join(f"line_{n}=1" for n in range(req.iteration + 1)) + "\n"
    _stage(r, "src/a.py", body)
    return _impl_report(req.iteration, ["src/a.py"])


def test_stall_blocks_at_threshold(repo):
    """``stall-blocks-at-threshold`` — 2 matching signatures after the first
    block the fix-loop: ``iteration_count == 3`` AND ``stall_count == 2``
    with blocker ``stall_threshold exceeded``.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _stalling_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 6)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            stall_threshold=2,
            max_iterations=8,
            max_iterations_ceiling=8,
        )
    )
    assert result.status == "blocked"
    assert result.state["blocker"] == "stall_threshold exceeded"
    assert result.state["iteration_count"] == 3, result.state
    assert result.state["stall_count"] == 2, result.state


def test_progress_resets_counter(repo):
    """``progress-resets-counter`` — stall → progress → stall: counter resets,
    only 1 stall counted (not 2 → no block).
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)

    # Iter 0 and 1 stage identical content (one stall match), iter 2 stages
    # different content (resets), iter 3 finally passes the test runner.
    spawner.script("implementer", 0, _stalling_attempt)
    spawner.script("implementer", 1, _stalling_attempt)  # match → stall_count=1
    spawner.script("implementer", 2, _progressing_attempt)  # diff → reset
    spawner.script("implementer", 3, _progressing_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing(), _failing(), _failing(), _passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            stall_threshold=2,
            max_iterations=8,
            max_iterations_ceiling=8,
        )
    )
    # Phase completed; the run did not block on stall threshold.
    assert result.status == "awaiting_user", result
    # stall_count was reset by the progressing iteration.
    assert result.state["stall_count"] == 0


def test_hard_ceiling_blocks_at_9(repo):
    """``hard-ceiling-blocks-at-9`` — every iter has a NEW signature so the
    stall detector never fires; ceiling fires when ``iteration_count == 9``
    with reason ``max_iterations_ceiling exceeded``.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(12):
        spawner.script("implementer", i, _progressing_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 12)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            stall_threshold=99,  # effectively off
            max_iterations=99,  # legacy off
            max_iterations_ceiling=8,
        )
    )
    assert result.status == "blocked"
    assert result.state["blocker"] == "max_iterations_ceiling exceeded"
    assert result.state["iteration_count"] == 9


def test_stall_survives_resume(repo):
    """``stall-survives-resume`` — write state mid-stall (1 signature
    persisted); ``--resume``; hit identical signature; block at threshold.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _stalling_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 6)

    # Run once with stall_threshold=3 so the run blocks after match #3 not
    # #2. We'll then resume with stall_threshold=2 and the persisted stall
    # history will fire on the very next match.
    first = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            stall_threshold=3,
            max_iterations=8,
            max_iterations_ceiling=8,
        )
    )
    assert first.status == "blocked", first  # blocked on stall_threshold=3
    # Persisted state shows the rolling window of length 2.
    state_path = _state_file_for(plan, repo)
    persisted = json.loads(state_path.read_text())
    assert persisted["stall_signatures"], persisted
    assert len(persisted["stall_signatures"]) == 2

    # Re-arm state for the resume scenario: status back to running, but keep
    # stall_signatures so the survives-resume invariant is tested directly.
    persisted["status"] = "running"
    persisted["blocker"] = None
    # Carry exactly one signature forward — simulating "we resumed mid-stall
    # before the second match".
    persisted["stall_signatures"] = persisted["stall_signatures"][-1:]
    persisted["stall_count"] = 0
    persisted["iteration_count"] = 1
    state_path.write_text(json.dumps(persisted))

    spawner2 = StubSpawner(repo)
    for i in range(6):
        spawner2.script("implementer", i, _stalling_attempt)
    spawner2.script("test-writer", 0, lambda req, r: _test_report())
    runner2 = StubTestRunner(queue=[_failing()] * 6)

    second = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner2,
            test_runner=runner2,
            stall_threshold=2,
            max_iterations=8,
            max_iterations_ceiling=8,
            resume=True,
        )
    )
    assert second.status == "blocked"
    assert second.state["blocker"] == "stall_threshold exceeded"


def test_pre_commit_hook_stall_fires_bound(repo):
    """``pre-commit-hook-stall-fires-bound`` — hook-retry path; identical
    hook output across iterations; ``failing_tests`` extracted (e.g.
    ``ruff``); signature matches across iterations; stall fires via helper;
    ``iteration_count`` advances exactly once per iteration.
    """
    hooks_dir = repo / ".git" / "hooks"
    hook = hooks_dir / "pre-commit"
    # Hook always fails with a real pre-commit-style ruff output.
    hook.write_text(
        textwrap.dedent(
            """\
            #!/bin/sh
            echo "ruff....................Failed" >&2
            echo "src/a.py:1:1: F401 'os' imported but unused" >&2
            exit 1
            """
        )
    )
    hook.chmod(0o755)

    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _stalling_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    # Tests pass; only the hook fails.
    runner = StubTestRunner(queue=[_passing()] * 6)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            stall_threshold=2,
            max_iterations=8,
            max_iterations_ceiling=8,
        )
    )
    assert result.status == "blocked"
    assert result.state["blocker"] == "stall_threshold exceeded"
    # Hook id was extracted from the pre-commit summary line.
    from conductor import _extract_failing_hook_ids

    parsed = _extract_failing_hook_ids("ruff....................Failed\n")
    assert parsed == ["ruff"], parsed
    # iteration_count advanced once per iteration (never twice in the same
    # round). With stall_threshold=2 we expect exactly 3 hook-failing
    # iterations before the block.
    assert result.state["iteration_count"] == 3


def test_helper_is_single_increment_source_three_sites():
    """``helper-is-single-increment-source-three-sites`` — structural
    invariant: ``_check_iteration_bound`` is the only ``iteration_count +=
    1`` site in the module, and is invoked from each of three call sites
    (``_run_phase`` test-failure, ``_commit_phase`` hook-failure,
    ``_retry_after_hook_failure``). Verifies (a) the helper bumps the
    counter by exactly +1 per invocation; (b) the source code at each call
    site contains a ``_check_iteration_bound`` invocation; (c) no other
    code in conductor.py performs ``iteration_count += 1`` outside the
    helper.
    """
    # (a) helper bumps by exactly +1 — direct call.
    from conductor import ConductOptions, _check_iteration_bound

    opts = ConductOptions(
        plan_path=Path("/tmp/x.md"),
        repo_root=Path("/tmp"),
        spawn=lambda r: "",
        stall_threshold=2,
        max_iterations=99,
        max_iterations_ceiling=99,
    )
    state = {"iteration_count": 0, "stall_signatures": [], "stall_count": 0}
    res = _check_iteration_bound(state, opts, "sig-A")
    assert res is None
    assert state["iteration_count"] == 1
    res = _check_iteration_bound(state, opts, "sig-B")
    assert res is None
    assert state["iteration_count"] == 2

    # (b) the source contains a call to the helper from each of the three
    # named functions (look up by symbol, not line number).
    src = inspect.getsource(_conductor_mod)
    for fn_name in ("_run_phase", "_commit_phase", "_retry_after_hook_failure"):
        fn = getattr(_conductor_mod, fn_name)
        fn_src = inspect.getsource(fn)
        assert "_check_iteration_bound(" in fn_src, (
            f"{fn_name} does not invoke _check_iteration_bound"
        )

    # (c) no other ``iteration_count += 1`` outside the helper. Skip lines
    # that are inside docstrings / comments by requiring the substring
    # ``state["iteration_count"]`` (the executable shape) rather than the
    # textual ``iteration_count += 1`` which appears in prose docstrings.
    increment_sites = [
        line
        for line in src.splitlines()
        if 'state["iteration_count"]' in line
        and "+= 1" in line
        # Exclude docstring/comment occurrences.
        and "`" not in line
        and not line.lstrip().startswith("#")
    ]
    # Exactly one in the module — inside _check_iteration_bound. The helper's
    # own line uses ``state["iteration_count"] = state.get(... , 0) + 1`` so
    # it does not match this grep; that confirms NO ``+= 1`` survives at any
    # of the three call sites.
    assert increment_sites == [], (
        f"unexpected `iteration_count += 1` outside helper: {increment_sites}"
    )


def test_legacy_max_iterations_default_3_stalled(repo):
    """``legacy-max-iterations-default-3-stalled`` — flat-3 legacy cap on a
    stalled phase. With ``no_progress_detection=True`` the legacy cap is the
    only bound that fires; with the default it fires at iter 4 (stall would
    have fired earlier, so this case explicitly disables progress detection
    to surface the legacy semantics).
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _stalling_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 6)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            no_progress_detection=True,
            # max_iterations default 3 preserved
        )
    )
    assert result.status == "blocked"
    assert result.state["blocker"] == "max_iterations exceeded (legacy)"
    assert result.state["iteration_count"] == 4


def test_legacy_max_iterations_default_3_progressing_also_blocks(repo):
    """``legacy-max-iterations-default-3-progressing-also-blocks`` —
    progressing signatures every iter; with progress detection OFF the legacy
    cap still blocks at iter 4 with blocker ``max_iterations exceeded
    (legacy)``.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _progressing_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 6)

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
            no_progress_detection=True,
        )
    )
    assert result.status == "blocked"
    assert result.state["blocker"] == "max_iterations exceeded (legacy)"
    assert result.state["iteration_count"] == 4


# ---------------------------------------------------------------------------
# Forward-compat loader: unknown schema_version
# ---------------------------------------------------------------------------


def _reset_unknown_schema_warned_flag() -> None:
    """Reset module-level one-shot ``_UNKNOWN_SCHEMA_VERSION_WARNED`` so the
    suppressed-on-second-load and refires-after-resume tests don't interact.
    """
    if hasattr(_conductor_mod, "_UNKNOWN_SCHEMA_VERSION_WARNED"):
        _conductor_mod._UNKNOWN_SCHEMA_VERSION_WARNED = False


def _write_unknown_schema_state(plan: Path, repo: Path, version: int = 99) -> Path:
    """Write a minimally-valid state file at the expected location with an
    unknown ``schema_version``. Returns the state path for inspection.
    """
    state_dir = repo / ".conduct"
    state_dir.mkdir(exist_ok=True)
    state_path = _state_file_for(plan, repo)
    state_path.write_text(
        json.dumps(
            {
                "schema_version": version,
                "plan_path": str(plan),
                "plan_content_hash": "a" * 40,
                "base_sha": "b" * 40,
                "phase_index": 0,
                "completed_phases": [],
                "last_summary": "",
                "iteration_count": 0,
                "status": "running",
                "blocker": None,
                # A "future" field the v1 loader doesn't know about — it must
                # be tolerated, not rejected.
                "future_only_field": {"foo": "bar"},
            }
        )
    )
    return state_path


def test_unknown_schema_version_99_resumes_with_warning(repo):
    """``unknown-schema-version-99-resumes-with-warning`` — write state file
    with ``schema_version: 99``; load it via a normal conduct invocation;
    read succeeds AND warning emitted once.
    """
    _reset_unknown_schema_warned_flag()
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    _write_unknown_schema_state(plan, repo, version=99)

    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    with _warnings.catch_warnings(record=True) as caught:
        _warnings.simplefilter("always")
        result = conduct(
            ConductOptions(
                plan_path=plan,
                repo_root=repo,
                spawn=spawner,
                test_runner=runner,
                resume=True,
            )
        )

    assert result.status == "awaiting_user", result
    matched = [w for w in caught if "schema_version=99" in str(w.message)]
    assert len(matched) == 1, [str(w.message) for w in caught]


def test_unknown_schema_version_warning_suppressed_on_second_load_same_process(repo):
    """``unknown-schema-version-warning-suppressed-on-second-load-same-process``
    — two consecutive loads in the same Python process emit the warning
    exactly once.
    """
    _reset_unknown_schema_warned_flag()
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    _write_unknown_schema_state(plan, repo, version=99)

    from conductor import _load_or_init_state

    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda r: "",
        resume=True,
    )

    with _warnings.catch_warnings(record=True) as caught:
        _warnings.simplefilter("always")
        _load_or_init_state(opts)
        _load_or_init_state(opts)

    matched = [w for w in caught if "schema_version=99" in str(w.message)]
    assert len(matched) == 1, [str(w.message) for w in caught]


def test_unknown_schema_version_warning_refires_after_resume(repo):
    """``unknown-schema-version-warning-refires-after-resume`` — simulate a
    fresh Python process by resetting the module-level one-shot flag
    directly (a true fresh process re-imports the module so the flag starts
    False). Load again; warning re-fires.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    _write_unknown_schema_state(plan, repo, version=99)

    from conductor import _load_or_init_state

    opts = ConductOptions(
        plan_path=plan,
        repo_root=repo,
        spawn=lambda r: "",
        resume=True,
    )

    # First load → expected to warn.
    _reset_unknown_schema_warned_flag()
    with _warnings.catch_warnings(record=True) as first_caught:
        _warnings.simplefilter("always")
        _load_or_init_state(opts)
    assert any("schema_version=99" in str(w.message) for w in first_caught)

    # Simulate "fresh --resume invocation" by resetting the flag (a real new
    # Python process starts with module globals reinitialised).
    # The resume load above rewrote the file at the current version, so seed
    # the future-version file again for the "new process" read.
    _write_unknown_schema_state(plan, repo, version=99)
    _reset_unknown_schema_warned_flag()
    with _warnings.catch_warnings(record=True) as second_caught:
        _warnings.simplefilter("always")
        _load_or_init_state(opts)
    assert any("schema_version=99" in str(w.message) for w in second_caught), (
        "warning did not re-fire after simulated fresh process"
    )


# ---------------------------------------------------------------------------
# Startup validator: stall_threshold vs max_iterations misconfiguration
# ---------------------------------------------------------------------------


def test_stall_threshold_greater_than_max_iterations_warns(repo):
    """``stall-threshold-greater-than-max-iterations-warns`` — startup
    validator emits a warning when stall_threshold >= max_iterations AND
    progress detection is on (the misconfiguration where the legacy cap
    will always win).
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x=1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    with _warnings.catch_warnings(record=True) as caught:
        _warnings.simplefilter("always")
        conduct(
            ConductOptions(
                plan_path=plan,
                repo_root=repo,
                spawn=spawner,
                test_runner=runner,
                stall_threshold=5,
                max_iterations=3,
                no_progress_detection=False,
            )
        )
    matched = [
        w
        for w in caught
        if "stall_threshold" in str(w.message) and "max_iterations" in str(w.message)
    ]
    assert matched, [str(w.message) for w in caught]


def test_stall_threshold_greater_than_max_iterations_legacy_dominates(repo):
    """``stall-threshold-greater-than-max-iterations-legacy-dominates`` —
    same misconfiguration with progress detection ON; on a stalled phase
    the legacy cap actually fires at iter 4 with blocker ``max_iterations
    exceeded (legacy)``.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    for i in range(6):
        spawner.script("implementer", i, _stalling_attempt)
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_failing()] * 6)

    with _warnings.catch_warnings():
        _warnings.simplefilter("ignore")
        result = conduct(
            ConductOptions(
                plan_path=plan,
                repo_root=repo,
                spawn=spawner,
                test_runner=runner,
                stall_threshold=5,
                max_iterations=3,
                max_iterations_ceiling=8,
                no_progress_detection=False,
            )
        )
    assert result.status == "blocked"
    assert result.state["blocker"] == "max_iterations exceeded (legacy)"
    assert result.state["iteration_count"] == 4


def test_plan_id_helpers_are_distinguishable_by_name_and_doc():
    """Round-4 delta: the rename + dual-derivation doc block must hold.

    Asserts (a) the new name is exposed, (b) the old name has gone, (c) the
    module-level warning block flagging the two derivations is present in the
    source. The substrings are load-bearing — the round-4 doc-presence audit
    greps for them verbatim.
    """
    import inspect

    import conductor

    assert hasattr(conductor, "_state_path")
    assert hasattr(conductor, "_compute_cross_runtime_plan_id")
    assert not hasattr(conductor, "_compute_plan_id"), (
        "old name must not be reintroduced — it collided with _state_path's "
        "rel-path digest semantically"
    )

    source = inspect.getsource(conductor)
    assert "DO NOT use _state_path's digest for cross-runtime handoffs" in source
    assert "DO NOT use _compute_cross_runtime_plan_id for state-file naming" in source


def test_step_8_impl_commit_has_conducted_by_trailer(repo):
    """Round-4 delta: every Step-8.3 boundary commit carries a
    ``Conducted-By: claude`` trailer on its own line at the end of the body.
    """
    plan = _scratch_plan(repo, PLAN_ONE_PHASE)
    spawner = StubSpawner(repo)
    spawner.script(
        "implementer",
        0,
        lambda req, r: (
            _stage(r, "src/a.py", "x = 1\n"),
            _impl_report(0, ["src/a.py"]),
        )[1],
    )
    spawner.script("test-writer", 0, lambda req, r: _test_report())
    runner = StubTestRunner(queue=[_passing()])

    result = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=spawner,
            test_runner=runner,
        )
    )
    assert result.status == "awaiting_user"

    body = _git(["log", "-1", "--format=%B"], repo).stdout
    lines = [ln for ln in body.splitlines() if ln.strip()]
    assert lines[-1] == "Conducted-By: claude", (
        f"expected Conducted-By trailer on its own line at end of body; got:\n{body!r}"
    )
    assert lines[0] == "conduct: phase 1 — Add a file"
    assert "Tests:" not in body


# ---------------------------------------------------------------------------
# Phase 2 regression: legacy mode acquires the lock once per --resume
# ---------------------------------------------------------------------------


def test_legacy_no_flags_handback_per_phase(repo, lock_counter):
    """Without ``--autonomous``, ``conduct()`` MUST acquire the lock exactly
    once per invocation and hand back after each phase. For an N-phase plan
    walked by N successive ``--resume`` calls, the total lock-acquisition
    count is N — one per Python entry. The byte-for-byte handback summary
    format (Phase / Spawn / Tests / Iterations) is preserved.
    """
    plan = _scratch_plan(repo, PLAN_TWO_PHASES)

    def make_spawner():
        s = StubSpawner(repo)
        s.script(
            "implementer",
            0,
            lambda req, r: (
                _stage(r, f"src/{'a' if req.phase_label == '1' else 'b'}.py", "v=1\n"),
                _impl_report(0, [f"src/{'a' if req.phase_label == '1' else 'b'}.py"]),
            )[1],
        )
        s.script("test-writer", 0, lambda req, r: _test_report())
        return s

    # First invocation — phase 1.
    r1 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=make_spawner(),
            test_runner=StubTestRunner(queue=[_passing()]),
        )
    )
    assert r1.status == "awaiting_user"
    assert len(r1.state["completed_phases"]) == 1
    # Byte-for-byte preserved handback shape.
    assert r1.summary.startswith("Phase 1: First\n")
    assert "  Spawn: " in r1.summary
    assert "  Tests: passed\n" in r1.summary
    assert "  Iterations: 0\n" in r1.summary
    assert r1.next_command == f"Run: /conduct --resume {plan}"
    assert lock_counter.count == 1

    # Second invocation (resume) — phase 2. Lock counter advances to 2.
    r2 = conduct(
        ConductOptions(
            plan_path=plan,
            repo_root=repo,
            spawn=make_spawner(),
            test_runner=StubTestRunner(queue=[_passing()]),
            resume=True,
        )
    )
    assert r2.status == "awaiting_user"
    assert len(r2.state["completed_phases"]) == 2
    assert r2.summary.startswith("Phase 2: Second\n")
    assert lock_counter.count == 2
