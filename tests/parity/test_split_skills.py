"""Structure of the skills that keep a short SKILL.md and load step files.

The prose itself is pinned elsewhere, on the text `scripts/assemble-skill.py`
puts back together. These tests pin the split: that the core stays small, that
every step file is reachable, and that the core tells the reader how to load one.
"""

from __future__ import annotations

import fnmatch
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
ASSEMBLE = ROOT / "scripts/assemble-skill.py"
SPLIT = (
    "conduct",
    "deep-review",
    "release",
    "review-gauntlet",
    "review-plan",
    "update-docs",
)
# Bytes, about four per token. The ceiling is for every skill; a skill that
# reaches it moves detail into references/ instead of raising the number.
MAX_CORE = 32_000
# Claude Code re-attaches only the first 5,000 tokens of a skill after
# auto-compaction, so the reload rule has to sit inside them.
COMPACTION_KEEPS = 5_000 * 4
# One Read call returns at most 25,000 tokens.
MAX_REFERENCE = 25_000 * 4

ALL_SKILLS = sorted(ROOT.glob("plugins/*/skills/*/SKILL.md"))
SPLIT_SKILLS = [
    ROOT / "plugins" / mirror / "skills" / skill / "SKILL.md"
    for mirror in ("skein", "skein-codex")
    for skill in SPLIT
]


def _label(path: Path) -> str:
    return f"{path.parts[-4]}/{path.parent.name}"


def _raw(mirror: str, path: str) -> str:
    return (ROOT / "plugins" / mirror / "skills" / path).read_text()


BOTH_MIRRORS = pytest.mark.parametrize("mirror", ["skein", "skein-codex"])


def _step_files(skill: Path) -> list[Path]:
    return [
        path
        for path in sorted((skill.parent / "references").glob("*.md"))
        if path.read_text().startswith("<!-- reference:")
    ]


@pytest.mark.parametrize("skill", ALL_SKILLS, ids=_label)
def test_skill_stays_within_the_size_ceiling(skill: Path) -> None:
    size = len(skill.read_bytes())
    assert size <= MAX_CORE, f"{size} bytes; move step detail into references/"


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_step_files_fit_one_read(skill: Path) -> None:
    files = _step_files(skill)
    assert files, "a split skill has step files"
    for path in files:
        assert len(path.read_bytes()) <= MAX_REFERENCE, path.name


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_reload_rule_survives_compaction(skill: Path) -> None:
    kept = skill.read_bytes()[:COMPACTION_KEEPS].decode(errors="ignore")
    assert "\n## How to Use This File\n" in kept
    assert kept.count("- **Read before you act.** ") == 1
    reload_rule = re.search(
        r"^- \*\*After compaction, read again\.\*\* .*$", kept, re.MULTILINE
    )
    assert reload_rule
    assert "SKILL.md` and " in reload_rule[0]
    if skill.parent.name == "release":
        assert (
            "A user confirmation given before the compaction does not count"
            in reload_rule[0]
        )


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_core_says_how_to_resolve_the_plugin_root(skill: Path) -> None:
    text = skill.read_text()
    if "skein-codex" in skill.parts:
        assert "Paths are relative to `$SKILL_DIR`." in text
        for path in _step_files(skill):
            assert "${CLAUDE_PLUGIN_ROOT}" not in path.read_text(), path.name
    else:
        # Claude Code substitutes the variable in SKILL.md only.
        assert "`CLAUDE_PLUGIN_ROOT='${CLAUDE_PLUGIN_ROOT}'`" in text


def _fences_using_the_root(path: Path) -> list[str]:
    fences = re.findall(
        r"^ *```\w*\n(.*?)^ *```$", path.read_text(), re.MULTILINE | re.DOTALL
    )
    return [body for body in fences if "${CLAUDE_PLUGIN_ROOT}" in body]


ROOT_CHECK = '[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]]'


def _run_guard(
    guard: str, root_line: str, shell: str = "bash", cwd: Path | None = None
) -> subprocess.CompletedProcess[str]:
    # `eval` is how the Bash tool runs a call.
    call = f"{root_line}\n{guard}\necho reached"
    return subprocess.run(
        [shell, "-c", 'eval "$1"', shell, call],
        capture_output=True,
        text=True,
        check=False,
        cwd=cwd,
        env={"PATH": "/usr/bin:/bin"},
    )


def test_a_missing_plugin_root_stops_a_recipe_before_it_runs() -> None:
    """Without the guard, a failed `source` lets the rest of a round carry on."""
    guards: set[str] = set()
    recipes = 0
    for skill in SPLIT_SKILLS:
        for path in [skill, *_step_files(skill)]:
            for body in _fences_using_the_root(path):
                if path == skill and body.startswith("Read "):
                    continue  # a message to a subagent, not a command
                recipes += 1
                guard, _, rest = body.partition("\n")
                assert guard.lstrip().startswith(f"{ROOT_CHECK} || "), (
                    f"{path}: {body[:80]}"
                )
                assert guard.lstrip() not in rest, path.name
                guards.add(guard.lstrip())
    assert recipes > 30
    assert len(guards) == 1
    guard = guards.pop()
    # Unset, and the literal text a reader copies from an unsubstituted SKILL.md.
    for root_line in ("", "CLAUDE_PLUGIN_ROOT='${CLAUDE_PLUGIN_ROOT}'"):
        done = _run_guard(guard, root_line)
        assert done.returncode != 0 and done.stdout == ""
        assert "CLAUDE_PLUGIN_ROOT: not set" in done.stderr
    done = _run_guard(guard, f"CLAUDE_PLUGIN_ROOT='{ROOT}/plugins/skein'")
    assert done.stdout == "reached\n", done.stderr


def _shipped_guard() -> str:
    """The guard line. Another test proves that every recipe has the same one."""
    dispatch = ROOT / "plugins/skein/skills/deep-review/references/dispatch.md"
    return _fences_using_the_root(dispatch)[0].partition("\n")[0]


@pytest.mark.parametrize(
    "shell",
    [
        "bash",
        pytest.param(
            "zsh",
            marks=pytest.mark.skipif(
                not shutil.which("zsh"), reason="zsh not installed"
            ),
        ),
    ],
)
def test_a_relative_plugin_root_never_passes_the_guard(
    tmp_path: Path, shell: str
) -> None:
    """A reviewed checkout can hold a directory with any relative name."""
    literal = "${CLAUDE_PLUGIN_ROOT}"
    absolute = tmp_path / "it's a $(touch pwned) plugin"
    names = [literal, "plugin", "./plugin", "../here/plugin", "~", "-d", "*"]
    here = tmp_path / "here"
    for base in (*(here / name for name in names), absolute):
        (base / "skills").mkdir(parents=True, exist_ok=True)
    guard = _shipped_guard()
    assert guard.startswith(f"{ROOT_CHECK} || ")
    quoted = "'" + str(absolute).replace("'", "'\\''") + "'"
    accepted = {quoted: True, "''": False, "'/no-such-plugin'": False}
    for value, passes in ({f"'{name}'": False for name in names} | accepted).items():
        done = _run_guard(guard, f"CLAUDE_PLUGIN_ROOT={value}", shell, here)
        assert (done.returncode == 0) == passes, value
        assert done.stdout == ("reached\n" if passes else ""), value
        assert ("CLAUDE_PLUGIN_ROOT: not set" in done.stderr) != passes, value
    assert not (here / "pwned").exists()


def test_no_root_check_accepts_a_relative_path() -> None:
    """The old form tested only the directory."""
    old = '[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ]'
    places = [*(ROOT / "plugins/skein").rglob("*.md")]
    places += [
        ROOT / "scripts/assemble-skill.py",
        ROOT / "scripts/check-prompt-parity.sh",
    ]
    found = [str(p.relative_to(ROOT)) for p in places if old in p.read_text()]
    assert not found


def test_an_inline_check_reports_a_missing_plugin_root_first() -> None:
    """Without the guard, an unset root reads as a broken install."""
    wanted = _shipped_guard()
    reinstall = "release lib script missing: reinstall the skein plugin"
    checks = 0
    for skill in SPLIT_SKILLS:
        for path in [skill, *_step_files(skill)]:
            for line in path.read_text().splitlines():
                for command in re.findall(r"`([^`]*)`", line):
                    if '[ -x "${CLAUDE_PLUGIN_ROOT}' not in command:
                        continue
                    checks += 1
                    if "||" not in command:
                        # Prose names each check and its message separately.
                        before = line.partition(f"`{command}`")[0]
                        assert f"`{ROOT_CHECK}`" in before
                        assert "`CLAUDE_PLUGIN_ROOT: not set" in before
                        continue
                    assert command.startswith(f"{wanted}; [ -x "), f"{path}: {command}"
                    done = _run_guard(command, "")
                    assert done.returncode != 0 and done.stdout == ""
                    assert "CLAUDE_PLUGIN_ROOT: not set" in done.stderr
                    done = _run_guard(
                        command, f"CLAUDE_PLUGIN_ROOT='{ROOT}/plugins/skein'"
                    )
                    assert done.stdout == "reached\n", done.stderr
                    broken = command.replace("/lib/", "/gone/")
                    done = _run_guard(
                        broken, f"CLAUDE_PLUGIN_ROOT='{ROOT}/plugins/skein'"
                    )
                    assert done.returncode != 0 and reinstall in done.stdout
    assert checks == 12


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_every_step_file_is_reachable_from_the_core(skill: Path) -> None:
    seen: set[str] = set()
    queue = [skill]
    while queue:
        text = queue.pop().read_text()
        for name in re.findall(r"references/([A-Za-z0-9._-]+\.md)", text):
            path = skill.parent / "references" / name
            if name not in seen and path.is_file():
                seen.add(name)
                queue.append(path)
    # The renderer opens lens files by name: references/lens-<name>.md.
    lost = [
        path.name
        for path in _step_files(skill)
        if path.name not in seen and not path.name.startswith("lens-")
    ]
    assert not lost, f"no pointer leads to {lost}"


