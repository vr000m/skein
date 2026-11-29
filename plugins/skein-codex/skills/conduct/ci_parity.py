"""CI parity entrypoint detection (stdlib only)."""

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
        recipes = json.loads(parsed.stdout)["recipes"]
        if not all(
            parameter["default"] is not None
            or (parameter["kind"] == "star" and not parameter.get("min"))
            for parameter in recipes[recipe]["parameters"]
        ):
            return False
        pending = [recipe]
        visited = set()
        while pending:
            name = pending.pop()
            if name in visited:
                continue
            visited.add(name)
            entry = recipes[name]
            if any("confirm" in attribute for attribute in entry["attributes"]):
                return False
            pending.extend(dep["recipe"] for dep in entry["dependencies"])
        return True
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False


def _makefile_has_ci(path: Path) -> bool:
    try:
        text = path.read_text()
    except OSError:
        return False
    for line in text.splitlines():
        if line.startswith(("ci:", "ci :")):
            return True
    return False


def package_json_has_script(path: Path, name: str) -> bool:
    """Check for a nonempty command in npm's top-level scripts object."""
    try:
        package = json.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return False
    scripts = package.get("scripts") if isinstance(package, dict) else None
    command = scripts.get(name) if isinstance(scripts, dict) else None
    return isinstance(command, str) and bool(command)


def detect_ci_entrypoint(repo_root: Path) -> tuple[str, str] | None:
    """Return ``(kind, cmd)`` for the first detected local CI entrypoint."""
    if justfile_has_recipe(repo_root, "ci"):
        return ("just", "just ci")

    makefile = repo_root / "Makefile"
    if makefile.exists() and _makefile_has_ci(makefile):
        return ("make", "make ci")

    if package_json_has_script(repo_root / "package.json", "ci"):
        return ("npm", "npm run ci")

    if (repo_root / "Cargo.toml").exists():
        return ("cargo", "cargo test --all")

    return None
