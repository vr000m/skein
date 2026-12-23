"""Phase 4 tests: Pi per-finding table derived from the Pi gauntlet ledger."""

import json
import os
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
    return pi_findings.row_key(row)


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
    monkeypatch.setattr(pi_findings, "row_key", lambda r: keys[r["summary"]])
    report = pi_findings.derive_findings(
        ledger_of(outcome(gate([row(summary=s) for s in keys])))
    )
    ids = {r["key"]: r["id"] for r in report["findings"]}
    assert ids[keys["one"]] == "F-abcdef11"
    assert ids[keys["two"]] == "F-abcdef22"
    assert ids[keys["other"]] == "F-123456"


def shell_ids(keys):
    source = FINDINGS_LEDGER_SH.read_text()
    defn = re.search(r"def shared_prefixes:.*?from_entries;", source, re.DOTALL)
    expr = re.search(r'id: (\("F-" \+ \$key\[0:.*?\]\)),\n', source)
    assert defn and expr, "findings-ledger.sh id rule moved"
    program = (
        defn[0]
        + " sort as $k | ($k | shared_prefixes) as $shared"
        + f" | [$k[] as $key | {{key: $key, value: {expr[1]}}}] | from_entries"
    )
    result = subprocess.run(
        ["jq", "-c", program],
        input=json.dumps(keys).encode(),
        capture_output=True,
        check=True,
    )
    return json.loads(result.stdout)


def py_ids(keys, monkeypatch):
    by_summary = {str(i): key for i, key in enumerate(keys)}
    monkeypatch.setattr(pi_findings, "row_key", lambda r: by_summary[r["summary"]])
    report = pi_findings.derive_findings(
        ledger_of(outcome(gate([row(summary=s) for s in by_summary])))
    )
    return {r["key"]: r["id"] for r in report["findings"]}


def keys_sharing(n):
    base = "0123456789abcdef" * 3
    left = base[:n] + "0" + "1" * (39 - n)
    right = base[:n] + "f" + "2" * (39 - n)
    return [left[:40], right[:40], "e" * 40]


@pytest.mark.parametrize("shared", range(40))
def test_display_ids_match_shell_for_every_shared_prefix(shared, monkeypatch):
    keys = keys_sharing(shared)
    ids = py_ids(keys, monkeypatch)
    assert ids == shell_ids(keys)
    assert len(set(ids.values())) == len(keys)


def test_display_ids_match_shell_for_reported_collision(monkeypatch):
    keys = [py_key(row(category="Logic", summary=s)) for s in ("11699", "102668")]
    assert keys[0][:8] == keys[1][:8]
    ids = py_ids(keys, monkeypatch)
    assert ids == shell_ids(keys)
    assert ids[keys[0]] != ids[keys[1]]


def test_display_ids_match_shell_for_mixed_key_set(monkeypatch):
    keys = [k for n in (0, 3, 6, 7, 8, 9, 15) for k in keys_sharing(n)[:2]]
    keys += [py_key(row(summary=str(i))) for i in range(200)]
    keys = sorted(set(keys))
    ids = py_ids(keys, monkeypatch)
    assert ids == shell_ids(keys)
    assert len(set(ids.values())) == len(keys)


def test_review_gauntlet_does_not_import_the_report_writer():
    probe = (
        "import sys; sys.path.insert(0, sys.argv[1]); import review_gauntlet; "
        "print('pi_findings' in sys.modules)"
    )
    result = subprocess.run(
        [sys.executable, "-I", "-c", probe, str(REPO / "plugins/skein-pi/lib")],
        capture_output=True,
        text=True,
        check=True,
    )
    assert result.stdout.strip() == "False"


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


SKIPPED_ROW_CASES = [
    ("not-an-object-string", "row", True),
    ("not-an-object-list", ["f", "c", "s"], True),
    ("not-an-object-null", None, True),
    ("file-int", {"file": 3, "category": "c", "summary": "s"}, True),
    ("category-bool", {"file": "f", "category": False, "summary": "s"}, True),
    ("summary-object", {"file": "f", "category": "c", "summary": {"s": 1}}, True),
    ("file-high-surrogate", {"file": "a\ud800", "category": "c", "summary": "s"}, True),
    ("all-missing", {}, True),
    ("all-null", {"file": None, "category": None, "summary": None}, True),
    ("all-empty", {"file": "", "category": "", "summary": " \t "}, True),
    ("file-null", {"file": None, "category": "c", "summary": "s"}, False),
    ("file-missing", {"category": "c", "summary": "s"}, False),
    ("category-null", {"file": "f", "category": None, "summary": "s"}, False),
    ("summary-null", {"file": "f", "category": "c", "summary": None}, False),
    ("only-summary", {"summary": "s"}, False),
    ("only-file", {"file": "f"}, False),
    ("file-low-surrogate", {"file": "a\udc00", "category": "c", "summary": "s"}, False),
    (
        "line-non-number",
        {"file": "f", "category": "c", "summary": "s", "line": []},
        False,
    ),
]


