#!/usr/bin/env bash
# docs/state-schema.md fenced `list <id>` blocks must equal the code-side
# sources: the gauntlet ledger, findings-ledger.sh --schema, both conductor.py
# exports, the Pi ledger and the Pi findings constants.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PAGE="$ROOT_DIR/docs/state-schema.md"
LIB="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib"
FIXTURE="$ROOT_DIR/tests/gauntlet/fixtures/findings-ledger/main"

PASS=0
FAIL=0
pass() {
	echo "PASS: $1"
	PASS=$((PASS + 1))
}
fail() {
	echo "FAIL: $1" >&2
	FAIL=$((FAIL + 1))
}

TMP_DIRS=()
cleanup() {
	local d
	for d in ${TMP_DIRS[@]+"${TMP_DIRS[@]}"}; do
		[[ -n "$d" && -d "$d" ]] && rm -rf "$d"
	done
}
trap cleanup EXIT

WORK="$(mktemp -d)"
TMP_DIRS+=("$WORK")

# page_list PAGE ID — prints the entries of the one `list ID` block, in page
# order. Exit 3 when the block is missing, 4 when it is duplicated.
page_list() {
	awk -v id="$2" '
		$0 == "```list " id { n++; inblock = (n == 1); next }
		inblock && $0 == "```" { inblock = 0; next }
		inblock { print }
		END { if (n == 0) exit 3; if (n > 1) exit 4 }
	' "$1"
}

sorted() { LC_ALL=C sort; }

# check_list PAGE ID ACTUAL_FILE ordered|set
# Returns 0 on equal, 1 on mismatch, so the self-check can invert it.
check_list() {
	local page="$1" id="$2" actual="$3" mode="$4" rc=0 got
	got="$WORK/page.$id.txt"
	page_list "$page" "$id" >"$got" || rc=$?
	if [[ "$rc" -eq 3 ]]; then
		echo "list '$id' is missing from the page" >&2
		return 1
	elif [[ "$rc" -eq 4 ]]; then
		echo "list '$id' is duplicated on the page" >&2
		return 1
	fi
	if [[ ! -s "$got" ]]; then
		echo "list '$id' is empty" >&2
		return 1
	fi
	if [[ "$(sort "$got" | uniq -d | wc -l)" -ne 0 ]]; then
		echo "list '$id' has duplicate entries" >&2
		return 1
	fi
	if [[ "$mode" == "set" ]]; then
		sorted <"$got" >"$got.cmp"
		sorted <"$actual" >"$actual.cmp"
		got="$got.cmp"
		actual="$actual.cmp"
	fi
	if diff "$got" "$actual" >"$WORK/diff.txt"; then
		return 0
	fi
	echo "list '$id' differs (< page, > code):" >&2
	cat "$WORK/diff.txt" >&2
	return 1
}

assert_list() {
	if check_list "${@:2}"; then pass "$1"; else fail "$1"; fi
}

assert_files_equal() { # LABEL A B
	if diff <(sorted <"$2") <(sorted <"$3") >/dev/null; then pass "$1"; else fail "$1"; fi
}

# --- gauntlet ledger: --init plus one keyed append ---------------------------
LEDGER="$WORK/ledger.json"
printf '%s\n' "$(printf 'a%.0s' $(seq 1 40))" >"$WORK/present.txt"
printf '%s\n' "$(printf 'a%.0s' $(seq 1 40))" >"$WORK/claimed.txt"
"$LIB/convergence-ledger.sh" --init --ledger "$LEDGER" --target "branch:schema-doc" >/dev/null
"$LIB/convergence-ledger.sh" --ledger "$LEDGER" --target "branch:schema-doc" \
	--count 1 --structural 0 --local 1 --pass-type full --quarantine 0 \
	--present-keys "$WORK/present.txt" --claimed-keys "$WORK/claimed.txt" >/dev/null 2>&1 || true
jq -r 'keys_unsorted[]' "$LEDGER" >"$WORK/root.txt"
jq -r '.rounds[0] | keys_unsorted[]' "$LEDGER" >"$WORK/round.txt"
if [[ "$(jq '.rounds | length' "$LEDGER")" == "1" ]]; then pass "keyed append recorded one round"; else fail "keyed append recorded one round"; fi
assert_list "gauntlet-ledger-root-fields" "$PAGE" gauntlet-ledger-root-fields "$WORK/root.txt" set
assert_list "gauntlet-ledger-round-fields" "$PAGE" gauntlet-ledger-round-fields "$WORK/round.txt" set

# present_supplied is conditionally stored (never in the list): a tracked full
# pass with no unresolved gates recorded without --present-keys stores false.
if [[ "$(jq '.rounds[0] | has("present_supplied")' "$LEDGER")" == "false" ]]; then
	pass "keyed append with --present-keys stores no present_supplied"
else
	fail "keyed append with --present-keys stores no present_supplied"
fi
"$LIB/convergence-ledger.sh" --ledger "$LEDGER" --target "branch:schema-doc" \
	--count 1 --structural 0 --local 1 --pass-type full --quarantine 0 \
	--unresolved 0 >/dev/null 2>&1 || true
