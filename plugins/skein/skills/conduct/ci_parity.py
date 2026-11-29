"""CI parity entrypoint detection (stdlib only).

Phase 3 of the autonomous-mode plan: at end-of-plan, the conductor dispatches a
CI-parity worker that runs whatever the repo treats as "CI" locally. This
module owns the detection of which command to run.

Detection priority (workflows intentionally dropped — not locally executable
without external tooling like ``act``):

  1. ``just ci``           — local ``justfile``/``Justfile`` with an active ``ci``
                             recipe callable without arguments (``just --dump``).
  2. ``make ci``           — ``Makefile`` with a ``ci:`` target.
  3. ``npm run ci``        — ``package.json`` with a ``"ci"`` script entry.
  4. ``cargo test --all``  — ``Cargo.toml`` present at the repo root.

Returns ``(kind, cmd)`` for the first match, or ``None`` if no entrypoint can
be detected. ``--ci-cmd CMD`` on ``ConductOptions`` bypasses this detection.
"""

from __future__ import annotations

import json
import subprocess
from pathlib import Path


def justfile_has_recipe(repo_root: Path, recipe: str) -> bool:
    """Detect an active local recipe callable without arguments or confirmation."""
    if not any((repo_root / name).is_file() for name in ("justfile", "Justfile")):
        return False
    # Dump parses platform attributes and parameters without evaluating defaults
    # or running recipe commands. Even a dry run can evaluate backticks.
    try:
        parsed = subprocess.run(
            ["just", "--dump", "--dump-format", "json"],
            cwd=repo_root,
            capture_output=True,
            text=True,
            check=True,
            timeout=5,
        )
        entry = json.loads(parsed.stdout)["recipes"][recipe]
        if any("confirm" in attribute for attribute in entry["attributes"]):
            return False
        return all(
            parameter["default"] is not None
            or (parameter["kind"] == "star" and not parameter.get("min"))
            for parameter in entry["parameters"]
        )
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False


def _makefile_has_ci(path: Path) -> bool:
    try:
        text = path.read_text()
    except OSError:
        return False
    for line in text.splitlines():
        # Make targets sit at column zero; recipe bodies are tab-indented.
        # Restricting to column zero prevents matching ``ci:`` inside a
        # ``define``/``endef`` block, a here-doc, or any other indented
        # context where the literal would not be a real CI target.
        if line.startswith(("ci:", "ci :")):
            return True
    return False


def _package_json_has_ci(path: Path) -> bool:
    try:
        text = path.read_text()
    except OSError:
        return False
    # Substring probe matches the conductor's existing detection style for
    # ``scripts.test`` / ``scripts.lint`` — avoids a hard json-parse dependency
    # on partially-valid files.
    return '"scripts"' in text and '"ci"' in text


def detect_ci_entrypoint(repo_root: Path) -> tuple[str, str] | None:
    """Return ``(kind, cmd)`` for the first CI entrypoint detected, else None.

    ``kind`` is one of ``"just"``, ``"make"``, ``"npm"``, ``"cargo"``. ``cmd``
    is the shell-ready command string.
    """
    if justfile_has_recipe(repo_root, "ci"):
        return ("just", "just ci")

    makefile = repo_root / "Makefile"
    if makefile.exists() and _makefile_has_ci(makefile):
        return ("make", "make ci")

    pkg = repo_root / "package.json"
    if pkg.exists() and _package_json_has_ci(pkg):
        return ("npm", "npm run ci")

    if (repo_root / "Cargo.toml").exists():
        return ("cargo", "cargo test --all")

    return None
