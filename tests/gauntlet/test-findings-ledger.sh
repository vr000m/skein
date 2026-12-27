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

# The checkout helpers run inside command substitutions, where a TMP_DIRS
# append is lost with the subshell, so they create under one parent that the
# main shell registered.
CHECKOUT_ROOT="$(mktemp -d)"
TMP_DIRS+=("$CHECKOUT_ROOT")
CHECKOUT_ROOT="$(cd "$CHECKOUT_ROOT" && pwd -P)"

# new_checkout FIXTURE — a git checkout holding .gauntlet/ copied from a fixture.
new_checkout() {
	local d
	d="$(mktemp -d "$CHECKOUT_ROOT/checkout.XXXXXX")"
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

# --- the schema page states the Guardrail 8 copy handling the matrix in
# guardrail8_snapshot_space pins, cell for cell -----------------------------
SCHEMA_DOC="$ROOT_DIR/docs/state-schema.md"
# shellcheck disable=SC2016  # the backticks are Markdown, not expansions
for sentence in \
	'The reader checks `round-N` with `gauntlet_state_path_writable`, expecting a directory, the check `--prepare-round` applies.' \
	'When `round-N` is absent, or is an untracked directory, it reads the copy if one exists; a copy that is a symlink, is not a regular file, cannot be read or holds a malformed row fails the whole read.' \
	'A `round-N` path the symlink guard refuses (a symlink at it or at an ancestor inside the checkout, or a `..` component) fails the whole read.' \
	'Anything other than a directory at `round-N` is ignored silently.' \
	'A `round-N` that Git tracks, or whose tracked state Git cannot determine, is ignored with a warning on stderr.'; do
	if grep -qF -- "$sentence" "$SCHEMA_DOC"; then
		pass "state-schema.md deferred row: ${sentence:0:60}..."
	else
		fail "state-schema.md deferred row lacks: $sentence"
	fi
done
if grep -qF 'and otherwise warns and ignores it' "$SCHEMA_DOC"; then
	fail "state-schema.md still says every unusable Guardrail 8 copy directory is warned about and ignored"
else
	pass "state-schema.md no longer says every unusable Guardrail 8 copy directory is warned about and ignored"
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
	printf '{"key":"k","file":"f"}\n{broken\n' >"$R/round-3/quarantine.jsonl"
	expect_error "${p}malformed quarantine.jsonl" "$lib" "$L"
	printf '{"file":"f","summary":"no key"}\n' >"$R/round-3/quarantine.jsonl"
	expect_error "${p}keyless quarantine.jsonl row" "$lib" "$L"
	printf '\n{"key":"k1","file":"f"}\n\n \t\n' >"$R/round-3/quarantine.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}blank lines in a keyed JSONL file carry no row"
	assert_eq "$(status_of "$T/.gauntlet/ledger.findings.json" k1)" "deferred" "${p}the row beside blank lines still counts"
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
	# Each script owns a LEDGER_SCHEMA_VERSION constant; this pins them equal
	# through behaviour. The writer's stamp must be the reader's maximum, so a
	# bump on one side alone either warns on a known ledger or stays silent
	# on a newer one.
	local stamped
	stamped="$(jq -r '.schema_version' "$L")"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC|$ERR" "0|" "${p}findings-ledger reads the version convergence-ledger stamps without a warning"
	jq --argjson v "$((stamped + 1))" '.schema_version = $v' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	if [[ "$RC" -eq 0 && "$ERR" == *"schema_version $((stamped + 1)) exceeds supported version $stamped;"* ]]; then
		pass "${p}findings-ledger warns on the first version above the one convergence-ledger stamps"
	else
		fail "${p}findings-ledger and convergence-ledger disagree on the supported schema_version (rc=$RC err='$ERR')"
	fi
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
	assert_eq "$(find "$S/round-2" -mindepth 1 ! -name open-guardrail8.base.jsonl | wc -l | tr -d ' ')" "0" "${p}--prepare-round clears oids.json, quarantine.jsonl and present-findings.jsonl"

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

	deferred_space "$lib" "$p"
	replay_space "$lib" "$p"
	legacy_omitted_round "$lib" "$p"
	display_ids "$lib" "$p"
	tracked_outputs "$lib" "$p"
	ledger_namespace_space "$lib" "$p"
	table_bidi_space "$lib" "$p"
	cdpath_invocations "$lib" "$p"
	fixer_report_space "$lib" "$p"
	table_footnote_space "$lib" "$p"
	display_fallback "$lib" "$p"
	display_type_space "$lib" "$p"
	guardrail8_rerun_space "$lib" "$p"
	guardrail8_snapshot_space "$lib" "$p"
	legacy_stamp_space "$lib" "$p"
	guardrail8_temp_race "$lib" "$p"
	reader_agreement_space "$lib" "$p"
	root_cause_space "$lib" "$p"
	table_stop_space "$lib" "$p"
}

# table_stop_space LIB PREFIX — --table adds one line per recorded stop, with
# label and mechanism rendered as data.
table_stop_space() {
	local lib="$1" p="$2" T L S plain line
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	S="${L%.json}/root-cause-stop.json"
	run_findings "$lib" --ledger "$L"
	run_findings "$lib" --table --ledger "$L"
	plain="$OUT"
	jq -n '{v: 1, stops: [
		{key: ("1" * 64), status: "waived", stop_round: 2, triage_round: 2,
		 cluster: {label: "ordering", mechanism: "teardown order", rounds: [1, 2]}},
		{key: ("2" * 64), status: "escalated", stop_round: 3,
		 cluster: {label: "a|b</untrusted-content", mechanism: "x\ny | <img> `c` [l](u) $(touch PWNED)", rounds: [2, 3]}}]}' >"$S"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$RC:$(grep -c '^- Root-cause stop ' <<<"$OUT")" "0:2" "${p}--table adds one line per stop entry"
	assert_eq "$(grep -v '^- Root-cause stop ' <<<"$OUT")" "$plain" "${p}--table otherwise keeps its output"
	assert_eq "$(grep '^- Root-cause stop 11111111 ' <<<"$OUT")" \
		"- Root-cause stop 11111111 (waived), rounds 1, 2: ordering: teardown order" "${p}--table stop line"
	line="$(grep '^- Root-cause stop 22222222 ' <<<"$OUT")"
	# shellcheck disable=SC2016  # literal shell text the line must keep
	if [[ "$line" == *"(escalated), rounds 2, 3:"* && "$line" != *'<'* && "$line" != *'|'* && "$line" != *'`'* &&
		"$line" != *'['* && "$line" == *'$(touch PWNED)'* ]]; then
		pass "${p}--table renders hostile stop text as data on one line"
	else
		fail "${p}--table hostile stop line: $line"
	fi

	# An unusable stop record costs only the stop lines, never the table.
	local cell
	for cell in malformed future-version symlink non-string-label non-array-rounds; do
		rm -f -- "$S"
		case "$cell" in
		malformed) printf '{"v":1,"stops":[\n' >"$S" ;;
		future-version) printf '{"v":2,"stops":[]}\n' >"$S" ;;
		symlink)
			printf '{"v":1,"stops":[]}\n' >"$T/outside-stop.json"
			ln -s "$T/outside-stop.json" "$S"
			;;
		non-string-label)
			jq -n '{v: 1, stops: [{key: ("1" * 64), status: "waived", stop_round: 2,
				cluster: {label: 3, mechanism: "m", rounds: [1, 2]}}]}' >"$S"
			;;
		non-array-rounds)
			jq -n '{v: 1, stops: [{key: ("1" * 64), status: "waived", stop_round: 2,
				cluster: {label: "other", mechanism: "m", rounds: "1, 2"}}]}' >"$S"
			;;
		esac
		run_findings "$lib" --table --ledger "$L"
		if [[ "$RC" -eq 0 && "$OUT" == "$plain" && "$ERR" == *"skipping unusable root-cause stop history"* ]]; then
			pass "${p}--table warns and keeps the table for a $cell stop record"
		else
			fail "${p}--table with a $cell stop record (rc=$RC err='$ERR')"
		fi
	done
	rm -f -- "$S"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$RC:$OUT:$ERR" "0:$plain:" "${p}--table with no stop record prints the plain table and no warning"
}

# rc_row FINDING-KEY ROOT-CAUSE-KEY ROUND — one root-causes.jsonl row.
rc_row() {
	jq -cn --arg f "$1" --arg k "$2" --argjson round "$3" \
		'{v: 1, finding_key: $f, file: "src/x.sh", root_cause_key: $k, label: "other", mechanism: "mechanism", text: "text", round: $round}'
}

# filled_keys FILE — {finding key prefix: root_cause_key} for the non-null ones.
filled_keys() {
	jq -cS '[.findings[] | select(.root_cause_key != null) | {key: .key[0:6], value: .root_cause_key}] | from_entries' "$1"
}