if [[ "$(jq '.rounds | length' "$LEDGER")" == "2" && "$(jq '.rounds[1].present_supplied' "$LEDGER")" == "false" ]]; then
	pass "tracked full pass without --present-keys stores present_supplied false"
else
	fail "tracked full pass without --present-keys stores present_supplied false"
fi

# --- per-round root causes: one row from write-root-causes.sh ----------------
RC_CHECKOUT="$WORK/root-causes"
RC_ROUND="$RC_CHECKOUT/.gauntlet/ledger/round-1"
mkdir -p "$RC_ROUND"
git -C "$RC_CHECKOUT" init -q
printf '%s\n' '{"claimed":[{"file":"a.sh","line":1,"category":"Logic","summary":"s","root_cause":{"label":"other","mechanism":"m","text":"t"}}]}' >"$RC_ROUND/fixer-report.json"
jq -c '.claimed[]' "$RC_ROUND/fixer-report.json" >"$RC_ROUND/claimed-findings.jsonl"
"$LIB/../scripts/finding-key.sh" "$RC_ROUND/claimed-findings.jsonl" >"$RC_ROUND/claimed-keys.txt"
"$LIB/write-root-causes.sh" --run-dir "$RC_CHECKOUT/.gauntlet/ledger" --round 1 >/dev/null
jq -r 'keys_unsorted[]' "$RC_ROUND/root-causes.jsonl" >"$WORK/rc-row.txt"
assert_list "gauntlet-root-cause-row-fields" "$PAGE" gauntlet-root-cause-row-fields "$WORK/rc-row.txt" ordered

# --- root-cause stop record: one stop driven through every entry field --------
RS_LIB="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib"
RS_CHECKOUT="$WORK/root-cause-stop"
RS_LEDGER="$RS_CHECKOUT/.gauntlet/ledger.json"
RS_RUN="$RS_CHECKOUT/.gauntlet/ledger"
git init -q "$RS_CHECKOUT"
git -C "$RS_CHECKOUT" config commit.gpgsign false
git -C "$RS_CHECKOUT" config core.hooksPath .git/hooks
rs_git() { git -C "$RS_CHECKOUT" -c user.name=t -c user.email=t@example.invalid "$@"; }
rs_git commit -q --allow-empty -m base
mkdir -p "$RS_CHECKOUT/.gauntlet"
(cd "$RS_CHECKOUT" && "$RS_LIB/convergence-ledger.sh" --init --ledger "$RS_LEDGER" --target t >/dev/null)
for rs_n in 1 2; do
	mkdir -p "$RS_RUN/round-$rs_n"
	printf '{"v":1,"finding_key":"%s","file":"a.sh","root_cause_key":"%s","label":"other","mechanism":"m","text":"t","round":%s}\n' \
		"$(printf 'f%.0s' {1..40})" "$(printf '1%.0s' {1..64})" "$rs_n" >"$RS_RUN/round-$rs_n/root-causes.jsonl"
	(cd "$RS_CHECKOUT" && "$RS_LIB/convergence-ledger.sh" --ledger "$RS_LEDGER" --target t \
		--count "$((3 - rs_n))" --structural 0 --local 1 --pass-type full --quarantine 0 >/dev/null)
done
rs() { "$RS_LIB/root-cause-stop.sh" "$@" --ledger "$RS_LEDGER" >/dev/null; }
rs_head() { rs_git rev-parse HEAD; }
rs --record --head-oid "$(rs_head)"
rs --escalate --reason needs_input
rs --reopen
rs --begin-triage --start-oid "$(rs_head)"
printf '{"claimed":[],"design_deltas":[]}' | rs --write-triage-report --round 2
if [[ -f "$RS_RUN/round-2/triage-report-111111111111.json" ]]; then
	pass "--write-triage-report writes the page's keyed round-N/triage-report-<12hex>.json"
else
	fail "--write-triage-report did not write round-2/triage-report-111111111111.json"
fi
printf 'fix\n' >"$RS_CHECKOUT/fix.txt"
printf 'fix.txt\0' >"$WORK/verified-paths"
GIT_INDEX_FILE="$WORK/approval-index" rs_git read-tree HEAD
GIT_INDEX_FILE="$WORK/approval-index" rs_git add -- fix.txt
rs_tree="$(GIT_INDEX_FILE="$WORK/approval-index" rs_git write-tree)"
GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
	rs --commit-triage --paths-file "$WORK/verified-paths" --expected-tree "$rs_tree" <<<'fix'
jq -r 'keys_unsorted[]' "$RS_RUN/root-cause-stop.json" >"$WORK/rs-root.txt"
jq -r '.stops[0] | keys_unsorted[]' "$RS_RUN/root-cause-stop.json" >"$WORK/rs-entry.txt"
grep -A2 '\.status | \. == ' "$RS_LIB/root-cause-stop.sh" | grep -oE '\. == "[a-z_]+"' |
	cut -d'"' -f2 >"$WORK/rs-status.txt"
assert_list "gauntlet-root-cause-stop-root-fields" "$PAGE" gauntlet-root-cause-stop-root-fields "$WORK/rs-root.txt" ordered
assert_list "gauntlet-root-cause-stop-entry-fields" "$PAGE" gauntlet-root-cause-stop-entry-fields "$WORK/rs-entry.txt" set
assert_list "gauntlet-root-cause-stop-statuses" "$PAGE" gauntlet-root-cause-stop-statuses "$WORK/rs-status.txt" set

