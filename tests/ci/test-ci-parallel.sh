#!/usr/bin/env bash
# test-ci-parallel.sh — scripts/ci-parallel.sh against a stub `just`: which
# groups run, that they overlap, how failures and signals are reported.
#
# Run it as `/bin/bash tests/ci/test-ci-parallel.sh` (bash 3.2 on macOS); the
# script under test is called as "$BASH" <script>.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC1091  # sourced libs are inputs of lint-scripts
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ci-parallel.sh"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
. "$ROOT/scripts/lib/ci-groups.sh"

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

# The stub is called as `just ci-group NAME`. Per-case behaviour comes from the
# files in $CTL: fail-NAME fails, meet makes each group wait until $CTL/meet of
# them have started, hang leaves a grandchild asleep.
BIN="$SCRATCH/bin"
mkdir -p "$BIN"
cat >"$BIN/just" <<'STUB'
#!/bin/bash
echo "$*" >>"$CTL/calls"
echo "$TMPDIR" >>"$CTL/tmpdirs"
echo "${PYTHONDONTWRITEBYTECODE:-unset}" >>"$CTL/bytecode"
[ -d "$TMPDIR" ] || exit 9
: >"$CTL/started-$2"
if [ -f "$CTL/meet" ]; then
	want="$(cat "$CTL/meet")"
	tries=0
	while [ "$(find "$CTL" -name 'started-*' | wc -l)" -lt "$want" ]; do
		tries=$((tries + 1))
		[ "$tries" -lt 300 ] || exit 8
		sleep 0.1
	done
fi
if [ -f "$CTL/hang" ]; then
	sleep 300 &
	echo "$!" >>"$CTL/grandchildren"
	wait
fi
echo "log line of $2"
[ ! -f "$CTL/fail-$2" ] || exit 7
: >"$CTL/finished-$2"
STUB
chmod +x "$BIN/just"

# new_case: a fresh control directory and a fresh TMPDIR for the script.
new_case() {
	CTL="$(mktemp -d "$SCRATCH/ctl.XXXXXX")"
	TMP="$(mktemp -d "$SCRATCH/tmp.XXXXXX")"
	: >"$CTL/calls"
}

# run ARGS...: sets OUT (stdout and stderr) and RC.
run() {
	RC=0
	OUT="$(CTL="$CTL" TMPDIR="$TMP" PATH="$BIN:$PATH" "$BASH" "$SCRIPT" "$@" 2>&1)" || RC=$?
}

calls() { LC_ALL=C sort "$CTL/calls"; }

regular="$(for g in $(ci_legs); do ci_group_extra "$g" || echo "ci-group $g"; done | LC_ALL=C sort)"

new_case
grep -c . <<<"$regular" >"$CTL/meet"
run
if [[ "$RC" -eq 0 && "$(calls)" == "$regular" ]]; then
	pass "no arguments: every regular group runs once, all at the same time, and no extra group"
else
	fail "no arguments: rc=$RC calls=[$(calls)] out=$OUT"
fi
if [[ "$(sort -u "$CTL/tmpdirs" | grep -c .)" -eq "$(grep -c . <<<"$regular")" ]]; then
	pass "each group gets its own existing TMPDIR"
else
	fail "groups share a TMPDIR: $(cat "$CTL/tmpdirs")"
fi
if [[ "$(sort -u "$CTL/bytecode")" == 1 ]]; then
	pass "no group writes Python bytecode into the shared checkout"
else
	fail "PYTHONDONTWRITEBYTECODE in the groups: $(sort -u "$CTL/bytecode")"
fi
if [[ -z "$(ls -A "$TMP")" ]]; then
	pass "a green run leaves no scratch files"
else
	fail "a green run left: $(ls -A "$TMP")"
fi

new_case
: >"$CTL/fail-core"
run core pytest gauntlet-a
if [[ "$RC" -eq 1 && "$OUT" == *"FAIL core"* && "$OUT" == *"exit 7"* && "$OUT" == *"PASS pytest"* && "$OUT" == *"failed: core "* ]]; then
	pass "a failing group makes the run exit 1 and is named"
else
	fail "failing group: rc=$RC out=$OUT"
fi
if [[ -f "$CTL/finished-pytest" && -f "$CTL/finished-gauntlet-a" ]]; then
	pass "the other groups still run to their end"
else
	fail "a failing group stopped the others: $(ls "$CTL")"
fi
if [[ "$OUT" == *"log line of core"* && "$OUT" != *"log line of pytest"* && -n "$(find "$TMP" -name core.log)" ]]; then
	pass "only the failing group's log is shown, and the logs are kept"
else
	fail "log handling: out=$OUT kept=$(find "$TMP" -name '*.log')"
fi

new_case
run py313 core core
if [[ "$RC" -eq 0 && "$(calls)" == "ci-group core
ci-group py313" ]]; then
	pass "named groups only: an extra group runs when named, a repeated name runs once"
else
	fail "named groups: rc=$RC calls=[$(calls)] out=$OUT"
fi

new_case
run core nope
if [[ "$RC" -eq 2 && "$OUT" == *"unknown group 'nope'"* && -z "$(calls)" ]]; then
	pass "an unknown group exits 2 before anything runs"
else
	fail "unknown group: rc=$RC calls=[$(calls)] out=$OUT"
fi

new_case
export JUST_DRY_RUN=true
run core
unset JUST_DRY_RUN
if [[ "$RC" -eq 2 && "$OUT" == *JUST_DRY_RUN* && -z "$(calls)" ]]; then
	pass "a JUST_* variable is refused before anything runs"
else
	fail "JUST_* refusal: rc=$RC calls=[$(calls)] out=$OUT"
fi

new_case
: >"$CTL/hang"
: >"$CTL/grandchildren"
CTL="$CTL" TMPDIR="$TMP" PATH="$BIN:$PATH" "$BASH" "$SCRIPT" core pytest >"$CTL/out" 2>&1 &
pid=$!
tries=0
while [[ "$(grep -c . "$CTL/grandchildren" || true)" -lt 2 && "$tries" -lt 300 ]]; do
	tries=$((tries + 1))
	sleep 0.1
done
kill -TERM "$pid"
RC=0
wait "$pid" || RC=$?
alive=""
while IFS= read -r child; do
	tries=0
	while kill -0 "$child" 2>/dev/null && [[ "$tries" -lt 50 ]]; do
		tries=$((tries + 1))
		sleep 0.1
	done
	if kill -0 "$child" 2>/dev/null; then alive="$alive $child"; fi
done <"$CTL/grandchildren"
if [[ "$RC" -eq 143 && -z "$alive" && "$(grep -c . "$CTL/grandchildren")" -eq 2 ]]; then
	pass "TERM exits 143 and stops the processes the groups started"
else
	fail "TERM: rc=$RC alive=[$alive] out=$(cat "$CTL/out")"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
