"""Review-marker helpers for the conduct skill.

The review marker is a single comment line:

    <!-- reviewed: YYYY-MM-DD @ <sha1> -->

The marker acts as a divider between the **immutable contract** above it and
the **workspace** below it (``## Progress``, ``## Findings``, etc.). The hash
is ``git hash-object`` of the plan content above the marker line — anything
on the marker line or below is excluded from hashing. This means the user (or
the conductor) can tick progress checkboxes or append findings after
``/review-plan`` without invalidating the marker.

Locating the marker: the final marker-shaped line in the file wins. Marker-
shaped text in prose or code fences earlier in the plan is ignored. If no
marker line exists, the plan is hashed as-is.

Lifecycle mask: the *value* of the first unfenced ``**Status**:`` line and the
first unfenced ``**Completed**:`` line in the header block (everything above
the first ``## `` heading, or above the marker when there is none) is removed
before hashing, so a plan's status and completion date can change after
sign-off without staling the marker. The prefix and the line terminator stay in
the hashed bytes. ``lifecycle_line_numbers`` is the one locator for those two
lines; ``marker_holds_masked_hash`` says whether a plan was signed under the
masked rule. A marker signed under the old (unmasked) rule is still accepted,
so an old-signed plan stays valid until it is re-signed.

Note on crypto: the hash is SHA-1 (via ``git hash-object``). This is a
drift-detection stop-sign for plan edits, not a cryptographic authentication
of the plan body — an adversary who can edit the plan can also rewrite the
marker. Collision resistance is not part of the threat model.
"""

from __future__ import annotations

import hashlib
import re
import subprocess
from datetime import UTC, date, datetime
from pathlib import Path

MARKER_RE = re.compile(r"^<!-- reviewed: (\d{4}-\d{2}-\d{2}) @ ([0-9a-f]{40}) -->\s*$")
MARKER_PLACEHOLDER_RE = re.compile(r"^<!-- reviewed: YYYY-MM-DD @ <hash> -->\s*$")

FENCE_RE = re.compile(r"^\s*(```|~~~)")


def _scan_marker_lines(lines: list[str], *, include_placeholder: bool):
    """Yield the index of every unfenced line matching the real marker regex
    (or, when ``include_placeholder``, the template placeholder), in document
    order.

    This is the single fence-tracking + match core shared by
    ``last_marker_index`` (line index) and ``_marker_line_span`` (byte offset).
    Keeping one stateful traversal here means the two public/private locators
    can never disagree on *which* line is the marker — a drift that would let
    ``read_marker`` and ``compute_plan_hash`` anchor to different markers.

    Accepts lines split with **or** without keepends: each line is matched on
    ``line.rstrip("\\r\\n")``, so a trailing terminator (present only under
    ``splitlines(keepends=True)``) does not affect the match, and the marker
    regex's own ``\\s*$`` still tolerates trailing spaces.
    """
    in_fence = False
    for i, line in enumerate(lines):
        content = line.rstrip("\r\n")
        if FENCE_RE.match(content):
            in_fence = not in_fence
        elif not in_fence and (
            MARKER_RE.match(content)
            or (include_placeholder and MARKER_PLACEHOLDER_RE.match(content))
        ):
            yield i


def last_marker_index(
    lines: list[str], *, include_placeholder: bool = False
) -> int | None:
    """Return the index of the last marker line that is **not** inside a fenced
    code block, or ``None`` if no such line exists.

    ``include_placeholder`` lets `/review-plan` replace the template divider
    without treating it as a valid review marker during preflight.

    Public so ``parser.py`` (and other plan-walking code) can locate the
    contract/workspace boundary without re-implementing fence tracking.
    """
    last = None
    for i in _scan_marker_lines(lines, include_placeholder=include_placeholder):
        last = i
    return last


