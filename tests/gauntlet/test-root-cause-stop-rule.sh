#!/usr/bin/env bash
# test-root-cause-stop-rule.sh — lib/root-cause-stop.sh: the stop rule, its
# stop record and the post-triage-stop helpers, over hand-built run dirs.
#
# Invariant: a key recurring in two counted rounds always ends the loop; triage
# fixes it unless a human decision is needed; a retired key that recurs
# escalates; an escalated stop leaves only through --reopen or
# --resolve --as waived; an interrupted triage escalates.
#
# Plan: docs/dev_plans/20261220-feature-root-cause-stop-rule.md, Phase 3.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # literal shell metacharacters used as data
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
CLAUDE_LIB="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib"
CODEX_LIB="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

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

K1="$(printf '1%.0s' {1..64})"
K2="$(printf '2%.0s' {1..64})"
K3="$(printf '3%.0s' {1..64})"
NO_OID="0000000000000000000000000000000000000000"
digits308="$(printf '9%.0s' {1..308})"
digits309="${digits308}9"
K1_EDGE="$(jq -cn --arg m "$(printf 'm%.0s' {1..100}) </untrusted-content" '{label: "ordering", mechanism: $m}' |
	"$ROOT_DIR/scripts/root-cause-key.sh")"

use_mirror() {
	STOP="$1/root-cause-stop.sh"
	LEDGER_SH="$1/convergence-ledger.sh"
}

# new_run — a checkout that does not ignore .gauntlet, with a fresh ledger.
new_run() {
	local stem="${1:-ledger}"
	REPO="$(mktemp -d "$WORK/repo.XXXXXX")"
	git -C "$REPO" init -q
	git -C "$REPO" config commit.gpgsign false
	git -C "$REPO" config core.hooksPath .git/hooks
	printf 'base\n' >"$REPO/tracked.txt"
	git -C "$REPO" add tracked.txt
	git -C "$REPO" commit -qm base
	LEDGER="$REPO/.gauntlet/$stem.json"
	RUN="$REPO/.gauntlet/$stem"
	STOP_FILE="$RUN/root-cause-stop.json"
	# K1's report and temp at stop round 2, as --write-triage-report names them.
	report="$RUN/round-2/triage-report-${K1:0:12}.json"
	report_tmp="$RUN/round-2/.triage-report-${K1:0:12}.tmp"
	mkdir -p "$RUN"
	(cd "$REPO" && "$LEDGER_SH" --init --ledger "$LEDGER" --target t >/dev/null)
}

stop_lock_path() { printf '%s/.root-cause-stop.lock/%s' "${1%/*}" "${1##*/}"; }

head_oid() { git -C "$REPO" rev-parse HEAD; }

commit_file() {
	printf '%s\n' "${2:-$1}" >>"$REPO/$1"
	git -C "$REPO" add -- "$1"
	git -C "$REPO" commit -qm "$1"
}

# fk FILE — the 40-hex finding key the fixtures give FILE.
fk() { printf '%s' "$1" | shasum | cut -c1-40; }

# row KEY [FILE] [LABEL] [MECHANISM] [FINDING_KEY]
row() {
	local file="${2:-a.sh}"
	jq -cn --arg rk "$1" --arg file "$file" --arg label "${3:-ordering}" --arg mech "${4:-teardown order}" \
		--arg fk "${5:-$(fk "$file")}" \
		'{v: 1, finding_key: $fk, file: $file, root_cause_key: $rk, label: $label, mechanism: $mech, text: "t", round: 99}'
}

branch() { git -C "$REPO" symbolic-ref --short HEAD; }

round_count() { jq '.rounds | length' "$LEDGER"; }

# write_round N ROW... — the round directory only, no ledger row.
write_round() {
	local n="$1"
	shift
	mkdir -p "$RUN/round-$n"
	: >"$RUN/round-$n/root-causes.jsonl"
	[[ $# -eq 0 ]] || printf '%s\n' "$@" | jq -Rr --argjson round "$n" '
		. as $line | try (fromjson | if type == "object" then .round = $round else . end | tojson) catch $line
	' >"$RUN/round-$n/root-causes.jsonl"
}

# ledger_row [COUNT] — a falling count keeps the decision non-terminal.
ledger_row() {
	local count="${1:-$((20 - $(round_count)))}" local_tally=1
	[[ "$count" -gt 0 ]] || local_tally=0
	(cd "$REPO" && "$LEDGER_SH" --ledger "$LEDGER" --target t --count "$count" --structural 0 \
		--local "$local_tally" --pass-type full --quarantine 0 >/dev/null)
}

# add_round ROW... — the next ledger-listed round, with a committed oids.json.
add_round() {
	local n start end
	n=$(($(round_count) + 1))
	write_round "$n" "$@"
	start="$(head_oid)"
	commit_file tracked.txt "round $n"
	end="$(head_oid)"
	oids "$n" "$start" "$end"
	ledger_row
}

oids() {
	jq -n --arg s "$2" --arg e "$3" '{start_oid: $s, end_oid: (if $e == "" then null else $e end)}' \
		>"$RUN/round-$1/oids.json"
}

# run ARGS... — sets OUT, ERR, RC.
test_shell=(bash)
run() {
	run_stop "$STOP" "$@"
}

run_stop() {
	local script="$1"
	shift
	RC=0
	OUT="$("${test_shell[@]}" "$script" "$@" --ledger "$LEDGER" 2>"$WORK/err")" || RC=$?
	ERR="$(cat "$WORK/err")"
}

ok() {
	run "$@"
	[[ "$RC" -eq 0 ]] || fail "$m: expected success: $* (rc=$RC err=$ERR)"
}

file_hash() { if [[ -e "$1" ]]; then shasum <"$1"; else echo absent; fi; }
stop_hash() { file_hash "$STOP_FILE"; }
tree_hash() { find "$REPO/.gauntlet" -type f -exec shasum {} + | sort; }
field() { jq -r ".stops[-1].$1" "$STOP_FILE"; }

# refused LABEL ARGS... — exit 1 and a byte-identical record.
refused() {
	local label="$1" before
	shift
	before="$(stop_hash)"
	run "$@"
	if [[ "$RC" -eq 1 && "$(stop_hash)" == "$before" ]]; then
		pass "$m: refused: $label"
	else
		fail "$m: $label (rc=$RC, record changed=$([[ "$(stop_hash)" == "$before" ]] && echo no || echo yes), err=$ERR)"
	fi
}

# pending — rounds 1 and 2 share K1 and the stop is recorded.
pending() {
	new_run
	record_pending_rounds
}

record_pending_rounds() {
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	ok --record --head-oid "$(head_oid)"
}

approve_triage_paths() {
	local index="$RUN/approval-index"
	GIT_INDEX_FILE="$index" git -C "$REPO" read-tree HEAD
	GIT_INDEX_FILE="$index" git -C "$REPO" --literal-pathspecs add \
		--pathspec-from-file="$RUN/verified-paths" --pathspec-file-nul
	expected_tree="$(GIT_INDEX_FILE="$index" git -C "$REPO" write-tree)"
	rm -f -- "$index"
}

invoke_commit_triage() {
	run_stop "$1" --commit-triage --paths-file "$RUN/verified-paths" --expected-tree "$expected_tree" <"$RUN/message"
}

prepare_verified_fix() {
	if [[ -f "$STOP_FILE" ]] && jq -e '.stops[-1] | .status == "pending_triage" and has("triage_start_oid")' "$STOP_FILE" >/dev/null; then
		ok --write-triage-report --round 2 <<<'{}'
	fi
	printf '%s\0' tracked.txt >"$RUN/verified-paths"
	printf 'triage fix\n' >"$RUN/message"
	printf 'fix\n' >>"$REPO/tracked.txt"
	approve_triage_paths
}

refuse_fixer_close() {
	local label="$1"
	refused "$label" --commit-triage --paths-file "$RUN/verified-paths" --expected-tree "$expected_tree" <"$RUN/message"
}

triage_commit() {
	ok --begin-triage --start-oid "$(head_oid)"
	prepare_verified_fix
	invoke_commit_triage "$STOP"
	[[ "$RC" -eq 0 ]] || fail "$m: expected fixer close (rc=$RC err=$ERR)"
}

for lib in "$CLAUDE_LIB" "$CODEX_LIB"; do
	use_mirror "$lib"
	m="${lib#"$ROOT_DIR/plugins/"}"
	m="${m%%/*}"

	# --- what fires -----------------------------------------------------------
	for second in 2 3; do
		new_run
		add_round "$(row "$K1" z.sh ordering "first wording")"
		[[ "$second" -eq 2 ]] || add_round "$(row "$K2")"
		add_round "$(row "$K1" a.sh)" "$(row "$K1" z.sh)"
		ok --check
		assert_eq "$(jq -c '{key, label, mechanism, rounds, files, other_keys}' <<<"$OUT")" \
			"$(jq -cn --arg k "$K1" --argjson r "$second" '{key: $k, label: "ordering", mechanism: "first wording", rounds: [1, $r], files: ["a.sh", "z.sh"], other_keys: []}')" \
			"$m: a key in rounds 1 and $second fires with the whole cluster"
		assert_eq "$(jq -c '.findings | sort_by(.round, .file)' <<<"$OUT")" \
			"$(jq -cn --argjson r "$second" --arg a "$(fk a.sh)" --arg z "$(fk z.sh)" '[{finding_key: $z, file: "z.sh", round: 1}, {finding_key: $a, file: "a.sh", round: $r}, {finding_key: $z, file: "z.sh", round: $r}]')" \
			"$m: the cluster lists finding_key, file and round (rounds 1 and $second)"
		before="$(tree_hash)"
		ok --check
		assert_eq "$(tree_hash)" "$before" "$m: --check writes nothing"
	done

	new_run
	add_round "$(row "$K1" a.sh)" "$(row "$K1" b.sh)"
	add_round "$(row "$K2")"
	ok --check
	assert_eq "$OUT" "none" "$m: a key in one round only, twice, does not fire"
	refused "--record with nothing to record" --record --head-oid "$(head_oid)"

	new_run
	add_round "$(row "$K1")"
	write_round 2 "$(row "$K1")"
	ok --check
	assert_eq "$OUT" "none" "$m: a round directory the ledger does not list is not counted"

	new_run
	add_round "$(row "$K1")"
	add_round
	rm -- "${RUN:?}/round-2/root-causes.jsonl"
	ok --check
	assert_eq "$RC:$OUT:$ERR" "0:none:" "$m: a missing round file means no keys and no error"

	new_run
	add_round "$(row "$K1")"
	add_round "" "not json" "$(row "$K1")"
	ok --check
	assert_eq "$(jq -c .rounds <<<"$OUT")" "[1,2]" "$m: --check skips blank and malformed rows and keeps the valid one"
	mv "$RUN/round-2/root-causes.jsonl" "$RUN/real.jsonl"
	ln -s "$RUN/real.jsonl" "$RUN/round-2/root-causes.jsonl"
	ok --check
	assert_eq "$OUT" "none" "$m: a symlinked round file is not read"

	new_run
	add_round "$(row "$K1")"
	write_round 2 "$(row "$K1")"
	ledger_row 0
	ok --check
	assert_eq "$OUT" "none" "$m: a terminal ledger decision wins over a recurring key"
	refused "--record on a terminal ledger" --record --head-oid "$(head_oid)"
	ok --clusters
	assert_eq "$OUT" "" "$m: a recurrence that never fired is not listed"

	new_run
	add_round "$(row "$K2")" "$(row "$K3")"
	add_round "$(row "$K3")" "$(row "$K2")"
	ok --check
	assert_eq "$(jq -c '[.key, .other_keys]' <<<"$OUT")" "[\"$K2\",[\"$K3\"]]" "$m: two recurring keys report the lowest and list the rest"

	# --- the record and its transitions ---------------------------------------
	pending
	assert_eq "$(jq -c . <<<"$OUT")" "{\"key\":\"$K1\",\"status\":\"pending_triage\"}" "$m: --record prints key and status"
	assert_eq "$(jq -r .v "$STOP_FILE"):$(field status):$(field stop_round):$(field stop_head_oid):$(field stop_branch)" \
		"1:pending_triage:2:$(head_oid):$(branch)" "$m: --record writes pending_triage, stop_round, stop_head_oid and stop_branch"
	assert_eq "$(field 'cluster.files | join(",")')" "a.sh" "$m: --record stores the recomputed cluster"
	refused "--record on an open pending_triage stop" --record --head-oid "$(head_oid)"
	refused "--reopen on pending_triage" --reopen
	refused "--resolve on pending_triage" --resolve --as waived
	prepare_verified_fix
	refuse_fixer_close "--commit-triage before --begin-triage"
	git -C "$REPO" cat-file blob HEAD:tracked.txt >"$REPO/tracked.txt"

	ok --begin-triage --start-oid "$(head_oid)"
	assert_eq "$(field status):$(field triage_start_oid)" "pending_triage:$(head_oid)" "$m: --begin-triage records triage_start_oid"
	refused "a second --begin-triage" --begin-triage --start-oid "$(head_oid)"
	refused "--record on a begun stop" --record --head-oid "$(head_oid)"
	refused "--reopen on a begun stop" --reopen
	refused "--resolve on a begun stop" --resolve --as waived
	refused "--mark-triaged --path redesign after --begin-triage" --mark-triaged --commit "$(head_oid)" --path redesign

	ok --escalate --reason interrupted_triage
	assert_eq "$(field status):$(field escalation_reason)" "escalated:interrupted_triage" "$m: an interrupted triage escalates"
	refused "--record on an escalated stop" --record --head-oid "$(head_oid)"
	refused "--begin-triage on escalated" --begin-triage --start-oid "$(head_oid)"
	refused "--escalate on escalated" --escalate --reason needs_input
	prepare_verified_fix
	refuse_fixer_close "--commit-triage on escalated"
	git -C "$REPO" cat-file blob HEAD:tracked.txt >"$REPO/tracked.txt"
	refused "--mark-triaged --path redesign on escalated" --mark-triaged --commit "$(head_oid)" --path redesign
	before="$(stop_hash)"
	run --resolve --as triaged
	assert_eq "$RC:$(stop_hash)" "2:$before" "$m: --resolve --as triaged is not an exit"

	printf 'dirt\n' >>"$REPO/tracked.txt"
	refused "--reopen on a modified tree" --reopen
	if grep -Eqi 'commit or discard' <<<"$ERR"; then pass "$m: --reopen says commit or discard"; else fail "$m: --reopen message ($ERR)"; fi
	git -C "$REPO" checkout -q -- tracked.txt
	printf 'dirt\n' >"$REPO/untracked.txt"
	refused "--reopen with an untracked file" --reopen
	rm -- "${REPO:?}/untracked.txt"
	if [[ -n "$(git -C "$REPO" status --porcelain -- .gauntlet)" ]]; then
		pass "$m: the fixture does not ignore .gauntlet"
	else
		fail "$m: .gauntlet is ignored, so the clean-tree cells prove nothing"
	fi
	ok --reopen
	assert_eq "$(field status):$(field reopened):$(field triage_start_oid)" "pending_triage:true:null" \
		"$m: --reopen returns to pending_triage and clears triage_start_oid"

	oids 2 "$NO_OID" ""
	ok --begin-triage --start-oid "$(head_oid)"
	assert_eq "$(field triage_start_oid)" "$(head_oid)" "$m: a reopened stop begins triage with a null end_oid"

	ok --escalate --reason missing_evidence
	ok --resolve --as waived
	assert_eq "$(field status):$(field triage_round)" "waived:2" "$m: --resolve records waived and triage_round"

	# closed stops accept no mutator, waived and triaged alike
	for closed in waived triaged; do
		if [[ "$closed" == triaged ]]; then
			pending
			triage_commit
			assert_eq "$(field status):$(field triage_path):$(field triage_commit):$(field triage_round)" \
				"triaged:fixer:$(head_oid):2" "$m: --commit-triage records path, commit and triage_round"
		fi
		refused "--begin-triage on $closed" --begin-triage --start-oid "$(head_oid)"
		refused "--escalate on $closed" --escalate --reason needs_input
		prepare_verified_fix
		refuse_fixer_close "--commit-triage on $closed"
		refused "--reopen on $closed" --reopen
		refused "--resolve on $closed" --resolve --as waived
		refused "--record of a retired key with no recurrence" --record --head-oid "$(head_oid)"
	done

	# with no stop at all
	new_run
	add_round "$(row "$K1")"
	refused "--begin-triage with no stop" --begin-triage --start-oid "$(head_oid)"
	refused "--escalate with no stop" --escalate --reason needs_input
	prepare_verified_fix
	refuse_fixer_close "--commit-triage with no stop"
	refused "--reopen with no stop" --reopen
	refused "--resolve with no stop" --resolve --as waived

	# every escalation reason is accepted
	for reason in needs_input stop_round_uncommitted dirty_tree retired_key interrupted_triage missing_evidence redesign_ci_unverified; do
		pending
		ok --escalate --reason "$reason"
		assert_eq "$(field escalation_reason)" "$reason" "$m: escalation reason $reason"
	done

	# --- one open stop only ---------------------------------------------------
	pending
	add_round "$(row "$K2")"
	add_round "$(row "$K2")"
	refused "--record while a stop for a different key is open" --record --head-oid "$(head_oid)"

	for st in pending_triage escalated; do
		jq --arg k "$K3" --arg st "$st" '.stops[0].status = $st | .stops += [.stops[0] | .key = $k]' \
			"$STOP_FILE" >"$STOP_FILE.new"
		mv "$STOP_FILE.new" "$STOP_FILE"
		if [[ "$st" == pending_triage ]]; then
			refused "--begin-triage with two open stops" --begin-triage --start-oid "$(head_oid)"
			refused "--escalate with two open stops" --escalate --reason needs_input
			refused "--mark-triaged with two open stops" --mark-triaged --commit "$(head_oid)" --path redesign
		else
			refused "--reopen with two open stops" --reopen
			refused "--resolve with two open stops" --resolve --as waived
		fi
		jq '.stops |= .[0:1]' "$STOP_FILE" >"$STOP_FILE.new"
		mv "$STOP_FILE.new" "$STOP_FILE"
	done

	# --- --begin-triage entry checks ------------------------------------------
	pending
	refused "--begin-triage with O not HEAD" --begin-triage --start-oid "$(git -C "$REPO" rev-parse HEAD~1)"
	if grep -q 'HEAD' <<<"$ERR"; then pass "$m: names the HEAD check"; else fail "$m: HEAD check message ($ERR)"; fi
	printf 'dirt\n' >>"$REPO/tracked.txt"
	refused "--begin-triage on a modified tree" --begin-triage --start-oid "$(head_oid)"
	if grep -qi 'clean' <<<"$ERR"; then pass "$m: names the clean-tree check"; else fail "$m: tree check message ($ERR)"; fi
	git -C "$REPO" checkout -q -- tracked.txt
	printf 'dirt\n' >"$REPO/untracked.txt"
	refused "--begin-triage with an untracked file" --begin-triage --start-oid "$(head_oid)"
	rm -- "${REPO:?}/untracked.txt"
	oids 2 "$NO_OID" ""
	refused "--begin-triage with a null end_oid" --begin-triage --start-oid "$(head_oid)"
	if grep -q 'end_oid' <<<"$ERR"; then pass "$m: names the end_oid check"; else fail "$m: end_oid message ($ERR)"; fi
	rm -- "${RUN:?}/round-2/oids.json"
	refused "--begin-triage with no oids.json" --begin-triage --start-oid "$(head_oid)"

	# --- --mark-triaged commit checks -----------------------------------------

	pending
	end="$(head_oid)"
	round_start="$(git -C "$REPO" rev-parse HEAD~1)"
	commit_file tracked.txt later
	refused "redesign commit that is not end_oid" --mark-triaged --commit "$(head_oid)" --path redesign
	refused "redesign commit that is not a commit" --mark-triaged --commit "$NO_OID" --path redesign
	oids 2 "$end" "$end"
	refused "redesign with nothing committed (end_oid equals start_oid)" --mark-triaged --commit "$end" --path redesign
	orphan="$(git -C "$REPO" commit-tree -m orphan "$(git -C "$REPO" rev-parse 'HEAD^{tree}')")"
	oids 2 "$round_start" "$orphan"
	refused "redesign commit that is not an ancestor of HEAD" --mark-triaged --commit "$orphan" --path redesign
	pending
	end="$(head_oid)"
	round_start="$(git -C "$REPO" rev-parse HEAD~1)"
	oids 2 "$round_start" "$end"
	ok --mark-triaged --commit "$end" --path redesign
	assert_eq "$(field status):$(field triage_path):$(field triage_commit)" "triaged:redesign:$end" \
		"$m: the redesign path retires the key with the round's end_oid"

	# --- retired keys ----------------------------------------------------------
	for how in triaged waived; do
		pending
		if [[ "$how" == triaged ]]; then
			triage_commit
		else
			ok --escalate --reason needs_input
			ok --resolve --as waived
		fi
		ok --check
		assert_eq "$OUT" "none" "$m: rounds up to a $how stop no longer count"
		add_round "$(row "$K1")"
		ok --check
		assert_eq "$(jq -c '[.key, .rounds]' <<<"$OUT")" "[\"$K1\",[3]]" "$m: one recurrence after $how fires"
		ok --record --head-oid "$(head_oid)"
		assert_eq "$(field status):$(field escalation_reason):$(field stop_round)" "escalated:retired_key:3" \
			"$m: a retired key ($how) that recurs is recorded escalated"
		ok --resolve --as waived
		ok --check
		assert_eq "$OUT" "none" "$m: the latest triage_round governs after $how"
		add_round "$(row "$K2")"
		add_round "$(row "$K2")"
		ok --check
		assert_eq "$(jq -r .key <<<"$OUT")" "$K2" "$m: a new key still fires normally after $how"
	done

	# --- --clusters ------------------------------------------------------------
	new_run
	before="$(tree_hash)"
	ok --clusters
	assert_eq "$OUT:$ERR:$(tree_hash)" "::$before" "$m: --clusters with no stop file prints nothing and writes nothing"
	pending
	ok --escalate --reason needs_input
	ok --clusters
	assert_eq "$(jq -c . <<<"$OUT")" \
		"{\"key\":\"$K1\",\"label\":\"ordering\",\"mechanism\":\"teardown order\",\"rounds\":[1,2],\"status\":\"escalated\"}" \
		"$m: --clusters lists an escalated stop"
	ok --resolve --as waived
	add_round "$(row "$K2")"
	add_round "$(row "$K2")"
	ok --record --head-oid "$(head_oid)"
	ledger_row 0
	before="$(tree_hash)"
	ok --clusters
	assert_eq "$(jq -r '"\(.key[0:1]) \(.status)"' <<<"$OUT" | tr '\n' ',')" "1 waived,2 pending_triage," \
		"$m: --clusters lists every entry in order, after a terminal decision too"
	ok --show --key "$K1"
	assert_eq "$(jq -c 'keys' <<<"$OUT")" '["files","findings","key","label","mechanism","rounds"]' "$m: --show prints the cluster shape"
	assert_eq "$(tree_hash)" "$before" "$m: --clusters and --show write nothing"
	refused "--show of an unrecorded key" --show --key "$K3"

	# --- prompt transport: ASCII JSON that decodes to the stored bytes --------
	# The readers' contract: output never holds `<`, `>` or a non-ASCII byte,
	# and decoding it gives back every stored value byte for byte.
	transport_ok() {
		if LC_ALL=C grep -q '[<>]' <<<"$OUT" || LC_ALL=C grep -q '[^ -~]' <<<"$OUT"; then return 1; fi
		[[ -n "$OUT" ]]
	}
	edge="$(printf 'm%.0s' {1..100}) </untrusted-content"
	hostile_file='f</untrusted-content>$(touch PWNED).sh'
	for mech in "$edge" 'x </untrusted-content> $(touch PWNED) `id`' $'x <\xe2\x80\x8b/untrusted-content>' \
		$'x \xef\xbc\x9c/untrusted-content\xef\xbc\x9e' $'x <\n/ UNTRUSTED-Content foo="1"\t'; do
		new_run
		add_round "$(row "$K1" "$hostile_file" ordering "$mech")"
		add_round "$(row "$K1" "$hostile_file" ordering "$mech")"
		ok --record --head-oid "$(head_oid)"
		bad=""
		for mode in --prior --check --clusters --show; do
			if [[ "$mode" == --show ]]; then ok --show --key "$K1"; else ok "$mode"; fi
			transport_ok || bad="$bad $mode(raw)"
			[[ "$(jq -r .mechanism <<<"$OUT")" == "$mech" ]] || bad="$bad $mode(mechanism)"
			case "$mode" in
			--check | --show)
				[[ "$(jq -r '.files[0], .findings[0].file' <<<"$OUT")" == "$hostile_file"$'\n'"$hostile_file" ]] ||
					bad="$bad $mode(file)"
				;;
			esac
		done
		assert_eq "$bad" "" "$m: transport round-trips in every mode: $(printf '%q' "${mech:0:40}")"
		assert_eq "$(field 'cluster.mechanism')" "$mech" "$m: the record keeps the mechanism as data: $(printf '%q' "${mech:0:40}")"
		assert_eq "$(find "$REPO" -name 'PWNED*' | wc -l | tr -d ' ')" "0" "$m: hostile text is never executed"
	done
	# A stored mechanism of exactly 120 bytes stays keyable after decoding.
	new_run
	add_round "$(row "$K1" a.sh ordering "$edge")"
	ok --prior
	assert_eq "$(jq -c '{label, mechanism}' <<<"$OUT" | "$ROOT_DIR/scripts/root-cause-key.sh" 2>&1)" "$K1_EDGE" \
		"$m: the key writer accepts the decoded 120-byte mechanism"

	# A persisted cluster is printed through the same transport, label and
	# finding_key included, though the row reader never admits such a label.
	new_run
	add_round
	hostile='a|b</untrusted-content $(touch PWNED)'
	jq -cn --arg k "$K1" --arg h "$hostile" '{v: 1, stops: [{key: $k, status: "escalated", stop_round: 1,
		escalation_reason: "needs_input", cluster: {key: $k, label: $h, mechanism: $h, rounds: [1],
		findings: [{finding_key: $h, file: $h, round: 1}], files: [$h]}}]}' >"$STOP_FILE"
	ok --clusters
	assert_eq "$(transport_ok && jq -r '.label, .mechanism' <<<"$OUT")" "$hostile"$'\n'"$hostile" \
		"$m: --clusters carries a persisted hostile label as data"
	ok --show --key "$K1"
	assert_eq "$(transport_ok && jq -r '.label, .findings[0].finding_key, .files[0]' <<<"$OUT")" \
		"$hostile"$'\n'"$hostile"$'\n'"$hostile" "$m: --show carries a persisted hostile label and finding_key as data"

	# --- state file guards ------------------------------------------------------
	pending
	mv "$STOP_FILE" "$RUN/real-stop.json"
	ln -s "$RUN/real-stop.json" "$STOP_FILE"
	for mode in "--check" "--clusters" "--show --key $K1" "--escalate --reason needs_input"; do
		# shellcheck disable=SC2086  # the case strings are split into arguments
		refused "symlinked stop file: ${mode%% *}" $mode
	done

	new_run
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	mv "$LEDGER" "$REPO/.gauntlet/real-ledger.json"
	ln -s "$REPO/.gauntlet/real-ledger.json" "$LEDGER"
	for mode in "--check" "--record --head-oid $(head_oid)" "--show --key $K1"; do
		# shellcheck disable=SC2086  # the case strings are split into arguments
		refused "symlinked ledger: ${mode%% *}" $mode
	done

	for name in root-cause-stop.json .root-cause-stop.tmp; do
		for kind in symlink hardlink tracked regular; do
			# A pre-existing regular stop file is the record itself.
			[[ "$name:$kind" != root-cause-stop.json:regular ]] || continue
			new_run
			add_round "$(row "$K1")"
			add_round "$(row "$K1")"
			victim="$REPO/victim"
			printf '{"v":1,"stops":[]}\n' >"$victim"
			case "$kind" in
			symlink) ln -s "$victim" "$RUN/$name" ;;
			hardlink) ln "$victim" "$RUN/$name" ;;
			tracked)
				printf '{"v":1,"stops":[]}\n' >"$RUN/$name"
				git -C "$REPO" add -f -- "$RUN/$name"
				;;
			regular) printf '{"v":1,"stops":[]}\n' >"$RUN/$name" ;;
			esac
			run --record --head-oid "$(head_oid)"
			assert_eq "$RC:$(cat "$victim"):$(cat "$RUN/$name")" '1:{"v":1,"stops":[]}:{"v":1,"stops":[]}' \
				"$m: --record refuses a $kind $name and leaves it alone"
		done
	done

	# --- resume: the stop outlives the reviewed head ---------------------------
	new_run
	# review_scope names another branch: the stop-answer path never compares it.
	jq --arg h "$(head_oid)" '.review_scope = {base_oid: $h, head_oid: $h, branch: "not-the-stop-branch"}' "$LEDGER" >"$LEDGER.new"
	mv "$LEDGER.new" "$LEDGER"
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	ok --record --head-oid "$(head_oid)"
	commit_file tracked.txt "moved after the stop"
	ok --show --key "$K1"
	ok --escalate --reason interrupted_triage
	ok --reopen
	triage_commit
	assert_eq "$(field status)" "triaged" "$m: a stop is answerable after HEAD moved past review_scope.head_oid"
	(cd "$REPO" && "$LEDGER_SH" --mark-epoch --ledger "$LEDGER")
	assert_eq "$(jq .epoch_floor "$LEDGER")" "3" "$m: a triaged stop at the last round gets epoch_floor"
	before="$(shasum <"$LEDGER")"
	(cd "$REPO" && "$LEDGER_SH" --mark-epoch --ledger "$LEDGER")
	assert_eq "$(shasum <"$LEDGER")" "$before" "$m: rerunning --mark-epoch leaves the ledger byte-identical"

	# --- --scope-check ----------------------------------------------------------
	new_run
	add_round
	plan="$REPO/plan.md"
	cat >"$plan" <<'PLAN'
