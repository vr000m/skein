#!/usr/bin/env bash
# test-findings-ledger.sh — Phase 1 acceptance for lib/findings-ledger.sh and
# the ledger schema_version reader rule (plan:
# docs/dev_plans/20261212-feature-ledger-state-schema.md, Phase 1).
#
# The per-finding file is derived and read-only: it is rebuilt from the
# convergence ledger plus the per-round files and never becomes a second
# source of truth. Every vector drives the real CLI against a temp checkout
# whose .gauntlet/ is copied from tests/gauntlet/fixtures/findings-ledger/
# (stored as `gauntlet/` because .gauntlet/ is gitignored).
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
FIXTURES="$ROOT_DIR/tests/gauntlet/fixtures/findings-ledger"
CLAUDE_LIB="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib"
CODEX_LIB="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib"

pass_count=0
fail_count=0
pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}
fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}
assert_eq() {
	if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}

TMP_DIRS=()
# shellcheck disable=SC2317,SC2329  # invoked indirectly via trap
cleanup() {
	local d
	for d in "${TMP_DIRS[@]:-}"; do
		[[ -n "$d" && -d "$d" ]] && rm -rf "$d"
	done
}
trap cleanup EXIT

# new_checkout FIXTURE — a git checkout holding .gauntlet/ copied from a fixture.
new_checkout() {
	local d
	d="$(mktemp -d)"
	d="$(cd "$d" && pwd -P)"
	TMP_DIRS+=("$d")
	git init -q "$d"
	cp -R "$FIXTURES/$1/gauntlet" "$d/.gauntlet"
	printf '%s\n' "$d"
}

SINK="$(mktemp)"
trap 'rm -f "$SINK"; cleanup' EXIT

# status_of FILE KEY-PREFIX
status_of() { jq -r --arg p "$2" '.findings[] | select(.key | startswith($p)) | .status' "$1"; }
field_of() { jq -c --arg p "$2" --arg f "$3" '.findings[] | select(.key | startswith($p)) | .[$f]' "$1"; }

# run_findings LIB ARGS... — sets OUT (stdout), ERR (stderr), RC.
run_findings() {
	local lib="$1"
	shift
	set +e
	OUT="$("$lib/findings-ledger.sh" "$@" 2>"$SINK")"
	RC=$?
	set -e
	ERR="$(cat "$SINK")"
}

# expect_error LABEL LIB LEDGER — non-zero exit, empty stdout, prior file intact.
expect_error() {
	local label="$1" lib="$2" ledger="$3" out="${3%.json}.findings.json" before after
	before="$(shasum -a 256 "$out" 2>/dev/null || echo none)"
	run_findings "$lib" --ledger "$ledger"
	after="$(shasum -a 256 "$out" 2>/dev/null || echo none)"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "$label: non-zero exit with empty stdout"; else fail "$label: expected non-zero exit and empty stdout (rc=$RC out='$OUT')"; fi
	assert_eq "$after" "$before" "$label: prior findings file untouched"
}

# --- mirror parity -----------------------------------------------------------
if cmp -s "$CLAUDE_LIB/findings-ledger.sh" "$CODEX_LIB/findings-ledger.sh"; then
	pass "findings-ledger.sh is byte-identical across the Claude and Codex mirrors"
else
	fail "findings-ledger.sh differs between the Claude and Codex mirrors"
fi

