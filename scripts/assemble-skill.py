#!/usr/bin/env python3
"""Expand a split SKILL.md back into its full contract text.

The largest skills keep a short SKILL.md and move step detail into files that
Claude reads when it reaches the step. Contract tests pin prose that may live in
either place, so they read the assembled text instead of one file.

Three forms are expanded:

  <!-- BEGIN REFERENCE: references/x.md -->  the block, pointer text included, is
  ...                                        replaced by the reference body
  <!-- END REFERENCE -->

  {{> references/x.md}}                      the line is replaced by the body

  . "<skill root>"/steps/x.sh # inlined: x.sh  the line is replaced by the step
                                             source without its header comment

The last form is exact. <skill root> is "${CLAUDE_PLUGIN_ROOT}"/skills/<skill> in
plugins/skein and "$SKILL_DIR" in plugins/skein-codex, and the name after the
marker is the sourced file. Any other line with the marker is an error, because
the assembled text would hold a step that the live recipe cannot source.

The header of a step file ends at its one "# --- body ---" line. Before that line
it may hold only blank lines, comments and one guard for its mirror's root. The
guard is the shell's no-op command, a colon, with one argument:

    : "${CLAUDE_PLUGIN_ROOT:?...}"    in plugins/skein
    : "${SKILL_DIR:?...}"             in plugins/skein-codex

Any other line is an error, because the shell would run it and the assembled text
would not show it. A carriage return anywhere in a step file is an error too: the
shell does not end a line there, so a comment could seem to hold code.

Blocks do not nest. A BEGIN inside an open block, an END without a BEGIN and a
block that never ends are errors, because each would drop or keep the wrong text.
A reference that reaches itself again is an error. Using one twice is not.

Links between the parts are rewritten back to in-page anchors.

Usage:
  assemble-skill.py <SKILL.md>           print the assembled text
  assemble-skill.py --view <repo root>   print the root of a cached plugins/ tree
                                         with every SKILL.md assembled and links
                                         to every other skill file
"""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import sys
import tempfile
import time
from pathlib import Path

BEGIN = re.compile(r"^<!-- BEGIN REFERENCE: (references/[A-Za-z0-9._-]+\.md) -->$")
END = "<!-- END REFERENCE -->"
INCLUDE = re.compile(r"^\{\{> (references/[A-Za-z0-9._-]+\.md)\}\}$")
INLINE_MARKER = "# inlined:"
INLINE = re.compile(r"^(\s*)(\. \S+/steps/([A-Za-z0-9._-]+\.sh) # inlined: .*)$")
HEADER = "<!-- reference:"
MAX_AGE_SECONDS = 24 * 60 * 60
ROOT_GUARD = (
    '[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || '
    '{ echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; '
    "exit 1; }"
)
STEP_BODY = "# --- body ---"


class AssembleError(Exception):
    """A split skill that cannot be reassembled."""


def reference_body(path: Path) -> list[str]:
    """Return the lines without the header and its blank."""
    # No shell reads this file, so CRLF may stand for LF here, unlike in a step file.
    lines = path.read_text(encoding="utf-8").splitlines()
    if len(lines) < 2 or not lines[0].startswith(HEADER) or lines[1]:
        raise AssembleError(f"{path}: expected a '{HEADER}' line, then a blank line")
    return lines[2:]


def step_body(path: Path, variable: str) -> list[str]:
    """Return the lines after the marker, once nothing before it can run."""
    # Split as the shell does. splitlines() also ends a line at a form feed, and
    # read_text() turns a carriage return into a line end.
    lines = path.read_bytes().decode("utf-8").removesuffix("\n").split("\n")
    for number, line in enumerate(lines, 1):
        if "\r" in line:
            raise AssembleError(f"{path}:{number}: carriage return")
    if STEP_BODY not in lines:
        raise AssembleError(f"{path}: missing '{STEP_BODY}'")
    body = lines.index(STEP_BODY) + 1
    if STEP_BODY in lines[body:]:
        second = lines.index(STEP_BODY, body) + 1
        raise AssembleError(f"{path}:{second}: a second '{STEP_BODY}'")
    guard = re.compile(rf': "\$\{{{variable}:\?[^"$`\\{{}}]*\}}"')
    guards = 0
    for number, line in enumerate(lines[: body - 1], 1):
        text = line.strip(" \t")
        if not text or text.startswith("#"):
            continue
        guards += 1
        if guards > 1 or not guard.fullmatch(line):
            raise AssembleError(
                f"{path}:{number}: only blank lines, comments and one {variable} "
                f"guard may stand before '{STEP_BODY}', got: {text}"
            )
    return lines[body:]


def sourced_step(line: str, skill_dir: Path) -> tuple[str, Path, str]:
    """Return the indent, the step file and the root variable of a source line."""
    skill = skill_dir.resolve()
    root, variable = {
        "skein": (
            f'"${{CLAUDE_PLUGIN_ROOT}}"/skills/{skill.name}',
            "CLAUDE_PLUGIN_ROOT",
        ),
        "skein-codex": ('"$SKILL_DIR"', "SKILL_DIR"),
    }.get(skill.parent.parent.name, ("", ""))
    if not root:
        raise AssembleError(f"{skill}: no known root for a source line: {line.strip()}")
    match = INLINE.match(line)
    if not match or match[2] != f". {root}/steps/{match[3]} # inlined: {match[3]}":
        raise AssembleError(
            f"{skill}: expected '. {root}/steps/<name>.sh # inlined: <name>.sh', "
            f"got: {line.strip()}"
        )
    return match[1], skill_dir / "steps" / match[3], variable


