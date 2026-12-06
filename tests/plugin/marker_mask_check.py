"""Acceptance checks for the review-marker lifecycle mask (Tables A to E).

Run by ``tests/plugin/test-marker-mask.sh``. Imports the canonical
``scripts/marker.py`` (the masked rule) and the vendored 0.14.0 copy
``tests/fixtures/marker-0.14.0/marker.py`` (the old, unmasked rule). A plan is
"signed under the old rule" with the vendored ``write_marker`` and "signed under
the masked rule" with the canonical one.

Exit 0 when every check passes, 1 otherwise.
"""

from __future__ import annotations

import hashlib
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


new = _load("marker_new", ROOT / "scripts" / "marker.py")
old = _load("marker_old", ROOT / "tests" / "fixtures" / "marker-0.14.0" / "marker.py")

PLACEHOLDER = "<!-- reviewed: YYYY-MM-DD @ <hash> -->"
WORKSPACE = "\n## Progress\n\n- [ ] one\n"
TMP = Path(tempfile.mkdtemp(prefix="marker-mask-"))
passed = 0
failed = 0


def check(label: str, ok: bool, detail: str = "") -> None:
    global passed, failed
    if ok:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label} {detail}", file=sys.stderr)


_counter = 0


def write(text: str) -> Path:
    global _counter
    _counter += 1
    path = TMP / f"plan{_counter}.md"
    path.write_bytes(text.encode("utf-8"))
    return path


def plan_text(
    status: str | None = "In Progress",
    completed: str | None = "YYYY-MM-DD (fill when done)",
    extra_header: str = "",
    body: str = "Contract text.\n",
    heading: bool = True,
    marker: str = PLACEHOLDER,
) -> str:
    head = "# Task: demo\n\n"
    if status is not None:
        head += f"**Status**: {status}\n"
    head += "**Component**: demo\n"
    if completed is not None:
        head += f"**Completed**: {completed}\n"
    head += extra_header
    mid = f"\n## Objective\n\n{body}\n" if heading else f"\n{body}\n"
    return head + mid + marker + "\n" + WORKSPACE


def sign(text: str, rule: str) -> Path:
    path = write(text)
    (old if rule == "old" else new).write_marker(path)
    return path


def edit(path: Path, before: str, after: str) -> None:
    data = path.read_bytes().decode("utf-8")
    assert data.count(before) >= 1, f"edit target not found: {before!r}"
    path.write_bytes(data.replace(before, after, 1).encode("utf-8"))


def sub(before: str, after: str):
    """Return a mutation that replaces ``before`` with ``after`` (binds its
    arguments, so it is safe to create inside a loop)."""
    return lambda path: edit(path, before, after)


def state(path: Path) -> str:
    return new.classify_marker(path)


def row(name: str, text: str, mutate, want_old: str, want_masked: str, *, differs=True):
    """One Table A row: sign under both rules, apply ``mutate(path)``, classify.

    Precondition (unless ``differs`` is False): the masked and unmasked hashes
    of the unedited plan differ, otherwise the row proves nothing.
    """
    results = {}
    for rule, want in (("old", want_old), ("masked", want_masked)):
        path = sign(text, rule)
        if differs:
            bytes_text = path.read_bytes().decode("utf-8")
            if new._masked_hash(bytes_text) == new._unmasked_hash(bytes_text):
                check(f"A {name}: precondition masked != unmasked", False)
        mutate(path)
        results[rule] = (state(path), want)
    for rule, (got, want) in results.items():
        check(f"A {name} [{rule}-signed] -> {want}", got == want, f"got {got}")


# ---------------------------------------------------------------------------
# Table A: classify_marker after an edit
# ---------------------------------------------------------------------------
base = plan_text()
row("none", base, lambda p: None, "valid", "valid")
nomarker = plan_text(marker="")
check("A no marker -> missing", state(write(nomarker)) == "missing")
check("A placeholder-only -> placeholder", state(write(base)) == "placeholder")