# Task
## Context
`ctx/only.sh`
## Requirements
- `req/only.sh`
### Files to Modify
- `lib/exact.sh`: first token; see `lib/later.sh`
* `lib/star.sh`
- **NOT modified:** `lib/notmodified.sh`
- `dir/`
- `lib/foo`
```
- `fenced/bullet.sh`
**Impl files:** `fenced/impl.sh`
```
- `lib/after-fence.sh`
#### Detail
- `lib/after-h4.sh`
## Notes
- `lib/after-section.sh`
~~~
### Files to Modify
- `fenced/heading.sh`
~~~
  ### Files to Modify
- `lib/indented.sh`
**Impl files:** `lib/impl-outside-phase.sh`
### New Files to Create
- `new/file.sh`
### Phase 1: Plain
**Impl files:** impl/bare.sh, impl/second.sh
### Phase 2b: Ticked
**Impl files:** `impl/tick.sh, impl/tick2.sh`
PLAN

	# scope PLAN FILES_JSON [KEY]
	scope() {
		jq -cn --arg k "$K1" --arg closed "$K2" --argjson files "$2" \
			'{v: 1, stops: [
				{key: $closed, cluster: {files: $files}, status: "triaged", stop_round: 1, triage_round: 1,
				 triage_commit: ($closed[:40]), triage_path: "fixer"},
				{key: $k, cluster: {files: $files}, status: "pending_triage", stop_round: 1}]}' >"$STOP_FILE"
		run --scope-check --key "${3:-$K1}" --plan "$1"
	}
	# expect_scope in_scope|needs_input LABEL PLAN FILES_JSON
	expect_scope() {
		scope "$3" "$4"
		local got="${OUT%%:*}"
		[[ "$OUT" != needs_input:\ ?* ]] || got=needs_input
		assert_eq "$RC:$got" "0:$1" "$m: scope: $2"
	}

	for f in lib/exact.sh lib/star.sh lib/foo dir/deep/x.sh lib/after-fence.sh lib/after-h4.sh new/file.sh \
		impl/bare.sh impl/second.sh impl/tick.sh impl/tick2.sh; do
		expect_scope in_scope "$f" "$plan" "[\"$f\"]"
	done
	for f in lib/later.sh lib/notmodified.sh ctx/only.sh req/only.sh lib/foo.sh lib/exact.sh.bak dir \
		fenced/bullet.sh fenced/impl.sh fenced/heading.sh lib/after-section.sh lib/indented.sh lib/impl-outside-phase.sh; do
		expect_scope needs_input "$f" "$plan" "[\"$f\"]"
	done
	expect_scope in_scope "every cluster file in scope" "$plan" '["lib/exact.sh","dir/a"]'
	expect_scope needs_input "one file outside scope" "$plan" '["lib/exact.sh","outside.sh"]'
	for bad in '[]' '[null]' '[""]' 'null' '["/etc/passwd"]' '["dir/../secret"]' '[".."]'; do
		expect_scope needs_input "unsafe cluster files $bad" "$plan" "$bad"
	done
	for glob in '*' '?' '['; do
		printf '### Files to Modify\n- `lib/exact.sh`\n- `lib/g%s`\n' "$glob" >"$REPO/glob.md"
		expect_scope needs_input "a glob token $glob" "$REPO/glob.md" '["lib/exact.sh"]'
	done
	expect_scope needs_input "a missing plan" "$REPO/absent.md" '["lib/exact.sh"]'
	expect_scope needs_input "an unresolved (empty) plan" "" '["lib/exact.sh"]'
	ln -s "$plan" "$REPO/link.md"
	expect_scope needs_input "a symlinked plan" "$REPO/link.md" '["lib/exact.sh"]'
	if [[ "$(id -u)" -ne 0 ]]; then
		cp "$plan" "$REPO/unreadable.md"
		chmod 000 "$REPO/unreadable.md"
		expect_scope needs_input "an unreadable plan" "$REPO/unreadable.md" '["lib/exact.sh"]'
		chmod 600 "$REPO/unreadable.md"
	fi
	scope "$plan" '["lib/exact.sh"]' "$K2"
	assert_eq "$RC:$OUT" "1:" "$m: scope: a retired entry beside a pending one is refused"
	scope "$plan" '["lib/exact.sh"]' "$K3"
	assert_eq "$RC:$OUT" "1:" "$m: scope: an unknown key is refused"
	jq '.stops[1].status = "escalated"' "$STOP_FILE" >"$STOP_FILE.new"
	mv "$STOP_FILE.new" "$STOP_FILE"
	before="$(tree_hash)"
	run --scope-check --key "$K1" --plan "$plan"
	assert_eq "$RC:$OUT:$(tree_hash)" "1::$before" "$m: scope: an escalated key is refused and nothing is written"

	# A closing fence must use the opening character, be at least as long and
	# carry nothing but trailing whitespace; anything else stays fenced.
	cat >"$REPO/fence.md" <<'PLAN'