# shellcheck disable=SC2016  # the backticks are Markdown, not expansions
for rs_sentence in \
	'`.gauntlet/<ledger-stem>/round-N/triage-report-<12hex>.json` through the noclobber temp `round-N/.triage-report-<12hex>.tmp`' \
	'`<12hex>` is the first 12 hex characters of the stop'"'"'s `root_cause_key`' \
	'Stdin must be exactly one strict JSON object' \
	'reads one report per stop with `status: triaged`, `triage_path: fixer` and `stop_round` equal to that round, preferring the keyed name' \
	'stands in only when exactly one stop qualifies for that round and its keyed report is absent' \
	'makes the collection incomplete, so the sink reports `Design deltas: unknown`' \
	'`git symbolic-ref --short HEAD` in the ledger'"'"'s checkout at `--record`, which refuses a detached HEAD' \
	'Entries written before this field have none and skip the branch check' \
	'Nothing removes it automatically' \
	'`epoch_floor` is an optional root key' \
	'must be from 1 to the round count + 1' \
	'Resuming a run with an older skein build after a root-cause stop or triage is unsupported' \
	'The Pi gauntlet records no root causes, so its `root_cause_key` stays null. The root-cause stop rule and its triage are Claude and Codex only'; do
	if grep -qF -- "$rs_sentence" "$PAGE"; then
		pass "the page states: $rs_sentence"
	else
		fail "the page lacks: $rs_sentence"
	fi
done

# --- findings-ledger.sh --schema and a fixture findings.json ----------------
SCHEMA="$WORK/schema.json"
bash "$LIB/findings-ledger.sh" --schema >"$SCHEMA"
jq -r '.fields[]' "$SCHEMA" >"$WORK/f-top.txt"
jq -r '.finding_fields[]' "$SCHEMA" >"$WORK/f-rec.txt"
jq -r '.statuses[]' "$SCHEMA" >"$WORK/f-status.txt"
assert_list "findings-top-fields" "$PAGE" findings-top-fields "$WORK/f-top.txt" ordered
assert_list "findings-record-fields" "$PAGE" findings-record-fields "$WORK/f-rec.txt" ordered
assert_list "findings-statuses" "$PAGE" findings-statuses "$WORK/f-status.txt" ordered

FIXT_CHECKOUT="$WORK/fixture-checkout"
mkdir "$FIXT_CHECKOUT"
git init -q "$FIXT_CHECKOUT"
cp -R "$FIXTURE/gauntlet" "$FIXT_CHECKOUT/.gauntlet"
bash "$LIB/findings-ledger.sh" --ledger "$FIXT_CHECKOUT/.gauntlet/ledger.json" >/dev/null
FJSON="$FIXT_CHECKOUT/.gauntlet/ledger.findings.json"
if [[ -f "$FJSON" ]]; then
	jq -r 'keys_unsorted[]' "$FJSON" >"$WORK/fx-top.txt"
	jq -r '.findings[0] | keys_unsorted[]' "$FJSON" >"$WORK/fx-rec.txt"
	jq -r '[.findings[].status] | unique[]' "$FJSON" >"$WORK/fx-status.txt"
	assert_files_equal "fixture findings.json top-level keys equal --schema fields" "$WORK/fx-top.txt" "$WORK/f-top.txt"
	assert_files_equal "fixture findings.json record keys equal --schema finding_fields" "$WORK/fx-rec.txt" "$WORK/f-rec.txt"
	if [[ -z "$(sorted <"$WORK/fx-status.txt" | comm -23 - <(sorted <"$WORK/f-status.txt"))" ]]; then
		pass "fixture findings.json statuses are within --schema statuses"
	else
		fail "fixture findings.json statuses are within --schema statuses"
	fi
else
	fail "findings-ledger.sh wrote no findings.json for the fixture"
fi