# root_cause_space LIB PREFIX — root_cause_key comes from the root-causes.jsonl
# of the round_claimed round and from nothing else. Claims in the main fixture:
# round 1 a1 b2 c3 d4, round 2 18, round 3 d4 29.
root_cause_space() {
	local lib="$1" p="$2" T L F R ka kb k18 kold knew kother
	ka="$(printf 'a%.0s' {1..64})"
	kb="$(printf 'b%.0s' {1..64})"
	k18="$(printf '1%.0s' {1..64})"
	kold="$(printf '2%.0s' {1..64})"
	knew="$(printf '3%.0s' {1..64})"
	kother="$(printf '4%.0s' {1..64})"
	local a1=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
	local b2=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
	local c3=c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3
	local d4=d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4
	local e5=e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5
	local k1818=1818181818181818181818181818181818181818

	# --- no root-cause files: byte-identical to the pre-root-cause output ---
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	R="$T/.gauntlet/ledger"
	run_findings "$lib" --ledger "$L"
	if cmp -s "$F" "$FIXTURES/main/expected.findings.raw.json"; then
		pass "${p}a ledger without root-cause files derives byte-identically"
	else
		fail "${p}a ledger without root-cause files no longer derives byte-identically"
	fi
	assert_eq "$ERR" "" "${p}a missing root-causes.jsonl is not an error or a warning"

	# A root_cause the fixer reported counts only once it is in a round file.
	jq -n --arg k "$a1" --arg rc "$ka" \
		'{claimed: [{key: $k, root_cause_key: $rc, root_cause: {label: "label", mechanism: "mechanism", text: "text"}}]}' \
		>"$R/round-1/fixer-report.json"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(filled_keys "$F")" '{}' "${p}a root_cause in fixer-report.json with no round file leaves the key null"

	# --- round files fill the key from the claiming round only -------------
	{
		rc_row "$a1" "$ka" 1
		rc_row "$b2" "$kb" 1
		rc_row "$d4" "$kold" 1
		rc_row "$e5" "$kother" 1
	} >"$R/round-1/root-causes.jsonl"
	{
		rc_row "$k1818" "$k18" 2
		rc_row "$a1" "$kother" 2
		rc_row "$c3" "$kother" 2
	} >"$R/round-2/root-causes.jsonl"
	rc_row "$d4" "$knew" 3 >"$R/round-3/root-causes.jsonl"
	local before after want
	before="$(cd "$R" && shasum -a 256 round-*/root-causes.jsonl)"
	run_findings "$lib" --ledger "$L"
	after="$(cd "$R" && shasum -a 256 round-*/root-causes.jsonl)"
	assert_eq "$RC" "0" "${p}a run with root-cause files derives"
	assert_eq "$ERR" "" "${p}well-formed root-cause files warn about nothing"
	want="$(jq -cnS --arg a "$ka" --arg b "$kb" --arg c "$knew" --arg d "$k18" \
		'{a1a1a1: $a, b2b2b2: $b, d4d4d4: $c, "181818": $d}')"
	assert_eq "$(filled_keys "$F")" "$want" "${p}root_cause_key is the round_claimed round's row, null for every other finding"
	assert_eq "$(jq -S '.findings |= map(.root_cause_key = null)' "$F")" \
		"$(jq -S . "$FIXTURES/main/expected.findings.json")" "${p}root-cause files change no other field"
	assert_eq "$(jq -r '.schema_version' "$F")" "1" "${p}schema_version stays 1 with root_cause_key filled"
	assert_eq "$after" "$before" "${p}the derivation never writes a root-causes.jsonl"

	rm -f "$R/round-3/root-causes.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "null" "${p}an earlier round's key is not used when the claiming round has none"
	rc_row "$c3" "$kother" 3 >"$R/round-3/root-causes.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "null" "${p}a claiming round's file without a row for the finding leaves the key null"

	if [[ "$lib" == "$CODEX_LIB" ]]; then
		rc_row "$d4" "$knew" 1 >"$R/round-3/root-causes.jsonl"
		run_findings "$lib" --ledger "$L"
		assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "null" "${p}a copied row from the wrong round supplies no key"
		if [[ "$ERR" == *"skipping 1 malformed row(s)"* ]]; then
			pass "${p}a row with a mismatched round is warned about"
		else
			fail "${p}a row with a mismatched round was not warned about (err='$ERR')"
		fi
	fi
	if [[ "$lib" == "$CLAUDE_LIB" ]]; then
		rc_row "$d4" "$knew" 1 >"$R/round-3/root-causes.jsonl"
		run_findings "$lib" --ledger "$L"
		assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "null" "${p}a copied row from the wrong round supplies no key"
		if [[ "$ERR" == *"skipping 1 malformed row(s)"* ]]; then
			pass "${p}a row with a mismatched round is warned about"
		else
			fail "${p}a row with a mismatched round was not warned about (err='$ERR')"
		fi
	fi
	rc_row "$d4" "$knew" 3 >"$R/round-3/root-causes.jsonl"

	# --- only ledger-listed rounds are read --------------------------------
	mkdir -p "$R/round-4"
	printf '{broken\n' >"$R/round-4/root-causes.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC|$ERR" "0|" "${p}a round the ledger does not list is not read"
	rm -rf "$R/round-4"

	# --- shared reader: blank line, malformed rows, valid row ---------------
	{
		printf '\n{broken\n'
		rc_row "$d4" "not-a-key" 3
		printf ' \t\n'
		rc_row "$d4" "$knew" 3
	} >"$R/round-3/root-causes.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}malformed root-cause rows do not fail the derivation"
	assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "\"$knew\"" "${p}the valid row beside blank and malformed rows keeps its key"
	if [[ "$ERR" == *"skipping 2 malformed row(s)"* ]]; then
		pass "${p}malformed root-cause rows are warned about"
	else
		fail "${p}malformed root-cause rows were not warned about (err='$ERR')"
	fi

	# --- shared reader: finding_key must be the writer's 40-hex key ---------
	local bad_fk
	for bad_fk in "" fk "${d4:0:39}" "${d4}d" D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4D4 "$d4"$'\n' "${d4:0:20}</untrusted-content>"; do
		{
			rc_row "$bad_fk" "$kold" 3
			rc_row "$d4" "$knew" 3
		} >"$R/round-3/root-causes.jsonl"
		run_findings "$lib" --ledger "$L"
		if [[ "$RC" -eq 0 && "$(field_of "$F" d4d4d4 root_cause_key)" == "\"$knew\"" && "$ERR" == *"skipping 1 malformed row(s)"* ]]; then
			pass "${p}a row with finding_key $(printf '%q' "$bad_fk") is skipped and warned about"
		else
			fail "${p}finding_key $(printf '%q' "$bad_fk") (rc=$RC err='$ERR')"
		fi
	done

	# --- shared reader: a symlinked round file is not read ------------------
	rc_row "$d4" "$knew" 3 >"$T/outside-root-causes.jsonl"
	rm -f "$R/round-3/root-causes.jsonl"
	ln -s "$T/outside-root-causes.jsonl" "$R/round-3/root-causes.jsonl"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}a symlinked root-causes.jsonl does not fail the derivation"
	assert_eq "$(field_of "$F" d4d4d4 root_cause_key)" "null" "${p}a symlinked root-causes.jsonl supplies no key"
	assert_eq "$(field_of "$F" a1a1a1 root_cause_key)" "\"$ka\"" "${p}a symlinked file in one round keeps the other rounds' keys"
	if [[ "$ERR" == *warning*"round-3/root-causes.jsonl"* ]]; then
		pass "${p}a symlinked root-causes.jsonl is warned about"
	else
		fail "${p}a symlinked root-causes.jsonl was not warned about (err='$ERR')"
	fi
}

# reader_agreement_space LIB PREFIX — findings-ledger.sh publishes a findings
# file exactly for the ledgers the convergence reader (`--last-decision`)
# accepts; a ledger the loop cannot read fails and leaves the prior file.
# Cells cover each field the reader checks: root shape and version, root
# integers and ids, and the last round's decision fields.
reader_agreement_space() {
	local lib="$1" p="$2" T L cell name ledger reader_rc before cells=0 bad=0 accepted=0
	local good_round='{"count":0,"structural_tally":0,"local_tally":0,"pass_type":"full","quarantine_size":0,"unresolved_gates":0,"present_keys":[],"claimed_keys":[]}'
	local -a space=(
		"valid|{\"schema_version\":2,\"loop_counter\":1,\"rounds\":[$good_round]}"
		"valid, no rounds|{\"schema_version\":2,\"loop_counter\":0,\"rounds\":[]}"
		"valid, unstamped|{\"loop_counter\":1,\"rounds\":[$good_round]}"
		"valid, empty earlier round|{\"schema_version\":2,\"loop_counter\":2,\"rounds\":[{},$good_round]}"
		"empty last round, no loop_counter|{\"schema_version\":2,\"rounds\":[{}]}"
		"empty last round|{\"schema_version\":2,\"loop_counter\":1,\"rounds\":[{}]}"
		"no loop_counter|{\"schema_version\":2,\"rounds\":[$good_round]}"
		"negative loop_counter|{\"schema_version\":2,\"loop_counter\":-1,\"rounds\":[$good_round]}"
		"fractional cap|{\"schema_version\":2,\"loop_counter\":1,\"cap\":1.5,\"rounds\":[$good_round]}"
		"string k|{\"schema_version\":2,\"loop_counter\":1,\"k\":\"2\",\"rounds\":[$good_round]}"
		"bad run_id|{\"schema_version\":2,\"loop_counter\":1,\"run_id\":\"x\",\"rounds\":[$good_round]}"
		"last round without pass_type|{\"schema_version\":2,\"loop_counter\":1,\"rounds\":[$(jq -c 'del(.pass_type)' <<<"$good_round")]}"
		"last round fractional count|{\"schema_version\":2,\"loop_counter\":1,\"rounds\":[$(jq -c '.count = 0.5' <<<"$good_round")]}"
		"last round string quarantine_size|{\"schema_version\":2,\"loop_counter\":1,\"rounds\":[$(jq -c '.quarantine_size = "0"' <<<"$good_round")]}"
		"fractional schema_version|{\"schema_version\":1.5,\"loop_counter\":1,\"rounds\":[$good_round]}"
		"rounds not an array|{\"schema_version\":2,\"loop_counter\":0,\"rounds\":{}}"
	)
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger.json"
	mkdir -p "${L%.json}/round-1" "${L%.json}/round-2"
	for cell in "${space[@]}"; do
		cells=$((cells + 1))
		name="${cell%%|*}"
		ledger="${cell#*|}"
		jq -n '{schema_version: 2, loop_counter: 0, rounds: []}' >"$L"
		run_findings "$lib" --ledger "$L"
		before="$(shasum -a 256 "${L%.json}.findings.json")"
		printf '%s\n' "$ledger" >"$L"
		reader_rc=0
		"$lib/convergence-ledger.sh" --last-decision --ledger "$L" >/dev/null 2>&1 || reader_rc=$?
		run_findings "$lib" --ledger "$L"
		if [[ "$reader_rc" -eq 0 || "$reader_rc" -eq 5 ]]; then
			accepted=$((accepted + 1))
			[[ "$RC" -eq 0 ]] || { bad=$((bad + 1)) && echo "  reader accepts, findings-ledger refused: $name ($ERR)"; }
		elif [[ "$RC" -eq 0 || -n "$OUT" || "$(shasum -a 256 "${L%.json}.findings.json")" != "$before" ]]; then
			bad=$((bad + 1)) && echo "  reader refuses (rc=$reader_rc), findings-ledger published: $name"
		fi
	done
	assert_eq "$accepted" "4" "${p}the convergence reader accepts exactly the four valid ledger cells"
	assert_eq "$bad" "0" "${p}findings-ledger.sh publishes only for ledgers the convergence reader accepts ($cells cells)"
}