@pytest.mark.parametrize(
    ("bad", "skipped"),
    [(case[1], case[2]) for case in SKIPPED_ROW_CASES],
    ids=[case[0] for case in SKIPPED_ROW_CASES],
)
def test_skipped_rows_counts_exactly_the_documented_set(bad, skipped):
    report = pi_findings.derive_findings(
        ledger_of(outcome(gate([row(), bad]), claimed=[bad, {"file": 1}]))
    )
    assert report["skipped_rows"] == (1 if skipped else 0)
    assert len(report["findings"]) == (1 if skipped else 2)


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


# A case-insensitive volume opens one file for every name equal under case
# folding; U+FB01 folds to "fi" and U+017F to "s".
FINDINGS_SPELLINGS = [
    ".findings.json",
    ".FINDINGS.json",
    ".Findings.json",
    ".findings.JSON",
    ".fInDiNgS.JsOn",
    ".\ufb01ndings.json",
    ".finding\u017f.json",
    ".\ufb01NDING\u017f.JSON",
]


@pytest.mark.parametrize("suffix", FINDINGS_SPELLINGS)
@pytest.mark.parametrize("op", ["read", "init", "append", "write_findings"])
def test_no_ledger_holds_a_findings_file_name(tmp_path, op, suffix):
    """<stem>.findings.json is the derived file of ledger <stem>.json, so no
    Pi ledger operation accepts any spelling that folds to it, and publishing
    <stem>.json's findings can never replace a ledger."""
    other = tmp_path / ("gauntlet" + suffix)
    other.write_text('{"schema_version":1,"target":"t","rounds":[]}\n')
    before = other.read_bytes()
    with pytest.raises(ValueError, match="findings.json"):
        if op == "write_findings":
            pi_findings.write_findings(other)
        else:
            ledger = pi_ledger.PiLedger(other, "t")
            if op == "init":
                ledger.init(fresh=True)
            elif op == "append":
                ledger.append(outcome(gate([row()])))
            else:
                ledger.read()
    assert other.read_bytes() == before
    path = tmp_path / "gauntlet.json"
    pi_ledger.PiLedger(path, "t").append(outcome(gate([row()])))
    derived = tmp_path / "gauntlet.findings.json"
    assert pi_findings.write_findings(path) == derived
    assert "findings" in json.loads(derived.read_text())


def _cased(word, mask):
    return "".join(c.upper() if mask >> i & 1 else c for i, c in enumerate(word))


def test_findings_name_refusal_covers_every_folded_spelling():
    """Every letter case of the suffix, each also with U+FB01 and U+017F, is
    refused; the same names with the dot, a letter or the end changed are
    not."""
    refused, accepted = [], []
    for mask in range(4096):
        c = _cased("findingsjson", mask)
        s = "." + c[:8] + "." + c[8:]
        yes = [
            s,
            ".\ufb01" + s[3:],
            s[:8] + "\u017f" + s[9:],
            ".\ufb01" + s[3:8] + "\u017f" + s[9:],
        ]
        no = ["-" + s[1:], s + "x", s[:8] + s[9:], s[:13] + "x", s[:3] + "x" + s[4:]]
        for name in yes:
            try:
                pi_ledger.PiLedger(Path("ledger-x" + name), "t")
            except ValueError:
                continue
            refused.append(name)
        for name in no:
            try:
                pi_ledger.PiLedger(Path("ledger-x" + name), "t")
            except ValueError:
                accepted.append(name)
    assert refused == []
    assert accepted == []


def test_gauntlet_findings_name_rule_folds_the_same_code_points():
    """The gauntlet's jq rule cannot call casefold, so it lists the non-ASCII
    code points whose folding lands in the suffix; that list must be exactly
    the set casefold gives."""
    folding = {
        cp
        for cp in range(0x80, 0x110000)
        if not 0xD800 <= cp <= 0xDFFF
        and (f := chr(cp).casefold())
        and f in "findings.json"
    }
    common = (
        REPO / "plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh"
    ).read_text()
    rule = re.search(r"GC_JQ_FINDINGS_NAME='([^']*)'", common).group(1)
    listed = {int(h, 16) for h in re.findall(r"\\u([0-9a-f]{4})", rule)}
    assert folding == listed == {0x17F, 0xFB01}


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


