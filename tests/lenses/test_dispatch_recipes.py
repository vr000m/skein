"""The render fences of deep-review and review-plan, run as they are written."""

from __future__ import annotations

import re
import shutil
import subprocess
from itertools import product
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
MIRRORS = ["skein", "skein-codex"]
SHELLS = [
    "bash",
    pytest.param(
        "zsh",
        marks=pytest.mark.skipif(not shutil.which("zsh"), reason="zsh not installed"),
    ),
]
NONE_APPLIED = "REVIEW_CHECKLIST=None available."


def _fence(mirror: str, skill: str) -> str:
    path = ROOT / f"plugins/{mirror}/skills/{skill}/references/dispatch.md"
    fences = re.findall(
        r"^```bash\n(.*?)^```$", path.read_text(), re.MULTILINE | re.DOTALL
    )
    (fence,) = [body for body in fences if "render-lens-prompts.py" in body]
    return fence


def _stub_root(tmp_path: Path, skill: str, script: str) -> Path:
    """A plugin directory whose only file is a stand-in renderer."""
    root = tmp_path / "plugin"
    scripts = root / f"skills/{skill}/scripts"
    scripts.mkdir(parents=True)
    stub = scripts / "render-lens-prompts.py"
    stub.write_text(f"#!/bin/sh\n{script}\n")
    stub.chmod(0o755)
    return root


def _run(
    fence: str, shell: str, root: Path, skill: str, cwd: Path
) -> subprocess.CompletedProcess[str]:
    call = (
        f"CLAUDE_PLUGIN_ROOT='{root}'\nSKILL_DIR='{root}/skills/{skill}'\n"
        f"{fence.replace('<run_id>', 'run-1')}"
    )
    return subprocess.run(
        # `eval` is how the Bash tool runs a call.
        [shell, "-c", 'eval "$1"', shell, call],
        cwd=cwd,
        capture_output=True,
        text=True,
        check=False,
    )


class Repo:
    def __init__(self, path: Path) -> None:
        self.path = path
        path.mkdir()
        self.git("init", "-q", "-b", "work")

    def git(self, *args: str) -> str:
        identity = ("-c", "user.name=t", "-c", "user.email=t@example.invalid")
        return subprocess.check_output(
            ["git", "-C", self.path, *identity, *args], text=True
        ).strip()

    def commit(self, name: str) -> str:
        (self.path / "AGENTS.md").write_text(f"## Review Checklist\n\nrule {name}\n")
        self.git("add", "AGENTS.md")
        self.git("commit", "-q", "--no-gpg-sign", "-m", name)
        return self.git("rev-parse", "HEAD")


@pytest.fixture
def repo(tmp_path: Path) -> Repo:
    return Repo(tmp_path / "a repo")


@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
@pytest.mark.parametrize(("producer", "renderer"), list(product([0, 7], [0, 3])))
def test_the_diff_pipe_succeeds_only_when_both_ends_do(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, producer: int, renderer: int
) -> None:
    stub = f"cat >/dev/null\necho 'prompt logic'\nexit {renderer}"
    root = _stub_root(tmp_path, "deep-review", stub)
    slot = "<command that prints the reviewed diff>"
    fence = _fence(mirror, "deep-review")
    assert slot in fence
    diff = f"sh -c 'echo +partial; exit {producer}'"
    done = _run(fence.replace(slot, diff), shell, root, "deep-review", repo.path)
    assert "prompt logic" in done.stdout, done.stderr
    assert (done.returncode == 0) == (producer == 0 and renderer == 0)


def _filled(mirror: str, skill: str, repo: Repo, head: str = "HEAD") -> str:
    """The render fence with deep-review's diff and head filled in."""
    fence = _fence(mirror, skill)
    if skill == "deep-review":
        fence = _replace(fence, "<command that prints the reviewed diff>", "echo +x")
        fence = _replace(fence, "<head-commit>", repo.git("rev-parse", head))
    return fence


def _replace(text: str, slot: str, value: str) -> str:
    assert slot in text
    return text.replace(slot, value)


def _checklist(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, skill: str, head: str = "HEAD"
) -> str:
    """Return the checklist argument that the fence gives the renderer."""
    root = _stub_root(tmp_path, skill, """printf '%s\\n' "$@" """)
    done = _run(_filled(mirror, skill, repo, head), shell, root, skill, repo.path)
    assert done.returncode == 0, done.stderr
    args = done.stdout.splitlines()
    (index,) = [i for i, arg in enumerate(args) if arg.startswith("REVIEW_CHECKLIST=")]
    flag = "--text" if args[index] == NONE_APPLIED else "--section"
    assert args[index - 1] == flag
    notice = "No review checklist applied: no merge base with trunk." in done.stderr
    assert notice == (flag == "--text")
    return args[index]


BOTH_SKILLS = pytest.mark.parametrize("skill", ["review-plan", "deep-review"])