row(
    "Status value",
    base,
    sub("**Status**: In Progress", "**Status**: Shipped"),
    "stale",
    "valid",
)
row(
    "Completed value",
    base,
    lambda p: edit(
        p, "**Completed**: YYYY-MM-DD (fill when done)", "**Completed**: 2026-12-06"
    ),
    "stale",
    "valid",
)
row(
    "smuggled text on the Status line",
    base,
    lambda p: edit(
        p, "**Status**: In Progress", "**Status**: In Progress — extra text here"
    ),
    "stale",
    "valid",
)
nospace = plan_text(status="x").replace("**Status**: x", "**Status**:x")
row(
    "Status with no space after the colon",
    nospace,
    sub("**Status**:x", "**Status**:y"),
    "stale",
    "valid",
)
row(
    "no '## ' heading above the marker",
    plan_text(heading=False),
    sub("**Status**: In Progress", "**Status**: Shipped"),
    "stale",
    "valid",
)
crlf = plan_text().replace("\n", "\r\n")
row(
    "CRLF plan, Status value edited, terminator unchanged",
    crlf,
    sub("**Status**: In Progress\r\n", "**Status**: Shipped\r\n"),
    "stale",
    "valid",
)
row(
    "Status terminator LF to CRLF",
    base,
    sub("**Status**: In Progress\n", "**Status**: In Progress\r\n"),
    "stale",
    "stale",
)
row(
    "Status and Completed both edited in one edit",
    base,
    lambda p: (
        edit(p, "**Status**: In Progress", "**Status**: Shipped"),
        edit(
            p, "**Completed**: YYYY-MM-DD (fill when done)", "**Completed**: 2026-12-06"
        ),
    ),
    "stale",
    "valid",
)
row(
    "Completed line added after sign-off",
    plan_text(completed=None),
    lambda p: edit(
        p, "**Component**: demo\n", "**Component**: demo\n**Completed**: 2026-12-06\n"
    ),
    "stale",
    "stale",
)
row(
    "Completed line deleted",
    base,
    sub("**Completed**: YYYY-MM-DD (fill when done)\n", ""),
    "stale",
    "stale",
)
row(
    "Status line deleted",
    base,
    sub("**Status**: In Progress\n", ""),
    "stale",
    "stale",
)
row(
    "contract edit above the marker",
    base,
    sub("Contract text.", "Changed contract text."),
    "stale",
    "stale",
)

# Negative rows, run once for each lifecycle field.
for field, value, edited in (
    ("Status", "In Progress", "Shipped"),
    ("Completed", "YYYY-MM-DD (fill when done)", "2026-12-06"),
):
    real = f"**{field}**: {value}"
    real_edit = f"**{field}**: {edited}"
    second = f"**{field}**: second-value"
    second_edit = f"**{field}**: second-edited"

    # Second header line of the same field: only the first is masked.
    row(
        f"second header {field} line edited",
        plan_text(extra_header=f"{second}\n"),
        sub(second, second_edit),
        "stale",
        "stale",
    )
    # Fenced line inside the header, before the real one.
    fenced = f"```\n**{field}**: fenced-value\n```\n"
    head_with_fence = plan_text().replace(
        "**Component**: demo\n", f"{fenced}**Component**: demo\n", 1
    )
    # Put the fence before the real line by moving the real line after it.
    head_with_fence = plan_text()
    head_with_fence = head_with_fence.replace(real + "\n", f"{fenced}{real}\n", 1)
    row(
        f"fenced {field} line before the real one, fenced line edited",
        head_with_fence,
        sub(f"**{field}**: fenced-value", f"**{field}**: fenced-edited"),
        "stale",
        "stale",
    )
    row(
        f"fenced {field} line present, real line edited",
        head_with_fence,
        sub(real, real_edit),
        "stale",
        "valid",
    )
    # Body line after the first '## ' heading.
    row(
        f"body {field} line edited",
        plan_text(body=f"{second}\n"),
        sub(second, second_edit),
        "stale",
        "stale",
    )
    row(
        f"fenced body {field} line edited",
        plan_text(body=f"```\n{second}\n```\n"),
        sub(second, second_edit),
        "stale",
        "stale",
    )
    # The `**Field:**` form: no match, so it stays hashed. The other field keeps
    # its normal line, so masked != unmasked.
    colon_form = f"**{field}:** {value}"
    colon_plan = plan_text().replace(real, colon_form, 1)
    row(
        f"**{field}:** form edited",
        colon_plan,
        sub(colon_form, f"**{field}:** {edited}"),
        "stale",
        "stale",
    )
    # Table row.
    table_row = f"| **{field}** | {value} |"
    table_plan = plan_text().replace(real, table_row, 1)
    row(
        f"table-row {field} edited",
        table_plan,
        sub(table_row, f"| **{field}** | {edited} |"),
        "stale",
        "stale",
    )
    # Indented and list-item forms.
    for label, shape in (("indented", "  {r}"), ("list-item", "- {r}")):
        shaped = shape.format(r=real)
        shaped_plan = plan_text().replace(real, shaped, 1)
        row(
            f"{label} {field} line edited",
            shaped_plan,
            sub(shaped, shape.format(r=real_edit)),
            "stale",
            "stale",
        )

