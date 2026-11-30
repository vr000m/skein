"""Read-only probes for repository commands (stdlib only)."""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
from pathlib import Path


def justfile_has_recipe(repo_root: Path, recipe: str) -> bool:
    """Detect an active local recipe callable without arguments or confirmation."""
    if any(
        os.environ.get(name, "false") != "false"
        for name in ("JUST_DRY_RUN", "JUST_NO_DEPS", "JUST_ALLOW_MISSING")
    ):
        return False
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
        recipes = root["recipes"]
        if recipe not in recipes:
            aliases = root["aliases"]
            target = aliases[recipe]
            if isinstance(target, dict):
                target = target["target"]
            if (
                not isinstance(target, str)
                or "::" in target
                or target in aliases
                or target not in recipes
            ):
                return False
            # Just can dump qualified alias targets as bare names. A matching
            # module entry makes the target ambiguous even if it exists at root.
            modules = list(root.get("modules", {}).values())
            while modules:
                module = modules.pop()
                if target in module["recipes"] or target in module.get("aliases", {}):
                    return False
                modules.extend(module.get("modules", {}).values())
            recipe = target
        if not all(
            parameter["default"] is not None
            or (parameter["kind"] == "star" and not parameter.get("min"))
            for parameter in recipes[recipe]["parameters"]
        ):
            return False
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
    except (
        OSError,
        subprocess.SubprocessError,
        ValueError,
        KeyError,
        TypeError,
        AttributeError,
    ):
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
        # Directory entries distinguish a shadowing file from a case alias.
        names = {entry.name for entry in repo_root.iterdir()}
        if os.path.lexists(repo_root / "GNUmakefile") or (
            "makefile" in names and "Makefile" in names
        ):
            return False
        if "Makefile" in names:
            makefile = "Makefile"
        elif "makefile" in names:
            makefile = "makefile"
        else:
            return False
        with tempfile.TemporaryDirectory(prefix="skein-make-") as scratch:
            stop = Path(scratch).resolve() / "stop.mk"
            stop.write_text(f"$(error {marker})\n", encoding="ascii")
            env = {**os.environ, "LC_ALL": "C"}
            for name in ("MAKEFLAGS", "GNUMAKEFLAGS", "MFLAGS", "MAKEFILES"):
                env.pop(name, None)
            result = subprocess.run(
                ["make", "-sqp", "-f", makefile, "-f", str(stop), "--", target],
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
    _, section, database = result.stdout.rpartition("\n# Files\n")
    if not section:
        return False
    entries = database.split("\n\n")

    # The stop file preempts Make's include-remake phase. A missing required
    # include is recoverable only with a visible rule that has a recipe.
    for line in diagnostics[:-1]:
        read_error = re.fullmatch(
            r".+?:\d+: (?!warning: )(.+): (No such file or directory|Not a directory|"
            r"Is a directory|Permission denied|Too many levels of symbolic links)",
            line,
        )
        if read_error is None:
            continue
        name, reason = read_error.groups()
        include = re.compile(rf"^{re.escape(name)}::?(?=[ \t]|$)")
        if reason != "No such file or directory" or not any(
            include.match(entry.lstrip("\n").partition("\n")[0])
            and re.search(r"^#  (?:commands|recipe) to execute \(", entry, re.MULTILINE)
            for entry in entries
        ):
            return False

    header = re.compile(rf"^{re.escape(target)}::?(?=[ \t]|$)")
    for entry in entries:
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
        package = json.loads(
            (repo_root / "package.json").read_text(encoding="utf-8-sig")
        )
    except (OSError, ValueError):
        return False
    scripts = package.get("scripts") if isinstance(package, dict) else None
    command = scripts.get(name) if isinstance(scripts, dict) else None
    return isinstance(command, str) and bool(command)
