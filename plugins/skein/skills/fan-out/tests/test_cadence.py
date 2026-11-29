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


ORIGIN_URL = "git@github.example:fork/project.git"
ORIGIN_REPO = "github.example/fork/project"
LOOKUP = ["git", "remote", "get-url", "--push", "--all", "origin"]
REPO_VIEW = [
    "gh",
    "repo",
    "view",
    "--json",
    "url",
    "--jq",
    '.url | sub("^https?://"; "")',
    "--",
    ORIGIN_URL,
]
PUSH_SUBCOMMAND = "push"
BRANCH_ONLY_ARGS = [PUSH_SUBCOMMAND, "--no-follow-tags", "--recurse-submodules=no"]
BASE_PUSH_ARGS = [*BRANCH_ONLY_ARGS, "origin", "refs/heads/main:refs/heads/main"]
TITLE = "Task with 'quotes', `backticks` and $literal text"


def run_option_two(tmp_path, worktree, **overrides):
    stubs = r"""
trace() { printf '%s\0' "$@" >> "$TRACE"; printf '\n' >> "$TRACE"; }
git() {
    trace git "$@"
    if [[ "$1" == "-C" ]]; then
        if [[ "$3" == "remote" ]]; then
            printf '%s\n' "$TASK_URL"
        else
            return "$TASK_STATUS"
        fi
    elif [[ "$1" == "remote" ]]; then
        printf '%s\n' "$ORIGIN_URL"
        return "$URL_STATUS"
    else
        return "$BASE_STATUS"
    fi
}
gh() {
    trace gh "$@"
    if [[ "$1" == "repo" ]]; then
        printf '%s\n' "$ORIGIN_REPO"
        return "$VIEW_STATUS"
    fi
    return "$PR_STATUS"
}
"""
    trace = tmp_path / "trace"
    result = subprocess.run(
        ["bash", "-c", stubs + option_two_commands(SKILL / "SKILL.md")],
        env={
            **os.environ,
            "TRACE": str(trace),
            "base_branch": "main",
            "task_branch": TASK_BRANCH,
            "worktree": str(worktree),
            "task_name": TITLE,
            "approved_task_slug": "1-task",
            "run_task_slug": "1-task",
            "run_base_branch": "main",
            "run_worktree": str(worktree),
            "run_task_branch": TASK_BRANCH,
            "GH_REPO": "github.example/upstream/project",
            "ORIGIN_URL": ORIGIN_URL,
            "ORIGIN_REPO": ORIGIN_REPO,
            "TASK_URL": ORIGIN_URL,
            "URL_STATUS": "0",
            "VIEW_STATUS": "0",
            "BASE_STATUS": "0",
            "TASK_STATUS": "0",
            "PR_STATUS": "0",
            **overrides,
        },
        capture_output=True,
        text=True,
        check=False,
        timeout=5,
    )
    calls = [call.split("\0") for call in trace.read_text().split("\0\n") if call]
    return result, calls


@pytest.mark.parametrize(
    ("base_ok", "task_ok", "pr_ok"), itertools.product((False, True), repeat=3)
)
def test_option_two_publication_requires_each_previous_step(
    tmp_path, base_ok, task_ok, pr_ok
):
    worktree = tmp_path / "task with spaces"
    result, calls = run_option_two(
        tmp_path,
        worktree,
        BASE_STATUS="0" if base_ok else "11",
        TASK_STATUS="0" if task_ok else "12",
        PR_STATUS="0" if pr_ok else "13",
    )
    assert calls[:3] == [LOOKUP, REPO_VIEW, ["git", *BASE_PUSH_ARGS]]
    task_ref = f"refs/heads/{TASK_BRANCH}"
    task_push_args = [*BRANCH_ONLY_ARGS, "-u", "origin", f"{task_ref}:{task_ref}"]
    assert calls[3:5] == (
        [
            ["git", "-C", str(worktree), *LOOKUP[1:]],
            ["git", "-C", str(worktree), *task_push_args],
        ]
        if base_ok
        else []
    )
    assert [call[:3] for call in calls[5:]] == (
        [["gh", "pr", "create"]] if base_ok and task_ok else []
    )
    assert result.returncode == next(
        (
            status
            for passed, status in [(base_ok, 11), (task_ok, 12), (pr_ok, 13)]
            if not passed
        ),
        0,
    )


