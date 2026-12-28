"""Structure of the skills that keep a short SKILL.md and load step files.

The prose itself is pinned elsewhere, on the text `scripts/assemble-skill.py`
puts back together. These tests pin the split: that the core stays small, that
every step file is reachable, and that the core tells the reader how to load one.
"""

from __future__ import annotations

import re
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


def test_a_missing_plugin_root_stops_a_recipe_before_it_runs() -> None:
    """Without the guard, a failed `source` lets the rest of a round carry on."""
    recipes = 0
    for skill in SPLIT_SKILLS:
        for path in _step_files(skill):
            for body in _fences_using_the_root(path):
                recipes += 1
                guard, _, rest = body.partition("\n")
                assert guard.lstrip().startswith(': "${CLAUDE_PLUGIN_ROOT:?'), (
                    f"{path.name}: {body[:80]}"
                )
                assert ":?" not in rest, path.name
                # `eval` is how the Bash tool runs a call.
                call = f"{guard}\necho reached"
                done = subprocess.run(
                    ["bash", "-c", 'eval "$1"', "bash", call],
                    capture_output=True,
                    text=True,
                    check=False,
                    env={"PATH": "/usr/bin:/bin"},
                )
                assert done.returncode != 0 and done.stdout == ""
                assert "CLAUDE_PLUGIN_ROOT: not set" in done.stderr
    assert recipes > 30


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


@pytest.mark.parametrize("skill", SPLIT_SKILLS, ids=_label)
def test_pointer_blocks_tell_the_reader_to_read(skill: Path) -> None:
    text = skill.read_text()
    blocks = re.findall(
        r"^<!-- BEGIN REFERENCE: (references/\S+) -->\n(.*?)^<!-- END REFERENCE -->$",
        text,
        re.MULTILINE | re.DOTALL,
    )
    assert blocks
    for reference, pointer in blocks:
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


def test_step_scripts_are_sourced_by_a_step_file() -> None:
    scripts = sorted(ROOT.glob("plugins/*/skills/*/steps/*.sh"))
    assert scripts
    for script in scripts:
        skill = script.parent.parent
        texts = [skill / "SKILL.md", *(skill / "references").glob("*.md")]
        assert any(f"steps/{script.name}" in path.read_text() for path in texts), script


def test_assembler_rejects_a_missing_step_file(tmp_path: Path) -> None:
    skill = tmp_path / "SKILL.md"
    skill.write_text("a\n{{> references/gone.md}}\n")
    result = subprocess.run(
        [sys.executable, ASSEMBLE, skill], capture_output=True, text=True, check=False
    )
    assert result.returncode == 1
    assert result.stdout == ""
    assert "gone.md" in result.stderr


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
