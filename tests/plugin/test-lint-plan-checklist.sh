#!/usr/bin/env bash
# Fixtures for scripts/lint-plan-checklist.sh: a format-2 plan with a final
# Status may not leave `- [ ]` under Testing Notes, Acceptance Criteria or
# Progress. Format 1 plans are skipped.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINT="$ROOT_DIR/scripts/lint-plan-checklist.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/plan-checklist-lint.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

pass_count=0
fail_count=0
pass() {
	echo "PASS: $*"
	pass_count=$((pass_count + 1))
}
fail() {
	echo "FAIL: $*" >&2
	fail_count=$((fail_count + 1))
}

# plan <header-lines> <testing-bullet> <acceptance-bullet> <progress-bullet>:
# write one plan into a fresh directory and print the directory.
plan() {
	local dir
	dir="$(mktemp -d "$WORK/p.XXXXXX")"
	{
		printf '# Task: fixture\n\n'
		printf '%b' "$1"
		printf '\n## Objective\n\nx\n\n'
		printf '## Acceptance Criteria\n\n%s\n\n' "$3"
		printf '## Testing Notes\n\n%s\n\n' "$2"
		printf '## Progress\n\n%s\n' "$4"
	} >"$dir/20261205-feature-fixture.md"
	echo "$dir"
}

# expect <label> <pass|fail> <output fragment|-> <dir>
expect() {
	local label="$1" want="$2" fragment="$3" dir="$4" out rc=0
	out="$("$LINT" "$dir" 2>&1)" || rc=$?
	if [[ "$want" == pass && "$rc" -ne 0 ]]; then
		fail "$label: expected exit 0, got $rc: $out"
	elif [[ "$want" == fail && "$rc" -ne 1 ]]; then
		fail "$label: expected exit 1, got $rc: $out"
	elif [[ "$fragment" != - && "$out" != *"$fragment"* ]]; then
		fail "$label: output lacks '$fragment': $out"
	else
		pass "$label"
	fi
}

F2='**Plan format**: 2\n'
OPEN='- [ ] still open'
DONE='- [x] done'
PLAIN='- a plain bullet'

expect "format 1 (absent): unchecked boxes skipped" pass - "$(plan '**Status**: Shipped\n' "$OPEN" "$OPEN" "$OPEN")"
expect "format 1 (explicit): unchecked boxes skipped" pass - "$(plan '**Status**: Shipped\n**Plan format**: 1\n' "$OPEN" "$OPEN" "$OPEN")"
expect "format 2 clean: Shipped, all done" pass - "$(plan "**Status**: Shipped\n$F2" "$PLAIN" "$PLAIN" "$DONE")"
expect "format 2: Shipped with unchecked box under Testing Notes" fail "20261205-feature-fixture.md" "$(plan "**Status**: Shipped\n$F2" "$OPEN" "$PLAIN" "$DONE")"
expect "format 2: Shipped with unchecked box under Acceptance Criteria" fail "20261205-feature-fixture.md" "$(plan "**Status**: Shipped\n$F2" "$PLAIN" "$OPEN" "$DONE")"
expect "format 2: Shipped with unchecked box under Progress" fail "20261205-feature-fixture.md" "$(plan "**Status**: Shipped\n$F2" "$PLAIN" "$PLAIN" "$OPEN")"
for word in "Not Started" "In Progress" "In Review" "Blocked" "Paused"; do
	expect "format 2: non-final '$word' with unchecked boxes skipped" pass - "$(plan "**Status**: $word\n$F2" "$OPEN" "$OPEN" "$OPEN")"
done

# A plan the marker.py locator cannot read (here: not UTF-8) must fail the lint,
# not read as a Status-less plan and pass with its open boxes.
bad="$(plan "**Status**: Shipped\n$F2" "$OPEN" "$PLAIN" "$DONE")"
printf '\377\n' >>"$bad/20261205-feature-fixture.md"
expect "format 2: a plan the locator cannot read fails" fail "cannot read the Status line" "$bad"
# A Plan format that wraps bash's 64-bit arithmetic is not format 2.
expect "format 2: 2^64 + 2 is not format 2" pass - "$(plan '**Status**: Shipped\n**Plan format**: 18446744073709551618\n' "$OPEN" "$OPEN" "$OPEN")"

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