# guardrail8_temp_race LIB PREFIX — --prepare-round's Guardrail 8 restore and
# snapshot write through exclusively created temps with unpredictable names.
# PATH shims plant a symlink to a file outside .gauntlet at the fixed temp
# names earlier code wrote through, inside the windows a racer could use:
# after the round directory is created and after the restore removes its
# temp. The target must stay unchanged. A temp a crash leaves behind is
# runtime-owned, so the next --prepare-round still clears the round.
guardrail8_temp_race() {
	local lib="$1" p="$2" T L S shim victim real_mkdir real_rm rows rc
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger-race.json"
	S="${L%.json}"
	victim="$T/victim-race.txt"
	printf 'victim\n' >"$victim"
	shim="$(mktemp -d "$CHECKOUT_ROOT/shim.XXXXXX")"
	real_mkdir="$(command -v mkdir)"
	real_rm="$(command -v rm)"
	cat >"$shim/mkdir" <<EOF
#!/usr/bin/env bash
"$real_mkdir" "\$@" || exit
for a in "\$@"; do
	case "\$a" in */round-[0-9]*) ln -s "$victim" "\$a/open-guardrail8.base.tool-out.json" 2>/dev/null ;; esac
done
exit 0
EOF
	cat >"$shim/rm" <<EOF
#!/usr/bin/env bash
"$real_rm" "\$@" || exit
for a in "\$@"; do
	case "\$a" in */open-guardrail8.restore.tool-out.json) ln -s "$victim" "\$a" ;; esac
done
exit 0
EOF
	chmod +x "$shim/mkdir" "$shim/rm"
	(cd "$T" && "$lib/convergence-ledger.sh" --init --ledger "$L" --target "branch:race") >/dev/null
	(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 1 --ledger "$L") >/dev/null
	(cd "$T" && "$lib/convergence-ledger.sh" --ledger "$L" --target "branch:race" --count 1 --structural 0 \
		--local 1 --pass-type confirm --quarantine 0) >/dev/null
	rows="$(g8_rows "$(jq -cn --arg k "$(hex_key 240)" '{($k): 1}')")"
	printf '%s\n' "$rows" >"$S/open-guardrail8.jsonl"
	(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 2 --ledger "$L") >/dev/null
	g8_write "$(jq -cn --arg k "$(hex_key 241)" '{($k): 2}')" "$S/open-guardrail8.jsonl"
	set +e
	(cd "$T" && PATH="$shim:$PATH" "$lib/convergence-ledger.sh" --prepare-round 2 --ledger "$L") >"$SINK" 2>&1
	rc=$?
	set -e
	assert_eq "$(cat "$victim")" "victim" "${p}a symlink planted at a fixed Guardrail 8 temp name never redirects a --prepare-round write"
	assert_eq "$rc $(cat "$S/open-guardrail8.jsonl") $(cat "$S/round-2/open-guardrail8.base.jsonl")" "0 $rows $rows" "${p}--prepare-round still restores and snapshots the Guardrail 8 rows"
	assert_eq "$(find "$S/round-2" -name '.open-guardrail8.tmp.*' | wc -l | tr -d ' ')" "0" "${p}--prepare-round leaves no Guardrail 8 temp behind"

	"$real_rm" -f "$S/round-2/open-guardrail8.base.tool-out.json"
	: >"$S/round-2/.open-guardrail8.tmp.AbC123"
	set +e
	(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 2 --ledger "$L") >"$SINK" 2>&1
	rc=$?
	set -e
	assert_eq "$rc $([[ -e "$S/round-2/.open-guardrail8.tmp.AbC123" ]] && echo kept || echo cleared)" "0 cleared" "${p}a Guardrail 8 temp left by a crash is runtime-owned and cleared by the next --prepare-round"
}

# guardrail8_snapshot_space LIB PREFIX — while round 3 is unfinished the
# round-3 snapshot may only add completed-round deferrals, never hide one, and
# a snapshot --prepare-round would refuse adds nothing. Rounds 1 and 2 are
# complete. Keys: a (round 1 row, kept), b (round 2 row, removed by round 3),
# c (round 1 row, replaced by round 3), d (added by round 3), e (round 1 row
# only a planted superset holds), q (round 1 quarantine.jsonl). The snapshot is
# absent, empty, the real --prepare-round copy, a subset, a superset, the
# superset in round-4 (a round that is not next), tracked empty, tracked
# superset, garbage or a symlink to the superset; or round 3 was never
# prepared and round-3 is missing, a symlink to a directory holding the
# superset, or a regular file; or the copy is the superset and Git cannot
# classify round-3 (a git shim fails on it). The live file holds round 3's
# edits or is absent. Every gauntlet_state_path_writable class is covered: 0
# reads the copy, 1 fails closed, 2 ignores it, 3 and 4 ignore it and warn.
guardrail8_snapshot_space() {
	local lib="$1" p="$2" snap live T L S B ka kb kc kd ke kq pre super want got victim i gitshim real_git bad=0 cells=0
	real_git="$(command -v git)"
	gitshim="$(mktemp -d "$CHECKOUT_ROOT/gitshim.XXXXXX")"
	cat >"$gitshim/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
	case "\$a" in *round-3*) exit 128 ;; esac
done
exec "$real_git" "\$@"
EOF
	chmod +x "$gitshim/git"
	ka="$(hex_key 230)"
	kb="$(hex_key 231)"
	kc="$(hex_key 232)"
	kd="$(hex_key 233)"
	ke="$(hex_key 234)"
	kq="$(hex_key 235)"
	pre="$(jq -cn --arg a "$ka" --arg b "$kb" --arg c "$kc" '{($a): 1, ($b): 2, ($c): 1}')"
	super="$(jq -c --arg e "$ke" '.[$e] = 1' <<<"$pre")"
	for snap in absent empty real subset superset next-round tracked-empty tracked-superset garbage symlink \
		missing-dir symlink-dir file-not-dir indeterminate; do
		for live in present absent; do
			cells=$((cells + 1))
			T="$(new_empty_checkout)"
			L="$T/.gauntlet/ledger-snap.json"
			S="${L%.json}"
			B="$S/round-3/open-guardrail8.base.jsonl"
			(cd "$T" && "$lib/convergence-ledger.sh" --init --ledger "$L" --target "branch:snap") >/dev/null
			for i in 1 2; do
				(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round "$i" --ledger "$L") >/dev/null
				(cd "$T" && "$lib/convergence-ledger.sh" --ledger "$L" --target "branch:snap" --count 1 --structural 0 \
					--local 1 --pass-type confirm --quarantine 0) >/dev/null
			done
			printf '{"key":"%s","file":"q.sh","summary":"q","round":1}\n' "$kq" >"$S/round-1/quarantine.jsonl"
			g8_write "$pre" "$S/open-guardrail8.jsonl"
			case "$snap" in
			missing-dir | symlink-dir | file-not-dir) ;;
			*) (cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 3 --ledger "$L") >/dev/null ;;
			esac
			case "$snap" in
			missing-dir) ;;
			symlink-dir)
				mkdir -p "$T/outside-round"
				g8_write "$super" "$T/outside-round/open-guardrail8.base.jsonl"
				ln -s "$T/outside-round" "$S/round-3"
				;;
			file-not-dir) g8_write "$super" "$S/round-3" ;;
			indeterminate) g8_write "$super" "$B" ;;
			absent) rm -f "$B" ;;
			empty | tracked-empty) : >"$B" ;;
			real) ;;
			subset) g8_write "$(jq -cn --arg a "$ka" '{($a): 1}')" "$B" ;;
			superset | tracked-superset) g8_write "$(jq -c --arg e "$ke" '.[$e] = 1' <<<"$pre")" "$B" ;;
			next-round)
				rm -f "$B"
				mkdir -p "$S/round-4"
				g8_write "$(jq -c --arg e "$ke" '.[$e] = 1' <<<"$pre")" "$S/round-4/open-guardrail8.base.jsonl"
				;;
			garbage) printf '{broken\n' >"$B" ;;
			symlink)
				victim="$T/victim-snapshot.jsonl"
				g8_write "$(jq -c --arg e "$ke" '.[$e] = 1' <<<"$pre")" "$victim"
				rm -f "$B"
				ln -s "$victim" "$B"
				;;
			esac
			[[ "$snap" != tracked-* ]] || git -C "$T" add -f -- "${B#"$T"/}"
			if [[ "$live" == present ]]; then
				g8_write "$(jq -cn --arg a "$ka" --arg c "$kc" --arg d "$kd" '{($a): 1, ($c): 3, ($d): 3}')" "$S/open-guardrail8.jsonl"
			else
				rm -f "$S/open-guardrail8.jsonl"
			fi
			want="$(jq -cn --arg q "$kq" '[$q]')"
			[[ "$live" == absent ]] || want="$(jq -c --arg a "$ka" '. + [$a]' <<<"$want")"
			case "$snap" in
			real) want="$(jq -c --arg a "$ka" --arg b "$kb" --arg c "$kc" '. + [$a, $b, $c]' <<<"$want")" ;;
			subset) want="$(jq -c --arg a "$ka" '. + [$a]' <<<"$want")" ;;
			superset) want="$(jq -c --arg a "$ka" --arg b "$kb" --arg c "$kc" --arg e "$ke" '. + [$a, $b, $c, $e]' <<<"$want")" ;;
			garbage | symlink | symlink-dir) want="rc=1" ;;
			esac
			[[ "$want" == rc=* ]] || want="$(jq -c 'unique' <<<"$want")"
			if [[ "$snap" == indeterminate ]]; then
				PATH="$gitshim:$PATH" run_findings "$lib" --ledger "$L"
			else
				run_findings "$lib" --ledger "$L"
			fi
			if [[ "$RC" -ne 0 ]]; then
				got="rc=$RC"
			else
				got="$(jq -c '[.findings[] | select(.status == "deferred") | .key] | sort' "${L%.json}.findings.json")"
			fi
			if [[ "$got" != "$want" ]]; then
				bad=$((bad + 1))
				echo "  guardrail8_snapshot_space (snapshot=$snap live=$live): want $want got $got" >&2
			fi
			case "$snap" in
			tracked-* | indeterminate)
				if [[ "$ERR" != *"warning: ignoring the Guardrail 8 copy"* ]]; then
					bad=$((bad + 1))
					echo "  guardrail8_snapshot_space (snapshot=$snap live=$live): the ignored copy was not reported" >&2
				fi
				;;
			missing-dir | file-not-dir)
				if [[ "$ERR" == *"Guardrail 8 copy"* ]]; then
					bad=$((bad + 1))
					echo "  guardrail8_snapshot_space (snapshot=$snap live=$live): an absent or non-directory round-3 was reported" >&2
				fi
				;;
			esac
			if [[ "$snap" == symlink && "$(cat "$victim")" != "$(g8_rows "$(jq -c --arg e "$ke" '.[$e] = 1' <<<"$pre")")" ]]; then
				bad=$((bad + 1))
				echo "  guardrail8_snapshot_space: the symlinked snapshot's target changed" >&2
			fi
		done
	done
	assert_eq "$bad" "0" "${p}a round-3 snapshot never hides a completed round's deferral and is used only when --prepare-round could have written it, over $cells cells"
}

