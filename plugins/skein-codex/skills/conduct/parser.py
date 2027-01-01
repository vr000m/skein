"""Plan-parsing helpers for the conduct skill.

Pure regex + string munging. No I/O beyond reading plan text that the caller
has already loaded. Mirrors the algorithm documented in SKILL.md so main Codex
can either invoke this module or inline the equivalent logic.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass, field

from conduct.marker import last_marker_index

# A phase title with its optional trailing parenthetical split off. Heading and
# Progress titles both go through this one pattern, so they agree on where the
# parenthetical starts (a title that is only a parenthetical keeps it). A
# title must start with a non-space character: Python's \s includes NBSP, so a
# heading whose title is only spaces or NBSP is not a phase.
_TITLE_TAIL = r"(\S.*?)\s*(\([^)]*\))?\s*$"

PHASE_HEADING_RE = re.compile(r"^###\s+Phase\s+(\S+?)\s*[:—–]\s*" + _TITLE_TAIL)
_TITLE_RE = re.compile(_TITLE_TAIL)
# A phase heading with no title: not a phase, but it still ends the phase
# above it, so its body cannot pass for that phase's contract.
_UNTITLED_PHASE_HEADING_RE = re.compile(r"^###\s+Phase\s+\S+?\s*[:—–]\s*$")

TEST_COMMAND_RE = re.compile(r"^\*\*Test command:\*\*\s+`([^`]+)`\s*$")

VALIDATION_COMMAND_RE = re.compile(r"^\*\*Validation cmd:\*\*\s+`([^`]+)`\s*$")

IMPL_FILES_RE = re.compile(r"^\*\*Impl files:\*\*\s+(.+?)\s*$")
TEST_FILES_RE = re.compile(r"^\*\*Test files:\*\*\s+(.+?)\s*$")

_APP_CHECK_KEY = r"(?:\*\*)?App Check(?:\*\*)?"
_HEADER_PREFIX = re.compile(
    r"^\s*(?:(?:>\s*|(?:[-*+]|[0-9]+[.)]|\[[ xX]\]|#{3,6})\s+))*"
)
# Any other line that starts with the field's name and gives it a value, or
# stops there. Prose goes on with another word.
_FIELD_LIKE = re.compile(
    r"^(?:<!--|<\w[^>]*>|[^\w<]|_)*App[\s_-]*Check"
    r"(?:</?\w[^>]*>|\([^)]*\)|[*_`~\s])*"
    r"(?:[:=|]|(?:[-–—][-–—\s]*)?(?:none|required)\W*$|(?:-->\s*)?$)",
    re.IGNORECASE,
)
_UNBOLD_FIELD = re.compile(r"^App Check\s*:", re.IGNORECASE)
APP_CHECK_RE = re.compile(
    rf"^(?:"
    rf"\|\s*{_APP_CHECK_KEY}\s*(?::(?:\*\*)?\s*)?\|\s*:?\s*"
    rf"|{_APP_CHECK_KEY}\s*:(?:\*\*)?\s*)((?:(?!<!--)[^\s|(])*)",
    re.IGNORECASE,
)
_APP_CHECK_REMARK = re.compile(r"\s*(\||\(|<!--)")
_PARENTHESIS = re.compile(r"[()]")

CHECKBOX_RE = re.compile(r"^\s*-\s+\[(?P<mark>[ xX])\]")

PROGRESS_ITEM_RE = re.compile(
    r"^\s*-\s+\[(?P<mark>[ xX])\]\s+Phase\s+(?P<label>\S+?)\s*[:—–]\s*(?P<title>\S.*?)\s*$"
)


IMPLEMENTATION_CHECKLIST_HEADING = "## Implementation Checklist"
PROGRESS_HEADING = "## Progress"


@dataclass
class Phase:
    position: int  # 0-based document order
    label: str  # verbatim from heading (e.g. "3", "3a")
    title: str
    body_lines: list[str] = field(default_factory=list)
    impl_files: list[str] | None = None
    test_files: list[str] | None = None
    test_command: str | None = None
    validation_command: str | None = None
    is_complete: bool = False


def _app_check_suffix_is_annotation(suffix: str) -> bool:
    pos = 0
    while match := _APP_CHECK_REMARK.match(suffix, pos):
        if match[1] == "|":
            return True
        if match[1] == "<!--":
            end = suffix.find("-->", match.end())
            if end == -1:
                return False
            pos = end + 3
        else:
            depth = 1
            for paren in _PARENTHESIS.finditer(suffix, match.end()):
                depth += 1 if paren[0] == "(" else -1
                if depth == 0:
                    pos = paren.end()
                    break
            else:
                return False
    return not suffix[pos:].strip()


def parse_app_check(plan_text: str) -> str:
    """Require the check when any header field asks for it."""
    lines = plan_text.splitlines()
    marker = last_marker_index(lines)
    if marker is None:
        marker = last_marker_index(lines, include_placeholder=True)

    fields = []
    unknown = False
    for number, line in enumerate(lines[:marker], start=1):
        if line.startswith("## "):
            break
        content = _HEADER_PREFIX.sub("", line, count=1)
        match = APP_CHECK_RE.match(content)
        if match:
            value = match[1].strip("`*")
            tail = content[match.end() :].strip()
            if content.startswith("|"):
                tail = tail.removesuffix("|").rstrip()
            if _app_check_suffix_is_annotation(tail):
                tail = ""
            unknown |= value not in {"none", "required"} or bool(tail)
            fields.append((number, value, f"{value} {tail}" if tail else value))
        if (not match and _FIELD_LIKE.match(content)) or _UNBOLD_FIELD.match(content):
            print(
                f"conduct: nonstandard App Check field on line {number}: {content!r}",
                file=sys.stderr,
            )

    values = {value for _, value, _ in fields}
    if len(values) > 1 or unknown:
        issues = []
        if len(values) > 1:
            issues.append("conflicting App Check values")
        if unknown:
            issues.append("unknown App Check value")
        details = ", ".join(f"line {number}: {text!r}" for number, _, text in fields)
        print(f"conduct: {', '.join(issues)} ({details})", file=sys.stderr)
    return "required" if "required" in values else "none"


def _split_checklist(plan_text: str) -> list[str]:
    lines = plan_text.splitlines()
    try:
        start = next(
            i
            for i, line in enumerate(lines)
            if line.strip() == IMPLEMENTATION_CHECKLIST_HEADING
        )
    except StopIteration:
        return []
    return lines[start + 1 :]


def _title_forms(core: str, parenthetical: str | None) -> tuple[str, str]:
    """``(core, full)``: the title without and with its trailing parenthetical."""
    core = core.strip()
    return core, f"{core} {parenthetical}" if parenthetical else core


def _progress_entries(
    plan_text: str,
) -> list[tuple[str, tuple[str, str], bool]] | None:
    """``(label, (core, full) title, is_done)`` per ``## Progress`` entry in
    document order, or ``None`` when the section is absent. See
    ``parse_progress``."""
    lines = plan_text.splitlines()
    # Scan only below the (real) marker line so a stray ``## Progress`` placed
    # above the marker — where edits would bust the hash — does not bind.
    marker_idx = last_marker_index(lines)
    scan_start = marker_idx + 1 if marker_idx is not None else 0
    try:
        start = next(
            i
            for i, line in enumerate(lines[scan_start:], start=scan_start)
            if line.strip() == PROGRESS_HEADING
        )
    except StopIteration:
        return None
    entries: list[tuple[str, tuple[str, str], bool]] = []
    for line in lines[start + 1 :]:
        if line.startswith("## "):
            break
        match = PROGRESS_ITEM_RE.match(line)
        if not match:
            continue
        title = _TITLE_RE.match(match.group("title"))
        entries.append(
            (
                match.group("label"),
                _title_forms(title.group(1), title.group(2)),
                match.group("mark").lower() == "x",
            )
        )
    return entries


def parse_progress(plan_text: str) -> dict[str, bool] | None:
    """Return ``{phase_label: is_done}`` parsed from the ``## Progress`` section,
    or ``None`` if the section is absent.

    The Progress section lives below the review marker — it is the conductor-
    and user-editable workspace and is excluded from the marker hash. Each
    entry is a checkbox of the form::

        - [ ] Phase 1: First
        - [x] Phase 2: Second

    Only ``## Progress`` headings *below* a real review marker are honoured. A
    ``## Progress`` heading placed in the contract (above the marker) is
    ignored, since edits to it would invalidate the marker — the safer behaviour
    is to treat it as not-a-workspace and fall back to body checkboxes.

    Returns ``None`` when the section is absent so callers can distinguish
    "no Progress section, fall back to body checkboxes" from "Progress section
    present but this label isn't listed → phase not done".
    """
    entries = _progress_entries(plan_text)
    if entries is None:
        return None
    return {label: done for label, _title, done in entries}


def parse_phases(plan_text: str) -> list[Phase]:
    """Return phases in document order, with per-phase slot values filled in.

    Completion is sourced from the ``## Progress`` section (preferred, lives
    below the marker so editing it does not invalidate the review marker). For
    backward compatibility with plans authored before the workspace split,
    phases without a Progress entry fall back to in-body checkbox ticks.
    """
    checklist_lines = _split_checklist(plan_text)
    phases: list[Phase] = []
    heading_titles: list[tuple[str, str]] = []
    current: Phase | None = None

    for line in checklist_lines:
        heading = PHASE_HEADING_RE.match(line)
        if heading:
            current = Phase(
                position=len(phases),
                label=heading.group(1),
                title=heading.group(2).strip(),
            )
            phases.append(current)
            heading_titles.append(_title_forms(heading.group(2), heading.group(3)))
            continue
        if _UNTITLED_PHASE_HEADING_RE.match(line):
            current = None
            continue
        if current is None:
            continue
        # Only a top-level (`## `) section boundary ends the current phase. A
        # new phase heading is already matched above. A non-Phase `### ` line
        # (e.g. a `### Notes` subheading inside the phase body) is absorbed as
        # body content rather than silently dropping the rest of the phase.
        if line.startswith("## "):
            current = None
            continue
        current.body_lines.append(line)

    entries = _progress_entries(plan_text)
    progress = None if entries is None else {label: done for label, _t, done in entries}
    label_counts: dict[str, int] = {}
    for phase in phases:
        label_counts[phase.label] = label_counts.get(phase.label, 0) + 1
    shared_ticks = _shared_label_ticks(phases, heading_titles, entries or [])
    for phase in phases:
        phase.impl_files = _parse_file_list(phase.body_lines, IMPL_FILES_RE)
        phase.test_files = _parse_file_list(phase.body_lines, TEST_FILES_RE)
        phase.test_command = _parse_backtick_command(phase.body_lines, TEST_COMMAND_RE)
        phase.validation_command = _parse_backtick_command(
            phase.body_lines, VALIDATION_COMMAND_RE
        )
        if progress is None:
            # Old-format plan with no Progress section: source completion from
            # in-body checkboxes (legacy fallback).
            phase.is_complete = _all_checkboxes_ticked(phase.body_lines)
        else:
            # Progress section is authoritative. A label missing from it means
            # not-done — do not silently fall back to body checkboxes (which on
            # the new template are plain bullets and never tick).
            if label_counts[phase.label] > 1:
                phase.is_complete = phase.position in shared_ticks
            else:
                phase.is_complete = progress.get(phase.label, False)

    return phases


def _shared_label_ticks(
    phases: list[Phase],
    heading_titles: list[tuple[str, str]],
    entries: list[tuple[str, tuple[str, str], bool]],
) -> set[int]:
    """Positions of phases with a shared label that a ticked Progress entry
    names. An entry names the phases whose full title (parenthetical included)
    equals its own; failing that, the one phase whose title without the
    parenthetical equals its own. An entry that fits several phases only by
    that shorter title names none, so one tick never completes two phases."""
    ticked: set[int] = set()
    for label, (core, full), done in entries:
        if not done:
            continue
        same_label = [p.position for p in phases if p.label == label]
        if len(same_label) < 2:
            continue
        exact = [i for i in same_label if heading_titles[i][1] == full]
        if exact:
            ticked.update(exact)
            continue
        loose = [i for i in same_label if heading_titles[i][0] == core]
        if len(loose) == 1:
            ticked.update(loose)
    return ticked


def _parse_file_list(
    body_lines: list[str], pattern: re.Pattern[str]
) -> list[str] | None:
    for line in body_lines:
        match = pattern.match(line)
        if match:
            raw = match.group(1).strip()
            if raw.lower() in {"none", "n/a", "-"}:
                return []
            items = []
            for item in raw.split(","):
                normalized = item.strip().strip("`").strip()
                if normalized:
                    items.append(normalized)
            return items
    return None


def _parse_backtick_command(
    body_lines: list[str], pattern: re.Pattern[str]
) -> str | None:
    matches = [pattern.match(line) for line in body_lines]
    matches = [m for m in matches if m]
    if not matches:
        return None
    return matches[0].group(1)


def _parse_test_command(body_lines: list[str]) -> str | None:
    """Back-compat alias used by older call sites and tests."""
    return _parse_backtick_command(body_lines, TEST_COMMAND_RE)


def _all_checkboxes_ticked(body_lines: list[str]) -> bool:
    ticked = 0
    total = 0
    for line in body_lines:
        match = CHECKBOX_RE.match(line)
        if not match:
            continue
        total += 1
        if match.group("mark").lower() == "x":
            ticked += 1
    return total > 0 and ticked == total


_GLOB_CHARS = ("*", "?", "[")


def _has_glob(path: str) -> bool:
    return any(ch in path for ch in _GLOB_CHARS)


def files_overlap(impl: list[str] | None, test: list[str] | None) -> bool:
    """Return True if declared impl and test paths could share any file.

    Conservative on globs: if any entry contains ``*``, ``?``, or ``[``, we
    cannot prove disjointness with literal-prefix matching, so we report
    overlap → caller falls back to sequential. Callers wanting precise glob
    expansion should resolve against ``git ls-files`` first and pass the
    materialised list in.

    If either list is missing or empty, returns False (caller decides fallback
    policy — typically 'sequential because missing slot').
    """
    if not impl or not test:
        return False
    if any(_has_glob(p) for p in impl) or any(_has_glob(p) for p in test):
        return True
    impl_set = {path.rstrip("/") for path in impl}
    test_set = {path.rstrip("/") for path in test}
    for a in impl_set:
        for b in test_set:
            if a == b or a.startswith(b + "/") or b.startswith(a + "/"):
                return True
    return False
