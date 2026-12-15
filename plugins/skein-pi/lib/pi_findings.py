"""Per-finding table derived from a Pi gauntlet ledger.

The key comes from ``pi_finding_key``, the port of ``finding-key.sh``.
The output uses the same record keys as the Claude/Codex ``findings.json``,
with only the ``claimed`` and ``open`` statuses (Pi keeps no fix evidence).
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

from pi_finding_key import finding_key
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


def shared_prefixes(sorted_keys: list[str]) -> dict[str, int]:
    """Longest prefix each key shares with any other, as ``findings-ledger.sh``.

    In sorted order the longest shared prefix is always with a neighbour.
    """

    def common(a: str, b: str) -> int:
        n = min(len(a), len(b))
        return next((i for i in range(n) if a[i] != b[i]), n)

    shared = {}
    for i, key in enumerate(sorted_keys):
        before = common(sorted_keys[i - 1], key) if i > 0 else 0
        after = common(key, sorted_keys[i + 1]) if i + 1 < len(sorted_keys) else 0
        shared[key] = max(before, after)
    return shared


def display_id(key: str, shared: int) -> str:
    return "F-" + key[: 6 if shared < 6 else max(8, shared + 1)]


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
    shared = shared_prefixes(keys)
    records = []
    for key in keys:
        claim = claimed_round.get(key)
        reappears = claim is not None and any(
            key in present for present in present_by_round[claim:]
        )
        row = display.get(key, {})
        records.append(
            {
                "id": display_id(key, shared[key]),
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
    try:
        validated = PiLedger(ledger_path, target).read()
    except (FileNotFoundError, json.JSONDecodeError):
        validated = None
    if validated is None:
        raise ValueError("Pi gauntlet ledger not found or invalid")
    out = ledger_path.with_name(ledger_path.stem + ".findings.json")
    report = _without_surrogates(derive_findings(validated))
    try:
        json.dumps(report, allow_nan=False)
    except ValueError:
        raise ValueError("Pi findings hold a number strict JSON cannot carry") from None
    _write(out, report, allow_nan=False)
    return out


_CNTRL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
_MARKDOWN_SPECIAL = re.compile(r"[|`*_\[\]\\]")
_SURROGATES = re.compile("[\ud800-\udfff]")


def _without_surrogates(value: object) -> object:
    """Replace lone surrogates with U+FFFD, as jq does for a lone low one.

    jq rejects a file holding a lone high surrogate escape. A row with one in
    a keyed field is already skipped, so only ``line`` can still carry one.
    """
    if isinstance(value, str):
        return _SURROGATES.sub("\ufffd", value)
    if isinstance(value, list):
        return [_without_surrogates(item) for item in value]
    if isinstance(value, dict):
        return {
            _without_surrogates(k): _without_surrogates(v) for k, v in value.items()
        }
    return value


def _cell(value: object) -> str:
    """Same escaping as ``cell`` in the gauntlet's ``findings-ledger.sh``.

    jq has already turned a lone surrogate into U+FFFD when the shell reads
    it; ``json.loads`` keeps it, and it cannot be encoded as UTF-8.
    """
    text = _SURROGATES.sub("\ufffd", str(value if value is not None else "\u2014"))
    text = _CNTRL.sub(" ", text)
    text = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return _MARKDOWN_SPECIAL.sub(lambda match: f"&#{ord(match[0])};", text)


def _short(value: object) -> object:
    """Same truncation as ``short`` in ``findings-ledger.sh``, before escaping."""
    if isinstance(value, str) and len(value) > 80:
        return value[:79] + "\u2026"
    return value


def render_table(report: dict) -> str:
    lines = ["| ID | Status | File | Summary |", "| --- | --- | --- | --- |"]
    for row in report["findings"]:
        cells = [_cell(row[name]) for name in ("id", "status", "file")]
        cells.append(_cell(_short(row["summary"])))
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: pi_findings.py <ledger.json>")
    written = write_findings(Path(sys.argv[1]))
    table = render_table(json.loads(written.read_text()))
    sys.stdout.buffer.write(table.encode("utf-8") + b"\n")
