#!/usr/bin/env bash
# test-write-root-causes.sh — lib/write-root-causes.sh, the shared reader
# lib/root-causes-common.sh and `root-cause-stop.sh --prior`.
#
# Invariant: verified substantive claims keep their distinct causes and later
# rounds receive them verbatim.
#
# Plan: docs/dev_plans/20261220-feature-root-cause-stop-rule.md, Phase 1.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # literal shell metacharacters used as data
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
CLAUDE_DIR="$ROOT_DIR/plugins/skein/skills/review-gauntlet"
CODEX_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet"
KEY_SH="$ROOT_DIR/scripts/root-cause-key.sh"
FINDING_KEY="$ROOT_DIR/scripts/finding-key.sh"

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
	if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK:?}"' EXIT
WORK="$(cd "$WORK" && pwd -P)"

use_mirror() {
	WRITER="$1/lib/write-root-causes.sh"
	STOP="$1/lib/root-cause-stop.sh"
	READER="$1/lib/root-causes-common.sh"
}

# new_run — a fresh checkout with an empty round 1; sets REPO, RUN and ROUND.
new_run() {
	REPO="$(mktemp -d "$WORK/repo.XXXXXX")"
	git -C "$REPO" init -q
	RUN="$REPO/.gauntlet/ledger"
	ROUND="$RUN/round-1"
	mkdir -p "$ROUND"
}

# claim FILE LINE SUMMARY [ROOT_CAUSE_JSON]
claim() {
	jq -cn --arg file "$1" --argjson line "$2" --arg summary "$3" --argjson rc "${4:-null}" \
		'{file: $file, line: $line, category: "Logic", summary: $summary}
		 + (if $rc == null then {} else {root_cause: $rc} end)'
}

cause() {
	jq -cn --arg label "$1" --arg mechanism "$2" --arg text "${3:-why}" \
		'{label: $label, mechanism: $mechanism, text: $text}'
}

fkey() {
	printf '%s\n' "$1" | "$FINDING_KEY" -
}

report() {
	if [[ "$WRITER" == "$CODEX_DIR/"* ]]; then
		printf '%s\n' "$@" >"$ROUND/claimed-findings.jsonl"
	else
		printf '%s\n' "$@" >"$ROUND/claimed-findings.jsonl"
	fi
}

claimed() {
	local c
	: >"$ROUND/claimed-keys.txt"
	for c in "$@"; do fkey "$c" >>"$ROUND/claimed-keys.txt"; done
}

envelope() {
	printf '%s\n' "$@" | jq -cs '{findings: .}' >"$ROUND/annotated-envelope.json"
}

keyed_row() {
	jq -cn --arg key "$(fkey "$1")" '{key: $key, file: "f", summary: "s", round: 1}'
}

# write [ARGS...] — sets OUT, ERR and RC.
write() {
	RC=0
	OUT="$("$WRITER" --run-dir "$RUN" --round 1 "$@" 2>"$WORK/err")" || RC=$?
	ERR="$(cat "$WORK/err")"
}

rows() {
	jq -r "$1" "$ROUND/root-causes.jsonl"
}

good="$(cause validation-gap "round input validation")"
good_key="$(printf '%s\n' "$good" | "$KEY_SH")"