def block_end(lines: list[str], begin: int) -> int:
    """Return the index of the END that closes the block opened at `begin`."""
    for index in range(begin + 1, len(lines)):
        if lines[index] == END:
            return index
        if BEGIN.match(lines[index]):
            raise AssembleError(
                f"line {index + 1}: {lines[index]} inside the open block: {lines[begin]}"
            )
    raise AssembleError(f"unterminated block: {lines[begin]}")


def expand(
    lines: list[str], skill_dir: Path, used: list[str], active: tuple[str, ...] = ()
) -> list[str]:
    def referenced(name: str) -> list[str]:
        if name in active:
            chain = " -> ".join([*active[active.index(name) :], name])
            raise AssembleError(f"{skill_dir}: reference cycle: {chain}")
        used.append(name)
        body = reference_body(skill_dir / name)
        return expand(body, skill_dir, used, (*active, name))

    out: list[str] = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if match := BEGIN.match(line):
            end = block_end(lines, index)
            out += referenced(match[1])
            index = end
        elif line == END:
            raise AssembleError(f"line {index + 1}: {END} without a BEGIN")
        elif match := INCLUDE.match(line):
            out += referenced(match[1])
        elif INLINE_MARKER in line:
            indent, step, variable = sourced_step(line, skill_dir)
            out += [
                indent + body_line if body_line else body_line
                for body_line in step_body(step, variable)
            ]
        else:
            out.append(line)
        index += 1
    return out


def assemble(skill_md: Path) -> tuple[str, list[str]]:
    """Return the full contract text and the reference files it came from."""
    used: list[str] = []
    lines = expand(
        skill_md.read_text(encoding="utf-8").splitlines(), skill_md.parent, used
    )
    # Only the Claude mirror carries plugin-root guards, so with them in place the
    # mirrors could not be compared.
    kept = [
        line.replace(f"{ROOT_GUARD}; ", "")
        for line in lines
        if line.strip() != ROOT_GUARD
    ]
    text = "\n".join(kept) + "\n"
    if used:
        names = "|".join(re.escape(Path(name).name) for name in used)
        text = re.sub(
            rf"\]\((?:(?:\.\./)?SKILL\.md|(?:references/)?(?:{names}))(#[^)]*)\)",
            r"](\1)",
            text,
        )
        text = re.sub(r"\]\(\.\./([a-z-]+\.md)\)", r"](\1)", text)
    return text, used


def view(repo: Path) -> Path:
    """Build a tree with assembled SKILL.md files and links to everything else.

    The tree is content-addressed, so concurrent tests share it and an edit never
    reads a stale copy.
    """
    repo = repo.resolve()
    skills = sorted(repo.glob("plugins/*/skills/*/SKILL.md"))
    texts = {skill: assemble(skill)[0] for skill in skills}
    shared = sorted({skill.parent.parent for skill in skills})
    shared += sorted({directory.parent for directory in shared})
    listed = [*(skill.parent for skill in skills), *shared]
    entries = sorted(
        str(entry) for directory in listed for entry in directory.iterdir()
    )
    digest = hashlib.sha256("\0".join([*entries, *texts.values()]).encode())
    cache = Path(tempfile.gettempdir()) / f"skein-assembled-{os.getuid()}"
    cache.mkdir(mode=0o700, exist_ok=True)
    if cache.is_symlink() or cache.stat().st_uid != os.getuid():
        raise AssembleError(f"refusing shared cache directory: {cache}")
    target = cache / digest.hexdigest()[:16]
    # A concurrent run can prune or rename any entry between two calls here.
    try:
        os.utime(target)
        return target
    except FileNotFoundError:
        pass
    for old in cache.iterdir():
        try:
            age = time.time() - old.stat().st_mtime
        except FileNotFoundError:
            continue
        if age > MAX_AGE_SECONDS:
            shutil.rmtree(old, ignore_errors=True)
    staged = Path(tempfile.mkdtemp(dir=cache))
    for skill, text in texts.items():
        directory = staged / skill.parent.relative_to(repo)
        directory.mkdir(parents=True)
        for entry in skill.parent.iterdir():
            if entry != skill:
                (directory / entry.name).symlink_to(entry)
        (directory / "SKILL.md").write_text(text, encoding="utf-8")
    for directory in shared:
        for entry in directory.iterdir():
            linked = staged / entry.relative_to(repo)
            if not linked.exists():
                linked.symlink_to(entry)
    try:
        staged.rename(target)
    except OSError:
        shutil.rmtree(staged)
        if not target.exists():
            raise
    return target


def main(argv: list[str]) -> int:
    want_view = argv[:1] == ["--view"]
    args = argv[1:] if want_view else argv
    if len(args) != 1 or args[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        if want_view:
            print(view(Path(args[0])))
        else:
            sys.stdout.write(assemble(Path(args[0]))[0])
    except (AssembleError, OSError) as error:
        print(f"assemble-skill: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
