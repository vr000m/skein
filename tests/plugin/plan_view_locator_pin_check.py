"""Pin plan-view's permissive Status reader against the marker.py locator.

plan-view's ``generate.py`` serves consumer repos, so it stays permissive (no
fence tracking, any bold-line or table form). The ``marker.py`` locator is
strict (first unfenced ``**Status**:`` line in the header block). The two must
agree on the plain case, and their known divergences are pinned here as
expected-different rows so a change to either reader is a visible test change.

Run by ``tests/plugin/test-plan-view-locator-pin.sh``.
"""

from __future__ import annotations

import importlib.util
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


marker = load("pin_marker", ROOT / "scripts" / "marker.py")
readers = {
    "claude": load(
        "pin_pv_claude", ROOT / "plugins/skein/skills/plan-view/generate.py"
    ),
    "codex": load(
        "pin_pv_codex", ROOT / "plugins/skein-codex/skills/plan-view/generate.py"
    ),
}

TMP = Path(tempfile.mkdtemp(prefix="pv-pin-"))
passed = failed = 0


def check(label: str, ok: bool, detail: str = "") -> None:
    global passed, failed
    if ok:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label} {detail}", file=sys.stderr)


def locator_value(text: str) -> str | None:
    """The value on the line the marker.py locator picks, or None."""
    path = TMP / "plan.md"
    path.write_bytes(text.encode("utf-8"))
    line_no = marker.lifecycle_line_numbers(path)[0]
    if line_no is None:
        return None
    line = text.split("\n")[line_no - 1]
    return line[len("**Status**:") :].strip()


def view_value(reader, text: str) -> str:
    return reader._find_status_string(text)


def case(name: str, text: str, *, agree: bool, loc_expected, view_expected) -> None:
    got_loc = locator_value(text)
    check(
        f"locator {name}: {loc_expected!r}", got_loc == loc_expected, f"got {got_loc!r}"
    )
    for harness, reader in readers.items():
        got_view = view_value(reader, text)
        check(
            f"plan-view[{harness}] {name}: {view_expected!r}",
            got_view == view_expected,
            f"got {got_view!r}",
        )
        same = got_loc is not None and got_loc == got_view
        check(
            f"{name} [{harness}]: readers {'agree' if agree else 'differ (expected)'}",
            same is agree,
        )


HEAD = "# Task: demo\n\n"
TAIL = "\n## Objective\n\ntext\n\n<!-- reviewed: YYYY-MM-DD @ <hash> -->\n"

# The agree case: one unfenced header `**Status**:` line, nothing Status-shaped before it.
case(
    "plain header Status",
    HEAD + "**Status**: In Progress\n**Component**: demo\n" + TAIL,
    agree=True,
    loc_expected="In Progress",
    view_expected="In Progress",
)
case(
    "Status with no space after the colon",
    HEAD + "**Status**:Shipped\n**Component**: demo\n" + TAIL,
    agree=True,
    loc_expected="Shipped",
    view_expected="Shipped",
)

# Known divergences (expected different).
case(
    "fenced Status line before the real one",
    HEAD + "```\n**Status**: Fenced\n```\n**Status**: Real\n" + TAIL,
    agree=False,
    loc_expected="Real",
    view_expected="Fenced",
)
case(
    "table-row Status plus a body bold Status line",
    HEAD
    + "| **Status** | Table |\n"
    + TAIL.replace("text\n", "text\n\n**Status**: Body\n"),
    agree=False,
    loc_expected=None,
    view_expected="Body",
)
case(
    "**Status:** form",
    HEAD + "**Status:** Colon form\n" + TAIL,
    agree=False,
    loc_expected=None,
    view_expected="Colon form",
)
case(
    "empty Status value",
    HEAD + "**Status**:\n**Component**: demo\n" + TAIL,
    agree=False,
    loc_expected="",
    view_expected="**Component**: demo",
)

print(f"\nSummary: {passed} passed, {failed} failed")
sys.exit(0 if failed == 0 and passed > 0 else 1)
