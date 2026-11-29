"""Tests for the test-runner subprocess wrapper."""

from __future__ import annotations

from pathlib import Path

from runner import run_tests


def test_run_tests_zero_exit_returns_zero():
    result = run_tests("true", timeout=5)
    assert result.returncode == 0
    assert result.timed_out is False


def test_run_tests_non_zero_exit_propagates():
    result = run_tests("false", timeout=5)
    assert result.returncode != 0
    assert result.timed_out is False


def test_run_tests_captures_stdout_and_stderr():
    result = run_tests("echo out; echo err >&2", timeout=5)
    assert "out" in result.output
    assert "err" in result.output


def test_run_tests_timeout_kills_long_command():
    result = run_tests("sleep 10", timeout=0.5)
    assert result.timed_out is True
    assert result.returncode == -1
    assert "exceeded" in result.output
    assert result.duration_seconds < 5  # killed promptly


def test_run_tests_shell_features_work():
    # Pipes / && rely on shell=True.
    result = run_tests("echo hello | tr a-z A-Z && echo done", timeout=5)
    assert result.returncode == 0
    assert "HELLO" in result.output
    assert "done" in result.output


def test_run_tests_uses_explicit_cwd_or_inherits_it(tmp_path, monkeypatch):
    root = tmp_path / "repo with 'quotes'"
    nested = root / "nested"
    nested.mkdir(parents=True)
    monkeypatch.chdir(nested)

    assert run_tests("pwd -P", cwd=root).output.strip() == str(root.resolve())
    assert run_tests("pwd -P").output.strip() == str(nested.resolve())
    assert Path.cwd() == nested.resolve()