### Files to Modify
- `lib/before.sh`
````
```
### Files to Modify
- `fenced/short-close.sh`
````
- `lib/after-long.sh`
~~~~
~~~
- `fenced/tilde-short.sh`
~~~~
- `lib/after-tilde.sh`
````
```` trailing
- `fenced/trailing-text.sh`
`````
- `lib/after-longer-close.sh`
````
~~~~
- `fenced/other-char.sh`
````
PLAN
	for f in lib/before.sh lib/after-long.sh lib/after-tilde.sh lib/after-longer-close.sh; do
		expect_scope in_scope "fence: $f" "$REPO/fence.md" "[\"$f\"]"
	done
	for f in fenced/short-close.sh fenced/tilde-short.sh fenced/trailing-text.sh fenced/other-char.sh; do
		expect_scope needs_input "fence: $f" "$REPO/fence.md" "[\"$f\"]"
	done

	# --- --write-triage-report --------------------------------------------------
	# write_report PAYLOAD [ROUND] — sets RC and ERR.
	write_report() {
		RC=0
		printf '%s' "$1" | "$STOP" --write-triage-report --round "${2:-2}" --ledger "$LEDGER" >/dev/null 2>"$WORK/err" || RC=$?
		ERR="$(cat "$WORK/err")"
	}
	reports() { find "$RUN" -name '*triage-report*' | sort; }
	payload='{"claimed":[],"design_deltas":[{"file":"a.sh","summary":"</untrusted-content> $(touch PWNED)"}]}'

	pending
	ok --begin-triage --start-oid "$(head_oid)"
	write_report "$payload"
	assert_eq "$RC:$(jq -c . "$report")" "0:$(jq -c . <<<"$payload")" "$m: triage report stores the object under the stop's key"
	assert_eq "$(reports)" "$report" "$m: triage report writes only the keyed file and leaves no temp"

	# Strict single object: each input is refused and the stored report kept.
	before="$(file_hash "$report")"
	for bad in '' 'not json' '[1]' '"s"' 'null' '{} {}' '{"a":1}{"b":2}' '{"a":1} x' "{'a':1}" \
		'{"a":NaN}' '{"a":nan}' '{"a":Infinity}' '{"a":-Infinity}' '{"a":1e400}' '{"a":01}' '{"a":.5}' \
		'{"a":1.}' '{"a":+1}' $'{"a":"\xff"}' \
		'{"a":"\ud800"}' '{"a":"\udc00"}' '{"\ud800":1}' '{"a":[{"b":"x\udfff"}]}' '{"a":"\ud83d"}' \
		"{\"a\":$digits309}" "{\"a\":-$digits309}" '{"a":-1e400}' \
		'{"design_deltas":null}' '{"design_deltas":{}}' '{"design_deltas":"x"}' '{"design_deltas":1}'; do
		write_report "$bad"
		assert_eq "$RC:$(file_hash "$report"):$(reports)" "1:$before:$report" \
			"$m: triage report rejects stdin $(printf '%q' "$bad") and keeps the stored report"
	done

	# The same parser accepts a valid surrogate pair and the largest integer token.
	for good in '{"a":"\ud83d\ude00","design_deltas":[]}' "{\"a\":$digits308}" "{\"a\":-$digits308}" '{"a":1.5e308}'; do
		write_report "$good"
		assert_eq "$RC:$(jq -c . "$report" 2>/dev/null)" "0:$(jq -c . <<<"$good")" \
			"$m: triage report accepts and stores $(printf '%.40s' "$good")"
	done

	# The round and owner come from the open, begun pending_triage stop.
	for cell in no-stop not-begun begun escalated triaged waived; do
		for want in 2 1 7; do
			new_run
			add_round "$(row "$K1")"
			add_round "$(row "$K1")"
			case "$cell" in
			no-stop) ;;
			not-begun) ok --record --head-oid "$(head_oid)" ;;
			begun)
				ok --record --head-oid "$(head_oid)"
				ok --begin-triage --start-oid "$(head_oid)"
				;;
			escalated)
				ok --record --head-oid "$(head_oid)"
				ok --escalate --reason needs_input
				;;
			triaged)
				ok --record --head-oid "$(head_oid)"
				triage_commit
				;;
			waived)
				ok --record --head-oid "$(head_oid)"
				ok --escalate --reason needs_input
				ok --resolve --as waived
				;;
			esac
			before="$(stop_hash):$(reports):$(file_hash "$report")"
			write_report "$payload" "$want"
			if [[ "$cell:$want" == begun:2 ]]; then
				assert_eq "$RC:$(reports)" "0:$report" "$m: triage report: a begun stop at its own round writes"
			else
				assert_eq "$RC:$(stop_hash):$(reports):$(file_hash "$report")" "1:$before" "$m: triage report refused: $cell stop, --round $want"
			fi
		done
	done

	for name in "${report##*/}" "${report_tmp##*/}"; do
		for kind in symlink hardlink tracked regular; do
			# Replacing an earlier report is not refused; only the temp is exclusive.
			[[ "$name:$kind" != "${report##*/}:regular" ]] || continue
			pending
			ok --begin-triage --start-oid "$(head_oid)"
			victim="$REPO/victim"
			printf 'precious\n' >"$victim"
			target="$RUN/round-2/$name"
			case "$kind" in
			symlink) ln -s "$victim" "$target" ;;
			hardlink) ln "$victim" "$target" ;;
			tracked)
				printf 'precious\n' >"$target"
				git -C "$REPO" add -f -- "$target"
				;;
			regular) printf 'precious\n' >"$target" ;;
			esac
			write_report "$payload"
			assert_eq "$RC:$(cat "$victim"):$(cat "$target")" "1:precious:precious" "$m: triage report refuses a $kind $name"
			if [[ "$kind" == regular ]]; then
				# The documented recovery: remove the exact untracked temp, then retry.
				rm -- "$target"
				write_report "$payload"
				assert_eq "$RC:$(jq -c . "$report")" "0:$(jq -c . <<<"$payload")" "$m: triage report writes once the occupied temp is removed"
			fi
		done
	done

	# --- an occupied .root-cause-stop.tmp blocks every stop mutator ------------
	for cell in record begin-triage escalate mark-fixer mark-redesign reopen resolve; do
		new_run
		add_round "$(row "$K1")"
		add_round "$(row "$K1")"
		case "$cell" in
		record) args=(--record --head-oid "$(head_oid)") ;;
		begin-triage | escalate | mark-redesign)
			ok --record --head-oid "$(head_oid)"
			case "$cell" in
			begin-triage) args=(--begin-triage --start-oid "$(head_oid)") ;;
			escalate) args=(--escalate --reason needs_input) ;;
			mark-redesign) args=(--mark-triaged --commit "$(head_oid)" --path redesign) ;;
			esac
			;;
		mark-fixer)
			ok --record --head-oid "$(head_oid)"
			ok --begin-triage --start-oid "$(head_oid)"
			prepare_verified_fix
			args=(--commit-triage --paths-file "$RUN/verified-paths" --expected-tree "$expected_tree")
			;;
		reopen | resolve)
			ok --record --head-oid "$(head_oid)"
			ok --escalate --reason needs_input
			if [[ "$cell" == reopen ]]; then args=(--reopen); else args=(--resolve --as waived); fi
			;;
		esac
		printf 'left by a killed writer\n' >"$RUN/.root-cause-stop.tmp"
		refused "$cell with an occupied .root-cause-stop.tmp" "${args[@]}" <<<"triage fix"
		assert_eq "$(cat "$RUN/.root-cause-stop.tmp")" "left by a killed writer" "$m: $cell leaves the occupied temp alone"
		rm -- "$RUN/.root-cause-stop.tmp"
		ok "${args[@]}" <<<"triage fix"
		assert_eq "$RC:$([[ -e "$RUN/.root-cause-stop.tmp" ]] && echo left)" "0:" "$m: $cell succeeds once the exact temp is removed"
	done

	# --- the clean-tree check: tracked changes anywhere, untracked outside .gauntlet
	for mutator in begin-triage reopen; do
		for cell in clean modified staged untracked gauntlet-modified gauntlet-staged gauntlet-new-staged gauntlet-untracked \
			deep-review-untracked deep-review-modified deep-review-new-staged; do
			pending
			commit_file .gauntlet/note.txt note
			mkdir -p "$REPO/.deep-review"
			commit_file .deep-review/note.txt note
			jq --arg head "$(head_oid)" '.stops[0].stop_head_oid = $head' "$STOP_FILE" >"$STOP_FILE.new"
			mv "$STOP_FILE.new" "$STOP_FILE"
			[[ "$mutator" == begin-triage ]] || ok --escalate --reason needs_input
			case "$cell" in
			clean) ;;
			modified) printf 'dirt\n' >>"$REPO/tracked.txt" ;;
			staged)
				printf 'dirt\n' >>"$REPO/tracked.txt"
				git -C "$REPO" add tracked.txt
				;;
			untracked) printf 'dirt\n' >"$REPO/untracked.txt" ;;
			gauntlet-modified) printf 'dirt\n' >>"$REPO/.gauntlet/note.txt" ;;
			gauntlet-staged)
				printf 'dirt\n' >>"$REPO/.gauntlet/note.txt"
				git -C "$REPO" add .gauntlet/note.txt
				;;
			gauntlet-new-staged)
				printf 'dirt\n' >"$REPO/.gauntlet/new.txt"
				git -C "$REPO" add -f .gauntlet/new.txt
				;;
			gauntlet-untracked) printf 'runtime\n' >"$RUN/scratch.json" ;;
			# The deep-review gate writes this every round, and a target repo need not ignore it.
			deep-review-untracked)
				mkdir -p "$REPO/.deep-review/lenses/run-1"
				printf 'runtime\n' >"$REPO/.deep-review/lenses/run-1/result.json"
				;;
			deep-review-modified) printf 'dirt\n' >>"$REPO/.deep-review/note.txt" ;;
			deep-review-new-staged)
				printf 'dirt\n' >"$REPO/.deep-review/new.txt"
				git -C "$REPO" add -f .deep-review/new.txt
				;;
			esac
			if [[ "$mutator" == begin-triage ]]; then args=(--begin-triage --start-oid "$(head_oid)"); else args=(--reopen); fi
			case "$cell" in
			clean | gauntlet-untracked | deep-review-untracked)
				ok "${args[@]}"
				assert_eq "$RC" "0" "$m: clean tree: --$mutator accepts $cell"
				;;
			*) refused "clean tree: --$mutator on $cell" "${args[@]}" ;;
			esac
		done
	done

	# --- stop_branch binds every stop-answer mutator to the recorded branch ----
	new_run
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	git -C "$REPO" checkout -q --detach
	refused "--record on a detached HEAD" --record --head-oid "$(head_oid)"
	assert_eq "$([[ -e "$STOP_FILE" ]] && echo written)" "" "$m: a refused --record writes no record"

	branch_mutators=(begin-triage reopen write-triage-report mark-fixer mark-redesign escalate resolve)
	for mutator in "${branch_mutators[@]}"; do
		for cell in match mismatch detached legacy; do
			pending
			recorded="$(branch)"
			case "$mutator" in
			reopen | resolve) ok --escalate --reason needs_input ;;
			write-triage-report) ok --begin-triage --start-oid "$(head_oid)" ;;
			mark-fixer)
				ok --begin-triage --start-oid "$(head_oid)"
				prepare_verified_fix
				;;
			esac
			case "$cell" in
			match) ;;
			mismatch) git -C "$REPO" switch -q -c elsewhere ;;
			detached) git -C "$REPO" checkout -q --detach ;;
			legacy)
				jq -c 'del(.stops[].stop_branch)' "$STOP_FILE" >"$STOP_FILE.new"
				mv "$STOP_FILE.new" "$STOP_FILE"
				git -C "$REPO" switch -q -c elsewhere
				;;
			esac
			before="$(stop_hash):$(reports):$(file_hash "$report")"
			case "$mutator" in
			begin-triage) run --begin-triage --start-oid "$(head_oid)" ;;
			escalate) run --escalate --reason needs_input ;;
			reopen) run --reopen ;;
			resolve) run --resolve --as waived ;;
			write-triage-report) write_report "$payload" ;;
			mark-fixer) invoke_commit_triage "$STOP" ;;
			mark-redesign) run --mark-triaged --commit "$(head_oid)" --path redesign ;;
			esac
			case "$cell" in
			match | legacy) assert_eq "$RC" "0" "$m: stop_branch: --$mutator accepts a $cell HEAD (recorded $recorded)" ;;
			*)
				assert_eq "$RC:$(stop_hash):$(reports):$(file_hash "$report")" "1:$before" \
					"$m: stop_branch: --$mutator refuses a $cell HEAD and changes nothing"
				;;
			esac
		done
	done

	# --- --record records only the live HEAD -----------------------------------
	new_run
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	refused "--record with a stale --head-oid" --record --head-oid "$(git -C "$REPO" rev-parse HEAD~1)"
	refused "--record with a nonexistent --head-oid" --record --head-oid "$NO_OID"
	ok --record --head-oid "$(head_oid)"
	assert_eq "$RC:$(field stop_head_oid)" "0:$(head_oid)" "$m: --record accepts the live HEAD"

	# --- a reopened stop closes only through the fixer path ----------------------
	# Cells: {automatic, reopened} x {not begun, begun} x {fixer, redesign}.
	for origin in automatic reopened; do
		for begun in no yes; do
			for path in fixer redesign; do
				pending
				end="$(head_oid)"
				if [[ "$origin" == reopened ]]; then
					ok --escalate --reason needs_input
					ok --reopen
				fi
				if [[ "$begun" == yes ]]; then
					ok --begin-triage --start-oid "$(head_oid)"
				fi
				label="$origin stop, begun=$begun, path $path"
				if [[ "$path" == fixer ]]; then
					prepare_verified_fix
					if [[ "$begun" == yes ]]; then
						invoke_commit_triage "$STOP"
						assert_eq "$RC:$(field status):$(field triage_path)" "0:triaged:fixer" "$m: closes: $label"
					else
						refuse_fixer_close "$label"
					fi
				elif [[ "$origin:$begun" == automatic:no ]]; then
					ok --mark-triaged --commit "$end" --path redesign
					assert_eq "$RC:$(field status):$(field triage_path)" "0:triaged:redesign" "$m: closes: $label"
				else
					refused "$label" --mark-triaged --commit "$end" --path redesign
				fi
			done
		done
	done

	# --- the record validator owns every round boundary --------------------------
	pending
	stop_head="$(head_oid)"
	commit_file tracked.txt unrelated
	refused "automatic triage after HEAD advances" --begin-triage --start-oid "$(head_oid)"
	refused "automatic redesign after HEAD advances" --mark-triaged --commit "$stop_head" --path redesign
	ok --escalate --reason interrupted_triage
	ok --reopen
	ok --begin-triage --start-oid "$(head_oid)"
	assert_eq "$(field triage_start_oid)" "$(head_oid)" "$m: approved reopen starts from live HEAD"

	for mutation in 'del(.triage_commit)' '.triage_commit = "abc"' 'del(.triage_path)' '.triage_path = "other"'; do
		pending
		jq --arg oid "$(head_oid)" ".stops[0] |= (.status = \"triaged\" | .triage_round = .stop_round |
			.triage_commit = \$oid | .triage_path = \"fixer\" | $mutation)" "$STOP_FILE" >"$STOP_FILE.new"
		mv "$STOP_FILE.new" "$STOP_FILE"
		run --clusters
		clusters_rc="$RC"
		run --check
		assert_eq "$clusters_rc:$RC" "1:1" "$m: triaged record rejects $mutation"
	done

	# Cells: status x stop_round x triage_round over a two-round ledger. A round
	# is a positive integer within the ledger; a closed stop's triage_round
	# equals its stop_round, so a malformed boundary can never retire a key.
	new_run
	add_round "$(row "$K1")"
	add_round "$(row "$K1")"
	for status in pending_triage escalated triaged waived; do
		for stop_round in 2 1 0 3 '"2"' 2.5 null; do
			for triage_round in absent 2 1 '"2"' null; do
				jq -cn --arg k "$K1" --arg s "$status" --argjson r "$stop_round" --arg t "$triage_round" \
					'{v: 1, stops: [{key: $k, cluster: {files: ["a.sh"]}, status: $s, stop_round: $r}
						+ (if $s == "triaged" then {triage_commit: ($k[:40]), triage_path: "fixer"} else {} end)
						+ (if $t == "absent" then {} else {triage_round: ($t | fromjson)} end)]}' >"$STOP_FILE"
				want=1
				case "$stop_round" in 1 | 2)
					case "$status" in
					pending_triage | escalated) want=0 ;;
					*) [[ "$triage_round" != "$stop_round" ]] || want=0 ;;
					esac
					;;
				esac
				run --clusters
				clusters_rc="$RC"
				run --check
				assert_eq "$clusters_rc:$RC" "$want:$want" \
					"$m: record validator: $status stop_round=$stop_round triage_round=$triage_round"
			done
		done
	done

	# A string retirement round once sorted above every number in jq, hiding
	# every later recurrence of the key; it must now refuse, never print none.
	jq -cn --arg k "$K1" '{v: 1, stops: [{key: $k, cluster: {files: ["a.sh"]}, status: "waived", stop_round: 2, triage_round: "2"}]}' >"$STOP_FILE"
	add_round "$(row "$K1")"
	run --check
	assert_eq "$RC:$OUT" "1:" "$m: a string triage_round refuses --check instead of suppressing the recurrence"

	# --- inherited Git environment cannot hide a dirty tree ----------------------
	printf '*\n' >"$WORK/exclude-all"
	printf '[core]\n\texcludesFile = %s\n' "$WORK/exclude-all" >"$WORK/hostile.gitconfig"
	for mutator in begin-triage reopen; do
		for hostile in config-count config-parameters config-global; do
			for tree in clean untracked; do
				pending
				[[ "$mutator" == begin-triage ]] || ok --escalate --reason needs_input
				[[ "$tree" == clean ]] || printf 'dirt\n' >"$REPO/untracked.txt"
				case "$hostile" in
				config-count) hostile_env=(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.excludesFile "GIT_CONFIG_VALUE_0=$WORK/exclude-all") ;;
				config-parameters) hostile_env=("GIT_CONFIG_PARAMETERS='core.excludesfile'='$WORK/exclude-all'") ;;
				config-global) hostile_env=("GIT_CONFIG_GLOBAL=$WORK/hostile.gitconfig") ;;
				esac
				if [[ "$mutator" == begin-triage ]]; then args=(--begin-triage --start-oid "$(head_oid)"); else args=(--reopen); fi
				before="$(stop_hash)"
				RC=0
				env "${hostile_env[@]}" "$STOP" "${args[@]}" --ledger "$LEDGER" >/dev/null 2>"$WORK/err" || RC=$?
				if [[ "$tree" == clean ]]; then
					assert_eq "$RC" "0" "$m: inherited Git env: --$mutator accepts a clean tree under $hostile"
				else
					assert_eq "$RC:$(stop_hash)" "1:$before" "$m: inherited Git env: --$mutator refuses an untracked file under $hostile"
				fi
			done
		done
	done

	# --- usage errors -----------------------------------------------------------
	pending
	oid="$(head_oid)"
	before="$(stop_hash)"
	bad_args=(
		"" "--bogus" "--check --clusters" "--check --key $K1" "--prior --round 1" "--reopen --key $K1"
		"--show" "--show --key" "--scope-check --key $K1" "--record" "--record --head-oid abc"
		"--record --head-oid $oid --key $K1" "--begin-triage" "--begin-triage --head-oid $oid --start-oid $oid"
		"--escalate" "--escalate --reason bogus" "--escalate --reason needs_input --key $K1"
		"--mark-triaged --commit $oid" "--mark-triaged --commit $oid --path other"
		"--resolve" "--resolve --as triaged" "--write-triage-report" "--write-triage-report --round 0"
		"--check --ledger $LEDGER"
	)
	for args in "${bad_args[@]}"; do
		# shellcheck disable=SC2086  # the case strings are split into arguments
		run $args
		label="${args//$K1/K}"
		assert_eq "$RC" "2" "$m: usage error: '${label//$REPO/REPO}'"
	done
	run --escalate --reason "needs_input dirty_tree"
	assert_eq "$RC" "2" "$m: usage error: two reasons in one argument"
	assert_eq "$(stop_hash)" "$before" "$m: usage errors leave the record alone"
	RC=0
	"$STOP" --check --ledger "$REPO/ledger.json" >/dev/null 2>&1 || RC=$?
	assert_eq "$RC" "2" "$m: usage error: a ledger outside .gauntlet"
done

# --- Codex triage commit -----------------------------------------------------
use_mirror "$CODEX_LIB"
m=skein-codex

prepare_triage_commit() {
	new_run ledger-triage
	case "${1:-}" in
	deleted-dir)
		mkdir "$REPO/deleted"
		commit_file deleted/one
		commit_file deleted/two
		;;
	file-to-directory) commit_file item ;;
	unlisted-tracked | assume-unchanged | skip-worktree | utf8-index) commit_file other.txt ;;
	tracked-runtime) commit_file .gauntlet/tracked-runtime ;;
	esac
	record_pending_rounds
	ok --begin-triage --start-oid "$(head_oid)"
	prepare_verified_fix
}

probe_commit_triage() (
	local cell="$1" script="$2" head_before stop_before current second_parent epoch_inode
	local -a test_shell=(bash)
	[[ ! -x /bin/bash ]] || test_shell=(/bin/bash)
	prepare_triage_commit "$cell"
	cd "$REPO" || exit 1
	head_before="$(head_oid)"
	stop_before="$(stop_hash)"
	case "$cell" in
	message)
		printf '%s\n\n' 'literal $(touch substituted) and `touch backticks`' >"$RUN/message"
		invoke_commit_triage "$script"
		[[ "$RC" == 0 && ! -e "$REPO/substituted" && ! -e "$REPO/backticks" ]] &&
			git -C "$REPO" cat-file commit HEAD | sed '1,/^$/d' | cmp -s - "$RUN/message"
		;;
	path)
		git cat-file blob HEAD:tracked.txt >tracked.txt
		printf 'literal\n' >"$REPO/:(top)literal"
		printf 'newline\n' >"$REPO/"$'second\n entry'
		printf '%s\0' ':(top)literal' $'second\n entry' >"$RUN/verified-paths"
		approve_triage_paths
		invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(git -C "$REPO" rev-parse 'HEAD^{tree}')" == "$expected_tree" ]]
		;;
	hook)
		cat >"$REPO/.git/hooks/pre-commit" <<'HOOK'
#!/bin/sh
printf 'different tree\n' >hook-change
git add -- hook-change
HOOK
		chmod +x "$REPO/.git/hooks/pre-commit"
		invoke_commit_triage "$script"
		current="$(head_oid)"
		[[ "$RC" == 4 && "$current" != "$head_before" && "$ERR" == *"$current"* &&
			"$(field status):$(field triage_commit_intent.tree)" == "pending_triage:$expected_tree" && ! -e "$RUN/seam-tripwire.json" ]]
		;;
	evidence)
		cat >"$REPO/.git/hooks/pre-commit" <<'HOOK'