# A table-Status plan with a body bold Status line: the body line stays hashed.
tbl = (
    plan_text()
    .replace("**Status**: In Progress", "| **Status** | In Progress |", 1)
    .replace("Contract text.\n", "Contract text.\n\n**Status**: body-value\n", 1)
)
row(
    "table-Status plan, body **Status**: line edited",
    tbl,
    sub("**Status**: body-value", "**Status**: body-edited"),
    "stale",
    "stale",
)

# ---------------------------------------------------------------------------
# Table B: writer and refresh assertions
# ---------------------------------------------------------------------------
old_signed = sign(base, "old")
old_marker = new.read_marker(old_signed)
new.write_marker(old_signed)
new_marker = new.read_marker(old_signed)
text = old_signed.read_bytes().decode("utf-8")
check(
    "B re-sign of an old-signed plan records the masked hash",
    new_marker[1] == new._masked_hash(text) != new._unmasked_hash(text),
)
check("B re-sign changes read_marker", new_marker[1] != old_marker[1])
check("B re-sign then classify is valid", state(old_signed) == "valid")

fresh = write(base)
new.write_marker(fresh)
check("B write-then-classify on a fresh plan is valid", state(fresh) == "valid")

no_completed = write(plan_text(completed=None))
sha = new.write_marker(no_completed)
check(
    "B write_marker with no **Completed**: line succeeds and is valid",
    state(no_completed) == "valid" and bool(sha),
)

# write-review-marker.py: warns on a missing Completed line, still writes.
cli = ROOT / "scripts" / "write-review-marker.py"
for label, body_text in (
    ("no Completed line", plan_text(completed=None)),
    (
        "format 2, no Completed line",
        plan_text(completed=None).replace(
            "**Component**: demo\n", "**Component**: demo\n**Plan format**: 2\n", 1
        ),
    ),
):
    target = write(body_text)
    proc = subprocess.run(
        [sys.executable, str(cli), str(target)],
        check=False,
        capture_output=True,
        text=True,
    )
    check(
        f"B write-review-marker.py, {label}: exit 0, warning, marker written",
        proc.returncode == 0
        and "Completed" in proc.stderr
        and state(target) == "valid"
        and proc.stdout.strip() == new.read_marker(target)[1],
        f"rc={proc.returncode} stderr={proc.stderr!r}",
    )
target = write(base)
proc = subprocess.run(
    [sys.executable, str(cli), str(target)], check=False, capture_output=True, text=True
)
check(
    "B write-review-marker.py with a Completed line: no warning",
    proc.returncode == 0 and "Completed" not in proc.stderr,
    proc.stderr,
)

# Vendored 0.14.0 reads a masked-signed plan that has a Status line as stale.
masked_signed = sign(base, "masked")
check(
    "B vendored 0.14.0 marker.py: masked-signed plan with a Status line is stale",
    old.classify_marker(masked_signed) == "stale",
)

# Lifecycle carve-out preconditions (the prose is model-executed; see the
# per-mirror grep test for the defer and restore sentences).
old_for_carve = sign(base, "old")
check(
    "B old-signed plan: predicate false, so the lifecycle edit is deferred",
    new.marker_holds_masked_hash(old_for_carve) is False
    and state(old_for_carve) == "valid",
)
carve = sign(base, "masked")
digest_before = new.signed_prefix_sha256(carve)
status_line, completed_line = new.lifecycle_line_numbers(carve)
check(
    "B masked-signed plan: predicate true and both lines located",
    new.marker_holds_masked_hash(carve) is True
    and status_line is not None
    and completed_line is not None,
)
edit(carve, "**Status**: In Progress", "**Status**: Shipped")
edit(carve, "**Completed**: YYYY-MM-DD (fill when done)", "**Completed**: 2026-12-06")
check(
    "B lifecycle edit on a masked-signed plan keeps valid and the digest",
    state(carve) == "valid" and new.signed_prefix_sha256(carve) == digest_before,
)