BLOCK = re.compile(
    r"^<!-- BEGIN REFERENCE: .*?^<!-- END REFERENCE -->$", re.MULTILINE | re.DOTALL
)


def _pointers(skill: Path) -> dict[str, str]:
    blocks = re.findall(
        r"^<!-- BEGIN REFERENCE: (references/\S+) -->\n(.*?)^<!-- END REFERENCE -->$",
        skill.read_text(),
        re.MULTILINE | re.DOTALL,
    )
    assert blocks
    return dict(blocks)


# The assembler replaces a pointer block with its reference, so no check on the
# assembled text sees these rules. They are pinned here, on the raw SKILL.md.
POINTER_RULES = {
    "conduct": {
        "acceptance-check": ["**Before the Acceptance Check, "],
        "app-check": ["before you start the app"],
        "preflight": ["A failed check stops the run."],
        "phase-loop": ["Commit at the phase boundary with explicit paths"],
        "state-file": [
            "`--status`, `--pause-phase` or `--abort-run`",
            "Write state only through the helpers.",
        ],
    },
    "deep-review": {
        "dispatch": [
            "do not paste the diff into a prompt",
            "Before the first checkpoint, ",
        ],
        "reconcile": ["Never merge by judgment."],
        "auto-fix": ["Without the flag, change no file."],
    },
    "release": {
        "canonical-format": ["**Before Step 1 or Step A2, "],
        "step-1-target": [
            "**Before Step 1's first command, ",
            "[references/step-2-repository.md]",
            "[references/canonical-format.md]",
        ],
        "audit-classify": [
            "Before you run its commands, ",
            "[references/step-2-repository.md]",
            "[references/step-1-target.md]",
            "[references/step-3-compose.md]",
        ],
        "step-4-confirm": [
            "wait for the user's explicit yes",
            "No tag push and no release write happens before it.",
            "A confirmation lost to compaction does not count: ask again.",
        ],
        "step-3-compose": [
            "**Before you draft anything, ",
            "[references/step-5-tag.md]",
            "for its TMPDIR and scratch-file contract only.",
            "Run no Step 5 command before the Step 4 confirmation.",
        ],
        "step-5-tag": [
            "**Only after the Step 4 confirmation, run Step 5.**",
            "again if it is no longer visible, then follow it exactly.",
            "Never move an existing tag silently.",
        ],
        "audit-fix": ["before you offer any version to fix", "step-3-compose.md"],
    },
    "review-gauntlet": {
        "post-stop-triage": ["unless the resume row routes to another step"],
        "root-cause-stop": ["run `root-cause-stop.sh --check` before you act on"],
        "guardrails": [
            "conflicts with the design intent is never auto-fixed",
            "needs a regression test that failed first",
            "Verify the fixer's claims against the live diff before you count them.",
            "Run the full CI recipe after every fixer round.",
        ],
        "round-commands": ["never apply fixes by hand"],
    },
    "review-plan": {
        "dispatch": ["do not paste the plan into a prompt"],
        "reconcile": ["Never merge by judgment."],
        "auto-fix": [
            "Ask for acceptance using Step 7 before running the bundled applier.",
            "(references/marker.md) before asking, including with `--batch`.",
            "Without the flag, do not edit the plan body",
        ],
        "marker": [
            "**After presenting the findings and finishing any Step 6.4 triage, ",
            "before asking for acceptance.** This also applies with `--batch`.",
            "After acceptance or waiver, finish any Step 6.5 edits and write the marker",
            "Never write it before acceptance and never by hand.",
        ],
    },
    "update-docs": {
        "apply-updates": ["Always show the report first, even with `--apply`."],
        "decision-promotion": [
            "When that plan passed the Plan Name Gate",
            "only when the user approves that exact record",
        ],
    },
}
# Pointers whose wording differs between the mirrors on purpose.
DIVERGENT_POINTERS = {
    ("deep-review", "references/dispatch.md"),
    ("deep-review", "references/html-report.md"),
    # Claude keeps the persist command in report.md, Codex in the core.
    ("deep-review", "references/report.md"),
    ("review-gauntlet", "references/terminal.md"),
    # Only Codex has the `quick` mode, which stops before the ledger.
    ("review-gauntlet", "references/round-commands.md"),
}


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_pointer_blocks_keep_their_safety_rules(skill: Path) -> None:
    pointers = _pointers(skill)
    for name, rules in POINTER_RULES[skill.parent.name].items():
        for rule in rules:
            assert rule in pointers[f"references/{name}.md"], f"{name}: {rule}"


@pytest.mark.parametrize("name", SPLIT)
def test_pointer_blocks_match_across_the_mirrors(name: str) -> None:
    claude, codex = (
        {
            reference: re.sub(
                r"^#.*\n", "", re.sub(r"\bRead\b", "read", text), flags=re.MULTILINE
            )
            for reference, text in _pointers(
                ROOT / "plugins" / mirror / "skills" / name / "SKILL.md"
            ).items()
        }
        for mirror in ("skein", "skein-codex")
    )
    for reference in sorted(claude.keys() & codex.keys()):
        if (name, reference) not in DIVERGENT_POINTERS:
            assert claude[reference] == codex[reference], reference


def test_the_conduct_command_rule_differs_only_by_the_codex_hook_handback() -> None:
    """Only Codex hands back when a hook edits files outside the staged set."""
    claude, codex = (
        re.findall(
            r"^Build every suggested conduct command .*$",
            _raw(mirror, "conduct/SKILL.md"),
            re.MULTILINE,
        )
        for mirror in ("skein", "skein-codex")
    )
    codex_only = ", hook edits outside the staged set and CI-parity handbacks"
    assert len(claude) == len(codex) == 1
    assert codex_only in codex[0]
    assert claude[0] == codex[0].replace(codex_only, " and CI-parity handbacks")


# What a step file takes from another step file. After compaction a reader may hold
# only the core and the step file in use, so an earlier pointer proves nothing.
#   self  it applies a rule from there, so its own text says to read that file
#   info  it only says where something is or what runs next
PREREQUISITES: dict[str, dict[str, dict[str, str]]] = {
    "conduct": {
        "app-check": {"self": "phase-loop"},
        "ci-parity": {"self": "phase-loop"},
        "phase-loop": {"self": "state-file"},
        "preflight": {"self": "state-file", "info": "phase-loop"},
        "state-file": {"info": "phase-loop"},
    },
    "deep-review": {
        "auto-fix": {"self": "reconcile", "info": "report"},
        "continue": {"self": "dispatch", "info": "report"},
        "dispatch": {"info": "reconcile"},
        "html-report": {"self": "auto-fix reconcile", "info": "report"},
        "reconcile": {"self": "dispatch report", "info": "auto-fix html-report"},
        "report": {"self": "reconcile"},
    },
    "release": {
        "audit-classify": {
            "self": "audit-inference canonical-format step-1-target "
            "step-2-repository step-3-compose step-5-tag template-subsystem",
            "info": "audit-fix step-4-confirm",
        },
        "audit-fix": {
            "self": "step-2-repository step-3-compose step-5-tag",
            "info": "audit-classify step-4-confirm step-6-publish",
        },
        "audit-inference": {
            "self": "canonical-format step-1-target template-subsystem",
            "info": "audit-classify audit-fix step-3-compose",
        },
        "canonical-format": {
            "info": "audit-fix step-1-target step-2-repository step-3-compose "
            "step-4-confirm step-6-publish",
        },
        "preflight": {
            "info": "step-1-target step-3-compose step-4-confirm step-5-tag "
            "step-6-publish",
        },
        "step-1-target": {
            "self": "canonical-format step-2-repository template-subsystem",
            "info": "audit-classify step-3-compose step-4-confirm step-5-tag "
            "step-6-publish",
        },
        "step-2-repository": {
            "info": "audit-classify step-1-target step-3-compose step-4-confirm "
            "step-5-tag step-6-publish",
        },
        # This file uses the marker anchors and the template schema, which stand in
        # template-subsystem.md. An untemplated release must never read that file,
        # and the scripts here resolve the marker, so no sentence may send the
        # reader there. test_an_untemplated_release_never_loads_the_template_rules
        # holds the exception.
        "step-3-compose": {
            "self": "canonical-format step-1-target step-2-repository step-5-tag",
            "info": "audit-fix step-4-confirm step-6-publish",
        },
        "step-4-confirm": {
            "self": "preflight step-2-repository step-3-compose",
            "info": "step-1-target step-5-tag step-6-publish",
        },
        "step-5-tag": {
            "self": "step-1-target step-2-repository step-3-compose step-4-confirm",
            "info": "step-6-publish",
        },
        "step-6-publish": {
            "self": "step-1-target step-2-repository step-3-compose step-4-confirm "
            "step-5-tag",
            "info": "audit-fix",
        },
        "template-subsystem": {
            "self": "canonical-format step-1-target",
            "info": "audit-classify audit-inference step-2-repository "
            "step-3-compose step-4-confirm step-5-tag step-6-publish",
        },
    },
    "review-gauntlet": {
        "guardrails": {"self": "target-and-resume terminal"},
        "pin-round-input": {"self": "target-and-resume", "info": "guardrails"},
        "post-stop-triage": {"self": "guardrails resume target-and-resume terminal"},
        "quick-mode": {"self": "guardrails round-commands target-and-resume terminal"},
        "resume": {
            "self": "post-stop-triage root-cause-stop target-and-resume terminal"
        },
        "root-cause-stop": {
            "self": "guardrails post-stop-triage round-commands target-and-resume"
        },
        "round-commands": {"self": "guardrails root-cause-stop target-and-resume"},
        "target-and-resume": {
            "self": "resume root-cause-stop round-commands",
            "info": "guardrails",
        },
        "terminal": {"self": "target-and-resume"},
    },
    "review-plan": {
        "auto-fix": {"self": "marker reconcile", "info": "triage"},
        "dispatch": {"info": "reconcile report"},
        "marker": {"self": "auto-fix triage"},
        "reconcile": {"self": "dispatch report"},
        "report": {"self": "reconcile", "info": "triage"},
        "triage": {"self": "auto-fix marker report", "info": "reconcile"},
    },
    "update-docs": {
        "apply-updates": {"self": "decision-promotion"},
        "decision-promotion": {"self": "decision-records"},
    },
}
# What one mirror takes and the other does not.
MIRROR_PREREQUISITES: dict[tuple[str, str], dict[tuple[str, str], str]] = {
    # Codex uses the `make` probe already in preflight, Claude states its limit.
    ("skein-codex", "conduct"): {("preflight", "phase-loop"): "self"},
    # Claude's report.md holds the persist command; Codex's core does.
    ("skein", "deep-review"): {
        ("dispatch", "report"): "self",
        ("report", "dispatch"): "self",
    },
    ("skein-codex", "deep-review"): {("dispatch", "reconcile"): "self"},
    ("skein", "review-gauntlet"): {
        ("guardrails", "round-commands"): "info",
        ("terminal", "guardrails"): "info",
    },
    ("skein", "review-plan"): {("reconcile", "marker"): "info"},
    ("skein-codex", "review-plan"): {
        ("dispatch", "marker"): "info",
        ("dispatch", "triage"): "info",
    },
}