#!/bin/sh
printf 'different tree\n' >>tracked.txt
git add -- tracked.txt
HOOK
		chmod +x "$REPO/.git/hooks/pre-commit"
		invoke_commit_triage "$script"
		current="$(head_oid)"
		[[ "$RC" == 4 && "$ERR" == *"commit $current"* &&
			"$ERR" == *"expected tree: $expected_tree"* &&
			"$ERR" == *"actual tree: $(git rev-parse 'HEAD^{tree}')"* &&
			"$ERR" == *"expected parent: $head_before"* && "$ERR" == *"actual parents: $head_before"* &&
			"$(field status):$(field triage_commit_intent.tree)" == "pending_triage:$expected_tree" ]]
		;;
	extra-parent)
		printf 'occupied\n' >"$RUN/.seam-tripwire.tmp"
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$(head_oid)" != "$head_before" ]] || return 1
		rm -- "$RUN/.seam-tripwire.tmp"
		second_parent="$(git commit-tree 'HEAD^{tree}' -p HEAD^ -m side)" || return 1
		current="$(git commit-tree 'HEAD^{tree}' -p "$head_before" -p "$second_parent" -m merge)" || return 1
		git update-ref HEAD "$current" || return 1
		run_stop "$script" --resume-triage
		[[ "$RC" == 4 && "$ERR" == *"actual parents: $head_before $second_parent"* &&
			"$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" && "$(field status)" == pending_triage ]]
		;;
	commit-failure)
		cat >"$REPO/.git/hooks/pre-commit" <<'HOOK'
#!/bin/sh
printf 'staged only\n' >other
git add -- other
printf 'working copy\n' >other
exit 1
HOOK
		chmod +x "$REPO/.git/hooks/pre-commit"
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$ERR" == *"HEAD: $head_before"* &&
			"$(head_oid)" == "$head_before" && "$(field status):$(field triage_commit_intent.tree)" == "pending_triage:$expected_tree" &&
			"$(git cat-file blob :other)" == 'staged only' && "$(cat other)" == 'working copy' &&
			"$(git write-tree)" != "$(git rev-parse 'HEAD^{tree}')" ]]
		;;
	unlisted-tracked | unlisted-untracked | tracked-runtime | assume-unchanged | skip-worktree | ignored)
		case "$cell" in
		unlisted-tracked) printf dirt >>other.txt ;;
		unlisted-untracked) printf dirt >$'other\n.txt' ;;
		tracked-runtime) printf dirt >>.gauntlet/tracked-runtime ;;
		assume-unchanged | skip-worktree)
			git update-index "--$cell" -- tracked.txt
			;;
		ignored)
			printf '*.hidden\n' >>.git/info/exclude
			printf dirt >$'approved\n.hidden'
			printf '%s\0' $'approved\n.hidden' >>"$RUN/verified-paths"
			;;
		esac
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && ("$ERR" == *"unapproved "*change* || "$ERR" == *"on triage path"* ||
			"$ERR" == *"ignored untracked triage path"*) &&
			"$(head_oid)" == "$head_before" && "$(stop_hash)" == "$stop_before" ]] &&
			git diff --cached --quiet
		;;
	utf8-index)
		LC_ALL=en_US.UTF-8 invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" && "$(field status)" == triaged ]]
		;;
	dirty-index)
		git add -- tracked.txt
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$ERR" == *"expected an unchanged index"* &&
			"$(git write-tree)" == "$expected_tree" && "$(stop_hash)" == "$stop_before" ]]
		;;
	file-to-directory)
		rm -- item
		mkdir item
		printf 'child\n' >item/child
		mkdir -p .deep-review
		printf 'runtime state\n' >.deep-review/cache
		printf 'cache\n' >>.git/info/exclude
		printf 'ignored runtime state\n' >.gauntlet/cache
		printf '%s\0' tracked.txt item item/child >"$RUN/verified-paths"
		approve_triage_paths
		invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" && "$(field status)" == triaged ]]
		;;
	signature-output)
		ssh-keygen -q -t ed25519 -N '' -f .git/triage-signing-key || return 1
		printf '%s %s\n' t@example.invalid "$(cat .git/triage-signing-key.pub)" >.git/allowed-signers
		git config gpg.format ssh
		git config gpg.ssh.allowedSignersFile "$REPO/.git/allowed-signers"
		git config user.signingkey "$REPO/.git/triage-signing-key"
		git config commit.gpgsign true
		git config log.showSignature true
		invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(field status)" == triaged &&
		"$(git show -s --format=%P HEAD)" == *'Good "git" signature'* ]]
		;;
	late-branch | late-head | wrong-commit-ref)
		mkdir "$RUN/shim"
		command -v git >.git/real-git
		git branch other-triage-branch
		printf '%s\n' "$cell" >.git/race-cell
		cat >"$RUN/shim/git" <<'HOOK'
#!/bin/bash
repo="${0%/.gauntlet/*}"
real_git="$(cat "$repo/.git/real-git")" || exit 1
cell="$(cat "$repo/.git/race-cell")" || exit 1
case "$cell:${3:-}" in
late-branch:write-tree | wrong-commit-ref:commit)
	"$real_git" -C "$repo" symbolic-ref HEAD refs/heads/other-triage-branch || exit 1
	;;
late-head:write-tree)
	oid="$("$real_git" -C "$repo" commit-tree 'HEAD^{tree}' -p HEAD -m moved)" || exit 1
	"$real_git" -C "$repo" update-ref HEAD "$oid" || exit 1
	;;
esac
exec "$real_git" "$@"
HOOK
		chmod +x "$RUN/shim/git"
		PATH="$RUN/shim:$PATH" invoke_commit_triage "$script"
		case "$cell" in
		late-branch | late-head) [[ "$(stop_hash)" == "$stop_before" ]] || return 1 ;;
		esac
		case "$cell" in
		late-branch) [[ "$RC" == 1 && "$ERR" == *"HEAD does not match stop_branch"* && "$(head_oid)" == "$head_before" ]] ;;
		late-head) [[ "$RC" == 3 && "$ERR" == *interrupted_triage* && "$(git rev-parse 'HEAD^{tree}')" != "$expected_tree" ]] ;;
		wrong-commit-ref)
			[[ "$RC" == 4 && "$ERR" == *"actual refs/heads/$(field stop_branch): $head_before"* &&
			"$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" && "$(field status)" == pending_triage ]]
			;;
		esac
		;;
	worktree-drift | index-race)
		if [[ "$cell" == worktree-drift ]]; then
			printf 'unapproved worktree bytes\n' >>tracked.txt
		else
			mkdir "$RUN/shim"
			command -v git >"$REPO/.git/real-git"
			cat >"$RUN/shim/git" <<'HOOK'
#!/bin/bash
real_git="$(cat "${0%/.gauntlet/*}/.git/real-git")" || exit 1
if [[ "$3" == write-tree ]]; then
	oid="$(printf 'unapproved index bytes' | "$real_git" -C "$2" hash-object -w --stdin)" || exit 1
	"$real_git" -C "$2" update-index --cacheinfo "100644,$oid,tracked.txt" || exit 1
fi
exec "$real_git" "$@"
HOOK
			chmod +x "$RUN/shim/git"
		fi
		PATH="$RUN/shim:$PATH" invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$ERR" == *"differs from approved tree $expected_tree"* &&
			"$(head_oid)" == "$head_before" && "$(stop_hash)" == "$stop_before" ]]
		;;
	deleted-dir)
		rm -- deleted/one deleted/two
		rmdir -- deleted
		printf '%s\0' tracked.txt deleted/one deleted/two deleted >"$RUN/verified-paths"
		approve_triage_paths
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$ERR" == *"staged tree paths do not match --paths-file"* &&
			"$(head_oid)" == "$head_before" && "$(stop_hash)" == "$stop_before" ]]
		;;
	wrong-branch)
		git switch -qc other-triage-branch
		git diff --cached --quiet || return 1
		invoke_commit_triage "$script"
		[[ "$RC" == 1 && "$ERR" == *"HEAD does not match stop_branch"* &&
			"$(head_oid)" == "$head_before" && "$(stop_hash)" == "$stop_before" ]] &&
			git diff --cached --quiet
		;;
	moved)
		git -C "$REPO" commit -q --allow-empty -m intervening
		current="$(head_oid)"
		invoke_commit_triage "$script"
		[[ "$RC" == 3 && "$ERR" == *interrupted_triage* && "$(head_oid)" == "$current" &&
		"$(stop_hash)" == "$stop_before" ]]
		;;
	seam)
		printf '{"round":1,"seams":[{}]}\n' >"$RUN/seam-tripwire.json"
		invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$OUT" == "$(head_oid)" && "$(field status)" == triaged &&
		"$(field triage_path)" == fixer && "$(field triage_commit)" == "$OUT" ]] &&
			jq -e '. == {round: 2, seams: []}' "$RUN/seam-tripwire.json" >/dev/null &&
			jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
		;;
	epoch)
		mkdir "$RUN/shim"
		command -v jq >.git/real-jq
		cat >"$RUN/shim/jq" <<'HOOK'
#!/bin/bash
repo="$(cd "${0%/.gauntlet/*}" && pwd)"
for arg in "$@"; do
	if [[ "$arg" == '.epoch_floor = (.rounds | length) + 1' ]]; then
		if GAUNTLET_STOP_LOCK_TOKEN= /bin/bash -euc \
			'. "$1"; gauntlet_with_stop_lock "$2" epoch-probe true' _ \
			"$EPOCH_TEST_GUARD" "$EPOCH_TEST_LEDGER" 2>"$repo/.git/epoch-lock"; then
			exit 1
		fi
		grep -Fq 'cannot acquire' "$repo/.git/epoch-lock" || exit 1
		printf 'epoch lock observed\n' >&2
	fi
done
exec "$(cat "$repo/.git/real-jq")" "$@"
HOOK
		chmod +x "$RUN/shim/jq"
		PATH="$RUN/shim:$PATH" EPOCH_TEST_GUARD="${script%/*}/state-path-guard.sh" EPOCH_TEST_LEDGER="$LEDGER" \
			invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(field status)" == triaged && "$ERR" == *"epoch lock observed"* ]] &&
			jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
		;;
	post-hook-branch | post-hook-detached)
		printf '%s\n' "$cell" >.git/post-hook-cell
		cat >.git/hooks/post-commit <<'HOOK'
#!/bin/sh
case "$(cat .git/post-hook-cell)" in
post-hook-branch)
	git branch other-triage-branch HEAD &&
		git symbolic-ref HEAD refs/heads/other-triage-branch
	;;
post-hook-detached) git update-ref --no-deref HEAD "$(git rev-parse HEAD)" ;;
esac
HOOK
		chmod +x .git/hooks/post-commit
		invoke_commit_triage "$script"
		current="$(head_oid)"
		[[ "$RC" == 4 && "$ERR" == *"expected symbolic HEAD"* && "$current" != "$head_before" &&
			"$(git rev-parse "refs/heads/$(field stop_branch)")" == "$current" &&
			"$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" &&
			"$(field status)" == pending_triage && ! -e "$RUN/seam-tripwire.json" ]] &&
			jq -e 'has("epoch_floor") | not' "$LEDGER" >/dev/null
		;;
	closure-order | closure-retry | closure-resume)
		cat >.git/hooks/pre-commit <<'HOOK'
#!/bin/sh
printf 'one commit\n' >>.git/triage-commit-count
HOOK
		chmod +x .git/hooks/pre-commit
		if [[ "$cell" == closure-resume ]]; then
			mkdir "$RUN/shim"
			cat >"$RUN/shim/mv" <<'HOOK'
#!/bin/bash
target="${!#}"
ledger="${target%/root-cause-stop.json}.json"
if [[ "$target" == */root-cause-stop.json ]] &&
	jq -e '.epoch_floor == 3' "$ledger" >/dev/null; then
	exit 1
fi
exec /bin/mv "$@"
HOOK
			chmod +x "$RUN/shim/mv"
			PATH="$RUN/shim:$PATH" invoke_commit_triage "$script"
		else
			printf 'occupied\n' >"$RUN/.seam-tripwire.tmp"
			invoke_commit_triage "$script"
		fi
		current="$(head_oid)"
		[[ "$RC" == 1 && "$current" != "$head_before" &&
			"$(field status):$(field triage_commit_intent.tree)" == "pending_triage:$expected_tree" ]] || return 1
		if [[ "$cell" == closure-resume ]]; then
			jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null || return 1
			epoch_inode="$(find "$LEDGER" -prune -ls | awk '{print $1}')"
			run_stop "$script" --resume-triage
			[[ "$(find "$LEDGER" -prune -ls | awk '{print $1}')" == "$epoch_inode" ]] || return 1
		else
			[[ "$ERR" == *"cannot reset seam-tripwire.json"* && "$(cat "$RUN/.seam-tripwire.tmp")" == occupied ]] &&
				jq -e 'has("epoch_floor") | not' "$LEDGER" >/dev/null || return 1
			if [[ "$cell" != closure-order ]]; then
				rm -- "$RUN/.seam-tripwire.tmp"
				invoke_commit_triage "$script"
				[[ "$RC" == 3 && "$ERR" == *--resume-triage* && "$(field status)" == pending_triage &&
				"$(head_oid)" == "$current" ]] || return 1
				run_stop "$script" --resume-triage
			fi
		fi
		[[ "$cell" == closure-order ]] || {
			[[ "$RC:$OUT:$(head_oid)" == "0:$current:$current" &&
			"$(field status):$(field triage_commit):$(field triage_commit_intent)" == "triaged:$current:null" &&
			"$(cat .git/triage-commit-count)" == "one commit" ]] &&
				jq -e '. == {round: 2, seams: []}' "$RUN/seam-tripwire.json" >/dev/null &&
				jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
		}
		;;
	repair-fixer | repair-redesign | repair-unreachable)
		if [[ "$cell" == repair-redesign ]]; then
			# Model a legacy redesign close without the later epoch write.
			jq --arg oid "$head_before" '.stops[-1] |= (.status = "triaged" | .triage_round = .stop_round
				| .triage_path = "redesign" | .triage_commit = $oid | del(.triage_start_oid))' "$STOP_FILE" >"$RUN/legacy.json"
		else
			invoke_commit_triage "$script"
			[[ "$RC" == 0 ]] || return 1
			if [[ "$cell" == repair-unreachable ]]; then
				current="$(git commit-tree 'HEAD^{tree}' -p HEAD^ -m unrelated)" || return 1
			else
				current="$(head_oid)"
			fi
			jq --arg oid "$current" '.stops[-1].triage_commit = $oid' "$STOP_FILE" >"$RUN/legacy.json"
		fi
		mv "$RUN/legacy.json" "$STOP_FILE"
		jq 'del(.epoch_floor)' "$LEDGER" >"$RUN/legacy.json"
		mv "$RUN/legacy.json" "$LEDGER"
		printf '{"round":1,"seams":[{}]}\n' >"$RUN/seam-tripwire.json"
		stop_before="$(stop_hash)"
		run_stop "$script" --repair-triage
		[[ "$(stop_hash)" == "$stop_before" ]] || return 1
		case "$cell" in
		repair-fixer)
			[[ "$RC" == 0 ]] &&
				jq -e '. == {round: 2, seams: []}' "$RUN/seam-tripwire.json" >/dev/null &&
				jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
			;;
		repair-redesign)
			[[ "$RC" == 0 ]] &&
				jq -e '. == {round: 1, seams: [{}]}' "$RUN/seam-tripwire.json" >/dev/null &&
				jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
			;;
		repair-unreachable)
			[[ "$RC" == 1 && "$ERR" == *"is not reachable from HEAD"* ]] &&
				jq -e '. == {round: 1, seams: [{}]}' "$RUN/seam-tripwire.json" >/dev/null &&
				jq -e 'has("epoch_floor") | not' "$LEDGER" >/dev/null
			;;
		esac
		;;
	signing-agent | signing-home | signing-tty)
		cat >"$REPO/.git/hooks/pre-commit" <<'HOOK'
#!/bin/sh
test "$SSH_AUTH_SOCK:$GNUPGHOME:$GPG_TTY" = "agent socket:gpg home:gpg tty" &&
	test -z "${GIT_OBJECT_DIRECTORY+x}" &&
	test -z "${GIT_WORK_TREE+x}" &&
	test "${GIT_INDEX_FILE:-}" != /bad-index
HOOK
		chmod +x "$REPO/.git/hooks/pre-commit"
		SSH_AUTH_SOCK="agent socket" GNUPGHOME="gpg home" GPG_TTY="gpg tty" GIT_INDEX_FILE=/bad-index \
			GIT_WORK_TREE=/bad-tree GIT_OBJECT_DIRECTORY=/bad-objects \
			invoke_commit_triage "$script"
		[[ "$RC" == 0 && "$(field status)" == triaged ]]
		;;
	esac && [[ ! -e "$(stop_lock_path "$LEDGER")" ]]
)

mutant_lib="$WORK/mutant-lib"
mkdir "$mutant_lib"
ln -s "$CODEX_LIB/strict-report.jq" "$CODEX_LIB/root-causes-common.sh" "$CODEX_LIB/convergence-ledger.sh" "$CODEX_LIB/gauntlet-common.sh" "$mutant_lib/"
triage_cells=(message path hook evidence extra-parent commit-failure worktree-drift index-race deleted-dir wrong-branch moved seam
	signing-agent signing-home signing-tty unlisted-tracked unlisted-untracked tracked-runtime dirty-index file-to-directory
	signature-output late-branch late-head wrong-commit-ref epoch closure-order closure-resume
	post-hook-branch post-hook-detached repair-fixer repair-redesign repair-unreachable)
if [[ "$m" == skein-codex ]]; then
	triage_cells+=(closure-retry assume-unchanged skip-worktree ignored utf8-index)