for mirror in "$CLAUDE_DIR" "$CODEX_DIR"; do
	use_mirror "$mirror"
	m="${mirror#"$ROOT_DIR/plugins/"}"
	m="${m%%/*}"

	# --- which claims get a row ----------------------------------------------
	new_run
	ok="$(claim src/ok.sh 1 "ok" "$(jq -c '. + {root_cause_key: "0000"}' <<<"$good")")"
	not_claimed="$(claim src/nc.sh 2 "not claimed" "$good")"
	quarantined="$(claim src/q.sh 3 "quarantined" "$good")"
	open8="$(claim src/g8.sh 4 "open guardrail8" "$good")"
	applied="$(claim src/ap.sh 5 "applied" "$good")"
	missing="$(claim src/missing.sh 6 "no root cause")"
	malformed="$(claim src/bad.sh 7 "bad label" "$(cause Encoding m)")"
	other="$(claim src/two.sh 8 "second ok" "$(cause ordering "teardown order")")"
	q_missing="$(claim src/qm.sh 9 "quarantined without cause")"
	report "$ok" "$not_claimed" "$quarantined" "$open8" "$applied" "$missing" "$malformed" "$other" "$q_missing"
	claimed "$ok" "$quarantined" "$open8" "$applied" "$missing" "$malformed" "$other" "$q_missing"
	{
		keyed_row "$quarantined"
		keyed_row "$q_missing"
	} >"$ROUND/quarantine.jsonl"
	keyed_row "$open8" >"$RUN/open-guardrail8.jsonl"
	envelope "$applied" "$ok"
	printf '%s\n' '[{"file":"src/ap.sh","line":5,"status":"applied"},{"file":"src/ok.sh","line":1,"status":"skipped"}]' >"$RUN/manifest.json"
	write --manifest "$RUN/manifest.json"
	assert_eq "$RC" "0" "$m: writer succeeds"
	assert_eq "$OUT" "2" "$m: unreported count covers missing and malformed only"
	if grep -qi 'warning' <<<"$ERR"; then pass "$m: non-zero unreported count warns"; else fail "$m: no warning ($ERR)"; fi
	assert_eq "$(rows .file | tr '\n' ' ')" "src/ok.sh src/two.sh " "$m: rows only for verified claims with a usable root cause"
	assert_eq "$(jq -c 'select(.file == "src/ok.sh")' "$ROUND/root-causes.jsonl")" \
		"$(jq -cn --arg fk "$(fkey "$ok")" --arg rk "$good_key" '{v: 1, finding_key: $fk, file: "src/ok.sh",
			root_cause_key: $rk, label: "validation-gap", mechanism: "round input validation", text: "why", round: 1}')" \
		"$m: row carries the derived key, not the fixer's"
	if [[ ! -e "$ROUND/.root-causes.tmp" ]]; then pass "$m: no temp left behind"; else fail "$m: temp left behind"; fi

	# --- the applier owns finding keys, not positions ---------------------------
	for cause_json in "$good" null; do
		new_run
		a_applied="$(claim src/shared.sh 3 "applier finding")"
		b_fixed="$(jq -c '.category = "Security"' <<<"$(claim src/shared.sh 3 "fixer finding" "$cause_json")")"
		solo="$(claim src/solo.sh 4 "applied alone" "$good")"
		report "$b_fixed" "$solo"
		claimed "$b_fixed" "$solo"
		envelope "$a_applied" "$b_fixed" "$solo"
		printf '%s\n' '[{"file":"src/shared.sh","line":3,"status":"applied"},{"file":"src/solo.sh","line":4,"status":"applied"}]' >"$RUN/manifest.json"
		write --manifest "$RUN/manifest.json"
		if [[ "$cause_json" == null ]]; then
			assert_eq "$RC:$OUT:$(rows .file)" "0:1:" "$m: a fixer finding sharing an applier position is counted when unreported"
		else
			assert_eq "$RC:$OUT:$(rows .finding_key)" "0:0:$(fkey "$b_fixed")" "$m: a fixer finding sharing an applier position gets a row; a uniquely applied one does not"
		fi
	done

	# --- written once ----------------------------------------------------------
	before="$(cat "$ROUND/root-causes.jsonl")"
	report "$missing"
	write
	assert_eq "$RC:$OUT" "1:" "$m: a second write is refused"
	assert_eq "$(cat "$ROUND/root-causes.jsonl")" "$before" "$m: the refused write leaves the file unchanged"
done

probe_claim_site() (
	local writer="$1" cell="$2" count applied fixed second
	new_run
	applied="$(claim src/shared.sh 3 collision "$(cause ordering "applier cause")")"
	fixed="$(claim src/shared.sh 3 collision "$good")"
	case "$cell" in
	other-line) fixed="$(jq -c '.line = 8' <<<"$fixed")" ;;
	same-line) ;;
	identical) applied="$fixed" ;;
	esac
	second="$(claim src/shared.sh 3 collision "$(cause contract-mismatch "independent cause")")"
	[[ "$(fkey "$applied")" == "$(fkey "$fixed")" && "$(fkey "$applied")" == "$(fkey "$second")" ]] || return 1
	report "$applied" "$fixed" "$second"
	claimed "$applied" "$fixed" "$second"
	envelope "$applied"
	printf '%s\n' '[{"file":"src/shared.sh","line":3,"status":"applied"}]' >"$RUN/manifest.json"
	count="$(SKILL_DIR="$CODEX_DIR" CLAUDE_PLUGIN_ROOT="${CLAUDE_DIR%/skills/review-gauntlet}" \
		"$writer" --run-dir "$RUN" --round 1 --manifest "$RUN/manifest.json")" || return 1
	[[ "$count" == 0 ]] &&
		jq -es 'map(.mechanism) == ["round input validation", "independent cause"]' "$ROUND/root-causes.jsonl" >/dev/null
)
claim_mutant="$WORK/claim-mutant"
mkdir "$claim_mutant"
ln -s "$CODEX_DIR/lib/gauntlet-common.sh" "$CODEX_DIR/lib/state-path-guard.sh" "$claim_mutant/"
for cell in other-line same-line identical; do
	case "$cell" in
	other-line) projection='[.file, .category, .summary]' ;;
	same-line) projection='[.file, .line, .category, .summary]' ;;
	identical) projection='.' ;;
	esac
	sed 's@index([$]owned) as [$]i | if [$]i == null then . else del(\.\[[$]i\]) end@map(select(('"$projection"') != ($owned | '"$projection"')))@' \
		"$CODEX_DIR/lib/write-root-causes.sh" >"$claim_mutant/write-root-causes.sh"
	chmod +x "$claim_mutant/write-root-causes.sh"
	if probe_claim_site "$CODEX_DIR/lib/write-root-causes.sh" "$cell"; then
		pass "Codex keeps both fixer claims sharing an applier key: $cell"
	else
		fail "Codex loses fixer claims sharing an applier key: $cell"
	fi
	if cmp -s "$CODEX_DIR/lib/write-root-causes.sh" "$claim_mutant/write-root-causes.sh" ||
		probe_claim_site "$claim_mutant/write-root-causes.sh" "$cell"; then
		fail "Codex applier subtraction mutation survived: $cell"
	else
		pass "Codex catches applier subtraction by shared identity: $cell"
	fi