# --- conduct: both runtimes --------------------------------------------------
dump_conduct() { # RUNTIME_DIR IMPORT_STMT OUTPREFIX
	(
		cd "$1"
		python3 -I -c "
import sys
sys.path.insert(0, '.')
$2
for name in ('STATE_FIELDS', 'PERSISTED_STATUSES', 'RESULT_ONLY_STATUSES'):
    open(sys.argv[1] + '.' + name, 'w').write('\n'.join(sorted(getattr(c, name))) + '\n')
" "$3"
	)
}
dump_conduct "$ROOT_DIR/plugins/skein/skills/conduct" "import conductor as c" "$WORK/claude"
dump_conduct "$ROOT_DIR/plugins/skein-codex/skills" "from conduct import conductor as c" "$WORK/codex"
assert_list "conduct-state-fields-claude" "$PAGE" conduct-state-fields-claude "$WORK/claude.STATE_FIELDS" ordered
assert_list "conduct-state-fields-codex" "$PAGE" conduct-state-fields-codex "$WORK/codex.STATE_FIELDS" ordered
assert_list "conduct-persisted-statuses vs Claude" "$PAGE" conduct-persisted-statuses "$WORK/claude.PERSISTED_STATUSES" ordered
assert_list "conduct-persisted-statuses vs Codex" "$PAGE" conduct-persisted-statuses "$WORK/codex.PERSISTED_STATUSES" ordered
assert_list "conduct-result-only-statuses vs Claude" "$PAGE" conduct-result-only-statuses "$WORK/claude.RESULT_ONLY_STATUSES" ordered
assert_list "conduct-result-only-statuses vs Codex" "$PAGE" conduct-result-only-statuses "$WORK/codex.RESULT_ONLY_STATUSES" ordered
# The exported fields a writer never assigns. The scan below checks the list
# against the writer in both directions. A runtime whose writer assigns every
# exported field has no list, which reads as empty: dropping a list that
# still names a field then fails the scan as an unwritten export.
for rt in claude codex; do
	rc=0
	page_list "$PAGE" "conduct-unwritten-fields-$rt" >"$WORK/$rt.UNWRITTEN" || rc=$?
	if { [[ "$rc" -eq 0 && -s "$WORK/$rt.UNWRITTEN" ]] || [[ "$rc" -eq 3 ]]; } &&
		[[ "$(sorted <"$WORK/$rt.UNWRITTEN" | uniq -d | wc -l)" -eq 0 ]]; then
		pass "conduct-unwritten-fields-$rt is at most one non-empty list without duplicates"
	else
		fail "conduct-unwritten-fields-$rt is at most one non-empty list without duplicates"
	fi
done

# The exports above can match the page while the writer emits something else,
# so every key and status literal the writer assigns must be in its exports,
# every exported field must still be assigned unless the page lists it as
# unwritten, and every exported status must still be assigned (persisted) or
# returned (result-only) somewhere.
cat >"$WORK/scan_writer.py" <<'PY'
import ast
import sys

src, prefix, entry_list, unwritten_list = sys.argv[1:5]


def read(name):
    return set(open(prefix + "." + name).read().split())


fields = read("STATE_FIELDS")
persisted = read("PERSISTED_STATUSES")
result_only = read("RESULT_ONLY_STATUSES")
results = persisted | result_only
documented_entry = set(open(entry_list).read().split())
unwritten = set(open(unwritten_list).read().split())
top_fields = {f for f in fields if "[]." not in f}
keys, statuses, returned, entry_keys = set(), set(), set(), set()
entry_literals = 0
unresolved = []


# Names a writer binds a whole state dict to (load, Codex normalisation and
# migration, Claude legacy bootstrap), and the phase entry whose subscript
# writes and dict literals are completed_phases[] fields. A dict literal
# with a "commit_sha" key is a phase entry whatever name it is bound to.
STATE_NAMES = {"state", "normalized", "migrated", "parsed"}
ENTRY_NAMES = {"completed"}
ENTRY_MARKER = "commit_sha"
INIT_FUNCS = {"_init_state"}


def is_state(node):
    return isinstance(node, ast.Name) and node.id in STATE_NAMES


