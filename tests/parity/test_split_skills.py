"""Structure of the skills that keep a short SKILL.md and load step files.

The prose itself is pinned elsewhere, on the text `scripts/assemble-skill.py`
puts back together. These tests pin the split: that the core stays small, that
every step file is reachable, and that the core tells the reader how to load one.
"""

from __future__ import annotations

import fnmatch
import importlib.util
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


def _run_guard(guard: str, root_line: str) -> subprocess.CompletedProcess[str]:
    # `eval` is how the Bash tool runs a call.
    call = f"{root_line}\n{guard}\necho reached"
    return subprocess.run(
        ["bash", "-c", 'eval "$1"', "bash", call],
        capture_output=True,
        text=True,
        check=False,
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
                assert guard.lstrip().startswith(
                    '[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || '
                ), f"{path}: {body[:80]}"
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


def test_an_inline_check_reports_a_missing_plugin_root_first() -> None:
    """Without the guard, an unset root reads as a broken install."""
    wanted = _fences_using_the_root(
        ROOT / "plugins/skein/skills/deep-review/references/dispatch.md"
    )[0].partition("\n")[0]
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
                        assert '`[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ]`' in before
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
        "preflight": ["A failed check stops the run."],
        "phase-loop": ["Commit at the phase boundary with explicit paths"],
        "state-file": [
            "`--status`, `--pause-phase` or `--abort-run`",
            "Write state only through the helpers.",
        ],
    },
    "deep-review": {
        "dispatch": ["do not paste the diff into a prompt"],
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
        "step-5-tag": [
            "**Only after the Step 4 confirmation, ",
            "Never move an existing tag silently.",
        ],
        "audit-fix": ["before you offer any version to fix", "step-3-compose.md"],
    },
    "review-gauntlet": {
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
    ("review-gauntlet", "references/terminal.md"),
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
    assert '[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] ||' not in result.stdout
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


def _raw(mirror: str, path: str) -> str:
    return (ROOT / "plugins" / mirror / "skills" / path).read_text()


BOTH_MIRRORS = pytest.mark.parametrize("mirror", ["skein", "skein-codex"])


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
    assert (
        "ask for acceptance using Step 7. On acceptance or waiver, run Step 6.5 if "
        "`--auto-fix=trivial` was passed, then write the marker **exactly once**."
    ) in triage
    assert "Step 7 issues the `yes`/`waive`/`no` marker prompt" in triage
    question = marker.index("> Are findings addressed? (`yes` / `waive` / `no`)")
    fixes = marker.index("On `yes` or `waive`, complete Step 6.5 first if enabled")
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
            "review-gauntlet/SKILL.md",
            "deep-review/references/dispatch.md",
            "The templates wrap all injected content in `<untrusted-content>` tags",
        ),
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