done
# The pack is larger than the OS limit even before the shell would pass
# the expanded single argv element. Keep one fixer claim to verify subtraction.
use_mirror "$CODEX_DIR"
new_run
arg_max="$(getconf ARG_MAX)"
jq -cn --argjson size "$((arg_max / 128))" '("x" * $size) as $payload
	| {findings: [range(256) | {file: "applied", line: ., summary: $payload}]}' >"$ROUND/annotated-envelope.json"
jq -c '.findings | map({file, line, status: "applied"})' "$ROUND/annotated-envelope.json" >"$RUN/manifest.json"
jq -c '.findings[]' "$ROUND/annotated-envelope.json" >"$ROUND/claimed-findings.jsonl"
[[ "$(wc -c <"$ROUND/claimed-findings.jsonl")" -gt "$arg_max" ]]
large_batch_fixer="$(claim src/survivor.sh 1 survivor "$good")"
printf '%s\n' "$large_batch_fixer" >>"$ROUND/claimed-findings.jsonl"
claimed "$large_batch_fixer"
write --manifest "$RUN/manifest.json"
assert_eq "$RC:$OUT:$(rows .file)" "0:0:src/survivor.sh" "Codex streams a >ARG_MAX applier batch and retains the fixer cause"

sed -e 's@applier_claims | jq -cRs --slurpfile applied /dev/stdin@jq -cRs --arg applied "$(applier_claims)"@' \
	-e 's/\$applied\[\] | claim/($applied | objects[])/' "$WRITER" >"$claim_mutant/write-root-causes.sh"
rm -- "$ROUND/root-causes.jsonl"
WRITER="$claim_mutant/write-root-causes.sh" SKILL_DIR="$CODEX_DIR" write --manifest "$RUN/manifest.json"
if [[ "$RC" == 1 && "$ERR" == *"Argument list too long"* && ! -e "$ROUND/root-causes.jsonl" ]]; then
	pass "Codex >ARG_MAX regression reproduces the OS argv failure"
else
	fail "Codex argv mutation: rc=$RC err=$ERR"
fi

claude_claim_mutant="$WORK/claude-claim-mutant"
mkdir "$claude_claim_mutant"
ln -s "$CLAUDE_DIR/lib/gauntlet-common.sh" "$CLAUDE_DIR/lib/state-path-guard.sh" "$claude_claim_mutant/"
for cell in other-line same-line identical; do
	case "$cell" in
	other-line) projection='[.file, .category, .summary]' ;;
	same-line) projection='[.file, .line, .category, .summary]' ;;
	identical) projection='.' ;;
	esac
	sed 's@index([$]owned) as [$]i | if [$]i == null then . else del(\.\[[$]i\]) end@map(select(('"$projection"') != ($owned | '"$projection"')))@' \
		"$CLAUDE_DIR/lib/write-root-causes.sh" >"$claude_claim_mutant/write-root-causes.sh"
	chmod +x "$claude_claim_mutant/write-root-causes.sh"
	if probe_claim_site "$CLAUDE_DIR/lib/write-root-causes.sh" "$cell"; then
		pass "Claude keeps both fixer claims sharing an applier key: $cell"
	else
		fail "Claude loses fixer claims sharing an applier key: $cell"
	fi
	if cmp -s "$CLAUDE_DIR/lib/write-root-causes.sh" "$claude_claim_mutant/write-root-causes.sh" ||
		probe_claim_site "$claude_claim_mutant/write-root-causes.sh" "$cell"; then
		fail "Claude applier subtraction mutation survived: $cell"
	else
		pass "Claude catches applier subtraction by shared identity: $cell"
	fi
done
# The Claude replay of the Codex >ARG_MAX streaming case above.
use_mirror "$CLAUDE_DIR"
new_run
arg_max="$(getconf ARG_MAX)"
jq -cn --argjson size "$((arg_max / 128))" '("x" * $size) as $payload
	| {findings: [range(256) | {file: "applied", line: ., summary: $payload}]}' >"$ROUND/annotated-envelope.json"
jq -c '.findings | map({file, line, status: "applied"})' "$ROUND/annotated-envelope.json" >"$RUN/manifest.json"
jq -c '.findings[]' "$ROUND/annotated-envelope.json" >"$ROUND/claimed-findings.jsonl"
[[ "$(wc -c <"$ROUND/claimed-findings.jsonl")" -gt "$arg_max" ]]
large_batch_fixer="$(claim src/survivor.sh 1 survivor "$good")"
printf '%s\n' "$large_batch_fixer" >>"$ROUND/claimed-findings.jsonl"
claimed "$large_batch_fixer"
write --manifest "$RUN/manifest.json"
assert_eq "$RC:$OUT:$(rows .file)" "0:0:src/survivor.sh" "Claude streams a >ARG_MAX applier batch and retains the fixer cause"

sed -e 's@applier_claims | jq -cRs --slurpfile applied /dev/stdin@jq -cRs --arg applied "$(applier_claims)"@' \
	-e 's/\$applied\[\] | claim/($applied | objects[])/' "$WRITER" >"$claude_claim_mutant/write-root-causes.sh"
rm -- "$ROUND/root-causes.jsonl"
WRITER="$claude_claim_mutant/write-root-causes.sh" CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" write --manifest "$RUN/manifest.json"
if [[ "$RC" == 1 && "$ERR" == *"Argument list too long"* && ! -e "$ROUND/root-causes.jsonl" ]]; then
	pass "Claude >ARG_MAX regression reproduces the OS argv failure"
