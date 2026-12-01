"""CI parity entrypoint detection (stdlib only)."""

from __future__ import annotations

from pathlib import Path

from .repo_probes import (
    justfile_has_recipe,
    makefile_has_target,
    package_json_has_script,
    probe_timed_out,
)


def detect_ci_entrypoint(
    repo_root: Path, notes: list[str] | None = None
) -> tuple[str, str] | None:
    """Return the first local CI entrypoint, stopping on a probe timeout."""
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