# What each way into a skill loads: the files, in order, each with the words
# that send the reader there. The words stand in the core or in a file loaded
# earlier. A pair of texts is Claude's, then Codex's; None means "not here".
# A subagent never sees the core, so its row starts from its own prompt.
Pair = tuple[str | None, str | None]
Loads = dict[str, str | Pair]
CONDUCT_START: Loads = {
    "preflight": "Read it at entry for a new run or `--resume`, even when",
    "state-file": "before loading state",
}
CONDUCT_GATE: Loads = {
    "ci-parity": "the stored status is `awaiting_ci_parity` or `ci_failed`",
    "phase-loop": "Before a handback, ",
}
CONDUCT_STATE: Loads = {"state-file": "before you act on `--status`, `--pause-phase`"}
DEEP_REVIEW: Loads = {
    "dispatch": ("**Before you spawn a lens, ", "**Before you run a lens, "),
    "report": ("Before the first checkpoint, Read", "**Before you print the report, "),
    "reconcile": "**When every lens is terminal, ",
}
RELEASE_AUDIT: Loads = {
    "audit-classify": "**In Audit Mode, ",
    "step-2-repository": "Before you run its commands, ",
    "step-1-target": "Before you run its commands, ",
    "canonical-format": "Before you run its commands, ",
    "step-3-compose": "Before you run its commands, ",
    "step-5-tag": "Before staging the audit inputs, ",
    "template-subsystem": "For a single marker-shaped line or a current template",
}
GAUNTLET_ROUND: Loads = {
    "guardrails": "Before the first applier run, fixer dispatch or quarantine write",
    "round-commands": "Before you process the first gate output of a run, ",
    "root-cause-stop": "Before the first `convergence-ledger.sh --append` of a run, ",
    "terminal": "**When the loop ends, ",
}
GAUNTLET_START: Loads = {"target-and-resume": "**Before anything else in a run, "}
CONDUCT_FINISH: Loads = {
    "app-check": "**When the field is `required`, ",
    "acceptance-check": "**Before the Acceptance Check, ",
}
GAUNTLET_STOP: Loads = {
    "resume": "**On `--resume`, `--repair-triage`, or an auto-chain entry",
    "post-stop-triage": "**Only when a root-cause stop is open**",
}
REVIEW_PLAN: Loads = {
    "dispatch": "**Before you start a lens, ",
    "reconcile": "**When every lens is terminal, ",
    "report": "**Before you persist the envelope or print the report, ",
    "marker": "finishing any Step 6.4 triage, ",
}
ENTRY_POINTS: dict[str, dict[str, Loads]] = {
    "conduct": {
        "new run": CONDUCT_START
        | {"phase-loop": "**At the start of every phase, "}
        | {"ci-parity": CONDUCT_GATE["ci-parity"]}
        | CONDUCT_FINISH,
        "--resume with a phase left": CONDUCT_START
        | {"phase-loop": "**At the start of every phase, "}
        | CONDUCT_FINISH,
        "--resume in the CI gate": CONDUCT_START | CONDUCT_GATE | CONDUCT_FINISH,
        "existing state without --resume": CONDUCT_START,
        "--status, --pause-phase, --abort-run": CONDUCT_STATE,
    },
    "deep-review": {
        "range, --pr or --full": DEEP_REVIEW,
        "--continue": {"continue": ("**On `--continue`, ", None)} | DEEP_REVIEW,
        "--report": DEEP_REVIEW | {"html-report": "**Only with `--report`**, "},
        "--auto-fix": DEEP_REVIEW
        | {"auto-fix": "**Only with `--auto-fix=trivial`**, "},
    },
    "release": {
        "cut": {
            "step-1-target": "**Before Step 1's first command, ",
            "step-2-repository": "**Before Step 1's first command, ",
            "canonical-format": "**Before Step 1's first command, ",
            "step-3-compose": "**Before you draft anything, ",
            "step-5-tag": "**Before you draft anything, ",
            "step-4-confirm": "[references/step-4-confirm.md]",
            "step-6-publish": "before any `gh release` write",
        },
        "preflight": {
            name: "**Before you bootstrap, "
            for name in (
                "preflight",
                "step-1-target",
                "step-2-repository",
                "step-3-compose",
                "step-5-tag",
            )
        },
        "audit": RELEASE_AUDIT,
        "audit fix": RELEASE_AUDIT
        | {"audit-fix": "before you offer any version to fix, "},
    },
    "review-gauntlet": {
        "standalone": GAUNTLET_START | GAUNTLET_ROUND,
        "standalone, a stop opens": GAUNTLET_START
        | GAUNTLET_ROUND
        | {
            "post-stop-triage": GAUNTLET_STOP["post-stop-triage"],
            "resume": "the stop branch check in `references/resume.md` before either",
        },
        "auto-chain or --resume": GAUNTLET_START | GAUNTLET_STOP | GAUNTLET_ROUND,
        "stop answer or repair": GAUNTLET_START
        | GAUNTLET_STOP
        | {
            "root-cause-stop": "If the record exists, Read the stop record contract",
            "terminal": "For a stop needing input, ",
            "guardrails": "for the redesign evidence and fixer rules",
        },
        "quick": {
            "quick-mode": (None, "When the marker is `quick`, "),
            "target-and-resume": (None, "Before preparing the quick round, "),
        },
    },
    "review-plan": {
        "default": REVIEW_PLAN | {"triage": "**Unless `--batch` was passed, "},
        "--batch": REVIEW_PLAN,
        "--auto-fix": REVIEW_PLAN
        | {"auto-fix": "**Only with `--auto-fix=trivial`**, "},
    },
    "update-docs": {
        "default or --pr": {},
        "--apply": {"apply-updates": "**When `--apply` was passed or the user"},
        "promotion": {
            "decision-promotion": "**When that plan passed the Plan Name Gate, ",
            "decision-records": "for the format and promotion",
        },
        "audit subagent": {"audit-prompt": "It is your complete task: follow it"},
    },
}
SUBAGENTS = {("update-docs", "audit subagent")}
# Rules that reach past the file that holds them: distinctive words, the one file
# that holds them ("core" is SKILL.md) and the ways in that apply the rule.
# "*" is every way in except a subagent's.
CLOSING_TAG = (
    "match `<\\s*/\\s*untrusted-content\\b` in any letter case (whitespace or U+FEFF"
)
SHARED_RULES: dict[str, list[tuple[str, str | Pair, str | tuple[str, ...]]]] = {
    "conduct": [
        ("Build every suggested conduct command from `/conduct`", "core", "*"),
        (
            "On any hard-stop:",
            "phase-loop",
            ("new run", "--resume with a phase left", "--resume in the CI gate"),
        ),
        (
            "`HEAD changed during CI parity; no result was written`",
            "ci-parity",
            ("new run", "--resume in the CI gate"),
        ),
        ("are result-only statuses", "state-file", "*"),
    ],
    "deep-review": [
        ("--review-focus-hash", ("report", "core"), "*"),
        ("no merge base with the reviewed head, apply no checklist", "dispatch", "*"),
        ("Pass the same selector file when one was named.", "dispatch", "*"),
        (
            "**Resolve the Git range before building the diff command.**",
            "dispatch",
            "*",
        ),
        ("latest-attempt-scoped", "dispatch", "*"),
        (
            "Pass `--from-attempt architecture:N` on every collector call",
            ("continue", "dispatch"),
            ("--continue",),
        ),
        ("**Output uniqueness:**", "reconcile", ("--report", "--auto-fix")),
    ],
    "release": [
        (
            "**Pinned-executable and source-repository invariant:**",
            "step-2-repository",
            "*",
        ),
        ("**Remote-URL secrecy invariant:**", "step-2-repository", "*"),
        (
            "**Trusted payload-parent, path-identity, and cleanup contract",
            "step-5-tag",
            "*",
        ),
        (
            "the single predicate that Audit check (2), Step 3's recovery",
            "canonical-format",
            ("cut", "audit", "audit fix"),
        ),
        (
            "These bytes have not passed a single validation gate yet",
            "template-subsystem",
            ("audit", "audit fix"),
        ),
        (
            "A user confirmation given before the compaction does not count",
            "core",
            "*",
        ),
    ],
    "review-gauntlet": [
        ("`python3` 3.9 or newer", "target-and-resume", "*"),
        (
            "Stop mutators and ledger writers share a per-ledger lock",
            ("target-and-resume", "core"),
            "*",
        ),
        (CLOSING_TAG, "core", "*"),
        ("get earlier root causes only from", "core", "*"),
        (
            "If the entry has `stop_branch`, require",
            "resume",
            (
                "standalone, a stop opens",
                "auto-chain or --resume",
                "stop answer or repair",
            ),
        ),
        (
            "**Stop record.**",
            "root-cause-stop",
            ("standalone", "auto-chain or --resume", "stop answer or repair"),
        ),
        (
            "### Guardrail 8",
            "guardrails",
            ("standalone", "auto-chain or --resume", "stop answer or repair"),
        ),
    ],
    "review-plan": [
        ("Pass the same selector file when one was named.", "dispatch", "*"),
        ("Supply that snapshot to every renderer call in the run", "core", "*"),
        ("Use the same snapshot.", "dispatch", "*"),
        ("Reuse the selected checklist argument for every retry.", "dispatch", "*"),
        ("Plan changed during the review: findings apply to the", "report", "*"),
        ("> Are findings addressed? (`yes` / `waive` / `no`)", "marker", "*"),
    ],
    "update-docs": [
        (CLOSING_TAG, "core", "*"),
        ("A plan passes the gate only when", "core", "*"),
        ("This delegated run is read-only", "audit-prompt", ("audit subagent",)),
    ],
}


