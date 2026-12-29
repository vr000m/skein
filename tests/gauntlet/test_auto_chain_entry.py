"""The auto-chain fence of review-gauntlet's target-and-resume.md, as written.

The fence selects the ledger for the resolved scope. The cases cover every state
of the target-keyed ledger and, when that one belongs to another scope, every
state of the scope-keyed one, whose stored scope can also be wrong.
"""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
TARGET = "branch:feature/widget"
MIRRORS = {"claude": "skein", "codex": "skein-codex"}
# What the caller sees for each state of the ledger the fence selects.
RESULT = {"absent": 0, "nonterminal": 0, "terminal": 5, "error": None}


def _fence(mirror: str) -> str:
    text = (
        ROOT
        / f"plugins/{MIRRORS[mirror]}/skills/review-gauntlet"
        / "references/target-and-resume.md"
    ).read_text()
    fences = re.findall(r"^```bash\n(.*?)^```$", text, re.MULTILINE | re.DOTALL)
    (fence,) = [body for body in fences if "steps/auto-chain-state.sh" in body]
    return fence


class Chain:
    """One repository with a reviewed scope and a scope that has moved on."""

    def __init__(self, repo: Path, mirror: str) -> None:
        self.repo, self.mirror = repo, mirror
        self.skill = ROOT / f"plugins/{MIRRORS[mirror]}/skills/review-gauntlet"
        repo.mkdir()
        self.git("init", "-q", "-b", "main")
        oids = []
        for name in ("base", "old", "new"):
            self.git("commit", "-q", "--allow-empty", "--no-gpg-sign", "-m", name)
            oids.append(self.git("rev-parse", "HEAD"))
        self.base, self.old, self.new = oids
        self.git("checkout", "-q", "-b", "feature/widget")

    def git(self, *args: str) -> str:
        identity = ("-c", "user.name=t", "-c", "user.email=t@example.invalid")
        return subprocess.check_output(
            ["git", "-C", self.repo, *identity, *args], text=True
        ).strip()

    def shell(self, body: str) -> subprocess.CompletedProcess[str]:
        root = (
            f"CLAUDE_PLUGIN_ROOT='{ROOT}/plugins/skein'"
            if self.mirror == "claude"
            else f"SKILL_DIR='{self.skill}'"
        )
        call = f"{root}\n. '{self.skill}/lib/gauntlet-common.sh'\n{body}"
        return subprocess.run(
            # `eval` is how the Bash tool runs a call.
            ["bash", "-c", 'eval "$1"', "bash", call],
            cwd=self.repo,
            capture_output=True,
            text=True,
            check=False,
        )

    def ledger(self, target: str) -> Path:
        done = self.shell(f"gc_ledger_path '{target}' {self.mirror}")
        assert done.returncode == 0, done.stderr
        return Path(done.stdout.strip())

    def convergence(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [self.skill / "lib/convergence-ledger.sh", *args],
            cwd=self.repo,
            capture_output=True,
            text=True,
            check=False,
        )

    def write(self, target: str, head: str, state: str, legacy: bool = False) -> None:
        if state == "absent":
            return
        path = str(self.ledger(target))
        named = ("--ledger", path, "--target", target)
        scope = ("--review-base", self.base, "--review-head", head)
        done = self.convergence(
            "--init", *named, *scope, "--review-branch", "feature/widget"
        )
        assert done.returncode == 0, done.stderr
        if state == "terminal":
            counts = ("--count", "0", "--structural", "0", "--local", "0")
            tail = ("--quarantine", "0", "--unresolved", "0", "--pass-type", "full")
            self.convergence(*named, *counts, *tail)
        data = json.loads(Path(path).read_text())
        if state == "error":
            data["cap"] = "not a number"
        if legacy:
            del data["review_scope"]
        Path(path).write_text(json.dumps(data))

    def enter(self) -> subprocess.CompletedProcess[str]:
        return self.shell(
            f"canonical_target={TARGET}\n"
            f"resolved_base_oid={self.base}\nresolved_head_oid={self.new}\n"
            "review_branch=feature/widget\n"
            f"{_fence(self.mirror)}"
            'printf "%s\\n" "$auto_chain_ledger_rc" "$canonical_target" "$ledger_path"'
        )

    def scoped_target(self) -> str:
        scope = {
            "base_oid": self.base,
            "head_oid": self.new,
            "branch": "feature/widget",
        }
        compact = json.dumps(scope, separators=(",", ":"))
        done = self.shell(f"printf '%s' '{compact}' | gc_sha1")
        return f"{TARGET}:auto-scope:{done.stdout.strip()}"

    def check(self, target: str, state: str) -> None:
        ledger = self.ledger(target)
        before = ledger.read_bytes() if ledger.exists() else None
        done = self.enter()
        assert before is None or ledger.read_bytes() == before
        expected = RESULT[state]
        if expected is None:
            assert done.returncode == 1 and done.stdout == ""
            return
        assert done.returncode == 0, done.stderr
        code, selected, path = done.stdout.splitlines()
        assert (int(code), selected) == (expected, target)
        assert Path(path) == ledger
        stored = json.loads(Path(path).read_text())["review_scope"]
        assert (stored["base_oid"], stored["head_oid"]) == (self.base, self.new)
        # The text sends the reader to this call for the decision token.
        peek = self.convergence("--last-decision", "--ledger", path, "--target", target)
        assert peek.returncode == expected
        if state == "absent":
            assert peek.stdout.strip() == "no-rounds"


