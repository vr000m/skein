import hashlib
import itertools
import json
import os
import re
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
def repo(tmp_path, monkeypatch):
    # Submodule clones have their own Git config, but inherit this environment.
    monkeypatch.setenv("GIT_AUTHOR_NAME", "Fixture")
    monkeypatch.setenv("GIT_AUTHOR_EMAIL", "fixture@example.invalid")
    monkeypatch.setenv("GIT_COMMITTER_NAME", "Fixture")
    monkeypatch.setenv("GIT_COMMITTER_EMAIL", "fixture@example.invalid")
    root = tmp_path / "repo"
    root.mkdir()
    git(root, "init", "-q", "-b", "main")
    git(root, "config", "commit.gpgsign", "false")
    git(root, "config", "tag.gpgsign", "false")
    # Prevent a detached maintenance process from removing its lock during copytree.
    git(root, "config", "maintenance.auto", "false")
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


@pytest.fixture
def versioned_git(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    stub = bin_dir / "git"
    stub.write_text("""#!/usr/bin/env bash
printf '%s\\n' "$*" >>"$GIT_CALLS"
if [[ $# -eq 1 && "$1" == --version ]]; then
    printf '%s\\n' "$GIT_VERSION_OUTPUT"
    exit 0
fi
case "$GIT_VERSION_OUTPUT" in
    'git version 2.9.'*|'git version 2.35.'*)
        if [[ " $* " == *' worktree list --porcelain -z '* ]]; then
            echo 'error: unknown switch z' >&2
            exit 129
        fi
        ;;
esac
exec "$REAL_GIT" "$@"
""")
    stub.chmod(0o755)
    calls = tmp_path / "git-calls"
    env = {
        **os.environ,
        "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
        "REAL_GIT": shutil.which("git"),
        "GIT_CALLS": str(calls),
    }
    return env, calls


@pytest.mark.parametrize(
    "version,accepted",
    [
        ("git version 2.9.5", False),
        ("git version 2.35.9", False),
        ("git version 2.36.0", True),
        ("git version 2.39.3 (Apple Git-146)", True),
        ("git version 2.40.0.windows.1", True),
        ("git version 2.37.0-rc1", True),
        ("unparsable version", False),
    ],
)
def test_inventory_git_floor(repo, versioned_git, version, accepted):
    env, calls = versioned_git
    result = fanout(
        repo, "inventory", env={**env, "GIT_VERSION_OUTPUT": version}, check=False
    )
    assert result.stdout == ""
    if accepted:
        assert result.returncode == 0, result.stderr
        assert result.stderr == ""
        assert calls.read_text().splitlines()[0] == "--version"
    else:
        assert result.returncode == 1
        assert "Git 2.36" in result.stderr
        assert "cannot locate main checkout" not in result.stderr
        assert calls.read_text().splitlines() == ["--version"]


@pytest.mark.parametrize("command", ["tasks", "--help"])
def test_git_floor_does_not_apply_to_tasks_or_help(repo, versioned_git, command):
    plan = repo / "tasks.md"
    plan.write_text("## Implementation Checklist\n- [ ] Task\n")
    env, calls = versioned_git
    args = ["--plan", plan, repo] if command == "tasks" else []
    result = fanout(
        repo, command, *args, env={**env, "GIT_VERSION_OUTPUT": "git version 2.9.5"}
    )
    if command == "tasks":
        assert result.stdout == "1\t1-task\tTask\n"
    else:
        assert result.stdout.startswith("Usage: fan-out.sh")
    assert not calls.exists()


@pytest.mark.parametrize(
    "doc",
    ["README.md", "AGENTS.md", "docs/decisions/20261128-no-push-before-the-gate.md"],
)
def test_documented_git_floor_matches_script(doc):
    floor = re.search(
        r'^\s*local -r floor="(\d+\.\d+)"$', SCRIPT.read_text(), re.MULTILINE
    )
    assert floor is not None, "Missing script Git floor"
    document = SKILL.parents[3] / doc
    versions = set(
        re.findall(
            r"\b(?:needs|requires) Git (\d+\.\d+) or newer\b", document.read_text()
        )
    )
    assert versions == {floor[1]}, (
        f"{doc} must state Git {floor[1]} or newer, found floors {sorted(versions)}"
    )


def record_file(repo, slug=TASK_SLUG, branch=None):
    common = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir"))
    key = (branch or f"fanout/main-{slug}").removeprefix("fanout/")
    return common / "skein-fanout" / f"{key}.rec"


def setup(repo):
    return fanout(
        repo,
        "setup",
        TASK_SLUG,
        repo,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    )


def cleanup_state(checkout, primary, *worktrees):
    state = checkout / ".fan-out-state.json"
    state.write_text(
        json.dumps(
            {
                "repo_root": str(primary),
                "agents": [{"worktree": str(path)} for path in worktrees],
            }
        )
    )
    return state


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
import subprocess
import sys
from pathlib import Path

tool = os.path.basename(sys.argv[0])
args = sys.argv[1:]
command = args[2:] if args[:1] == ["-C"] else args
step = ""
if tool == "gh":
    step = {
        ("repo", "view"): "repo lookup",
        ("pr", "list"): "PR lookup",
        ("pr", "create"): "PR creation",
    }[tuple(args[:2])]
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
        if os.environ.get("PINNED_URL") and args[-1] != os.environ["PINNED_URL"]:
            sys.exit("wrong repository pinned")
        if os.environ.get("CHANGE_PUSH_URL"):
            subprocess.run(
                [os.environ["REAL_GIT"], "remote", "set-url", "--push", "origin",
                 os.environ["CHANGE_PUSH_URL"]],
                check=True,
            )
        print(os.environ.get("ORIGIN_REPO", "example.invalid/owner/project"))
    else:
        pr_store = Path(os.environ["PR_STORE"])
        prs = json.loads(pr_store.read_text()) if pr_store.exists() else []
        pr = [args[args.index(flag) + 1] for flag in ("--repo", "--head")]
        base = args[args.index("--base") + 1] if "--base" in args else None
        matches = [
            row for row in prs
            if row[:2] == pr and (base is None or base == row[2]) and row[3] == "open"
        ]
        if step == "PR lookup":
            print(os.environ.get("PR_LOOKUP_OUTPUT", json.dumps(any(not row[4] for row in matches))))
        elif any(not row[4] for row in matches):
            sys.exit("PR already open")
        else:
            pr_store.write_text(json.dumps([*prs, [*pr, base, "open", False]]))
    sys.exit(0)
git = os.environ["REAL_GIT"]
if command[:1] == ["merge"] and command[1:] != ["--abort"]:
    outcome = os.environ.get("MERGE_OUTCOME")
    if outcome == "pending":
        os.execv(git, [git, "merge", "--no-ff", "--no-commit", "--", args[-1]])
    if outcome == "pending-after-commit":
        subprocess.run([git, *args], check=True)
        marker = subprocess.check_output(
            [git, "rev-parse", "--git-path", "MERGE_HEAD"], text=True
        ).strip()
        Path(marker).write_text(args[-1] + "\n")
        sys.exit(0)
    if outcome == "squashed":
        os.execv(git, [git, "merge", "--quiet", "--squash", "--", args[-1]])
    if outcome == "unrelated":
        os.execv(git, [git, "commit", "--allow-empty", "-qm", "unrelated commit"])
if command[:1] == ["merge"] and os.environ.get("ADVANCE_MERGE_REF"):
    subprocess.run(
        [git, "update-ref", os.environ["ADVANCE_MERGE_REF"], os.environ["NEW_TIP"]],
        check=True,
    )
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
        "PR_STORE": str(tmp_path / "prs.json"),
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
        ("2-other", "missing or invalid run record"),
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
        "URL lookup",
        "base push",
        "URL lookup",
        "task push",
        "PR lookup",
        "PR creation",
    ]
    logged_args = {step: args for step, _, _, args in journal if step}
    assert logged_args["repo lookup"][-2:] == ["--", str(origin)]
    push_flags = [
        "push",
        "--no-follow-tags",
        "--recurse-submodules=no",
        "--",
        "origin",
    ]
    assert logged_args["base push"] == [*push_flags, "refs/heads/main:refs/heads/main"]
    assert logged_args["task push"] == [*push_flags, f"{tip}:refs/heads/{branch}"]
    assert logged_args["PR lookup"][:10] == [
        "pr",
        "list",
        "--repo",
        "example.invalid/owner/project",
        "--head",
        branch,
        "--state",
        "open",
        "--base",
        "main",
    ]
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