run_suite() {
	local lib="$2" p="$1: "
	local cl="$lib/convergence-ledger.sh"
	local T L F rc

	# --- usage and --schema ----------------------------------------------
	run_findings "$lib" --schema
	assert_eq "$RC" "0" "${p}--schema exits 0"
	assert_eq "$(jq -c 'keys' <<<"$OUT")" '["fields","finding_fields","schema_version","statuses"]' "${p}--schema prints the four documented keys"
	assert_eq "$(jq -c '.statuses' <<<"$OUT")" '["regressed","fixed","deferred","claimed","open"]' "${p}--schema statuses are in precedence order"
	assert_eq "$(jq -c '.finding_fields' <<<"$OUT")" '["id","key","status","file","line","category","summary","round_found","round_claimed","round_fixed","found_at_oid","fix_oid","root_cause_key"]' "${p}--schema lists the record fields"
	run_findings "$lib" --bogus
	assert_eq "$RC" "2" "${p}unknown flag exits 2"
	run_findings "$lib"
	assert_eq "$RC" "2" "${p}missing --ledger exits 2"
	OUTSIDE="$(mktemp -d)"
	run_findings "$lib" --ledger "$OUTSIDE/ledger.json"
	rm -rf "$OUTSIDE"
	assert_eq "$RC" "2" "${p}a ledger outside a .gauntlet directory exits 2"
	assert_eq "$OUT" "" "${p}usage errors keep stdout empty"

	# --- main fixture: every status, oids, ids ----------------------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}default mode exits 0"
	assert_eq "$OUT" "" "${p}default mode prints nothing to stdout"
	if [[ -f "$F" ]]; then pass "${p}writes <stem>.findings.json beside the ledger"; else fail "${p}findings file not written"; fi
	assert_eq "$(jq -r '.schema_version' "$F")" "1" "${p}findings file carries schema_version 1"
	assert_eq "$(jq -r '.tracking' "$F")" "true" "${p}key-tracking ledger records tracking: true"
	assert_eq "$(jq -r '.skipped_rounds' "$F")" "0" "${p}no skipped rounds on a complete run"

	assert_eq "$(status_of "$F" a1a1a1)" "fixed" "${p}claimed then absent on a later full pass is fixed"
	assert_eq "$(status_of "$F" b2b2b2)" "regressed" "${p}a fixed key present in the last round is regressed, never fixed"
	assert_eq "$(status_of "$F" c3c3c3)" "open" "${p}a claimed finding that reappeared prints open"
	assert_eq "$(status_of "$F" d4d4d4)" "claimed" "${p}a pending claim prints claimed"
	assert_eq "$(status_of "$F" 1818181)" "claimed" "${p}a claim still pending after a confirm pass prints claimed"
	assert_eq "$(status_of "$F" 292929)" "claimed" "${p}an applier-owned claim (claimed-keys.txt only, empty fixer-report) prints claimed"
	assert_eq "$(status_of "$F" f6f6f6)" "deferred" "${p}a key in the last round's quarantine.jsonl prints deferred"
	assert_eq "$(status_of "$F" 070707)" "deferred" "${p}a key in open-guardrail8.jsonl prints deferred"
	assert_eq "$(status_of "$F" e5e5e5)" "open" "${p}an untouched finding prints open"

	assert_eq "$(field_of "$F" d4d4d4 round_claimed)" "3" "${p}a finding claimed twice reports the latest round_claimed"
	assert_eq "$(field_of "$F" c3c3c3 round_claimed)" "1" "${p}round_claimed survives a claim that was dropped on reappearance"
	assert_eq "$(field_of "$F" a1a1a1 round_found)" "1" "${p}round_found is the first round showing the key"
	assert_eq "$(field_of "$F" 292929 round_found)" "3" "${p}a key first shown in a later round reports that round"
	assert_eq "$(field_of "$F" a1a1a1 round_fixed)" "2" "${p}round_fixed is the round whose full pass promoted the key"
	assert_eq "$(field_of "$F" b2b2b2 round_fixed)" "2" "${p}a regressed key keeps the round it was promoted in"
	assert_eq "$(field_of "$F" e5e5e5 round_fixed)" "null" "${p}round_fixed is null for a never-promoted key"

	# round_fixed replay must equal fixed_keys (the ledger's own promotion rule).
	assert_eq "$(jq -c '[.findings[] | select(.round_fixed != null) | .key] | sort' "$F")" \
		"$(jq -c '.fixed_keys | sort' "$L")" "${p}round_fixed replay equals fixed_keys on the main fixture"

	assert_eq "$(field_of "$F" a1a1a1 found_at_oid)" '"1111111111111111111111111111111111111111"' "${p}found_at_oid is the start_oid of the round that first found the key"
	assert_eq "$(field_of "$F" a1a1a1 fix_oid)" '"2222222222222222222222222222222222222222"' "${p}fix_oid is end_oid of the latest claiming round"
	assert_eq "$(field_of "$F" 1818181 fix_oid)" '"3333333333333333333333333333333333333333"' "${p}a pending claim carries fix_oid from its claiming round"
	assert_eq "$(field_of "$F" 292929 fix_oid)" "null" "${p}fix_oid is null when the claiming round's end_oid equals start_oid"
	assert_eq "$(field_of "$F" e5e5e5 fix_oid)" "null" "${p}fix_oid is null for an unclaimed finding"
	assert_eq "$(field_of "$F" c3c3c3 fix_oid)" "null" "${p}fix_oid is null once a claim reappears as open"
	assert_eq "$(field_of "$F" a1a1a1 root_cause_key)" "null" "${p}root_cause_key is present and null"

	assert_eq "$(field_of "$F" a1a1a1 id)" '"F-a1a1a1"' "${p}display id is F- plus the first 6 hex of the key"
	assert_eq "$(field_of "$F" abcdef01 id)" '"F-abcdef01"' "${p}two keys sharing a 6-hex prefix get 8-hex ids (first)"
	assert_eq "$(field_of "$F" abcdef02 id)" '"F-abcdef02"' "${p}two keys sharing a 6-hex prefix get 8-hex ids (second)"
	assert_eq "$(jq -r '[.findings[].id] | unique | length' "$F")" "$(jq -r '.findings | length' "$F")" "${p}ids are unique within a run"
	assert_eq "$(field_of "$F" a1a1a1 file)" '"src/alpha.sh"' "${p}display fields come from the first round showing the key"
	assert_eq "$(field_of "$F" a1a1a1 line)" "10" "${p}line is carried through"
	assert_eq "$(field_of "$F" a1a1a1 category)" '"logic"' "${p}category is carried through"
	assert_eq "$(jq -r '.findings | length' "$F")" "11" "${p}one record per distinct key"

	# Read-only: neither the ledger nor any round file is rewritten.
	local before after
	before="$(cd "$T/.gauntlet" && find . -type f ! -name '*.findings.json' -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)"
	run_findings "$lib" --ledger "$L"
	after="$(cd "$T/.gauntlet" && find . -type f ! -name '*.findings.json' -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)"
	assert_eq "$after" "$before" "${p}the derivation never writes the ledger or any round file"

	# Rebuild from scratch is byte-equal.
	local first
	first="$(cat "$F")"
	rm -f "$F"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(cat "$F")" "$first" "${p}rebuild from scratch is byte-equal to the persisted file"
	if ls "$T/.gauntlet"/.findings.* >/dev/null 2>&1; then fail "${p}temp file left behind after a successful write"; else pass "${p}no temp file left behind after a successful write"; fi

	# --- the regression terminal prints regressed ---------------------------
	set +e
	"$cl" --last-decision --ledger "$L" >"$SINK" 2>&1
	set -e
	assert_eq "$(cat "$SINK")" "regression" "${p}main fixture is a regression-terminal ledger"
	assert_eq "$(status_of "$F" b2b2b2)" "regressed" "${p}the regression terminal prints regressed, never fixed"

	# --- --table golden ----------------------------------------------------
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$RC" "0" "${p}--table exits 0"
	assert_eq "$OUT" "$(cat "$FIXTURES/main/expected.table.md")" "${p}--table golden output for a normal run"
	assert_eq "$(jq -S . "$F")" "$(jq -S . "$FIXTURES/main/expected.findings.json")" "${p}findings.json golden for the main fixture"

	# --table reads the persisted file only: missing file is an error.
	rm -f "$F"
	run_findings "$lib" --table --ledger "$L"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "${p}--table with no persisted file exits non-zero with empty stdout"; else fail "${p}--table with no persisted file (rc=$RC out='$OUT')"; fi
	run_findings "$lib" --ledger "$L"

	# --- legacy quarantine: no quarantine.jsonl --------------------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	rm -f "$T/.gauntlet/ledger/round-3/quarantine.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(status_of "$F" f6f6f6)" "open" "${p}an older run with no quarantine.jsonl prints open"
	assert_eq "$(status_of "$F" 070707)" "deferred" "${p}open-guardrail8.jsonl still defers without quarantine.jsonl"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$OUT" "$(cat "$FIXTURES/main/expected.legacy-quarantine.table.md")" "${p}--table golden output for a legacy-quarantine run"

	# --- no key tracking ---------------------------------------------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	jq 'del(.fixed_keys, .pending_claims) | .rounds |= map(del(.present_keys, .claimed_keys))' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a ledger without key-tracking still derives"
	assert_eq "$(jq -r '.tracking' "$F")" "false" "${p}a ledger without key-tracking writes tracking: false"
	assert_eq "$(jq -r '[.findings[].status] | unique | sort | join(",")' "$F")" "deferred,open" "${p}untracked statuses are limited to open and deferred"
	assert_eq "$(status_of "$F" a1a1a1)" "open" "${p}an untracked ledger never prints fixed"
	assert_eq "$(status_of "$F" f6f6f6)" "deferred" "${p}an untracked ledger still prints deferred from quarantine.jsonl"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$OUT" "$(cat "$FIXTURES/main/expected.untracked.table.md")" "${p}--table golden output for a tracking: false run"

	# --- round-file degradation -------------------------------------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	rm -f "$T/.gauntlet/ledger/round-3/fixer-report.json"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a clean round with no fixer-report.json derives"
	assert_eq "$(jq -S . "$F")" "$(jq -S . "$FIXTURES/main/expected.findings.json")" "${p}a missing fixer-report.json changes nothing (status comes from the ledger)"

	rm -f "$T/.gauntlet/ledger/round-1/reconciled.json"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a legacy round with no reconciled.json derives"
	assert_eq "$(jq -r '.skipped_rounds' "$F")" "1" "${p}a legacy round with no reconciled.json counts in skipped_rounds"
	assert_eq "$(field_of "$F" a1a1a1 file)" "null" "${p}display fields from a skipped round are null"
	assert_eq "$(status_of "$F" a1a1a1)" "fixed" "${p}a skipped round never changes status"

	rm -f "$T/.gauntlet/ledger/round-2/present-findings.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(jq -r '.skipped_rounds' "$F")" "2" "${p}a round with no present-findings.jsonl counts in skipped_rounds"

	rm -rf "$T/.gauntlet/ledger"
	mkdir -p "$T/.gauntlet/ledger"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a deleted round directory degrades rather than errors"
	assert_eq "$(status_of "$F" b2b2b2)" "regressed" "${p}a deleted round directory never changes status"
	assert_eq "$(field_of "$F" b2b2b2 round_fixed)" "2" "${p}round_fixed comes from the ledger alone"
	assert_eq "$(field_of "$F" b2b2b2 found_at_oid)" "null" "${p}absent oids.json nulls the oids"
	assert_eq "$(status_of "$F" f6f6f6)" "open" "${p}a deleted round directory loses only the quarantine record"

	# --- malformed inputs: exit non-zero, empty stdout, prior file intact ---
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	run_findings "$lib" --ledger "$L"
	local R="$T/.gauntlet/ledger"
	cp "$R/round-1/oids.json" "$SINK.keep"
	printf '{"start_oid":' >"$R/round-1/oids.json"
	expect_error "${p}malformed oids.json" "$lib" "$L"
	cp "$SINK.keep" "$R/round-1/oids.json"
	printf '{not json' >"$R/round-2/reconciled.json"
	expect_error "${p}malformed reconciled.json" "$lib" "$L"
	echo '{}' >"$R/round-2/reconciled.json"
	printf '{not json\n' >"$R/round-3/fixer-report.json"
	expect_error "${p}malformed fixer-report.json" "$lib" "$L"
	echo '{"claimed":[]}' >"$R/round-3/fixer-report.json"
	printf '{"key":"k","file":"f"}\n{broken\n' >"$R/round-3/quarantine.jsonl"
	expect_error "${p}malformed quarantine.jsonl" "$lib" "$L"
	printf '{"file":"f","summary":"no key"}\n' >"$R/round-3/quarantine.jsonl"
	expect_error "${p}keyless quarantine.jsonl row" "$lib" "$L"
	printf '{"key":"k1","file":"f"}\n' >"$R/round-3/quarantine.jsonl"
	printf '{broken\n' >"$R/round-1/present-findings.jsonl"
	expect_error "${p}malformed present-findings.jsonl" "$lib" "$L"
	printf '{broken\n' >"$R/open-guardrail8.jsonl"
	expect_error "${p}malformed open-guardrail8.jsonl" "$lib" "$L"
	printf '{not a ledger' >"$L"
	expect_error "${p}malformed ledger" "$lib" "$L"
	rm -f "$SINK.keep"

	# A failed run on a fresh checkout creates no findings file at all.
	T="$(new_checkout main)"
	printf '{broken\n' >"$T/.gauntlet/ledger/round-1/present-findings.jsonl"
	run_findings "$lib" --ledger "$T/.gauntlet/ledger.json"
	if [[ ! -e "$T/.gauntlet/ledger.findings.json" ]]; then pass "${p}an error never creates a partial findings file"; else fail "${p}an error created a findings file"; fi
	run_findings "$lib" --table --ledger "$T/.gauntlet/ledger.json"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "${p}--table never prints a partial table after an error"; else fail "${p}--table printed output after an error"; fi

	# --- symlinked output path is refused ---------------------------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	printf 'victim\n' >"$T/victim.txt"
	ln -s "$T/victim.txt" "$T/.gauntlet/ledger.findings.json"
	run_findings "$lib" --ledger "$L"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "${p}a symlinked findings output path is refused"; else fail "${p}symlinked output was not refused (rc=$RC)"; fi
	assert_eq "$(cat "$T/victim.txt")" "victim" "${p}the symlink target is never written through"
	rm -f "$T/.gauntlet/ledger.findings.json"
	mv "$T/.gauntlet/ledger" "$T/real-run"
	ln -s "$T/real-run" "$T/.gauntlet/ledger"
	run_findings "$lib" --ledger "$L"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "${p}a symlinked run directory is refused"; else fail "${p}symlinked run directory was not refused (rc=$RC)"; fi

	# --- ledger schema_version reader rule (findings-ledger.sh) ---------------
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	jq 'del(.schema_version)' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}an absent schema_version reads as 1 without error"
	assert_eq "$ERR" "" "${p}an absent schema_version does not warn"
	assert_eq "$(jq 'has("schema_version")' "$L")" "false" "${p}a findings read never stamps the ledger"
	assert_eq "$(jq -c 'del(.schema_version)' "$FIXTURES/main/gauntlet/ledger.json")" "$(jq -c . "$L")" "${p}a findings read leaves the ledger byte-for-byte in shape"
	local bad
	for bad in '"two"' '1.5' 'null' '[]' 'true'; do
		jq --argjson v "$bad" '.schema_version = $v' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
		rm -f "$F"
		run_findings "$lib" --ledger "$L"
		if [[ "$RC" -ne 0 && -z "$OUT" && ! -e "$F" ]]; then pass "${p}schema_version $bad is an error"; else fail "${p}schema_version $bad was accepted (rc=$RC)"; fi
	done
	jq '.schema_version = 99' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a future schema_version still reads known fields"
	assert_eq "$(printf '%s\n' "$ERR" | grep -c 'warning')" "1" "${p}a future schema_version warns exactly once on stderr"
	assert_eq "$(status_of "$F" a1a1a1)" "fixed" "${p}a future schema_version derives the same statuses"
	jq '.schema_version = 2' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$ERR" "" "${p}the known maximum does not warn"

	# --- convergence-ledger.sh stamping and reader rule ------------------------
	T="$(mktemp -d)"
	T="$(cd "$T" && pwd -P)"
	TMP_DIRS+=("$T")
	git init -q "$T"
	mkdir -p "$T/.gauntlet"
	L="$T/.gauntlet/stamp.json"
	"$cl" --init --ledger "$L" --target "branch:stamp" >/dev/null
	assert_eq "$(jq -r '.schema_version' "$L")" "2" "${p}--init stamps schema_version 2"
	assert_eq "$(jq -c 'has("fixed_keys") or has("pending_claims")' "$L")" "false" "${p}--init stays free of fixed_keys and pending_claims"
	"$cl" --init --force --ledger "$L" --target "branch:stamp" >/dev/null
	assert_eq "$(jq -r '.schema_version' "$L")" "2" "${p}--init --force re-stamps schema_version 2"
	rm -f "$L"
	"$cl" --ledger "$L" --target "branch:stamp2" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
	assert_eq "$(jq -r '.schema_version' "$L")" "2" "${p}the first append stamps schema_version 2"
	"$cl" --ledger "$L" --target "branch:stamp2" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
	assert_eq "$(jq -r '.schema_version' "$L")" "2" "${p}a later append keeps schema_version 2"

	local U="$T/.gauntlet/old.json"
	printf '{"target":"branch:old","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":3,"structural_tally":0,"local_tally":3,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0}]}\n' >"$U"
	assert_eq "$("$cl" --last-decision --ledger "$U" --target "branch:old" 2>"$SINK")" "confirm" "${p}an unstamped ledger resumes (--last-decision)"
	assert_eq "$(cat "$SINK")" "" "${p}an unstamped ledger reads silently as version 1"
	assert_eq "$(jq 'has("schema_version")' "$U")" "false" "${p}--last-decision never stamps an unstamped ledger"
	"$cl" --ledger "$U" --target "branch:old" --count 2 --structural 0 --local 2 --pass-type confirm --quarantine 0 >/dev/null
	assert_eq "$(jq 'has("schema_version")' "$U")" "false" "${p}an append onto an unstamped ledger leaves it unstamped"
	assert_eq "$(jq -r '.rounds | length' "$U")" "2" "${p}the unstamped ledger's append still records the round"
	run_findings "$lib" --ledger "$U"
	assert_eq "$RC" "0" "${p}a 0.16.1-style ledger with no findings file and no round files builds one"
	assert_eq "$(jq -r '.findings | length' "${U%.json}.findings.json")" "0" "${p}an untracked old ledger with no round files has no findings"
	assert_eq "$(jq -r '.tracking' "${U%.json}.findings.json")" "false" "${p}an old ledger reports tracking: false"
	assert_eq "$(jq -r '.skipped_rounds' "${U%.json}.findings.json")" "2" "${p}an old ledger counts every round as skipped"

	for bad in '"two"' '1.5' 'null'; do
		jq --argjson v "$bad" '.schema_version = $v' "$U" >"$U.tmp" && mv "$U.tmp" "$U"
		set +e
		"$cl" --ledger "$U" --target "branch:old" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >"$SINK" 2>&1
		rc=$?
		set -e
		assert_eq "$rc" "2" "${p}convergence-ledger: schema_version $bad errors on append"
		set +e
		"$cl" --last-decision --ledger "$U" --target "branch:old" >"$SINK" 2>&1
		rc=$?
		set -e
		assert_eq "$rc" "2" "${p}convergence-ledger: schema_version $bad errors on --last-decision"
	done
	jq '.schema_version = 99' "$U" >"$U.tmp" && mv "$U.tmp" "$U"
	set +e
	"$cl" --ledger "$U" --target "branch:old" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >"$SINK.out" 2>"$SINK"
	rc=$?
	set -e
	assert_eq "$rc" "0" "${p}convergence-ledger: a future schema_version reads known fields"
	assert_eq "$(grep -c 'warning' "$SINK")" "1" "${p}convergence-ledger: a future schema_version warns exactly once per call"
	assert_eq "$(jq -r '.schema_version' "$U")" "99" "${p}convergence-ledger: an append never rewrites a future schema_version"
	rm -f "$SINK.out"

	# --- cleanup contracts (--prepare-round, --init --force) -------------------
	T="$(mktemp -d)"
	T="$(cd "$T" && pwd -P)"
	TMP_DIRS+=("$T")
	git init -q "$T"
	mkdir -p "$T/.gauntlet"
	L="$T/.gauntlet/ledger-run.json"
	local S="$T/.gauntlet/ledger-run"
	"$cl" --init --ledger "$L" --target "branch:run" >/dev/null
	"$cl" --ledger "$L" --target "branch:run" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
	mkdir -p "$S/round-2"
	local f
	for f in oids.json quarantine.jsonl present-findings.jsonl; do printf '{"key":"k"}\n' >"$S/round-2/$f"; done
	set +e
	(cd "$T" && "$cl" --prepare-round 2 --ledger "$L") >"$SINK" 2>&1
	rc=$?
	set -e
	assert_eq "$rc" "0" "${p}--prepare-round accepts a round-N holding the three new files"
	assert_eq "$(find "$S/round-2" -mindepth 1 | wc -l | tr -d ' ')" "0" "${p}--prepare-round clears oids.json, quarantine.jsonl and present-findings.jsonl"

	mkdir -p "$S/round-1"
	for f in oids.json quarantine.jsonl present-findings.jsonl; do printf '{"key":"k"}\n' >"$S/round-1/$f"; done
	printf '{"findings":[]}\n' >"${L%.json}.findings.json"
	printf '<html></html>\n' >"${L%.json}.report.html"
	(cd "$T" && "$cl" --init --force --ledger "$L" --target "branch:run") >"$SINK" 2>&1
	if [[ ! -e "${L%.json}.findings.json" ]]; then pass "${p}--init --force removes <stem>.findings.json"; else fail "${p}--init --force left <stem>.findings.json"; fi
	if [[ ! -e "${L%.json}.report.html" ]]; then pass "${p}--init --force still removes the report"; else fail "${p}--init --force left the report"; fi
	for f in oids.json quarantine.jsonl present-findings.jsonl; do
		if [[ ! -e "$S/round-1/$f" ]]; then pass "${p}--init --force removes round-1/$f"; else fail "${p}--init --force left round-1/$f"; fi
	done

	# A symlinked findings sibling is left in place and the target survives.
	printf 'victim\n' >"$T/victim2.txt"
	ln -s "$T/victim2.txt" "${L%.json}.findings.json"
	(cd "$T" && "$cl" --init --force --ledger "$L" --target "branch:run") >"$SINK" 2>&1 || true
	assert_eq "$(cat "$T/victim2.txt")" "victim" "${p}a symlinked <stem>.findings.json never deletes its target"

	# --- real promotion rule: findings replay equals fixed_keys --------------
	T="$(mktemp -d)"
	T="$(cd "$T" && pwd -P)"
	TMP_DIRS+=("$T")
	git init -q "$T"
	mkdir -p "$T/.gauntlet"
	L="$T/.gauntlet/cli.json"
	S="$T/.gauntlet/cli"
	local ka=aaaaaa11111111111111111111111111111111aa kb=bbbbbb22222222222222222222222222222222bb kc=cccccc33333333333333333333333333333333cc
	"$cl" --init --ledger "$L" --target "branch:cli" >/dev/null
	mkdir -p "$S/round-1" "$S/round-2"
	printf '%s\n%s\n%s\n' "$ka" "$kb" "$kc" >"$S/round-1/present-keys.txt"
	printf '%s\n' "$ka" "$kb" >"$S/round-1/claimed-keys.txt"
	printf '%s\n' "$kb" "$kc" >"$S/round-2/present-keys.txt"
	: >"$S/round-2/claimed-keys.txt"
	"$cl" --ledger "$L" --target "branch:cli" --count 3 --structural 0 --local 3 --pass-type full --quarantine 0 \
		--present-keys "$S/round-1/present-keys.txt" --claimed-keys "$S/round-1/claimed-keys.txt" >/dev/null
	"$cl" --ledger "$L" --target "branch:cli" --count 2 --structural 0 --local 2 --pass-type full --quarantine 0 \
		--present-keys "$S/round-2/present-keys.txt" --claimed-keys "$S/round-2/claimed-keys.txt" >/dev/null
	for n in 1 2; do
		echo '{}' >"$S/round-$n/reconciled.json"
		jq -cn --arg k "$ka" '{key:$k,file:"a.sh",line:1,category:"logic",summary:"a"}' >"$S/round-$n/present-findings.jsonl"
	done
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a ledger built by the real CLI derives"
	F="${L%.json}.findings.json"
	assert_eq "$(jq -c '[.findings[] | select(.round_fixed != null) | .key] | sort' "$F")" "$(jq -c '.fixed_keys | sort' "$L")" "${p}round_fixed replay equals fixed_keys on a CLI-built ledger"
	assert_eq "$(status_of "$F" aaaaaa)" "fixed" "${p}CLI-built: a claimed key absent on the next full pass is fixed"
	assert_eq "$(status_of "$F" bbbbbb)" "open" "${p}CLI-built: a claimed key still present on the next full pass is open"
	assert_eq "$(field_of "$F" aaaaaa round_fixed)" "2" "${p}CLI-built: round_fixed names the promoting round"
}

run_suite claude "$CLAUDE_LIB"
run_suite codex "$CODEX_LIB"

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