def _marker_line_span(plan_text: str) -> tuple[int, int] | None:
    """Return ``(start, end)`` byte offsets of the hash boundary line: the
    last unfenced real marker, or, when the plan has none, the last unfenced
    placeholder line. ``None`` if neither exists.

    ``start`` is the offset of the marker line's first character; ``end`` is
    the offset just past its line terminator. Offsets are reconstructed from
    ``splitlines(keepends=True)`` so they are exact even for CRLF input — the
    caller can slice ``plan_text`` byte-faithfully on either side.

    The placeholder counts only without a real marker (the hashing path
    consumes the template divider on first review). A placeholder quoted below
    a real marker is workspace text: were it the boundary, the hash would
    cover bytes other than the ones above the marker ``read_marker`` returns,
    and an unchanged plan would read as stale. So the boundary is always the
    line ``read_marker`` reads whenever that line exists. Both go through the
    same :func:`_scan_marker_lines` core. A plan without a placeholder below
    its last real marker hashes exactly as before.
    """
    lines = plan_text.splitlines(keepends=True)
    last_real = last_placeholder = None
    for i in _scan_marker_lines(lines, include_placeholder=True):
        if MARKER_RE.match(lines[i].rstrip("\r\n")):
            last_real = i
        else:
            last_placeholder = i
    last_idx = last_real if last_real is not None else last_placeholder
    if last_idx is None:
        return None
    start = sum(len(lines[k]) for k in range(last_idx))
    return start, start + len(lines[last_idx])


def strip_marker_for_hashing(plan_text: str) -> str:
    """Return the plan content above the marker line, ready for hashing.

    The marker line itself and **everything after it** are excluded — the
    workspace section (``## Progress``, ``## Findings``, etc.) lives below the
    marker and must not affect the hash. If no marker line is found, the plan
    is returned unchanged.

    **Byte-faithful.** The returned text is exactly ``plan_text`` truncated at
    the byte where the marker line begins — every byte above the marker is
    preserved verbatim, including blank lines immediately above it and the
    original line endings (LF or CRLF). This is the documented recipe ("take
    the plan with the marker line and everything after it stripped, pipe to
    ``git hash-object --stdin``"), so the hash this module computes equals
    ``git hash-object`` of the above-marker bytes that ``/review-plan`` writes
    and any byte-faithful external checker reproduces. Do **not** re-introduce
    trailing-blank trimming or ``splitlines``/``join`` normalization here: a
    plan with a blank line before its marker (the common markdown style) would
    then hash differently from what wrote it and report a false staleness.

    Locating the marker: scan for the last unfenced line that matches the
    marker regex, or the last unfenced placeholder when no real marker exists
    (so a plan documenting marker syntax in prose earlier in the file, or
    quoting the placeholder below its marker, is unaffected).
    """
    if not plan_text:
        return plan_text
    span = _marker_line_span(plan_text)
    if span is None:
        return plan_text
    return plan_text[: span[0]]


def _hash_stripped(plan_text: str) -> str:
    """Pipe the stripped plan text to ``git hash-object --stdin``."""
    proc = subprocess.run(
        ["git", "hash-object", "--stdin"],
        input=plan_text.encode("utf-8"),
        capture_output=True,
        check=True,
    )
    return proc.stdout.decode("utf-8").strip()


_LIFECYCLE_PREFIXES = ("**Status**:", "**Completed**:")
# The single-character line endings recognized by str.splitlines, which
# treats CRLF as one terminator. Keep all of them in the signed bytes.
_LINE_BREAKS = "\n\r\v\f\x1c\x1d\x1e\x85\u2028\u2029"