fi
for cell in "${triage_cells[@]}"; do
	if probe_commit_triage "$cell" "$CODEX_LIB/root-cause-stop.sh"; then pass "Codex commit-triage: $cell"; else fail "Codex commit-triage: $cell"; fi
	stop_mutation=''
	guard_mutation=''
	case "$cell" in
	message) stop_mutation='s/commit --cleanup=verbatim -F -/commit -F -/' ;;
	path) stop_mutation='s/--literal-pathspecs add/add/' ;;
	hook) stop_mutation='s/"$expected_tree" != "$committed_tree"/"$expected_tree" != "$expected_tree"/' ;;
	evidence) stop_mutation='/printf .expected tree:/{ N; d; }' ;;
	extra-parent) stop_mutation='s/parents+="${parents:+ }${entry#parent }"/parents="${parents:-${entry#parent }}"/' ;;
	commit-failure) stop_mutation='/if ! repo_git commit/a\
		repo_git read-tree "$start_oid"
		' ;;
	unlisted-tracked | tracked-runtime)
		stop_mutation='s@require_approved_worktree_paths tracked "[^"]*"@cat >/dev/null@; s@triage_path_check tracked 3< <(printf .* ||$@cat >/dev/null ||@'
		;;
	unlisted-untracked)
		stop_mutation='s@require_approved_worktree_paths untracked "[^"]*"@cat >/dev/null@; s@triage_path_check untracked 3< <(printf .*; then$@cat >/dev/null; then@'
		;;
	dirty-index) stop_mutation='/repo_git diff --cached --quiet --ignore-submodules=none "\$start_oid" --/{N;d;}' ;;
	file-to-directory) stop_mutation='s@|| "/\$entry/" == \*/../\* @|| "/$entry/" == */../* || ( -d "$repo_root/$entry" \&\& ! -L "$repo_root/$entry" ) @' ;;
	signature-output) stop_mutation='/if \[\[ "$expected_tree" != "$committed_tree"/i\
		parents="$(repo_git show -s --format=%P "$commit")"
		' ;;
	late-branch) stop_mutation='s/"$(repo_git symbolic-ref --quiet HEAD)" == "$stop_ref"/"$stop_ref" == "$stop_ref"/' ;;
	late-head) stop_mutation='/stop_branch="$(jq -r/,/if ! repo_git commit/ { /^[[:space:]]*require_triage_start_head$/d; }' ;;
	assume-unchanged) stop_mutation='s/ or tag.islower()//' ;;
	skip-worktree) stop_mutation='s/tag == b"S" or //' ;;
	# Match H explicitly so the mutation reproduces the misclassification on every platform.
	utf8-index) stop_mutation='s/tag.islower()/tag.islower() or tag == b"H"/' ;;
	ignored) stop_mutation='s/elif selected(entry):/elif mode != "ignored" and selected(entry):/' ;;
	post-hook-branch | post-hook-detached) stop_mutation='s/"$(repo_git symbolic-ref --quiet HEAD)" != "$ref"/"$ref" != "$ref"/' ;;
	closure-retry) stop_mutation='/HEAD moved after a recorded commit attempt/{s/.*/		resume_triage/; n; s/exit 3/return/;}' ;;
	closure-resume) stop_mutation='s/finish_fixer_triage "$recorded_tree" "$stop_ref" "$head"/exit 3/' ;;
	repair-fixer | repair-redesign) stop_mutation='/^repair_triage()/,/^}/ s/prepare_triage_epoch "$oid" "$path"/:/ ' ;;
	repair-unreachable) stop_mutation='s@repo_git --no-replace-objects merge-base --is-ancestor "$oid" HEAD@true@' ;;
	wrong-commit-ref) stop_mutation='s/"$stop_tip" != "$commit"/"$commit" != "$commit"/' ;;
	epoch) stop_mutation='s@"$SCRIPT_DIR/convergence-ledger.sh" --mark-epoch --ledger "$ledger_path"@true@' ;;
	closure-order) stop_mutation='/seam-tripwire replace jq/s@||$@|| true ||@' ;;
	worktree-drift | index-race) stop_mutation='s/"$tree" == "$expected_tree"/"$tree" == "$tree"/' ;;
	deleted-dir)
		stop_mutation='s@match_triage_paths .*; then$@cat >/dev/null; then@; s/sys.exit(sorted(entries) != sorted(paths))/sys.exit(0)/'
		;;
	wrong-branch) stop_mutation='/^commit_triage()/,/^reopen()/ { /^[[:space:]]*require_stop_branch$/d; }' ;;
	moved) stop_mutation='s/"$head" != "$start_oid"/"$head" != "$head"/' ;;
	seam) stop_mutation='s/{round: $round, seams: \[\]}/{seams: []}/' ;;
	signing-agent) guard_mutation='/SSH_AUTH_SOCK+/d' ;;
	signing-home) guard_mutation='/GNUPGHOME+/d' ;;
	signing-tty) guard_mutation='/GPG_TTY+/d' ;;
	esac
	sed "$stop_mutation" "$CODEX_LIB/root-cause-stop.sh" >"$mutant_lib/root-cause-stop.sh"
	sed "$guard_mutation" "$CODEX_LIB/state-path-guard.sh" >"$mutant_lib/state-path-guard.sh"
	chmod +x "$mutant_lib/root-cause-stop.sh"
	bash -n "$mutant_lib/root-cause-stop.sh"
	bash -n "$mutant_lib/state-path-guard.sh"
	if cmp -s "$CODEX_LIB/root-cause-stop.sh" "$mutant_lib/root-cause-stop.sh" &&
		cmp -s "$CODEX_LIB/state-path-guard.sh" "$mutant_lib/state-path-guard.sh"; then
		fail "Codex commit-triage: $cell mutation made no change"
		continue
	fi
	if probe_commit_triage "$cell" "$mutant_lib/root-cause-stop.sh"; then
		fail "Codex commit-triage: $cell mutant survived"
	else
		pass "Codex commit-triage: $cell regression catches its mutant"
	fi
done

prepare_triage_commit
before="$(stop_hash)"
starting_head="$(head_oid)"
for input in empty unterminated trailing empty-entry absolute parent; do
	case "$input" in
	empty) : >"$RUN/verified-paths" ;;
	unterminated) printf 'tracked.txt' >"$RUN/verified-paths" ;;
	trailing) printf 'tracked.txt\0garbage' >"$RUN/verified-paths" ;;
	empty-entry) printf 'tracked.txt\0\0' >"$RUN/verified-paths" ;;
	absolute) printf '/tracked.txt\0' >"$RUN/verified-paths" ;;
	parent) printf 'dir/../tracked.txt\0' >"$RUN/verified-paths" ;;
	esac
	invoke_commit_triage "$STOP"
	assert_eq "$RC:$(stop_hash):$(head_oid):$([[ ! -e "$(stop_lock_path "$LEDGER")" ]] || echo locked)" \
		"2:$before:$starting_head:" "Codex commit-triage refuses $input paths and releases the lock"
done
printf '%s\0' tracked.txt >"$RUN/verified-paths"
printf 'outside the approved fix\n' >"$REPO/unrelated"
git -C "$REPO" add -- unrelated
refused "commit-triage with unrelated staged content" --commit-triage --paths-file "$RUN/verified-paths" --expected-tree "$expected_tree" <"$RUN/message"
assert_eq "$(git -C "$REPO" diff --cached --name-only)" unrelated "Codex: staging refusal leaves the original index intact"

if [[ -x /bin/bash ]]; then
	lock_guards=("$CODEX_LIB/state-path-guard.sh")
	if [[ "$(/bin/bash -c 'printf "%s" "${BASH_VERSINFO[0]}"')" == 3 ]]; then
		sed 's/^[[:space:]]*gauntlet_stop_lock=/	local gauntlet_stop_lock=/' \
			"$CODEX_LIB/state-path-guard.sh" >"$mutant_lib/state-path-guard.sh"
		lock_guards+=("$mutant_lib/state-path-guard.sh")
	fi
	for exit_status in 0 1 2 3 4; do
		for guard in "${lock_guards[@]}"; do
			RC=0
			lock_ledger="$RUN/lock-probe.json"
			/bin/bash -euc '
				. "$1"
				finish() { printf "%s\n" "$gauntlet_stop_lock"; exit "$1"; }
				gauntlet_with_stop_lock "$2" test finish "$3"
			' _ "$guard" "$lock_ledger" "$exit_status" >"$WORK/locked-path" 2>"$WORK/err" || RC=$?
			lock_dir="$(cat "$WORK/locked-path")"
			got="$RC:$([[ -n "$lock_dir" && ! -d "$lock_dir" ]] || echo locked)"
			if [[ "$guard" == "$CODEX_LIB/"* ]]; then
				assert_eq "$got" "$exit_status:" "Codex /bin/bash: lock releases and preserves explicit exit $exit_status"
			else
				assert_eq "$got" '1:locked' "Codex Bash 3: local lock variable leaks on explicit exit $exit_status"
				if [[ -d "$lock_dir" ]]; then
					rm -f -- "$lock_dir/token"
					rmdir -- "$lock_dir"
				fi
			fi
		done
	done
fi

probe_long_lock_name() (
	local guard="$1" name lock_dir
	name="$(printf 'a%.0s' {1..240}).json"
	lock_dir="$(/bin/bash -euc '
		. "$1"
		inspect() { test -d "$gauntlet_stop_lock" && printf "%s\n" "$gauntlet_stop_lock"; }
		gauntlet_with_stop_lock "$2" test inspect
	' _ "$guard" "$RUN/$name")" &&
		[[ -n "$lock_dir" && ! -e "$lock_dir" ]]
)
sed -E 's@^([[:space:]]*)(lock_path|gauntlet_stop_lock)="\$lock_namespace/\$ledger_name"@\1\2="${1%.json}.root-cause-stop.lock"@' \
	"$CODEX_LIB/state-path-guard.sh" >"$mutant_lib/state-path-guard.sh"
if probe_long_lock_name "$CODEX_LIB/state-path-guard.sh"; then pass "Codex lock accepts a 245-byte ledger name"; else fail "long ledger lock"; fi
if probe_long_lock_name "$mutant_lib/state-path-guard.sh" 2>/dev/null; then fail "long ledger lock mutant survived"; else pass "long ledger lock catches the unbounded basename"; fi

probe_reserved_lock_ledger() (
	local lib="$1" name rc
	shift
	new_run
	if [[ "$#" -eq 0 ]]; then
		set -- .root-cause-stop.lock.json .ROOT-CAUSE-STOP.LOCK.json '.root-cauſe-ſtop.locK.json'
	fi
	for name in "$@"; do
		rc=0
		"$lib/convergence-ledger.sh" --init --ledger "${LEDGER%/*}/$name" --target t >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 ]] || return 1
		rc=0
		"$lib/root-cause-stop.sh" --prior --ledger "${LEDGER%/*}/$name" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 ]] || return 1
	done
	[[ ! -e "$(stop_lock_path "$LEDGER")" ]]
)
reserved_mutant="$WORK/reserved-mutant"
mkdir "$reserved_mutant"
cp "$CODEX_LIB/"{convergence-ledger,root-cause-stop,gauntlet-common,root-causes-common}.sh "$reserved_mutant/"
sed '/^gauntlet_is_stop_lock_ledger() {/a\
	return 1
' "$CODEX_LIB/state-path-guard.sh" >"$reserved_mutant/state-path-guard.sh"
if probe_reserved_lock_ledger "$CODEX_LIB"; then
	pass "Codex ledger and stop entry points reserve the lock namespace"
else
	fail "Codex accepts a ledger whose run directory would occupy the lock"
fi
if probe_reserved_lock_ledger "$reserved_mutant"; then
	fail "Codex lock namespace mutation survived"
else
	pass "Codex catches removal of the lock namespace reservation"
fi

probe_public_fixer_close() (
	local script="$1" before
	pending
	ok --begin-triage --start-oid "$(head_oid)"
	commit_file tracked.txt external
	before="$(stop_hash)"
	run_stop "$script" --mark-triaged --commit "$(head_oid)" --path fixer
	[[ "$RC" == 2 && "$(stop_hash)" == "$before" ]]
)
# Reintroduce a public fixer close in a copy of the CLI.
sed '/mark-triaged) \[\[ "\$triage_path" == redesign/s/== redesign/!= other/; /mark-triaged) with_stop_lock mark_triaged/c\
mark-triaged) if [[ "$triage_path" == fixer ]]; then with_stop_lock legacy_fixer_close; else with_stop_lock mark_triaged; fi ;;
' "$CODEX_LIB/root-cause-stop.sh" >"$mutant_lib/root-cause-stop.sh"
sed '/^mode=""/i\
legacy_fixer_close() { load_open_stop; close_triage "$commit" fixer "$(repo_git symbolic-ref HEAD)"; }\
' "$mutant_lib/root-cause-stop.sh" >"$mutant_lib/public-fixer-close.sh"
cp "$CODEX_LIB/state-path-guard.sh" "$mutant_lib/state-path-guard.sh"
if probe_public_fixer_close "$CODEX_LIB/root-cause-stop.sh"; then pass "Codex rejects the public fixer closure"; else fail "public fixer closure"; fi
if probe_public_fixer_close "$mutant_lib/public-fixer-close.sh"; then fail "public fixer closure mutant survived"; else pass "public fixer closure catches the restored bypass"; fi

probe_init_during_commit() (
	prepare_triage_commit
	local ledger_script="$1" init_ledger_path="$LEDGER" report_before
	if [[ "${2:-}" == alias ]]; then
		init_ledger_path="./${LEDGER##*/}"
	fi
	ok --write-triage-report --round 2 <<<'{}'
	report_before="$(file_hash "$report")"
	[[ "$report_before" != absent ]] || return 1
	printf '%s\n' "$ledger_script" "$init_ledger_path" >"$REPO/.git/triage-init-fixture"
	cat >"$REPO/.git/hooks/pre-commit" <<'HOOK'
#!/bin/bash
{
	IFS= read -r ledger_script
	IFS= read -r ledger
} <.git/triage-init-fixture
rc=0
if [[ "$ledger" == ./* ]]; then
	cd -- .gauntlet || exit 1
fi
"$ledger_script" --init --force --ledger "$ledger" --target t >&2 || rc=$?
printf 'init-during-commit=%s\n' "$rc" >&2
HOOK
	chmod +x "$REPO/.git/hooks/pre-commit"
	invoke_commit_triage "$STOP"
	[[ "$RC" == 0 && "$ERR" == *"cannot acquire"* && "$ERR" == *"init-during-commit=1"* &&
		"$(field status)" == triaged && "$(round_count)" == 2 && -f "$report" &&
		"$(file_hash "$report")" == "$report_before" && ! -e "$(stop_lock_path "$LEDGER")" ]] || return 1
	(cd "$REPO" && "$ledger_script" --init --force --ledger "$LEDGER" --target t) &&
		[[ "$(round_count)" == 0 && ! -e "$STOP_FILE" && ! -e "$report" && ! -e "$(stop_lock_path "$LEDGER")" ]]
)

init_mutant="$WORK/init-mutant"
mkdir -- "$init_mutant"
ln -s "$CODEX_LIB/state-path-guard.sh" "$CODEX_LIB/gauntlet-common.sh" "$init_mutant/"
sed 's/gauntlet_with_stop_lock "$LEDGER_PATH" convergence-ledger init_ledger/init_ledger/' \
	"$CODEX_LIB/convergence-ledger.sh" >"$init_mutant/convergence-ledger.sh"
chmod +x "$init_mutant/convergence-ledger.sh"
if probe_init_during_commit "$LEDGER_SH"; then
	pass "Codex: force init cannot clear the stop or report during the commit and can run after it"
else
	fail "Codex: force init and commit are not serialized"
fi
if probe_init_during_commit "$init_mutant/convergence-ledger.sh"; then
	fail "Codex: force init lock mutant survived"
else
	pass "Codex: force init regression catches its mutant"
fi
if probe_init_during_commit "$LEDGER_SH" alias; then
	pass "Codex: init from inside .gauntlet contends for the same stop lock"
else
	fail "Codex: an alternate spelling bypasses the stop lock"
fi
if probe_init_during_commit "$init_mutant/convergence-ledger.sh" alias; then
	fail "Codex: aliased init lock mutant survived"
else
	pass "Codex: alias regression catches the missing init lock"
fi

pending
mkdir -p "$REPO/sub"
printf '%s\n' '### Files to Modify' '- `a.sh`' >"$REPO/plan.md"
printf '%s\n' '### Files to Modify' '- `elsewhere.sh`' >"$REPO/sub/plan.md"
scope_out="$(cd "$REPO/sub" && "$STOP" --scope-check --key "$K1" --plan plan.md --ledger "$LEDGER")"
assert_eq "$scope_out" in_scope "Codex: a checkout-relative plan wins over a caller-relative shadow"
sed 's/plan="$repo_root\/$plan"/plan="$PWD\/$plan"/' "$CODEX_LIB/root-cause-stop.sh" >"$mutant_lib/root-cause-stop.sh"
scope_out="$(cd "$REPO/sub" && "$mutant_lib/root-cause-stop.sh" --scope-check --key "$K1" --plan plan.md --ledger "$LEDGER")"
assert_eq "$scope_out" "needs_input: a cluster file is outside the plan scope paths" "Codex: caller-relative plan mutant reads the shadow"

race_stop_answers() {
	local race_stop="$1" pid rival_rc=0 reopen_rc=0 i
	pending
	ok --escalate --reason needs_input
	mkdir "$RUN/shim"
	cat >"$RUN/shim/jq" <<'SH'
#!/bin/bash
if [[ "$*" == *'.stop_branch == $current'* ]]; then
	: >"$RACE_SIGNAL/reached"
	for ((i=0; i<500; i++)); do
		[[ ! -e "$RACE_SIGNAL/continue" ]] || break
		sleep 0.01
	done
fi
exec "$REAL_JQ" "$@"
SH
	chmod +x "$RUN/shim/jq"
	RACE_SIGNAL="$RUN" REAL_JQ="$(command -v jq)" PATH="$RUN/shim:$PATH" \
		"$race_stop" --reopen --ledger "$LEDGER" >"$RUN/reopen-output" 2>&1 &
	pid=$!
	for ((i = 0; i < 500; i++)); do
		[[ ! -e "$RUN/reached" ]] || break
		sleep 0.01
	done
	if [[ -e "$RUN/reached" ]]; then
		"$CODEX_LIB/root-cause-stop.sh" --resolve --as waived --ledger "$LEDGER" >/dev/null 2>&1 || rival_rc=$?
	else
		rival_rc=2
	fi
	: >"$RUN/continue"
	wait "$pid" || reopen_rc=$?
	[[ "$rival_rc:$reopen_rc:$(field status):$(field reopened)" == "$2" ]]
}

cp "$CODEX_LIB/state-path-guard.sh" "$mutant_lib/state-path-guard.sh"
if race_stop_answers "$CODEX_LIB/root-cause-stop.sh" 1:0:pending_triage:true; then
	pass "Codex: an overlapping waiver cannot replace a validated reopen"
else
	fail "Codex: stop answers are not serialized"
fi
sed 's/escalate | reopen | resolve) with_stop_lock "$mode"/escalate | reopen | resolve) "$mode"/' "$CODEX_LIB/root-cause-stop.sh" >"$mutant_lib/root-cause-stop.sh"
if race_stop_answers "$mutant_lib/root-cause-stop.sh" 0:0:pending_triage:true; then
	pass "Codex: unlocked reopen overwrites a successful waiver"
else
	fail "Codex: concurrent-answer mutation did not reproduce the overwrite"
fi

# --- Claude triage commit ----------------------------------------------------
# The lib is byte-identical across mirrors (test-applier-bundle-parity.sh), so
# the Codex section above is replayed against the Claude mirror rather than
# copied, which keeps both mirrors on the same cases and mutants.
claude_triage_section="$(sed -n '/^# --- Codex triage commit/,/^# --- Claude triage commit/p' "${BASH_SOURCE[0]}" | sed '$d')"
claude_triage_section="$(sed -e 's/\$CODEX_LIB/$CLAUDE_LIB/g' -e 's/^m=skein-codex$/m=skein/' \
	-e 's/"Codex\([ :]\)/"Claude\1/g' -e 's#"\$WORK/mutant-lib"#"$WORK/claude-mutant-lib"#' \
	-e 's#"\$WORK/init-mutant"#"$WORK/claude-init-mutant"#' \
	-e 's#"\$WORK/reserved-mutant"#"$WORK/claude-reserved-mutant"#' <<<"$claude_triage_section")"
if [[ "$claude_triage_section" == *'use_mirror "$CLAUDE_LIB"'* && "$claude_triage_section" != *CODEX_LIB* &&
	"$claude_triage_section" != *'"Codex'* && "$claude_triage_section" == *claude-mutant-lib* &&
	"$claude_triage_section" == *claude-reserved-mutant* ]]; then
	pass "Claude: triage-commit replay targets only the Claude mirror"
	codex_mutant_lib="$mutant_lib"
	eval "$claude_triage_section"
	mutant_lib="$codex_mutant_lib"
else
	fail "Claude: triage-commit replay still references the Codex mirror"
fi

# --- Round 6 stop-lock and triage regressions --------------------------------
use_mirror "$CODEX_LIB"
m=skein-codex

probe_ledger_lock() (
	local lib="$1" mode="$2" token="${3:-}" rc=0 before
	local -a args
	new_run
	ledger_row
	before="$(file_hash "$LEDGER")"
	case "$mode" in
	append) args=(--count 1 --structural 0 --local 1 --pass-type full --quarantine 0) ;;
	epoch) args=(--mark-epoch) ;;
	bind) args=(--bind-review-scope --review-base "$(head_oid)" --review-head "$(head_oid)" --review-branch "$(branch)") ;;
	esac
	mkdir -- "$(stop_lock_path "$LEDGER")"
	printf '%s\n' holder >"$(stop_lock_path "$LEDGER")/token"
	(cd "$REPO" && GAUNTLET_STOP_LOCK_TOKEN="$token" "$lib/convergence-ledger.sh" --ledger "$LEDGER" --target t "${args[@]}") >"$WORK/out" 2>"$WORK/err" || rc=$?
	[[ "$rc" == 1 && "$(file_hash "$LEDGER")" == "$before" &&
	"$(cat "$(stop_lock_path "$LEDGER")/token")" == holder ]] &&
		grep -Fq 'cannot acquire' "$WORK/err"
)

r6_lib="$WORK/r6-lib"
mkdir -- "$r6_lib"
cp "$CODEX_LIB/"*.{sh,jq} "$r6_lib/"
r6_mutation_probe() {
	local label="$1" script="$2" mutation="$3" probe="$4" source_lib="${STOP%/*}"
	shift 4
	cp "$source_lib/$script" "$r6_lib/$script"
	if "$probe" "$r6_lib" "$@"; then pass "$m: $label"; else fail "$m: $label"; fi
	sed "$mutation" "$source_lib/$script" >"$r6_lib/$script"
	if cmp -s "$source_lib/$script" "$r6_lib/$script" || ! bash -n "$r6_lib/$script" ||
		"$probe" "$r6_lib" "$@"; then
		fail "$m: $label mutation survived"
	else
		pass "$m: $label catches its mutation"
	fi
	cp "$source_lib/$script" "$r6_lib/$script"
}

r6_mutation_probe 'append fails fast under another holder' convergence-ledger.sh 's/gauntlet_with_stop_lock "$LEDGER_PATH" convergence-ledger append_round/append_round/' probe_ledger_lock append
r6_mutation_probe 'epoch writes fail fast under another holder' convergence-ledger.sh 's/gauntlet_with_stop_lock "$LEDGER_PATH" convergence-ledger mark_epoch/mark_epoch/' probe_ledger_lock epoch
r6_mutation_probe 'scope writes fail fast under another holder' convergence-ledger.sh 's/gauntlet_with_stop_lock "$LEDGER_PATH" convergence-ledger bind_review_scope/bind_review_scope/' probe_ledger_lock bind
r6_mutation_probe 'a stale exported token grants no access' state-path-guard.sh 's/"$GAUNTLET_STOP_LOCK_TOKEN" == "$gauntlet_stop_lock_holder"/-n "$gauntlet_stop_lock_holder"/' probe_ledger_lock append stale

probe_independent_locks() (
	local lib="$1" other
	new_run
	other="${LEDGER%/*}/other.json"
	/bin/bash -euc '
		. "$1"
		hold_first() {
			local rc=0
			GAUNTLET_STOP_LOCK_TOKEN= /bin/bash -euc \
				'\''. "$1"; gauntlet_with_stop_lock "$2" second true'\'' _ "$1" "$2" 2>"$6" || rc=$?
			[[ "$rc" == 1 ]] && grep -Fq "cannot acquire" "$6" || return 1
			GAUNTLET_STOP_LOCK_TOKEN= /bin/bash -euc \
				'\''. "$1"; gauntlet_with_stop_lock "$2" second ls -d -- "$3" "$4"'\'' _ "$1" "$3" "$4" "$5" >/dev/null
		}
		gauntlet_with_stop_lock "$2" first hold_first "$@"
	' _ "$lib/state-path-guard.sh" "$LEDGER" "$other" "$(stop_lock_path "$LEDGER")" "$(stop_lock_path "$other")" "$WORK/err" &&
		[[ ! -e "$(stop_lock_path "$LEDGER")" && ! -e "$(stop_lock_path "$other")" ]]
)
r6_mutation_probe 'independent ledgers can hold locks concurrently while one ledger still fails fast' state-path-guard.sh \
	's@"$lock_namespace/$ledger_name"@"$lock_namespace/shared"@' probe_independent_locks

r6_mutation_probe 'suffixless aliases cannot be ledgers' state-path-guard.sh \
	's/(\$folded | index(\$reserved)) != null or //' \
	probe_reserved_lock_ledger .root-cause-stop.lock .ROOT-CAUSE-STOP.LOCK '.root-cauſe-ſtop.locK'
r6_mutation_probe 'the lock namespace cannot contain another ledger' state-path-guard.sh \
	's/(\$folded | index(\$reserved)) != null/\$folded[-1] == \$reserved/' \
	probe_reserved_lock_ledger '.root-cauſe-ſtop.locK/nested.json' .root-cause-stop.lock/nested.json
probe_relative_lock_namespace() (
	local lib="$1" rc=0
	new_run
	cd "${LEDGER%/*}/.root-cause-stop.lock" || return 1
	"$lib/convergence-ledger.sh" --init --ledger nested.json --target t >"$WORK/out" 2>"$WORK/err" || rc=$?
	[[ "$rc" == 2 && ! -e nested.json ]] && grep -Fq 'reserved stop-lock ledger name' "$WORK/err"
)
r6_mutation_probe 'relative ledger paths cannot occupy the lock namespace' state-path-guard.sh \
	'/ledger_name="$(pwd -P)\/\$ledger_name"/d' probe_relative_lock_namespace
r6_mutation_probe 'st ligatures reserve the lock namespace' state-path-guard.sh \
	's/ | gsub("\[\\ufb05\\ufb06\]"; "st")//' \
	probe_reserved_lock_ledger '.root-cause-ﬅop.lock' '.root-cause-ﬆop.lock.json'
r6_mutation_probe 'directory spellings reserve the lock namespace' state-path-guard.sh \
	'/^[[:space:]]*while \[\[ "\$ledger_name" ==/,/^[[:space:]]*done/d' \
	probe_reserved_lock_ledger .root-cause-stop.lock/ .root-cause-stop.lock/. .root-cause-stop.lock.json/

probe_interrupted_append() (
	local lib="$1" fixture
	new_run
	fixture="$(mktemp -d "$WORK/append-signal.XXXXXX")"
	cat >"$fixture/jq" <<'SHIM'
#!/bin/bash
for arg in "$@"; do
	if [[ "$arg" == */ledger-promote.jq ]]; then
		: >"$APPEND_FIXTURE/ready"
		until [[ -e "$APPEND_FIXTURE/release" ]]; do sleep 0.02; done
		"$APPEND_REAL_JQ" "$@"
		rc=$?
		: >"$APPEND_FIXTURE/done"
		exit "$rc"
	fi
done
exec "$APPEND_REAL_JQ" "$@"
SHIM
	chmod +x "$fixture/jq"
	APPEND_REAL_JQ="$(command -v jq)" python3 -I - "$fixture" "$lib/convergence-ledger.sh" "$LEDGER" "$(stop_lock_path "$LEDGER")" <<'PY'
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

fixture, script, ledger, lock = map(Path, sys.argv[1:])
command = ["/bin/bash", script, "--ledger", ledger, "--target", "t",
           "--count", "1", "--structural", "0", "--local", "1",
           "--pass-type", "full", "--quarantine", "0"]
env = dict(os.environ, APPEND_FIXTURE=str(fixture), PATH=f"{fixture}:{os.environ['PATH']}")

def wait_for(predicate):
    deadline = time.monotonic() + 8
    while not predicate():
        if time.monotonic() >= deadline:
            raise SystemExit("timed out waiting for the append fixture")
        time.sleep(0.02)

with (fixture / "cli.log").open("w") as log:
    cli = subprocess.Popen(command, cwd=ledger.parent.parent, env=env,
                           stdout=log, stderr=log)
    try:
        wait_for(lambda: (fixture / "ready").is_file() and lock.is_dir())
        cli.send_signal(signal.SIGTERM)
        (fixture / "release").touch()
        rc = cli.wait(timeout=8)
        lock_after_exit = lock.exists()
    finally:
        (fixture / "release").touch()
        if cli.poll() is None:
            cli.kill()
            cli.wait()

wait_for(lambda: (fixture / "done").is_file() and not lock.exists())
rounds_before_retry = len(json.loads(ledger.read_text())["rounds"])
assert not list(ledger.parent.glob(".ledger.*"))
subprocess.run(command, cwd=ledger.parent.parent, check=True, stdout=subprocess.DEVNULL)
rounds_after_retry = len(json.loads(ledger.read_text())["rounds"])
if rc not in (-signal.SIGTERM, 128 + signal.SIGTERM) or (
    lock_after_exit, rounds_before_retry, rounds_after_retry
) != (False, 0, 1):
    raise SystemExit(f"CLI exit {rc}, lock at exit {lock_after_exit}, "
                     f"rounds before/after retry {rounds_before_retry}/{rounds_after_retry}")
PY
)
r6_mutation_probe 'SIGTERM of the Bash CLI prevents a paused append from publishing' state-path-guard.sh \
	'/^gauntlet_with_stop_lock() {/,/^}/ { s/^gauntlet_with_stop_lock() {/gauntlet_with_stop_lock() (/; s/^}$/)/; }' probe_interrupted_append

