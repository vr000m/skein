"""Phase 4 tests: Pi per-finding table derived from the Pi gauntlet ledger."""

import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).parents[2]
sys.path.insert(0, str(REPO / "plugins/skein-pi/lib"))

import pi_findings
import pi_ledger
import pytest

FINDING_KEY_SH = REPO / "scripts/finding-key.sh"
FINDINGS_LEDGER_SH = (
    REPO / "plugins/skein/skills/review-gauntlet/lib/findings-ledger.sh"
)


def shell_keys(rows):
    jsonl = "\n".join(json.dumps(row, ensure_ascii=False) for row in rows) + "\n"
    result = subprocess.run(
        ["bash", str(FINDING_KEY_SH), "-"],
        input=jsonl.encode(),
        capture_output=True,
        check=True,
    )
    return result.stdout.decode().split()


def py_key(row):
    return pi_findings.finding_key(
        row.get("file"), row.get("line"), row.get("category"), row.get("summary")
    )


def row(file="a.py", line=1, category="logic", summary="bug", **extra):
    return {
        "file": file,
        "line": line,
        "category": category,
        "summary": summary,
        **extra,
    }


def gate(findings, name="deep-review"):
    return {
        "gate": name,
        "status": "findings" if findings else "passed",
        "findings": findings,
    }


def outcome(*gates, status="continue", claimed=None):
    value = {"status": status, "gates": list(gates)}
    if claimed is not None:
        value["claimed"] = claimed
    return value


def ledger_of(*rounds):
    return {
        "schema_version": 1,
        "target": "t",
        "rounds": [dict(r, round=i) for i, r in enumerate(rounds, 1)],
        "decision": "continue",
    }


def by_key(report):
    return {record["key"]: record for record in report["findings"]}


KEY_FIXTURES = [
    row(),
    row(line="12"),
    row(line=99),
    row(file="src/ünï/日本語.py", summary="Ünïcode summary 日本語 emoji \U0001f600"),
    row(summary="  mixed\t whitespace\n\r\x0b\x0c   here  "),
    row(category="Security"),
    row(category="security"),
    row(category="SECURITY"),
    row(summary="Upper CASE Summary"),
    row(file="Foo.md"),
    row(file="foo.md"),
    row(summary=""),
    row(file="", summary="only summary", category=""),
    {"file": "a.py", "summary": "no category"},
    {"file": None, "category": None, "summary": "nulls"},
    row(summary="pipe | and \x1f sep"),
    row(summary="a" * 3000),
    row(summary="nbsp inside and\u0085"),
]


@pytest.mark.parametrize("fixture", KEY_FIXTURES)
def test_key_matches_shell(fixture):
    expected = shell_keys([fixture])
    assert expected, "fixture should be keyable by the shell version"
    assert py_key(fixture) == expected[0]


def test_key_matches_shell_in_one_batch():
    assert [py_key(f) for f in KEY_FIXTURES] == shell_keys(KEY_FIXTURES)


def test_key_ignores_line_and_lowercases_category_like_shell():
    assert py_key(row(line=1)) == py_key(row(line="other"))
    assert py_key(row(category="Security")) == py_key(row(category="security"))
    assert py_key(row(file="Foo.md")) != py_key(row(file="foo.md"))


@pytest.mark.parametrize(
    "bad",
    [
        {"file": 7, "category": "c", "summary": "s"},
        {"file": "f", "category": ["c"], "summary": "s"},
        {"file": "f", "category": "c", "summary": {"x": 1}},
        {"file": "f", "category": "c", "summary": True},
        {},
        {"severity": "minor"},
    ],
)
def test_unkeyable_rows_match_shell_skip(bad):
    assert shell_keys([bad]) == []
    assert py_key(bad) is None


def test_same_finding_in_two_gates_is_one_record():
    report = pi_findings.derive_findings(
        ledger_of(
            outcome(
                gate([row(line=3)], "deep-review"),
                gate([row(line=40, category="LOGIC")], "security-review"),
            )
        )
    )
    assert len(report["findings"]) == 1
    record = report["findings"][0]
    assert record["round_found"] == 1
    assert record["key"] == py_key(row())
    assert record["id"] == "F-" + record["key"][:6]