def _lifecycle_spans(plan_text: str, bound: int) -> list[tuple[int, int, int] | None]:
    """Locate the first unfenced ``**Status**:`` and ``**Completed**:`` lines in
    the header block of ``plan_text[:bound]``.

    Returns ``[status, completed]``; each entry is ``(line_number, value_start,
    value_end)`` or ``None``. ``line_number`` is 1-based, counted by
    ``splitlines`` like the marker and phase parsers. The value runs from just
    after the colon (spacing included) to the end of the line content.

    The header block ends at the first unfenced line that starts with ``## ``,
    or at ``bound`` (the marker line) when there is none. A line must start at
    column 0 with the exact prefix: an indented or list-item line, the
    ``**Status:**`` form and a table row do not match. Fence tracking uses the
    same ``FENCE_RE`` toggle as the marker scan.
    """
    found: list[tuple[int, int, int] | None] = [None, None]
    in_fence = False
    pos = 0
    for line_no, raw in enumerate(plan_text[:bound].splitlines(keepends=True), start=1):
        content = raw.rstrip(_LINE_BREAKS)
        if FENCE_RE.match(content):
            in_fence = not in_fence
        elif not in_fence:
            if content.startswith("## "):
                break
            for k, prefix in enumerate(_LIFECYCLE_PREFIXES):
                if found[k] is None and content.startswith(prefix):
                    found[k] = (line_no, pos + len(prefix), pos + len(content))
        pos += len(raw)
    return found


def _masked_prefix(plan_text: str, bound: int, end: int) -> str:
    """Return ``plan_text[:end]`` with the lifecycle value bytes of the header
    block (located within ``plan_text[:bound]``) removed. ``end >= bound``."""
    spans = sorted((s[1], s[2]) for s in _lifecycle_spans(plan_text, bound) if s)
    parts = []
    pos = 0
    for start, stop in spans:
        parts.append(plan_text[pos:start])
        pos = stop
    parts.append(plan_text[pos:end])
    return "".join(parts)


def _marker_bound(plan_text: str) -> int:
    """Offset where the hash boundary line starts, or the text length if the
    plan has none."""
    span = _marker_line_span(plan_text)
    return len(plan_text) if span is None else span[0]


def _masked_hash(plan_text: str) -> str:
    bound = _marker_bound(plan_text)
    return _hash_stripped(_masked_prefix(plan_text, bound, bound))


def _unmasked_hash(plan_text: str) -> str:
    return _hash_stripped(strip_marker_for_hashing(plan_text))


def _read_plan(plan_path: str | Path) -> str:
    """Read the plan as bytes and decode explicitly rather than via
    ``read_text``: ``read_text`` applies universal-newline translation
    (CRLF/CR → LF), which would silently rewrite line endings before hashing
    and make a CRLF plan hash differently from its on-disk bytes. The hash must
    match ``git hash-object`` of the literal above-marker bytes, so the read
    must be byte-faithful too."""
    return Path(plan_path).read_bytes().decode("utf-8")


def compute_plan_hash(plan_path: str | Path) -> str:
    """Return the masked plan hash: ``git hash-object`` of the bytes above the
    marker with the Status and Completed values removed (see the module
    docstring). This is the hash ``write_marker`` records. Streams via stdin —
    no temp file is created on disk.
    """
    return _masked_hash(_read_plan(plan_path))


def compute_unmasked_plan_hash(plan_path: str | Path) -> str:
    """Return ``git hash-object`` of the literal above-marker bytes: the hash an
    old-signed plan's marker records. Kept beside :func:`compute_plan_hash` so a
    caller that must accept an old-signed hash can name it explicitly."""
    return _unmasked_hash(_read_plan(plan_path))


def lifecycle_line_numbers(
    plan_path: str | Path,
) -> tuple[int | None, int | None]:
    """Return the 1-based line numbers of the masked ``**Status**:`` and
    ``**Completed**:`` lines (``None`` for a line the plan lacks or that the
    mask does not match). Used by the lifecycle edit in update-docs and
    ``/dev-plan complete``."""
    plan = _read_plan(plan_path)
    status, completed = _lifecycle_spans(plan, _marker_bound(plan))
    return (status[0] if status else None, completed[0] if completed else None)


