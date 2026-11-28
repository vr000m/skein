"""CI parity entrypoint detection (stdlib only)."""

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
        if line.startswith(("ci:", "ci :")):
            return True
    return False


def _package_json_has_ci(path: Path) -> bool:
    try:
        text = path.read_text()
    except OSError:
        return False
    return '"scripts"' in text and '"ci"' in text


def detect_ci_entrypoint(repo_root: Path) -> tuple[str, str] | None:
    """Return ``(kind, cmd)`` for the first detected local CI entrypoint."""
    if justfile_has_recipe(repo_root, "ci"):
        return ("just", "just ci")

    makefile = repo_root / "Makefile"
    if makefile.exists() and _makefile_has_ci(makefile):
        return ("make", "make ci")

    package_json = repo_root / "package.json"
    if package_json.exists() and _package_json_has_ci(package_json):
        return ("npm", "npm run ci")

    if (repo_root / "Cargo.toml").exists():
        return ("cargo", "cargo test --all")

    return None