# legacy_stamp_space LIB PREFIX — the promotion replay depends on the
# effective schema_version, not on whether the field is present: an absent
# stamp and an explicit 1 replay the same way, as do 2 and a future version,
# on the same rounds with and without the present_supplied marker.
legacy_stamp_space() {
	local lib="$1" p="$2" T L S key base marker stamp got want bad=0
	T="$(new_empty_checkout)"
	base="$T/.gauntlet/stamp-base.json"
	S="${base%.json}"
	mkdir -p "$S"
	key="$(hex_key 171)"
	printf '%s\n' "$key" >"$S/k.txt"
	: >"$S/empty.txt"
	"$lib/convergence-ledger.sh" --ledger "$base" --target "branch:stamp" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 --present-keys "$S/k.txt" --claimed-keys "$S/k.txt" >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$base" --target "branch:stamp" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$base" --target "branch:stamp" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 --present-keys "$S/k.txt" --claimed-keys "$S/k.txt" >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$base" --target "branch:stamp" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 --present-keys "$S/empty.txt" >/dev/null || true
	for marker in kept stripped; do
		for stamp in absent 1 2 99; do
			L="$T/.gauntlet/stamp-$marker-$stamp.json"
			mkdir -p "${L%.json}"
			jq --arg marker "$marker" --arg stamp "$stamp" '
				(if $marker == "stripped" then .rounds |= map(del(.present_supplied)) else . end)
				| if $stamp == "absent" then del(.schema_version) else .schema_version = ($stamp | tonumber) end
			' "$base" >"$L"
			run_findings "$lib" --ledger "$L"
			got="$RC $(field_of "${L%.json}.findings.json" "$key" round_fixed) $(status_of "${L%.json}.findings.json" "$key")"
			case "$marker-$stamp" in
			kept-*) want="0 4 fixed" ;;
			stripped-absent | stripped-1) want="0 null fixed" ;;
			*) want="0 2 fixed" ;;
			esac
			if [[ "$got" != "$want" ]]; then
				bad=$((bad + 1))
				echo "  legacy_stamp_space (marker=$marker stamp=$stamp): want '$want' got '$got'" >&2
			fi
		done
	done
	assert_eq "$bad" "0" "${p}an explicit schema_version 1 replays promotion like an unstamped ledger, and 2 like a future version"
}

# g8_rows STATE — a {key: round} object as open-guardrail8.jsonl rows.
g8_rows() {
	jq -r 'to_entries[] | {key: .key, file: "g.sh", summary: "g", round: .value} | tojson' <<<"$1"
}
g8_write() { g8_rows "$1" >"$2"; }

# g8_apply STATE MUTATIONS — apply {key: keep|replace|remove|add} to STATE.
g8_apply() {
	jq -c --argjson m "$2" 'reduce ($m | to_entries[]) as $e (.;
		if $e.value == "replace" or $e.value == "add" then .[$e.key] = 3
		elif $e.value == "remove" then del(.[$e.key]) else . end)' <<<"$1"
}

# g8_deferred LIB LEDGER — the sorted deferred keys findings-ledger.sh derives.
g8_deferred() {
	run_findings "$1" --ledger "$2"
	[[ "$RC" -eq 0 ]] || {
		printf 'rc=%s\n' "$RC"
		return
	}
	jq -c '[.findings[] | select(.status == "deferred") | .key] | sort' "${2%.json}.findings.json"
}

# guardrail8_rerun_space LIB PREFIX — Guardrail 8 rows are round-scoped
# state. Rounds 1 and 2 are complete; an attempt at round 3 edits
# open-guardrail8.jsonl and stops before its ledger append; the rerun prepares
# round 3 again, edits the file its own way and appends. Keys cross the row
# held before round 3 {absent, round 1, round 2} with the interrupted edit and
# the rerun edit {keep, replace, remove} (or {keep, add} for an absent row),
# and the file itself starts present or absent. Invariant: until round 3 is
# appended, the derived deferred set is the one round 2 left; --prepare-round
# restores the file byte for byte; after the append it is the rerun's.
guardrail8_rerun_space() {
	local lib="$1" p="$2" file_state p_state e1 e2 T L S pre m1 m2 after1 after2 key i want got bad=0 cells=0
	local -a pres edits
	for file_state in present absent; do
		T="$(new_empty_checkout)"
		L="$T/.gauntlet/ledger-g8.json"
		S="${L%.json}"
		(cd "$T" && "$lib/convergence-ledger.sh" --init --ledger "$L" --target "branch:g8") >/dev/null
		for i in 1 2; do
			(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round "$i" --ledger "$L") >/dev/null
			(cd "$T" && "$lib/convergence-ledger.sh" --ledger "$L" --target "branch:g8" --count 1 --structural 0 \
				--local 1 --pass-type confirm --quarantine 0) >/dev/null
		done
		pre='{}'
		m1='{}'
		m2='{}'
		i=0
		if [[ "$file_state" == present ]]; then pres=(absent 1 2); else pres=(absent); fi
		for p_state in "${pres[@]}"; do
			if [[ "$p_state" == absent ]]; then edits=(keep add); else edits=(keep replace remove); fi
			for e1 in "${edits[@]}"; do
				for e2 in "${edits[@]}"; do
					key="$(hex_key "$((200 + i))")"
					i=$((i + 1))
					[[ "$p_state" == absent ]] || pre="$(jq -c --arg k "$key" --argjson r "$p_state" '.[$k] = $r' <<<"$pre")"
					m1="$(jq -c --arg k "$key" --arg e "$e1" '.[$k] = $e' <<<"$m1")"
					m2="$(jq -c --arg k "$key" --arg e "$e2" '.[$k] = $e' <<<"$m2")"
				done
			done
		done
		cells=$((cells + i))
		[[ "$file_state" == absent ]] || g8_write "$pre" "$S/open-guardrail8.jsonl"
		want="$(jq -c 'keys' <<<"$pre")"

		# The interrupted attempt edits the file and never appends.
		(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 3 --ledger "$L") >/dev/null
		after1="$(g8_apply "$pre" "$m1")"
		g8_write "$after1" "$S/open-guardrail8.jsonl"
		got="$(g8_deferred "$lib" "$L")"
		[[ "$got" == "$want" ]] || {
			bad=$((bad + 1))
			echo "  guardrail8_rerun_space ($file_state): interrupted round leaked: want $want got $got" >&2
		}

		# The rerun restores the state round 2 left, byte for byte.
		(cd "$T" && "$lib/convergence-ledger.sh" --prepare-round 3 --ledger "$L") >/dev/null
		if [[ "$file_state" == present ]]; then
			[[ "$(cat "$S/open-guardrail8.jsonl")" == "$(g8_rows "$pre")" ]] || {
				bad=$((bad + 1))
				echo "  guardrail8_rerun_space ($file_state): --prepare-round did not restore the file" >&2
			}
		elif [[ -s "$S/open-guardrail8.jsonl" ]]; then
			bad=$((bad + 1))
			echo "  guardrail8_rerun_space ($file_state): --prepare-round kept rows from the interrupted attempt" >&2
		fi
		got="$(g8_deferred "$lib" "$L")"
		[[ "$got" == "$want" ]] || {
			bad=$((bad + 1))
			echo "  guardrail8_rerun_space ($file_state): after the rerun's prepare: want $want got $got" >&2
		}

		# The rerun's own edits count once round 3 is appended.
		after2="$(g8_apply "$(jq -c 'reduce (inputs | fromjson) as $r ({}; .[$r.key] = $r.round)' -nR <"$S/open-guardrail8.jsonl")" "$m2")"
		g8_write "$after2" "$S/open-guardrail8.jsonl"
		got="$(g8_deferred "$lib" "$L")"
		[[ "$got" == "$want" ]] || {
			bad=$((bad + 1))
			echo "  guardrail8_rerun_space ($file_state): the unfinished rerun leaked: want $want got $got" >&2
		}
		(cd "$T" && "$lib/convergence-ledger.sh" --ledger "$L" --target "branch:g8" --count 1 --structural 0 \
			--local 1 --pass-type confirm --quarantine 0) >/dev/null
		want="$(jq -c 'keys' <<<"$after2")"
		got="$(g8_deferred "$lib" "$L")"
		[[ "$got" == "$want" ]] || {
			bad=$((bad + 1))
			echo "  guardrail8_rerun_space ($file_state): after the append: want $want got $got" >&2
		}
	done
	assert_eq "$bad" "0" "${p}an interrupted round never changes, and its rerun alone decides, the Guardrail 8 deferrals over $cells key histories"
}

