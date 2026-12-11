"""Real Pi RPC test for the trusted extension → host → private child route."""

import json
import os
import selectors
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

import pytest
from test_dispatcher import RESULT
from test_package import ROOT, package_fixture, run
from test_package import sandbox as sandbox  # noqa: PLC0414 — pytest fixture re-export
from test_worker import MODEL, PROVIDER, configure, endpoint

EXTENSION = ROOT / "plugins/skein-pi/extension.ts"


def rpc_worker(
    sandbox,
    *,
    approve,
    explicit_extension=True,
    extension_path=None,
    tool_name="skein_worker",
    extra_env=None,
):
    pi, env, cwd, _ = sandbox
    env = {
        **env,
        "SKEIN_PI_PYTHON": str(Path(sys.executable).resolve()),
        **(extra_env or {}),
    }
    args = [
        pi,
        "--mode",
        "rpc",
        "--no-session",
        "--no-skills",
        "--no-context-files",
        "--no-approve",
        "--tools",
        tool_name,
        "--no-prompt-templates",
        "--no-themes",
        "--offline",
        "--provider",
        PROVIDER,
        "--model",
        MODEL,
        "--thinking",
        "off",
    ]
    if explicit_extension or extension_path:
        args[4:4] = [
            "--no-extensions",
            "--extension",
            str(extension_path or EXTENSION),
        ]
    process = subprocess.Popen(
        args,
        env=env,
        cwd=cwd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    selector.register(process.stderr, selectors.EVENT_READ)
    process.stdin.write(
        json.dumps(
            {
                "id": "prompt",
                "type": "prompt",
                "message": "Delegate this exact bounded fixture task.",
            }
        ).encode()
        + b"\n"
    )
    process.stdin.flush()
    stdout = bytearray()
    stderr = bytearray()
    records = []
    deadline = time.monotonic() + 30
    try:
        while time.monotonic() < deadline:
            while b"\n" in stdout:
                line, _, rest = stdout.partition(b"\n")
                stdout = bytearray(rest)
                record = json.loads(line)
                records.append(record)
                if record.get("type") == "extension_ui_request":
                    assert record["method"] == "confirm"
                    assert "fixture-not-a-secret" not in json.dumps(record)
                    process.stdin.write(
                        json.dumps(
                            {
                                "type": "extension_ui_response",
                                "id": record["id"],
                                "confirmed": approve,
                            }
                        ).encode()
                        + b"\n"
                    )
                    process.stdin.flush()
                if record.get("type") == "agent_settled":
                    return records, stderr.decode(errors="replace")
            for key, _ in selector.select(timeout=0.2):
                chunk = os.read(key.fileobj.fileno(), 65536)
                if not chunk:
                    continue
                if key.fileobj is process.stderr:
                    stderr.extend(chunk)
                else:
                    stdout.extend(chunk)
        raise AssertionError(f"RPC timeout: {stderr.decode(errors='replace')}")
    finally:
        selector.close()
        process.stdin.close()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
        process.stdout.close()
        process.stderr.close()


def tool_results(records):
    return [record for record in records if record.get("type") == "tool_execution_end"]


@pytest.mark.parametrize(
    "command,blocked",
    [
        # Match the case table in tests/plugin/test-block-add-all.sh.
        ("git add -A", True),
        ("git add --all", True),
        ("git add .", True),
        ("git add -A && git commit -m x", True),
        ("cd x; git add .", True),
        ("git checkout -b f && git add -A", True),
        ("git add -A; git commit -m x", True),
        ("git add --all;git status", True),
        ("git add .|cat", True),
        ("(git add -A)", True),
        ("git add scripts/a.sh", False),
        ("git add ./a.sh", False),
        ("git add .gitignore", False),
        ("git add -N a.sh", False),
        ("git commit -am x", False),
        ("git status", False),
        ("echo git add", False),
        ("git add .&&git status", True),
        ("git add -- ./a.sh", False),
    ],
)
@pytest.mark.parametrize("opted_in", [True, False])
def test_installed_extension_guards_agent_bash(
    sandbox, tmp_path, command, blocked, opted_in
):
    # The guard is opt-in; without SKEIN_PI_BLOCK_GIT_ADD_ALL=1 nothing is blocked.
    blocked = blocked and opted_in
    pi, env, cwd, agent = sandbox
    (cwd / "x").mkdir()
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    fake_git = fake_bin / "git"
    fake_git.write_text("#!/bin/sh\nexit 0\n")
    fake_git.chmod(0o755)
    # The marker proves whether any part of the Bash tool call executed.
    shell_command = f'printf started > bash-started\nexport PATH={shlex.quote(str(fake_bin))}:"$PATH"\n{command}'
    call = {"name": "bash", "arguments": json.dumps({"command": shell_command})}
    with endpoint(tool_call=call) as (url, requests, _):
        configure(sandbox, url)
        package = package_fixture(tmp_path / "installed package")
        run([pi, "install", str(package)], env, cwd)
        assert not (agent / "extensions").exists()
        records, stderr = rpc_worker(
            sandbox,
            approve=False,
            explicit_extension=False,
            tool_name="bash",
            extra_env={"SKEIN_PI_BLOCK_GIT_ADD_ALL": "1"} if opted_in else None,
        )
    assert stderr == ""
    assert requests[0]["tools"][0]["function"]["name"] == "bash"
    (result,) = tool_results(records)
    assert result["isError"] is blocked
    assert (cwd / "bash-started").exists() is not blocked
    if blocked:
        assert "Stage explicit paths" in result["result"]["content"][0]["text"]


def test_extension_approved_worker_end_to_end(sandbox, tmp_path):
    worker_prompt = 'Return the "validated" fixture\nresult.'
    call = {
        "name": "skein_worker",
        "arguments": json.dumps({"role": "judgment", "prompt": worker_prompt}),
    }
    with endpoint(
        tool_call=call,
        response=RESULT,
        expected_key="fixture-not-a-secret",
    ) as (url, requests, _):
        configure(sandbox, url)
        package = package_fixture(tmp_path / "installed package with spaces")
        run([sandbox[0], "install", str(package)], sandbox[1], sandbox[2])
        records, stderr = rpc_worker(sandbox, approve=True, explicit_extension=False)
    assert stderr == ""
    assert len(requests) == 3
    confirmation = next(
        record for record in records if record.get("type") == "extension_ui_request"
    )
    assert "Role: judgment" in confirmation["message"]
    assert json.dumps(worker_prompt) in confirmation["message"]
    assert f"Model: {PROVIDER}/{MODEL}" in confirmation["message"]
    assert f"Endpoint: {url}" in confirmation["message"]
    assert requests[0]["tools"][0]["function"]["name"] == "skein_worker"
    assert not requests[1].get("tools")  # Private child is no-tools.
    assert requests[1]["model"] == MODEL
    results = tool_results(records)
    assert len(results) == 1 and not results[0]["isError"]
    text = results[0]["result"]["content"][0]["text"]
    envelope = json.loads(text)
    assert envelope["status"] == "completed"
    assert envelope["result"] == RESULT
    assert "fixture-not-a-secret" not in json.dumps(records)
    state = sandbox[2] / ".skein-pi-attempts"
    files = list(state.glob("*.json"))
    assert len(files) == 1
    assert json.loads(files[0].read_text()) == envelope
    shutil.rmtree(state)


@pytest.mark.parametrize(
    "tool_name,arguments,response,source_anchor,rule_anchor",
    [
        (
            "skein_content_draft_worker",
            {
                "type": "til",
                "title": "A fixture TIL",
                "date": "2026-09-29",
                "audience": "Python maintainers",
                "summary": "The command failed once, then a bounded retry passed.",
            },
            {
                "schema_version": 1,
                "status": "ok",
                "summary": "Drafted one fixture TIL.",
                "findings": [],
                "artifact": {
                    "format": "markdown",
                    "content": "---\\nstatus: 'draft'\\n---\\n\\nA bounded fixture.",
                },
            },
            "A fixture TIL",
            "Anti-LLM Authenticity Rules",
        ),
        (
            "skein_content_review_worker",
            {
                "type": "technical-doc",
                "path": "docs/fixture.md",
                "content": "The pipeline is fast, it works.",
            },
            {
                "schema_version": 1,
                "status": "ok",
                "summary": "One critical comma splice.",
                "findings": [
                    {
                        "severity": "critical",
                        "location": "sentence 1",
                        "summary": "Comma splice",
                        "evidence": "Two independent clauses use one comma.",
                        "recommendation": "Original: fast, it. Fixed: fast. It.",
                    }
                ],
                "artifact": {
                    "format": "markdown",
                    "content": "## Checklist\\n- Fail: comma splice",
                },
            },
            "docs/fixture.md",
            "Universal Writing Style Rules",
        ),
    ],
)
def test_registered_content_worker_flow_builds_exact_bounded_task(
    sandbox, tool_name, arguments, response, source_anchor, rule_anchor
):
    call = {"name": tool_name, "arguments": json.dumps(arguments)}
    with endpoint(
        tool_call=call,
        response=response,
        expected_key="fixture-not-a-secret",
    ) as (url, requests, _):
        configure(sandbox, url)
        records, stderr = rpc_worker(sandbox, approve=True, tool_name=tool_name)
    assert stderr == ""
    assert len(requests) == 3
    assert requests[0]["tools"][0]["function"]["name"] == tool_name
    assert not requests[1].get("tools")
    child_request = json.dumps(requests[1])
    assert source_anchor in child_request
    assert rule_anchor in child_request
    # The shared AI-writing-signs reference must be embedded in both prompts:
    # Pi workers have no tools, so they cannot read it from disk.
    assert "## Assistant residue (Critical)" in child_request
    assert "needs author input" in child_request
    assert "schema_version" in child_request
    confirmation = next(
        record for record in records if record.get("type") == "extension_ui_request"
    )
    assert source_anchor in confirmation["message"]
    assert rule_anchor in confirmation["message"]
    assert "## Assistant residue (Critical)" in confirmation["message"]
    result = tool_results(records)[0]
    assert not result["isError"]
    envelope = json.loads(result["result"]["content"][0]["text"])
    assert envelope["status"] == "completed"
    assert envelope["result"] == response
    state = sandbox[2] / ".skein-pi-attempts"
    assert len(list(state.glob("*.json"))) == 1
    shutil.rmtree(state)


@pytest.mark.parametrize(
    "tool_name,arguments",
    [
        (
            "skein_content_draft_worker",
            {
                "type": "til",
                "title": "Fixture",
                "date": "2026-09-29",
                "audience": "Maintainers",
                "summary": "Confirmed facts.",
            },
        ),
        (
            "skein_content_review_worker",
            {"type": "general", "content": "Confirmed prose."},
        ),
    ],
)
def test_specialized_worker_rejects_generic_valid_but_unusable_artifact(
    sandbox, tool_name, arguments
):
    call = {"name": tool_name, "arguments": json.dumps(arguments)}
    with endpoint(tool_call=call, response=RESULT) as (url, requests, _):
        configure(sandbox, url)
        records, _ = rpc_worker(sandbox, approve=True, tool_name=tool_name)
    assert len(requests) == 3
    result = tool_results(records)[0]
    assert result["isError"]
    text = result["result"]["content"][0]["text"]
    assert "result_contract_invalid" in text
    state = sandbox[2] / ".skein-pi-attempts"
    assert len(list(state.glob("*.json"))) == 1
    # Generic dispatcher completion remains audit evidence, but the specialised
    # tool fails closed and does not return it as an accepted skill result.
    shutil.rmtree(state)


def test_extension_declined_worker_never_starts_child(sandbox):
    call = {
        "name": "skein_worker",
        "arguments": json.dumps({"role": "factual", "prompt": "Do not run."}),
    }
    with endpoint(tool_call=call, response=RESULT) as (url, requests, _):
        configure(sandbox, url)
        records, _ = rpc_worker(sandbox, approve=False)
    # Parent initial call + its follow-up after the declined tool result; no child call.
    assert len(requests) == 2
    results = tool_results(records)
    assert len(results) == 1 and results[0]["isError"]
    content = results[0]["result"]["content"][0]["text"]
    assert "operator_declined" in content
    assert not (sandbox[2] / ".skein-pi-attempts").exists()
