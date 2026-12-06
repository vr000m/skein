#!/usr/bin/env bash
# Fixtures for scripts/lint-plan-vocabulary.sh and scripts/lib/plan-header.sh:
# the Plan format table, the format-1 legacy lexicon, the format-2 vocabulary and
# layout rules, the Status by Completed table (one fixture per cell), and the
# shipped template instantiated with `**Plan format**: 2`.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINT="$ROOT_DIR/scripts/lint-plan-vocabulary.sh"
TEMPLATE="$ROOT_DIR/plugins/skein/skills/dev-plan/template.md"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/plan-vocab-lint.XXXXXX")"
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

# plan <header-lines> [body-lines]: write one plan into a fresh directory and
# print the directory. The header goes above `## Objective`.
plan() {
	local dir
	dir="$(mktemp -d "$WORK/p.XXXXXX")"
	{
		printf '# Task: fixture\n\n'
		printf '%b' "$1"
		printf '\n## Objective\n\n'
		printf '%b' "${2:-}"
		printf '\n<!-- reviewed: 2026-12-05 @ 0000000000000000000000000000000000000000 -->\n\n## Progress\n\n- [x] done\n'
	} >"$dir/20261205-feature-fixture.md"
	echo "$dir"
}

# expect <label> <pass|fail> <stderr-or-stdout fragment|-> <dir>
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

# --- Plan format table ------------------------------------------------------
expect "format absent: format 1, passes" pass - "$(plan '**Status**: Complete\n')"
expect "format 1: passes" pass - "$(plan '**Status**: Complete\n**Plan format**: 1\n')"
expect "format 2: format-2 rules apply" fail "Completed" "$(plan "**Status**: Shipped\n$F2")"
expect "non-integer format: invalid Plan format" fail "invalid Plan format" "$(plan '**Status**: Complete\n**Plan format**: two\n')"
expect "unknown higher format: unknown Plan format" fail "unknown Plan format" "$(plan '**Status**: Complete\n**Plan format**: 3\n')"
expect "format 0: unknown Plan format" fail "unknown Plan format" "$(plan '**Status**: Complete\n**Plan format**: 0\n')"
expect "duplicate format: duplicate Plan format" fail "duplicate Plan format" "$(plan '**Status**: Complete\n**Plan format**: 2\n**Plan format**: 1\n')"
expect "format below the marker or in the body: ignored, format 1" pass - "$(plan '**Status**: Complete\n' '**Plan format**: 2\n')"

# --- format 1: legacy lexicon -----------------------------------------------
expect "format 1: valid word" pass - "$(plan '**Status**: Shipped\n')"
expect "format 1: trailing free text" pass - "$(plan '**Status**: Shipped (PR #69, 2026-12-01)\n')"
expect "format 1: Complete, Completed, Done" pass - "$(plan '**Status**: Done\n')"
expect "format 1: unknown word is reported, not failed" pass "legacy lexicon" "$(plan '**Status**: Phases 1-8 landed\n')"
expect "format 1: table form" pass - "$(plan '| **Status** | Shipped |\n')"
expect "format 1: **Status:** form" pass - "$(plan '**Status:** Shipped\n')"
expect "format 1: missing Status is reported, not failed" pass "no Status line" "$(plan '**Component**: x\n')"
expect "format 1: Completed rules do not apply" pass - "$(plan '**Status**: Shipped\n')"

# --- format 2: vocabulary and layout ----------------------------------------
for word in "Not Started" "In Progress" "In Review" "Blocked" "Paused"; do
	expect "format 2: non-final '$word'" pass - "$(plan "**Status**: $word\n$F2")"
