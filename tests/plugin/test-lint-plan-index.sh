#!/usr/bin/env bash
# Fixtures for scripts/lint-plan-index.sh: a plan's Status must map to the index
# section its README row sits in, and every plan file needs a row.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINT="$ROOT_DIR/scripts/lint-plan-index.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/plan-index-lint.XXXXXX")"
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

SEC_IN='In Progress / Partially Shipped'
SEC_PLANNED='Planned'
SEC_SHIPPED='Shipped'
SEC_PAUSED='Paused / Abandoned'

# plan <dir> <file> <header-lines>: write one plan file into <dir>.
plan() {
	{
		printf '# Task: fixture\n\n'
		printf '%b' "$3"
		printf '\n## Objective\n\nx\n'
	} >"$1/$2"
}

# readme <dir> <section> <row-cells-after-name...>: write a README.md holding one
# row under <section>; the other three sections are empty. The last arg is the
# whole last cell. A missing row is expressed by passing an empty last cell.
readme() {
	local dir="$1" section="$2" cell="$3" s
	{
		printf '# Development Plans\n\n'
		for s in "$SEC_IN" "$SEC_PLANNED" "$SEC_SHIPPED" "$SEC_PAUSED"; do
			printf '## %s\n\n| Date | Type | Name | Comp | PR | Branch | Plan |\n' "$s"
			printf '|------|------|------|------|----|--------|------|\n'
			if [[ "$s" == "$section" && -n "$cell" ]]; then
				printf '| 2026-12-05 | feature | fixture | meta | — | b | %s |\n' "$cell"
			else
				printf '\n_(none)_\n'
			fi
			printf '\n'
		done
	} >"$dir/README.md"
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

PLAN=20261205-feature-fixture.md
LINK="[plan]($PLAN)"

# fx <status-header> <section> [cell] [format-line]: build a fixture dir.
fx() {
	local dir
	dir="$(mktemp -d "$WORK/d.XXXXXX")"
	plan "$dir" "$PLAN" "**Status**: $1\n${4:-}"
	readme "$dir" "$2" "${3-$LINK}"
	echo "$dir"
}

# --- Status to section mapping, one fixture per row -------------------------
map_row() { # <status> <right section> <wrong section>
	expect "map: '$1' under '$2' passes" pass - "$(fx "$1" "$2")"
	expect "map: '$1' under '$3' fails" fail "$PLAN" "$(fx "$1" "$3")"
}
map_row "Not Started" "$SEC_PLANNED" "$SEC_SHIPPED"
map_row "In Progress" "$SEC_IN" "$SEC_PLANNED"
map_row "In Review" "$SEC_IN" "$SEC_PLANNED"
map_row "Blocked" "$SEC_IN" "$SEC_PLANNED"
map_row "Shipped" "$SEC_SHIPPED" "$SEC_IN"
map_row "Complete" "$SEC_SHIPPED" "$SEC_IN"
map_row "Completed" "$SEC_SHIPPED" "$SEC_IN"
map_row "Done" "$SEC_SHIPPED" "$SEC_IN"
map_row "Paused" "$SEC_PAUSED" "$SEC_SHIPPED"

# --- fixtures from the plan -------------------------------------------------
expect "match: exit 0" pass - "$(fx 'Shipped' "$SEC_SHIPPED")"
expect "mismatch: names the plan and the section" fail "FAIL: $PLAN" "$(fx 'Shipped' "$SEC_PLANNED")"
expect "mismatch: names the section the row sits in" fail "$SEC_PLANNED" "$(fx 'Shipped' "$SEC_PLANNED")"

d="$(fx 'Shipped' "$SEC_SHIPPED" '')"
expect "plan with no index row fails" fail "$PLAN" "$d"

d="$(fx 'Shipped' "$SEC_SHIPPED")"
printf '| 2026-12-05 | feature | orphan | meta | — | b | — |\n' >>"$d/README.md"
expect "index row with no plan-file link is skipped" pass - "$d"

expect "multi-PR cell: the PR cell is ignored" pass - "$(
	d="$(mktemp -d "$WORK/d.XXXXXX")"
	plan "$d" "$PLAN" '**Status**: Shipped\n'
	{
		printf '## %s\n\n| Date | Type | Name | Comp | PR | Branch | Plan |\n' "$SEC_SHIPPED"
		printf '|------|------|------|------|----|--------|------|\n'
		printf '| 2026-12-05 | feature | fixture | meta | [#1](u), [docs #2](u) | b | %s |\n' "$LINK"
	} >"$d/README.md"
	echo "$d"
)"

expect "format 1: unmatched leading word is skipped and reported" pass "NOTE" "$(fx 'Phases 1–8 landed' "$SEC_SHIPPED")"

d="$(mktemp -d "$WORK/d.XXXXXX")"
plan "$d" "$PLAN" '**Component**: x\n'
readme "$d" "$SEC_SHIPPED" "$LINK"
expect "format 1: no Status line is skipped and reported" pass "NOTE" "$d"

d="$(mktemp -d "$WORK/d.XXXXXX")"
plan "$d" "$PLAN" '**Component**: x\n**Plan format**: 2\n'
readme "$d" "$SEC_SHIPPED" "$LINK"
expect "format 2: no Status line fails" fail "$PLAN" "$d"

d="$(fx 'Shipped' "$SEC_SHIPPED")"
printf '# Backlog\n\n**Status**: nonsense\n' >"$d/CODEX_MIRROR_BACKLOG.md"
expect "CODEX_MIRROR_BACKLOG.md is not a plan" pass - "$d"

# --- vacuous-pass guard -----------------------------------------------------
echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