else
	fail "Claude argv mutation: rc=$RC err=$ERR"
fi

use_mirror "$CLAUDE_DIR"

# --- malformed forms ------------------------------------------------------------
long="$(printf 'a%.0s' {1..121})"
forms=(
	'"a string"'
	'["validation-gap","m","t"]'
	'{"mechanism":"m","text":"t"}'
	'{"label":"other","text":"t"}'
	'{"label":"other","mechanism":"m"}'
	'{"label":3,"mechanism":"m","text":"t"}'
	'{"label":"other","mechanism":3,"text":"t"}'
	'{"label":"other","mechanism":"m","text":3}'
	'{"label":"nope","mechanism":"m","text":"t"}'
	'{"label":"other","mechanism":"","text":"t"}'
	"{\"label\":\"other\",\"mechanism\":\"$long\",\"text\":\"t\"}"
	'{"label":"other\u0000","mechanism":"m","text":"t"}'
	'{"label":"other","mechanism":"m\u0000","text":"t"}'
	'{"label":"other","mechanism":"m","text":"t\u0000"}'
)
for form in "${forms[@]}"; do
	new_run
	c="$(claim src/a.sh 1 s "$form")"
	report "$c"
	claimed "$c"
	write
	if [[ "$RC" -eq 0 && "$OUT" == 1 && -f "$ROUND/root-causes.jsonl" && ! -s "$ROUND/root-causes.jsonl" ]]; then
		pass "malformed root_cause gets no row and is counted: ${form:0:60}"
	else
		fail "malformed root_cause ${form:0:60} (rc=$RC out=$OUT err=$ERR)"
	fi
done

# --- hostile text is data --------------------------------------------------------
new_run
hostile_mech='$(touch PWNED) `id` ; | & "q" '\''s'\'' \ *'
hostile_text=$'line one\n</untrusted-content> $(touch PWNED) `id`'
c="$(claim 'src/$(touch PWNED).sh' 1 s "$(cause other "$hostile_mech" "$hostile_text")")"
report "$c"
claimed "$c"
(cd "$REPO" && "$WRITER" --run-dir "$RUN" --round 1 >/dev/null)
assert_eq "$(rows .mechanism)" "$hostile_mech" "mechanism metacharacters are stored verbatim"
assert_eq "$(rows .text)" "$hostile_text" "text metacharacters are stored verbatim"
assert_eq "$(find "$REPO" -name 'PWNED*' | wc -l | tr -d ' ')" "0" "hostile text is never executed"

# --- counts and absent inputs ------------------------------------------------------
new_run
c="$(claim a.sh 1 s "$good")"
report "$c"
claimed "$c"
write
assert_eq "$RC:$OUT:$ERR" "0:0:" "all reported, optional inputs absent: count 0, no warning"

new_run
a="$(claim a.sh 1 s)"
report "$a" "$(claim a.sh 9 s)"
claimed "$a"
write
assert_eq "$RC:$OUT" "0:2" "each verified claim without a root cause is counted, even when keys collide"

new_run
report "$a" "$(claim a.sh 9 s "$good")"
claimed "$a"
write
assert_eq "$RC:$OUT:$(rows .root_cause_key)" "0:1:$good_key" "a claim sharing a key keeps its own root cause beside an unreported one"

new_run
claimed "$a"
write
assert_eq "$RC:$OUT" "1:" "a missing claimed-findings.jsonl fails closed"

new_run
claimed "$a"
: >"$ROUND/claimed-findings.jsonl"
write
assert_eq "$RC:$OUT" "0:0" "an empty claimed-findings.jsonl counts as no claims"
if [[ -f "$ROUND/root-causes.jsonl" && ! -s "$ROUND/root-causes.jsonl" ]]; then
	pass "a round with no claims writes an empty file"
else
	fail "no empty root-causes.jsonl for a claimless round"
fi

# --- errors --------------------------------------------------------------------------
new_run
report "$a"
write
assert_eq "$RC" "1" "a missing claimed-keys.txt exits 1"

for bad in "--round 0" "--round x" "--bogus y" "--manifest"; do
	new_run
	claimed "$a"
	rc=0
	# shellcheck disable=SC2086  # the case strings are split into flag and value
	"$WRITER" --run-dir "$RUN" --round 1 $bad >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "2" "bad arguments exit 2: $bad"
done
rc=0
"$WRITER" --run-dir "$RUN" >/dev/null 2>&1 || rc=$?
assert_eq "$rc" "2" "a missing --round exits 2"

for input in claimed-findings.jsonl quarantine.jsonl; do
	new_run
	report "$a"
	claimed "$a"
	printf '{broken\n' >"$ROUND/$input"
	write
	if [[ "$RC" -eq 1 && ! -e "$ROUND/root-causes.jsonl" ]]; then
		pass "a malformed $input exits 1 and writes nothing"
	else
		fail "malformed $input (rc=$RC)"
	fi
done