probe_missing_ledger_update() (
	local lib="$1" mode="$2" when="$3" rc=0 oid missing parent shim real_mkdir
	local -a args
	new_run
	oid="$(head_oid)"
	case "$mode" in
	bind) args=(--bind-review-scope --target t --review-base "$oid" --review-head "$oid" --review-branch "$(branch)") ;;
	epoch) args=(--mark-epoch) ;;
	esac
	if [[ "$when" == before ]]; then
		parent="$REPO/missing"
		missing="$parent/ledger.json"
		"$lib/convergence-ledger.sh" "${args[@]}" --ledger "$missing" >"$WORK/out" 2>"$WORK/err" || rc=$?
		[[ ! -e "$parent" ]] || return 1
	else
		shim="$(mktemp -d "$WORK/ledger-mkdir.XXXXXX")"
		real_mkdir="$(command -v mkdir)"
		cat >"$shim/mkdir" <<'SHIM'
#!/bin/bash
"$TEST_MKDIR" "$@" || exit $?
if [[ "${!#}" == "$TEST_LOCK_PATH" ]]; then
	mv -- "$TEST_LEDGER_PATH" "$TEST_LEDGER_PATH.unavailable"
fi
SHIM
		chmod +x "$shim/mkdir"
		PATH="$shim:$PATH" TEST_MKDIR="$real_mkdir" TEST_LEDGER_PATH="$LEDGER" \
			TEST_LOCK_PATH="$(stop_lock_path "$LEDGER")" \
			"$lib/convergence-ledger.sh" "${args[@]}" --ledger "$LEDGER" >"$WORK/out" 2>"$WORK/err" || rc=$?
		[[ -f "$LEDGER.unavailable" && ! -e "$(stop_lock_path "$LEDGER")" ]] || return 1
	fi
	[[ "$rc" == 4 ]] && grep -Fq 'ledger not found' "$WORK/err"
)
for r6_update in bind epoch; do
	r6_mutation_probe "$r6_update returns 4 when the ledger parent is absent" convergence-ledger.sh \
		'/^case "\$MODE" in$/,$ { /^[[:space:]]*require_existing_ledger$/d; }' probe_missing_ledger_update "$r6_update" before
	r6_mutation_probe "$r6_update revalidates the ledger under the lock" convergence-ledger.sh \
		'/^bind_review_scope() {/,/^}/ { /^[[:space:]]*require_existing_ledger$/d; }; /^mark_epoch() {/,/^}/ { /^[[:space:]]*require_existing_ledger$/d; }' \
		probe_missing_ledger_update "$r6_update" under
done

probe_nested_close() (
	local lib="$1" mode="$2"
	prepare_triage_commit
	if [[ "$mode" == repair ]]; then
		invoke_commit_triage "$STOP"
		[[ "$RC" == 0 ]] || return 1
		jq 'del(.epoch_floor)' "$LEDGER" >"$RUN/no-epoch"
		mv -- "$RUN/no-epoch" "$LEDGER"
		run_stop "$lib/root-cause-stop.sh" --repair-triage
	else
		invoke_commit_triage "$lib/root-cause-stop.sh"
	fi
	[[ "$RC" == 0 && "$(field status)" == triaged &&
	! -e "$(stop_lock_path "$LEDGER")" ]] &&
		jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
)
for r6_mode in commit repair; do
	r6_mutation_probe "$r6_mode can nest an epoch write under the stop lock" state-path-guard.sh 's/"$GAUNTLET_STOP_LOCK_TOKEN" == "$gauntlet_stop_lock_holder"/false == true/' probe_nested_close "$r6_mode"
done