@pytest.mark.parametrize("encoding", ["utf-8", "ascii"])
@pytest.mark.parametrize(
    "field", [{"summary": "x\udc00y"}, {"file": "a\udfff.py"}, {"line": "\udc00"}]
)
def test_write_findings_cli_prints_table_for_lone_surrogates(tmp_path, field, encoding):
    path = tmp_path / "gauntlet.json"
    pi_ledger.PiLedger(path, "t").append(outcome(gate([row(**field)])))
    result = subprocess.run(
        [sys.executable, str(REPO / "plugins/skein-pi/lib/pi_findings.py"), str(path)],
        capture_output=True,
        env={"PYTHONIOENCODING": encoding, "PATH": "/usr/bin:/bin"},
        check=False,
    )
    assert result.returncode == 0, result.stderr
    table = result.stdout.decode("utf-8")
    assert len(table.splitlines()) == 3
    assert re.search(r"F-[0-9a-f]{6}", table)
    if "line" not in field:
        assert "\ufffd" in table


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


@pytest.mark.parametrize(
    "raw", [b"\xff\xfe{}", b"[" * 100_000], ids=["non-utf8", "deeply-nested"]
)
def test_write_findings_names_an_undecodable_ledger_as_invalid(tmp_path, raw):
    path = tmp_path / "gauntlet.json"
    path.write_bytes(raw)
    with pytest.raises(ValueError, match="not found or invalid"):
        pi_findings.write_findings(path)
    assert not (tmp_path / "gauntlet.findings.json").exists()


def test_report_command_path_resolves_to_the_package_script():
    skill_dir = REPO / "plugins/skein-pi/skills/review-gauntlet"
    script = (skill_dir / "../../lib/pi_findings.py").resolve()
    assert script == (REPO / "plugins/skein-pi/lib/pi_findings.py").resolve()


def _ledger_text(tmp_path, name, *outcomes):
    path = tmp_path / name
    for value in outcomes:
        pi_ledger.PiLedger(path, "t").append(value)
    return path.read_text()


LEDGER_SNAPSHOTS = ("valid_a", "valid_b", "bad_version", "malformed", "missing")


@pytest.mark.parametrize("first", LEDGER_SNAPSHOTS)
@pytest.mark.parametrize("second", LEDGER_SNAPSHOTS)
def test_write_findings_publishes_only_the_validated_snapshot(
    tmp_path, monkeypatch, first, second
):
    texts = {
        "valid_a": _ledger_text(tmp_path, "a.json", outcome(gate([row(summary="A")]))),
        "valid_b": _ledger_text(
            tmp_path,
            "b.json",
            outcome(gate([row(summary="B")]), claimed=[row(summary="B")]),
        ),
        "malformed": "{not json",
    }
    bad = json.loads(texts["valid_a"])
    bad["schema_version"] = 99
    texts["bad_version"] = json.dumps(bad)
    path = tmp_path / "gauntlet.json"
    out = tmp_path / "gauntlet.findings.json"

    def put(state):
        if state == "missing":
            path.unlink(missing_ok=True)
        else:
            path.write_text(texts[state])

    class SwappingLedger(pi_ledger.PiLedger):
        def read(self):
            put(second)
            return super().read()

    monkeypatch.setattr(pi_findings, "PiLedger", SwappingLedger)
    put(first)
    if first in ("malformed", "missing") or second not in ("valid_a", "valid_b"):
        with pytest.raises(ValueError):
            pi_findings.write_findings(path)
        assert not out.exists()
        return
    pi_findings.write_findings(path)
    assert json.loads(out.read_text()) == pi_findings.derive_findings(
        json.loads(texts[second])
    )