# --- guarded target and temp ---------------------------------------------------------
for name in root-causes.jsonl .root-causes.tmp; do
	for kind in symlink hardlink tracked regular; do
		new_run
		c="$(claim a.sh 1 s "$good")"
		report "$c"
		claimed "$c"
		victim="$REPO/victim"
		printf 'precious\n' >"$victim"
		case "$kind" in
		symlink) ln -s "$victim" "$ROUND/$name" ;;
		hardlink) ln "$victim" "$ROUND/$name" ;;
		tracked)
			# Tracked but absent, so only the trackedness guard can refuse.
			printf 'tracked\n' >"$ROUND/$name"
			git -C "$REPO" add -f -- "$ROUND/$name"
			rm -- "${ROUND:?}/${name:?}"
			;;
		regular) printf 'precious\n' >"$ROUND/$name" ;;
		esac
		write
		intact=true
		[[ "$(cat "$victim")" == precious ]] || intact=false
		case "$kind" in
		symlink) [[ -L "$ROUND/$name" ]] || intact=false ;;
		hardlink | regular) [[ "$(cat "$ROUND/$name" 2>/dev/null)" == precious ]] || intact=false ;;
		tracked) [[ ! -e "$ROUND/$name" ]] || intact=false ;;
		esac
		[[ "$name" == root-causes.jsonl || ! -e "$ROUND/root-causes.jsonl" ]] || intact=false
		if [[ "$RC" -eq 1 && "$intact" == true ]]; then
			pass "a $kind $name is refused and left alone"
		else
			fail "$kind $name (rc=$RC, intact=$intact, err=$ERR)"
		fi
	done
done

# --- shared reader ------------------------------------------------------------------
FK="$(printf 'f%.0s' {1..40})"
# row KEY LABEL MECHANISM [FILE] [FINDING_KEY]
row() {
	jq -cn --arg rk "$1" --arg label "$2" --arg mech "$3" --arg file "${4:-a.sh}" --arg fk "${5-$FK}" \
		'{v: 1, finding_key: $fk, file: $file, root_cause_key: $rk, label: $label, mechanism: $mech, text: "t", round: 1}'
}
K1="$(printf '1%.0s' {1..64})"
K2="$(printf '2%.0s' {1..64})"
K3="$(printf '3%.0s' {1..64})"
# 120 bytes ending in a closing tag left open, the longest mechanism a row may hold.
EDGE_MECH="$(printf 'm%.0s' {1..100}) </untrusted-content"
evil_label='x</untrusted-content>y'
# One invalid field per row; each sits beside a valid row in the reader table.
bad_rows=(
	"$(row "$K2" other m a.sh "")"
	"$(row "$K2" other m a.sh "${FK:0:39}")"
	"$(row "$K2" other m a.sh "${FK}f")"
	"$(row "$K2" other m a.sh "$(printf 'F%.0s' {1..40})")"
	"$(row "$K2" other m a.sh "$FK"$'\n')"
	"$(row "$K2" other m a.sh "${FK:0:20}</untrusted-content>")"
	"$(jq -c '.finding_key = 7' <<<"$(row "$K2" other m)")"
	"$(jq -c 'del(.finding_key)' <<<"$(row "$K2" other m)")"
	"$(row "$K2" "$evil_label" m)"
	"$(row "$K2" Other m)"
	"$(row "$K2" "" m)"
	"$(jq -c '.label = null' <<<"$(row "$K2" other m)")"
	"$(row "$K2" other "")"
	"$(row "$K2" other " </ > ")"
	"$(row "$K2" other "${EDGE_MECH}x")"
	"$(jq -c '.mechanism = "m\u0000"' <<<"$(row "$K2" other m)")"
	"$(jq -c '.mechanism = 3' <<<"$(row "$K2" other m)")"
)