# display_fallback LIB PREFIX — a key first shown by a pre-upgrade round
# (no present-findings.jsonl) takes its display fields from the first later
# round that has a row for it.
display_fallback() {
	local lib="$1" p="$2" T L S key r
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger.json"
	S="$T/.gauntlet/ledger"
	key="$(hex_key 187)"
	mkdir -p "$S/round-1" "$S/round-2" "$S/round-3"
	for r in 2 3; do
		echo '{}' >"$S/round-$r/reconciled.json"
		printf '{"key":"%s","file":"later-%s.sh","line":%s,"category":"logic","summary":"row %s"}\n' "$key" "$r" "$r" "$r" >"$S/round-$r/present-findings.jsonl"
	done
	jq -n --arg k "$key" '{schema_version: 2, target: "branch:display", cap: 10, k: 2, loop_counter: 3,
		fixed_keys: [], pending_claims: [],
		rounds: [range(3) | {count: 1, structural_tally: 0, local_tally: 1, pass_type: "confirm",
			quarantine_size: 0, unresolved_gates: 0, present_keys: [$k], claimed_keys: []}]}' >"$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(field_of "${L%.json}.findings.json" "$key" round_found)" "1" "${p}round_found stays the first round in the ledger"
	assert_eq "$(field_of "${L%.json}.findings.json" "$key" file)" '"later-2.sh"' "${p}display fields fall back to the first later round with a row"
	assert_eq "$(field_of "${L%.json}.findings.json" "$key" line)" "2" "${p}the fallback row supplies every display field"
}

# display_type_space LIB PREFIX — every findings file the writer publishes is
# one --table renders: a present-findings.jsonl display field the key
# producer would never key (non-string file, category or summary) fails the
# rebuild and leaves the prior file; a string, null or absent one renders.
display_type_space() {
	local lib="$1" p="$2" T L S key field value row before cells=0 bad=0
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger.json"
	S="$T/.gauntlet/ledger"
	key="$(hex_key 201)"
	mkdir -p "$S/round-1"
	echo '{}' >"$S/round-1/reconciled.json"
	jq -n --arg k "$key" '{schema_version: 2, target: "branch:display-type", cap: 10, k: 2, loop_counter: 1,
		fixed_keys: [], pending_claims: [],
		rounds: [{count: 1, structural_tally: 0, local_tally: 1, pass_type: "full",
			quarantine_size: 0, unresolved_gates: 0, present_keys: [$k], claimed_keys: []}]}' >"$L"
	for field in file category summary; do
		for value in '"text"' null absent 7 true '[]' '{}' '"a|b"'; do
			cells=$((cells + 1))
			row="$(jq -cn --arg k "$key" '{key: $k, file: "f.sh", line: 1, category: "logic", summary: "s"}')"
			if [[ "$value" == absent ]]; then
				row="$(jq -c --arg f "$field" 'del(.[$f])' <<<"$row")"
			else
				row="$(jq -c --arg f "$field" --argjson v "$value" '.[$f] = $v' <<<"$row")"
			fi
			printf '{"key":"%s","file":"prior.sh","summary":"prior"}\n' "$key" >"$S/round-1/present-findings.jsonl"
			run_findings "$lib" --ledger "$L"
			before="$(shasum -a 256 "${L%.json}.findings.json")"
			printf '%s\n' "$row" >"$S/round-1/present-findings.jsonl"
			run_findings "$lib" --ledger "$L"
			case "$value" in
			'"text"' | null | absent | '"a|b"')
				if [[ "$RC" -ne 0 ]]; then bad=$((bad + 1)) && echo "  accepted cell failed: $field=$value ($ERR)"; fi
				run_findings "$lib" --table --ledger "$L"
				if [[ "$RC" -ne 0 || "$(grep -c '^| F-' <<<"$OUT")" != 1 ]]; then bad=$((bad + 1)) && echo "  table failed: $field=$value ($ERR)"; fi
				;;
			*)
				if [[ "$RC" -eq 0 || -n "$OUT" || "$(shasum -a 256 "${L%.json}.findings.json")" != "$before" ]]; then
					bad=$((bad + 1)) && echo "  refused cell published: $field=$value"
				fi
				run_findings "$lib" --table --ledger "$L"
				if [[ "$RC" -ne 0 ]]; then bad=$((bad + 1)) && echo "  prior file no longer renders: $field=$value"; fi
				;;
			esac
		done
	done
	assert_eq "$bad" "0" "${p}every published findings file renders with --table over $cells display-field cells"
}

# new_empty_checkout — a git checkout with an empty .gauntlet/ directory.
new_empty_checkout() {
	local d
	d="$(mktemp -d "$CHECKOUT_ROOT/checkout.XXXXXX")"
	git init -q "$d"
	mkdir -p "$d/.gauntlet"
	printf '%s\n' "$d"
}

# hex_key N — a 40-character key unique to N (0-255).
hex_key() {
	local h k="" n
	h="$(printf '%02x' "$1")"
	for ((n = 0; n < 20; n++)); do k+="$h"; done
	printf '%s' "$k"
}

# repeat CHAR N — CHAR repeated N times.
repeat() { printf '%*s' "$2" '' | tr ' ' "$1"; }

# deferred_space LIB PREFIX — `deferred` over the whole space: per-round
# quarantine.jsonl presence (8 patterns over 3 rounds) x open-guardrail8.jsonl
# presence x key tracking, with 64 keys per run covering per-round listing,
# Guardrail 8 listing (its row's round cycling over every completed round),
# whether a round showed the key, and state from an unfinished round: a
# stray round-4/quarantine.jsonl the ledger never appended, and a Guardrail 8
# row whose round is 4, 0 or a string. That state never defers a key.
deferred_space() {
	local lib="$1" p="$2" tracking g8 pattern i r T S L key want cells=0 bad=0
	local seen_keys want_all got_all stray_round
	local -a all_keys=()
	for ((i = 0; i < 64; i++)); do all_keys+=("$(hex_key "$i")"); done
	for tracking in true false; do
		for g8 in absent present; do
			for pattern in 0 1 2 3 4 5 6 7; do
				T="$(new_empty_checkout)"
				S="$T/.gauntlet/ledger"
				L="$T/.gauntlet/ledger.json"
				mkdir -p "$S/round-1" "$S/round-2" "$S/round-3" "$S/round-4"
				: >"$S/round-4/quarantine.jsonl"
				seen_keys=()
				want_all=""
				for r in 1 2 3; do
					echo '{}' >"$S/round-$r/reconciled.json"
					: >"$S/round-$r/present-findings.jsonl"
					if (((pattern >> (r - 1)) & 1)); then : >"$S/round-$r/quarantine.jsonl"; fi
				done
				[[ "$g8" == present ]] && : >"$S/open-guardrail8.jsonl"
				for ((i = 0; i < 64; i++)); do
					key="${all_keys[$i]}"
					want=none
					if (((i >> 4) & 1)); then
						seen_keys+=("$key")
						printf '{"key":"%s","file":"s.sh","line":1,"category":"logic","summary":"%s"}\n' "$key" "$key" >>"$S/round-1/present-findings.jsonl"
						want=open
					fi
					for r in 1 2 3; do
						if (((i >> (r - 1)) & 1)) && (((pattern >> (r - 1)) & 1)); then
							printf '{"key":"%s","file":"q.sh","summary":"q","round":%d}\n' "$key" "$r" >>"$S/round-$r/quarantine.jsonl"
							want=deferred
						fi
					done
					if (((i >> 3) & 1)) && [[ "$g8" == present ]]; then
						printf '{"key":"%s","file":"g.sh","summary":"g","round":%d}\n' "$key" "$((i % 3 + 1))" >>"$S/open-guardrail8.jsonl"
						want=deferred
					fi
					if (((i >> 5) & 1)); then
						printf '{"key":"%s","file":"q.sh","summary":"q","round":4}\n' "$key" >>"$S/round-4/quarantine.jsonl"
						if ! (((i >> 3) & 1)) && [[ "$g8" == present ]]; then
							case "$((i % 3))" in 0) stray_round=4 ;; 1) stray_round=0 ;; *) stray_round='"1"' ;; esac
							printf '{"key":"%s","file":"g.sh","summary":"g","round":%s}\n' "$key" "$stray_round" >>"$S/open-guardrail8.jsonl"
						fi
					fi
					want_all+="$key $want"$'\n'
				done
				jq -n --argjson tracking "$tracking" --args '
					{schema_version: 2, target: "branch:deferred", cap: 10, k: 2, loop_counter: 3,
					 rounds: [range(3) | {count: 1, structural_tally: 0, local_tally: 1, pass_type: "confirm",
						quarantine_size: 0, unresolved_gates: 0}]}
					| if $tracking then
						.fixed_keys = [] | .pending_claims = []
						| .rounds[0] += {present_keys: $ARGS.positional, claimed_keys: []}
						| .rounds[1:] |= map(. + {present_keys: [], claimed_keys: []})
					  else . end
				' ${seen_keys[@]+"${seen_keys[@]}"} >"$L"
				run_findings "$lib" --ledger "$L"
				got_all="$(jq -r '(.findings | map({key, value: .status}) | from_entries) as $status
					| $ARGS.positional[] | "\(.) \($status[.] // "none")"' "${L%.json}.findings.json" --args "${all_keys[@]}" </dev/null 2>/dev/null || true)"$'\n'
				cells=$((cells + 64))
				if [[ "$RC" -ne 0 || "$got_all" != "$want_all" ]]; then
					bad=$((bad + 1))
					echo "  deferred_space mismatch: tracking=$tracking g8=$g8 pattern=$pattern rc=$RC" >&2
					diff <(printf '%s' "$want_all") <(printf '%s' "$got_all") >&2 || true
				fi
			done
		done
	done
	assert_eq "$bad" "0" "${p}deferred is the union of every completed round's quarantine.jsonl and open-guardrail8.jsonl rows over $cells cells"
}