LONE_HIGH_SURROGATE_JSON = [
    r'{"file":"a.py","category":"logic","summary":"x\ud800y"}',
    r'{"file":"a.py","category":"logic","summary":"x\udc00\ud800y"}',
    r'{"file":"a.py","category":"logic","summary":"\ud800\ud83d\ude00"}',
    r'{"file":"a\udbff.py","category":"logic","summary":"s"}',
    r'{"file":"a.py","category":"lo\ud800gic","summary":"s"}',
]
LONE_LOW_SURROGATE_JSON = [
    r'{"file":"a.py","category":"logic","summary":"x\udc00y"}',
    r'{"file":"a\udfff.py","category":"logic","summary":"s"}',
    r'{"file":"a.py","category":"lo\udc00gic","summary":"S"}',
    r'{"file":"a.py","category":"logic","summary":"\ud83d\ude00\udc00"}',
]


def shell_keys_raw(lines):
    result = subprocess.run(
        ["bash", str(FINDING_KEY_SH), "-"],
        input=("\n".join(lines) + "\n").encode(),
        capture_output=True,
        check=True,
    )
    return result.stdout.decode().split()


def jq_rejects_lone_surrogates():
    probe = subprocess.run(
        ["jq", "-e", "."], input=rb'"\ud800"', capture_output=True, check=False
    )
    return probe.returncode != 0


@pytest.mark.parametrize("line", LONE_HIGH_SURROGATE_JSON)
def test_lone_high_surrogate_gets_no_key_like_shell(line):
    assert py_key(json.loads(line)) is None
    if jq_rejects_lone_surrogates():
        assert shell_keys_raw([line]) == []


# A lone high surrogate outside file, category and summary: jq rejects the
# whole JSONL line, so the shell keys nothing and Pi must agree.
LONE_HIGH_SURROGATE_ELSEWHERE_JSON = [
    r'{"file":"x.py","category":"Logic","summary":"Bug","line":"\ud800"}',
    r'{"file":"x.py","category":"Logic","summary":"Bug","evidence":"e\udbff"}',
    r'{"file":"x.py","category":"Logic","summary":"Bug","extra":[{"y":"\ud800"}]}',
    r'{"file":"x.py","category":"Logic","summary":"Bug","\ud800":1}',
]


@pytest.mark.parametrize("line", LONE_HIGH_SURROGATE_ELSEWHERE_JSON)
def test_lone_high_surrogate_anywhere_in_row_gets_no_key_like_shell(line):
    assert py_key(json.loads(line)) is None
    if jq_rejects_lone_surrogates():
        assert shell_keys_raw([line]) == []


@pytest.mark.parametrize(
    "line",
    [
        r'{"file":"x.py","category":"Logic","summary":"Bug","line":"\udc00"}',
        r'{"file":"x.py","category":"Logic","summary":"Bug","evidence":"\ud83d\ude00"}',
    ],
)
def test_other_fields_without_lone_high_surrogate_key_like_shell(line):
    expected = shell_keys_raw([line])
    assert expected
    assert py_key(json.loads(line)) == expected[0]


def test_deeply_nested_row_keys_without_recursion_error():
    nested: object = "leaf"
    for _ in range(5_000):
        nested = [nested]
    assert py_key({"file": "x.py", "summary": "s", "extra": nested})


@pytest.mark.parametrize("line", LONE_LOW_SURROGATE_JSON)
def test_lone_low_surrogate_keys_like_shell(line):
    expected = shell_keys_raw([line])
    assert expected
    assert py_key(json.loads(line)) == expected[0]


def test_lone_surrogate_row_is_skipped_and_counted():
    bad = json.loads(LONE_HIGH_SURROGATE_JSON[0])
    report = pi_findings.derive_findings(ledger_of(outcome(gate([row(), bad]))))
    assert report["skipped_rows"] == 1
    assert [r["key"] for r in report["findings"]] == [py_key(row())]


def test_valid_surrogate_pair_escape_keys_like_shell():
    line = r'{"file":"a😀.py","category":"logic","summary":"😀 x"}'
    expected = shell_keys_raw([line])
    assert expected
    assert py_key(json.loads(line)) == expected[0]


def shell_cell(values):
    source = FINDINGS_LEDGER_SH.read_text()
    match = re.search(r"def cell:.*?;\n\s*def short", source, re.DOTALL)
    assert match, "findings-ledger.sh cell definition moved"
    program = match[0].removesuffix("def short").rstrip() + " map(cell)"
    result = subprocess.run(
        ["jq", "-c", program],
        input=json.dumps(values).encode(),
        capture_output=True,
        check=True,
    )
    return json.loads(result.stdout)


CELL_FIXTURES = [
    "plain text",
    "\x1b[31mred\x1b[0m `code` [link](http://x) <script>alert(1)</script>",
    "pipe | amp & back\\slash *star* _under_",
    "new\nline\rcarriage\ttab\x7fdel\x85nel\x00nul",
    "ünï 日本語 \U0001f600 &amp; already",
    "lone \udc00 low and \udfff end",
]