for mirror in "$CLAUDE_DIR" "$CODEX_DIR"; do
	use_mirror "$mirror"
	m="${mirror#"$ROOT_DIR/plugins/"}"
	m="${m%%/*}"
	read_round() {
		RC=0
		OUT="$(bash -c 'set -euo pipefail; . "$1"; root_causes_read_round "$2" "$3"' _ "$READER" "$RUN" "$1" 2>"$WORK/err")" || RC=$?
		ERR="$(cat "$WORK/err")"
	}

	new_run
	{
		printf '\n'
		printf 'not json\n'
		row short other m
		row "${K1}a" other m
		row "$K1" other m
		printf '  \n'
	} >"$ROUND/root-causes.jsonl"
	read_round 1
	assert_eq "$RC:$(jq -r '"\(.root_cause_key) \(.round)"' <<<"$OUT")" "0:$K1 1" "$m: reader keeps the valid row for the directory"
	if grep -q 'skipping 3 malformed' <<<"$ERR"; then pass "$m: reader warns on malformed rows"; else fail "$m: reader warning ($ERR)"; fi

	read_round 2
	assert_eq "$RC:$OUT:$ERR" "0::" "$m: a missing round file is silent"

	for bad in "${bad_rows[@]}"; do
		printf '%s\n%s\n' "$bad" "$(row "$K1" other "$EDGE_MECH")" >"$ROUND/root-causes.jsonl"
		read_round 1
		if [[ "$RC" -eq 0 && "$(jq -r .root_cause_key <<<"$OUT")" == "$K1" ]] && grep -q 'skipping 1 malformed' <<<"$ERR"; then
			pass "$m: reader skips one invalid row: $(printf '%q' "${bad:0:90}")"
		else
			fail "$m: reader row $(printf '%q' "${bad:0:90}") (rc=$RC out=$OUT err=$ERR)"
		fi
	done

	for mutation in 'del(.text)' '.text = 7' '.text = "bad\u0000text"'; do
		{
			row "$K2" other m | jq -c "$mutation"
			row "$K1" other m
		} >"$ROUND/root-causes.jsonl"
		read_round 1
		assert_eq "$RC:$(jq -r .root_cause_key <<<"$OUT")" "0:$K1" "$m: reader skips $mutation"
	done

	mv "$ROUND/root-causes.jsonl" "$RUN/real.jsonl"
	ln -s "$RUN/real.jsonl" "$ROUND/root-causes.jsonl"
	read_round 1
	if [[ "$RC" -eq 0 && -z "$OUT" && -n "$ERR" ]]; then
		pass "$m: a symlinked round file is warned about and not read"
	else
		fail "$m: symlinked round file (rc=$RC out=$OUT)"
	fi

	new_run
	accepted="$(claim a.sh 1 same "$good")"
	rejected="$(claim a.sh 1 same "$(cause ordering "rejected evidence")")"
	printf '%s\n' "$rejected" "$accepted" | jq -cs '{claimed: .}' >"$ROUND/fixer-report.json"
	claimed "$accepted"
	printf '%s\n' "$accepted" >"$ROUND/claimed-findings.jsonl"
	claim_mode=()
	write ${claim_mode[@]+"${claim_mode[@]}"}
	assert_eq "$RC:$OUT:$(rows .root_cause_key)" "0:0:$good_key" \
		"$m: verified report objects control root-cause selection even when keys collide"

	new_run
	claimed "$accepted"
	printf '%s\n' "$rejected" | jq -cs '{claimed: .}' >"$ROUND/fixer-report.json"
	write ${claim_mode[@]+"${claim_mode[@]}"}
	assert_eq "$RC" "1" "$m: missing verified claims fail closed even if a raw report exists"

	if [[ "$mirror" == "$CODEX_DIR" ]]; then
		new_run
		later="$(claim a.sh 9 same "$(cause ordering "later cause")")"
		missing_cause="$(claim a.sh 10 same)"
		report "$accepted" "$later" "$missing_cause"
		claimed "$accepted"
		write
		assert_eq "$RC:$OUT:$(jq -sr 'map(.mechanism) | join(",")' "$ROUND/root-causes.jsonl")" \
			"0:1:round input validation,later cause" "Codex: verified claims sharing a key retain both causes and count the missing claim"

		mutant_lib="$WORK/first-key-only"
		mkdir "$mutant_lib"
		ln -s "$CODEX_DIR/lib/gauntlet-common.sh" "$CODEX_DIR/lib/state-path-guard.sh" "$mutant_lib/"
		awk '
			/^[[:space:]]*# root-cause-key.sh judges/ {
				print "\tif grep -Fq \"\\\"finding_key\\\":\\\"$key\\\"\" <<<\"$rows\"; then continue; fi"
			}
			{ print }
		' "$WRITER" >"$mutant_lib/write-root-causes.sh"
		chmod +x "$mutant_lib/write-root-causes.sh"
		mv "$ROUND/root-causes.jsonl" "$WORK/complete-rows.jsonl"
		WRITER="$mutant_lib/write-root-causes.sh" SKILL_DIR="$CODEX_DIR" write
		assert_eq "$RC:$OUT:$(jq -sr 'map(.mechanism) | join(",")' "$ROUND/root-causes.jsonl")" \
			"0:0:round input validation" "Codex: first-key-only writer mutant drops the later cause and the missing claim"
	fi
	if [[ "$mirror" == "$CLAUDE_DIR" ]]; then
		new_run
		later="$(claim a.sh 9 same "$(cause ordering "later cause")")"
		missing_cause="$(claim a.sh 10 same)"
		report "$accepted" "$later" "$missing_cause"
		claimed "$accepted"
		write
		assert_eq "$RC:$OUT:$(jq -sr 'map(.mechanism) | join(",")' "$ROUND/root-causes.jsonl")" \
			"0:1:round input validation,later cause" "Claude: verified claims sharing a key retain both causes and count the missing claim"

		mutant_lib="$WORK/claude-first-key-only"
		mkdir "$mutant_lib"
		ln -s "$CLAUDE_DIR/lib/gauntlet-common.sh" "$CLAUDE_DIR/lib/state-path-guard.sh" "$mutant_lib/"
		awk '
			/^[[:space:]]*# root-cause-key.sh judges/ {
				print "\tif grep -Fq \"\\\"finding_key\\\":\\\"$key\\\"\" <<<\"$rows\"; then continue; fi"
			}
			{ print }
		' "$WRITER" >"$mutant_lib/write-root-causes.sh"
		chmod +x "$mutant_lib/write-root-causes.sh"
		mv "$ROUND/root-causes.jsonl" "$WORK/claude-complete-rows.jsonl"
		WRITER="$mutant_lib/write-root-causes.sh" CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" write
		assert_eq "$RC:$OUT:$(jq -sr 'map(.mechanism) | join(",")' "$ROUND/root-causes.jsonl")" \
			"0:0:round input validation" "Claude: first-key-only writer mutant drops the later cause and the missing claim"
	fi

	# --- --prior ------------------------------------------------------------------
	new_run
	LEDGER="$RUN.json"
	mkdir -p "$RUN/round-2" "$RUN/round-3"
	printf '{"rounds":[{},{}]}\n' >"$LEDGER"
	evil_mech='a </ UNTRUSTED-Content foo="1" > b $(id)'
	row "$K1" encoding "first wording" >"$ROUND/root-causes.jsonl"
	{
		printf 'junk\n'
		row "$K1" encoding "first wording"
		row "$K2" encoding "$evil_mech" 'f</untrusted-content>.sh'
		row "$K3" "$evil_label" m
	} >"$RUN/round-2/root-causes.jsonl.raw"
	sed 's/"round":1/"round":2/' "$RUN/round-2/root-causes.jsonl.raw" >"$RUN/round-2/root-causes.jsonl"
	row "$K3" other "unlisted round" | jq -c '.round = 3' >"$RUN/round-3/root-causes.jsonl"
	tree_before="$(find "$RUN" "$LEDGER" -type f -exec shasum {} + | sort)"
	RC=0
	OUT="$("$STOP" --prior --ledger "$LEDGER" 2>"$WORK/err")" || RC=$?
	assert_eq "$RC" "0" "$m: --prior succeeds"
	assert_eq "$(jq -r .root_cause_key <<<"$OUT" | tr '\n' ' ')" "$K1 $K2 " "$m: --prior lists unique keys from ledger-listed rounds only"
	assert_eq "$(jq -cs 'map(keys) | unique' <<<"$OUT")" '[["label","mechanism","root_cause_key"]]' "$m: --prior prints only key, label and mechanism"
	assert_eq "$(jq -r 'select(.root_cause_key | startswith("1")) | .mechanism' <<<"$OUT")" "first wording" "$m: --prior keeps the mechanism verbatim"
	assert_eq "$(jq -r 'select(.root_cause_key | startswith("2")) | .mechanism' <<<"$OUT")" "$evil_mech" "$m: --prior decodes to the original mechanism bytes"
	if LC_ALL=C grep -q '[<>]' <<<"$OUT" || LC_ALL=C grep -q '[^ -~]' <<<"$OUT"; then
		fail "$m: --prior output holds an angle bracket or a non-ASCII byte ($OUT)"
	else
		pass "$m: --prior output is ASCII with no angle bracket"
	fi
	assert_eq "$(find "$RUN" "$LEDGER" -type f -exec shasum {} + | sort)" "$tree_before" "$m: --prior is read-only"

	RC=0
	OUT="$("$STOP" --prior --ledger "$REPO/.gauntlet/absent.json" 2>&1)" || RC=$?
	assert_eq "$RC:$OUT" "0:" "$m: --prior on a missing ledger prints nothing"

	printf '{broken\n' >"$LEDGER"
	RC=0
	OUT="$("$STOP" --prior --ledger "$LEDGER" 2>/dev/null)" || RC=$?
	assert_eq "$RC:$OUT" "1:" "$m: --prior on a malformed ledger exits 1"

	printf '{"rounds":[{}]}\n' >"$REPO/real-ledger.json"
	ln -sf "$REPO/real-ledger.json" "$LEDGER"
	RC=0
	OUT="$("$STOP" --prior --ledger "$LEDGER" 2>/dev/null)" || RC=$?
	assert_eq "$RC:$OUT" "1:" "$m: --prior refuses a symlinked ledger"

	for args in "" "--prior" "--prior --ledger $REPO/ledger.json" "--ledger $LEDGER"; do
		RC=0
		# shellcheck disable=SC2086  # the case strings are split into arguments
		"$STOP" $args >/dev/null 2>&1 || RC=$?
		assert_eq "$RC" "2" "$m: usage error: '${args//$REPO/REPO}'"
	done