def lifecycle_values(plan_path: str | Path) -> tuple[str | None, str | None]:
    """Return the maskable values, preserving spacing and distinguishing an
    empty value from an absent field. The plan lints use the same spans as the
    hash instead of looking up a line with their shell's line delimiters.
    """
    plan = _read_plan(plan_path)
    status, completed = _lifecycle_spans(plan, _marker_bound(plan))
    return (
        plan[status[1] : status[2]] if status else None,
        plan[completed[1] : completed[2]] if completed else None,
    )


def marker_holds_masked_hash(plan_path: str | Path) -> bool:
    """True when the plan has a real marker whose recorded hash equals the masked
    hash. False for a missing, placeholder or stale marker. A legacy marker
    also matches if its signed prefix already had empty lifecycle values.
    """
    marker = read_marker(plan_path)
    if marker is None:
        return False
    return marker[1] == compute_plan_hash(plan_path)


def read_marker(plan_path: str | Path) -> tuple[str, str] | None:
    """Return ``(iso_date, sha1)`` for the last marker-shaped line in the plan,
    or ``None`` if no marker line is found. Workspace content (``## Progress``
    etc.) below the marker is ignored.
    """
    lines = Path(plan_path).read_text(encoding="utf-8").splitlines()
    idx = last_marker_index(lines)
    if idx is None:
        return None
    match = MARKER_RE.match(lines[idx])
    return match.group(1), match.group(2)


def write_marker(plan_path: str | Path, when: date | None = None) -> str:
    """Append or replace the marker line. Returns the new sha1.

    The marker is written immediately after the immutable contract (everything
    above any pre-existing marker, or the whole plan if none). Workspace
    content below an existing marker is preserved verbatim.

    Idempotent: running this repeatedly on an unchanged plan yields the same
    marker hash, possibly with a newer date.

    Reads and writes bytes (decode/encode ``utf-8``) rather than ``read_text``/
    ``write_text``: text mode applies universal-newline translation, and the
    direction differs by platform (on Windows ``write_text`` would re-expand
    ``\\n`` to ``\\r\\n`` on disk). Since :func:`compute_plan_hash` validates the
    on-disk bytes byte-faithfully, any translation here that the validator does
    not see would record a hash over different bytes than land above the
    marker — marking the plan stale the instant it is written. Reading and
    writing raw bytes keeps both sides on the exact same bytes on every
    platform.
    """
    path = Path(plan_path)
    plan = path.read_bytes().decode("utf-8")
    above, below = _split_around_marker(plan)

    # Normalize the above-marker bytes to their final written form *before*
    # hashing: the marker line is placed immediately after ``above_text``, so
    # the bytes the validator later hashes are ``above_text`` — not ``above``.
    # When the source plan had no trailing newline, ``above_text`` gains one
    # here; hashing ``above`` instead would record the hash of bytes that are
    # never written above the marker, leaving the plan stale the instant it is
    # marked. Hash exactly what lands above the marker.
    above_text = above
    if above_text and above_text[-1] not in _LINE_BREAKS:
        above_text += "\n"

    # The recorded hash is the masked one: the Status and Completed values do
    # not count, so a later lifecycle edit leaves the marker valid. ``above_text``
    # is the whole prefix and the header bound is its end (the marker line is
    # appended right after it), so hash with an explicit bound rather than
    # re-locating a marker inside ``above_text``.
    sha = _hash_stripped(_masked_prefix(above_text, len(above_text), len(above_text)))
    iso = (when or datetime.now(UTC).date()).isoformat()
    marker_line = f"<!-- reviewed: {iso} @ {sha} -->"

    if below:
        # Preserve the workspace below the marker; ensure exactly one blank
        # line separates the marker from the workspace heading.
        below_stripped = below.lstrip("\n")
        new_text = f"{above_text}{marker_line}\n\n{below_stripped}"
        if not new_text.endswith("\n"):
            new_text += "\n"
    else:
        new_text = f"{above_text}{marker_line}\n"
    path.write_bytes(new_text.encode("utf-8"))
    return sha