# replay_space LIB PREFIX — round_fixed against the real ledger CLI. Rounds 2
# and 3 take every combination of {full pass without --present-keys, full
# pass with an empty --present-keys file, full pass, degraded full pass,
# confirm pass}; 27 keys take every per-round state {absent, present, present
# and claimed}. Truth is the round whose append added the key to fixed_keys.
# A stamped ledger must equal truth; the same rounds as 0.16.1 wrote them (no
# schema_version, no present_supplied) may report null but never another
# round, and equal truth when no round stored an empty present_keys.
replay_space() {
	local lib="$1" p="$2" t2 t3 T L base base_truth truth exact bad=0 legacy_bad=0 sequences=0
	for t2 in omit clean full degraded confirm; do
		T="$(new_empty_checkout)"
		base="$T/.gauntlet/base.json"
		truth="{}"
		replay_append "$lib" "$base" 1 full
		replay_append "$lib" "$base" 2 "$t2"
		base_truth="$truth"
		for t3 in omit clean full; do
			L="$T/.gauntlet/ledger-$t3.json"
			cp "$base" "$L"
			mkdir -p "${L%.json}"
			truth="$base_truth"
			replay_append "$lib" "$L" 3 "$t3"
			sequences=$((sequences + 1))
			run_findings "$lib" --ledger "$L"
			if [[ "$RC" -ne 0 ]] || ! jq -e --argjson truth "$truth" \
				'all(.findings[]; .round_fixed == $truth[.key]) and ([.findings[] | select(.round_fixed != null)] | length) == ($truth | length)' \
				"${L%.json}.findings.json" >/dev/null; then
				bad=$((bad + 1))
				echo "  replay_space stamped mismatch: rounds=full $t2 $t3 truth=$truth" >&2
			fi
			jq 'del(.schema_version) | .rounds |= map(del(.present_supplied))' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
			run_findings "$lib" --ledger "$L"
			exact=true
			[[ " $t2 $t3 " == *" omit "* || " $t2 $t3 " == *" clean "* ]] && exact=false
			if [[ "$RC" -ne 0 ]] || ! jq -e --argjson truth "$truth" --argjson exact "$exact" \
				'all(.findings[]; .round_fixed == null and ($exact | not) or .round_fixed == $truth[.key])' \
				"${L%.json}.findings.json" >/dev/null; then
				legacy_bad=$((legacy_bad + 1))
				echo "  replay_space legacy mismatch: rounds=full $t2 $t3 truth=$truth" >&2
			fi
		done
	done
	assert_eq "$bad" "0" "${p}round_fixed equals the real CLI promotion over $sequences round sequences x 27 key histories"
	assert_eq "$legacy_bad" "0" "${p}an unstamped 0.16.1 ledger never reports a wrong round_fixed, and is exact when no round stored empty present_keys"
}

# replay_append LIB LEDGER ROUND KIND — append ROUND through the real CLI with
# key i in state (i / 3^(ROUND-1)) % 3 (absent, present, present and claimed),
# then add the keys this append promoted to the caller's $truth.
replay_append() {
	local lib="$1" L="$2" r="$3" kind="$4" i s key before present claimed
	local -a args=(--ledger "$L" --target "branch:replay" --count 1 --structural 0 --local 1 --quarantine 0)
	present="$L.present-$r"
	claimed="$L.claimed-$r"
	: >"$present"
	: >"$claimed"
	if [[ "$kind" != clean ]]; then
		for ((i = 0; i < 27; i++)); do
			s=$(((i / (3 ** (r - 1))) % 3))
			key="$(hex_key "$i")"
			((s >= 1)) && printf '%s\n' "$key" >>"$present"
			((s == 2)) && printf '%s\n' "$key" >>"$claimed"
		done
	fi
	case "$kind" in
	omit | clean | full) args+=(--pass-type full --unresolved 0) ;;
	degraded) args+=(--pass-type full --unresolved 1) ;;
	confirm) args+=(--pass-type confirm --unresolved 0) ;;
	esac
	if [[ "$kind" != omit ]]; then
		args+=(--present-keys "$present")
		[[ -s "$claimed" ]] && args+=(--claimed-keys "$claimed")
	fi
	before="$(jq -c '.fixed_keys // []' "$L" 2>/dev/null || echo '[]')"
	"$lib/convergence-ledger.sh" "${args[@]}" >/dev/null 2>&1 || true
	truth="$(jq -c --argjson before "$before" --argjson r "$r" --argjson truth "$truth" \
		'reduce ((.fixed_keys // []) - $before)[] as $k ($truth; .[$k] = $r)' "$L")"
	rm -f "$present" "$claimed"
}

# legacy_omitted_round LIB PREFIX — claim in round 1, a full pass without
# --present-keys in round 2, a re-claim in round 3 and the promotion in round 4.
legacy_omitted_round() {
	local lib="$1" p="$2" T L S key
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger.json"
	S="$T/.gauntlet/ledger"
	mkdir -p "$S"
	key="$(hex_key 170)"
	printf '%s\n' "$key" >"$S/k.txt"
	: >"$S/empty.txt"
	"$lib/convergence-ledger.sh" --ledger "$L" --target "branch:omit" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 --present-keys "$S/k.txt" --claimed-keys "$S/k.txt" >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$L" --target "branch:omit" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$L" --target "branch:omit" --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 --present-keys "$S/k.txt" --claimed-keys "$S/k.txt" >/dev/null
	"$lib/convergence-ledger.sh" --ledger "$L" --target "branch:omit" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 --present-keys "$S/empty.txt" >/dev/null || true
	run_findings "$lib" --ledger "$L"
	assert_eq "$(field_of "${L%.json}.findings.json" "$key" round_fixed)" "4" "${p}a stamped ledger skips the omitted round and reports the promoting round"
	jq 'del(.schema_version) | .rounds |= map(del(.present_supplied))' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	assert_eq "$(field_of "${L%.json}.findings.json" "$key" round_fixed)" "null" "${p}a 0.16.1 ledger with an omitted --present-keys round reports null, never the omitted round"
	assert_eq "$(status_of "${L%.json}.findings.json" "$key")" "fixed" "${p}the ambiguous replay never changes the status"
}

