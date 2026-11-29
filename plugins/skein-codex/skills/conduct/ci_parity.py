"""CI parity entrypoint detection (stdlib only)."""

from __future__ import annotations

from pathlib import Path

from .repo_probes import (
    justfile_has_recipe,
    makefile_has_target,
    package_json_has_script,
)


def detect_ci_entrypoint(repo_root: Path) -> tuple[str, str] | None:
    """Return ``(kind, cmd)`` for the first detected local CI entrypoint."""
    if justfile_has_recipe(repo_root, "ci"):
        return ("just", "just ci")

    if makefile_has_target(repo_root, "ci"):
        return ("make", "make ci")

    if package_json_has_script(repo_root, "ci"):
        return ("npm", "npm run ci")

    if (repo_root / "Cargo.toml").exists():
        return ("cargo", "cargo test --all")

    return None