def _in_mirror(value: str | Pair, mirror: str) -> str | None:
    return value if isinstance(value, str) else value[mirror == "skein-codex"]


def _sends_to(text: str, words: str, name: str) -> bool:
    """Whether a line that holds `words` tells the reader to read the file."""
    file = rf"(?<![\w-]){re.escape(name)}\.md"
    told = re.compile(
        rf"(?<!not )\bread\b.*{file}|{file}[^.;]*[.;] read it\b", re.IGNORECASE
    )
    words = words.lower()
    return any(
        words in line.lower() and told.search(line) for line in text.splitlines()
    )


ENTRIES = [
    pytest.param(mirror, skill, entry, id=f"{mirror}/{skill}/{entry}")
    for mirror in ("skein", "skein-codex")
    for skill, entries in ENTRY_POINTS.items()
    for entry in entries
    if (mirror, entry) != ("skein", "quick")
]


@pytest.mark.parametrize(("mirror", "skill", "entry"), ENTRIES)
def test_each_way_into_a_skill_loads_the_shared_rules_it_applies(
    mirror: str, skill: str, entry: str
) -> None:
    home = ROOT / "plugins" / mirror / "skills" / skill / "SKILL.md"
    texts = _references(home)
    loaded = {"core": home.read_text()}
    lost = []
    for name, words in ENTRY_POINTS[skill][entry].items():
        needle = _in_mirror(words, mirror)
        if needle is None:
            continue
        if not any(_sends_to(text, needle, name) for text in loaded.values()):
            lost.append(f"nothing loaded so far says to read {name}.md: {needle}")
        loaded[name] = texts[name]
    if (skill, entry) in SUBAGENTS:
        del loaded["core"]
    for rule, place, entries in SHARED_RULES[skill]:
        if entry in entries or (entries == "*" and (skill, entry) not in SUBAGENTS):
            holder = _in_mirror(place, mirror)
            if rule not in loaded.get(holder or "", ""):
                lost.append(f"not loaded: {rule} ({holder})")
    assert not lost


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_a_shared_rule_has_one_home(skill: Path) -> None:
    """A second copy would drift, and hides that an entry reads the wrong one."""
    texts = {"core": skill.read_text()} | _references(skill)
    for rule, place, _ in SHARED_RULES[skill.parent.name]:
        holders = [name for name, text in texts.items() if rule in text]
        assert holders == [_in_mirror(place, skill.parts[-4])], rule


def _references(skill: Path) -> dict[str, str]:
    """Every file a step can send the reader to, except the lens templates."""
    return {
        path.stem: path.read_text()
        for path in sorted((skill.parent / "references").glob("*.md"))
        if not path.name.startswith("lens-")
    }


def _tells_to_read(text: str, name: str) -> bool:
    """Whether one sentence says to read the file. Naming it is not enough."""
    file = rf"(?<![\w-]){re.escape(name)}\.md"
    inside = r"(?:[^\n.]|\.(?! )){0,220}?"
    return bool(
        re.search(rf"(?<!not )(?<!never )\b[Rr]ead\b{inside}{file}", text)
        or re.search(rf"{file}[^\n]{{0,40}}[.;] Read (?:it|that|this)\b", text)
    )


@pytest.mark.parametrize(
    ("sentence", "tells"),
    [
        ("Read `references/a.md` if its rules are no longer visible.", True),
        ("Before you stage, read [Step 5](a.md#step-5) again.", True),
        ("Read `references/b.md` for x and `references/a.md` for y.", True),
        ("The table is in `references/a.md`. Read it again.", True),
        ("Apply the rules in `references/a.md`.", False),
        ("Use Step 5 (see `references/a.md`).", False),
        ("An untemplated release must never read `references/a.md`.", False),
        ("Do not read `references/a.md` here.", False),
        ("Read the plan. Its rules are in `references/a.md`.", False),
        ("Read `references/extra-a.md`.", False),
    ],
)
def test_the_reading_check_wants_an_instruction(sentence: str, tells: bool) -> None:
    assert _tells_to_read(sentence, "a") == tells


def _prerequisites(skill: Path) -> dict[tuple[str, str], str]:
    mirror, name = skill.parts[-4], skill.parent.name
    held = _references(skill)
    shared = {
        (source, needed): how
        for source, rules in PREREQUISITES[name].items()
        for how, names in rules.items()
        for needed in names.split()
        if source in held
    }
    return shared | MIRROR_PREREQUISITES.get((mirror, name), {})


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_a_step_file_says_to_read_the_rules_it_takes_from_another(
    skill: Path,
) -> None:
    texts = _references(skill)
    lost = []
    for (source, needed), how in _prerequisites(skill).items():
        assert needed in texts, (source, needed)
        assert how in ("self", "info"), how
        if how == "self" and not _tells_to_read(texts[source], needed):
            lost.append(f"{source} applies rules from {needed} and does not say so")
    assert not lost


def _step_names(text: str) -> set[str]:
    heading = r"^#{2,5} (?:Step )?(Guardrail \d|A?\d+[a-z]?(?:\.\d+)?)\b"
    return set(re.findall(heading, text, re.MULTILINE))


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_every_mention_of_another_step_file_has_a_decision(skill: Path) -> None:
    """A new mention fails here until PREREQUISITES says what it takes.

    A mention is the file's name, or a numbered step or guardrail that only that
    file has a heading for.
    """
    texts = _references(skill)
    decided = _prerequisites(skill).keys()
    # What stands before a name separates this skill's files from another's.
    mention = re.compile(r"(?:[(`\[]|(?<!/)\breferences/)([a-z0-9-]+)\.md\b")
    found = {
        (source, name)
        for source, text in texts.items()
        for name in mention.findall(text)
    }
    steps = {name: _step_names(text) for name, text in texts.items()}
    for owner, names in steps.items():
        others = set().union(*(steps[name] for name in texts if name != owner))
        for step in names - others:
            words = step if step.startswith("Guardrail") else f"Steps? {step}"
            pattern = re.compile(rf"\b{words}(?!\w|\.\d)")
            found |= {(name, owner) for name in texts if pattern.search(texts[name])}
    undecided = {
        (source, name)
        for source, name in found - decided
        if name in texts and name != source
    }
    assert not undecided


# A state file that another file also names, where this one needs no rule from it.
NAMED_STATE_FILES = {
    # Bundled configuration, not state of the run.
    ("deep-review", "reconcile", "auto-fix-allowlist.json"),
    # Lists what a new round or `--fresh` clears or keeps.
    ("review-gauntlet", "target-and-resume", "open-guardrail8.base.jsonl"),
    ("review-gauntlet", "target-and-resume", "seam-tripwire.json"),
    # Each writes the file or reads it with the whole command in its own text.
    ("review-gauntlet", "root-cause-stop", "triage-report.json"),
    ("review-gauntlet", "round-commands", "reconciled.json"),
    ("review-gauntlet", "terminal", "reconciled.json"),
    ("review-gauntlet", "terminal", "triage-report.json"),
    ("review-plan", "dispatch", "expected.json"),
    ("review-plan", "dispatch", "latest-codex.json"),
    ("review-plan", "report", "latest-codex.json"),
}


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_a_borrowed_name_says_which_file_to_read(skill: Path) -> None:
    """A shell variable, a shell function or a state file that only another sets.

    The core counts as held. A name that several files set needs one of them.
    """
    core = skill.read_text()
    texts = _references(skill)
    kinds = {
        "variable": (
            r"(?:^|[ ;(`])(?:local |export )?([A-Za-z_]\w*)=(?!=)",
            r"\$\{?([A-Za-z_]\w*)",
        ),
        "function": (r"^\s*([a-z_]\w+)\(\) \{", r"\b([a-z_]\w+)\b"),
        "state file": (
            r"(?<![\w.*-])([a-z][a-z0-9-]*(?:\.[a-z0-9-]+)*\.(?:jsonl|json|txt))\b",
        )
        * 2,
    }
    lost = []
    for kind, (sets, uses) in kinds.items():
        held = {
            name: set(re.findall(sets, text, re.MULTILINE))
            for name, text in texts.items()
        }
        for source, text in texts.items():
            own = set(re.findall(sets, core, re.MULTILINE))
            own |= set() if kind == "state file" else held[source]
            for name in sorted(set(re.findall(uses, text)) - own):
                homes = [
                    each for each in texts if each != source and name in held[each]
                ]
                if (
                    homes
                    and (skill.parent.name, source, name) not in NAMED_STATE_FILES
                    and not any(_tells_to_read(text, home) for home in homes)
                ):
                    lost.append(f"{source}: {kind} {name} from {homes}")
    assert not lost