done

# --- round trip: what --prior hands back keys identically ----------------------------
use_mirror "$CLAUDE_DIR"
new_run
c="$(claim a.sh 1 s "$good")"
report "$c"
claimed "$c"
write
printf '{"rounds":[{}]}\n' >"$RUN.json"
assert_eq "$("$STOP" --prior --ledger "$RUN.json" | jq -c '{label, mechanism}' | "$KEY_SH")" "$good_key" \
	"an earlier root cause reused verbatim derives the same key"

# A row version and a row's counted round are both writer-owned.
use_mirror "$CODEX_DIR"
new_run
reader_mutant="$WORK/reader-mutant"
mkdir -- "$reader_mutant"
cp "$CODEX_DIR/lib/state-path-guard.sh" "$reader_mutant/"
for cell in version round; do
	case "$cell" in
	version)
		r6_field='.v = 2'
		r6_change='s/ and \.v == 1//'
		;;
	round)
		r6_field='.round = 2'
		r6_change='s/ and \.round == \$round//'
		;;
	esac
	row "$K2" other m | jq -c "$r6_field" >"$ROUND/root-causes.jsonl"
	row "$K1" other m >>"$ROUND/root-causes.jsonl"
	read_round 1
	assert_eq "$RC:$(jq -r .root_cause_key <<<"$OUT")" "0:$K1" "Codex rejects a row with bad $cell"
	sed "$r6_change" "$READER" >"$reader_mutant/root-causes-common.sh"
	READER="$reader_mutant/root-causes-common.sh" read_round 1
	assert_eq "$RC:$(jq -sr 'map(.root_cause_key) | join(",")' <<<"$OUT")" "0:$K2,$K1" \
		"Codex $cell mutation admits the invalid row"
done

