import hashlib
import itertools
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SKILL = Path(__file__).resolve().parents[1]
SCRIPT = SKILL / "fan-out.sh"
TASK_SLUG = "1-task"
TASK_BRANCH = "fanout/main-1-task"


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


def fanout(repo, *args, env=None, check=True, script=SCRIPT):
    return subprocess.run(
        ["bash", script, *args],
        cwd=repo,
        env=env,
        capture_output=True,
        text=True,
        check=check,
    )


def record_file(repo, slug=TASK_SLUG):
    return repo / ".git" / "skein-fanout" / f"{slug}.rec"


def setup(repo):
    return fanout(
        repo,
        "setup",
        TASK_SLUG,
        repo,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    )


@pytest.fixture
def publication(repo, tmp_path):
    origin = tmp_path / "bare origin"
    git(repo, "init", "--bare", "-q", str(origin))
    git(repo, "remote", "add", "origin", str(tmp_path / "fetch-only"))
    git(repo, "remote", "set-url", "--push", "origin", str(origin))
    plan = repo / "tasks.md"
    plan.write_text("## Implementation Checklist\n- [ ] Task: owner's review; next\n")
    worktree = Path(
        fanout(
            repo,
            "setup",
            "--plan",
            plan,
            "--task-id",
            "1",
            "--plan-sha256",
            hashlib.sha256(plan.read_bytes()).hexdigest(),
            repo,
        ).stdout.strip()
    )
    slug = "1-task-owner-s-review-next"
    branch = f"fanout/main-{slug}"
    git(worktree, "commit", "--allow-empty", "-qm", "worker result")
    tip = git(repo, "rev-parse", f"refs/heads/{branch}")
    return origin, worktree, slug, branch, tip