BIDI_CHARS = [
    chr(c)
    for c in [0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A)]
]
BIDI_NEIGHBOURS = [
    chr(c) for c in (0x061B, 0x061D, 0x200D, 0x2010, 0x2029, 0x202F, 0x2065, 0x206A)
]


def test_cell_matches_shell_cell():
    assert [pi_findings._cell(v) for v in CELL_FIXTURES] == shell_cell(CELL_FIXTURES)


def test_cell_blanks_bidi_controls_like_shell_cell():
    """Every bidi mark, embedding, override and isolate becomes a space in
    both renderers; the code points beside those ranges pass through."""
    values = [f"a{char}b" for char in BIDI_CHARS + BIDI_NEIGHBOURS]
    cells = [pi_findings._cell(v) for v in values]
    assert cells == shell_cell(values)
    assert cells[: len(BIDI_CHARS)] == ["a b"] * len(BIDI_CHARS)
    assert cells[len(BIDI_CHARS) :] == values[len(BIDI_CHARS) :]


@pytest.mark.parametrize("point", [0xD800, 0xDA00, 0xDBFF, 0xDC00, 0xDE00, 0xDFFF])
def test_cell_is_utf8_encodable_for_any_surrogate(point):
    text = pi_findings._cell(f"a{chr(point)}b")
    assert text == "a\ufffdb"
    text.encode("utf-8")


def test_render_table_escapes_untrusted_cells():
    hostile = CELL_FIXTURES[1]
    record = {"id": "F-abcdef", "status": "open", "file": None, "summary": hostile}
    report = {"findings": [record]}
    table = pi_findings.render_table(report)
    body = table.splitlines()[2]
    assert body.count("|") == 5
    for raw in ("\x1b", "`", "<", ">", "[", "]"):
        assert raw not in body
    assert "| — |" in body


def shell_table(report):
    source = FINDINGS_LEDGER_SH.read_text()
    match = re.search(
        r"jq -er --argjson legacy_quarantine \"\$legacy_quarantine\" "
        r"--argjson rounds \"\$round_count\" --argjson stops \"\$stops\" '(.*?)' <<<",
        source,
        re.DOTALL,
    )
    assert match, "findings-ledger.sh render_table program moved"
    result = subprocess.run(
        [
            "jq",
            "-er",
            "--argjson",
            "legacy_quarantine",
            "0",
            "--argjson",
            "rounds",
            "1",
            "--argjson",
            "stops",
            "[]",
            match[1],
        ],
        input=json.dumps(report).encode(),
        capture_output=True,
        check=True,
    )
    return result.stdout.decode().removesuffix("\n")


def _long(n, tail=""):
    return "x" * (n - len(tail)) + tail


SUMMARY_FIXTURES = [
    None,
    "",
    "short",
    _long(79),
    _long(80),
    _long(81),
    _long(120),
    _long(80, "|"),
    _long(81, "|"),
    _long(79, "&<"),
    _long(80, "日"),
    _long(81, "日本"),
    _long(80, "\U0001f600"),
    _long(81, "\U0001f600"),
    _long(79, "\U0001f600\U0001f600"),
    _long(80, "\udc00"),
    _long(81, "\udc00"),
    _long(79, "\udc00\udfff"),
    "\x1b" * 81,
]


@pytest.mark.parametrize("summary", SUMMARY_FIXTURES)
@pytest.mark.parametrize("file", [None, "a.py", "dir/b|c.md"])
def test_render_table_matches_shell_table(summary, file):
    report = {
        "schema_version": 1,
        "tracking": True,
        "skipped_rows": 0,
        "findings": [
            {"id": "F-abcdef", "status": "open", "file": file, "summary": summary},
            {"id": "F-123456", "status": "claimed", "file": "x", "summary": "y"},
        ],
    }
    # Round-trip through the written form, as the CLI does.
    report = json.loads(json.dumps(report))
    assert pi_findings.render_table(report) == shell_table(report)