def test_record_and_top_level_shape():
    report = pi_findings.derive_findings(ledger_of(outcome(gate([row()]))))
    assert report["schema_version"] == 1
    assert report["tracking"] is True
    assert report["skipped_rows"] == 0
    record = report["findings"][0]
    assert list(record) == list(pi_findings.FINDING_FIELDS)
    assert record["status"] == "open"
    assert record["round_claimed"] is None
    assert record["round_fixed"] is None
    assert record["found_at_oid"] is None
    assert record["fix_oid"] is None
    assert record["root_cause_key"] is None
    assert (record["file"], record["line"], record["summary"]) == ("a.py", 1, "bug")


def test_claimed_and_unclaimed_statuses():
    fixed = row(summary="fixed one")
    unfixed = row(summary="unfixed one")
    report = pi_findings.derive_findings(
        ledger_of(
            outcome(gate([fixed, unfixed]), claimed=[fixed]),
            outcome(gate([]), status="success"),
        )
    )
    records = by_key(report)
    assert records[py_key(fixed)]["status"] == "claimed"
    assert records[py_key(fixed)]["round_claimed"] == 1
    assert records[py_key(unfixed)]["status"] == "open"
    assert {r["status"] for r in report["findings"]} <= {"claimed", "open"}


def test_claim_matches_gate_row_by_key_not_line_or_case():
    found = row(line=5, category="Logic")
    claim = row(line=77, category="logic")
    report = pi_findings.derive_findings(
        ledger_of(outcome(gate([found]), claimed=[claim]))
    )
    assert len(report["findings"]) == 1
    assert report["findings"][0]["status"] == "claimed"


def test_claimed_key_present_in_next_round_is_open():
    finding = row()
    report = pi_findings.derive_findings(
        ledger_of(
            outcome(gate([finding]), claimed=[finding]),
            outcome(gate([finding])),
        )
    )
    record = report["findings"][0]
    assert record["status"] == "open"
    assert record["round_found"] == 1
    assert record["round_claimed"] == 1


def test_shared_six_hex_prefix_gets_eight_hex_ids(monkeypatch):
    keys = {
        "one": "abcdef" + "1" * 34,
        "two": "abcdef" + "2" * 34,
        "other": "123456" + "3" * 34,
    }
    monkeypatch.setattr(
        pi_findings, "finding_key", lambda f, ln, c, summary: keys[summary]
    )
    report = pi_findings.derive_findings(
        ledger_of(outcome(gate([row(summary=s) for s in keys])))
    )
    ids = {r["key"]: r["id"] for r in report["findings"]}
    assert ids[keys["one"]] == "F-abcdef11"
    assert ids[keys["two"]] == "F-abcdef22"
    assert ids[keys["other"]] == "F-123456"


def test_non_string_field_row_is_skipped_and_counted():
    good = row()
    report = pi_findings.derive_findings(
        ledger_of(
            outcome(
                gate(
                    [
                        good,
                        {"file": 3, "category": "c", "summary": "s"},
                        {"file": "f", "category": "c", "summary": ["s"]},
                    ]
                )
            )
        )
    )
    assert report["skipped_rows"] == 2
    assert [r["key"] for r in report["findings"]] == [py_key(good)]


def test_ledger_without_claimed_reads_and_derives_all_open(tmp_path):
    path = tmp_path / "ledger.json"
    legacy = ledger_of(outcome(gate([row(), row(summary="two")])))
    path.write_text(json.dumps(legacy))
    ledger = pi_ledger.PiLedger(path, "t")
    assert ledger.read() is not None
    report = pi_findings.derive_findings(legacy)
    assert len(report["findings"]) == 2
    assert {r["status"] for r in report["findings"]} == {"open"}


@pytest.mark.parametrize("version", [0, 2, "1", True, None])
def test_read_still_rejects_other_versions(tmp_path, version):
    path = tmp_path / "ledger.json"
    value = ledger_of(outcome(gate([row()])))
    value["schema_version"] = version
    path.write_text(json.dumps(value))
    with pytest.raises(ValueError, match="invalid Pi gauntlet ledger"):
        pi_ledger.PiLedger(path, "t").read()