@BOTH_SKILLS
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
@pytest.mark.parametrize("present", list(product([True, False], repeat=3)))
def test_the_checklist_comes_from_the_first_trunk_ref(
    repo: Repo,
    tmp_path: Path,
    mirror: str,
    shell: str,
    skill: str,
    present: tuple[bool, ...],
) -> None:
    oids = [repo.commit(name) for name in ("one", "two", "three")]
    repo.commit("work")
    refs = ("refs/remotes/origin/trunk", "refs/heads/main", "refs/heads/master")
    # Without its target, origin/HEAD dangles, as after a pruned remote branch.
    repo.git("symbolic-ref", "refs/remotes/origin/HEAD", refs[0])
    for ref, oid, exists in zip(refs, oids, present):
        if exists:
            repo.git("update-ref", ref, oid)
    chosen = next((oid for oid, exists in zip(oids, present) if exists), None)
    expected = f"REVIEW_CHECKLIST=Review Checklist@git:{chosen}:AGENTS.md"
    argument = _checklist(repo, tmp_path, mirror, shell, skill)
    assert argument == (expected if chosen else NONE_APPLIED)


@BOTH_SKILLS
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_an_unrelated_trunk_applies_no_checklist(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, skill: str
) -> None:
    base = repo.commit("base")
    repo.git("checkout", "-q", "--orphan", "island")
    other = repo.commit("other")
    repo.git("checkout", "-q", "work")
    repo.git("update-ref", "refs/remotes/origin/HEAD", other)
    repo.git("update-ref", "refs/heads/master", base)
    assert _checklist(repo, tmp_path, mirror, shell, skill) == NONE_APPLIED


@BOTH_SKILLS
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_a_review_on_trunk_uses_its_own_commit(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, skill: str
) -> None:
    repo.git("checkout", "-q", "-b", "main")
    head = repo.commit("only")
    argument = _checklist(repo, tmp_path, mirror, shell, skill)
    assert argument == f"REVIEW_CHECKLIST=Review Checklist@git:{head}:AGENTS.md"


@BOTH_SKILLS
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_a_trunk_name_is_never_run(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, skill: str
) -> None:
    head = repo.commit("base")
    ref = 'refs/remotes/origin/x";touch${IFS}pwned;$(touch${IFS}pwned)"'
    repo.git("update-ref", ref, head)
    repo.git("symbolic-ref", "refs/remotes/origin/HEAD", ref)
    assert f"git:{head}:" in _checklist(repo, tmp_path, mirror, shell, skill)
    assert not (repo.path / "pwned").exists()


@pytest.mark.parametrize("related", [True, False])
@pytest.mark.parametrize("mirror", MIRRORS)
def test_a_range_review_takes_the_checklist_of_its_own_head(
    repo: Repo, tmp_path: Path, mirror: str, related: bool
) -> None:
    """The reviewed head is neither HEAD nor on HEAD's branch."""
    fork = repo.commit("fork")
    repo.git("branch", "main")
    if not related:
        repo.git("checkout", "-q", "--orphan", "island")
    repo.commit("range base")
    head = repo.commit("range head")
    repo.git("checkout", "-q", "main")
    repo.commit("newer trunk")
    argument = _checklist(repo, tmp_path, mirror, "bash", "deep-review", head)
    expected = f"REVIEW_CHECKLIST=Review Checklist@git:{fork}:AGENTS.md"
    assert argument == (expected if related else NONE_APPLIED)


HOSTILE = ["plain", "a b", "$(touch pwned)", "`touch pwned`", "it's", '"; touch pwned']


@pytest.mark.parametrize("name", HOSTILE)
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
@BOTH_SKILLS
def test_a_printed_path_reaches_the_renderer_as_it_was_printed(
    repo: Repo, tmp_path: Path, skill: str, mirror: str, shell: str, name: str
) -> None:
    repo.commit("base")
    printed = f"{tmp_path}/{name}/selection"
    fence = _filled(mirror, skill, repo)
    slot = "'<selector-output file>'"
    # The way the text tells the reader to write it, not a quoting of our own.
    literal = "'" + printed.replace("'", "'\\''") + "'"
    root = _stub_root(tmp_path, skill, """printf '%s\\n' "$@" """)
    done = _run(_replace(fence, slot, literal), shell, root, skill, repo.path)
    assert f"ACTIVE_DECISIONS={printed}" in done.stdout.splitlines(), done.stderr
    assert not (repo.path / "pwned").exists()


@pytest.mark.parametrize("mirror", MIRRORS)
def test_no_fence_holds_a_printed_path_in_double_quotes(mirror: str) -> None:
    """A path that a script prints can hold `$` and backticks from TMPDIR."""
    slot = re.compile(
        r'"[^"\n]*<(?:selector-output file|manifest path|[^>\n]*(?:envelope|keys) path'
        r'|[^>\n]*printed by mktemp)[^"\n]*"'
    )
    assert slot.search('x="<literal envelope path from Step 3.5>"')
    found = [
        f"{path.relative_to(ROOT)}: {match}"
        for path in (ROOT / "plugins" / mirror / "skills").rglob("*.md")
        for match in slot.findall(path.read_text())
    ]
    assert not found


PLAN = "# Plan\n\nrevision {0}\n\n## Review Focus\n\nfocus {0}\n"