def literal(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    return None


def add_dict(node):
    keys.update(k.value for k in node.keys if literal(k))
    for k, v in zip(node.keys, node.values):
        if literal(k) == "status" and literal(v):
            statuses.add(v.value)


def add_entry_dict(node):
    global entry_literals
    entry_literals += 1
    entry_keys.update(k.value for k in node.keys if literal(k))


def sink(node):
    if is_state(node):
        return "state"
    if isinstance(node, ast.Name) and node.id in ENTRY_NAMES:
        return "entry"
    return None


def add_key(where, key, value):
    if where == "entry":
        entry_keys.add(key)
        return
    keys.add(key)
    if key == "status" and literal(value):
        statuses.add(value.value)


# Keys a merge into a state or entry dict writes: a dict literal and its
# ** unpackings, dict(...) keywords and arguments, and | operands. Merging a
# state or entry name adds no key. Anything else cannot be read statically,
# so a strict merge (update, setdefault, |=) of it is reported.
def absorb(where, node, strict):
    if isinstance(node, ast.Dict):
        if where == "entry":
            add_entry_dict(node)
        else:
            add_dict(node)
        for k, v in zip(node.keys, node.values):
            if k is None:
                absorb(where, v, strict)
        return
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "dict":
        for arg in node.args:
            absorb(where, arg, strict)
        for kw in node.keywords:
            if kw.arg is None:
                absorb(where, kw.value, strict)
            else:
                add_key(where, kw.arg, kw.value)
        return
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
        absorb(where, node.left, strict)
        absorb(where, node.right, strict)
        return
    if isinstance(node, ast.Name) and (node.id in STATE_NAMES or node.id in ENTRY_NAMES):
        return
    if strict:
        unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")


tree = ast.parse(open(src).read())
for fn in ast.walk(tree):
    if isinstance(fn, ast.FunctionDef) and fn.name in INIT_FUNCS:
        for node in ast.walk(fn):
            if isinstance(node, ast.Return) and isinstance(node.value, ast.Dict):
                add_dict(node.value)
for node in ast.walk(tree):
    if isinstance(node, ast.Dict) and ENTRY_MARKER in map(literal, node.keys):
        add_entry_dict(node)
    if isinstance(node, (ast.Assign, ast.AugAssign, ast.AnnAssign)):
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        for t in targets:
            if isinstance(t, ast.Subscript) and is_state(t.value) and literal(t.slice):
                keys.add(t.slice.value)
                if t.slice.value == "status" and literal(node.value):
                    statuses.add(node.value.value)
            if (
                isinstance(t, ast.Subscript)
                and isinstance(t.value, ast.Name)
                and t.value.id in ENTRY_NAMES
                and literal(t.slice)
            ):
                entry_keys.add(t.slice.value)
            where = sink(t)
            if where and node.value is not None:
                augmented = isinstance(node, ast.AugAssign)
                if augmented and not isinstance(node.op, ast.BitOr):
                    continue
                absorb(where, node.value, strict=augmented)
    if isinstance(node, ast.Call):
        func = node.func
        where = sink(func.value) if isinstance(func, ast.Attribute) else None
        if where and func.attr == "setdefault":
            if node.args and literal(node.args[0]):
                add_key(where, node.args[0].value, node.args[1] if len(node.args) > 1 else None)
            else:
                unresolved.append(f"line {node.lineno}: {ast.unparse(node)}")
        if where and func.attr == "update":
            for arg in node.args:
                absorb(where, arg, strict=True)
            for kw in node.keywords:
                if kw.arg is None:
                    absorb(where, kw.value, strict=True)
                else:
                    add_key(where, kw.arg, kw.value)
        if isinstance(func, ast.Name) and func.id == "ConductResult":
            for kw in node.keywords:
                if kw.arg == "status" and literal(kw.value):
                    returned.add(kw.value.value)

exported_entry = {
    f.split("[].", 1)[1] for f in fields if f.startswith("completed_phases[].")
}
bad = sorted(
    [f"field {k}" for k in keys - fields]
    + [f"exported field never written {k}" for k in top_fields - keys - unwritten]
    + [f"field listed as unwritten is written {k}" for k in unwritten & keys]
    + [f"field listed as unwritten is not exported {k}" for k in unwritten - top_fields]
    + [f"persisted status {s}" for s in statuses - persisted]
    + [f"exported persisted status never written {s}" for s in persisted - statuses]
    + [f"result status {s}" for s in returned - results]
    + [f"exported result-only status never returned {s}" for s in result_only - returned]
    + [f"undocumented entry field {k}" for k in entry_keys - documented_entry]
    + [f"documented entry field never written {k}" for k in documented_entry - entry_keys]
    + [f"exported entry field not on the page {k}" for k in exported_entry - documented_entry]
    + [f"merge the scan cannot read {u}" for u in unresolved]
)
if not keys or not statuses or not returned or not entry_literals:
    bad.append("scan found no writes; the AST patterns no longer match the writer")
for line in bad:
    print(line, file=sys.stderr)
sys.exit(1 if bad else 0)
PY
# Phase-entry fields have no code export; the page list is the contract and
# the scan checks each writer against it in both directions.
ENTRY_LIST="$WORK/page-entry.txt"
if page_list "$PAGE" conduct-phase-entry-fields >"$ENTRY_LIST" && [[ -s "$ENTRY_LIST" ]] &&
	[[ "$(sorted <"$ENTRY_LIST" | uniq -d | wc -l)" -eq 0 ]]; then
	pass "conduct-phase-entry-fields is one non-empty list without duplicates"
else
	fail "conduct-phase-entry-fields is one non-empty list without duplicates"
fi
scan_writer() { python3 -I "$WORK/scan_writer.py" "$1" "$2" "${3:-$ENTRY_LIST}" "${4:-$2.UNWRITTEN}"; }
for rt in claude codex; do
	case "$rt" in
	claude) src="$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" ;;
	codex) src="$ROOT_DIR/plugins/skein-codex/skills/conduct/conductor.py" ;;
	esac
	if scan_writer "$src" "$WORK/$rt"; then
		pass "conduct $rt writer emits only exported fields and statuses"
	else
		fail "conduct $rt writer emits only exported fields and statuses"
	fi
done

# --- Pi ----------------------------------------------------------------------
(
	cd "$ROOT_DIR/plugins/skein-pi/lib"
	python3 -I -c "
import sys
sys.path.insert(0, '.')
import pi_findings as p
for name, path in (('FINDINGS_TOP_FIELDS', 'top'), ('FINDING_FIELDS', 'rec'), ('FINDINGS_STATUSES', 'status')):
    open(sys.argv[1] + '/pi-' + path + '.txt', 'w').write('\n'.join(getattr(p, name)) + '\n')
" "$WORK"
)
assert_list "pi-findings-top-fields" "$PAGE" pi-findings-top-fields "$WORK/pi-top.txt" ordered
assert_list "pi-findings-record-fields" "$PAGE" pi-findings-record-fields "$WORK/pi-rec.txt" ordered
assert_list "pi-findings-statuses" "$PAGE" pi-findings-statuses "$WORK/pi-status.txt" ordered
assert_files_equal "Pi record keys equal gauntlet finding_fields" "$WORK/pi-rec.txt" "$WORK/f-rec.txt"
# The page tells readers the two findings.json writers apart by this key pair.
if [[ "$(comm -3 <(sorted <"$WORK/f-top.txt") <(sorted <"$WORK/pi-top.txt") | tr -d '\t' | sorted | tr '\n' ' ')" == "skipped_rounds skipped_rows " ]]; then
	pass "gauntlet and Pi findings.json top-level keys differ only in skipped_rounds and skipped_rows"