def test_report_contract_skips_findings_when_no_round_was_appended(tmp_path):
    skill = (REPO / "plugins/skein-pi/skills/review-gauntlet/SKILL.md").read_text()
    contract = skill.split("## Report contract", 1)[1]
    flat = " ".join(contract.split())
    assert "after this invocation appended at least one round" in flat
    assert "where the target's ledger file exists" not in flat
    assert "even when an earlier run's ledger exists" in flat
    assert "never creates a ledger" in flat
    step = " ".join(contract.split("A `zero_runnable_gates`", 1)[0].split())
    assert "`python3 -E -s <skill dir>/../../lib/pi_findings.py <ledger path>`" in step
    assert "this installed skill's directory" in step
    assert "Never resolve it against the working directory" in step
    assert "`python3 lib/pi_findings.py" not in skill
    assert "or call `pi_findings.write_findings`" not in step
    assert "Do not call `pi_findings.write_findings` alone" in step
    with pytest.raises(ValueError, match="not found"):
        pi_findings.write_findings(tmp_path / "absent.json")


CLAIM_JOIN_SUMMARIES = [
    ("Stale name", "Stale name", True),
    ("Stale name", "stale NAME", True),
    ("Stale name", "  Stale \t name\n", True),
    ("Stale name", "Stale name", True),
    ("Stale name", "Stale　 name", True),
    ("Ä bug", "Ä bug", True),
    ("Ä bug", "ä bug", False),
    ("Stale name", "Stale\x1cname", False),
    ("bad \ud800 row", "bad \ud800 row", False),
    ("bad \udc00 row", "bad � row", True),
]
CLAIM_JOIN_LOCATIONS = [
    ({}, True),
    ({"category": "documentation"}, False),
    ({"file": "./x.py"}, False),
    ({"file": "y.py"}, False),
]


@pytest.mark.parametrize("location", CLAIM_JOIN_LOCATIONS)
@pytest.mark.parametrize("pair", CLAIM_JOIN_SUMMARIES)
def test_validated_claim_joins_exactly_one_gate_row(pair, location):
    """A claim validate_fixer_result accepts must key-join its gate row."""
    import review_gauntlet

    row_summary, claim_summary, summary_joins = pair
    overrides, location_joins = location
    row = {
        "file": "x.py",
        "line": 3,
        "category": "Documentation",
        "summary": row_summary,
    }
    claim = dict(row, summary=claim_summary, root_cause="c", regression_test="t")
    claim.update(overrides)
    proposal = {
        "schema_version": 1,
        "status": "ok",
        "summary": "done",
        "claimed": [claim],
        "patches": [],
        "blast_radius": "local",
    }
    content = json.dumps(proposal)
    envelope = {
        "status": "completed",
        "result": {
            "status": "ok",
            "findings": [],
            "artifact": {"format": "markdown", "content": content},
        },
    }
    try:
        accepted = review_gauntlet.validate_fixer_result(envelope, [row])
    except ValueError as exc:
        assert str(exc) == "fixer_claim_not_in_batch"
        assert not (summary_joins and location_joins)
        return
    assert summary_joins and location_joins
    ledger = {
        "rounds": [{"gates": [{"findings": [row]}], "claimed": accepted["claimed"]}]
    }
    records = pi_findings.derive_findings(ledger)["findings"]
    assert [(r["status"], r["round_found"], r["round_claimed"]) for r in records] == [
        ("claimed", 1, 1)
    ]


def _strict_loads(text):
    def refuse(token):
        raise ValueError(f"non-strict token {token}")

    def finite(token):
        number = float(token)
        if number in (float("inf"), float("-inf")):
            raise ValueError(f"non-finite number {token}")
        return number

    return json.loads(text, parse_constant=refuse, parse_float=finite)


NON_FINITE_VALUES = {
    "inf": "1e309",
    "neg-inf": "-1e309",
    "nan-token": "NaN",
    "infinity-token": "Infinity",
    "neg-infinity-token": "-Infinity",
    "list-inf": "[1, 1e309]",
    "object-nan": '{"a": [NaN]}',
}
FINITE_VALUES = {
    "int": "7",
    "float": "1.5",
    "huge-int": "1" + "0" * 100,
    "null": "null",
    "bool": "true",
    "string": '"x"',
    "lone-high": r'"a\ud800b"',
    "lone-low": r'"a\udc00b"',
    "pair": r'"a😀b"',
    "object-surrogate-key": r'{"\ud800": "\udc00"}',
}