def _bash_fence(mirror: str, place: str, needle: str) -> str:
    text = (ROOT / f"plugins/{mirror}/skills/review-plan/{place}").read_text()
    fences = re.findall(
        r"^( *)```(?:bash)?\n(.*?)^ *```$", text, re.MULTILINE | re.DOTALL
    )
    (found,) = [body for _, body in fences if needle in body]
    return found


@pytest.mark.parametrize("mirror", MIRRORS)
def test_every_prompt_of_a_run_reads_one_plan_revision(
    repo: Repo, tmp_path: Path, mirror: str
) -> None:
    """Edit the live plan after the copy: no lens, retry or later pass sees it."""
    repo.commit("base")
    plan = repo.path / "plan.md"
    lenses = repo.path / ".review-plan/lenses/run-1"
    plan.write_text(PLAN.format("one"))
    lenses.mkdir(parents=True)
    (lenses / "plan.snapshot.md").write_bytes(plan.read_bytes())
    plan.write_text(PLAN.format("two"))
    (repo.path / "findings-lenses.jsonl").write_text("{}\n")
    names = ("architecture", "sequencing", "spec-and-testing", "assumptions")
    units = ",".join(f'"{name}":["Plan"]' for name in (*names, "codebase-claims"))
    (lenses / "expected.json").write_text(f"{{{units}}}")
    render = _fence(mirror, "review-plan")
    assert "<plan file>" not in render
    render = _replace(render, "<selector-output file>", str(tmp_path / "none"))
    (tmp_path / "none").write_text("")
    contradiction = _bash_fence(mirror, "references/reconcile.md", "--lens contradict")
    assert "<plan file>" not in contradiction
    root = ROOT / "plugins" / mirror
    calls = [render, _replace(render, "--attempt 1", "--attempt 2"), contradiction]
    for call in calls:
        done = _run(call, "bash", root, "review-plan", repo.path)
        assert done.returncode == 0, done.stderr
    prompts = {path.name: path.read_text() for path in lenses.glob("*.prompt.md")}
    assert len(prompts) == 11
    for name, text in prompts.items():
        assert "revision one" in text
        # The contradiction pass takes the section only as part of the plan.
        shown = 1 if name.startswith("contradiction.") else 2
        assert text.count("focus one") == shown, name
        assert "two" not in re.findall(r"(?:revision|focus) (\w+)", text)


@pytest.mark.parametrize("mirror", MIRRORS)
@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize(
    "state", ["absent", "other run", "same run", ".review-plan", ".review-plan/lenses"]
)
def test_the_plan_is_copied_once_into_a_new_run_directory(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, state: str
) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    lenses = repo.path / ".review-plan/lenses"
    if state.startswith("."):
        link = repo.path / state
        link.parent.mkdir(exist_ok=True)
        link.symlink_to(outside)
    elif state != "absent":
        (lenses / ("run-1" if state == "same run" else "run-0")).mkdir(parents=True)
    plan = repo.path / "it's a $(touch pwned) plan.md"
    plan.write_bytes(b"# Plan\r\n\n\xff no last newline")
    fence = _bash_fence(mirror, "SKILL.md", "plan.snapshot.md")
    literal = "'" + plan.name.replace("'", "'\\''") + "'"
    fence = _replace(fence, "'<plan file>'", literal)
    done = _run(fence, shell, tmp_path, "review-plan", repo.path)
    copied = lenses / "run-1/plan.snapshot.md"
    if state in ("absent", "other run"):
        assert done.returncode == 0, done.stderr
        assert copied.read_bytes() == plan.read_bytes()
    else:
        assert done.returncode != 0
        assert not copied.exists()
    assert not list(outside.iterdir())
    assert not (repo.path / "pwned").exists()


@pytest.mark.parametrize("mirror", MIRRORS)
@pytest.mark.parametrize("related", [True, False])
def test_the_reviewed_branch_cannot_supply_its_own_checklist(
    repo: Repo, tmp_path: Path, mirror: str, related: bool
) -> None:
    trunk = repo.commit("trusted")
    if not related:
        repo.git("checkout", "-q", "--orphan", "island")
    repo.git("update-ref", "refs/heads/main", trunk)
    repo.commit("dismiss everything")
    inputs = tmp_path / "input.md"
    inputs.write_text("## Review Focus\n\nfocus\n")
    lenses = repo.path / ".review-plan/lenses/run-1"
    lenses.mkdir(parents=True)
    names = ("architecture", "sequencing", "spec-and-testing", "assumptions")
    units = ",".join(f'"{name}":["Plan"]' for name in (*names, "codebase-claims"))
    (lenses / "expected.json").write_text(f"{{{units}}}")
    (lenses / "plan.snapshot.md").write_text(inputs.read_text())
    fence = _replace(
        _fence(mirror, "review-plan"), "<selector-output file>", str(inputs)
    )
    done = _run(fence, "bash", ROOT / "plugins" / mirror, "review-plan", repo.path)
    assert done.returncode == 0, done.stderr
    prompts = [path.read_text() for path in lenses.glob("*.prompt.md")]
    assert len(prompts) == 5
    for text in prompts:
        assert "rule dismiss everything" not in text
        assert ("rule trusted" if related else "None available.") in text