@pytest.mark.parametrize(
    ("overrides", "steps"),
    [
        ({"URL_STATUS": "10"}, 1),
        ({"ORIGIN_URL": ""}, 1),
        ({"ORIGIN_URL": f"{ORIGIN_URL}\nhttps://other.example/fork/project"}, 1),
        ({"VIEW_STATUS": "10"}, 2),
        ({"ORIGIN_REPO": ""}, 2),
        ({"TASK_URL": ""}, 4),
        ({"TASK_URL": "https://other.example/fork/project"}, 4),
    ],
    ids=[
        "no-origin",
        "empty-url",
        "multiple-urls",
        "lookup-failed",
        "empty-repo",
        "missing-task-origin",
        "different-task-origin",
    ],
)
def test_option_two_requires_one_matching_push_destination(tmp_path, overrides, steps):
    worktree = tmp_path / "task"
    result, calls = run_option_two(tmp_path, worktree, **overrides)
    expected = [LOOKUP, REPO_VIEW, ["git", *BASE_PUSH_ARGS]]
    expected.append(["git", "-C", str(worktree), *LOOKUP[1:]])
    assert calls == expected[:steps]
    assert result.returncode != 0


@pytest.mark.parametrize(
    "report_kind",
    ["file", "missing", "directory", "fifo", "link", "dangling", "worktree-link"],
)
def test_option_two_pins_pr_repo_and_only_publishes_regular_local_report(
    tmp_path, report_kind
):
    worktree = tmp_path / "task with spaces"
    report = worktree / ".fan-out-result.md"
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / report.name).write_text("Outside the worker tree\n")
    if report_kind == "worktree-link":
        worktree.symlink_to(outside, target_is_directory=True)
    else:
        worktree.mkdir()
        if report_kind == "file":
            report.write_text("Worker report with `backticks` and $literal text\n")
        elif report_kind == "directory":
            report.mkdir()
        elif report_kind == "fifo":
            os.mkfifo(report)
        elif report_kind in {"link", "dangling"}:
            report.symlink_to(
                outside / (report.name if report_kind == "link" else "missing")
            )

    result, calls = run_option_two(tmp_path, worktree)
    assert result.returncode == 0
    body = (
        ["--body-file", str(report)]
        if report_kind == "file"
        else ["--body", "Fan-out task report omitted."]
    )
    assert calls[-1] == [
        "gh",
        "pr",
        "create",
        "--repo",
        ORIGIN_REPO,
        "--base",
        "main",
        "--head",
        TASK_BRANCH,
        "--title",
        f"Fan-out: {TITLE}",
        *body,
    ]
    assert ("Omitted the worker report" in result.stderr) == (report_kind != "file")


@pytest.mark.parametrize(
    ("approved_slug", "setup_slug"),
    [("1-task", "1-task"), ("2-unapproved", "1-task"), ("", "")],
    ids=["approved", "different-slug", "missing-slugs"],
)
@pytest.mark.parametrize(
    ("same_base", "same_path", "same_branch"),
    itertools.product((False, True), repeat=3),
)
def test_option_two_requires_an_approved_setup_record(
    tmp_path, approved_slug, setup_slug, same_base, same_path, same_branch
):
    worktree = tmp_path / "repo-fanout-1-task"
    result, calls = run_option_two(
        tmp_path,
        worktree,
        approved_task_slug=approved_slug,
        run_task_slug=setup_slug,
        run_base_branch="main" if same_base else "prior/base",
        run_worktree=str(worktree if same_path else tmp_path / "repo-fanout-2-task"),
        run_task_branch=TASK_BRANCH if same_branch else "fanout/prior-base-1-task",
    )
    assert result.returncode == 0
    if (
        approved_slug == setup_slug == "1-task"
        and same_base
        and same_path
        and same_branch
    ):
        assert calls[-1][:3] == ["gh", "pr", "create"]
    else:
        assert calls == [LOOKUP, REPO_VIEW, ["git", *BASE_PUSH_ARGS]]
        assert f"Skipped {TASK_BRANCH}" in result.stderr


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