@pytest.mark.parametrize("source", ["gate", "claimed"])
@pytest.mark.parametrize("field", ["file", "line", "category", "summary"])
@pytest.mark.parametrize("kind", [*NON_FINITE_VALUES, *FINITE_VALUES])
def test_write_findings_writes_strict_json_or_refuses(tmp_path, source, field, kind):
    raw = {**NON_FINITE_VALUES, **FINITE_VALUES}[kind]
    finding = row(**{field: "__VALUE__"})
    if source == "gate":
        value = ledger_of(outcome(gate([finding])))
    else:
        value = ledger_of(outcome(gate([]), claimed=[finding]))
    path = tmp_path / "gauntlet.json"
    path.write_text(json.dumps(value).replace('"__VALUE__"', raw))
    out = tmp_path / "gauntlet.findings.json"
    if field == "line" and kind in NON_FINITE_VALUES:
        with pytest.raises(ValueError, match="strict JSON"):
            pi_findings.write_findings(path)
        assert sorted(p.name for p in tmp_path.iterdir()) == ["gauntlet.json"]
        return
    pi_findings.write_findings(path)
    text = out.read_text()
    assert text.isascii()
    data = _strict_loads(text)
    assert not re.search("[\ud800-\udfff]", json.dumps(data, ensure_ascii=False))
    probe = subprocess.run(
        ["jq", "-e", "."], input=text.encode(), capture_output=True, check=False
    )
    assert probe.returncode == 0, probe.stderr


def _proposal(claimed, patches):
    return {
        "schema_version": 1,
        "status": "ok",
        "summary": "done",
        "claimed": claimed,
        "patches": patches,
        "blast_radius": "local",
    }


def _patch(file, claims):
    return {"file": file, "old_text": "a", "new_text": "b", "claims": claims}


# Claims are (file, line); patches are (file, claim indices); verified lists
# patch indices -> the (file, line) of each claim persisted. The space: a
# claim named by no, one or two patches x each naming patch verified or not x
# another claim's patch in the same file verified or not.
LANDED_CELLS = {
    "no-patches": ([("a.py", 1)], [], [], []),
    "patch-applied": ([("a.py", 1)], [("a.py", [0])], [0], [("a.py", 1)]),
    "patch-declined": ([("a.py", 1)], [("a.py", [0])], [], []),
    "other-file-verified": (
        [("a.py", 1), ("b.py", 1)],
        [("a.py", [0])],
        [0],
        [("a.py", 1)],
    ),
    "one-of-two-files-verified": (
        [("a.py", 1), ("b.py", 1)],
        [("a.py", [0]), ("b.py", [1])],
        [1],
        [("b.py", 1)],
    ),
    "same-file-only-first-patched": (
        [("a.py", 1), ("a.py", 9)],
        [("a.py", [0])],
        [0],
        [("a.py", 1)],
    ),
    "same-file-one-declined-one-verified": (
        [("a.py", 1), ("a.py", 9)],
        [("a.py", [0]), ("a.py", [1])],
        [1],
        [("a.py", 9)],
    ),
    "same-file-both-verified": (
        [("a.py", 1), ("a.py", 9)],
        [("a.py", [0]), ("a.py", [1])],
        [0, 1],
        [("a.py", 1), ("a.py", 9)],
    ),
    "one-patch-fixes-both": (
        [("a.py", 1), ("a.py", 9)],
        [("a.py", [0, 1])],
        [0],
        [("a.py", 1), ("a.py", 9)],
    ),
    "claim-needs-two-patches-one-declined": (
        [("a.py", 1)],
        [("a.py", [0]), ("a.py", [0])],
        [0],
        [],
    ),
    "claim-needs-two-patches-both-verified": (
        [("a.py", 1)],
        [("a.py", [0]), ("a.py", [0])],
        [0, 1],
        [("a.py", 1)],
    ),
    "no-claims": ([], [], [], []),
}


@pytest.mark.parametrize(
    ("claims", "patches", "verified", "landed"),
    LANDED_CELLS.values(),
    ids=list(LANDED_CELLS),
)
def test_only_landed_claims_reach_the_ledger(
    tmp_path, claims, patches, verified, landed
):
    """A claim reaches the derived table as claimed only when every patch that
    names it was applied and verified; any other claim leaves the finding
    open, whatever happened to other claims' patches in the same file."""
    import review_gauntlet

    findings = [row(file=f, line=n, summary=f"bug {n}") for f, n in claims]
    proposal = _proposal(
        [dict(f, root_cause="c", regression_test="t") for f in findings],
        [_patch(f, links) for f, links in patches],
    )
    envelope = {
        "status": "completed",
        "result": {
            "status": "ok",
            "findings": [],
            "artifact": {"format": "markdown", "content": json.dumps(proposal)},
        },
    }
    accepted = review_gauntlet.validate_fixer_result(envelope, findings)
    persisted = review_gauntlet.landed_claims(accepted, verified)
    assert [(c["file"], c["line"]) for c in persisted] == landed
    ledger = pi_ledger.PiLedger(tmp_path / "pi.json", "branch:x")
    ledger.append(outcome(gate(findings or [row(file="z.py")]), claimed=persisted))
    records = pi_findings.derive_findings(ledger.read())["findings"]
    assert sorted(
        (r["file"], r["line"]) for r in records if r["status"] == "claimed"
    ) == sorted(landed)