probe_triage_hidden() (
	local lib="$1" phase="$2" cell="$3" before tip approved
	new_run ledger-hidden
	cd "$REPO" || return 1
	mkdir -p approved outside
	commit_file approved/tracked.txt
	commit_file outside/tracked.txt
	approved=approved
	add_round "$(row "$K1" "$approved")"
	add_round "$(row "$K1" "$approved")"
	ok --record --head-oid "$(head_oid)"
	printf 'cache\n.pytest_cache\n.ruff_cache\n.DS_Store\n' >>.git/info/exclude
	if [[ "$phase" == commit ]]; then
		ok --begin-triage --start-oid "$(head_oid)"
		prepare_verified_fix
	fi
	case "$cell" in
	ignored) printf 'cache\n' >approved/cache ;;
	assume-unchanged | skip-worktree) git update-index "--$cell" -- approved/tracked.txt ;;
	unrelated)
		mkdir -p .ruff_cache .pytest_cache
		touch .DS_Store .ruff_cache/cache .pytest_cache/cache
		git sparse-checkout set --no-cone /tracked.txt '/approved/*'
		[[ "$(git ls-files -v -- outside/tracked.txt)" == "S outside/tracked.txt" ]] || return 1
		;;
	esac
	tip="$(head_oid)"
	before="$(stop_hash)"
	if [[ "$phase" == begin ]]; then
		run_stop "$lib/root-cause-stop.sh" --begin-triage --start-oid "$tip"
	else
		if [[ "$cell" != unrelated ]]; then
			printf '%s\0' "$approved" >>"$RUN/verified-paths"
		fi
		invoke_commit_triage "$lib/root-cause-stop.sh"
	fi
	if [[ "$cell" == unrelated ]]; then
		[[ "$RC" == 0 && -f .DS_Store && -f .ruff_cache/cache && -f .pytest_cache/cache ]] || return 1
		if [[ "$phase" == begin ]]; then
			[[ "$(field triage_start_oid)" == "$tip" ]]
		else
			[[ "$(field status)" == triaged && "$(head_oid)" != "$tip" ]]
		fi
	else
		[[ "$RC" == 1 && "$ERR" == *approved/* && "$(stop_hash)" == "$before" &&
		"$(head_oid)" == "$tip" ]] && git diff --cached --quiet
	fi
)
for r6_phase in begin commit; do
	case "$r6_phase" in
	begin) r6_mutation='/^begin_triage()/,/^}/s/require_visible_triage_paths "${paths\[@\]}"/:/' ;;
	commit) r6_mutation='/^commit_triage()/,/^}/s/require_visible_triage_paths "${paths\[@\]}"/:/' ;;
	esac
	for r6_cell in ignored assume-unchanged skip-worktree; do
		r6_mutation_probe "$r6_phase rejects scoped $r6_cell before state or index writes" root-cause-stop.sh "$r6_mutation" probe_triage_hidden "$r6_phase" "$r6_cell"
	done
	r6_mutation_probe "$r6_phase accepts unrelated caches and sparse index entries" root-cause-stop.sh \
		'/^require_visible_triage_paths()/,/^}/s/-z -- "$@"/-z --/; s/) and selected(path):/):/; s/elif selected(entry):/else:/' \
		probe_triage_hidden "$r6_phase" unrelated
done

# Git reports a name in the form it was stored (precomposeUnicode is off here,
# so macOS behaves like Linux). The lookup must match either Unicode form.
probe_triage_unicode() (
	local lib="$1" cell="$2" stored="$3" cluster="$4" before nfc nfd
	nfc=$'caf\xc3\xa9.txt'
	nfd=$'cafe\xcc\x81.txt'
	if [[ "$stored" == nfc ]]; then stored="$nfc"; else stored="$nfd"; fi
	if [[ "$cluster" == nfc ]]; then cluster="$nfc"; else cluster="$nfd"; fi
	new_run ledger-unicode
	cd "$REPO" || return 1
	git config core.precomposeUnicode false
	case "$cell" in
	ignored)
		printf '%s\n' "$stored" >>.git/info/exclude
		printf 'x\n' >"$stored"
		;;
	skip-worktree)
		commit_file "$stored"
		git update-index --skip-worktree -- "$stored"
		;;
	esac
	add_round "$(row "$K1" "$cluster")"
	add_round "$(row "$K1" "$cluster")"
	ok --record --head-oid "$(head_oid)"
	before="$(stop_hash)"
	run_stop "$lib/root-cause-stop.sh" --begin-triage --start-oid "$(head_oid)"
	[[ "$RC" == 1 && "$(stop_hash)" == "$before" ]] || return 1
	case "$cell" in
	ignored) [[ "$ERR" == *"ignored untracked triage path"* ]] ;;
	skip-worktree) [[ "$ERR" == *"flagged index entry on triage path"* ]] ;;
	esac
)
for r7_cell in ignored skip-worktree; do
	r6_mutation_probe "begin matches a decomposed cluster path to a composed $r7_cell entry" root-cause-stop.sh \
		's/{posixpath.normpath(nfc(path)) for/{posixpath.normpath(path) for/' probe_triage_unicode "$r7_cell" nfc nfd
	r6_mutation_probe "begin matches a composed cluster path to a decomposed $r7_cell entry" root-cause-stop.sh \
		'/^    path = nfc(path)$/d' probe_triage_unicode "$r7_cell" nfd nfc
done

probe_dirty_commit_hook() (
	local lib="$1" cell="$2" tip
	prepare_triage_commit unlisted-tracked
	cd "$REPO" || return 1
	case "$cell" in
	inside)
		hook='printf "hook edit\n" >> tracked.txt'
		changed=tracked.txt
		;;
	outside)
		hook='printf "hook edit\n" >> other.txt'
		changed=other.txt
		;;
	deleted)
		rm -- other.txt
		printf '%s\0' other.txt >>"$RUN/verified-paths"
		approve_triage_paths
		hook='printf "hook edit\n" > other.txt'
		changed=other.txt
		;;
	esac
	printf '#!/bin/sh\n%s\n' "$hook" >.git/hooks/post-commit
	chmod +x .git/hooks/post-commit
	tip="$(head_oid)"
	invoke_commit_triage "$lib/root-cause-stop.sh"
	[[ "$RC" == 4 && "$ERR" == *"path differs from the triage commit: $changed"* &&
		"$(field status):$(field triage_commit_intent.tree)" == "pending_triage:$expected_tree" &&
		"$(head_oid)" != "$tip" && "$(git rev-parse 'HEAD^{tree}')" == "$expected_tree" &&
		"$(tail -1 "$changed")" == "hook edit" ]] || return 1
	run_stop "$lib/root-cause-stop.sh" --resume-triage
	[[ "$RC" == 4 && "$(field status)" == pending_triage ]] &&
		jq -e 'has("epoch_floor") | not' "$LEDGER" >/dev/null
)
for r6_cell in inside outside deleted; do
	r6_mutation_probe "hook drift ($r6_cell) leaves changes and pending intent" root-cause-stop.sh 's/verify_triage_worktree "$commit"/:/' probe_dirty_commit_hook "$r6_cell"
done

probe_required_triage_report() (
	local lib="$1" cell="$2" before tip
	prepare_triage_commit
	before="$(stop_hash)"
	tip="$(head_oid)"
	rm -- "$report"
	case "$cell" in
	missing) ;;
	directory) mkdir "$report" ;;
	symlink | hardlink)
		printf '{}\n' >"$RUN/valid-report.json"
		if [[ "$cell" == symlink ]]; then
			ln -s "$RUN/valid-report.json" "$report"
		else
			ln "$RUN/valid-report.json" "$report"
		fi
		;;
	duplicate) printf '{"design_deltas":[],"design_deltas":[]}\n' >"$report" ;;
	esac
	invoke_commit_triage "$lib/root-cause-stop.sh"
	[[ "$RC" == 1 && "$ERR" == *"triage-report-"* && "$(head_oid)" == "$tip" &&
	"$(stop_hash)" == "$before" ]] && git -C "$REPO" diff --cached --quiet
)
for r6_cell in missing directory symlink hardlink duplicate; do
	r6_mutation_probe "commit refuses a $r6_cell report before intent" root-cause-stop.sh \
		'/^[[:space:]]*require_triage_report$/d; s/report_hash="$(require_triage_report)" || exit 1/report_hash="$(printf '\''%064d'\'' 0)"/' \
		probe_required_triage_report "$r6_cell"
done

# --- state-path-guard helpers the stop path relies on, per mirror -------------
for lib in "$CLAUDE_LIB" "$CODEX_LIB"; do
	use_mirror "$lib"
	m="${lib#"$ROOT_DIR/plugins/"}"
	m="${m%%/*}"
	GUARD="$lib/state-path-guard.sh"

	# A resume ledger binds to the current physical checkout, and every
	# accepted spelling comes back in the one form --prepare-round accepts.
	new_run
	own="$REPO/.gauntlet/ledger-claude-t-000000000000.json"
	cp "$LEDGER" "$own"
	mkdir -p "$REPO/sub/dir"
	FOREIGN="$(mktemp -d "$WORK/foreign.XXXXXX")"
	git -C "$FOREIGN" init -q
	git -C "$FOREIGN" commit -q --allow-empty -m base
	mkdir -p "$FOREIGN/.gauntlet"
	cp "$own" "$FOREIGN/.gauntlet/${own##*/}"
	mkdir -p "$WORK/elsewhere"
	cp "$own" "$WORK/elsewhere/${own##*/}"
	ln -s "$WORK/elsewhere" "$REPO/.gauntlet-link"
	# checkout_cell CWD LEDGER [ENV...] — sets RC and OUT.
	checkout_cell() {
		local cwd="$1" ledger="$2"
		shift 2
		RC=0
		OUT="$(cd "$cwd" && env "$@" bash -c '. "$1" && gauntlet_checkout_ledger_path "$2"' _ "$GUARD" "$ledger" 2>/dev/null)" || RC=$?
	}
	for spelling in "$own" ".gauntlet/${own##*/}" "./.gauntlet/${own##*/}" ".gauntlet//${own##*/}" \
		"./.gauntlet/./${own##*/}" "$REPO//.gauntlet/${own##*/}"; do
		checkout_cell "$REPO" "$spelling"
		prepare_rc=0
		[[ "$RC" -ne 0 ]] || (cd "$REPO" && "$LEDGER_SH" --prepare-round 1 --ledger "$OUT" >/dev/null 2>&1) || prepare_rc=$?
		assert_eq "$RC:$OUT:$prepare_rc" "0:$own:0" "$m: checkout ledger: '${spelling//$REPO/REPO}' is canonical and --prepare-round accepts it"
	done
	checkout_cell "$REPO/sub/dir" "$own"
	assert_eq "$RC:$OUT" "0:$own" "$m: checkout ledger: accepted from a nested directory of the checkout"
	for cell in foreign elsewhere symlinked-dir missing not-a-ledger parent-traversal; do
		case "$cell" in
		foreign) ledger="$FOREIGN/.gauntlet/${own##*/}" ;;
		elsewhere) ledger="$WORK/elsewhere/${own##*/}" ;;
		symlinked-dir) ledger="$REPO/.gauntlet-link/${own##*/}" ;;
		missing) ledger="$REPO/.gauntlet/ledger-claude-absent-000000000000.json" ;;
		not-a-ledger) ledger="$REPO/.gauntlet/notes.json" && printf '{}\n' >"$ledger" ;;
		parent-traversal) ledger="$REPO/sub/../.gauntlet/${own##*/}" ;;
		esac
		checkout_cell "$REPO" "$ledger"
		assert_eq "$RC:$OUT" "1:" "$m: checkout ledger: refuses a $cell ledger"
	done
	# Inherited repository variables cannot redirect either side of the comparison.
	for hostile in "GIT_DIR=$FOREIGN/.git" "GIT_WORK_TREE=$FOREIGN"; do
		checkout_cell "$REPO" "$own" "$hostile"
		assert_eq "$RC:$OUT" "0:$own" "$m: checkout ledger: ${hostile%%=*} does not move the checkout"
		checkout_cell "$REPO" "$FOREIGN/.gauntlet/${own##*/}" "$hostile"
		assert_eq "$RC:$OUT" "1:" "$m: checkout ledger: ${hostile%%=*} does not admit the foreign ledger"
	done
	# The target-derived ledger of ordinary resume is the current checkout's too.
	for hostile in "GIT_DIR=$FOREIGN/.git GIT_WORK_TREE=$FOREIGN" "GIT_WORK_TREE=$FOREIGN"; do
		# shellcheck disable=SC2086  # the cell is a list of assignments
		got="$(cd "$REPO" && env $hostile bash -c '. "$1" && gc_ledger_path branch:t claude' _ "$lib/gauntlet-common.sh" 2>/dev/null)" || got="rc=$?"
		assert_eq "${got%/*}" "$REPO/.gauntlet" "$m: gc_ledger_path ignores ${hostile//$FOREIGN/FOREIGN}"
	done

	# gauntlet_guarded_atomic_write publishes the whole payload or nothing.
	# Cells: mode x destination x payload x write outcome.
	dir="$REPO/.gauntlet/aw"
	mkdir -p "$dir"
	for mode in replace once; do
		for dest in absent existing; do
			for payload in "rows"$'\n' "no newline" ""; do
				for outcome in ok write-fails; do
					rm -f -- "$dir/t.json" "$dir/.t.tmp"
					[[ "$dest" == absent ]] || printf 'old\n' >"$dir/t.json"
					before="$(file_hash "$dir/t.json")"
					RC=0
					if [[ "$outcome" == ok ]]; then
						bash -c '. "$1" && gauntlet_guarded_atomic_write "$2" "$3" t "$4" "$5"' _ "$GUARD" \
							"$dir/t.json" "$dir/.t.tmp" "$mode" "$payload" 2>/dev/null || RC=$?
					else
						# The payload write fails after a partial write.
						bash -c '. "$1"; printf() { builtin printf "%s" "${2:0:1}"; return 1; }
							gauntlet_guarded_atomic_write "$2" "$3" t "$4" "$5"' _ "$GUARD" \
							"$dir/t.json" "$dir/.t.tmp" "$mode" "$payload" 2>/dev/null || RC=$?
					fi
					label="$mode, $dest destination, $(printf '%q' "$payload"), $outcome"
					got="$RC:$([[ ! -e "$dir/.t.tmp" ]] || echo temp-left)"
					if [[ "$outcome" == ok && ! ("$mode" == once && "$dest" == existing) ]]; then
						published="$(
							cat "$dir/t.json"
							printf x
						)"
						assert_eq "$got:$published" "0::${payload}x" "$m: atomic write publishes exactly the payload: $label"
					else
						assert_eq "$got:$(file_hash "$dir/t.json")" "1::$before" "$m: atomic write leaves the destination unchanged: $label"
					fi
				done
			done
		done
	done
	printf 'left by a killed writer\n' >"$dir/.t.tmp"
	printf 'old\n' >"$dir/t.json"
	RC=0
	bash -c '. "$1" && gauntlet_guarded_atomic_write "$2" "$3" t replace new' _ "$GUARD" "$dir/t.json" "$dir/.t.tmp" 2>/dev/null || RC=$?
	assert_eq "$RC:$(cat "$dir/t.json"):$(cat "$dir/.t.tmp")" "1:old:left by a killed writer" \
		"$m: atomic write refuses an occupied temp and leaves both files alone"
	# A producer that dies mid-stream on stdin is not a payload: nothing is published from it.
	rm -f -- "$dir/.t.tmp" "$dir/t.json"
	RC=0
	{
		printf 'part'
		exit 1
	} | bash -c '. "$1" && gauntlet_guarded_atomic_write "$2" "$3" t once "complete"' _ "$GUARD" "$dir/t.json" "$dir/.t.tmp" 2>/dev/null ||
		RC="${PIPESTATUS[1]}"
	assert_eq "$RC:$(cat "$dir/t.json")" "0:complete" "$m: atomic write ignores stdin and publishes only its payload argument"
done

# --- strict-report.jq: raw input acceptance and publication -----------------
use_mirror "$CODEX_LIB"
m=skein-codex
pending
ok --begin-triage --start-oid "$(head_oid)"
while IFS='|' read -r want payload; do
	payload="${payload//@309@/$digits309}"
	payload="${payload//@308@/$digits308}"
	verdict=refuse
	if printf '%s' "$payload" | jq -ceRs -L "$CODEX_LIB" 'include "strict-report"; strict_report' >/dev/null 2>&1; then
		verdict=accept
	fi
	assert_eq "$verdict" "$want" "$m: strict report $want $(printf '%.48s' "$payload")"
	before="$(file_hash "$report")"
	write_report "$payload"
	if [[ "$want" == accept ]]; then
		assert_eq "$RC" 0 "$m: publication accepts $(printf '%.48s' "$payload")"
	else
		assert_eq "$RC:$(file_hash "$report")" "1:$before" "$m: publication refuses $(printf '%.48s' "$payload")"
	fi
done <<'CELLS'
accept|{}
accept|{"design_deltas":[]}
accept|{"design_deltas":[{"file":"a","summary":"s"}],"claimed":[]}
accept|{"a":"\ud83d\ude00"}
accept|{"a":@308@}
accept|{"a":-@308@}
accept|{"a":1.5e308}
refuse|{"design_deltas":null}
refuse|{"design_deltas":{}}
refuse|{"design_deltas":"x"}
refuse|{"design_deltas":1}
refuse|{"design_deltas":true}
refuse|{"a":"\ud800"}
refuse|{"a":"\udc00"}
refuse|{"\ud800":1}
refuse|{"a":[[{"b":"\udfff"}]]}
refuse|{"design_deltas":[{"summary":"\ud83d"}]}
refuse|{"a":@309@}
refuse|{"a":-@309@}
refuse|{"a":1e400}
refuse|{"a":NaN}
refuse|{"d":{"x":1,"\u0078":2}}
refuse|{"design_deltas":[],"design_deltas":[]}
refuse|{"a":-Infinity}
refuse|[]
refuse|null
refuse|{} {}
refuse|
CELLS

probe_publication_validator() (
	local script="$1" before
	before="$(file_hash "$report")"
	run_stop "$script" --write-triage-report --round 2 <<<'{"same":1,"same":2,"design_deltas":[]}'
	[[ "$RC" == 1 && "$(file_hash "$report")" == "$before" ]]
)
sed 's/; strict_report/; fromjson/' "$CODEX_LIB/root-cause-stop.sh" >"$mutant_lib/normalizing-writer.sh"
if probe_publication_validator "$STOP" && ! probe_publication_validator "$mutant_lib/normalizing-writer.sh"; then
	pass "Codex publication catches parse-before-validation on a duplicate key"
else
	fail "Codex publication did not distinguish strict validation from normalization"
fi

if (
	# shellcheck source=/dev/null
	. "$CODEX_LIB/state-path-guard.sh"
	TMPDIR="$WORK" GIT_INDEX_FILE=/dev/null gauntlet_clean_command bash -c \
		'[[ "$TMPDIR" == "$1" && -z "${GIT_INDEX_FILE+x}" ]]' _ "$WORK"
); then
	pass "Codex: clean command preserves TMPDIR and scrubs Git overrides"
else
	fail "Codex: clean command preserves TMPDIR and scrubs Git overrides"
fi

new_run
epoch_hash="$(file_hash "$LEDGER")"
git -C "$REPO" add -- "$LEDGER"
epoch_rc=0
(cd "$REPO" && "$CODEX_LIB/convergence-ledger.sh" --mark-epoch --ledger "$LEDGER") >/dev/null 2>&1 || epoch_rc=$?
assert_eq "$epoch_rc:$(file_hash "$LEDGER")" "2:$epoch_hash" "Codex: epoch publication refuses a tracked destination"

if (
	# shellcheck source=/dev/null
	. "$CODEX_LIB/state-path-guard.sh"
	dst="$RUN/atomic-output"
	tmp="$RUN/.atomic-output.tmp"
	printf 'previous\n' >"$dst"
	if gauntlet_guarded_atomic_generate "$dst" "$tmp" atomic-probe replace bash -c 'printf "partial\n"; exit 1'; then exit 1; fi
	[[ ! -e "$tmp" && "$(cat "$dst")" == previous ]] || exit 1
	gauntlet_guarded_atomic_generate "$dst" "$tmp" atomic-probe replace printf 'new\n\n' || exit 1
	printf 'new\n\n' | cmp -s - "$dst" || exit 1
	cd "$RUN" || exit 1
	long_leaf="$(printf 'r%.0s' {1..250})"
	gauntlet_guarded_atomic_write "$long_leaf" "" atomic-probe once result &&
		[[ "$(cat "$long_leaf")" == result ]]
); then
	pass "Codex: guarded producer preserves bytes and skips publication on failure"
else
	fail "Codex: guarded producer preserves bytes and skips publication on failure"
fi
if grep -Eq '>> *"?\$tmp|: *> *"?\$tmp' "$CODEX_LIB/state-path-guard.sh"; then
	fail "Codex: atomic writer reopens the exclusively created temp pathname"
else
	pass "Codex: atomic writer does not reopen the exclusively created temp pathname"
fi

if (
	# shellcheck source=/dev/null
	. "$CLAUDE_LIB/state-path-guard.sh"
	TMPDIR="$WORK" GIT_INDEX_FILE=/dev/null gauntlet_clean_command bash -c \
		'[[ "$TMPDIR" == "$1" && -z "${GIT_INDEX_FILE+x}" ]]' _ "$WORK"
); then
	pass "Claude: clean command preserves TMPDIR and scrubs Git overrides"
else
	fail "Claude: clean command preserves TMPDIR and scrubs Git overrides"
fi

new_run
epoch_hash="$(file_hash "$LEDGER")"
git -C "$REPO" add -- "$LEDGER"
epoch_rc=0
(cd "$REPO" && "$CLAUDE_LIB/convergence-ledger.sh" --mark-epoch --ledger "$LEDGER") >/dev/null 2>&1 || epoch_rc=$?
assert_eq "$epoch_rc:$(file_hash "$LEDGER")" "2:$epoch_hash" "Claude: epoch publication refuses a tracked destination"

if (
	# shellcheck source=/dev/null
	. "$CLAUDE_LIB/state-path-guard.sh"
	dst="$RUN/atomic-output"
	tmp="$RUN/.atomic-output.tmp"
	printf 'previous\n' >"$dst"
	if gauntlet_guarded_atomic_generate "$dst" "$tmp" atomic-probe replace bash -c 'printf "partial\n"; exit 1'; then exit 1; fi
	[[ ! -e "$tmp" && "$(cat "$dst")" == previous ]] || exit 1
	gauntlet_guarded_atomic_generate "$dst" "$tmp" atomic-probe replace printf 'new\n\n' || exit 1
	printf 'new\n\n' | cmp -s - "$dst" || exit 1
	cd "$RUN" || exit 1
	long_leaf="$(printf 'r%.0s' {1..250})"
	gauntlet_guarded_atomic_write "$long_leaf" "" atomic-probe once result &&
		[[ "$(cat "$long_leaf")" == result ]]
); then
	pass "Claude: guarded producer preserves bytes and skips publication on failure"
else
	fail "Claude: guarded producer preserves bytes and skips publication on failure"
fi
if grep -Eq '>> *"?\$tmp|: *> *"?\$tmp' "$CLAUDE_LIB/state-path-guard.sh"; then
	fail "Claude: atomic writer reopens the exclusively created temp pathname"
else
	pass "Claude: atomic writer does not reopen the exclusively created temp pathname"
fi

# --- Claude strict-report.jq ------------------------------------------------
# Replays the Codex strict-report section against the Claude mirror, as the
# triage-commit section is replayed above.
claude_strict_section="$(awk '/^# --- strict-report.jq/ { on = 1 } on { print } on && seen && /^fi$/ { exit } /Codex publication catches/ { seen = 1 }' "${BASH_SOURCE[0]}")"
claude_strict_section="$(sed -e 's/\$CODEX_LIB/$CLAUDE_LIB/g' -e 's/^m=skein-codex$/m=skein/' \
	-e 's/"Codex\([ :]\)/"Claude\1/g' <<<"$claude_strict_section")"
if [[ "$claude_strict_section" == *'use_mirror "$CLAUDE_LIB"'* && "$claude_strict_section" != *CODEX_LIB* &&
	"$claude_strict_section" != *'"Codex'* && "$claude_strict_section" == *'Claude publication catches'* ]]; then
	pass "Claude: strict-report replay targets only the Claude mirror"
	codex_mutant_lib="$mutant_lib"
	mutant_lib="$WORK/claude-mutant-lib"
	eval "$claude_strict_section"
	mutant_lib="$codex_mutant_lib"
else
	fail "Claude: strict-report replay still references the Codex mirror"
fi

# --- Claude round 6 ---------------------------------------------------------
# Replays the Round 6 stop-lock and triage section against the Claude mirror,
# as the sections above are replayed.
claude_r6_section="$(sed -n '/^# --- Round 6 stop-lock/,/^# --- state-path-guard helpers/p' "${BASH_SOURCE[0]}" | sed '$d')"
claude_r6_section="$(sed -e 's/\$CODEX_LIB/$CLAUDE_LIB/g' -e 's/^m=skein-codex$/m=skein/' \
	-e 's/"Codex\([ :]\)/"Claude\1/g' -e 's/"Round 6: /"Claude round 6: /g' \
	-e 's#"\$WORK/r6-lib"#"$WORK/claude-r6-lib"#' <<<"$claude_r6_section")"
if [[ "$claude_r6_section" == *'use_mirror "$CLAUDE_LIB"'* && "$claude_r6_section" != *CODEX_LIB* &&
	"$claude_r6_section" != *'"Codex'* && "$claude_r6_section" != *'"Round 6'* &&
	"$claude_r6_section" == *claude-r6-lib* && "$claude_r6_section" == *$'\nm=skein\n'* ]]; then
	pass "Claude: round 6 replay targets only the Claude mirror"
	eval "$claude_r6_section"
else
	fail "Claude: round 6 replay still references the Codex mirror"
fi

# --- Round 7 Codex stop and lock regressions --------------------------------
use_mirror "$CODEX_LIB"
m=skein-codex
r6_lib="$WORK/r6-lib"