@BOTH_MIRRORS
def test_an_untemplated_release_never_loads_the_template_rules(mirror: str) -> None:
    core = ROOT / "plugins" / mirror / "skills/release/SKILL.md"
    texts = _references(core)
    senders = {
        name
        for name, text in texts.items()
        if _tells_to_read(text, "template-subsystem")
    }
    assert senders == {"audit-classify", "audit-inference", "step-1-target"}
    (gate,) = [
        line
        for line in texts["step-1-target"].splitlines()
        if _tells_to_read(line, "template-subsystem")
    ]
    assert "This item runs **only on the templated branch**" in gate
    assert "template-subsystem.md" not in texts["step-3-compose"]


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_above_and_below_point_into_the_same_file(skill: Path) -> None:
    """The split moved sections apart, so a direction can lead nowhere.

    Only a direction next to a link or a section title is decidable.
    """
    texts = _references(skill) | {"SKILL": re.sub(BLOCK, "", skill.read_text())}

    def titles(text: str) -> set[str]:
        found = set()
        for line in re.findall(r"^#{2,4} (.+)$", text, re.MULTILINE):
            plain = re.sub(r" *\(.*\)$", "", line)
            short = re.sub(r"^(?:Steps? )?A?\d[\d.]*[a-z]?(?:[:.]| —)? *", "", plain)
            found |= {title for title in (plain, short) if len(title) > 4}
        return found

    held = {name: titles(text) for name, text in texts.items()}
    every = set().union(*held.values())
    lost = []
    for name, text in texts.items():
        if name == "SKILL":
            continue
        lost += [
            f"{name}: {found[0]}"
            for found in re.finditer(
                r"\.md(?:#[^)\s]*)?[)`]\)?,? \(?(?:above|below)\b", text
            )
        ]
        for title in every - held[name]:
            lost += [
                f"{name}: {found[0]}"
                for found in re.finditer(
                    rf"{re.escape(title)}[\"'`)]*(?: (?:intro|section|block|rules?))?"
                    r",? \(?(?:above|below)\b(?! the marker)",
                    text,
                )
            ]
    assert not lost


def test_a_decision_on_a_split_skill_also_covers_its_step_files() -> None:
    checked = 0
    for record in sorted((ROOT / "docs/decisions").glob("*.md")):
        text = record.read_text()
        applies = re.search(r"^\*\*Applies to\*\*: (.*)$", text, re.MULTILINE)
        if not applies or "\n**Status**: active\n" not in text:
            continue
        globs = [glob.strip() for glob in applies[1].split(",")]
        for skill in SPLIT_SKILLS:
            if str(skill.relative_to(ROOT)) not in globs:
                continue
            checked += 1
            steps = [*_step_files(skill), *(skill.parent / "steps").glob("*.sh")]
            for path in steps:
                name = str(path.relative_to(ROOT))
                assert any(fnmatch.fnmatchcase(name, glob) for glob in globs), (
                    f"{record.name}: Applies to does not cover {name}"
                )
    assert checked


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_pointer_blocks_tell_the_reader_to_read(skill: Path) -> None:
    for reference, pointer in _pointers(skill).items():
        assert (skill.parent / reference).is_file(), reference
        assert reference in pointer and re.search(r"\b[Rr]ead\b", pointer), (
            f"{reference}: the visible text must say to read it"
        )


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_assembled_text_holds_every_step_file(skill: Path) -> None:
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=True
    )
    assert "<!-- BEGIN REFERENCE:" not in result.stdout
    assert "{{> " not in result.stdout
    assert " # inlined: " not in result.stdout
    assert f"{ROOT_CHECK} ||" not in result.stdout
    assembled = set(result.stdout.splitlines())
    for path in _step_files(skill):
        if path.name == "lens-preamble.md":
            continue
        headings = [
            line for line in path.read_text().splitlines() if line.startswith("## ")
        ]
        assert not [line for line in headings if line not in assembled], path.name


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_links_out_of_a_step_file_resolve(skill: Path) -> None:
    for path in _step_files(skill):
        for link in re.findall(r"\]\((\.\./[^)#\s]+)", path.read_text()):
            assert (path.parent / link).is_file(), f"{path.name}: {link}"


@pytest.mark.parametrize(
    ("form", "skill", "place", "line"),
    [
        (None, "", "", ""),
        ("name", "update-docs", "SKILL.md", 'else BASE=""; fi'),
        ("name", "deep-review", "SKILL.md", 'else BASE=""; fi'),
        (
            "commit",
            "review-plan",
            "references/dispatch.md",
            "for trunk_ref in refs/remotes/origin/HEAD refs/heads/main",
        ),
        ("commit", "review-plan", "references/dispatch.md", "    break"),
        ("commit", "review-plan", "references/dispatch.md", 'merge_base=""\n'),
        ("checklist", "deep-review", "references/dispatch.md", "    break"),
        (
            "checklist",
            "deep-review",
            "references/dispatch.md",
            'merge-base "$trunk_oid" "$REVIEWED_HEAD"',
        ),
        ("checklist", "deep-review", "references/dispatch.md", 'checklist_base=""\n'),
    ],
)
@BOTH_MIRRORS
def test_each_form_of_the_trunk_snippet_is_compared(
    tmp_path: Path, mirror: str, form: str | None, skill: str, place: str, line: str
) -> None:
    for each in ("skein", "skein-codex"):
        for name in ("update-docs", "deep-review", "review-plan"):
            home = f"plugins/{each}/skills/{name}"
            shutil.copytree(ROOT / home, tmp_path / home)
    if form:
        path = tmp_path / "plugins" / mirror / "skills" / skill / place
        text = path.read_text()
        assert line in text
        path.write_text(text.replace(line, f"{line.rstrip()} # x\n", 1))
    result = subprocess.run(
        [ROOT / "scripts/check-trunk-snippet-parity.sh", tmp_path],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == (1 if form else 0), result.stderr
    assert (f"skills/{skill}/SKILL.md" in result.stderr) == bool(form)


@BOTH_MIRRORS
def test_the_note_on_the_trunk_snippet_stands_beside_the_copy(mirror: str) -> None:
    home = ROOT / "plugins" / mirror / "skills/deep-review/SKILL.md"
    core = home.read_text()
    (note,) = re.findall(r"^> \*\*Note on trunk-resolution .*$", core, re.MULTILINE)
    assert "snippet above is duplicated verbatim" in note
    # The assembler can include a file, but a running skill cannot.
    assert "Shared text cannot be included across skills at run time." in note
    assert core.index("BASE=$(git symbolic-ref") < core.index(note)
    assert "a second form in `review-plan/references/dispatch.md`" in note
    assert "scripts/check-trunk-snippet-parity.sh" in note
    copies = [text for text in _references(home).values() if "Note on trunk-" in text]
    assert not copies


@BOTH_MIRRORS
def test_no_shortened_persist_command_looks_runnable(mirror: str) -> None:
    """Every fence or inline command that calls the script has its required flags."""
    home = ROOT / "plugins" / mirror / "skills/deep-review"
    needed = ("--base-commit", "--head-commit", "--diff-hash", "--review-focus-hash")
    full = 0
    for path in [home / "SKILL.md", *_step_files(home / "SKILL.md")]:
        text = path.read_text()
        for call in re.findall(r"persist-deep-review-state\.sh\"? --[^\n`]*", text):
            full += 1
            assert all(flag in call for flag in needed), f"{path.name}: {call}"
    assert full == 1


def test_the_header_of_the_persist_file_says_when_to_read_it() -> None:
    """Only the Claude mirror keeps the persist command in report.md."""
    header = _raw("skein", "deep-review/references/report.md").splitlines()[0]
    assert "read before the first checkpoint and before" in header


@BOTH_MIRRORS
def test_the_terminal_pointer_says_which_file_builds_the_summary_table(
    mirror: str,
) -> None:
    """The Claude mirror moved the table out of the core; the Codex one did not."""
    core = ROOT / "plugins" / mirror / "skills/review-gauntlet/SKILL.md"
    pointer = _pointers(core)["references/terminal.md"]
    command = 'findings-ledger.sh --table --ledger "$ledger_path")"'
    in_core = command in re.sub(BLOCK, "", core.read_text())
    assert in_core != (command in _references(core)["terminal"])
    assert ("are in this core under Convergence Algorithm." in pointer) == in_core
    assert ("the final summary with its per-finding table," in pointer) != in_core


@BOTH_MIRRORS
def test_a_failed_report_capture_removes_its_files(mirror: str) -> None:
    """The rule holds for every --report run, so it stands next to the capture."""
    text = _raw(mirror, "deep-review/references/reconcile.md")
    (rule,) = [line for line in text.splitlines() if "envelope capture fails" in line]
    for part in (
        "envelope capture fails before the hook runs, immediately remove the exact",
        "If the suppress-keys file already exists, remove its exact recorded path too.",
        "stop the report workflow",
        "leave cleanup to the hook",
    ):
        assert part in rule
    assert text.index('report_envelope="$(mktemp') < text.index(rule)


@BOTH_MIRRORS
def test_triage_reads_the_stop_branch_check_before_it_needs_it(mirror: str) -> None:
    text = _raw(mirror, "review-gauntlet/references/post-stop-triage.md")
    (escalate,) = re.findall(r"^3\. .*$", text, re.MULTILINE)
    (fix,) = re.findall(r"^4\. .*$", text, re.MULTILINE)
    check = "stop branch check in `references/resume.md`"
    assert escalate.index(check) < escalate.index("call `--escalate")
    assert fix.index(check) < fix.index("Apply the branch check")
    assert "use the stop branch check. If the entry has `stop_branch`" in _raw(
        mirror, "review-gauntlet/references/resume.md"
    )
    assert "A fresh run does not need" not in _raw(mirror, "review-gauntlet/SKILL.md")


@BOTH_MIRRORS
def test_a_resume_names_where_the_attempt_boundary_is_defined(mirror: str) -> None:
    core = _raw(mirror, "deep-review/SKILL.md")
    home = "continue" if mirror == "skein" else "dispatch"
    rules = [rule for rule in core.split("\n- ") if "same-HEAD resume" in rule]
    assert any(
        f"(references/{home}.md)" in rule and "`--from-attempt architecture:N`" in rule
        for rule in rules
    )
    assert "Pass `--from-attempt architecture:N` on every collector call" in _raw(
        mirror, f"deep-review/references/{home}.md"
    )


def test_step_scripts_are_sourced_and_their_functions_named() -> None:
    """A step file only defines functions, so sourcing it alone does nothing."""
    scripts = sorted(ROOT.glob("plugins/*/skills/*/steps/*.sh"))
    assert scripts
    for script in scripts:
        skill = script.parent.parent
        paths = [skill / "SKILL.md", *(skill / "references").glob("*.md")]
        texts = [path.read_text() for path in paths]
        assert any(f"steps/{script.name}" in text for text in texts), script
        functions = re.findall(r"^(\w+)\(\) \{$", script.read_text(), re.MULTILINE)
        assert functions, script
        for name in functions:
            assert any(re.search(rf"\b{name}\b", text) for text in texts), (
                f"{script}: no instruction names {name}"
            )


@BOTH_MIRRORS
def test_release_step_1_links_the_rules_it_needs_from_step_2(mirror: str) -> None:
    text = _raw(mirror, "release/references/step-1-target.md")
    (rule,) = [line for line in text.splitlines() if "**preconditions of this" in line]
    assert "Step 2 item 1 of [step-2-repository.md](step-2-repository.md)" in rule
    target = _raw(mirror, "release/references/step-2-repository.md")
    for name in (
        "Pinned-executable and source-repository invariant",
        "Bootstrap source discovery",
    ):
        assert f"*{name}*" in rule and name in target


@BOTH_MIRRORS
def test_review_plan_asks_before_it_fixes_and_fixes_before_it_writes(
    mirror: str,
) -> None:
    home = "review-plan/references"
    triage = _raw(mirror, f"{home}/triage.md")
    marker = _raw(mirror, f"{home}/marker.md")
    applier = _raw(mirror, f"{home}/auto-fix.md")
    assert re.search(
        r"ask for acceptance using Step 7\. On acceptance or waiver, if "
        r"`--auto-fix=trivial` was passed, [Rr]ead `references/auto-fix\.md` if its "
        r"rules are no longer visible and run Step 6\.5, then write the marker "
        r"\*\*exactly once\*\*\.",
        triage,
    )
    assert "Step 7 issues the `yes`/`waive`/`no` marker prompt" in triage
    question = marker.index("> Are findings addressed? (`yes` / `waive` / `no`)")
    fixes = marker.index("On `yes` or `waive`, if Step 6.5 is enabled, ")
    assert question < fixes < marker.index('write-review-marker.py "<reviewed-plan>')
    assert "resume Step 7 with the acceptance or waiver already obtained" in applier
    for text in (_raw(mirror, "review-plan/SKILL.md"), triage, marker, applier):
        assert not re.search(
            r"after the user accepts|proceed to Step (?:6\.5|7)", text, re.IGNORECASE
        )


@pytest.mark.parametrize(
    ("mirror", "source", "pointer", "rule"),
    [
        (mirror, source, pointer, rule)
        for mirror in ("skein", "skein-codex")
        for source, pointer, rule in (
            (
                "grill/SKILL.md",
                "../review-plan/references/triage.md",
                "`### Review Waivers`",
            ),
            (
                "grill/SKILL.md",
                "../review-plan/references/marker.md",
                "<!-- reviewed: YYYY-MM-DD @ <hash> -->",
            ),
        )
    ]
    + [
        (
            "skein",
            "review-gauntlet/references/round-commands.md",
            "deep-review/references/reconcile.md",
            "**Resolving the bundled pipeline.**",
        ),
    ],
)
def test_a_pointer_into_another_skill_names_the_file_that_holds_the_rule(
    mirror: str, source: str, pointer: str, rule: str
) -> None:
    text = _raw(mirror, source)
    assert pointer in text
    assert rule in _raw(mirror, pointer.removeprefix("../"))


@BOTH_MIRRORS
def test_the_lens_comparison_names_the_files_that_hold_the_lenses(mirror: str) -> None:
    text = _raw(mirror, "review-plan/references/dispatch.md")
    assert "the matching file in the other mirror's `references/lens-*.md`" in text
    assert "review-plan/SKILL.md" not in text
    homes = [
        ROOT / "plugins" / each / "skills/review-plan/references"
        for each in ("skein", "skein-codex")
    ]
    names = [{path.name for path in home.glob("lens-*.md")} for home in homes]
    assert names[0] == names[1] and len(names[0]) == 6
    for home in homes:
        for name in names[0] - {"lens-contradiction.md"}:
            lens = name[len("lens-") : -len(".md")]
            body = (home / name).read_text()
            assert body.count("You are an independent") == 1, name
            assert f"BEGIN GENERIC LENS PROMPT: {lens} " in text


@BOTH_MIRRORS
def test_update_docs_rules_sit_where_the_main_context_reads_them(mirror: str) -> None:
    home = "update-docs/references"
    audit = _raw(mirror, f"{home}/audit-prompt.md")
    derivation = (
        "take the first comma-separated entry, trim it, lowercase it, and collapse "
        "internal whitespace"
    )
    assert derivation in audit
    assert derivation in _raw(mirror, f"{home}/apply-updates.md")
    core = _raw(mirror, "update-docs/SKILL.md")
    assert "`skipped: <slug> (<reason>)`" in core[core.index("## Phase 5") :]
    assert "skipped: <slug>" not in audit
    report = audit[audit.index("## Documentation Audit") :]
    assert "\n<sibling-plan audit output>\n```" in report
    assert "(slug: <tokenisation slug>)" in audit


def test_assembler_rejects_a_missing_step_file(tmp_path: Path) -> None:
    skill = tmp_path / "SKILL.md"
    skill.write_text("a\n{{> references/gone.md}}\n")
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=False
    )
    assert result.returncode == 1
    assert result.stdout == ""
    assert "gone.md" in result.stderr