# ---------------------------------------------------------------------------
# Table C: signed_prefix_sha256 before and after an edit
# ---------------------------------------------------------------------------


def digest_case(label: str, text_in: str, mutate, expect_equal: bool, rule="masked"):
    path = sign(text_in, rule)
    before = new.signed_prefix_sha256(path)
    mutate(path)
    after = new.signed_prefix_sha256(path)
    check(
        f"C digest {label}: {'equal' if expect_equal else 'differs'}",
        (before == after) is expect_equal,
    )


digest_case(
    "Status value",
    base,
    sub("**Status**: In Progress", "**Status**: Shipped"),
    True,
)
digest_case(
    "Completed value",
    base,
    lambda p: edit(
        p, "**Completed**: YYYY-MM-DD (fill when done)", "**Completed**: 2026-12-06"
    ),
    True,
)
digest_case(
    "both values in one edit",
    base,
    lambda p: (
        edit(p, "**Status**: In Progress", "**Status**: Shipped"),
        edit(
            p, "**Completed**: YYYY-MM-DD (fill when done)", "**Completed**: 2026-12-06"
        ),
    ),
    True,
)
digest_case(
    "Completed line added",
    plan_text(completed=None),
    lambda p: edit(
        p, "**Component**: demo\n", "**Component**: demo\n**Completed**: x\n"
    ),
    False,
)
digest_case(
    "contract edit",
    base,
    sub("Contract text.", "Other text."),
    False,
)
for separator in (
    "\n",
    "\r\n",
    "\r",
    "\v",
    "\f",
    "\x1c",
    "\x1d",
    "\x1e",
    "\x85",
    "\u2028",
    "\u2029",
):
    contract = base.replace(
        "**Status**: In Progress\n",
        f"**Status**: In Progress{separator}## Objective{separator}First objective\n",
    )
    change_objective = sub("First objective", "Changed objective")
    row(f"contract after {separator!r}", contract, change_objective, "stale", "stale")
    digest_case(f"contract after {separator!r}", contract, change_objective, False)
    p = sign(contract, "masked")
    check(
        f"E heading after {separator!r} ends the lifecycle header",
        new.lifecycle_line_numbers(p) == (3, None),
        str(new.lifecycle_line_numbers(p)),
    )
    raw_prefix = f"# Task{separator}**Status**: In Progress{separator}"
    p = sign(raw_prefix + PLACEHOLDER, "masked")
    check(
        f"E writer preserves the final {separator!r} in the prefix",
        p.read_bytes().startswith((raw_prefix + "<!-- reviewed:").encode("utf-8"))
        and state(p) == "valid",
    )
digest_case(
    "marker date rewritten, same hash",
    base,
    lambda p: p.write_bytes(
        p.read_bytes()
        .decode("utf-8")
        .replace(
            "<!-- reviewed: " + new.read_marker(p)[0],
            "<!-- reviewed: 2001-01-01",
        )
        .encode("utf-8")
    ),
    False,
)
colon_status = plan_text().replace(
    "**Status**: In Progress", "**Status:** In Progress", 1
)
digest_case(
    "**Status:** form edit",
    colon_status,
    sub("**Status:** In Progress", "**Status:** Shipped"),
    False,
)
table_status = plan_text().replace(
    "**Status**: In Progress", "| **Status** | In Progress |", 1
)
digest_case(
    "table-row Status edit",
    table_status,
    sub("| In Progress |", "| Shipped |"),
    False,
)

# ---------------------------------------------------------------------------
# Table D: callers resolve old-signed and masked-signed plans correctly
# ---------------------------------------------------------------------------
conduct_copies = [
    ROOT / "plugins" / "skein" / "skills" / "conduct" / "marker.py",
    ROOT / "plugins" / "skein-codex" / "skills" / "conduct" / "marker.py",
]
for copy in conduct_copies:
    mod = _load(f"conduct_{copy.parent.parent.parent.name}", copy)
    rel = copy.relative_to(ROOT)
    p_old = sign(base, "old")
    check(
        f"D {rel}: marker_is_stale on an old-signed plan is False",
        mod.marker_is_stale(p_old) is False,
    )
    p_new = sign(base, "masked")
    check(
        f"D {rel}: marker_is_stale on a masked-signed plan is False",
        mod.marker_is_stale(p_new) is False,
    )
    hash_before = mod.compute_plan_hash(p_new)
    edit(p_new, "**Status**: In Progress", "**Status**: Shipped")
    check(
        f"D {rel}: masked-signed plan after a Status edit is not stale",
        mod.marker_is_stale(p_new) is False
        and mod.compute_plan_hash(p_new) == hash_before,
    )
    edit(p_new, "Contract text.", "Changed.")
    check(
        f"D {rel}: masked-signed plan after a contract edit is stale",
        mod.marker_is_stale(p_new) is True,
    )
    p_resume = sign(base, "old")
    edit(p_resume, "Contract text.", "Changed.")
    mod.write_marker(p_resume)
    check(
        f"D {rel}: write_marker on --resume refreshes to the masked hash",
        mod.read_marker(p_resume)[1] == mod.compute_plan_hash(p_resume)
        and mod.marker_is_stale(p_resume) is False,
    )