else
	fail "gauntlet and Pi findings.json top-level keys must differ only in skipped_rounds and skipped_rows"
fi

# Pi ledger: root fields from a new ledger; statuses and decisions from the
# constants the reader validates with, each accepted and a near miss refused.
(
	cd "$ROOT_DIR/plugins/skein-pi/lib"
	python3 -I -c "
import sys, tempfile
from pathlib import Path
sys.path.insert(0, '.')
import pi_ledger as p
base = sys.argv[1]
with tempfile.TemporaryDirectory() as d:
    ledger = p.PiLedger(Path(d).resolve() / 'l.json', 't')
    open(base + '/pil-root.txt', 'w').write('\n'.join(ledger.init()) + '\n')
for name, path in (('ROUND_STATUSES', 'round'), ('GATE_STATUSES', 'gate'), ('DECISIONS', 'decision')):
    open(base + '/pil-' + path + '.txt', 'w').write('\n'.join(getattr(p, name)) + '\n')
def accepts(outcome):
    try:
        p.PiLedger._validate_round(outcome)
        return True
    except ValueError:
        return False
gate = {'gate': 'g', 'status': 'skipped', 'findings': []}
passed = {'gate': 'g', 'status': 'passed', 'findings': []}
bad = [s for s in p.ROUND_STATUSES if not accepts({'status': s, 'gates': [passed if s == 'success' else gate]})]
bad += [s for s in p.GATE_STATUSES if not accepts({'status': 'continue', 'gates': [{'gate': 'g', 'status': s, 'findings': [{}] if s == 'findings' else []}]})]
bad += ['round:' + s for s in ('cap', 'no-rounds', 'Success') if accepts({'status': s, 'gates': [gate]})]
bad += ['gate:' + s for s in ('failed', 'Passed') if accepts({'status': 'continue', 'gates': [{'gate': 'g', 'status': s, 'findings': []}]})]
open(base + '/pil-bad.txt', 'w').write('\n'.join(bad))
" "$WORK"
)
assert_list "pi-ledger-root-fields equal a new Pi ledger" "$PAGE" pi-ledger-root-fields "$WORK/pil-root.txt" ordered
assert_list "pi-ledger-round-statuses" "$PAGE" pi-ledger-round-statuses "$WORK/pil-round.txt" ordered
assert_list "pi-ledger-gate-statuses" "$PAGE" pi-ledger-gate-statuses "$WORK/pil-gate.txt" ordered
assert_list "pi-ledger-decisions" "$PAGE" pi-ledger-decisions "$WORK/pil-decision.txt" ordered
if [[ ! -s "$WORK/pil-bad.txt" ]]; then
	pass "the Pi reader accepts every listed round and gate status and refuses near misses"
else
	fail "the Pi reader disagrees with its status constants: $(tr '\n' ' ' <"$WORK/pil-bad.txt")"
fi

# derive_findings output on a tiny two-round ledger must match the page lists.
(
	cd "$ROOT_DIR/plugins/skein-pi/lib"
	python3 -I -c "
import sys
sys.path.insert(0, '.')
import pi_findings as p
row = {'file': 'a.py', 'line': 1, 'category': 'Bug', 'summary': 'one'}
other = {'file': 'b.py', 'line': 2, 'category': 'Bug', 'summary': 'two'}
ledger = {'schema_version': 1, 'target': 't', 'decision': 'success', 'rounds': [
    {'round': 1, 'status': 'continue', 'gates': [{'gate': 'g', 'status': 'findings', 'findings': [row, other]}], 'claimed': [row]},
    {'round': 2, 'status': 'continue', 'gates': [{'gate': 'g', 'status': 'findings', 'findings': [other]}]},
]}
out = p.derive_findings(ledger)
base = sys.argv[1]
open(base + '/pid-top.txt', 'w').write('\n'.join(out) + '\n')
open(base + '/pid-rec.txt', 'w').write('\n'.join(out['findings'][0]) + '\n')
open(base + '/pid-status.txt', 'w').write('\n'.join(sorted({f['status'] for f in out['findings']})) + '\n')
" "$WORK"
)
assert_list "pi derive_findings top-level keys equal pi-findings-top-fields" "$PAGE" pi-findings-top-fields "$WORK/pid-top.txt" ordered
assert_list "pi derive_findings record keys equal pi-findings-record-fields" "$PAGE" pi-findings-record-fields "$WORK/pid-rec.txt" ordered
assert_files_equal "pi derive_findings emits every page status (claimed and open)" "$WORK/pid-status.txt" <(page_list "$PAGE" pi-findings-statuses)

# --- negative self-checks: a drifted page must be reported -------------------
awk '
	$0 == "```list findings-record-fields" { inb = 1 }
	inb && $0 == "fix_oid" { next }
	inb && $0 == "```" { inb = 0 }
	{ print }
' "$PAGE" >"$WORK/drift-removed.md"
if check_list "$WORK/drift-removed.md" findings-record-fields "$WORK/f-rec.txt" ordered 2>/dev/null; then
	fail "self-check: a removed list entry must be reported as a mismatch"