BEGIN_X = "<!-- BEGIN REFERENCE: references/x.md -->"
BEGIN_Y = "<!-- BEGIN REFERENCE: references/y.md -->"
END = "<!-- END REFERENCE -->"


@pytest.mark.parametrize(
    ("lines", "want", "problem"),
    [
        (["a", BEGIN_X, "p", END, "b"], ["a", "x", "b"], ""),
        ([BEGIN_X, END], ["x"], ""),
        (
            [BEGIN_X, "p", END, "b", BEGIN_Y, "p", END],
            ["x", "b", "y"],
            "",
        ),
        ([BEGIN_X, "p", BEGIN_Y, "p", END, "b"], None, "inside the open block"),
        ([BEGIN_X, "p", BEGIN_Y, "p", END, "b", END], None, "inside the open block"),
        ([BEGIN_X, BEGIN_X, END], None, "inside the open block"),
        ([END, "b"], None, "without a BEGIN"),
        ([BEGIN_X, "p", END, "b", END], None, "without a BEGIN"),
        ([BEGIN_X, "p"], None, "unterminated block"),
        ([BEGIN_X, "p", END, BEGIN_Y, "p"], None, "unterminated block"),
    ],
)
@pytest.mark.parametrize("place", ["core", "reference"])
def test_assembler_reads_only_paired_markers(
    tmp_path: Path, lines: list[str], want: list[str] | None, problem: str, place: str
) -> None:
    references = tmp_path / "references"
    references.mkdir()
    for name in ("x", "y"):
        (references / f"{name}.md").write_text(
            f"<!-- reference: {name} -->\n\n{name}\n"
        )
    text = "\n".join(lines) + "\n"
    if place == "reference":
        (references / "z.md").write_text(f"<!-- reference: z -->\n\n{text}")
        text = "{{> references/z.md}}\n"
    skill = tmp_path / "SKILL.md"
    skill.write_text(text)
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=False
    )
    if want is not None:
        assert result.stdout.splitlines() == want, result.stderr
    else:
        assert result.returncode == 1
        assert result.stdout == ""
        assert problem in result.stderr


@pytest.mark.parametrize("form", ["include", "block"])
@pytest.mark.parametrize(
    ("holds", "cycle"),
    [
        ({"x": ["x"]}, "references/x.md -> references/x.md"),
        (
            {"x": ["y"], "y": ["x"]},
            "references/x.md -> references/y.md -> references/x.md",
        ),
        # The core is not part of the cycle, and neither is the way into it.
        (
            {"x": ["y"], "y": ["z"], "z": ["y"]},
            "references/y.md -> references/z.md -> references/y.md",
        ),
        # Using one file twice is not a cycle.
        ({"x": ["z", "y"], "y": ["z"]}, None),
    ],
)
def test_assembler_names_a_reference_cycle(
    tmp_path: Path, form: str, holds: dict[str, list[str]], cycle: str | None
) -> None:
    def use(name: str) -> str:
        if form == "include":
            return f"{{{{> references/{name}.md}}}}\n"
        return f"<!-- BEGIN REFERENCE: references/{name}.md -->\n{END}\n"

    (tmp_path / "references").mkdir()
    for name in ("x", "y", "z"):
        body = f"{name}\n" + "".join(use(other) for other in holds.get(name, []))
        path = tmp_path / f"references/{name}.md"
        path.write_text(f"<!-- reference: {name} -->\n\n{body}")
    skill = tmp_path / "SKILL.md"
    skill.write_text(use("x"))
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=False
    )
    if cycle is None:
        assert result.stdout.split() == ["x", "z", "y", "z"], result.stderr
    else:
        assert result.returncode == 1
        assert result.stdout == ""
        assert result.stderr.startswith("assemble-skill: ")
        assert result.stderr.endswith(f"reference cycle: {cycle}\n")


CLAUDE_ROOT = '"${CLAUDE_PLUGIN_ROOT}"/skills/s'
CODEX_ROOT = '"$SKILL_DIR"'