def _split_around_marker(plan_text: str) -> tuple[str, str]:
    """Split plan into ``(above_marker, below_marker)``.

    ``above_marker`` is the contract content **byte-faithful** — exactly the
    bytes above the marker line, blank lines and original line endings
    preserved. ``write_marker`` hashes these bytes, so the recorded hash equals
    what :func:`strip_marker_for_hashing` recomputes on the rewritten plan (the
    two must use the same byte-faithful slice or write/validate would disagree).
    ``below_marker`` is the workspace section with leading and trailing blank
    lines dropped (empty string when no marker is found, or when only
    whitespace follows the marker — avoids stray blank rewrites).
    """
    if not plan_text:
        return plan_text, ""
    span = _marker_line_span(plan_text)
    if span is None:
        return plan_text, ""
    above_text = plan_text[: span[0]]
    below_lines = plan_text[span[1] :].splitlines()
    # Drop leading and trailing blank lines so a marker followed only by
    # whitespace produces an empty workspace (avoids stray blank rewrites).
    while below_lines and not below_lines[0].strip():
        below_lines.pop(0)
    while below_lines and not below_lines[-1].strip():
        below_lines.pop()
    if not below_lines:
        return above_text, ""
    below_text = "\n".join(below_lines)
    if plan_text.endswith("\n"):
        below_text += "\n"
    return above_text, below_text


def marker_is_stale(plan_path: str | Path) -> bool | None:
    """Return True if the plan has a marker whose hash no longer matches,
    False if the marker is valid, and None if there is no marker at all.

    A marker is valid when it records the masked hash or the unmasked hash: the
    unmasked one is what an old-signed plan carries, so it stays valid until it
    is re-signed.
    """
    marker = read_marker(plan_path)
    if marker is None:
        return None
    _, recorded_sha = marker
    plan = _read_plan(plan_path)
    return recorded_sha not in (_masked_hash(plan), _unmasked_hash(plan))


def signed_prefix_sha256(plan_path: str | Path) -> str | None:
    """Return the sha256 hex digest of the plan's bytes from its first byte
    through the end of its marker line (the last unfenced marker or
    placeholder line, terminator included), or ``None`` without one.

    `/update-docs` compares this digest before and after a promotion's writes.
    ``classify_marker`` alone cannot catch every above-the-workspace edit: a
    rewritten marker date keeps the same hash and still classifies ``valid``.
    The file is read as bytes, so line endings are compared exactly. The
    Status and Completed values are masked (the same rule as the plan hash), so
    a lifecycle edit leaves the digest unchanged while any other edit, a
    rewritten marker date, or a change to a line terminator changes it.
    """
    text = _read_plan(plan_path)
    span = _marker_line_span(text)
    if span is None:
        return None
    masked = _masked_prefix(text, span[0], span[1])
    return hashlib.sha256(masked.encode("utf-8")).hexdigest()


def classify_marker(plan_path: str | Path) -> str:
    """Return the plan's review-marker state, one of:

    - ``"valid"``: a real marker whose hash matches the signed prefix.
    - ``"stale"``: a real marker whose hash no longer matches.
    - ``"placeholder"``: no real marker, only the template's
      ``<!-- reviewed: YYYY-MM-DD @ <hash> -->`` divider.
    - ``"missing"``: no marker line of either kind (outside code fences).

    The one four-state classification `/update-docs` acts on in every mirror,
    so no SKILL.md reaches into marker internals to rebuild it.
    """
    state = marker_is_stale(plan_path)
    if state is False:
        return "valid"
    if state is True:
        return "stale"
    lines = Path(plan_path).read_text(encoding="utf-8").splitlines()
    found = last_marker_index(lines, include_placeholder=True)
    return "missing" if found is None else "placeholder"