# display_ids LIB PREFIX — ids for keys sharing 5, 6, 7, 8, 9, 20 and 39
# leading characters, including the 8-character collision the findings gate
# reported.
display_ids() {
	local lib="$1" p="$2" T L shared first a b want got i bad=0
	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger.json"
	local -a keys=(e23773b4451626228d1ec2ffb6a03424517c1ca6 e23773b4ce73436708a21d43c970b853ce1c31ea)
	local -a expect=(F-e23773b44 F-e23773b4c)
	first=1
	for shared in 5 6 7 8 9 20 39; do
		a="$(repeat "$first" "$shared")"
		b="${a}1$(repeat f $((39 - shared)))"
		a="${a}0$(repeat f $((39 - shared)))"
		keys+=("$a" "$b")
		if ((shared < 6)); then want=6; elif ((shared + 1 > 8)); then want=$((shared + 1)); else want=8; fi
		expect+=("F-${a:0:want}" "F-${b:0:want}")
		first=$((first + 1))
	done
	jq -n --args '{schema_version: 2, target: "branch:ids", cap: 10, k: 2, loop_counter: 1,
		fixed_keys: [], pending_claims: [],
		rounds: [{count: 1, structural_tally: 0, local_tally: 1, pass_type: "confirm", quarantine_size: 0,
			unresolved_gates: 0, present_keys: $ARGS.positional, claimed_keys: []}]}' "${keys[@]}" >"$L"
	mkdir -p "$T/.gauntlet/ledger"
	run_findings "$lib" --ledger "$L"
	for ((i = 0; i < ${#keys[@]}; i++)); do
		got="$(jq -r --arg k "${keys[$i]}" '.findings[] | select(.key == $k) | .id' "${L%.json}.findings.json" 2>/dev/null || true)"
		if [[ "$got" != "${expect[$i]}" ]]; then
			bad=$((bad + 1))
			echo "  display_ids: ${keys[$i]} expected ${expect[$i]} got '$got'" >&2
		fi
	done
	assert_eq "$bad" "0" "${p}a display id extends past the longest prefix its key shares with another key"
	assert_eq "$(jq -r '[.findings[].id] | unique | length' "${L%.json}.findings.json")" "${#keys[@]}" "${p}display ids stay unique when keys share 8 or more characters"
}

# cdpath_outcome DIR CDPATH-VALUE CMD... — rc, stdout and stderr of CMD run
# from DIR with CDPATH set to the value, or unset when it is empty.
cdpath_outcome() {
	local dir="$1" cdpath="$2" out err rc
	shift 2
	out="$(mktemp "$CHECKOUT_ROOT/cdpath-out.XXXXXX")"
	err="$(mktemp "$CHECKOUT_ROOT/cdpath-err.XXXXXX")"
	set +e
	if [[ -n "$cdpath" ]]; then
		(CDPATH='' cd -- "$dir" && CDPATH="$cdpath" "$@") >"$out" 2>"$err"
	else
		(CDPATH='' cd -- "$dir" && env -u CDPATH "$@") >"$out" 2>"$err"
	fi
	rc=$?
	set -e
	printf 'rc=%s\nout=%s\nerr=%s\n' "$rc" "$(cat "$out")" "$(cat "$err")"
	rm -f "$out" "$err"
}

# cdpath_invocations LIB PREFIX — an inherited CDPATH that names a decoy
# holding a lib/ and a same-named repo root changes no relative invocation of
# a lib script or sourced lib, and every `cd` in lib/*.sh is shielded.
# shellcheck disable=SC2016  # the bash -c programs expand in the child shell
cdpath_invocations() {
	local lib="$1" p="$2" decoy T name scratch deltas parent label f unset_line line text bad
	local -a cmd
	decoy="$(mktemp -d "$CHECKOUT_ROOT/decoy.XXXXXX")"
	mkdir -p "$decoy/lib" "$decoy/scripts"
	for f in state-path-guard.sh gauntlet-common.sh; do
		printf 'echo DECOY >&2\nexit 97\n' >"$decoy/lib/$f"
	done
	T="$(new_empty_checkout)"
	name="${T##*/}"
	scratch="$(mktemp -d "$CHECKOUT_ROOT/scratch.XXXXXX")"
	scratch="${scratch##*/}"
	mkdir -p "$decoy/$name" "$decoy/$scratch"
	deltas="$CHECKOUT_ROOT/$scratch.deltas.json"
	jq -cn '[{file:"lib/a.sh",summary:"s",decision:"d",rationale:"r",cells:"c"}]' >"$deltas"
	parent="$(CDPATH='' cd -- "$lib/.." && pwd -P)"

	local -a labels=(
		"findings-ledger.sh --schema"
		"convergence-ledger.sh --help"
		"run-gate.sh --help"
		"write-design-deltas.sh --help"
		"sourced gauntlet-common.sh"
		"sourced gate-bounded.sh"
		"resolve-plan.sh --repo-root <relative>"
		"write-design-deltas.sh --repo-root <relative> TMPDIR=<relative>"
	)
	for label in "${labels[@]}"; do
		case "$label" in
		"findings-ledger.sh --schema") cmd=(bash lib/findings-ledger.sh --schema) ;;
		"convergence-ledger.sh --help") cmd=(bash lib/convergence-ledger.sh --help) ;;
		"run-gate.sh --help") cmd=(bash lib/run-gate.sh --help) ;;
		"write-design-deltas.sh --help") cmd=(bash lib/write-design-deltas.sh --help) ;;
		"sourced gauntlet-common.sh") cmd=(bash -c '. lib/gauntlet-common.sh && printf "%s\n" "$GC_LIB_DIR"') ;;
		"sourced gate-bounded.sh") cmd=(bash -c '. lib/gate-bounded.sh && declare -F gauntlet_state_path_writable') ;;
		"resolve-plan.sh --repo-root <relative>") cmd=(bash "$lib/resolve-plan.sh" --repo-root "$name" --base HEAD --branch main) ;;
		"write-design-deltas.sh --repo-root <relative> TMPDIR=<relative>")
			cmd=(env TMPDIR="$scratch" bash "$lib/write-design-deltas.sh" --repo-root "$name" --sidecar-only)
			[[ "$lib" != */skein-codex/* ]] || cmd+=("seam-tripwire escalation is sidecar-only")
			[[ "$lib" != */plugins/skein/* ]] || cmd+=("seam-tripwire escalation is sidecar-only")
			cmd+=(--deltas "$deltas" --run-id r --target-key k)
			;;
		esac
		local dir="$parent"
		[[ "$label" != *"<relative>"* ]] || dir="$CHECKOUT_ROOT"
		assert_eq "$(cdpath_outcome "$dir" "$decoy:." "${cmd[@]}")" "$(cdpath_outcome "$dir" "" "${cmd[@]}")" "${p}CDPATH=<decoy>:. leaves '$label' unchanged"
	done
	assert_eq "$(cdpath_outcome "$parent" "$decoy:." bash lib/findings-ledger.sh --schema | head -1)" "rc=0" "${p}--schema still exits 0 under CDPATH"
	assert_eq "$(cdpath_outcome "$parent" "$decoy:." bash -c '. lib/gauntlet-common.sh && printf "%s\n" "$GC_LIB_DIR"' | sed -n 2p)" "out=$lib" "${p}GC_LIB_DIR is the real lib directory under CDPATH"

	bad=""
	for f in "$lib"/*.sh; do
		unset_line="$(grep -n '^unset CDPATH$' "$f" | head -1 | cut -d: -f1 || true)"
		while IFS=: read -r line text; do
			[[ "$text" =~ ^[[:space:]]*# ]] && continue
			[[ "$text" == *"CDPATH='' cd -- "* ]] && continue
			[[ -n "$unset_line" && "$line" -gt "$unset_line" ]] && continue
			bad+=" ${f##*/}:$line"
		done < <(grep -nE '(^|[(;&|[:space:]])cd[[:space:]]' "$f" || true)
	done
	assert_eq "$bad" "" "${p}every cd in lib/*.sh follows unset CDPATH or carries CDPATH=''"
}

# set_report PATH STATE — puts fixer-report.json into STATE. A fifo state
# leaves a background writer that would feed the reader `{}`, so a read never
# hangs and shows up as a finished writer.
set_report() {
	local path="$1" state="$2"
	rm -rf -- "$path"
	case "$state" in
	valid) printf '{"claimed":[]}\n' >"$path" ;;
	missing) ;;
	empty) : >"$path" ;;
	malformed) printf '{not json\n' >"$path" ;;
	array) printf '[{"claimed":[]}]\n' >"$path" ;;
	scalar) printf '7\n' >"$path" ;;
	two-objects) printf '{}\n{}\n' >"$path" ;;
	symlink) ln -s "$CHECKOUT_ROOT/outside-report.json" "$path" ;;
	dangling) ln -s "$CHECKOUT_ROOT/no-such-report.json" "$path" ;;
	directory) mkdir "$path" ;;
	unreadable) printf '{"claimed":[]}\n' >"$path" && chmod 000 "$path" ;;
	fifo)
		mkfifo "$path"
		(printf '{}\n' >"$path") &
		FIFO_WRITER=$!
		;;
	esac
}

# fixer_report_space LIB PREFIX — the derivation never depends on
# fixer-report.json: every state of it, in every round position, derives the
# golden file with exit 0 and empty stdout. A usable or missing report is
# silent; any other state warns once on stderr, naming its round.
fixer_report_space() {
	local lib="$1" p="$2" T L F R round state want bad=0 cells=0 read_fifo=0 states
	states="valid missing empty malformed array scalar two-objects symlink dangling directory fifo"
	[[ "$(id -u)" -eq 0 ]] || states+=" unreadable"
	printf '{"claimed":[]}\n' >"$CHECKOUT_ROOT/outside-report.json"
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	R="$T/.gauntlet/ledger"
	for round in 1 2 3; do
		for state in $states; do
			cells=$((cells + 1))
			FIFO_WRITER=""
			set_report "$R/round-$round/fixer-report.json" "$state"
			rm -f "$F"
			run_findings "$lib" --ledger "$L"
			if [[ -n "$FIFO_WRITER" ]]; then
				if kill -0 "$FIFO_WRITER" 2>/dev/null; then
					kill "$FIFO_WRITER" 2>/dev/null || true
				else
					read_fifo=$((read_fifo + 1))
				fi
				wait "$FIFO_WRITER" 2>/dev/null || true
			fi
			case "$state" in
			valid | missing) want="" ;;
			*) want="findings-ledger: warning: ignoring unusable fixer-report.json in round $round" ;;
			esac
			if [[ "$RC" -ne 0 || -n "$OUT" || "$ERR" != "$want" ]] ||
				[[ "$(jq -S . "$F" 2>/dev/null)" != "$(jq -S . "$FIXTURES/main/expected.findings.json")" ]]; then
				bad=$((bad + 1))
				echo "  fixer-report cell round=$round state=$state: rc=$RC out='$OUT' err='$ERR'"
			fi
			[[ "$state" != unreadable ]] || chmod 600 "$R/round-$round/fixer-report.json"
			set_report "$R/round-$round/fixer-report.json" valid
		done
	done
	assert_eq "$bad" "0" "${p}every fixer-report.json state in every round derives the golden file ($cells cells), warning only when unusable"
	assert_eq "$read_fifo" "0" "${p}a fixer-report.json FIFO is never opened"

	for round in 1 2 3; do set_report "$R/round-$round/fixer-report.json" malformed; done
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC" "0" "${p}unusable reports in every round still derive"
	assert_eq "$ERR" "$(printf 'findings-ledger: warning: ignoring unusable fixer-report.json in round %s\n' 1 2 3)" "${p}each unusable report warns once, naming its round"
	assert_eq "$(jq -S . "$F")" "$(jq -S . "$FIXTURES/main/expected.findings.json")" "${p}unusable reports in every round change no finding"
}

# table_footnote_space LIB PREFIX — --table adds the key-tracking footnote
# only when it qualifies a row: never for a fresh ledger or a run with no
# findings, always for untracked findings, never for a tracked run.
table_footnote_space() {
	local lib="$1" p="$2" T L note header
	note="Key tracking was unavailable. Only open and deferred statuses are shown."
	header="$(printf '%s\n' '| ID | Status | File | Summary |' '| --- | --- | --- | --- |')"

	T="$(new_empty_checkout)"
	L="$T/.gauntlet/fresh.json"
	"$lib/convergence-ledger.sh" --init --ledger "$L" --target "branch:fresh" >/dev/null
	run_findings "$lib" --ledger "$L"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$RC:$OUT" "0:$header" "${p}--table on a freshly initialised ledger prints the bare table, no footnote"

	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	jq 'del(.fixed_keys, .pending_claims) | .rounds |= map(del(.present_keys, .claimed_keys) | .quarantine_size = 0)' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	rm -rf "$T/.gauntlet/ledger"
	mkdir "$T/.gauntlet/ledger"
	run_findings "$lib" --ledger "$L"
	assert_eq "$RC:$(jq -c '[.tracking, (.findings | length)]' "${L%.json}.findings.json")" "0:[false,0]" "${p}an untracked ledger with rounds and no round files derives no findings"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$RC:$OUT" "0:$header" "${p}--table on rounds without findings prints no footnote"

	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	jq 'del(.fixed_keys, .pending_claims) | .rounds |= map(del(.present_keys, .claimed_keys))' "$L" >"$L.tmp" && mv "$L.tmp" "$L"
	run_findings "$lib" --ledger "$L"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$(grep -cxF "$note" <<<"$OUT")" "1" "${p}--table on untracked findings prints the footnote once"

	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	run_findings "$lib" --ledger "$L"
	run_findings "$lib" --table --ledger "$L"
	assert_eq "$(grep -cxF "$note" <<<"$OUT" || true)" "0" "${p}--table on a tracked run prints no footnote"
}

