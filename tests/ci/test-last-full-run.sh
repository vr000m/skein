#!/usr/bin/env bash
# test-last-full-run.sh — scripts/ci-last-full-run.sh: full-run identity (the
# leg set on one SHA), the 6-day age rule with an injectable clock, run-list
# filtering and the exit-code contract. Offline: `gh` is a stub on PATH that
# serves canned `gh run list` and `gh run view --json status,conclusion,jobs`
# JSON.
#
# Run it as `/bin/bash tests/ci/test-last-full-run.sh` (bash 3.2 on macOS); the
# script under test is called as "$BASH" <script>.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted text that must stay literal
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RUNS="$ROOT/tests/ci/fixtures/runs"
SCRIPT="$ROOT/scripts/ci-last-full-run.sh"
SCRATCH="$(mktemp -d)"
cd "$ROOT"
trap 'rm -rf "$SCRATCH"' EXIT

pass_count=0
fail_count=0
skip_count=0

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

note_skip() {
	echo "SKIP: $1"
	skip_count=$((skip_count + 1))
}

for tool in git jq; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

if [[ ! -f "$SCRIPT" ]]; then
	fail "scripts/ci-last-full-run.sh does not exist"
	echo "---"
	echo "Passed: $pass_count  Failed: $fail_count"
	exit 1
fi

# --- canned data ----------------------------------------------------------

SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
NOW=1800000000
DAY=86400
LEGS_FILE="$SCRATCH/legs.txt"
printf 'core\nparity\npy313\n' >"$LEGS_FILE"

STUB="$SCRATCH/stub"
GHDIR="$SCRATCH/ghdata"
mkdir -p "$STUB" "$GHDIR"
cat >"$STUB/gh" <<'EOF'
#!/bin/sh
echo "$*" >>"$STUB_LOG"
if [ -f "$STUB_DIR/all.fail" ]; then
	exit 1
fi
case "$1 $2" in
"run list")
	cat "$STUB_DIR/list.json"
	;;
"run view")
	[ -f "$STUB_DIR/view-$3.json" ] || exit 1
	cat "$STUB_DIR/view-$3.json"
	;;
*) exit 1 ;;
esac
EOF
chmod +x "$STUB/gh"
export STUB_DIR="$GHDIR" STUB_LOG="$SCRATCH/gh.log"