@pytest.mark.parametrize("mirror", ["skein", "skein-codex", "other"])
@pytest.mark.parametrize(
    ("line", "accepted_in"),
    [
        (f". {CLAUDE_ROOT}/steps/x.sh # inlined: x.sh", "skein"),
        (f". {CODEX_ROOT}/steps/x.sh # inlined: x.sh", "skein-codex"),
        # The name after the marker is another step, or not a step.
        (f". {CLAUDE_ROOT}/steps/x.sh # inlined: y.sh", None),
        (f". {CODEX_ROOT}/steps/x.sh # inlined: y.sh", None),
        (f". {CODEX_ROOT}/steps/x.sh # inlined: x.sh y.sh", None),
        # The root is another skill, another directory or unquoted.
        ('. "${CLAUDE_PLUGIN_ROOT}"/skills/t/steps/x.sh # inlined: x.sh', None),
        ('. "${CLAUDE_PLUGIN_ROOT}"/steps/x.sh # inlined: x.sh', None),
        (". $SKILL_DIR/steps/x.sh # inlined: x.sh", None),
        (f". {CODEX_ROOT}/lib/steps/x.sh # inlined: x.sh", None),
        # The line does not source a step.
        (f". {CODEX_ROOT}/x.sh # inlined: x.sh", None),
        (f"cat {CODEX_ROOT}/steps/x.sh # inlined: x.sh", None),
    ],
)
def test_assembler_expands_only_a_source_line_that_can_run(
    tmp_path: Path, mirror: str, line: str, accepted_in: str | None
) -> None:
    skill = tmp_path / "plugins" / mirror / "skills/s"
    (skill / "steps").mkdir(parents=True)
    for name in ("x", "y"):
        (skill / f"steps/{name}.sh").write_text(f"# --- body ---\necho {name}\n")
    (skill / "SKILL.md").write_text(f"a\n  {line}\nb\n")
    result = subprocess.run(
        [sys.executable, ASSEMBLE, "SKILL.md"],
        capture_output=True,
        text=True,
        check=False,
        cwd=skill,
    )
    if mirror == accepted_in:
        assert result.stdout == "a\n  echo x\nb\n", result.stderr
    else:
        assert result.returncode == 1
        assert result.stdout == ""
        assert line in result.stderr


GUARDS = {
    "skein": ': "${CLAUDE_PLUGIN_ROOT:?set it}"',
    "skein-codex": ': "${SKILL_DIR:?set it}"',
}
MARKER = "# --- body ---"


@pytest.mark.parametrize("mirror", GUARDS)
@pytest.mark.parametrize(
    ("lines", "bad"),
    [
        ([MARKER], None),
        (["# shellcheck shell=bash", "", "  # note", "GUARD", " \t", MARKER], None),
        (["GUARD", "return 0", MARKER], 2),
        (["return 0", "GUARD", MARKER], 1),
        (["# note", "exit 0 # note", MARKER], 2),
        (["step() { :; }", MARKER], 1),
        (["set -e", MARKER], 1),
        (["OTHER", MARKER], 1),
        (["GUARD", "GUARD", MARKER], 2),
        (["GUARD; return 0", MARKER], 1),
        (["GUARD # note", MARKER], 1),
        ([': "${CLAUDE_PLUGIN_ROOT:?$(return 0)}"', MARKER], 1),
        ([': "${SKILL_DIR:?`return 0`}"', MARKER], 1),
        ([': "${SKILL_DIR:=x}"', MARKER], 1),
        # Python calls these blank or a line end. A shell runs them.
        (["\u00a0", MARKER], 1),
        (["# note\x0c", "\x0c", MARKER], 2),
        ([MARKER, "echo x", MARKER], 3),
        ([MARKER, MARKER], 2),
        (["# note"], 0),
        ([f"{MARKER} "], 0),
        ([f"  {MARKER}"], 0),
    ],
)
def test_assembler_refuses_code_that_the_assembled_text_would_hide(
    tmp_path: Path, mirror: str, lines: list[str], bad: int | None
) -> None:
    """`bad` is the line the error names, 0 when only the file can be named."""
    guard = GUARDS[mirror]
    other = GUARDS["skein" if mirror == "skein-codex" else "skein-codex"]
    skill = tmp_path / "plugins" / mirror / "skills/s"
    (skill / "steps").mkdir(parents=True)
    step = skill / "steps/x.sh"
    text = "\n".join([*lines, "echo x"]) + "\n"
    step.write_text(text.replace("GUARD", guard).replace("OTHER", other))
    root = CLAUDE_ROOT if mirror == "skein" else CODEX_ROOT
    (skill / "SKILL.md").write_text(f". {root}/steps/x.sh # inlined: x.sh\n")
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill / "SKILL.md"],
        capture_output=True,
        text=True,
        check=False,
    )
    if bad is None:
        assert result.stdout == "echo x\n", result.stderr
    else:
        assert (result.returncode, result.stdout) == (1, "")
        assert (
            f"{step}:{bad}: " in result.stderr if bad else f"{step}: " in result.stderr
        )


@pytest.mark.parametrize("mirror", GUARDS)
@pytest.mark.parametrize(
    ("raw", "bad"),
    [
        # The shell reads one comment line. Python would read three lines.
        (b"# note\r# --- body ---\rhelper() { :; }\n# --- body ---\necho x\n", 1),
        (b"# --- body ---\n# note\recho y\necho x\n", 2),
        (b"# --- body ---\r\necho x\r\n", 1),
        (b"# --- body ---\necho x\r\n", 2),
        (b"# --- body ---\necho x\necho y\r", 3),
        (b"# --- body ---\necho x\n", None),
    ],
)
def test_assembler_refuses_a_carriage_return_in_a_step_file(
    tmp_path: Path, mirror: str, raw: bytes, bad: int | None
) -> None:
    skill = tmp_path / "plugins" / mirror / "skills/s"
    (skill / "steps").mkdir(parents=True)
    step = skill / "steps/x.sh"
    step.write_bytes(raw)
    root = CLAUDE_ROOT if mirror == "skein" else CODEX_ROOT
    (skill / "SKILL.md").write_text(f". {root}/steps/x.sh # inlined: x.sh\n")
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill / "SKILL.md"],
        capture_output=True,
        text=True,
        check=False,
    )
    if bad is None:
        assert result.stdout == "echo x\n", result.stderr
    else:
        assert (result.returncode, result.stdout) == (1, "")
        assert f"{step}:{bad}: carriage return" in result.stderr


@pytest.mark.parametrize("end", ["\n", "\r\n"], ids=["lf", "crlf"])
def test_line_endings_of_a_reference_do_not_change_the_text(
    tmp_path: Path, end: str
) -> None:
    (tmp_path / "references").mkdir()
    text = "<!-- reference: x -->\n\none\n\ntwo\n"
    (tmp_path / "references/x.md").write_bytes(text.replace("\n", end).encode())
    skill = tmp_path / "SKILL.md"
    skill.write_bytes(f"a{end}{{{{> references/x.md}}}}{end}".encode())
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=True
    )
    assert result.stdout == "a\none\n\ntwo\n"


def test_every_step_file_opens_with_its_own_guard_and_no_other_code() -> None:
    steps = sorted(ROOT.glob("plugins/*/skills/*/steps/*.sh"))
    assert len(steps) == 9
    for step in steps:
        before, marker, body = step.read_text().partition(f"\n{MARKER}\n")
        assert marker and MARKER not in body, step
        code = [line for line in before.splitlines() if line and line[0] != "#"]
        mirror = step.relative_to(ROOT).parts[1]
        name = "SKILL_DIR" if mirror == "skein-codex" else "CLAUDE_PLUGIN_ROOT"
        assert len(code) == 1 and code[0].startswith(f': "${{{name}:?'), step


@pytest.mark.parametrize("removed_at", ["stat", "utime"])
def test_view_survives_an_entry_another_run_removes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, removed_at: str
) -> None:
    spec = importlib.util.spec_from_file_location("assemble_skill", ASSEMBLE)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    monkeypatch.setattr(module.tempfile, "tempdir", str(tmp_path))
    skill = tmp_path / "repo/plugins/p/skills/s"
    skill.mkdir(parents=True)
    (skill / "SKILL.md").write_text("a\n")
    cache = tmp_path / f"skein-assembled-{os.getuid()}"
    if removed_at == "utime":
        entry, owner = module.view(tmp_path / "repo"), os
    else:
        entry, owner = cache / "stale", Path
        entry.mkdir(parents=True)
    real = getattr(owner, removed_at)
    removed: list[Path] = []

    def remove_first(path: Path, *args: object, **kwargs: object) -> object:
        if path == entry and not removed:
            removed.append(entry)
            shutil.rmtree(entry)
        return real(path, *args, **kwargs)

    monkeypatch.setattr(owner, removed_at, remove_first)
    out = module.view(tmp_path / "repo")
    assert removed
    assert (out / "plugins/p/skills/s/SKILL.md").read_text() == "a\n"


def test_view_follows_an_edit(tmp_path: Path) -> None:
    skill = tmp_path / "plugins/p/skills/s"
    (skill / "references").mkdir(parents=True)
    (skill / "SKILL.md").write_text("a\n{{> references/x.md}}\nb\n")
    (skill / "helper.sh").write_text("true\n")
    (tmp_path / "plugins/p/extension.ts").write_text("x\n")

    def view(body: str) -> Path:
        (skill / "references/x.md").write_text(f"<!-- reference: x -->\n\n{body}\n")
        out = subprocess.check_output(
            [sys.executable, ASSEMBLE, "--view", tmp_path],
            text=True,
            env={"PATH": "/usr/bin:/bin", "TMPDIR": str(tmp_path)},
        )
        return Path(out.strip()) / "plugins/p"

    first, second = view("one"), view("two")
    assert (first / "skills/s/SKILL.md").read_text() == "a\none\nb\n"
    assert (second / "skills/s/SKILL.md").read_text() == "a\ntwo\nb\n"
    assert (second / "skills/s/helper.sh").read_text() == "true\n"
    assert (second / "extension.ts").read_text() == "x\n"


def _block_after(text: str, words: str) -> str:
    """The first fenced block after `words`, without its indent."""
    _, found, rest = text.partition(words)
    assert found, words
    pad, body = re.search(
        r"^( *)```(?:bash)?\n(.*?)^\1```$", rest, re.MULTILINE | re.DOTALL
    ).groups()
    return re.sub(rf"^{pad}", "", body, flags=re.MULTILINE)


def _run_block(
    mirror: str, block: str, cwd: Path, **values: str
) -> subprocess.CompletedProcess[str]:
    home = ROOT / "plugins" / mirror
    values["CLAUDE_PLUGIN_ROOT"] = str(home)
    values["SKILL_DIR"] = str(home / "skills/review-gauntlet")
    return subprocess.run(
        ["bash", "-c", f"set -uo pipefail\n{block}"],
        cwd=cwd,
        capture_output=True,
        text=True,
        check=False,
        env={**os.environ, **values},
    )