@pytest.fixture(params=sorted(MIRRORS))
def chain(request: pytest.FixtureRequest, tmp_path: Path) -> Chain:
    return Chain(tmp_path / "a repo", request.param)


@pytest.mark.parametrize("state", list(RESULT))
def test_a_ledger_at_the_same_scope_is_selected(chain: Chain, state: str) -> None:
    chain.write(TARGET, chain.new, state)
    chain.check(TARGET, state)


@pytest.mark.parametrize("scoped", list(RESULT))
@pytest.mark.parametrize("state", ["nonterminal", "terminal", "error"])
@pytest.mark.parametrize("scope", ["mismatched", "legacy"])
def test_a_ledger_at_another_scope_is_never_selected(
    chain: Chain, scope: str, state: str, scoped: str
) -> None:
    head = chain.old if scope == "mismatched" else chain.new
    chain.write(TARGET, head, state, legacy=scope == "legacy")
    before = chain.ledger(TARGET).read_bytes()
    target = chain.scoped_target()
    chain.write(target, chain.new, scoped)
    chain.check(target, scoped)
    assert chain.ledger(TARGET).read_bytes() == before


@pytest.mark.parametrize("state", ["nonterminal", "terminal"])
@pytest.mark.parametrize("field", ["base_oid", "head_oid", "branch", "no scope"])
def test_a_scope_keyed_ledger_with_another_scope_is_refused(
    chain: Chain, field: str, state: str
) -> None:
    """The file name holds the scope's hash, but only the stored scope proves it."""
    chain.write(TARGET, chain.old, "terminal")
    target = chain.scoped_target()
    chain.write(target, chain.new, state, legacy=field == "no scope")
    ledger = chain.ledger(target)
    if field != "no scope":
        data = json.loads(ledger.read_text())
        data["review_scope"][field] = "other" if field == "branch" else chain.old
        ledger.write_text(json.dumps(data))
    # The ledger is valid by itself, so the exit code alone does not refuse it.
    peek = chain.convergence("--last-decision", "--ledger", ledger, "--target", target)
    assert peek.returncode == RESULT[state]
    folder = chain.repo / ".gauntlet"
    before = {path: path.read_bytes() for path in folder.rglob("*") if path.is_file()}
    done = chain.enter()
    assert (done.returncode, done.stdout) == (1, "")
    assert done.stderr.splitlines()[-1] == (
        "review-gauntlet: the scope-keyed ledger holds a different review scope: "
        f"{ledger}"
    )
    after = {path: path.read_bytes() for path in folder.rglob("*") if path.is_file()}
    assert after == before


def test_a_refused_ledger_write_stops_the_call(chain: Chain) -> None:
    (chain.repo / "elsewhere").mkdir()
    (chain.repo / ".gauntlet").symlink_to("elsewhere")
    done = chain.enter()
    assert done.returncode == 1 and done.stdout == ""
    assert not list((chain.repo / "elsewhere").iterdir())