@pytest.mark.parametrize(
    "existing",
    ["none", "matching", "other-base", "other-repo", "other-head", "closed", "fork"],
)
def test_publish_idempotency_requires_matching_open_pr(
    repo, publication, trace, existing
):
    _, _, slug, branch, tip = publication
    env, calls = trace
    row = ["example.invalid/owner/project", branch, "main", "open", False]
    if existing == "other-base":
        row[2] = "integration"
    elif existing == "other-repo":
        row[0] = "example.invalid/owner/other"
    elif existing == "other-head":
        row[1] = "fanout/other"
    elif existing == "closed":
        row[3] = "closed"
    elif existing == "fork":
        row[4] = True
    store = Path(env["PR_STORE"])
    store.write_text(json.dumps([] if existing == "none" else [row]))

    result = fanout(repo, "publish", slug, tip, env=env)
    matched = existing == "matching"
    assert result.stdout == f"{branch}\t" + (
        "already-published\n" if matched else "pushed\n"
    )
    assert any(step == "PR creation" for step, *_ in calls()) is (not matched)
    assert json.loads(store.read_text())[-1] == [
        "example.invalid/owner/project",
        branch,
        "main",
        "open",
        False,
    ]


def test_publish_reports_creation_failure_for_approved_base(repo, publication, trace):
    _, _, slug, branch, tip = publication
    env, calls = trace
    Path(env["PR_STORE"]).write_text(
        json.dumps(
            [["example.invalid/owner/project", branch, "integration", "open", False]]
        )
    )
    result = fanout(
        repo, "publish", slug, tip, env={**env, "FAIL_STEP": "PR creation"}, check=False
    )
    assert result.returncode == 1
    assert result.stdout == ""
    assert f"PR creation failed for {branch} into main" in result.stderr
    assert calls()[-1][0] == "PR creation"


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
    "failure",
    ["URL lookup", "repo lookup", "base push", "task push", "PR lookup", "PR creation"],
)
def test_publish_aborts_at_first_failed_step(repo, publication, trace, failure):
    _, _, slug, _, tip = publication
    env, calls = trace
    result = fanout(
        repo, "publish", slug, tip, env={**env, "FAIL_STEP": failure}, check=False
    )
    assert result.returncode == 1
    assert failure.replace("repo lookup", "repository lookup") in result.stderr
    steps = [
        "URL lookup",
        "repo lookup",
        "URL lookup",
        "base push",
        "URL lookup",
        "task push",
        "PR lookup",
        "PR creation",
    ]
    assert [step for step, _, _, _ in calls() if step] == steps[
        : steps.index(failure) + 1
    ]
    assert "pushed" not in result.stdout