else
	pass "self-check: a removed list entry is reported as a mismatch"
fi

awk '
	$0 == "```list conduct-persisted-statuses" { inb = 1 }
	inb && $0 == "```" { print "bogus_status"; inb = 0 }
	{ print }
' "$PAGE" >"$WORK/drift-added.md"
if check_list "$WORK/drift-added.md" conduct-persisted-statuses "$WORK/codex.PERSISTED_STATUSES" ordered 2>/dev/null; then
	fail "self-check: an extra list entry must be reported as a mismatch"
else
	pass "self-check: an extra list entry is reported as a mismatch"
fi

# Every way a writer can add a key: subscript, literal, setdefault, update
# with a literal, keywords, ** or dict(...), |=, and rebinding to a merge;
# plus merges the scan cannot read, which must be reported rather than skipped.
drifts=(
	'state["bogus_field"] = 1'
	'state["status"] = "bogus_status"'
	'ConductResult(status="bogus_result")'
	'normalized.setdefault("bogus_field", 1)'
	'state.update({"bogus_field": 1})'
	'state.update(bogus_field=1)'
	'state.update(**{"bogus_field": 1})'
	'state.update(dict(bogus_field=1))'
	'state.update({"status": "bogus_status"})'
	'state.update(status="bogus_status")'
	'state |= {"bogus_field": 1}'
	'state = {**state, "bogus_field": 1}'
	'state = dict(state, bogus_field=1)'
	'state = state | {"bogus_field": 1}'
	'state.update(other)'
	'state.update(**other)'
	'state |= other'
	'state.setdefault(other, 1)'
	'completed["bogus_entry_field"] = 1'
	'completed = {"index": 0, "bogus_entry_field": 1}'
	'entry = {"commit_sha": None, "bogus_entry_field": 1}'
	'completed.update({"bogus_entry_field": 1})'
	'completed.update(bogus_entry_field=1)'
	'completed.setdefault("bogus_entry_field", 1)'
	'completed |= {"bogus_entry_field": 1}'
)
for rt in claude codex; do
	case "$rt" in
	claude) src="$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" ;;
	codex) src="$ROOT_DIR/plugins/skein-codex/skills/conduct/conductor.py" ;;
	esac
	for drift in "${drifts[@]}"; do
		{
			cat "$src"
			printf '\n\ndef _drift(state, normalized, completed, other):\n    %s\n' "$drift"
		} >"$WORK/drift_conductor.py"
		if scan_writer "$WORK/drift_conductor.py" "$WORK/$rt" 2>/dev/null; then
			fail "self-check: $rt writer drift ($drift) must be reported"
		else
			pass "self-check: $rt writer drift ($drift) is reported"
		fi
	done
	for clean in 'state.update({"status": "running"})' 'state.update(status="running", blocker=None)' 'state = dict(state)' 'state |= {**{"blocker": None}}'; do
		{
			cat "$src"
			printf '\n\ndef _clean(state):\n    %s\n' "$clean"
		} >"$WORK/clean_conductor.py"
		if scan_writer "$WORK/clean_conductor.py" "$WORK/$rt"; then
			pass "self-check: $rt merge of exported fields ($clean) passes"
		else
			fail "self-check: $rt merge of exported fields ($clean) must pass"
		fi
	done
done

# A key added to the Codex initializer's returned dict must be reported.
codex_conductor="$ROOT_DIR/plugins/skein-codex/skills/conduct/conductor.py"
init_anchor='"state_author": "codex",'
if [[ "$(grep -cF "$init_anchor" "$codex_conductor")" == 1 ]]; then
	sed "s/$init_anchor/$init_anchor \"undocumented_field\": 1,/" "$codex_conductor" >"$WORK/drift_codex_init.py"
	if scan_writer "$WORK/drift_codex_init.py" "$WORK/codex" 2>/dev/null; then
		fail "self-check: a key added to the Codex _init_state dict must be reported"
	else
		pass "self-check: a key added to the Codex _init_state dict is reported"
	fi
else
	fail "self-check: Codex _init_state anchor ($init_anchor) not found exactly once"
fi

# A key added to a real phase-entry literal in either writer must be reported.
entry_anchor='"no_op": True,'
for rt in claude codex; do
	case "$rt" in
	claude) src="$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" ;;
	codex) src="$codex_conductor" ;;
	esac
	if [[ "$(grep -cF "$entry_anchor" "$src")" == 1 ]]; then
		sed "s/$entry_anchor/$entry_anchor \"undocumented_entry_field\": 1,/" "$src" >"$WORK/drift_entry_$rt.py"
		if scan_writer "$WORK/drift_entry_$rt.py" "$WORK/$rt" 2>/dev/null; then
			fail "self-check: a key added to the $rt no-op phase entry must be reported"
		else
			pass "self-check: a key added to the $rt no-op phase entry is reported"
		fi
	else
		fail "self-check: $rt no-op entry anchor ($entry_anchor) not found exactly once"
	fi
done