@pytest.fixture
def checkout(tmp_path: Path) -> Path:
    repo = tmp_path / "a repo"
    (repo / "docs/dev_plans").mkdir(parents=True)
    (repo / ".gitignore").write_text(".gauntlet/\n")
    (repo / "source.txt").write_text("one\n")
    for command in (
        ["init", "-q", "-b", "main"],
        ["config", "user.name", "t"],
        ["config", "user.email", "t@example.invalid"],
        ["config", "commit.gpgsign", "false"],
        ["add", ".gitignore", "source.txt"],
        ["commit", "-q", "-m", "one"],
    ):
        subprocess.run(["git", *command], cwd=repo, check=True)
    return repo


def _head(repo: Path, name: str = "HEAD") -> str:
    done = subprocess.run(
        ["git", "rev-parse", name], cwd=repo, capture_output=True, text=True, check=True
    )
    return done.stdout.strip()


@BOTH_MIRRORS
def test_the_round_end_oid_has_one_home_right_before_the_append(mirror: str) -> None:
    core = ROOT / "plugins" / mirror / "skills/review-gauntlet/SKILL.md"
    texts = {"core": core.read_text()} | _references(core)
    text = texts["round-commands"]
    step = text.index("**Record the round end OID.**")
    causes, append = text.index("write-root-causes.sh"), text.index("ledger_args=(")
    assert causes < step < append
    # Nothing but this step stands between the root causes and the append.
    assert text[step:append].count("```bash") <= 1 + (mirror == "skein")
    for words in ("Use `end_oid: null` if", "round-oids replace"):
        assert [name for name, held in texts.items() if words in held] == [
            "round-commands"
        ]
    assert 'write `{"start_oid":…}`' in texts["target-and-resume"]
    quick = "Skip this step in quick mode." in text[step:append]
    assert quick == (mirror == "skein-codex")
    assert "the round OIDs" in _pointers(core)["references/target-and-resume.md"]


@BOTH_MIRRORS
@pytest.mark.parametrize(
    "tree",
    ["clean", "own state", "dirty", "untracked", "hidden untracked", "tracked state"],
)
@pytest.mark.parametrize("committed", ["true", "false"])
@pytest.mark.parametrize("before", ["start", "retry", "no start", "absent", "link"])
def test_the_end_oid_step_records_only_a_committed_clean_round(
    checkout: Path, mirror: str, tree: str, committed: str, before: str
) -> None:
    start = _head(checkout)
    round_dir = checkout / ".gauntlet/ledger-x/round-2"
    round_dir.mkdir(parents=True)
    oids = round_dir / "oids.json"
    records = {
        "start": {"start_oid": start},
        "retry": {"start_oid": start, "end_oid": "0" * 40},
        "no start": {},
    }
    if before in records:
        oids.write_text(json.dumps(records[before]))
    elif before == "link":
        target = checkout / ".gauntlet/other.json"
        target.write_text(json.dumps(records["start"]))
        oids.symlink_to(target)

    def git(*args: str) -> None:
        subprocess.run(["git", *args], cwd=checkout, check=True)

    if tree in ("own state", "tracked state"):
        # A repository need not ignore the state directories.
        (checkout / ".gitignore").write_text("")
        (checkout / ".deep-review").mkdir()
        (checkout / ".deep-review/latest-claude.json").write_text("{}\n")
    if tree == "tracked state":
        (checkout / ".gauntlet/kept.txt").write_text("one\n")
        git("add", ".gauntlet/kept.txt")
    if tree == "hidden untracked":
        git("config", "status.showUntrackedFiles", "no")
    git("commit", "-q", "-a", "--allow-empty", "-m", "fix")
    changed = {
        "dirty": "source.txt",
        "untracked": "new.txt",
        "hidden untracked": "new.txt",
        "tracked state": ".gauntlet/kept.txt",
    }
    if tree in changed:
        (checkout / changed[tree]).write_text("two\n")
    text = _raw(mirror, "review-gauntlet/references/round-commands.md")
    done = _run_block(
        mirror,
        _block_after(text, "**Record the round end OID.**"),
        checkout,
        checkout_root=str(checkout),
        run_dir=str(round_dir.parent),
        round_n="2",
        claim_batch_committed=committed,
    )
    if before in ("start", "retry"):
        assert done.returncode == 0, done.stderr
        recorded = tree not in changed and committed == "true"
        end = _head(checkout) if recorded else None
        assert json.loads(oids.read_text()) == {"start_oid": start, "end_oid": end}
    else:
        assert done.returncode != 0
        if before == "link":
            assert "end_oid" not in target.read_text()
    assert not list(round_dir.glob("*.tmp*"))


@BOTH_MIRRORS
@pytest.mark.parametrize("skill", ["deep-review", "review-plan"])
def test_the_salvage_step_shows_the_records_the_lenses_write(
    mirror: str, skill: str
) -> None:
    """The core forbids reading the templates, and a wrong key is stored empty."""

    def records(text: str) -> dict[str, dict[str, str]]:
        shapes = re.findall(r'\{"type":"(?:finding|done)"[^{}]*\}', text)
        return {record["type"]: record for record in map(json.loads, shapes)}

    folder = ROOT / "plugins" / mirror / "skills" / skill / "references"
    (step,) = [
        line
        for line in (folder / "dispatch.md").read_text().splitlines()
        if "being salvaged" in line
    ]
    assert "--json-stdin" in step
    assert set(records(step)) == {"finding", "done"}
    templates = [
        records(path.read_text())
        for path in folder.glob("lens-*.md")
        if '{"type":"finding"' in path.read_text()
    ]
    assert templates
    for template in templates:
        for kind, record in records(step).items():
            assert list(record) == list(template[kind])
    # The documentation lens names a file only; the others name a line too.
    places = {template["finding"]["location"] for template in templates}
    assert records(step)["finding"]["location"] in places


@BOTH_MIRRORS
def test_triage_shows_how_to_find_the_plan(checkout: Path, mirror: str) -> None:
    text = _raw(mirror, "review-gauntlet/references/post-stop-triage.md")
    (step,) = re.findall(r"^2\. .*?(?=^3\. )", text, re.MULTILINE | re.DOTALL)
    for rule in (
        "ledger's stored `review_scope` fields `base_oid`, `head_oid` and `branch`",
        "only on exit 0 with `status` of `explicit` or `unique`",
        "`none` or `ambiguous`, a command failure or an unusable result means no plan",
        "If there is no plan path to pass, classify as `needs_input` without calling",
    ):
        assert rule in step
    # The checkout guard decides first whether this ledger may be triaged at all.
    guard = "Apply it before entering triage and before any later stop-state mutation"
    assert text.index(guard) < text.index(step)
    block = _block_after(step, "Otherwise run:")
    base = _head(checkout)
    subprocess.run(["git", "switch", "-q", "-c", "fix/one"], cwd=checkout, check=True)
    results = {}
    # A detached HEAD stores an empty branch. Then only the changed plans decide.
    for count, status in ((0, "none"), (1, "unique"), (2, "ambiguous")):
        if count:
            plan = checkout / f"docs/dev_plans/2026010{count}-fix-one.md"
            plan.write_text(
                f"# Plan {count}\n\n**Status:** In Progress\n**Branch:** fix/one\n"
            )
            subprocess.run(["git", "add", "docs"], cwd=checkout, check=True)
            subprocess.run(["git", "commit", "-qm", "plan"], cwd=checkout, check=True)
        for branch in ("fix/one", ""):
            done = _run_block(
                mirror,
                block,
                checkout,
                checkout_root=str(checkout),
                scope_base_oid=base,
                scope_head_oid=_head(checkout),
                scope_branch=branch,
            )
            assert done.returncode == 0, done.stderr
            results[status, branch] = json.loads(done.stdout)
            assert results[status, branch]["status"] == status, done.stdout
    for branch in ("fix/one", ""):
        found = results["unique", branch]["plan"]
        assert found == "docs/dev_plans/20260101-fix-one.md"
    done = _run_block(
        mirror,
        block,
        checkout,
        checkout_root=str(checkout),
        scope_base_oid="f" * 40,
        scope_head_oid=_head(checkout),
        scope_branch="fix/one",
    )
    assert json.loads(done.stdout)["status"] == "none"


@BOTH_MIRRORS
def test_a_resumed_phase_keeps_its_fix_loop_counters(mirror: str) -> None:
    core = _raw(mirror, "conduct/SKILL.md")
    (rule,) = re.findall(r"^\*\*On entering a phase\*\*: .*$", core, re.MULTILINE)
    assert (
        "Reset `iteration_count` to 0, `stall_signatures` to `[]` and `stall_count` to "
        "0 only when `current_phase_title` differs from the phase title (absent counts "
        "as different). Persist before Step 1. A resumed phase with the same title "
        "keeps its counters."
    ) in rule
    detail = _raw(mirror, "conduct/references/phase-loop.md")
    assert "iteration_count = 0" not in core + detail
    # Only Claude's step file explains the guard again.
    guard = "ONLY when `state.current_phase_title != phase.title`"
    assert (guard in detail) == (mirror == "skein")


@BOTH_MIRRORS
def test_the_release_steps_name_the_compose_rules_they_apply(mirror: str) -> None:
    named = {
        "step-4-confirm": ("lookup", "composition order", "payload snapshot", "body"),
        "step-5-tag": ("release-name lookup", "payload snapshot"),
        "step-6-publish": ("release existence", "bare-name lookup", "payload snapshot"),
    }
    for name, rules in named.items():
        text = _raw(mirror, f"release/references/{name}.md")
        opening = text.split("\n\n")[2]
        (sentence,) = re.findall(
            r"[Rr]ead `references/step-3-compose\.md` if .*?\.", opening
        )
        for rule in rules:
            assert rule in sentence, f"{name}: {rule}"