# ---------------------------------------------------------------------------
# Table E: locator and predicate
# ---------------------------------------------------------------------------
p = sign(base, "masked")
check(
    "E masked-signed, both lines: lines and predicate",
    new.lifecycle_line_numbers(p) == (3, 5) and new.marker_holds_masked_hash(p) is True,
    str(new.lifecycle_line_numbers(p)),
)
p = sign(plan_text(completed=None), "masked")
check(
    "E masked-signed, no Completed line",
    new.lifecycle_line_numbers(p) == (3, None)
    and new.marker_holds_masked_hash(p) is True,
)
p = sign(base, "old")
check(
    "E old-signed, Status line present: predicate false",
    new.lifecycle_line_numbers(p) == (3, 5)
    and new.marker_holds_masked_hash(p) is False,
)
tbl_nocomp = plan_text(completed=None).replace(
    "**Status**: In Progress", "| **Status** | In Progress |", 1
)
p = sign(tbl_nocomp, "masked")
check(
    "E nothing maskable: locator (None, None), predicate true (hashes equal)",
    new.lifecycle_line_numbers(p) == (None, None)
    and new.marker_holds_masked_hash(p) is True,
)
p = sign(base, "masked")
edit(p, "Contract text.", "Changed.")
check(
    "E stale marker: predicate false",
    new.marker_holds_masked_hash(p) is False and state(p) == "stale",
)
p = write(base)
check(
    "E placeholder-only plan: predicate false, locator works",
    new.marker_holds_masked_hash(p) is False
    and new.lifecycle_line_numbers(p) == (3, 5),
)
p = write(nomarker)
check(
    "E no marker: predicate false, locator works",
    new.marker_holds_masked_hash(p) is False
    and new.lifecycle_line_numbers(p) == (3, 5),
)

# ---------------------------------------------------------------------------
# Frozen-plan golden: real plans classify identically under 0.14.0 and now
# ---------------------------------------------------------------------------
golden_dir = ROOT / "tests" / "fixtures" / "marker-golden"
rows = [
    line.split("\t")
    for line in (golden_dir / "golden-states.tsv").read_text().splitlines()
    if line
]
seen_states = set()
for name, want in rows:
    plan_path = golden_dir / name
    got_old = old.classify_marker(plan_path)
    got_new = new.classify_marker(plan_path)
    seen_states.add(want)
    check(
        f"golden {name}: 0.14.0 and current both classify {want}",
        got_old == want and got_new == want,
        f"old={got_old} new={got_new}",
    )
check(
    "golden covers all four states",
    seen_states == {"valid", "stale", "placeholder", "missing"},
)
check(
    "golden has at least two 'missing' plans",
    sum(1 for _, s in rows if s == "missing") >= 2,
)

# The vendored copy is the pinned 0.14.0 blob.
blob = subprocess.run(
    ["git", "hash-object", str(ROOT / "tests/fixtures/marker-0.14.0/marker.py")],
    check=False,
    capture_output=True,
    text=True,
).stdout.strip()
check(
    "vendored marker.py is the v0.14.0 blob",
    blob == "f8d1decdedc9d2d53fe0f62d08469017843a4af8",
    blob,
)
digest = hashlib.sha256(
    (ROOT / "tests/fixtures/marker-0.14.0/marker.py").read_bytes()
).hexdigest()
check(
    "vendored marker.py sha256 is pinned",
    digest == "d6142344fb61b4ecd314d731a799b272991847c1526f7b8fe2bbb0af63a4b092",
    digest,
)

print(f"\nSummary: {passed} passed, {failed} failed")
sys.exit(0 if failed == 0 and passed > 0 else 1)