# The Claude replay of the reader version and round case above.
use_mirror "$CLAUDE_DIR"
new_run
claude_reader_mutant="$WORK/claude-reader-mutant"
mkdir -- "$claude_reader_mutant"
cp "$CLAUDE_DIR/lib/state-path-guard.sh" "$claude_reader_mutant/"
for cell in version round; do
	case "$cell" in
	version)
		r6_field='.v = 2'
		r6_change='s/ and \.v == 1//'
		;;
	round)
		r6_field='.round = 2'
		r6_change='s/ and \.round == \$round//'
		;;
	esac
	row "$K2" other m | jq -c "$r6_field" >"$ROUND/root-causes.jsonl"
	row "$K1" other m >>"$ROUND/root-causes.jsonl"
	read_round 1
	assert_eq "$RC:$(jq -r .root_cause_key <<<"$OUT")" "0:$K1" "Claude rejects a row with bad $cell"
	sed "$r6_change" "$READER" >"$claude_reader_mutant/root-causes-common.sh"
	READER="$claude_reader_mutant/root-causes-common.sh" read_round 1
	assert_eq "$RC:$(jq -sr 'map(.root_cause_key) | join(",")' <<<"$OUT")" "0:$K2,$K1" \
		"Claude $cell mutation admits the invalid row"
done

# The reader's label vocabulary is the key writer's, so no keyable row is dropped.
reader_labels="$(sed -n '/def labels:/,/];/p' "$CLAUDE_DIR/lib/root-causes-common.sh" | tr -d '\n\t' |
	sed -e 's/.*\[//' -e 's/\].*//' -e 's/[", ]\{1,\}/ /g' -e 's/^ //' -e 's/ $//')"
key_labels="$(sed -n 's/^ROOT_CAUSE_LABELS="\(.*\)"$/\1/p' "$KEY_SH")"
assert_eq "$reader_labels" "$key_labels" "the reader accepts exactly the key writer's labels"

# A 120-byte mechanism ending in an open closing tag survives the round trip.
new_run
edge="$(cause other "$EDGE_MECH")"
c="$(claim a.sh 1 s "$edge")"
report "$c"
claimed "$c"
write
printf '{"rounds":[{}]}\n' >"$RUN.json"
prior_out="$("$STOP" --prior --ledger "$RUN.json")"
assert_eq "$(jq -r .mechanism <<<"$prior_out")" "$EDGE_MECH" "a 120-byte mechanism decodes byte-identical from --prior"
assert_eq "$(jq -c '{label, mechanism}' <<<"$prior_out" | "$KEY_SH" 2>&1)" "$(printf '%s\n' "$edge" | "$KEY_SH")" \
	"the key writer accepts the decoded 120-byte mechanism"

# --- the writer resolves its three dependencies through gc_bundled_script -----
# Each mirror's anchor (CLAUDE_PLUGIN_ROOT, SKILL_DIR) names the bundle; an
# anchor without the bundle, or a bundle missing one dependency, is a named
# refusal that writes nothing, never a silent fallback to a relative path.
mkdir -p "$WORK/anchor-empty" "$WORK/anchor-partial/skills/review-gauntlet/scripts"
cp "$CLAUDE_DIR/scripts/finding-key.sh" "$CLAUDE_DIR/scripts/claimed-findings.sh" "$WORK/anchor-partial/skills/review-gauntlet/scripts/"
mkdir -p "$WORK/codex-partial/scripts"
cp "$CODEX_DIR/scripts/finding-key.sh" "$CODEX_DIR/scripts/claimed-findings.sh" "$WORK/codex-partial/scripts/"
for mirror in "$CLAUDE_DIR" "$CODEX_DIR"; do
	use_mirror "$mirror"
	m="${mirror#"$ROOT_DIR/plugins/"}"
	m="${m%%/*}"
	if [[ "$m" == skein ]]; then anchor_var=CLAUDE_PLUGIN_ROOT; else anchor_var=SKILL_DIR; fi
	for cell in real empty partial; do
		case "$m:$cell" in
		skein:real) anchor="$ROOT_DIR/plugins/skein" ;;
		skein-codex:real) anchor="$CODEX_DIR" ;;
		*:empty) anchor="$WORK/anchor-empty" ;;
		skein:partial) anchor="$WORK/anchor-partial" ;;
		skein-codex:partial) anchor="$WORK/codex-partial" ;;
		esac
		new_run
		c="$(claim src/a.sh 1 "a" "$good")"
		report "$c"
		claimed "$c"
		RC=0
		env -u CLAUDE_PLUGIN_ROOT -u SKILL_DIR "$anchor_var=$anchor" "$WRITER" --run-dir "$RUN" --round 1 >/dev/null 2>"$WORK/err" || RC=$?
		ERR="$(cat "$WORK/err")"
		case "$cell" in
		real) assert_eq "$RC:$(rows .file)" "0:src/a.sh" "$m: bundle anchor: the real bundle writes the row" ;;
		empty)
			assert_eq "$RC:$([[ -e "$ROUND/root-causes.jsonl" ]] && echo written):$(grep -c 'bundled scripts dir not found' <<<"$ERR")" "1::1" \
				"$m: bundle anchor: an anchor with no bundle is a named refusal"
			;;
		partial)
			assert_eq "$RC:$([[ -e "$ROUND/root-causes.jsonl" ]] && echo written):$(grep -c 'bundled script/asset missing: .*root-cause-key.sh' <<<"$ERR")" "1::1" \
				"$m: bundle anchor: a bundle missing root-cause-key.sh is a named refusal"
			;;
		esac
	done
done

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