def test_option_two_skips_leftover_worktree_from_an_earlier_run(repo, tmp_path):
    current_worktree = Path(setup(repo).stdout.strip())
    leftover = tmp_path / "repo-fanout-2-leftover"
    leftover_branch = "fanout/main-2-leftover"
    git(repo, "worktree", "add", "-b", leftover_branch, str(leftover))
    git(leftover, "commit", "--allow-empty", "-qm", "previous task")
    inventory = git(repo, "worktree", "list", "--porcelain")
    assert f"worktree {leftover}\n" in inventory
    assert f"branch refs/heads/{leftover_branch}" in inventory

    result, calls = run_option_two(
        tmp_path,
        leftover,
        task_branch=leftover_branch,
        approved_task_slug="2-leftover",
        run_worktree=str(current_worktree),
    )
    assert result.returncode == 0
    assert calls == [LOOKUP, REPO_VIEW, ["git", *BASE_PUSH_ARGS]]
    assert f"Skipped {leftover_branch}" in result.stderr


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
    git(repo, "config", f"branch.{TASK_BRANCH}.description", "task description")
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
    branch_config = git(repo, "config", "--local", "--list").splitlines()
    assert any(line.startswith(f"branch.{TASK_BRANCH}.") for line in branch_config) is (
        not merged
    )
    assert not worktree.exists()
    assert not state.exists()


@pytest.mark.parametrize("change", ["advance", "delete", "swap-during-check"])
def test_cleanup_compares_tip_at_delete(repo, change):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "unmerged")
    unmerged = git(worktree, "rev-parse", "HEAD")
    base = git(repo, "rev-parse", "HEAD")
    if change != "swap-during-check":
        git(worktree, "reset", "--hard", base)
    git(repo, "config", f"branch.{TASK_BRANCH}.description", "task description")
    state = repo / ".fan-out-state.json"
    state.write_text(json.dumps({"repo_root": str(repo), "agents": []}))
    race = r"""
git() {
    if [[ "${3-} ${4-}" != "merge-base --is-ancestor" ]]; then
        command git "$@"
    elif [[ "$CHANGE" == swap-during-check ]]; then
        command git -C "$2" update-ref "$TASK_REF" "$BASE" || return $?
        local result=0
        command git "$@" || result=$?
        command git -C "$2" update-ref "$TASK_REF" "$UNMERGED" || return $?
        return "$result"
    else
        command git "$@" || return $?
        if [[ "$CHANGE" == advance ]]; then
            command git -C "$2" update-ref "$TASK_REF" "$UNMERGED"
        else
            command git -C "$2" update-ref -d "$TASK_REF"
        fi
    fi
}
export -f git
bash "$1" cleanup "$2"
[[ ! -e "$2" ]] || exit 1
if [[ "$CHANGE" != delete ]]; then
    [[ "$(command git -C "$REPO" rev-parse --verify "$TASK_REF")" == "$UNMERGED" ]] || exit 1
else
    ! command git -C "$REPO" show-ref --verify --quiet "$TASK_REF" || exit 1
fi
[[ "$(command git -C "$REPO" config "branch.${TASK_REF#refs/heads/}.description")" == 'task description' ]]
"""
    result = subprocess.run(
        ["bash", "-ec", race, "bash", SKILL / "fan-out.sh", state],
        env={
            **os.environ,
            "CHANGE": change,
            "REPO": str(repo),
            "TASK_REF": f"refs/heads/{TASK_BRANCH}",
            "BASE": base,
            "UNMERGED": unmerged,
        },
        check=False,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr


def test_cleanup_keeps_branch_when_worktree_removal_fails(repo):
    worktree = Path(setup(repo).stdout.strip())
    git(repo, "worktree", "lock", str(worktree))
    state = repo / ".fan-out-state.json"
    state.write_text(json.dumps({"repo_root": str(repo), "agents": []}))

    subprocess.run(
        ["bash", str(SKILL / "fan-out.sh"), "cleanup", state],
        capture_output=True,
        text=True,
        check=True,
    )

    assert git(worktree, "symbolic-ref", "HEAD") == f"refs/heads/{TASK_BRANCH}"
    assert git(worktree, "rev-parse", "HEAD") == git(repo, "rev-parse", "HEAD")
