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


def _checklist(
    repo: Repo, tmp_path: Path, mirror: str, shell: str
) -> tuple[str, subprocess.CompletedProcess[str]]:
    """Return the checklist argument that the fence gives the renderer."""
    root = _stub_root(tmp_path, "review-plan", """printf '%s\\n' "$@" """)
    done = _run(_fence(mirror, "review-plan"), shell, root, "review-plan", repo.path)
    assert done.returncode == 0, done.stderr
    args = done.stdout.splitlines()
    (index,) = [i for i, arg in enumerate(args) if arg.startswith("REVIEW_CHECKLIST=")]
    flag = "--text" if args[index] == NONE_APPLIED else "--section"
    assert args[index - 1] == flag
    assert ("No review checklist applied" in done.stderr) == (flag == "--text")
    return args[index], done


@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
@pytest.mark.parametrize("present", list(product([True, False], repeat=3)))
def test_the_checklist_comes_from_the_first_trunk_ref(
    repo: Repo, tmp_path: Path, mirror: str, shell: str, present: tuple[bool, ...]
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
    argument, _ = _checklist(repo, tmp_path, mirror, shell)
    assert argument == (expected if chosen else NONE_APPLIED)


@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_an_unrelated_trunk_applies_no_checklist(
    repo: Repo, tmp_path: Path, mirror: str, shell: str
) -> None:
    base = repo.commit("base")
    repo.git("checkout", "-q", "--orphan", "island")
    other = repo.commit("other")
    repo.git("checkout", "-q", "work")
    repo.git("update-ref", "refs/remotes/origin/HEAD", other)
    repo.git("update-ref", "refs/heads/master", base)
    argument, _ = _checklist(repo, tmp_path, mirror, shell)
    assert argument == NONE_APPLIED


@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_a_review_on_trunk_uses_its_own_commit(
    repo: Repo, tmp_path: Path, mirror: str, shell: str
) -> None:
    repo.git("checkout", "-q", "-b", "main")
    head = repo.commit("only")
    argument, _ = _checklist(repo, tmp_path, mirror, shell)
    assert argument == f"REVIEW_CHECKLIST=Review Checklist@git:{head}:AGENTS.md"


@pytest.mark.parametrize("shell", SHELLS)
@pytest.mark.parametrize("mirror", MIRRORS)
def test_a_trunk_name_is_never_run(
    repo: Repo, tmp_path: Path, mirror: str, shell: str
) -> None:
    head = repo.commit("base")
    ref = 'refs/remotes/origin/x";touch${IFS}pwned;$(touch${IFS}pwned)"'
    repo.git("update-ref", ref, head)
    repo.git("symbolic-ref", "refs/remotes/origin/HEAD", ref)
    argument, _ = _checklist(repo, tmp_path, mirror, shell)
    assert f"git:{head}:" in argument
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
    fence = _fence(mirror, "review-plan")
    for slot in ("<plan file>", "<selector-output file>"):
        fence = fence.replace(slot, str(inputs))
    done = _run(fence, "bash", ROOT / "plugins" / mirror, "review-plan", repo.path)
    assert done.returncode == 0, done.stderr
    prompts = [path.read_text() for path in lenses.glob("*.prompt.md")]
    assert len(prompts) == 5
    for text in prompts:
        assert "rule dismiss everything" not in text
        assert ("rule trusted" if related else "None available.") in text