# tracked_outputs LIB PREFIX — a Git-tracked <stem>.findings.json is never
# replaced by the derivation or removed by --init --force.
tracked_outputs() {
	local lib="$1" p="$2" T L F before
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="$T/.gauntlet/ledger.findings.json"
	printf '{"tracked":true}\n' >"$F"
	git -C "$T" add -f -- .gauntlet/ledger.findings.json
	before="$(shasum -a 256 "$F")"
	run_findings "$lib" --ledger "$L"
	if [[ "$RC" -ne 0 && -z "$OUT" ]]; then pass "${p}a tracked findings output is refused"; else fail "${p}a tracked findings output was not refused (rc=$RC)"; fi
	assert_eq "$(shasum -a 256 "$F")" "$before" "${p}a tracked findings output is never replaced"

	T="$(new_empty_checkout)"
	L="$T/.gauntlet/ledger-tracked.json"
	F="$T/.gauntlet/ledger-tracked.findings.json"
	"$lib/convergence-ledger.sh" --init --ledger "$L" --target "branch:tracked" >/dev/null
	printf '{"tracked":true}\n' >"$F"
	git -C "$T" add -f -- .gauntlet/ledger-tracked.findings.json
	(cd "$T" && "$lib/convergence-ledger.sh" --init --force --ledger "$L" --target "branch:tracked") >"$SINK" 2>&1 || true
	if [[ -f "$F" ]]; then pass "${p}--init --force leaves a tracked <stem>.findings.json in place"; else fail "${p}--init --force removed a tracked <stem>.findings.json"; fi
	printf '<html></html>\n' >"${L%.json}.report.html"
	git -C "$T" add -f -- .gauntlet/ledger-tracked.report.html
	(cd "$T" && "$lib/convergence-ledger.sh" --init --force --ledger "$L" --target "branch:tracked") >"$SINK" 2>&1 || true
	if [[ -f "${L%.json}.report.html" ]]; then pass "${p}--init --force leaves a tracked <stem>.report.html in place"; else fail "${p}--init --force removed a tracked <stem>.report.html"; fi
}

# ledger_namespace_space LIB PREFIX — <stem>.findings.json is the output of
# ledger <stem>.json, and a case-insensitive volume opens one file for every
# spelling equal to it under case folding, so no mode of either script accepts
# any such spelling as a ledger, and neither publishing nor --init --force of
# <stem>.json can replace or remove a ledger. Cells: each suffix spelling in
# FINDINGS_SPELLINGS x {findings-ledger write, findings-ledger --table,
# convergence-ledger --init, --append, --last-decision, --run-dir,
# --bind-review-scope, --prepare-round}, then the publish and the forced init
# of the sibling ledger. The fold rule itself is checked over every letter
# case of the suffix in findings_name_space.
FI=$'\xef\xac\x81'
LONG_S=$'\xc5\xbf'
FINDINGS_SPELLINGS=(".findings.json" ".FINDINGS.json" ".Findings.json" ".findings.JSON" ".fInDiNgS.JsOn"
	".${FI}ndings.json" ".finding${LONG_S}.json" ".${FI}NDING${LONG_S}.JSON")
ledger_namespace_space() {
	local lib="$1" p="$2" T A B C suffix before rc args bad=0 spelled=0
	for suffix in "${FINDINGS_SPELLINGS[@]}"; do
		spelled=$((spelled + 1))
		T="$(new_empty_checkout)"
		A="$T/.gauntlet/ledger-demo.json"
		B="$T/.gauntlet/ledger-demo$suffix"
		C="${A%.json}.findings.json"
		(cd "$T" && "$lib/convergence-ledger.sh" --init --ledger "$A" --target "branch:a") >/dev/null
		jq -n '{schema_version: 2, target: "branch:b", cap: 10, k: 2, loop_counter: 0, rounds: []}' >"$B"
		before="$(shasum -a 256 <"$B")"
		run_findings "$lib" --ledger "$B"
		[[ "$RC" -eq 2 && -z "$OUT" ]] || { bad=$((bad + 1)) && echo "  findings-ledger write accepted $B (rc=$RC)"; }
		run_findings "$lib" --table --ledger "$B"
		[[ "$RC" -eq 2 && -z "$OUT" ]] || { bad=$((bad + 1)) && echo "  findings-ledger --table accepted $B (rc=$RC)"; }
		for args in "--init --force --target branch:b" "--target branch:b --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 --unresolved 0" \
			"--last-decision" "--run-dir" "--bind-review-scope --target branch:b --review-base a --review-head b --review-branch c" "--prepare-round 1"; do
			rc=0
			# shellcheck disable=SC2086  # $args is a fixed word list
			(cd "$T" && "$lib/convergence-ledger.sh" $args --ledger "$B") >"$SINK" 2>&1 || rc=$?
			if [[ "$rc" -ne 2 ]] || ! grep -qF 'cannot end in .findings.json' "$SINK"; then
				bad=$((bad + 1)) && echo "  convergence-ledger ${args%% *} did not refuse $B by name (rc=$rc): $(cat "$SINK")"
			fi
		done
		[[ ! -e "${B:0:${#B}-5}" ]] || { bad=$((bad + 1)) && echo "  a refused mode created a run directory for $B"; }
		[[ "$(shasum -a 256 <"$B")" == "$before" ]] || { bad=$((bad + 1)) && echo "  a refused mode changed $B"; }
		run_findings "$lib" --ledger "$A"
		[[ "$RC:$(jq -c 'has("findings")' "$C")" == "0:true" ]] || { bad=$((bad + 1)) && echo "  the publish for $A did not write $C (rc=$RC)"; }
		(cd "$T" && "$lib/convergence-ledger.sh" --init --force --ledger "$A" --target "branch:a") >/dev/null
		[[ ! -e "$C" ]] || { bad=$((bad + 1)) && echo "  --init --force left $C"; }
	done
	assert_eq "$bad" "0" "${p}every mode of both scripts refuses each of $spelled *.findings.json spellings, which never changes, and <stem>.json owns <stem>.findings.json"
	findings_name_space "$lib" "$p"
}

# findings_name_space LIB PREFIX — GC_JQ_FINDINGS_NAME holds for all 4096
# letter cases of `.findings.json`, each also with U+FB01 for its "fi" and
# U+017F for its "s", and rejects each case with the dot, a letter or the end
# changed; gc_is_findings_name follows it.
findings_name_space() {
	local lib="$1" p="$2" result=""
	result="$(
		# shellcheck source=plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh disable=SC1091
		. "$lib/gauntlet-common.sh"
		jq -nr "$GC_JQ_FINDINGS_NAME"'
			def cased($mask): [split("") | to_entries[] | if ($mask / pow(2; .key) | floor) % 2 == 1 then .value | ascii_upcase else .value end] | join("");
			[range(0; 4096) as $m | ("findingsjson" | cased($m)) as $c
				| ("." + $c[0:8] + "." + $c[8:12]) as $s
				| {yes: [$s, ("." + "\ufb01" + $s[3:]), ($s[0:8] + "\u017f" + $s[9:]), ("." + "\ufb01" + $s[3:8] + "\u017f" + $s[9:])],
				   no: [("-" + $s[1:]), ($s + "x"), ($s[0:8] + $s[9:]), ($s[0:13] + "x"), ($s[0:3] + "x" + $s[4:])]}]
			| [.[] | (.yes[] | ("ledger-x" + .) | select(findings_name | not)), (.no[] | ("ledger-x" + .) | select(findings_name))] as $bad
			| "\(length) \($bad | length) \($bad[0:3] | tojson)"'
		gc_is_findings_name "ledger-x.FINDINGS.json" && ! gc_is_findings_name "ledger-x.json" && echo wired
	)" || true
	assert_eq "$result" $'4096 0 []\nwired' "${p}GC_JQ_FINDINGS_NAME folds every letter case and U+FB01/U+017F spelling of .findings.json and nothing beside it"
}

# table_bidi_space LIB PREFIX — every bidi mark, embedding, override and
# isolate in each rendered field becomes a space; the code points beside those
# ranges pass through.
table_bidi_space() {
	local lib="$1" p="$2" T L F point char field bad=0 cells=0
	T="$(new_checkout main)"
	L="$T/.gauntlet/ledger.json"
	F="${L%.json}.findings.json"
	run_findings "$lib" --ledger "$L"
	# Decimal code points: U+061C, U+200E, U+200F, U+202A-U+202E, U+2066-U+2069,
	# then the neighbours U+061B, U+061D, U+200D, U+2010, U+2029, U+202F,
	# U+2065, U+206A.
	for point in 1564 8206 8207 8234 8235 8236 8237 8238 8294 8295 8296 8297 1563 1565 8205 8208 8233 8239 8293 8298; do
		char="$(jq -nr --argjson n "$point" '[$n] | implode')"
		for field in id status file summary; do
			cells=$((cells + 1))
			jq --arg f "$field" --arg c "$char" '.findings[0][$f] = "a\($c)b"' "$F" >"$F.tmp" && mv "$F.tmp" "$F"
			run_findings "$lib" --table --ledger "$L"
			case "$point" in
			1563 | 1565 | 8205 | 8208 | 8233 | 8239 | 8293 | 8298)
				[[ "$RC" -eq 0 && "$OUT" == *"| a${char}b |"* ]] || { bad=$((bad + 1)) && echo "  code point $point in $field did not pass through"; }
				;;
			*)
				[[ "$RC" -eq 0 && "$OUT" == *"| a b |"* && "$OUT" != *"$char"* ]] ||
					{ bad=$((bad + 1)) && echo "  code point $point in $field survived the table"; }
				;;
			esac
		done
	done
	assert_eq "$bad" "0" "${p}--table blanks every bidi control and keeps its neighbours over $cells cells"
}

run_suite claude "$CLAUDE_LIB"
run_suite codex "$CODEX_LIB"

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
