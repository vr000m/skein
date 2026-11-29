"""Read-only probes for repository commands (stdlib only).

Shared by phase-test resolution and lint detection in ``conductor.py`` and by
CI-entrypoint detection in ``ci_parity.py``. Every probe takes the repository
root and the recipe, target or script name.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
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


def makefile_has_target(repo_root: Path, target: str) -> bool:
    """Detect an explicit rule in GNU Make's database before it builds goals."""
    if not (repo_root / "Makefile").is_file():
        return False

    # Capture the parsed database before Make promotes .PHONY prerequisites
    # to targets, searches implicit rules, or remakes included makefiles.
    # Question mode alone can still run recursive recipes.
    marker = "skein: end of Makefile probe"
    try:
        with tempfile.TemporaryDirectory(prefix="skein-make-") as scratch:
            stop = Path(scratch).resolve() / "stop.mk"
            stop.write_text(f"$(error {marker})\n", encoding="ascii")
            env = {**os.environ, "LC_ALL": "C"}
            for name in ("MAKEFLAGS", "GNUMAKEFLAGS", "MFLAGS", "MAKEFILES"):
                env.pop(name, None)
            result = subprocess.run(
                ["make", "-sqp", "-f", "Makefile", "-f", str(stop), "--", target],
                cwd=repo_root,
                env=env,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                check=False,
                encoding="utf-8",
                errors="surrogateescape",
                timeout=5,
            )
    except (OSError, subprocess.SubprocessError):
        return False
    diagnostics = result.stderr.splitlines()
    if result.returncode != 2 or diagnostics[-1:] != [
        f"{stop}:1: *** {marker}.  Stop."
    ]:
        return False
    # GNU Make can defer a failed mandatory include until its remake phase.
    if any(
        re.fullmatch(
            r".+:\d+: (?!warning: ).+: (?:No such file or directory|Not a directory|Is a directory|"
            r"Permission denied|Too many levels of symbolic links)",
            line,
        )
        for line in diagnostics[:-1]
    ):
        return False

    _, section, database = result.stdout.rpartition("\n# Files\n")
    if not section:
        return False
    header = re.compile(rf"^{re.escape(target)}::?(?=[ \t]|$)")
    for entry in database.split("\n\n"):
        line = entry.lstrip("\n").partition("\n")[0]
        match = header.match(line)
        if match is None:
            continue
        # Make 3.81 reports newer assignment operators as prerequisites.
        if not {"=", ":=", "::=", ":::=", "?=", "+=", "!="}.intersection(
            line[match.end() :].split()
        ):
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