# An exported status the writer stops emitting must be reported: the sole
# `paused` assignment and the sole `aborted` return, in each writer.
for rt in claude codex; do
	case "$rt" in
	claude) src="$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" ;;
	codex) src="$codex_conductor" ;;
	esac
	for pair in 'state["status"] = "paused"|state["status"] = "running"' 'ConductResult(status="aborted"|ConductResult(status="blocked"'; do
		from="${pair%%|*}"
		to="${pair#*|}"
		if [[ "$(grep -cF "$from" "$src")" == 1 ]]; then
			python3 -I -c 'import sys; s = open(sys.argv[1]).read(); open(sys.argv[2], "w").write(s.replace(sys.argv[3], sys.argv[4]))' \
				"$src" "$WORK/drift_dropped_$rt.py" "$from" "$to"
			if scan_writer "$WORK/drift_dropped_$rt.py" "$WORK/$rt" 2>/dev/null; then
				fail "self-check: $rt writer no longer emitting ($from) must be reported"
			else
				pass "self-check: $rt writer no longer emitting ($from) is reported"
			fi
		else
			fail "self-check: $rt anchor ($from) not found exactly once"
		fi
	done
done

# An exported field whose only write is removed must be reported, in each
# writer; so must an unwritten list that names a written or unexported field.
for rt in claude codex; do
	case "$rt" in
	claude) src="$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" ;;
	codex) src="$codex_conductor" ;;
	esac
	from='state["last_updated"] = '
	if [[ "$(grep -cF "$from" "$src")" == 1 ]]; then
		python3 -I -c 'import sys; s = open(sys.argv[1]).read(); open(sys.argv[2], "w").write(s.replace(sys.argv[3], "_dropped = "))' \
			"$src" "$WORK/drift_unwritten_$rt.py" "$from"
		if scan_writer "$WORK/drift_unwritten_$rt.py" "$WORK/$rt" 2>/dev/null; then
			fail "self-check: $rt writer no longer writing last_updated must be reported"
		else
			pass "self-check: $rt writer no longer writing last_updated is reported"
		fi
	else
		fail "self-check: $rt last_updated write ($from) not found exactly once"
	fi
	for extra in status bogus_unexported_field; do
		printf '%s\n' "$extra" | cat "$WORK/$rt.UNWRITTEN" - >"$WORK/$rt.unwritten-$extra"
		if scan_writer "$src" "$WORK/$rt" "$ENTRY_LIST" "$WORK/$rt.unwritten-$extra" 2>/dev/null; then
			fail "self-check: $rt unwritten list naming $extra must be reported"
		else
			pass "self-check: $rt unwritten list naming $extra is reported"
		fi
	done
	# An exported field no code assigns (Claude's former `_internal`) must be
	# reported when the unwritten list does not name it.
	for name in STATE_FIELDS PERSISTED_STATUSES RESULT_ONLY_STATUSES; do
		cp "$WORK/$rt.$name" "$WORK/$rt-dead.$name"
	done
	printf '_internal\n' >>"$WORK/$rt-dead.STATE_FIELDS"
	cp "$WORK/$rt.UNWRITTEN" "$WORK/$rt-dead.UNWRITTEN"
	if scan_writer "$src" "$WORK/$rt-dead" "$ENTRY_LIST" "$WORK/$rt-dead.UNWRITTEN" 2>/dev/null; then
		fail "self-check: $rt export naming a field no code writes must be reported"
	else
		pass "self-check: $rt export naming a field no code writes is reported"
	fi
done

# A field the writers emit but the page list omits, or the reverse, must be
# reported.
grep -vx 'no_op' "$ENTRY_LIST" >"$WORK/entry-missing.txt" || true
printf 'bogus_documented_field\n' | cat "$ENTRY_LIST" - >"$WORK/entry-extra.txt"
for variant in missing extra; do
	case "$variant" in
	missing) what="a page entry list missing a written field" ;;
	extra) what="a page entry list naming an unwritten field" ;;
	esac
	if scan_writer "$ROOT_DIR/plugins/skein/skills/conduct/conductor.py" "$WORK/claude" "$WORK/entry-$variant.txt" 2>/dev/null; then
		fail "self-check: $what must be reported"
	else
		pass "self-check: $what is reported"
	fi
done

awk '
	$0 == "```list findings-statuses" { inb = 1 }
	inb && $0 == "regressed" { held = $0; next }
	inb && $0 == "fixed" { print; print held; next }
	inb && $0 == "```" { inb = 0 }
	{ print }
' "$PAGE" >"$WORK/drift-order.md"
if check_list "$WORK/drift-order.md" findings-statuses "$WORK/f-status.txt" ordered 2>/dev/null; then
	fail "self-check: a reordered ordered list must be reported as a mismatch"
else
	pass "self-check: a reordered ordered list is reported as a mismatch"
fi

if check_list "$PAGE" no-such-list-id "$WORK/f-status.txt" set 2>/dev/null; then
	fail "self-check: a missing list id must be reported"
else
	pass "self-check: a missing list id is reported"
fi

{
	cat "$PAGE"
	# shellcheck disable=SC2016 # literal backticks form the fence
	printf '\n```list findings-statuses\nopen\n```\n'
} >"$WORK/drift-dup.md"
if check_list "$WORK/drift-dup.md" findings-statuses "$WORK/f-status.txt" ordered 2>/dev/null; then
	fail "self-check: a duplicated list id must be reported"
else
	pass "self-check: a duplicated list id is reported"
fi

echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