@pytest.fixture
def trace(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    log = tmp_path / "calls.jsonl"
    stub = (
        f"#!{sys.executable}\n"
        + r"""
import json
import os
import sys

tool = os.path.basename(sys.argv[0])
args = sys.argv[1:]
command = args[2:] if args[:1] == ["-C"] else args
step = ""
if tool == "gh":
    step = "repo lookup" if args[:2] == ["repo", "view"] else "PR creation"
elif command[:2] == ["remote", "get-url"]:
    step = "URL lookup"
elif command[:1] == ["push"]:
    step = "base push" if command[-1].startswith("refs/heads/") else "task push"
with open(os.environ["CALL_LOG"], "a") as f:
    f.write(json.dumps([step, os.getcwd(), tool, args]) + "\n")
if step and step == os.environ.get("FAIL_STEP"):
    sys.exit(47)
if step == "URL lookup" and os.environ.get("EMPTY_URL"):
    sys.stdout.write(os.environ["EMPTY_URL"].replace("no output", ""))
    sys.exit(0)
if tool == "gh":
    if step == "repo lookup":
        print(os.environ.get("ORIGIN_REPO", "example.invalid/owner/project"))
    sys.exit(0)
git = os.environ["REAL_GIT"]
os.execv(git, [git, *args])
"""
    )
    for tool in ("git", "gh"):
        path = bin_dir / tool
        path.write_text(stub)
        path.chmod(0o755)

    env = {
        **os.environ,
        "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
        "CALL_LOG": str(log),
        "REAL_GIT": shutil.which("git"),
    }

    def calls():
        return (
            [json.loads(line) for line in log.read_text().splitlines()]
            if log.exists()
            else []
        )

    return env, calls


def test_inventory_recovers_only_live_current_base_records(repo, tmp_path):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    live_tip = git(worktree, "rev-parse", "HEAD")
    git(repo, "switch", "-c", "other")
    fanout(
        repo,
        "setup",
        "2-other",
        repo,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    )
    git(repo, "switch", "main")
    removed = fanout(
        repo,
        "setup",
        "3-gone",
        repo,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    ).stdout.strip()
    git(repo, "worktree", "remove", removed)
    git(repo, "branch", "-D", "fanout/main-3-gone")
    leftover = tmp_path / "repo-fanout-4-leftover"
    git(repo, "worktree", "add", "-b", "fanout/main-4-leftover", str(leftover))

    inventory = fanout(repo, "inventory")
    assert inventory.stdout.splitlines() == [
        f"{TASK_SLUG}\t{TASK_BRANCH}\t{worktree}\t{live_tip}\tmain"
    ]
    assert "Skipped 2-other (base other)" in inventory.stderr
    assert "Skipped 3-gone (branch missing)" in inventory.stderr
    for slug, reason in [
        ("2-other", "does not match the current branch"),
        ("3-gone", "task branch is missing"),
        ("4-leftover", "missing or invalid run record"),
    ]:
        result = fanout(repo, "publish", slug, live_tip, check=False)
        assert result.returncode == 1
        assert reason in result.stderr


def test_publish_uses_main_checkout_and_pinned_argv(repo, publication, trace):
    origin, worktree, slug, branch, tip = publication
    env, calls = trace
    base = git(repo, "rev-parse", "HEAD")
    report = worktree / ".fan-out-result.md"
    report.write_text("Summary\n")
    git(repo, "tag", "annotated", "-m", "never push this", base)
    git(repo, "config", "push.followTags", "true")
    git(repo, "config", "push.recurseSubmodules", "on-demand")
    git(repo, "config", f"branch.{branch}.description", "preserved")
    assert fanout(repo, "inventory").stdout.split("\t")[3] == tip

    result = fanout(repo, "publish", slug, tip, env=env)
    journal = calls()
    assert all(Path(cwd).resolve() == repo.resolve() for _, cwd, _, _ in journal)
    assert all(
        Path(args[1]).resolve() == repo.resolve()
        for _, _, tool, args in journal
        if tool == "git" and args[:1] == ["-C"]
    )
    assert [step for step, _, _, _ in journal if step] == [
        "URL lookup",
        "repo lookup",
        "base push",
        "task push",
        "PR creation",
    ]
    logged_args = {step: args for step, _, _, args in journal if step}
    assert logged_args["repo lookup"][-2:] == ["--", str(origin)]
    push_flags = [
        "push",
        "--no-follow-tags",
        "--recurse-submodules=no",
        "--",
        str(origin),
    ]
    assert logged_args["base push"] == [*push_flags, "refs/heads/main:refs/heads/main"]
    assert logged_args["task push"] == [*push_flags, f"{tip}:refs/heads/{branch}"]
    assert logged_args["PR creation"] == [
        "pr",
        "create",
        "--repo",
        "example.invalid/owner/project",
        "--base",
        "main",
        "--head",
        branch,
        "--title",
        "Fan-out: Task: owner's review; next",
        "--body-file",
        str(report),
    ]
    assert git(origin, "rev-parse", "refs/heads/main") == base
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip
    assert git(origin, "tag", "--list") == ""
    assert git(repo, "config", "--get-regexp", f"^branch[.]{branch}[.]") == (
        f"branch.{branch}.description preserved"
    )
    assert result.stdout == f"{branch}\tpushed\n"


def test_publish_does_not_read_worker_git_metadata(repo, publication, trace):
    origin, worktree, slug, branch, tip = publication
    env, _ = trace
    (worktree / ".git").write_text("gitdir: missing-git-directory\n")
    assert fanout(repo, "publish", slug, tip, env=env).stdout == f"{branch}\tpushed\n"
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip


@pytest.mark.parametrize(
    "report_kind", ["missing", "symlink", "directory", "worktree-symlink"]
)
def test_publish_omits_unsafe_report(repo, tmp_path, publication, trace, report_kind):
    _, worktree, slug, _, tip = publication
    env, calls = trace
    report = worktree / ".fan-out-result.md"
    if report_kind == "symlink":
        target = tmp_path / "report"
        target.write_text("external data")
        report.symlink_to(target)
    elif report_kind == "directory":
        report.mkdir()
    elif report_kind == "worktree-symlink":
        moved = worktree.with_name("moved")
        worktree.rename(moved)
        (moved / report.name).write_text("external data")
        worktree.symlink_to(moved, target_is_directory=True)
    result = fanout(repo, "publish", slug, tip, env=env)
    assert "Omitted the worker report" in result.stderr
    assert calls()[-1][-1][-2:] == ["--body", "Fan-out task report omitted."]


@pytest.mark.parametrize(
    "failure", ["URL lookup", "repo lookup", "base push", "task push", "PR creation"]
)
def test_publish_aborts_at_first_failed_step(repo, publication, trace, failure):
    _, _, slug, _, tip = publication
    env, calls = trace
    result = fanout(
        repo, "publish", slug, tip, env={**env, "FAIL_STEP": failure}, check=False
    )
    assert result.returncode == 1
    assert failure.replace("repo lookup", "repository lookup") in result.stderr
    steps = ["URL lookup", "repo lookup", "base push", "task push", "PR creation"]
    assert [step for step, _, _, _ in calls() if step] == steps[
        : steps.index(failure) + 1
    ]
    assert "pushed" not in result.stdout


@pytest.mark.parametrize(
    ("case", "message"),
    [
        ("other-base", "does not match the current branch"),
        ("detached", "does not match the current branch"),
        ("moved", "task tip moved"),
        ("missing", "missing or invalid run record"),
        ("deleted-branch", "task branch is missing"),
        ("two-urls", "exactly one origin push URL"),
        ("newline-url", "exactly one origin push URL"),
        ("trailing-newline-url", "exactly one origin push URL"),
        ("empty-url", "exactly one origin push URL"),
        ("no-url-output", "exactly one origin push URL"),
        ("empty-origin-repo", "empty or invalid origin repository"),
        ("empty-slug", "requires <slug>"),
        ("empty-oid", "requires <slug>"),
        ("from-worker", "main checkout root"),
    ],
)
def test_publish_rejects_unapproved_inputs(repo, publication, trace, case, message):
    origin, worktree, slug, branch, tip = publication
    env, calls = trace
    cwd = repo
    if case == "other-base":
        git(repo, "switch", "-c", "other")
    elif case == "detached":
        git(repo, "switch", "--detach")
    elif case == "moved":
        git(worktree, "commit", "--allow-empty", "-qm", "new worker tip")
    elif case == "missing":
        record_file(repo, slug).unlink()
    elif case == "deleted-branch":
        git(repo, "worktree", "remove", str(worktree))
        git(repo, "branch", "-D", branch)
    elif case == "two-urls":
        git(repo, "config", "--add", "remote.origin.pushurl", str(origin) + "-second")
    elif case in {"newline-url", "trailing-newline-url"}:
        value = {
            "newline-url": f"{origin}\nother",
            "trailing-newline-url": f"{origin}\n",
        }[case]
        git(repo, "config", "remote.origin.pushurl", value)
    elif case in {"empty-url", "no-url-output"}:
        env["EMPTY_URL"] = "\n" if case == "empty-url" else "no output"
    elif case == "empty-origin-repo":
        env["ORIGIN_REPO"] = ""
    elif case == "empty-slug":
        slug = ""
    elif case == "empty-oid":
        tip = ""
    elif case == "from-worker":
        cwd = worktree

    result = fanout(cwd, "publish", slug, tip, env=env, check=False)
    assert result.returncode == 1
    assert message in result.stderr
    assert not any(
        step in {"base push", "task push", "PR creation"} for step, *_ in calls()
    )
    assert git(origin, "for-each-ref") == ""


@pytest.mark.parametrize("key", ["slug", "base", "branch", "worktree", "title"])
@pytest.mark.parametrize("value", ["", "unexpected", None])
def test_invalid_run_record_is_skipped(repo, publication, key, value):
    _, _, slug, _, tip = publication
    if key == "title" and value == "unexpected":
        value = "unexpected\tcontrol"
    path = record_file(repo, slug)
    path.write_text(
        "".join(
            line
            if not line.startswith(key + "=")
            else (f"{key}={value}\n" if value is not None else "")
            for line in path.read_text().splitlines(keepends=True)
        )
    )
    inventory = fanout(repo, "inventory")
    assert inventory.stdout == ""
    assert "invalid run record" in inventory.stderr
    result = fanout(repo, "publish", slug, tip, check=False)
    assert result.returncode == 1
    assert "missing or invalid run record" in result.stderr


def test_setup_and_publish_treat_base_branch_as_data(repo, publication, trace):
    origin, _, _, _, _ = publication
    env, calls = trace
    base = "owner's;draft"
    git(repo, "switch", "-c", base)
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    inventory = fanout(repo, "inventory")
    slug, branch, _, tip, actual_base = inventory.stdout.strip().split("\t")
    assert actual_base == base
    assert f"base={base}\n" in record_file(repo).read_text()
    fanout(repo, "publish", slug, tip, env=env)
    assert git(origin, "rev-parse", f"refs/heads/{base}") == git(
        repo, "rev-parse", "HEAD"
    )
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip
    assert calls()[-1][-1][4:6] == ["--base", base]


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
    assert record_file(repo).exists() is (not merged)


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