reset() {
	rm -f "$GHDIR"/* "$STUB_LOG"
	echo '[]' >"$GHDIR/list.json"
}

# add_run ID EVENT STATUS CONCLUSION AGE_SECONDS [HEADSHA]: append a run to the
# list (createdAt is NOW - AGE, generated at test time).
add_run() {
	local id="$1" event="$2" status="$3" concl="$4" age="$5" sha="${6:-$SHA}"
	jq --argjson id "$id" --arg ev "$event" --arg st "$status" --arg co "$concl" --argjson now "$NOW" \
		--argjson age "$age" --arg sha "$sha" \
		'. + [{databaseId:$id,status:$st,conclusion:$co,createdAt:(($now-$age)|todate),headSha:$sha,event:$ev}]' \
		"$GHDIR/list.json" >"$GHDIR/list.tmp"
	mv "$GHDIR/list.tmp" "$GHDIR/list.json"
}

# add_view ID [LEG=CONCLUSION ...]: what `gh run view ID --json
# status,conclusion,jobs` prints for a completed, successful latest attempt;
# plan and ci-complete jobs are always present. set_latest changes the
# attempt's status and conclusion.
add_view() {
	local id="$1" spec leg concl
	shift
	{
		echo '{"status":"completed","conclusion":"success","jobs":[{"name":"plan","status":"completed","conclusion":"success"}'
		for spec in "$@"; do
			leg="${spec%%=*}"
			concl="${spec#*=}"
			printf ',{"name":"group (%s)","status":"completed","conclusion":"%s"}\n' "$leg" "$concl"
		done
		echo ',{"name":"ci-complete","status":"completed","conclusion":"success"}]}'
	} >"$GHDIR/view-$id.json"
}

# set_latest ID STATUS CONCLUSION: the latest attempt's run-level fields.
set_latest() {
	jq --arg st "$2" --arg co "$3" '.status = $st | .conclusion = $co' "$GHDIR/view-$1.json" >"$GHDIR/view.tmp"
	mv "$GHDIR/view.tmp" "$GHDIR/view-$1.json"
}

# with_latest_from_list VIEW_IN VIEW_OUT ID: a captured `--json jobs` view plus
# the run-level status and conclusion the stub's run list gives ID. The
# captures predate the lookup reading those two fields from `gh run view`.
with_latest_from_list() {
	jq --slurpfile l "$GHDIR/list.json" --argjson id "$3" \
		'($l[0][] | select(.databaseId == $id)) as $r | . + {status: $r.status, conclusion: $r.conclusion}' \
		"$1" >"$2"
}

GREEN=(core=success parity=success py313=success)

# A green qualifying run: id, event, age.
green_run() {
	add_run "$1" "${2:-push}" completed success "${3:-$DAY}"
	add_view "$1" "${GREEN[@]}"
}

# --- runner ---------------------------------------------------------------

LFR_PATH=""
OUT="" ERR="" RC=0

# lfr [ENV=VAL ...] -- ARGS...: run the script in the repo with the seams set.
# Defaults: all three seams. SEAMS=none drops them (use `env -u` via LFR_RAW).
lfr() {
	local envs=()
	while [[ "$#" -gt 0 && "$1" != "--" ]]; do
		envs+=("$1")
		shift
	done
	shift
	set +e
	OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" \
		PATH="${LFR_PATH:+$LFR_PATH:}$STUB:$PATH" ${envs[@]+"${envs[@]}"} \
		"$BASH" "$SCRIPT" "$@" 2>"$SCRATCH/err")"
	RC=$?
	set -e
	ERR="$(cat "$SCRATCH/err")"
}

# check LABEL WANT_RC [WANT_STDOUT]: the last lfr call. A non-zero exit must
# leave stdout empty; exit 0 prints the run id alone.
check() {
	local label="$1" want="$2" want_out="${3:-}"
	if [[ "$RC" -ne "$want" ]]; then
		fail "$label: exit $RC, want $want (stdout '$OUT', stderr '$ERR')"
	elif [[ "$want" -ne 0 && -n "$OUT" ]]; then
		fail "$label: stdout must be empty on a non-zero exit, got '$OUT'"
	elif [[ "$want" -eq 0 && "$OUT" != "$want_out" ]]; then
		fail "$label: stdout '$OUT', want only the run id '$want_out'"
	else
		pass "$label"
	fi
}

# --- positive and negative runs ------------------------------------------

reset
green_run 101
lfr -- "$SHA"
check "green full run on the same SHA exits 0 and prints the run id alone" 0 101

# The query: workflow, --all, the SHA and the limit, and the JSON fields.
if grep -q 'run list' "$STUB_LOG" && grep -q -- '--workflow ci.yml' "$STUB_LOG" && grep -q -- '--all' "$STUB_LOG" &&
	grep -q -- "--commit $SHA" "$STUB_LOG" && grep -q -- '--limit 50' "$STUB_LOG" &&
	grep -q 'databaseId,status,conclusion,createdAt,headSha,event' "$STUB_LOG"; then
	pass "gh run list is queried with --workflow ci.yml --all --commit <sha> --limit 50 and the six JSON fields"
else
	fail "gh run list arguments differ from the contract: $(cat "$STUB_LOG")"
fi

reset
add_run 102 push completed failure "$DAY"
add_view 102 "${GREEN[@]}"
lfr -- "$SHA"
check "a failed-conclusion run whose jobs all show success does not qualify" 1

reset
add_run 103 push completed cancelled "$DAY"
add_view 103 "${GREEN[@]}"
lfr -- "$SHA"
check "a cancelled run does not qualify" 1

reset
add_run 104 push in_progress "" "$DAY"
add_view 104 "${GREEN[@]}"
lfr -- "$SHA"
check "an in-progress run does not qualify" 1

reset
add_run 105 schedule completed success "$DAY"
cat >"$GHDIR/view-105.json" <<'EOF'
{"status":"completed","conclusion":"success","jobs":[{"name":"plan","status":"completed","conclusion":"success"},{"name":"group (${{ matrix.group }})","status":"completed","conclusion":"skipped"},{"name":"ci-complete","status":"completed","conclusion":"success"}]}
EOF
# The run-level fields say a green latest attempt, so only the leg check can
# reject this run; without them the latest-attempt check would, and the case
# would pass with the leg check gone.
if jq -e '.status == "completed" and .conclusion == "success"' "$GHDIR/view-105.json" >/dev/null; then
	pass "the skip-only view passes the latest-attempt check, so the leg check decides"
else
	fail "the skip-only view lacks a green latest attempt"
fi
lfr -- "$SHA"
check "a skip-only success run (no legs ran) never qualifies" 1

reset
add_run 106 push completed success "$DAY"
add_view 106 core=success parity=skipped py313=success
lfr -- "$SHA"
check "one leg skipped disqualifies the run" 1

reset
add_run 107 push completed success "$DAY"
add_view 107 core=success parity=success
lfr -- "$SHA"
check "a missing py313 leg disqualifies the run" 1

reset
add_run 108 push completed success "$DAY"
add_view 108 core=success parity=success py313=failure
lfr -- "$SHA"
check "a failed py313 leg disqualifies the run" 1

reset
add_run 109 push completed success "$DAY" "$OTHER"
add_view 109 "${GREEN[@]}"
lfr -- "$SHA"
check "a run whose headSha differs from the argument does not qualify" 1

reset
add_run 110 pull_request completed success "$DAY"
add_view 110 "${GREEN[@]}"
lfr -- "$SHA"
check "an otherwise all-green pull_request run is excluded" 1

for ev in dynamic release repository_dispatch; do
	reset
	add_run 111 "$ev" completed success "$DAY"
	add_view 111 "${GREEN[@]}"
	lfr -- "$SHA"
	check "an all-green $ev run is outside the event allowlist" 1
done

for ev in push schedule workflow_dispatch; do
	reset
	green_run 112 "$ev"
	lfr -- "$SHA"
	check "a green $ev run qualifies (a main push that selected every group counts)" 0 112
done

reset
lfr -- "$SHA"
check "no runs at all exits 1" 1

reset
green_run 113
: >"$GHDIR/all.fail"
lfr -- "$SHA"
check "a gh failure exits 3" 3

reset
green_run 114
rm -f "$GHDIR/view-114.json"
lfr -- "$SHA"
check "a failing gh run view exits 3" 3

reset
printf 'not json\n' >"$GHDIR/list.json"
lfr -- "$SHA"
check "an unparseable run list exits 3" 3

# The run-list output space: only a JSON array is a list (`[]` is the valid
# empty one, exit 1); blank output from a gh that exited 0, or any other JSON
# value, is a lookup failure (exit 3), never "no qualifying run".
list_case() {
	local label="$1" want="$2" body="$3"
	reset
	printf '%s' "$body" >"$GHDIR/list.json"
	lfr -- "$SHA"
	check "run list $label exits $want" "$want"
}
list_case "[] (empty)" 1 '[]'
list_case "empty output" 3 ''
list_case "of only whitespace" 3 $' \n\t\n'
list_case "of null" 3 'null'
list_case "of an object" 3 '{"databaseId":1}'
list_case "of a string" 3 '"x"'

reset
green_run 115
printf 'not json\n' >"$GHDIR/view-115.json"
lfr -- "$SHA"
check "an unparseable job list exits 3, not 1" 3

reset
add_run 120 push completed failure "$((DAY / 2))"
add_view 120 core=failure parity=success py313=success
green_run 121 push "$((2 * DAY))"
lfr -- "$SHA"
check "a newer red run with an older green one: exit 0 with the green run id" 0 121

reset
add_run 122 push completed success "$DAY"
add_view 122 core=success parity=failure py313=success
add_run 123 push completed success "$((2 * DAY))"
add_view 123 "${GREEN[@]}"
lfr -- "$SHA"
check "the newest run with a red leg is skipped for an older fully green one" 0 123

# A re-run attempt: the run list says success and `gh run view` reports the
# jobs of the latest attempt; the verdict follows those jobs.
reset
add_run 124 push completed success "$DAY"
add_view 124 core=success parity=failure py313=success
lfr -- "$SHA"
check "a re-run attempt whose jobs still show a failed leg does not qualify" 1
add_view 124 "${GREEN[@]}"
lfr -- "$SHA"
check "a re-run attempt whose jobs now all succeed qualifies" 0 124

# The run list is read before the jobs. A re-run between the two reads shows
# only in `gh run view`: the listed success belongs to an earlier attempt, and
# the latest attempt's status and conclusion decide. Every cell of the
# run-level state space but completed/success disqualifies, legs green or not.
if grep -q "run view 124 --json status,conclusion,jobs" "$STUB_LOG"; then
	pass "gh run view asks for the latest attempt's status and conclusion with the jobs"
else
	fail "gh run view arguments differ from the contract: $(cat "$STUB_LOG")"
fi
for cell in "completed failure" "completed cancelled" "completed timed_out" "in_progress -" "queued -" "completed -"; do
	# shellcheck disable=SC2086  # split the row into its words
	set -- $cell
	reset
	add_run 125 push completed success "$DAY"
	add_view 125 "${GREEN[@]}"
	set_latest 125 "$1" "${2#-}"
	lfr -- "$SHA"
	check "a listed success whose latest attempt is $1/${2#-} does not qualify, all legs green" 1
done
reset
add_run 126 push completed success "$DAY"
add_view 126 "${GREEN[@]}"
set_latest 126 completed failure
green_run 127 push "$((2 * DAY))"
lfr -- "$SHA"
check "a newer run whose latest attempt failed is skipped for an older green one" 0 127
reset
add_run 128 push completed success "$DAY"
add_view 128 "${GREEN[@]}"
jq 'del(.status, .conclusion)' "$GHDIR/view-128.json" >"$GHDIR/view.tmp"
mv "$GHDIR/view.tmp" "$GHDIR/view-128.json"
lfr -- "$SHA"
check "a run view without status and conclusion does not qualify" 1

# --- the current run ------------------------------------------------------

reset
green_run 130
lfr GITHUB_RUN_ID=130 -- "$SHA"
check "the only all-green run is the current run: excluded" 1
lfr GITHUB_RUN_ID=131 -- "$SHA"
check "a different GITHUB_RUN_ID does not exclude it" 0 130
set +e
OUT="$(env -u GITHUB_RUN_ID "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" PATH="$STUB:$PATH" \
	"$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
check "GITHUB_RUN_ID unset is not an error" 0 130

# --- the age rule ---------------------------------------------------------

reset
green_run 140 push "$((6 * DAY - 1))"
lfr -- "$SHA"
check "6 days minus one second old qualifies" 0 140

reset
green_run 141 push "$((6 * DAY))"
lfr -- "$SHA"
check "exactly 6 days old does not qualify" 1

reset
green_run 142 push "$((6 * DAY + 1))"
lfr -- "$SHA"
check "6 days plus one second old does not qualify" 1

reset
green_run 143 push -60
lfr -- "$SHA"
check "a run dated after the clock (negative age) does not qualify" 1

reset
green_run 144 push 0
lfr -- "$SHA"
check "a run created at exactly the clock (age 0) qualifies" 0 144

reset
green_run 145 push "$((2 * DAY))"
lfr -- "$SHA" --max-age-days 1
check "an explicit --max-age-days 1 rejects a 2-day-old run" 1
lfr -- "$SHA" --max-age-days 3
check "an explicit --max-age-days 3 accepts a 2-day-old run" 0 145
lfr -- --max-age-days 3 "$SHA"
check "the option may precede the SHA" 0 145
reset
green_run 146 push "$((8 * DAY))"
lfr -- "$SHA"
check "an 8-day-old run is rejected by the default 6-day limit" 1
lfr -- "$SHA" --max-age-days 9
check "a longer --max-age-days accepts the 8-day-old run itself" 0 146

# --- usage errors and HEAD binding ---------------------------------------

lfr -- "$SHA" --max-age-days abc
check "a non-numeric --max-age-days exits 2" 2
lfr -- "$SHA" --max-age-days
check "--max-age-days without a value exits 2" 2
lfr -- "$SHA" --max-age-days -1
check "a negative --max-age-days exits 2" 2
lfr -- "$SHA" --bogus
check "an unknown option exits 2" 2
lfr --
check "no SHA argument exits 2" 2
lfr -- "$SHA" extra
check "a second positional argument exits 2" 2
lfr -- "$OTHER"
check "HEAD (the SKEIN_TEST_HEAD stub) different from the SHA argument exits 2" 2

# The real HEAD read: this checkout's HEAD equals the SHA, or does not.
reset
real_head="$(git rev-parse HEAD)"
add_run 150 push completed success "$DAY" "$real_head"
add_view 150 "${GREEN[@]}"
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" PATH="$STUB:$PATH" "$BASH" "$SCRIPT" "$real_head" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
check "with no HEAD seam the script reads the checkout HEAD and the live leg list" 1
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" PATH="$STUB:$PATH" "$BASH" "$SCRIPT" "$OTHER" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
check "a SHA argument that is not the real HEAD exits 2" 2

# --- seams ---------------------------------------------------------------

reset
green_run 160
lfr -- "$SHA"
n="$(printf '%s\n' "$ERR" | grep -c 'SKEIN_TEST_' || true)"
if [[ "$n" -eq 3 ]] && printf '%s' "$ERR" | grep -q SKEIN_TEST_NOW && printf '%s' "$ERR" | grep -q SKEIN_TEST_HEAD &&
	printf '%s' "$ERR" | grep -q SKEIN_TEST_LEGS_FILE; then
	pass "three active seams print one stderr line each, naming each seam"
else
	fail "seam notices wrong ($n lines): $ERR"
fi
set +e
OUT="$(env -u SKEIN_TEST_HEAD -u SKEIN_TEST_LEGS_FILE "SKEIN_TEST_NOW=$NOW" PATH="$STUB:$PATH" \
	"$BASH" "$SCRIPT" "$(git rev-parse HEAD)" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
n="$(printf '%s\n' "$ERR" | grep -c 'SKEIN_TEST_' || true)"
if [[ "$n" -eq 1 ]] && printf '%s' "$ERR" | grep -q SKEIN_TEST_NOW; then
	pass "one active seam prints exactly one stderr line"
else
	fail "a single seam printed $n lines: $ERR"
fi
set +e
OUT="$(env -u SKEIN_TEST_NOW -u SKEIN_TEST_HEAD -u SKEIN_TEST_LEGS_FILE PATH="$STUB:$PATH" \
	"$BASH" "$SCRIPT" "$(git rev-parse HEAD)" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
if ! printf '%s' "$ERR" | grep -q 'SKEIN_TEST_'; then
	pass "no active seam prints no seam line"
else
	fail "a seam line was printed with no seam active: $ERR"
fi

# --- no just, no uv on PATH ----------------------------------------------

# The plan job has neither; the lookup must give the normal result.
MINI="$SCRATCH/mini"
mkdir -p "$MINI"
for t in git jq sed awk date mktemp cat grep tr sort uniq head tail wc cut dirname basename rm mkdir cp mv env sh ls chmod find diff cmp expr test true false sleep printf; do
	p="$(command -v "$t" 2>/dev/null || true)"
	[[ -n "$p" && "$p" = /* ]] && ln -sf "$p" "$MINI/$t"
done
ln -sf "$BASH" "$MINI/bash"
cp "$STUB/gh" "$MINI/gh"
if PATH="$MINI" command -v just >/dev/null 2>&1 || PATH="$MINI" command -v uv >/dev/null 2>&1; then
	fail "the minimal PATH still resolves just or uv"
fi
reset
green_run 170
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" PATH="$MINI" "$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
check "without just and uv on PATH the lookup gives the normal result" 0 170

# --- a hanging gh ---------------------------------------------------------

# A gh that never answers must end as exit 3 within the bound, with stdout
# empty; ci-plan.sh then runs every group instead of the job hanging.
HANG="$SCRATCH/hang"
mkdir -p "$HANG"
cat >"$HANG/gh" <<'HANGEOF'
#!/bin/sh
echo "$*" >>"$STUB_LOG"
exec sleep 30
HANGEOF
chmod +x "$HANG/gh"
reset
green_run 180
start="$(date +%s)"
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" CI_GH_TIMEOUT_SECONDS=1 PATH="$HANG:$PATH" \
	"$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
elapsed=$(($(date +%s) - start))
if [[ "$elapsed" -lt 15 ]]; then
	check "a hanging gh run list exits 3 within the bound" 3
else
	fail "a hanging gh was not bounded: ${elapsed}s"
fi

# A gh that ignores TERM: the watchdog escalates to KILL after its grace, so
# the bound still holds.
DEAF="$SCRATCH/deaf"
mkdir -p "$DEAF"
cat >"$DEAF/gh" <<'DEAFEOF'
#!/bin/sh
echo "$*" >>"$STUB_LOG"
trap '' TERM
exec sleep 30
DEAFEOF
chmod +x "$DEAF/gh"
reset
green_run 181
start="$(date +%s)"
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" CI_GH_TIMEOUT_SECONDS=1 PATH="$DEAF:$PATH" \
	"$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
elapsed=$(($(date +%s) - start))
if [[ "$elapsed" -lt 10 ]]; then
	check "a gh that ignores TERM is killed and exits 3 within the bound plus the grace (${elapsed}s)" 3
else
	fail "a TERM-ignoring gh was not bounded: ${elapsed}s"
fi

# A gh that handles TERM and exits 0 with a valid empty list after the bound:
# the timeout, not gh's exit status, decides.
POLITE="$SCRATCH/polite"
mkdir -p "$POLITE"
cat >"$POLITE/gh" <<'POLITEEOF'
#!/bin/sh
echo "$*" >>"$STUB_LOG"
trap 'echo "[]"; exit 0' TERM
sleep 30 &
wait
POLITEEOF
chmod +x "$POLITE/gh"
reset
green_run 183
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" CI_GH_TIMEOUT_SECONDS=1 PATH="$POLITE:$PATH" \
	"$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
check "a gh that exits 0 on the watchdog's TERM still counts as timed out (exit 3)" 3

# The output and the timeout marker live in one private mktemp -d directory:
# when the watchdog's TERM arrives (the marker already written), TMPDIR holds
# directories only, no marker file beside the output, and nothing afterwards.
PEEK="$SCRATCH/peek"
PRIV_TMP="$SCRATCH/privtmp"
mkdir -p "$PEEK" "$PRIV_TMP"
cat >"$PEEK/gh" <<'PEEKEOF'
#!/bin/sh
trap 'for e in "$TMPDIR"/* "$TMPDIR"/.*; do [ -e "$e" ] || continue; case "${e##*/}" in . | ..) continue ;; esac; if [ -d "$e" ]; then echo "dir ${e##*/}"; else echo "file ${e##*/}"; fi; done >"$PEEK_LOG"; exit 0' TERM
sleep 30 &
wait
PEEKEOF
chmod +x "$PEEK/gh"
reset
set +e
OUT="$(env "SKEIN_TEST_NOW=$NOW" "SKEIN_TEST_HEAD=$SHA" "SKEIN_TEST_LEGS_FILE=$LEGS_FILE" CI_GH_TIMEOUT_SECONDS=1 \
	TMPDIR="$PRIV_TMP" PEEK_LOG="$SCRATCH/peek.log" PATH="$PEEK:$PATH" "$BASH" "$SCRIPT" "$SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
left="$(find "$PRIV_TMP" -mindepth 1 | head -5)"
if [[ "$RC" -eq 3 && -s "$SCRATCH/peek.log" ]] && ! grep -q '^file ' "$SCRATCH/peek.log" && [[ -z "$left" ]]; then
	pass "the gh output and timeout marker sit in one private directory, removed afterwards"
else
	fail "gh_bounded temp layout: rc=$RC at-TERM=[$(tr '\n' ' ' <"$SCRATCH/peek.log" 2>/dev/null)] left=[$left]"
fi

# A gh that answers at once leaves no watchdog sleep behind (the trap is in
# before the sleep starts). The race it closes is narrow, so this guards the
# common path; 4177 is a bound no other test uses, to find its sleep by name.
reset
green_run 182
lfr CI_GH_TIMEOUT_SECONDS=4177 -- "$SHA"
check "a fast gh with a long bound still exits 0" 0 182
if pgrep -fx 'sleep 4177' >/dev/null 2>&1; then
	fail "a watchdog sleep 4177 outlived the lookup"
else
	pass "no watchdog sleep outlives a fast gh call"
fi

# --- the leg list ----------------------------------------------------------

# A leg list with no names (whitespace only) is unreadable, not "zero legs to
# check": it must exit 3 rather than certify any run.
reset
green_run 190
printf ' \n\t\n' >"$SCRATCH/blank-legs.txt"
lfr "SKEIN_TEST_LEGS_FILE=$SCRATCH/blank-legs.txt" -- "$SHA"
check "a whitespace-only leg list exits 3" 3
: >"$SCRATCH/empty-legs.txt"
lfr "SKEIN_TEST_LEGS_FILE=$SCRATCH/empty-legs.txt" -- "$SHA"
check "an empty leg list exits 3" 3

# Without the seam the legs come from the map committed at HEAD: an
# uncommitted edit to scripts/lib/ci-groups.sh changes nothing, in either
# direction (a removed leg is still required, an added one is not).
MAPREPO="$SCRATCH/maprepo"
mkdir -p "$MAPREPO/scripts/lib"
cp "$SCRIPT" "$MAPREPO/scripts/"
printf 'ci_legs() {\n\tprintf "%%s\\n" core parity\n}\n' >"$MAPREPO/scripts/lib/ci-groups.sh"
git -C "$MAPREPO" init -q
git -C "$MAPREPO" config user.name t
git -C "$MAPREPO" config user.email t@example.invalid
git -C "$MAPREPO" config commit.gpgsign false
git -C "$MAPREPO" add -A
git -C "$MAPREPO" commit -q -m map
MAP_SHA="$(git -C "$MAPREPO" rev-parse HEAD)"
# map_lfr: the script in MAPREPO with only the clock seam.
map_lfr() {
	set +e
	OUT="$(cd "$MAPREPO" && env -u SKEIN_TEST_HEAD -u SKEIN_TEST_LEGS_FILE "SKEIN_TEST_NOW=$NOW" PATH="$STUB:$PATH" \
		"$BASH" scripts/ci-last-full-run.sh "$MAP_SHA" 2>"$SCRATCH/err")"
	RC=$?
	set -e
	ERR="$(cat "$SCRATCH/err")"
}
reset
add_run 191 push completed success "$DAY" "$MAP_SHA"
add_view 191 core=success
printf 'ci_legs() {\n\tprintf "%%s\\n" core\n}\n' >"$MAPREPO/scripts/lib/ci-groups.sh"
map_lfr
check "an uncommitted map that drops a leg does not let a run without that leg qualify" 1
reset
add_run 192 push completed success "$DAY" "$MAP_SHA"
add_view 192 core=success parity=success
printf 'ci_legs() {\n\tprintf "%%s\\n" core parity extra\n}\n' >"$MAPREPO/scripts/lib/ci-groups.sh"
map_lfr
check "an uncommitted map that adds a leg does not disqualify a run with every committed leg" 0 192
git -C "$MAPREPO" rm -q --cached scripts/lib/ci-groups.sh
git -C "$MAPREPO" commit -q -m "drop the map"
MAP_SHA="$(git -C "$MAPREPO" rev-parse HEAD)"
reset
add_run 193 push completed success "$DAY" "$MAP_SHA"
add_view 193 core=success parity=success
map_lfr
check "a map missing from HEAD (present only in the working tree) exits 3" 3

# A replacement ref must not change the committed map either: the blob of the
# two-leg map replaced by a one-leg one, and a run with only core.
rm -f "$MAPREPO/scripts/lib/ci-groups.sh"
git -C "$MAPREPO" checkout -q HEAD~1
MAP_SHA="$(git -C "$MAPREPO" rev-parse HEAD)"
map_blob="$(git -C "$MAPREPO" rev-parse "HEAD:scripts/lib/ci-groups.sh")"
one_blob="$(printf 'ci_legs() {\n\tprintf "%%s\\n" core\n}\n' | git -C "$MAPREPO" hash-object -w --stdin)"
git -C "$MAPREPO" replace "$map_blob" "$one_blob"
if git -C "$MAPREPO" show "HEAD:scripts/lib/ci-groups.sh" | grep -q parity; then
	fail "the replacement ref fixture did not take effect"
else
	reset
	add_run 195 push completed success "$DAY" "$MAP_SHA"
	add_view 195 core=success
	map_lfr
	check "a replacement ref that drops a leg from the committed map does not let a run without that leg qualify" 1
fi
git -C "$MAPREPO" replace -d "$map_blob" >/dev/null

# HEAD is resolved once: a checkout that moves HEAD right after that read (a
# PATH git that detaches to another commit after its first rev-parse) must not
# change the map the legs come from. The checked SHA's map needs core and
# parity; the commit HEAD moves to needs only core, and the run has only core.
RACEREPO="$SCRATCH/racerepo"
mkdir -p "$RACEREPO/scripts/lib"
cp "$SCRIPT" "$RACEREPO/scripts/"
git -C "$RACEREPO" init -q
git -C "$RACEREPO" config user.name t
git -C "$RACEREPO" config user.email t@example.invalid
git -C "$RACEREPO" config commit.gpgsign false
printf 'ci_legs() {\n\tprintf "%%s\\n" core parity\n}\n' >"$RACEREPO/scripts/lib/ci-groups.sh"
git -C "$RACEREPO" add -A
git -C "$RACEREPO" commit -q -m two-legs
RACE_SHA="$(git -C "$RACEREPO" rev-parse HEAD)"
printf 'ci_legs() {\n\tprintf "%%s\\n" core\n}\n' >"$RACEREPO/scripts/lib/ci-groups.sh"
git -C "$RACEREPO" commit -q -am one-leg
RACE_SWAP="$(git -C "$RACEREPO" rev-parse HEAD)"
git -C "$RACEREPO" checkout -q --detach "$RACE_SHA"
RACEBIN="$SCRATCH/racebin"
mkdir -p "$RACEBIN"
cat >"$RACEBIN/git" <<EOF
#!/bin/sh
"$(command -v git)" "\$@"
rc=\$?
if [ "\$1" = rev-parse ] && [ ! -f "$SCRATCH/race.done" ]; then
	: >"$SCRATCH/race.done"
	"$(command -v git)" checkout -q --detach "$RACE_SWAP"
fi
exit \$rc
EOF
chmod +x "$RACEBIN/git"
reset
add_run 194 push completed success "$DAY" "$RACE_SHA"
add_view 194 core=success
set +e
OUT="$(cd "$RACEREPO" && env -u SKEIN_TEST_HEAD -u SKEIN_TEST_LEGS_FILE "SKEIN_TEST_NOW=$NOW" PATH="$RACEBIN:$STUB:$PATH" \
	"$BASH" scripts/ci-last-full-run.sh "$RACE_SHA" 2>"$SCRATCH/err")"
RC=$?
set -e
ERR="$(cat "$SCRATCH/err")"
if [[ -f "$SCRATCH/race.done" && "$(git -C "$RACEREPO" rev-parse HEAD)" == "$RACE_SWAP" ]]; then
	check "a HEAD moved after the SHA check does not swap in another commit's leg list" 1
else
	fail "the race fixture did not move HEAD after the first rev-parse"
fi

# --- real captured JSON ---------------------------------------------------

# The pre-restructure run is real `gh` output: it fixes the field names, the
# createdAt format and the event values the script parses. Its job names are
# `ci` and `pytest (python 3.13)`, not `group (<name>)`, so the legs file maps
# them for the positive case; unmapped, the run holds no leg and must not match.
REAL="$RUNS/real-pre-restructure"
REAL_SHA="$(jq -r '.[0].headSha' "$REAL/list.json")"
REAL_ID="$(jq -r '.[0].databaseId' "$REAL/list.json")"
REAL_AT="$(jq -r '.[0].createdAt' "$REAL/list.json")"
REAL_EPOCH="$(jq -n --arg t "$REAL_AT" '$t | fromdateiso8601')"
reset
cp "$REAL/list.json" "$GHDIR/list.json"
jq '.jobs |= map(.name |= (if . == "ci" then "group (core)" elif . == "pytest (python 3.13)" then "group (py313)" else . end))' \
	"$REAL/view-$REAL_ID.json" >"$SCRATCH/real-view.json"
with_latest_from_list "$SCRATCH/real-view.json" "$GHDIR/view-$REAL_ID.json" "$REAL_ID"
# The leg list frozen with the run (mapped names); a later group change leaves
# the case green.
REAL_LEGS="$REAL/legs.txt"
lfr "SKEIN_TEST_NOW=$((REAL_EPOCH + 3600))" "SKEIN_TEST_HEAD=$REAL_SHA" "SKEIN_TEST_LEGS_FILE=$REAL_LEGS" -- "$REAL_SHA"
check "the real captured run list and jobs parse: createdAt age, event, conclusion and job fields" 0 "$REAL_ID"
lfr "SKEIN_TEST_NOW=$((REAL_EPOCH + 6 * DAY))" "SKEIN_TEST_HEAD=$REAL_SHA" "SKEIN_TEST_LEGS_FILE=$REAL_LEGS" -- "$REAL_SHA"
check "the real run's createdAt is exactly 6 days old at the boundary: no longer qualifies" 1
with_latest_from_list "$REAL/view-$REAL_ID.json" "$GHDIR/view-$REAL_ID.json" "$REAL_ID"
lfr "SKEIN_TEST_NOW=$((REAL_EPOCH + 3600))" "SKEIN_TEST_HEAD=$REAL_SHA" "SKEIN_TEST_LEGS_FILE=$REAL_LEGS" -- "$REAL_SHA"
check "the real run's own job names are not group legs: it does not qualify" 1

# Real runs captured from the restructured workflow on the feature branch
# (workflow_dispatch full runs, a draft skip-only run, a red run with a re-run
# attempt and a cancelled run). Each directory keeps the `legs.txt` of its own
# run, so a later group change leaves these cases green.

# real_case DIR [JQ_FILTER_FOR_LIST]: load the directory's run list (optionally
# edited) and every captured job list (with the run-level fields of the loaded
# list) into the stub, and run the lookup at createdAt + 1 hour on the head SHA
# of the first listed run.
real_case() {
	local dir="$RUNS/$1" filter="${2:-.}" f id at sha epoch
	shift
	if [[ "$#" -gt 0 ]]; then shift; fi
	reset
	jq "$filter" "$dir/list.json" >"$GHDIR/list.json"
	for f in "$dir"/view-*.json; do
		id="$(basename "$f" .json)"
		with_latest_from_list "$f" "$GHDIR/$(basename "$f")" "${id#view-}"
	done
	at="$(jq -r '.[0].createdAt' "$dir/list.json")"
	sha="$(jq -r '.[0].headSha' "$dir/list.json")"
	epoch="$(jq -n --arg t "$at" '$t | fromdateiso8601')"
	lfr "SKEIN_TEST_NOW=$((epoch + 3600))" "SKEIN_TEST_HEAD=$sha" "SKEIN_TEST_LEGS_FILE=$dir/legs.txt" "$@" -- "$sha"
}

real_case real-dispatch-full
check "real dispatch runs: the newest all-green full run qualifies" 0 47144270209
real_case real-dispatch-full . GITHUB_RUN_ID=47144270209
check "real dispatch runs: with the newest as the current run, the first dispatch is found (the second-dispatch check)" 0 47142333261
real_case real-dispatch-full . GITHUB_RUN_ID=47144270209
if grep -q 'run view 47142333261' "$STUB_LOG" && ! grep -q 'run view 47144270209' "$STUB_LOG"; then
	pass "the current run is dropped before its jobs are read"
else
	fail "unexpected gh run view calls: $(cat "$STUB_LOG")"
fi

real_case real-skip-only
check "a real draft skip-only pull_request run does not qualify" 1
real_case real-skip-only '.[0].event = "schedule"'
check "a real skip-only job list (matrix job skipped, no legs) does not qualify even as a schedule run" 1

real_case real-red-rerun
check "a real red run (core failed after a re-run attempt) does not qualify" 1
real_case real-red-rerun '.[0].event = "push" | .[0].conclusion = "success"'
check "a real red run's job list disqualifies it even when the run list says success" 1

real_case real-cancelled '.[0].event = "push" | .[0].conclusion = "success"'
check "a real cancelled run's job list (every leg cancelled) disqualifies it" 1

# --- /usr/bin/jq (the macOS jq-1.7.1-apple) ------------------------------

# The runner ships jq 1.7.1. Where /usr/bin/jq is that version, run the date
# arithmetic and the leg-set filter under it; elsewhere say so, visibly. The
# first Ubuntu leg stays the authority for 1.7.1 behaviour.
SYSJQ=/usr/bin/jq
if [[ -x "$SYSJQ" ]] && "$SYSJQ" --version 2>/dev/null | grep -q '^jq-1\.7\.1'; then
	mkdir -p "$SCRATCH/jq17"
	ln -sf "$SYSJQ" "$SCRATCH/jq17/jq"
	LFR_PATH="$SCRATCH/jq17"
	reset
	green_run 180 push "$((6 * DAY - 1))"
	lfr -- "$SHA"
	check "[jq 1.7.1] 6 days minus one second qualifies" 0 180
	reset
	green_run 181 push "$((6 * DAY))"
	lfr -- "$SHA"
	check "[jq 1.7.1] exactly 6 days does not qualify" 1
	reset
	green_run 182 push -60
	lfr -- "$SHA"
	check "[jq 1.7.1] a negative age does not qualify" 1
	reset
	add_run 183 push completed success "$DAY"
	add_view 183 core=success parity=success
	lfr -- "$SHA"
	check "[jq 1.7.1] a missing leg disqualifies the run (leg-set filter)" 1
	add_view 183 "${GREEN[@]}"
	lfr -- "$SHA"
	check "[jq 1.7.1] every leg green qualifies (leg-set filter)" 0 183
	LFR_PATH=""
else
	note_skip "$SYSJQ is '$("$SYSJQ" --version 2>/dev/null || echo absent)', not jq-1.7.1*: the date arithmetic and the leg-set filter run only under the host jq here; the first Ubuntu leg is the 1.7.1 authority"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count  Skipped: $skip_count"
[[ "$fail_count" -eq 0 ]]