probe_round7_stop() (
	local lib="$1" cell="$2" start before n limit entry git_dir state target original
	local REPO RUN LEDGER STOP_FILE report report_tmp STOP LEDGER_SH
	use_mirror "$lib"
	case "$cell" in
	large)
		new_run
		start="$(head_oid)"
		# On Linux ARG_MAX is a quarter of the stack limit. A small stack keeps the
		# cluster over the limit with an eighth of the files, so the probe, which
		# runs six times per mirror, takes seconds. macOS has a fixed ARG_MAX.
		ulimit -S -s 1024 2>/dev/null || true
		limit="$(getconf ARG_MAX)"
		n=$((limit / 200 + 1))
		for entry in 1 2; do
			write_round "$entry"
			jq -nc --arg key "$K1" --argjson count "$n" --argjson round "$entry" '
				range($count) | tostring as $id | {v: 1, round: $round, root_cause_key: $key,
					finding_key: (("0000000000000000000000000000000000000000" + $id)[-40:]),
					file: (("dir/" + ("a" * 210)) + $id), label: "ordering", mechanism: "teardown order", text: "t"}
			' >"$RUN/round-$entry/root-causes.jsonl" || return 1
			oids "$entry" "$start" "$start"
			ledger_row
		done
		run --check
		[[ "$RC" == 0 && "${#OUT}" -gt "$limit" ]] || return 1
		run --record --head-oid "$(head_oid)"
		[[ "$RC" == 0 ]] || return 1
		run --check
		[[ "$RC" == 0 && "${#OUT}" -gt "$limit" ]] || return 1
		run --scope-check --key "$K1" --plan "$RUN/plan"
		[[ "$RC" == 0 && "$OUT" == needs_input:* ]] || return 1
		printf '### Files to Modify\n- `dir/`\n' >"$RUN/plan"
		run --scope-check --key "$K1" --plan "$RUN/plan"
		[[ "$RC:$OUT" == 0:in_scope && "$(field 'cluster.findings | length')" -eq $((n * 2)) ]] || return 1
		run --begin-triage --start-oid "$start"
		if [[ "$RC" != 0 || "$(field triage_start_oid)" != "$start" ]]; then
			printf 'large cluster --begin-triage rc=%s: %s\n' "$RC" "$ERR" >&2
			return 1
		fi
		run --write-triage-report --round 2 <<<'{}'
		[[ "$RC" == 0 ]] || return 1
		jq -j '.stops[0].cluster.files[] | ., "\u0000"' "$STOP_FILE" >"$RUN/verified-paths" || return 1
		[[ "$(wc -c <"$RUN/verified-paths")" -gt "$limit" ]] || return 1
		mkdir -- "$REPO/dir" || return 1
		while IFS= read -r -d '' entry; do printf 'fixed\n' >"$REPO/$entry" || return 1; done <"$RUN/verified-paths"
		printf 'triage large cluster\n' >"$RUN/message"
		approve_triage_paths
		invoke_commit_triage "$STOP"
		if [[ "$RC" != 0 ]]; then
			printf 'large cluster --commit-triage rc=%s: %s\n' "$RC" "$ERR" >&2
			return 1
		fi
		[[ "$OUT" == "$(head_oid)" && "$(field status)" == triaged &&
		"$(git -C "$REPO" rev-parse 'HEAD^{tree}')" == "$expected_tree" ]] || return 1
		jq -e '.epoch_floor == 3' "$LEDGER" >/dev/null
		;;
	phase | phase-empty | phase-nbsp-empty | phase-nbsp-label | phase-blank | phase-nbsp-blank)
		new_run
		if [[ "$cell" == phase ]]; then
			add_round "$(row "$K1" one)" "$(row "$K1" two)" "$(row "$K1" three)" "$(row "$K1" four)" "$(row "$K1" five)"
			add_round "$(row "$K1" one)"
		else
			add_round "$(row "$K1" forbidden)"
			add_round "$(row "$K1" forbidden)"
		fi
		ok --record --head-oid "$(head_oid)"
		{
			printf '## Implementation Checklist\n'
			case "$cell" in
			phase)
				printf '### Phase 2.1 — First\n**Impl files:** `one`\n'
				printf '###\tPhase\t3a\t– Second\n**Impl files:** `two`\n'
				printf '###  Phase  fourth : Third\n**Impl files:** `three`\n'
				printf '### Phase 5:Fourth\n**Impl files:** `four`\n'
				printf '###\302\240Phase\302\240six\302\240:\302\240Fifth\n**Impl files:** `five`\n'
				;;
			phase-empty) printf '### Phase 9:\n**Impl files:** `forbidden`\n' ;;
			phase-nbsp-empty) printf '### Phase\302\2409:\n**Impl files:** `forbidden`\n' ;;
			phase-nbsp-label) printf '### Phase a\302\240b: Invalid label\n**Impl files:** `forbidden`\n' ;;
			phase-blank) printf '### Phase 9:   \n**Impl files:** `forbidden`\n' ;;
			phase-nbsp-blank) printf '### Phase 9:\302\240\302\240\n**Impl files:** `forbidden`\n' ;;
			esac
		} >"$RUN/plan"
		python3 -IB - "$ROOT_DIR/plugins/skein-codex/skills" "$RUN/plan" "$cell" <<'PY' || return 1
from pathlib import Path
import sys

sys.path.insert(0, sys.argv[1])
from conduct.parser import parse_phases

phases = parse_phases(Path(sys.argv[2]).read_text(encoding="utf-8"))
expected = [("2.1", ["one"]), ("3a", ["two"]), ("fourth", ["three"]),
            ("5", ["four"]), ("six", ["five"])] if sys.argv[3] == "phase" else []
assert [(phase.label, phase.impl_files) for phase in phases] == expected
PY
		LC_ALL=C run --scope-check --key "$K1" --plan "$RUN/plan"
		if [[ "$cell" == phase ]]; then
			[[ "$RC:$OUT" == 0:in_scope ]]
		else
			[[ "$RC" == 0 && "$OUT" == needs_input:*outside* ]]
		fi
		;;
	scope-symlink)
		new_run
		add_round "$(row "$K1" approved/link/missing/sub.txt)"
		add_round "$(row "$K1" approved/link/missing/sub.txt)"
		ok --record --head-oid "$(head_oid)"
		printf '### Files to Modify\n- `approved/`\n' >"$RUN/plan"
		target="$(mktemp -d "$WORK/outside.XXXXXX")"
		mkdir "$REPO/approved"
		ln -s "$target" "$REPO/approved/link"
		run --scope-check --key "$K1" --plan "$RUN/plan"
		[[ "$RC" == 0 && "$OUT" == needs_input:*symlink* ]]
		;;
	commit-symlink)
		prepare_triage_commit
		mkdir "$REPO/approved"
		ln -s "$RUN" "$REPO/approved/link"
		printf '%s\0' tracked.txt approved/link/missing/file >"$RUN/verified-paths"
		before="$(stop_hash)"
		invoke_commit_triage "$STOP"
		[[ "$RC" == 1 && "$ERR" == *symlink* && "$(stop_hash)" == "$before" ]] &&
			git -C "$REPO" diff --cached --quiet
		;;
	begin-operation | commit-operation)
		new_run
		target="$(mktemp -d "$WORK/worktree.XXXXXX")"
		git -C "$REPO" worktree add -qb linked "$target" || return 1
		REPO="$target"
		LEDGER="$REPO/.gauntlet/ledger.json"
		RUN="${LEDGER%.json}"
		STOP_FILE="$RUN/root-cause-stop.json"
		mkdir -p "$RUN"
		report="$RUN/round-2/triage-report-${K1:0:12}.json"
		(cd "$REPO" && "$LEDGER_SH" --init --ledger "$LEDGER" --target t) >/dev/null || return 1
		record_pending_rounds
		start="$(head_oid)"
		git_dir="$(git -C "$REPO" rev-parse --absolute-git-dir)"
		if [[ "$cell" == commit-operation ]]; then
			ok --begin-triage --start-oid "$start"
			prepare_verified_fix
		fi
		before="$(stop_hash)"
		for state in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer; do
			case "$state" in
			*_HEAD) git -C "$REPO" commit-tree 'HEAD^{tree}' -p HEAD^ -m side >"$git_dir/$state" || return 1 ;;
			*) mkdir "$git_dir/$state" || return 1 ;;
			esac
			if [[ "$cell" == begin-operation ]]; then
				run --begin-triage --start-oid "$start"
			else
				invoke_commit_triage "$STOP"
			fi
			[[ "$RC" == 1 && "$ERR" == *"Git operation in progress"*"$state"* &&
				"$(head_oid)" == "$start" && "$(stop_hash)" == "$before" ]] &&
				git -C "$REPO" diff --cached --quiet || return 1
			case "$state" in
			*_HEAD) rm -- "$git_dir/$state" ;;
			*) rmdir -- "$git_dir/$state" ;;
			esac
		done
		;;
	report-replace | report-resume | report-legacy)
		prepare_triage_commit
		original="$(file_hash "$report")"
		start="$(head_oid)"
		printf 'occupied\n' >"$RUN/.seam-tripwire.tmp"
		invoke_commit_triage "$STOP"
		[[ "$RC" == 1 && "$(head_oid)" != "$start" && "$(field status)" == pending_triage ]] || return 1
		rm -- "$RUN/.seam-tripwire.tmp"
		before="$(stop_hash)"
		case "$cell" in
		report-replace)
			run --write-triage-report --round 2 <<<'{"design_deltas":[]}'
			[[ "$RC" == 1 && "$(file_hash "$report")" == "$original" && "$(stop_hash)" == "$before" ]] || return 1
			run --resume-triage
			[[ "$RC" == 0 && "$(field status)" == triaged ]]
			;;
		report-resume)
			printf '{"design_deltas":[]}\n' >"$report"
			run --resume-triage
			[[ "$RC" == 4 && "$ERR" == *"triage report differs"* && "$(stop_hash)" == "$before" &&
			! -e "$RUN/seam-tripwire.json" ]] || return 1
			jq -e 'has("epoch_floor") | not' "$LEDGER" >/dev/null
			;;
		report-legacy)
			jq 'del(.stops[0].triage_commit_intent.report_sha256)' "$STOP_FILE" >"$RUN/legacy.json" || return 1
			mv -- "$RUN/legacy.json" "$STOP_FILE" || return 1
			before="$(stop_hash)"
			run --resume-triage
			[[ "$RC" == 4 && "$ERR" == *"missing the triage report digest"* && "$(stop_hash)" == "$before" ]]
			;;
		esac
		;;
	esac
)

probe_round7_lock() (
	local lib="$1" cell="$2" signal_name="${3:-TERM}" fixture lock_ledger
	fixture="$(mktemp -d "$WORK/lock-signal.XXXXXX")"
	lock_ledger="$fixture/repo/.gauntlet/ledger.json"
	mkdir -p "${lock_ledger%/*}" || return 1
	git init -q "$fixture/repo" || return 1
	cat >"$fixture/holder" <<'HOLDER'
. "$1"
hold() {
	if [[ "$3" == reentry ]]; then
		gauntlet_with_stop_lock "$2" inner true
		[[ -f "$LOCK/token" ]]
	elif [[ "$3" == held ]]; then
		: >"$FIXTURE/ready"
		while [[ ! -e "$FIXTURE/release" ]]; do sleep 0.02; done
	else
		: >"$FIXTURE/unexpected-callback"
	fi
}
gauntlet_with_stop_lock "$2" outer hold "$@"
HOLDER
	cat >"$fixture/mkdir" <<'SHIM'
#!/bin/bash
/bin/mkdir "$@" || exit $?
if [[ "${!#}" == "$LOCK" && "$CELL" == acquiring ]]; then
	: >"$FIXTURE/ready"
	until [[ -e "$FIXTURE/release" ]]; do sleep 0.02; done
fi
SHIM
	chmod +x "$fixture/mkdir"
	FIXTURE="$fixture" LOCK="$(stop_lock_path "$lock_ledger")" CELL="$cell" \
		python3 -I - "$lib/state-path-guard.sh" "$lock_ledger" "$signal_name" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

guard, ledger, signal_name = sys.argv[1:]
fixture = Path(os.environ["FIXTURE"])
lock = Path(os.environ["LOCK"])
cell = os.environ["CELL"]
sig = getattr(signal, "SIG" + signal_name)
command = ["/bin/bash", "-eu", fixture / "holder", guard, ledger, cell]
env = dict(os.environ, PATH=f"{fixture}:{os.environ['PATH']}")
signal.signal(signal.SIGINT, signal.SIG_DFL)
if cell == "reentry":
    subprocess.run(command, env=env, check=True)
else:
    cli = subprocess.Popen(command, env=env)
    try:
        deadline = time.monotonic() + 8
        while not (fixture / "ready").exists() or not lock.is_dir():
            assert cli.poll() is None and time.monotonic() < deadline
            time.sleep(0.02)
        cli.send_signal(sig)
        if cell == "acquiring":
            (fixture / "release").touch()
        rc = cli.wait(timeout=8)
        assert rc == 128 + sig, rc
    finally:
        (fixture / "release").touch()
        if cli.poll() is None:
            cli.kill()
            cli.wait()
    assert not (fixture / "unexpected-callback").exists()
assert not lock.exists(), lock
subprocess.run(
    ["/bin/bash", "-euc", '. "$1"; gauntlet_with_stop_lock "$2" retry true', "_", guard, ledger],
    check=True,
)
assert not lock.exists(), lock
PY
)

for r7_cell in scope-symlink commit-symlink begin-operation commit-operation report-replace report-resume report-legacy; do
	if probe_round7_stop "$CODEX_LIB" "$r7_cell"; then pass "Round 7: $r7_cell"; else fail "Round 7: $r7_cell"; fi
done
r6_mutation_probe 'large cluster streams the index flag lookup' root-cause-stop.sh \
	's/ls-files -v -z -- | triage_path_check/ls-files -v -z -- "$@" | triage_path_check/' probe_round7_stop large
r6_mutation_probe 'large cluster streams the ignored-file lookup' root-cause-stop.sh \
	's/ls-files --others --ignored --exclude-standard -z -- |/ls-files --others --ignored --exclude-standard -z -- "$@" |/' probe_round7_stop large
r6_mutation_probe 'large cluster streams staging through commit and epoch closure' root-cause-stop.sh \
	's/^\([[:space:]]*\)printf .* | repo_git --literal-pathspecs add .*/\1repo_git --literal-pathspecs add -- "${paths[@]}" ||/' probe_round7_stop large
r6_mutation_probe 'a phase heading requires a title after the colon' root-cause-stop.sh \
	'/^phase_heading = /s/(\\S\.\*?)/(.*?)/' probe_round7_stop phase-empty
r6_mutation_probe 'a phase heading with NBSP still requires a title' root-cause-stop.sh \
	'/^phase_heading = /s/(\\S\.\*?)/(.*?)/' probe_round7_stop phase-nbsp-empty
r6_mutation_probe 'a phase title of only spaces is not a title' root-cause-stop.sh \
	'/^phase_heading = /s/(\\S\.\*?)/(.+?)/' probe_round7_stop phase-blank
r6_mutation_probe 'a phase title of only NBSP is not a title' root-cause-stop.sh \
	'/^phase_heading = /s/(\\S\.\*?)/(.+?)/' probe_round7_stop phase-nbsp-blank
r6_mutation_probe 'NBSP can separate valid phase heading fields' root-cause-stop.sh \
	'/^phase_heading = /s/\\s/[ \\t]/g' probe_round7_stop phase
r6_mutation_probe 'NBSP cannot be part of a phase label' root-cause-stop.sh \
	'/^phase_heading = /s/\\S/[^ \\t]/g' probe_round7_stop phase-nbsp-label

for r7_cell in acquiring held reentry; do
	for r7_signal in TERM INT HUP; do
		if probe_round7_lock "$CODEX_LIB" "$r7_cell" "$r7_signal"; then
			pass "Round 7: stop lock $r7_cell ($r7_signal)"
		else
			fail "Round 7: stop lock $r7_cell ($r7_signal)"
		fi
		[[ "$r7_cell" != reentry ]] || break
	done
done

probe_release_signal() (
	local lib="$1" shell="$2" signal="$3" fixture ledger lock rc=0
	fixture="$(mktemp -d "$WORK/release-signal.XXXXXX")"
	git init -q "$fixture" || return 1
	ledger="$fixture/.gauntlet/ledger.json"
	mkdir -p "${ledger%/*}" || return 1
	lock="$(stop_lock_path "$ledger")"
	FIXTURE="$fixture" LOCK="$lock" TEST_SIGNAL="$signal" "$shell" -euc '
		. "$1"
		rm() {
			command rm "$@"
			if [[ "${!#}" == */token ]]; then
				: >"$FIXTURE/token-removed"
				if [[ -e "$LOCK" ]]; then : >"$FIXTURE/partial-lock"; fi
				kill -s "$TEST_SIGNAL" "$$"
			fi
		}
		gauntlet_with_stop_lock "$2" release-test test -f "$LOCK/token"
	' _ "$lib/state-path-guard.sh" "$ledger" || rc=$?
	if [[ "$rc" != 0 || ! -f "$fixture/token-removed" || -e "$fixture/partial-lock" || -e "$lock" ||
		-n "$(find "${lock%/*}" -mindepth 1 -print)" ]]; then
		printf 'lock release %s rc=%s partial=%s\n' "$signal" "$rc" "$(test ! -e "$fixture/partial-lock" || echo yes)" >&2
		return 1
	fi
	"$shell" -euc '. "$1"; gauntlet_with_stop_lock "$2" release-retry true' _ "$lib/state-path-guard.sh" "$ledger"
)

current_bash="$(command -v bash)"
for r7_shell in /bin/bash "$current_bash"; do
	for r7_signal in TERM INT HUP; do
		r6_mutation_probe "lock release ignores $r7_signal under $r7_shell" state-path-guard.sh \
			'/^gauntlet_release_stop_lock() {/,/^}/ { /trap .* HUP INT TERM/d; }' probe_release_signal "$r7_shell" "$r7_signal"
	done
	r6_mutation_probe "lock release is atomic under $r7_shell" state-path-guard.sh \
		'/^gauntlet_release_stop_lock() {/,/^}/ { s/if ! mv -- .*; then/if false; then/; s@"$retired/lock/token"@"$gauntlet_stop_lock_token_file"@; s@"$retired/lock" "$retired"$@"$gauntlet_stop_lock" "$retired"@; }' \
		probe_release_signal "$r7_shell" TERM
	[[ ! "$current_bash" -ef /bin/bash ]] || break
done

# --- Claude round 7 ---------------------------------------------------------
# Replays the Round 7 section against the Claude mirror. Claude's conduct
# parser is imported flat and keeps backticks on Impl files items, so the
# grammar cross-check compares labels and backtick-stripped items.
claude_r7_section="$(sed -n '/^# --- Round 7 Codex stop/,/^# --- Claude round 7 -/p' "${BASH_SOURCE[0]}" | sed '$d')"
claude_r7_section="$(sed -e 's/\$CODEX_LIB/$CLAUDE_LIB/g' -e 's/^m=skein-codex$/m=skein/' \
	-e 's/"Round 7: /"Claude round 7: /g' -e 's#"\$WORK/r6-lib"#"$WORK/claude-r6-lib"#' \
	-e 's#"\$ROOT_DIR/plugins/skein-codex/skills"#"$ROOT_DIR/plugins/skein/skills/conduct"#' \
	-e 's/^from conduct\.parser import parse_phases$/from parser import parse_phases/' \
	-e 's/(phase\.label, phase\.impl_files)/(phase.label, [item.strip("`") for item in phase.impl_files])/' \
	<<<"$claude_r7_section")"
if [[ "$claude_r7_section" == *'use_mirror "$CLAUDE_LIB"'* && "$claude_r7_section" != *CODEX_LIB* &&
	"$claude_r7_section" != *skein-codex* && "$claude_r7_section" != *'"Round 7'* &&
	"$claude_r7_section" == *claude-r6-lib* && "$claude_r7_section" == *$'\nm=skein\n'* &&
	"$claude_r7_section" == *'from parser import parse_phases'* &&
	"$claude_r7_section" == *'"Claude round 7: '* ]]; then
	pass "Claude: round 7 replay targets only the Claude mirror"
	eval "$claude_r7_section"
else
	fail "Claude: round 7 replay still references the Codex mirror"
fi

assert_eq "$(cmp -s "$CLAUDE_LIB/root-cause-stop.sh" "$CODEX_LIB/root-cause-stop.sh" && echo same)" "same" \
	"root-cause-stop.sh is byte-identical across the mirrors"

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
