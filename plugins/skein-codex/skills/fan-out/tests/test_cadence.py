import itertools
import json
import os
import re
import subprocess
from pathlib import Path

import pytest

SKILL = Path(__file__).resolve().parents[1]
PUSH_LIB = SKILL.parents[3] / "tests/parity/push-lib.sh"
TASK_BRANCH = "fanout/main-1-task"


def option_two_commands(skill):
    option = subprocess.run(
        ["bash", "-c", 'source "$1" && option2_region "$2"', "bash", PUSH_LIB, skill],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return "\n".join(re.findall(r"```bash\n(.*?)\n```", option, re.DOTALL))


def test_option_two_commands_exclude_unrelated_blocks_before_next_heading(tmp_path):
    skill = tmp_path / "SKILL.md"
    skill.write_text(
        "For option 2 (PRs): do these two steps.\n"
        "```bash\nfirst\n```\n\n"
        "Then do the second step.\n"
        "```bash\nsecond\n```\n\n"
        "This paragraph ends the option.\n\n"
        "An unrelated example follows.\n"
        "```bash\noutside\n```\n"
        "### Next heading\n"
    )
    assert option_two_commands(skill) == "first\nsecond"


@pytest.mark.parametrize(
    ("base_ok", "task_ok", "pr_ok"), itertools.product((False, True), repeat=3)
)
def test_option_two_publication_requires_each_previous_step(base_ok, task_ok, pr_ok):
    commands = option_two_commands(SKILL / "SKILL.md")
    stubs = """
git() {
    if [[ "$1" == "-C" ]]; then
        echo task
        return "$TASK_STATUS"
    fi
    echo base
    printf '<%s>\\n' "$@" >&2
    return "$BASE_STATUS"
}
gh() {
    echo pr
    return "$PR_STATUS"
}
"""
    result = subprocess.run(
        ["bash", "-c", stubs + commands],
        env={
            **os.environ,
            "base_branch": "base",
            "task_branch": "task",
            "worktree": "worktree",
            "task_name": "Task",
            "BASE_STATUS": "0" if base_ok else "11",
            "TASK_STATUS": "0" if task_ok else "12",
            "PR_STATUS": "0" if pr_ok else "13",
        },
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.stderr.splitlines() == ["<push>", "<origin>", "<base>"]
    assert result.stdout.splitlines() == [
        "base",
        *(["task"] if base_ok else []),
        *(["pr"] if base_ok and task_ok else []),
    ]
    assert result.returncode == next(
        (
            status
            for passed, status in [(base_ok, 11), (task_ok, 12), (pr_ok, 13)]
            if not passed
        ),
        0,
    )


def test_option_two_pr_passes_title_and_report_path_as_single_arguments(tmp_path):
    worktree = tmp_path / "task with spaces"
    worktree.mkdir()
    report = worktree / ".fan-out-result.md"
    report.write_text("Worker report with `backticks` and $literal text\n")
    title = "Task with 'quotes', `backticks` and $literal text"
    stubs = """
git() { return 0; }
gh() { printf '%s\\0' "$@"; }
"""
    result = subprocess.run(
        ["bash", "-c", stubs + option_two_commands(SKILL / "SKILL.md")],
        env={
            **os.environ,
            "base_branch": "base",
            "task_branch": "task",
            "worktree": str(worktree),
            "task_name": title,
        },
        capture_output=True,
        text=True,
        check=True,
    )
    assert result.stdout.removesuffix("\0").split("\0") == [
        "pr",
        "create",
        "--base",
        "base",
        "--head",
        "task",
        "--title",
        f"Fan-out: {title}",
        "--body-file",
        str(report),
    ]


def git(repo, *args):
    return subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, text=True, check=True
    ).stdout.strip()


@pytest.fixture
def repo(tmp_path):
    root = tmp_path / "repo"
    root.mkdir()
    git(root, "init", "-q", "-b", "main")
    git(root, "config", "user.name", "Fixture")
    git(root, "config", "user.email", "fixture@example.invalid")
    git(root, "config", "commit.gpgsign", "false")
    git(root, "config", "tag.gpgsign", "false")
    git(root, "commit", "--allow-empty", "-qm", "base")
    return root


def setup(repo):
    return subprocess.run(
        ["bash", str(SKILL / "fan-out.sh"), "setup", "main", "1-task", repo],
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
        capture_output=True,
        text=True,
        check=True,
    )


@pytest.mark.parametrize(
    ("task_tag", "base_tag"), itertools.product((False, True), repeat=2)
)
@pytest.mark.parametrize("merged", [False, True])
def test_setup_counts_commits_on_local_heads(repo, task_tag, base_tag, merged):
    # Covers only ref resolution against same-named tags and the reset target.
    # The warning's wording, fresh-branch silence and both mirrors are owned by
    # tests/parity/test-fanout-branch-guard.sh.
    base = git(repo, "rev-parse", "HEAD")
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "task")
    tip = git(worktree, "rev-parse", "HEAD")
    git(repo, "worktree", "remove", str(worktree))
    if merged:
        git(repo, "merge", "--ff-only", f"refs/heads/{TASK_BRANCH}")
    if task_tag:
        git(repo, "tag", TASK_BRANCH, base)
    if base_tag:
        git(repo, "tag", "main", base if merged else tip)

    result = setup(repo)
    assert (tip in result.stderr) is not merged
    assert git(worktree, "rev-parse", "HEAD") == (tip if merged else base)


@pytest.mark.parametrize("upstream", [None, "behind", "at-tip"])
@pytest.mark.parametrize("merged", [False, True])
def test_cleanup_uses_checked_out_base_regardless_of_tracking(repo, upstream, merged):
    base = git(repo, "rev-parse", "HEAD")
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "task")
    tip = git(worktree, "rev-parse", "HEAD")
    if upstream:
        git(repo, "branch", "upstream", tip if upstream == "at-tip" else base)
        git(repo, "branch", "--set-upstream-to=upstream", TASK_BRANCH)
    if merged:
        git(repo, "merge", "--ff-only", f"refs/heads/{TASK_BRANCH}")
    state = repo / ".fan-out-state.json"
    state.write_text(json.dumps({"repo_root": str(repo), "agents": []}))

    subprocess.run(
        ["bash", str(SKILL / "fan-out.sh"), "cleanup", state],
        capture_output=True,
        text=True,
        check=True,
    )

    assert git(repo, "branch", "--list", TASK_BRANCH) == ("" if merged else TASK_BRANCH)
    assert not worktree.exists()
    assert not state.exists()