done
expect "format 2: Shipped with a date" pass - "$(plan "**Status**: Shipped\n**Completed**: 2026-12-05\n$F2")"
expect "format 2: lifecycle values separated by bare CR" pass - "$(plan "$F2**Status**: Shipped\r**Completed**: 2026-12-05\n")"
expect "format 2: unknown word" fail "not one of" "$(plan "**Status**: Done\n$F2")"
expect "format 2: legacy word Complete" fail "not one of" "$(plan "**Status**: Complete\n$F2")"
expect "format 2: trailing free text" fail "not one of" "$(plan "**Status**: Shipped (PR #1)\n**Completed**: 2026-12-05\n$F2")"
expect "format 2: table form" fail "bold-line" "$(plan "| **Status** | Shipped |\n$F2")"
expect "format 2: **Status:** form" fail "bold-line" "$(plan "**Status:** Shipped\n$F2")"
expect "format 2: missing Status" fail "missing Status" "$(plan "**Component**: x\n$F2")"
expect "format 2: Completed in the table form" fail "bold-line" "$(plan "**Status**: Shipped\n| **Completed** | 2026-12-05 |\n$F2")"

# --- format 2: Status by Completed (one fixture per cell) -------------------
declare_cell() { # <status> <class> <pass|fail>
	local status="$1" class="$2" want="$3" line=""
	case "$class" in
	absent) line="" ;;
	empty) line='**Completed**:\n' ;;
	placeholder) line='**Completed**: YYYY-MM-DD (fill when done)\n' ;;
	date) line='**Completed**: 2026-12-05\n' ;;
	other) line='**Completed**: soon\n' ;;
	esac
	expect "format 2 cell: $status x $class -> $want" "$want" - "$(plan "**Status**: $status\n${line}$F2")"
}
for class in absent empty placeholder date other; do
	case "$class" in date) want=pass ;; *) want=fail ;; esac
	declare_cell Shipped "$class" "$want"
done
for class in absent empty placeholder date other; do
	case "$class" in absent | placeholder) want=pass ;; *) want=fail ;; esac
	declare_cell "In Progress" "$class" "$want"
done
expect "a Plan format that wraps 64-bit arithmetic is unknown, not format 2" fail "unknown Plan format: 18446744073709551618" "$(plan '**Status**: Shipped\n**Plan format**: 18446744073709551618\n')"
bad="$(plan "**Status**: Shipped\n**Completed**: 2026-12-05\n$F2")"
printf '\377\n' >>"$bad/20261205-feature-fixture.md"
expect "format 2: a plan the locator cannot read fails" fail "cannot read the Status line" "$bad"

# --- fences and the body ----------------------------------------------------
fence='```'
expect "a fenced Status line before the real one is skipped" pass - "$(plan "$fence\n**Status**: nonsense\n$fence\n**Status**: Shipped\n")"
expect "format 2: a body Status line is not read" pass - "$(plan "**Status**: In Progress\n$F2" '**Status**: nonsense\n')"

# --- the shipped template, instantiated with Plan format 2 ------------------
tdir="$(mktemp -d "$WORK/t.XXXXXX")"
sed -n '/^# Task: \[Title\]$/,$p' "$TEMPLATE" |
	sed -e 's/^\*\*Status\*\*:.*$/**Status**: Not Started/' >"$tdir/20261205-feature-template.md"
if grep -q '^\*\*Plan format\*\*: 2' "$tdir/20261205-feature-template.md"; then
	expect "template instantiated as format 2 passes the vocabulary lint" pass - "$tdir"
else
	fail "template instantiated: the shipped template carries no **Plan format**: 2 line"
fi

# --- the real plans directory passes ---------------------------------------
expect "the real docs/dev_plans corpus passes" pass - "$ROOT_DIR/docs/dev_plans"

# --- plan-header.sh interface -----------------------------------------------
# shellcheck source=/dev/null
source "$ROOT_DIR/scripts/lib/plan-header.sh"
hdir="$(plan '**Status**: Shipped (PR #1)\n**Plan format**: 2\n**Completed**: 2026-12-05\n' '**Status**: body\n')"
hfile="$hdir/20261205-feature-fixture.md"
check_field() { # <field> <expected>
	local got
	got="$(plan_header_field "$hfile" "$1")"
	if [[ "$got" == "$2" ]]; then pass "plan_header_field $1 = '$2'"; else fail "plan_header_field $1: got '$got', want '$2'"; fi
}
check_field status "Shipped (PR #1)"
check_field completed "2026-12-05"
check_field format "2"
check_field format-count "1"
check_field status-form "bold"
if plan_header_field "$hfile" nonsense 2>/dev/null; then fail "plan_header_field rejects an unknown field"; else pass "plan_header_field rejects an unknown field"; fi

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