def test_append_persists_valid_claimed_and_keeps_version_one(tmp_path):
    path = tmp_path / "ledger.json"
    ledger = pi_ledger.PiLedger(path, "t")
    ledger.append(outcome(gate([row()]), claimed=[row()]))
    value = ledger.read()
    assert value["schema_version"] == 1
    assert value["rounds"][0]["claimed"] == [row()]


@pytest.mark.parametrize("claimed", ["x", {"a": 1}, [1], ["s"], [None], [[]]])
def test_malformed_claimed_is_rejected(tmp_path, claimed):
    ledger = pi_ledger.PiLedger(tmp_path / "ledger.json", "t")
    with pytest.raises(ValueError):
        ledger.append(outcome(gate([row()]), claimed=claimed))
    path = tmp_path / "bad.json"
    bad = ledger_of(outcome(gate([row()]), claimed=claimed))
    path.write_text(json.dumps(bad))
    with pytest.raises(ValueError):
        pi_ledger.PiLedger(path, "t").read()


def test_record_keys_equal_gauntlet_record_keys():
    schema = json.loads(
        subprocess.run(
            ["bash", str(FINDINGS_LEDGER_SH), "--schema"],
            capture_output=True,
            check=True,
        ).stdout
    )
    report = pi_findings.derive_findings(ledger_of(outcome(gate([row()]))))
    assert list(report["findings"][0]) == schema["finding_fields"]
    assert list(pi_findings.FINDING_FIELDS) == schema["finding_fields"]
    assert {"claimed", "open"} <= set(schema["statuses"])


def test_write_findings_beside_ledger(tmp_path):
    path = tmp_path / "gauntlet.json"
    pi_ledger.PiLedger(path, "t").append(
        outcome(gate([row()]), claimed=[row()], status="continue")
    )
    written = pi_findings.write_findings(path)
    assert written == tmp_path / "gauntlet.findings.json"
    data = json.loads(written.read_text())
    assert data["findings"][0]["status"] == "claimed"
    assert data == pi_findings.derive_findings(json.loads(path.read_text()))
    assert (written.stat().st_mode & 0o777) == 0o600


def test_write_findings_cli(tmp_path):
    path = tmp_path / "gauntlet.json"
    pi_ledger.PiLedger(path, "t").append(outcome(gate([row()])))
    result = subprocess.run(
        [sys.executable, str(REPO / "plugins/skein-pi/lib/pi_findings.py"), str(path)],
        capture_output=True,
        text=True,
        check=True,
    )
    assert (tmp_path / "gauntlet.findings.json").exists()
    assert re.search(r"F-[0-9a-f]{6}", result.stdout)


def test_write_findings_refuses_symlinked_output(tmp_path):
    path = tmp_path / "gauntlet.json"
    pi_ledger.PiLedger(path, "t").append(outcome(gate([row()])))
    victim = tmp_path / "victim.txt"
    victim.write_text("keep")
    (tmp_path / "gauntlet.findings.json").symlink_to(victim)
    with pytest.raises(ValueError, match="symlink"):
        pi_findings.write_findings(path)
    assert victim.read_text() == "keep"


def test_write_findings_refuses_symlinked_directory(tmp_path):
    real = tmp_path / "real"
    real.mkdir()
    pi_ledger.PiLedger(real / "gauntlet.json", "t").append(outcome(gate([row()])))
    (tmp_path / "link").symlink_to(real)
    with pytest.raises(ValueError, match="symlink"):
        pi_findings.write_findings(tmp_path / "link" / "gauntlet.json")


def test_write_findings_rejects_invalid_ledger(tmp_path):
    path = tmp_path / "gauntlet.json"
    value = ledger_of(outcome(gate([row()])))
    value["schema_version"] = 2
    path.write_text(json.dumps(value))
    with pytest.raises(ValueError):
        pi_findings.write_findings(path)
    assert not (tmp_path / "gauntlet.findings.json").exists()