# A patch's claims list must name claims in its own file, by valid, distinct
# integer index.
BAD_PATCH_CLAIMS = {
    "missing": None,
    "empty": [],
    "not-a-list": 0,
    "bool-index": [True],
    "string-index": ["0"],
    "out-of-range": [2],
    "negative": [-1],
    "duplicate": [0, 0],
    "other-file-claim": [1],
}


@pytest.mark.parametrize("links", BAD_PATCH_CLAIMS.values(), ids=list(BAD_PATCH_CLAIMS))
def test_fixer_patch_must_name_its_own_claims(links):
    import review_gauntlet

    findings = [row(file="a.py"), row(file="b.py")]
    patch = {"file": "a.py", "old_text": "a", "new_text": "b"}
    if links is not None:
        patch["claims"] = links
    proposal = _proposal(
        [dict(f, root_cause="c", regression_test="t") for f in findings], [patch]
    )
    envelope = {
        "status": "completed",
        "result": {
            "status": "ok",
            "findings": [],
            "artifact": {"format": "markdown", "content": json.dumps(proposal)},
        },
    }
    with pytest.raises(ValueError, match="fixer_patch_invalid"):
        review_gauntlet.validate_fixer_result(envelope, findings)


def test_ledger_step_persists_only_landed_claims():
    skill = (REPO / "plugins/skein-pi/skills/review-gauntlet/SKILL.md").read_text()
    text = " ".join(skill.split())
    assert (
        "also pass `landed_claims(proposal, verified_patches)` as the outcome's optional `claimed` key"
        in text
    )
    assert "`validate_fixer_result`'s `claimed` list as the outcome's" not in text


# Every Pi state reader x a FIFO at its path -> what the call must do. Without
# a non-blocking, regular-file-only open each of them waits for a writer.
_FIFO_READERS = {
    "ledger-read": (
        (
            "import pi_ledger\n"
            "try:\n"
            "    pi_ledger.PiLedger(path, 't').read()\n"
            "except ValueError as exc:\n"
            "    print('refused', exc)\n"
        ),
        "refused",
    ),
    "write-findings": (
        (
            "import pi_findings\n"
            "try:\n"
            "    pi_findings.write_findings(path)\n"
            "except ValueError as exc:\n"
            "    print('refused', exc)\n"
        ),
        "refused",
    ),
    "cache-load": (
        (
            "import capability_cache\n"
            "print('loaded', capability_cache.load(path, 'g', 'f'))\n"
        ),
        "loaded None",
    ),
    "cache-record": (
        (
            "import capability_cache\n"
            "capability_cache.record(path, 'g', 'f', 'gate_not_installed')\n"
            "print('recorded', path.is_file())\n"
        ),
        "recorded True",
    ),
    "cache-clear-entry": (
        (
            "import capability_cache\n"
            "capability_cache.clear_entry(path, 'g')\n"
            "print('cleared')\n"
        ),
        "cleared",
    ),
}


@pytest.mark.parametrize(
    ("body", "expected"), _FIFO_READERS.values(), ids=list(_FIFO_READERS)
)
def test_state_readers_never_block_on_a_fifo(tmp_path, body, expected):
    path = tmp_path / "gauntlet.json"
    os.mkfifo(path)
    script = (
        "import sys\nfrom pathlib import Path\n"
        f"sys.path.insert(0, {str(REPO / 'plugins/skein-pi/lib')!r})\n"
        f"path = Path({str(path)!r})\n" + body
    )
    try:
        result = subprocess.run(
            [sys.executable, "-I", "-c", script],
            capture_output=True,
            text=True,
            timeout=20,
            check=False,
        )
    except subprocess.TimeoutExpired:
        pytest.fail("a Pi state reader blocked on a FIFO")
    assert result.returncode == 0, result.stderr
    assert result.stdout.startswith(expected), result.stdout
