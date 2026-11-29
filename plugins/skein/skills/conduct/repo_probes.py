"""Read-only probes for repository commands (stdlib only).

Shared by phase-test resolution and lint detection in ``conductor.py`` and by
CI-entrypoint detection in ``ci_parity.py``. Every probe takes the repository
root and the recipe, target or script name.
"""

from __future__ import annotations

import json
import re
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
        root = json.loads(parsed.stdout)
        if not all(
            parameter["default"] is not None
            or (parameter["kind"] == "star" and not parameter.get("min"))
            for parameter in root["recipes"][recipe]["parameters"]
        ):
            return False
        # A dependency's [confirm] prompts before the recipe runs, so walk the
        # dependency graph; the visited set keeps a cyclic dump from looping.
        pending = [(recipe,)]
        visited = set()
        while pending:
            path = pending.pop()
            if path in visited:
                continue
            visited.add(path)
            module_path = path[:-1]
            module = root
            for name in module_path:
                module = module["modules"][name]
            entry = module["recipes"][path[-1]]
            if any("confirm" in attribute for attribute in entry["attributes"]):
                return False
            # Just dumps dependency names relative to the declaring module.
            for dependency in entry["dependencies"]:
                name = dependency["recipe"]
                if not isinstance(name, str):
                    return False
                pending.append((*module_path, *name.split("::")))
        return True
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
        return False


_MAKE_HEADER = re.compile(r"^((?:\\.|[^\\:#])*):(?!:*=)(.*)$")
_MAKE_TARGET_ASSIGNMENT = re.compile(
    r"^[ \t]*(?:(?:export|unexport|override|private)[ \t]+)*"
    r"[^\s:;=#]+[ \t]*(?::{1,3}|[?+!])?="
)


def makefile_has_target(repo_root: Path, target: str) -> bool:
    try:
        text = (repo_root / "Makefile").read_text()
    except (OSError, UnicodeError):
        return False

    # Make targets sit at column zero; recipe bodies are tab-indented, so an
    # indented literal (define block, here-doc) is not a target.
    for line in text.splitlines():
        if not line or line[0].isspace():
            continue
        header = _MAKE_HEADER.match(line)
        if not header:
            continue
        targets, tail = header.groups()
        if "=" in targets or target not in targets.split():
            continue
        # A target-specific variable assignment does not define a recipe target.
        if not _MAKE_TARGET_ASSIGNMENT.match(tail.removeprefix(":")):
            return True
    return False


def package_json_has_script(repo_root: Path, name: str) -> bool:
    """Check for a nonempty command in npm's top-level scripts object."""
    try:
        # utf-8-sig: npm strips a leading byte order mark before parsing.
        package = json.loads(
            (repo_root / "package.json").read_text(encoding="utf-8-sig")
        )
    except (OSError, ValueError):
        return False
    scripts = package.get("scripts") if isinstance(package, dict) else None
    command = scripts.get(name) if isinstance(scripts, dict) else None
    return isinstance(command, str) and bool(command)
