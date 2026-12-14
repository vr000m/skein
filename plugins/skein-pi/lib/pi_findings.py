"""Per-finding table derived from a Pi gauntlet ledger.

Pi has no ``scripts/`` directory to bundle ``finding-key.sh`` into, so the
key hash is ported here and a test pins byte-equality with the shell version.
The output uses the same record keys as the Claude/Codex ``findings.json``,
with only the ``claimed`` and ``open`` statuses (Pi keeps no fix evidence).
"""

from __future__ import annotations

import hashlib
import json
import re
import sys
from pathlib import Path

from pi_ledger import PiLedger, _guard, _write

FINDINGS_SCHEMA_VERSION = 1
FINDING_FIELDS = (
    "id",
    "key",
    "status",
    "file",
    "line",
    "category",
    "summary",
    "round_found",
    "round_claimed",
    "round_fixed",
    "found_at_oid",
    "fix_oid",
    "root_cause_key",
)
FINDINGS_TOP_FIELDS = ("schema_version", "tracking", "skipped_rows", "findings")
FINDINGS_STATUSES = ("claimed", "open")

# jq's Oniguruma ``\s`` is Unicode-aware (matches NBSP, U+2003, U+0085, ...)
# and Python's ``str`` ``\s`` also covers U+001C-U+001F, which jq does not.
_JQ_SPACE = re.compile(
    r"[\t\n\x0b\x0c\r \x85\xa0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]+"
)
_HIGH_SURROGATES = re.compile("[\ud800-\udbff]")
_LOW_SURROGATES = re.compile("[\udc00-\udfff]")


def _ascii_lower(text: str) -> str:
    return "".join(c.lower() if "A" <= c <= "Z" else c for c in text)


def finding_key(file: object, line: object, category: object, summary: object):
    """Port of ``scripts/finding-key.sh`` for one finding.

    ``line`` is accepted and ignored, as in the shell version. Returns the
    40-hex sha1, or ``None`` where the shell emits no key: a present
    non-string ``file``/``category``/``summary`` (``None`` means absent and
    defaults to ``""``), a lone high surrogate in any of them, or all three
    empty after normalisation.
    """
    del line
    fields = (file, category, summary)
    if any(value is not None and not isinstance(value, str) for value in fields):
        return None
    # json.loads keeps a lone surrogate escape. jq 1.8 rejects a line holding
    # a lone high surrogate, so the shell emits no key, and turns a lone low
    # one into U+FFFD. A valid pair never survives json.loads as surrogates.
    if any(value and _HIGH_SURROGATES.search(value) for value in fields):
        return None
    file_text = file or ""
    category_text = _ascii_lower(category or "")
    summary_text = _JQ_SPACE.sub(" ", _ascii_lower(summary or ""))
    summary_text = summary_text.removeprefix(" ").removesuffix(" ")
    if not (file_text or category_text or summary_text):
        return None
    parts = [
        _LOW_SURROGATES.sub("\ufffd", text).encode("utf-8")
        for text in (file_text, category_text, summary_text)
    ]
    pre_image = b"\x1f".join(str(len(part)).encode() + b":" + part for part in parts)
    return hashlib.sha1(pre_image, usedforsecurity=False).hexdigest()


def _round_keys(entries: object) -> dict[str, dict[str, object]]:
    keyed: dict[str, dict[str, object]] = {}
    if not isinstance(entries, list):
        return keyed
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        key = finding_key(
            entry.get("file"),
            entry.get("line"),
            entry.get("category"),
            entry.get("summary"),
        )
        if key is not None:
            keyed.setdefault(key, entry)
    return keyed


def derive_findings(ledger: dict) -> dict:
    """Derive the per-finding record from a validated Pi ledger dict."""
    skipped = 0
    first_found: dict[str, int] = {}
    display: dict[str, dict[str, object]] = {}
    claimed_round: dict[str, int] = {}
    present_by_round: list[set[str]] = []
    rounds = ledger.get("rounds")
    for index, outcome in enumerate(rounds if isinstance(rounds, list) else [], 1):
        present: set[str] = set()
        gates = outcome.get("gates") if isinstance(outcome, dict) else None
        for gate in gates if isinstance(gates, list) else []:
            findings = gate.get("findings") if isinstance(gate, dict) else None
            for row in findings if isinstance(findings, list) else []:
                if not isinstance(row, dict):
                    skipped += 1
                    continue
                key = finding_key(
                    row.get("file"),
                    row.get("line"),
                    row.get("category"),
                    row.get("summary"),
                )
                if key is None:
                    skipped += 1
                    continue
                present.add(key)
                first_found.setdefault(key, index)
                display.setdefault(key, row)
        present_by_round.append(present)
        claims = outcome.get("claimed") if isinstance(outcome, dict) else None
        for key, entry in _round_keys(claims).items():
            claimed_round[key] = index
            display.setdefault(key, entry)
    keys = sorted(set(first_found) | set(claimed_round))
    prefixes: dict[str, int] = {}
    for key in keys:
        prefixes[key[:6]] = prefixes.get(key[:6], 0) + 1
    records = []
    for key in keys:
        claim = claimed_round.get(key)
        reappears = claim is not None and any(
            key in present for present in present_by_round[claim:]
        )
        row = display.get(key, {})
        records.append(
            {
                "id": "F-" + (key[:8] if prefixes[key[:6]] > 1 else key[:6]),
                "key": key,
                "status": FINDINGS_STATUSES[0]
                if claim is not None and not reappears
                else FINDINGS_STATUSES[1],
                "file": row.get("file"),
                "line": row.get("line"),
                "category": row.get("category"),
                "summary": row.get("summary"),
                "round_found": first_found.get(key),
                "round_claimed": claim,
                "round_fixed": None,
                "found_at_oid": None,
                "fix_oid": None,
                "root_cause_key": None,
            }
        )
    report = {
        "schema_version": FINDINGS_SCHEMA_VERSION,
        "tracking": True,
        "skipped_rows": skipped,
        "findings": records,
    }
    assert tuple(report) == FINDINGS_TOP_FIELDS
    return report


def write_findings(ledger_path: Path) -> Path:
    ledger_path = Path(ledger_path)
    _guard(ledger_path)
    try:
        value = json.loads(ledger_path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        raise ValueError("Pi gauntlet ledger not found or invalid") from None
    target = value.get("target") if isinstance(value, dict) else None
    if not isinstance(target, str):
        raise TypeError("invalid Pi gauntlet ledger")
    PiLedger(ledger_path, target).read()
    out = ledger_path.with_name(ledger_path.stem + ".findings.json")
    _write(out, derive_findings(value))
    return out


_CNTRL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
_MARKDOWN_SPECIAL = re.compile(r"[|`*_\[\]\\]")


def _cell(value: object) -> str:
    """Same escaping as ``cell`` in the gauntlet's ``findings-ledger.sh``."""
    text = _CNTRL.sub(" ", str(value if value is not None else "-"))
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return _MARKDOWN_SPECIAL.sub(lambda match: f"&#{ord(match[0])};", text)


def render_table(report: dict) -> str:
    lines = ["| ID | Status | File | Summary |", "| --- | --- | --- | --- |"]
    for row in report["findings"]:
        cells = [_cell(row[name]) for name in ("id", "status", "file", "summary")]
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: pi_findings.py <ledger.json>")
    written = write_findings(Path(sys.argv[1]))
    print(render_table(json.loads(written.read_text())))
