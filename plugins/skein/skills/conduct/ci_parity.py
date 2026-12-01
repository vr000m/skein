"""CI parity entrypoint detection (stdlib only).

Phase 3 of the autonomous-mode plan: at end-of-plan, the conductor dispatches a
CI-parity worker that runs whatever the repo treats as "CI" locally. This
module owns the detection of which command to run.

Detection priority (workflows intentionally dropped — not locally executable
without external tooling like ``act``):

  1. ``just ci``           — local ``justfile``/``Justfile`` with an active ``ci``
                             recipe callable without arguments or confirmation,
                             including through its dependencies (``just --dump``).
  2. ``make ci``           — ``Makefile`` with a ``ci:`` rule (not an assignment).
  3. ``npm run ci``        — ``package.json`` with a nonempty ``scripts.ci``.
  4. ``cargo test --all``  — ``Cargo.toml`` present at the repo root.

Returns ``(kind, cmd)`` for the first match, or ``None`` if no entrypoint can
be detected. ``--ci-cmd CMD`` on ``ConductOptions`` bypasses this detection.
"""

from __future__ import annotations

from pathlib import Path

from repo_probes import (
    justfile_has_recipe,
    makefile_has_target,
    package_json_has_script,
    probe_timed_out,
)


def detect_ci_entrypoint(
    repo_root: Path, notes: list[str] | None = None
) -> tuple[str, str] | None:
    """Return ``(kind, cmd)`` for the first CI entrypoint detected, else None.

    A just or make probe timeout stops detection and returns None.

    ``kind`` is one of ``"just"``, ``"make"``, ``"npm"``, ``"cargo"``. ``cmd``
    is the shell-ready command string.
    """
    if notes is None:
        notes = []
    for tool, probe in (("just", justfile_has_recipe), ("make", makefile_has_target)):
        before = len(notes)
        if probe(repo_root, "ci", notes=notes):
            return (tool, f"{tool} ci")
        if probe_timed_out(notes[before:]):
            return None

    if package_json_has_script(repo_root, "ci"):
        return ("npm", "npm run ci")

    if (repo_root / "Cargo.toml").exists():
        return ("cargo", "cargo test --all")

    return None
