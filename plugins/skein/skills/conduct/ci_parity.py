"""CI parity entrypoint detection (stdlib only).

Phase 3 of the autonomous-mode plan: at end-of-plan, the conductor dispatches a
CI-parity worker that runs whatever the repo treats as "CI" locally. This
module owns the detection of which command to run.

Detection priority (workflows intentionally dropped — not locally executable
without external tooling like ``act``):

  1. ``just ci``           — ``justfile``/``Justfile`` with a column-zero ``ci``
                             recipe callable without arguments.
  2. ``make ci``           — ``Makefile`` with a ``ci:`` target.
  3. ``npm run ci``        — ``package.json`` with a ``"ci"`` script entry.
  4. ``cargo test --all``  — ``Cargo.toml`` present at the repo root.

Returns ``(kind, cmd)`` for the first match, or ``None`` if no entrypoint can
be detected. ``--ci-cmd CMD`` on ``ConductOptions`` bypasses this detection.
"""

from __future__ import annotations

import re
from pathlib import Path

_JUST_HEADER_TOKEN = re.compile(r"""'[^']*'|"(?:\\.|[^"\\])*"|`[^`]*`|[()]|:=|:""")
_JUST_OPTIONAL_PARAMS = re.compile(
    r"(?:[ \t]+(?:\*\$?[\w-]+|[+*]?\$?[\w-]+[ \t]*=[ \t]*\S+))*[ \t]*"
)


def _just_recipe_takes_no_args(header: str) -> bool:
    # Mask quoted and parenthesized defaults so spaces and colons inside them
    # don't look like parameter boundaries or the recipe's dependency separator.
    parts: list[str] = []
    depth = start = 0
    for match in _JUST_HEADER_TOKEN.finditer(header):
        token = match[0]
        if depth == 0:
            parts.append(header[start : match.start()])
            if token in (":", ":="):
                return token == ":" and bool(
                    _JUST_OPTIONAL_PARAMS.fullmatch("".join(parts))
                )
            parts.append("value")
        if token == "(":
            depth += 1
        elif token == ")":
            depth -= 1
        start = match.end()
    return False


def justfile_has_recipe(repo_root: Path, recipe: str) -> bool:
    """Detect a column-zero recipe that can be invoked without arguments."""
    prefix = re.compile(rf"^@?{re.escape(recipe)}(?=[ \t:]|$)")
    for name in ("justfile", "Justfile"):
        try:
            text = (repo_root / name).read_text()
        except (OSError, UnicodeError):
            continue
        for line in text.splitlines():
            match = prefix.match(line)
            if match and _just_recipe_takes_no_args(line[match.end() :]):
                return True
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
    # Reads both ``justfile`` and the capitalised ``Justfile`` form.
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