@pytest.mark.parametrize(
    ("case", "message"),
    [
        ("other-base", "missing or invalid run record"),
        ("detached", "check out a base branch"),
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
        ("from-worker", "missing or invalid run record"),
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


@pytest.mark.parametrize("key", ["v", "slug", "base", "branch", "worktree", "title"])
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
    if key == "v":
        assert "unsupported run record version" in inventory.stderr
    result = fanout(repo, "publish", slug, tip, check=False)
    assert result.returncode == 1
    assert "missing or invalid run record" in result.stderr
    original = path.read_bytes()
    cleanup = fanout(repo, "cleanup")
    assert "remove manually with: rm -f -- " in cleanup.stderr
    assert path.read_bytes() == original
    assert git(repo, "rev-parse", f"refs/heads/fanout/main-{slug}") == tip


def test_cleanup_reports_exact_commands_for_each_refused_path(repo, tmp_path):
    worktree = Path(setup(repo).stdout.strip())
    git(repo, "worktree", "remove", str(worktree))
    record = record_file(repo)
    original = record.read_bytes()
    target = tmp_path / "target"
    target.write_bytes(original)
    record.unlink()
    record.symlink_to(target)
    directory = record.with_name("other record.rec")
    directory.mkdir()
    (directory / "data").write_text("unexpected")
    hidden = record.with_name(".hidden.rec")
    hidden.write_text("invalid")

    result = fanout(repo, "cleanup")
    instructions = [
        line.split("remove manually with: ", 1)[1]
        for line in result.stderr.splitlines()
        if "remove manually with: " in line
    ]
    assert len(instructions) == 3
    commands = [
        subprocess.check_output(
            ["bash", "-c", 'rm() { printf "%s\\0" "$@"; }; ' + instruction]
        )
        .decode()
        .split("\0")[:-1]
        for instruction in instructions
    ]
    assert sorted(commands) == sorted(
        [
            ["-f", "--", str(record)],
            ["-ri", "--", str(directory)],
            ["-f", "--", str(hidden)],
        ]
    )
    assert record.is_symlink()
    assert target.read_bytes() == original
    assert (directory / "data").read_text() == "unexpected"
    assert hidden.read_text() == "invalid"
    assert git(repo, "branch", "--list", TASK_BRANCH) == TASK_BRANCH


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
    assert f"base={base}\n" in record_file(repo, branch=branch).read_text()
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
def test_cleanup_uses_recorded_base_regardless_of_tracking(repo, upstream, merged):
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
    state = cleanup_state(repo, repo, worktree)

    fanout(repo, "cleanup", state)

    assert git(repo, "branch", "--list", TASK_BRANCH) == ("" if merged else TASK_BRANCH)
    branch_config = git(repo, "config", "--local", "--list").splitlines()
    assert any(line.startswith(f"branch.{TASK_BRANCH}.") for line in branch_config) is (
        not merged
    )
    assert not worktree.exists()
    assert not state.exists()
    assert record_file(repo).exists() is (not merged)


@pytest.mark.parametrize("mode", ["state", "records"])
@pytest.mark.parametrize("base_state", ["unmerged", "merged", "missing"])
def test_cleanup_checks_recorded_base_from_another_branch(repo, base_state, mode):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    record = record_file(repo)
    git(repo, "switch", "-c", "integration")
    git(repo, "merge", "--ff-only", tip)
    if base_state == "merged":
        git(repo, "switch", "main")
        git(repo, "merge", "--ff-only", tip)
        git(repo, "switch", "integration")
        git(repo, "reset", "--hard", f"{tip}^")
    elif base_state == "missing":
        git(repo, "branch", "-D", "main")
        git(repo, "tag", "main", tip)

    if mode == "state":
        state = cleanup_state(repo, repo, worktree)
        result = fanout(repo, "cleanup", state)
        assert not state.exists() and worktree.is_dir()
        assert record.exists()
        assert "Keeping worktree" in result.stderr
        return
    git(repo, "worktree", "remove", str(worktree))
    result = fanout(repo, "cleanup")
    assert not worktree.exists()
    kept = base_state != "merged"
    assert record.exists() is kept
    assert git(repo, "branch", "--list", TASK_BRANCH) == (TASK_BRANCH if kept else "")
    assert ("Removed branch" in result.stdout) is (not kept)
    if kept:
        assert "refs/heads/main" in result.stderr
    if base_state == "missing":
        assert "cannot verify recorded base" in result.stderr


@pytest.mark.parametrize("record_kind", ["missing", "unknown-version"])
def test_state_cleanup_keeps_branch_without_valid_record(repo, record_kind):
    worktree = Path(setup(repo).stdout.strip())
    record = record_file(repo)
    if record_kind == "missing":
        record.unlink()
    else:
        record.write_text(record.read_text().replace("v=1", "v=2", 1))
    state = cleanup_state(repo, repo, worktree)
    result = fanout(repo, "cleanup", state)
    assert worktree.is_dir()
    assert "Removed branch" not in result.stdout
    assert git(worktree, "symbolic-ref", "HEAD") == f"refs/heads/{TASK_BRANCH}"
    assert record.exists() is (record_kind == "unknown-version")


@pytest.mark.parametrize("change", ["advance", "delete", "swap-during-check"])
def test_cleanup_compares_tip_at_delete(repo, change):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "unmerged")
    unmerged = git(worktree, "rev-parse", "HEAD")
    base = git(repo, "rev-parse", "HEAD")
    if change != "swap-during-check":
        git(worktree, "reset", "--hard", base)
    git(repo, "config", f"branch.{TASK_BRANCH}.description", "task description")
    state = cleanup_state(repo, repo, worktree)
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
        cwd=repo,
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
    state = cleanup_state(repo, repo, worktree)

    fanout(repo, "cleanup", state)

    assert git(worktree, "symbolic-ref", "HEAD") == f"refs/heads/{TASK_BRANCH}"
    assert git(worktree, "rev-parse", "HEAD") == git(repo, "rev-parse", "HEAD")


@pytest.mark.parametrize("depth", [2, 3])
@pytest.mark.parametrize("rewrite", ["insteadOf", "pushInsteadOf", "mixed"])
def test_push_and_pr_resolve_same_named_origin(
    repo, publication, trace, tmp_path, depth, rewrite
):
    origin, _, slug, branch, tip = publication
    env, _ = trace
    alias = "skein-fixture:origin"
    if rewrite == "insteadOf":
        git(repo, "remote", "set-url", "--push", "origin", alias)
    else:
        git(repo, "config", "--unset-all", "remote.origin.pushurl")
        git(repo, "remote", "set-url", "origin", alias)

    destinations = [origin]
    for i in range(1, depth):
        destination = tmp_path / f"wrong-origin-{i}"
        git(repo, "init", "--bare", "-q", str(destination))
        destinations.append(destination)
    for i, (source, destination) in enumerate(
        zip([alias, *destinations], destinations)
    ):
        method = (
            "insteadOf"
            if rewrite == "insteadOf" or (rewrite == "mixed" and i > 0)
            else "pushInsteadOf"
        )
        git(repo, "config", f"url.{destination}.{method}", str(source))

    assert git(repo, "remote", "get-url", "--push", "origin") == str(origin)
    fanout(repo, "publish", slug, tip, env={**env, "PINNED_URL": str(origin)})
    assert git(origin, "rev-parse", "refs/heads/main") == git(repo, "rev-parse", "HEAD")
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip
    for destination in destinations[1:]:
        assert git(destination, "for-each-ref") == ""


def test_publish_refuses_origin_change_after_pinning(
    repo, publication, trace, tmp_path
):
    origin, _, slug, _, tip = publication
    env, calls = trace
    changed = tmp_path / "different origin"
    git(repo, "init", "--bare", "-q", str(changed))
    result = fanout(
        repo,
        "publish",
        slug,
        tip,
        env={**env, "CHANGE_PUSH_URL": str(changed)},
        check=False,
    )
    assert result.returncode == 1
    assert "origin push URL changed after pinning" in result.stderr
    assert not any(
        step in {"base push", "task push", "PR lookup", "PR creation"}
        for step, *_ in calls()
    )
    assert git(origin, "for-each-ref") == git(changed, "for-each-ref") == ""


@pytest.mark.parametrize("bases", [("main", "feature/other"), ("topic-x", "topic/x")])
def test_same_slug_remains_publishable_on_original_base(
    repo, publication, trace, bases
):
    origin, _, _, _, _ = publication
    first, second = bases
    if first != "main":
        git(repo, "switch", "-c", first)
    first_worktree = Path(setup(repo).stdout.strip())
    branch = git(first_worktree, "branch", "--show-current")
    first_record = record_file(repo, branch=branch)
    original_record = first_record.read_text()
    assert original_record.splitlines()[:4] == [
        "v=1",
        f"slug={TASK_SLUG}",
        f"base={first}",
        f"branch={branch}",
    ]
    git(first_worktree, "commit", "--allow-empty", "-qm", "first worker")
    tip = git(first_worktree, "rev-parse", "HEAD")

    git(repo, "switch", "-c", second)
    second_worktree = Path(setup(repo).stdout.strip())
    other_branch = git(second_worktree, "branch", "--show-current")
    assert first_worktree != second_worktree
    assert branch != other_branch
    assert f"base={second}\n" in record_file(repo, branch=other_branch).read_text()
    assert first_record.read_text() == original_record

    git(repo, "switch", first)
    rows = fanout(repo, "inventory").stdout.splitlines()
    assert f"{TASK_SLUG}\t{branch}\t{first_worktree}\t{tip}\t{first}" in rows
    assert all(other_branch not in row for row in rows)
    env, _ = trace
    assert (
        fanout(repo, "publish", TASK_SLUG, tip, env=env).stdout == f"{branch}\tpushed\n"
    )
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip


@pytest.mark.parametrize("layout", ["main", "linked"])
def test_primary_root_prints_main_checkout(repo, layout):
    checkout = repo
    if layout == "linked":
        checkout = repo.with_name("linked worktree")
        git(repo, "worktree", "add", "-b", "feature", str(checkout))
    before = git(repo, "worktree", "list", "--porcelain")
    result = fanout(checkout, "primary-root", check=False)
    assert result.returncode == 0, result.stderr
    assert result.stdout == f"{repo.resolve()}\n"
    assert result.stderr == ""
    assert git(repo, "worktree", "list", "--porcelain") == before
    assert not (checkout / ".fan-out-state.json").exists()
    assert not record_file(repo).parent.exists()


def test_primary_root_refuses_extra_arguments(repo):
    result = fanout(repo, "primary-root", repo, check=False)
    assert result.returncode == 1
    assert "primary-root takes no arguments" in result.stderr
    assert result.stdout == ""


def test_setup_keeps_linked_checkout_base(repo):
    checkout = repo.with_name("linked worktree")
    git(repo, "worktree", "add", "-b", "feature", str(checkout))
    git(checkout, "commit", "--allow-empty", "-qm", "linked feature base")
    feature_tip = git(checkout, "rev-parse", "HEAD")
    plan = checkout / "tasks.md"
    plan.write_text("## Implementation Checklist\n- [ ] Task\n")
    result = fanout(
        checkout,
        "setup",
        "--plan",
        plan,
        "--task-id",
        "1",
        "--plan-sha256",
        hashlib.sha256(plan.read_bytes()).hexdigest(),
        checkout,
    )
    worker = Path(result.stdout.strip())
    branch = "fanout/feature-1-task"
    assert git(worker, "branch", "--show-current") == branch
    assert git(worker, "rev-parse", "HEAD") == feature_tip
    assert feature_tip != git(repo, "rev-parse", "HEAD")
    assert "base=feature" in record_file(repo, branch=branch).read_text().splitlines()


@pytest.mark.parametrize("layout", ["separate", "submodule"])
def test_setup_uses_checkout_with_external_git_dir(repo, tmp_path, layout):
    if layout == "separate":
        admin = tmp_path / "admin"
        admin.mkdir()
        common = admin / "separate git dir"
        git(repo, "init", "--separate-git-dir", str(common))
        checkout = repo
    else:
        superproject = tmp_path / "super"
        git(tmp_path, "init", "-q", str(superproject))
        git(
            superproject,
            "-c",
            "protocol.file.allow=always",
            "submodule",
            "add",
            str(repo),
            "sub",
        )
        common = superproject / ".git" / "modules" / "sub"
        checkout = superproject / "sub"

    assert (checkout / ".git").is_file()
    worktree = Path(setup(checkout).stdout.strip())
    assert worktree == checkout.with_name(f"{checkout.name}-fanout-1-task")
    record = record_file(checkout)
    assert record.parent.parent == common
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    assert (
        fanout(checkout, "inventory").stdout
        == f"{TASK_SLUG}\t{TASK_BRANCH}\t{worktree}\t{tip}\tmain\n"
    )
    refused = fanout(checkout, "publish", TASK_SLUG, "0" * 40, check=False)
    assert refused.returncode == 1 and "task tip moved" in refused.stderr
    assert (
        fanout(checkout, "merge", TASK_SLUG, tip).stdout == f"{TASK_BRANCH}\tmerged\n"
    )
    state = cleanup_state(checkout, checkout, worktree)
    assert f"Removed branch: {TASK_BRANCH}" in fanout(checkout, "cleanup", state).stdout
    assert not state.exists() and not worktree.exists() and not record.exists()

    linked = tmp_path / "linked"
    git(checkout, "worktree", "add", "-b", "feature", str(linked))
    if layout == "submodule":
        worker = Path(setup(linked).stdout.strip())
        assert worker.parent == checkout.parent and worker.name.startswith(
            "sub-fanout-"
        )
        results = [
            fanout(caller, "primary-root", check=False) for caller in (checkout, linked)
        ]
        assert [(r.returncode, r.stdout, r.stderr) for r in results] == [
            (0, f"{checkout.resolve()}\n", ""),
            (0, f"{checkout.resolve()}\n", ""),
        ]
    else:
        for result in (
            fanout(linked, "inventory", check=False),
            fanout(
                linked,
                "setup",
                TASK_SLUG,
                linked,
                check=False,
                env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
            ),
        ):
            assert (
                result.returncode == 1
                and "cannot locate main checkout" in result.stderr
            )
        result = fanout(linked, "primary-root", check=False)
        assert result.returncode == 1
        assert "cannot locate main checkout" in result.stderr
        assert result.stdout == ""


def test_bare_repository_cannot_supply_a_checkout_anchor(repo):
    bare = repo.with_name("bare.git")
    git(repo, "clone", "-q", "--bare", ".", str(bare))
    result = fanout(bare, "inventory", check=False)
    assert result.returncode == 1 and "run from the checkout root" in result.stderr
    linked = repo.with_name("bare-linked")
    git(bare, "worktree", "add", "-b", "feature", str(linked))
    result = fanout(
        linked,
        "setup",
        TASK_SLUG,
        linked,
        check=False,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    )
    assert result.returncode == 1 and "cannot locate main checkout" in result.stderr
    assert not record_file(linked, branch="fanout/feature-1-task").exists()
    result = fanout(linked, "primary-root", check=False)
    assert result.returncode == 1
    assert "cannot locate main checkout" in result.stderr
    assert result.stdout == ""


@pytest.mark.parametrize("creator", ["main", "A", "B"])
@pytest.mark.parametrize("reader", ["main", "B"])
def test_records_survive_removing_linked_checkout(repo, creator, reader, trace):
    checkouts = {"main": repo, "A": repo.with_name("a"), "B": repo.with_name("b")}
    for name in ("A", "B"):
        git(repo, "worktree", "add", "-b", name, str(checkouts[name]))
    checkout = checkouts[creator]
    worktree = Path(setup(checkout).stdout.strip())
    branch = git(worktree, "branch", "--show-current")
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    record = record_file(repo, branch=branch)
    git(repo, "worktree", "remove", str(worktree))
    git(repo, "worktree", "remove", str(checkouts["A"]))
    cwd = checkouts[reader]
    git(cwd, "switch", "--ignore-other-worktrees", creator)

    row = f"{TASK_SLUG}\t{branch}\t{worktree}\t{tip}\t{creator}\n"
    assert fanout(cwd, "inventory").stdout == row
    original = record.read_text()
    suffix = worktree.name.split("-fanout-", 1)[1]
    forged = repo.with_name(f"b-fanout-{suffix}")
    if forged == worktree:
        forged = repo.with_name(f"repo-fanout-{suffix}")
    forged.mkdir()
    forged_record = original.replace(f"worktree={worktree}\n", f"worktree={forged}\n")
    record.write_text(forged_record)
    assert "invalid run record" in fanout(cwd, "inventory").stderr
    env, calls = trace
    for action in ("publish", "merge"):
        refused = fanout(cwd, action, TASK_SLUG, tip, env=env, check=False)
        assert refused.returncode == 1 and "invalid run record" in refused.stderr
    assert not any(step for step, *_ in calls())
    record.write_text(original)
    origin = repo.with_name("origin.git")
    git(repo, "init", "-q", "--bare", str(origin))
    git(repo, "remote", "add", "origin", str(origin))
    assert (
        fanout(cwd, "publish", TASK_SLUG, tip, env=env).stdout == f"{branch}\tpushed\n"
    )
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip
    assert fanout(cwd, "merge", TASK_SLUG, tip).stdout == f"{branch}\tmerged\n"
    record.write_text(forged_record)
    assert "invalid run record" in fanout(cwd, "cleanup").stderr
    assert record.exists() and git(repo, "rev-parse", f"refs/heads/{branch}") == tip
    record.write_text(original)
    assert f"Removed branch: {branch}" in fanout(cwd, "cleanup").stdout
    assert not record.exists()


@pytest.mark.parametrize("remaining", ["worker", "creator", "both", "neither"])
def test_v1_record_refuses_creator_relative_path(repo, remaining):
    creator = repo.with_name("linked")
    git(repo, "worktree", "add", "-b", "feature", str(creator))
    stable = Path(setup(creator).stdout.strip())
    legacy = stable.with_name(stable.name.replace("repo-fanout-", "linked-fanout-", 1))
    branch = git(stable, "branch", "--show-current")
    record = record_file(repo, branch=branch)
    git(repo, "worktree", "move", str(stable), str(legacy))
    record.write_text(
        record.read_text().replace(f"worktree={stable}\n", f"worktree={legacy}\n")
    )

    cwd = creator
    if remaining in {"creator", "neither"}:
        git(repo, "worktree", "remove", str(legacy))
    if remaining in {"worker", "neither"}:
        git(repo, "worktree", "remove", str(creator))
        git(repo, "switch", "feature")
        cwd = repo
    result = fanout(cwd, "inventory")
    assert result.stdout == "" and "invalid run record" in result.stderr


@pytest.mark.parametrize("base", ["main", "feature"])
@pytest.mark.parametrize("linked", [False, True])
def test_setup_refreshes_shipped_worker_path(repo, base, linked):
    launcher = repo
    if linked:
        git(repo, "switch", "-c", "parking")
        if base == "feature":
            git(repo, "branch", base)
        launcher = repo.with_name("launcher")
        git(repo, "worktree", "add", str(launcher), base)
    elif base != "main":
        git(repo, "switch", "-c", base)

    branch = f"fanout/{base}-{TASK_SLUG}"
    old = launcher.with_name(f"{launcher.name}-fanout-{TASK_SLUG}")
    git(launcher, "worktree", "add", "-b", branch, str(old))
    git(old, "commit", "--allow-empty", "-qm", "old worker")
    tip = git(old, "rev-parse", "HEAD")
    result = setup(launcher)
    worker = Path(result.stdout.strip())
    assert worker.is_dir() and (worker == old or not old.exists())
    assert worker.name.startswith("repo-fanout-")
    assert git(worker, "rev-parse", "HEAD") == git(launcher, "rev-parse", "HEAD")
    assert f"old tip {tip}" in result.stderr
    assert f"worktree={worker}\n" in record_file(repo, branch=branch).read_text()


@pytest.mark.parametrize("backend", ["merge", "apply"])
@pytest.mark.parametrize("rebase_checkout", ["main", "linked"])
@pytest.mark.parametrize("nested_records", [False, True])
def test_cleanup_keeps_task_during_conflicted_rebase(
    repo, backend, rebase_checkout, nested_records
):
    (repo / "conflict").write_text("base\n")
    git(repo, "add", "conflict")
    git(repo, "commit", "-qm", "start")
    git(repo, "branch", "onto")
    worktree = Path(setup(repo).stdout.strip())
    (worktree / "conflict").write_text("task\n")
    git(worktree, "commit", "-qam", "task change")
    tip = git(worktree, "rev-parse", "HEAD")
    git(repo, "merge", "--ff-only", tip)
    unaffected = "2-unaffected"
    unaffected_tree = fanout(
        repo,
        "setup",
        unaffected,
        repo,
        env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
    ).stdout.strip()
    git(repo, "worktree", "remove", unaffected_tree)
    git(repo, "switch", "onto")
    (repo / "conflict").write_text("onto\n")
    git(repo, "commit", "-qam", "conflicting change")
    if rebase_checkout == "main":
        git(repo, "worktree", "remove", str(worktree))
        git(repo, "switch", TASK_BRANCH)
        worktree = repo
        cwd = repo.with_name("cleanup")
        git(repo, "worktree", "add", "--detach", str(cwd), "main")
    else:
        cwd = repo
    paused = subprocess.run(
        ["git", "rebase", f"--{backend}", "onto"],
        cwd=worktree,
        capture_output=True,
        check=False,
    )
    assert paused.returncode == 1 and b"CONFLICT" in paused.stdout
    assert git(repo, "branch", "--list", "--format=%(worktreepath)", TASK_BRANCH) == ""
    script = SCRIPT
    record = record_file(repo)
    unaffected_record = record_file(repo, unaffected)
    if nested_records:
        records = record_file(repo).parent
        temp = records.with_name("move-records")
        records.rename(temp)
        records.mkdir()
        temp.rename(records / "v1")
        record = records / "v1" / record.name
        unaffected_record = records / "v1" / unaffected_record.name
        script = repo.parent / "fan-out-nested.sh"
        script.write_text(
            SCRIPT.read_text().replace("/skein-fanout", "/skein-fanout/v1")
        )
    result = fanout(cwd, "cleanup", script=script)
    assert (
        f"Keeping branch {TASK_BRANCH}" in result.stderr and "rebase" in result.stderr
    )
    assert git(repo, "rev-parse", f"refs/heads/{TASK_BRANCH}") == tip
    assert record.is_file()
    assert f"Removed branch: fanout/main-{unaffected}" in result.stdout
    assert not unaffected_record.exists()
    git(worktree, "rebase", "--abort")


@pytest.mark.parametrize("state", ["linked", "primary", "unreadable", "none"])
def test_cleanup_preserves_bisect_return_branch(repo, state):
    for i in range(4):
        git(repo, "commit", "--allow-empty", "-qm", f"commit {i}")
    worker = Path(setup(repo).stdout.strip())
    cwd = repo
    bisect_checkout = worker
    if state == "primary":
        git(repo, "worktree", "remove", str(worker))
        git(repo, "worktree", "add", "--detach", str(worker))
        cwd, bisect_checkout = worker, repo
        git(repo, "switch", TASK_BRANCH)
    if state in {"linked", "primary"}:
        git(bisect_checkout, "bisect", "start", "HEAD", "HEAD~4")
    elif state == "unreadable":
        admin = Path(git(worker, "rev-parse", "--absolute-git-dir"))
        (admin / "BISECT_START").mkdir()
        git(worker, "switch", "--detach")
    else:
        git(worker, "switch", "--detach")

    result = fanout(cwd, "cleanup")
    if state == "none":
        assert f"Removed branch: {TASK_BRANCH}" in result.stdout
    else:
        assert (
            "bisect" in result.stderr
            and f"Keeping branch {TASK_BRANCH}" in result.stderr
        )
        assert record_file(repo).exists()
        if state != "unreadable":
            git(bisect_checkout, "bisect", "reset")
            assert git(bisect_checkout, "branch", "--show-current") == TASK_BRANCH


@pytest.mark.parametrize("caller", ["main", "linked"])
def test_cleanup_refuses_state_from_unrelated_checkout(repo, caller):
    unrelated = repo.with_name("unrelated")
    shutil.copytree(repo, unrelated)
    worktree = Path(setup(unrelated).stdout.strip())
    git(unrelated, "worktree", "remove", str(worktree))
    record = record_file(unrelated)
    original = record.read_bytes()
    tip = git(unrelated, "rev-parse", f"refs/heads/{TASK_BRANCH}")
    cwd = repo
    if caller == "linked":
        cwd = repo.with_name("linked")
        git(repo, "worktree", "add", "-b", "other", str(cwd))
    state = cwd / "external.json"
    state.write_text(json.dumps({"repo_root": str(unrelated), "agents": []}))

    result = fanout(cwd, "cleanup", state, check=False)
    assert result.returncode == 1
    assert "repo_root" in result.stderr and "does not match" in result.stderr
    assert str(unrelated) in result.stderr and str(repo) in result.stderr
    assert state.is_file() and record.read_bytes() == original
    assert git(unrelated, "rev-parse", f"refs/heads/{TASK_BRANCH}") == tip


@pytest.mark.parametrize("switch_away", [False, True])
def test_state_cleanup_keeps_workers_from_another_active_checkout(repo, switch_away):
    linked = repo.with_name("linked")
    git(repo, "worktree", "add", "-b", "feature", str(linked))
    local_worker = Path(setup(repo).stdout.strip())
    unnamed_worker = Path(
        fanout(
            repo,
            "setup",
            "2-unnamed",
            repo,
            env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"},
        ).stdout.strip()
    )
    other_worker = Path(setup(linked).stdout.strip())
    dirty = other_worker / "worker-output"
    dirty.write_text("active worker data")
    with subprocess.Popen(["sleep", "60"], cwd=other_worker) as worker:
        try:
            other_state = linked / ".fan-out-state.json"
            other_state.write_text(
                json.dumps(
                    {
                        "repo_root": str(repo),
                        "agents": [{"pid": worker.pid, "worktree": str(other_worker)}],
                    }
                )
            )
            refused = fanout(linked, "cleanup", other_state, check=False)
            assert refused.returncode == 1 and "still running" in refused.stderr
            if switch_away:
                git(linked, "switch", "-c", "parking")
            state = cleanup_state(repo, repo, local_worker, other_worker)
            result = fanout(repo, "cleanup", state)
            assert dirty.read_text() == "active worker data"
            assert not local_worker.exists() and unnamed_worker.is_dir()
            assert worker.poll() is None and other_state.is_file()
            assert "Keeping worktree" in result.stderr
        finally:
            worker.terminate()

    cleanup_state(linked, linked, other_worker)
    rejected = fanout(linked, "cleanup", other_state, check=False)
    assert (
        rejected.returncode == 1
        and "does not match the main checkout" in rejected.stderr
    )
    if switch_away:
        git(linked, "switch", "feature")
    cleanup_state(linked, repo, other_worker)
    fanout(linked, "cleanup", other_state)
    assert not other_state.exists() and not other_worker.exists()


@pytest.mark.parametrize(
    ("linked", "cleanup_mode"),
    [
        (False, "state"),
        (False, "records"),
        (True, "state"),
        (True, "records"),
        (True, "other-checkout"),
    ],
)
@pytest.mark.parametrize("case_alias", [False, True], ids=["canonical", "case-alias"])
def test_checkout_root_workflow(
    repo, publication, trace, linked, case_alias, cleanup_mode
):
    origin, _, _, _, _ = publication
    env, _ = trace
    checkout = repo
    if linked:
        checkout = repo.with_name("linked")
        git(repo, "worktree", "add", "-b", "feature", str(checkout))
    cwd = checkout
    if case_alias:
        cwd = checkout.with_name(checkout.name.upper())
        if not cwd.exists() or not cwd.samefile(checkout):
            pytest.skip("filesystem does not resolve case aliases")

    def from_checkout(*args, env=None):
        return subprocess.run(
            [
                "bash",
                "-c",
                'cd -P -- "$1" || exit; shift; source "$@"',
                "bash",
                cwd,
                SCRIPT,
                *args,
            ],
            capture_output=True,
            text=True,
            check=True,
            env=env,
        )

    worktree = Path(setup(cwd).stdout.strip())
    assert worktree.name.startswith(f"{repo.name}-fanout-")
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    branch = git(worktree, "branch", "--show-current")
    tip = git(worktree, "rev-parse", "HEAD")
    base = git(checkout, "branch", "--show-current")
    record = record_file(repo, branch=branch)
    assert record == record_file(checkout, branch=branch) and record.is_file()
    row = f"{TASK_SLUG}\t{branch}\t{worktree}\t{tip}\t{base}"
    assert row in from_checkout("inventory").stdout.splitlines()
    assert row in fanout(checkout, "inventory").stdout.splitlines()
    assert (
        from_checkout("publish", TASK_SLUG, tip, env=env).stdout
        == f"{branch}\tpushed\n"
    )
    assert git(origin, "rev-parse", f"refs/heads/{branch}") == tip
    assert from_checkout("merge", TASK_SLUG, tip).stdout == f"{branch}\tmerged\n"
    if cleanup_mode == "state":
        state = cleanup_state(checkout, repo if linked else cwd, worktree)
        result = from_checkout("cleanup", state)
        assert not state.exists()
    else:
        git(checkout, "worktree", "remove", str(worktree))
        result = (
            fanout(repo, "cleanup")
            if cleanup_mode == "other-checkout"
            else from_checkout("cleanup")
        )
    assert f"Removed branch: {branch}" in result.stdout
    assert "invalid run record" not in result.stderr
    assert not worktree.exists() and not record.exists()
    assert git(repo, "branch", "--list", branch) == ""


def test_later_cleanup_drops_orphan_and_revisits_kept_branch(repo):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    state = cleanup_state(repo, repo, worktree)
    assert "Keeping branch" in fanout(repo, "cleanup", state).stderr
    assert not worktree.exists() and not state.exists() and record_file(repo).is_file()
    other = "2-orphan"
    orphan_worktree = fanout(
        repo, "setup", other, repo, env={**os.environ, "FANOUT_TEST_LITERAL_SLUG": "1"}
    ).stdout.strip()
    git(repo, "worktree", "remove", orphan_worktree)
    orphan_branch = f"fanout/main-{other}"
    git(repo, "branch", "-D", orphan_branch)
    assert "branch missing" in fanout(repo, "inventory").stderr
    assert record_file(repo, other).exists()
    git(repo, "merge", "--no-ff", "--no-edit", tip)
    result = fanout(repo, "cleanup")
    assert "Removed branch" in result.stdout
    assert f"Removed orphan run record for {other}" in result.stderr
    assert not record_file(repo).exists() and not record_file(repo, other).exists()
    assert git(repo, "branch", "--list", TASK_BRANCH) == ""
    assert fanout(repo, "inventory").stdout == ""


def test_publish_retries_a_partially_published_batch(repo, publication, trace):
    origin, _, first, first_branch, first_tip = publication
    second_worktree = Path(setup(repo).stdout.strip())
    git(second_worktree, "commit", "--allow-empty", "-qm", "second worker")
    second_tip = git(second_worktree, "rev-parse", "HEAD")
    env, calls = trace
    fanout(repo, "publish", first, first_tip, env=env)
    result = fanout(
        repo,
        "publish",
        TASK_SLUG,
        second_tip,
        env={**env, "FAIL_STEP": "PR creation"},
        check=False,
    )
    assert result.returncode == 1
    refs = git(origin, "show-ref")
    journal_start = len(calls())
    assert fanout(repo, "publish", first, first_tip, env=env).stdout == (
        f"{first_branch}\talready-published\n"
    )
    assert "PR creation" not in [step for step, *_ in calls()[journal_start:]]
    assert fanout(repo, "publish", TASK_SLUG, second_tip, env=env).stdout == (
        f"{TASK_BRANCH}\tpushed\n"
    )
    assert git(origin, "show-ref") == refs


@pytest.mark.parametrize("command", ["setup", "tasks"])
@pytest.mark.parametrize(
    "task_id,title,expected_suffix",
    [
        pytest.param(1, "a" * 48, "a" * 48, id="48-char-title"),
        pytest.param(1, "a" * 49, "a" * 48, id="49-char-title"),
        pytest.param(1, "a" * 50, "a" * 48, id="50-char-title"),
        pytest.param(1, "a" * 51, "a" * 48, id="51-char-title"),
        pytest.param(1, "a" * 47 + "-b", "a" * 47, id="hyphen-at-task-cut"),
        pytest.param(1, "a" * 47 + "-b-" + "c" * 10, "a" * 47, id="60-char-id-1"),
        pytest.param(10, "a" * 46 + "-bb-" + "c" * 10, "a" * 46, id="60-char-id-10"),
    ],
)
def test_plan_title_slug_budget(repo, command, task_id, title, expected_suffix):
    plan = repo / "plan.md"
    plan.write_text(
        "## Implementation Checklist\n"
        + "- [x] Earlier task\n" * (task_id - 1)
        + f"- [ ] {title}\n"
    )
    digest = hashlib.sha256(plan.read_bytes()).hexdigest()
    args = ["--task-id", str(task_id)] if command == "setup" else []
    result = fanout(
        repo, command, "--plan", plan, "--plan-sha256", digest, *args, repo, check=False
    )
    assert result.returncode == 0, result.stderr
    slug = f"{task_id}-{expected_suffix}"
    if command == "tasks":
        assert result.stdout.splitlines()[-1] == f"{task_id}\t{slug}\t{title}"
    else:
        worktree = Path(result.stdout.strip())
        assert worktree == repo.resolve().with_name(f"repo-fanout-{slug}")
        assert git(worktree, "branch", "--show-current") == f"fanout/main-{slug}"
        assert f"slug={slug}" in record_file(repo, slug).read_text().splitlines()


@pytest.mark.parametrize("command", ["setup", "tasks"])
@pytest.mark.parametrize(
    "line,ignored",
    [
        pytest.param("- [ ]", True, id="bare-checkbox"),
        pytest.param("- [ ] ", False, id="trailing-space"),
        pytest.param("- [ ] ???", False, id="punctuation-only"),
        pytest.param("- [ ] 日本語", False, id="non-ascii-only"),
    ],
)
def test_plan_empty_title_slug(repo, command, line, ignored):
    plan = repo / "plan.md"
    plan.write_text(
        f"## Implementation Checklist\n{line}\n- [ ] Next task\n", encoding="utf-8"
    )
    digest = hashlib.sha256(plan.read_bytes()).hexdigest()
    args = ["--task-id", "1"] if command == "setup" else []
    result = fanout(
        repo, command, "--plan", plan, "--plan-sha256", digest, *args, repo, check=False
    )
    if ignored:
        assert result.returncode == 0, result.stderr
        if command == "tasks":
            assert result.stdout == "1\t1-next-task\tNext task\n"
        else:
            assert Path(result.stdout.strip()) == repo.resolve().with_name(
                "repo-fanout-1-next-task"
            )
    else:
        assert result.returncode != 0, (
            f"{command} printed {result.stdout!r} and returned 0"
        )
        assert "refusing task slug" in result.stderr
        assert not result.stdout
        assert not list(repo.parent.glob("repo-fanout-*"))
        assert not git(repo, "for-each-ref", "refs/heads/fanout/")
        assert not list(record_file(repo).parent.glob("*.rec"))


@pytest.mark.parametrize("command", ["setup", "tasks"])
@pytest.mark.parametrize("valid_digest", [False, True])
def test_plan_hash_and_parser_share_one_snapshot(repo, tmp_path, command, valid_digest):
    plan = repo / "task plan.md"
    plan.write_text("## Implementation Checklist\n- [ ] Original task\n")
    digest = hashlib.sha256(plan.read_bytes()).hexdigest() if valid_digest else "a" * 64
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    shasum = bin_dir / "shasum"
    shasum.write_text(f"""#!{sys.executable}
import os
import subprocess
import sys
from pathlib import Path
subprocess.run([os.environ["REAL_SHASUM"], *sys.argv[1:]], check=True)
Path(os.environ["HASHED_PLAN"]).write_text(sys.argv[-1])
Path(os.environ["LIVE_PLAN"]).write_text("## Implementation Checklist\\n- [ ] Replacement task\\n")
""")
    shasum.chmod(0o755)
    hashed = tmp_path / "hashed"
    env = {
        **os.environ,
        "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
        "LIVE_PLAN": str(plan),
        "HASHED_PLAN": str(hashed),
        "REAL_SHASUM": shutil.which("shasum"),
    }
    args = ["--task-id", "1"] if command == "setup" else []
    result = fanout(
        repo,
        command,
        "--plan",
        plan,
        *args,
        "--plan-sha256",
        digest,
        repo,
        env=env,
        check=False,
    )
    assert "Replacement task" in plan.read_text()
    if valid_digest:
        assert result.returncode == 0, result.stderr
        assert "1-original-task" in result.stdout
        assert "1-replacement-task" not in result.stdout
    else:
        assert result.returncode == 1
        assert "sha256 mismatch" in result.stderr
        assert not result.stdout
    assert not Path(hashed.read_text()).exists()


@pytest.mark.parametrize("case", ["merged", "moved", "wrong-base", "conflict", "dirty"])
def test_merge_validates_and_merges_approved_tip(repo, case, trace):
    conflict = repo / "shared"
    conflict.write_text("base\n")
    git(repo, "add", "shared")
    git(repo, "commit", "-qm", "shared base")
    worktree = Path(setup(repo).stdout.strip())
    (worktree / "shared").write_text("task\n")
    git(worktree, "commit", "-qam", "task branch change")
    approved = git(worktree, "rev-parse", "HEAD")
    if case == "moved":
        git(worktree, "commit", "--allow-empty", "-qm", "unapproved commit")
    elif case == "wrong-base":
        git(repo, "switch", "-c", "wrong-base")
    elif case in {"conflict", "dirty"}:
        conflict.write_text("local\n")
        if case == "conflict":
            git(repo, "commit", "-qam", "conflicting local commit")
    before = git(repo, "rev-parse", "HEAD")
    base_status = git(repo, "status", "--porcelain")
    env, calls = trace
    result = fanout(repo, "merge", TASK_SLUG, approved, env=env, check=False)
    if case == "merged":
        assert result.returncode == 0
        assert result.stdout.endswith(f"{TASK_BRANCH}\tmerged\n")
        assert git(repo, "log", "-1", "--format=%s%n%P") == (
            f"Merge fan-out task {TASK_SLUG}\n{before} {approved}"
        )
    else:
        assert result.returncode == 1
        assert {
            "moved": "task tip moved",
            "wrong-base": "missing or invalid run record",
            "conflict": "merge aborted",
            "dirty": "requires a clean index",
        }[case] in result.stderr
        assert git(repo, "rev-parse", "HEAD") == before
        assert git(repo, "status", "--porcelain") == base_status
        assert not (repo / ".git" / "MERGE_HEAD").exists()
    assert not any(step for step, *_ in calls())


@pytest.mark.parametrize("options", [None, "--no-commit", "--squash", "--ff-only"])
@pytest.mark.parametrize(
    "diverged", [False, True], ids=["fast-forwardable", "diverged"]
)
def test_merge_commits_in_spite_of_branch_options(repo, options, diverged):
    worktree = Path(setup(repo).stdout.strip())
    (worktree / "worker").write_text("worker change")
    git(worktree, "add", "worker")
    git(worktree, "commit", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    if options is not None:
        git(repo, "config", "branch.main.mergeOptions", options)
    if diverged:
        git(repo, "commit", "--allow-empty", "-qm", "base advanced")
    before = git(repo, "rev-parse", "HEAD")

    assert fanout(repo, "merge", TASK_SLUG, tip).stdout == f"{TASK_BRANCH}\tmerged\n"
    assert not (repo / ".git" / "MERGE_HEAD").exists()
    assert git(repo, "status", "--porcelain") == ""
    assert git(repo, "log", "-1", "--format=%s%n%P") == (
        f"Merge fan-out task {TASK_SLUG}\n{before} {tip}"
    )


@pytest.mark.parametrize(
    "outcome",
    ["already-ancestor", "pending", "pending-after-commit", "squashed", "unrelated"],
)
def test_merge_refuses_unverified_zero_exit(repo, trace, outcome):
    worktree = Path(setup(repo).stdout.strip())
    (worktree / "worker").write_text("worker change")
    git(worktree, "add", "worker")
    git(worktree, "commit", "-qm", "worker")
    tip = git(worktree, "rev-parse", "HEAD")
    if outcome == "already-ancestor":
        git(repo, "merge", "--ff-only", tip)
    before = git(repo, "rev-parse", "HEAD")
    env, calls = trace

    result = fanout(
        repo,
        "merge",
        TASK_SLUG,
        tip,
        env={**env, "MERGE_OUTCOME": outcome},
        check=False,
    )
    assert result.returncode == 1
    assert f"{TASK_BRANCH}\tmerged" not in result.stdout
    assert not (repo / ".git" / "MERGE_HEAD").exists()
    assert not (repo / ".git" / "SQUASH_MSG").exists()
    assert git(repo, "status", "--porcelain") == ""
    aborted = any(command == ["merge", "--abort"] for _, _, _, command in calls())
    assert aborted is outcome.startswith("pending")
    assert (git(repo, "rev-parse", "HEAD") == before) is (
        outcome not in {"pending-after-commit", "unrelated"}
    )


def test_merge_uses_approved_oid_if_task_branch_moves_at_merge(repo, trace):
    worktree = Path(setup(repo).stdout.strip())
    git(worktree, "commit", "--allow-empty", "-qm", "approved tip")
    tip = git(worktree, "rev-parse", "HEAD")
    git(worktree, "commit", "--allow-empty", "-qm", "new tip")
    new_tip = git(worktree, "rev-parse", "HEAD")
    git(worktree, "reset", "--hard", tip)
    env, _ = trace
    ref = f"refs/heads/{TASK_BRANCH}"
    fanout(
        repo,
        "merge",
        TASK_SLUG,
        tip,
        env={**env, "ADVANCE_MERGE_REF": ref, "NEW_TIP": new_tip},
    )
    assert git(repo, "rev-parse", ref) == new_tip
    assert git(repo, "rev-parse", "HEAD^2") == tip
