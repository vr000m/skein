#!/usr/bin/env bash
# lint-plan-index.sh — plan Status versus the plans index (README.md).
#
# Usage: scripts/lint-plan-index.sh [plans-dir]   (default docs/dev_plans)
#
# Two checks, for plans in either format:
#   1. a plan's Status maps (by leading word) to the `## ` section its index row
#      sits under: Not Started -> Planned; In Progress, In Review, Blocked ->
#      In Progress / Partially Shipped; Shipped, Complete, Completed, Done ->
#      Shipped; Paused -> Paused / Abandoned.
#   2. every plan file `[0-9]{8}-*.md` has a row whose last cell holds
#      `[plan](<file>.md)`.
#
# A format-1 plan whose Status matches no leading word, or that has no Status
# line, is skipped with a NOTE on stderr; a format-2 plan with no Status line
# fails. An index row with no plan-file link is skipped. Exit 0 when clean, 1
# with `FAIL: <file>: <reason>` lines.
# Status-to-section table (single source of truth; parsed by this script and
# by tests/parity/test-plan-status-parity.sh):
# table: Not Started => Planned
# table: In Progress => In Progress / Partially Shipped
# table: In Review => In Progress / Partially Shipped
# table: Blocked => In Progress / Partially Shipped
# table: Shipped => Shipped
# table: Complete => Shipped
# table: Completed => Shipped
# table: Done => Shipped
# table: Paused => Paused / Abandoned
#
set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/plan-header.sh
source "$ROOT/scripts/lib/plan-header.sh"

PLANS_DIR="${1:-docs/dev_plans}"
INDEX="$PLANS_DIR/README.md"

# Status-to-section table: the `# table:` header lines above are the only source.
WORDS=()
SECTIONS=()
while IFS=$'\t' read -r word section; do
	WORDS+=("$word")
	SECTIONS+=("$section")
done < <(sed -n 's/^# table: \(.*\) => \(.*\)$/\1\t\2/p' "${BASH_SOURCE[0]}")

failures=0
fail() {
	printf 'FAIL: %s: %s\n' "$1" "$2"
	failures=$((failures + 1))
}
note() { printf 'NOTE: %s: %s\n' "$1" "$2" >&2; }

# expected_section <status>: the index section for the status's leading word.
expected_section() {
	local status="$1" i word rest
	for i in "${!WORDS[@]}"; do
		word="${WORDS[$i]}"
		if [[ "$status" == "$word" ]]; then
			echo "${SECTIONS[$i]}"
			return 0
		fi
		if [[ "$status" == "$word"* ]]; then
			rest="${status#"$word"}"
			if [[ ! "${rest:0:1}" =~ [A-Za-z] ]]; then
				echo "${SECTIONS[$i]}"
				return 0
			fi
		fi
	done
	return 1
}

if [[ ! -f "$INDEX" ]]; then
	echo "lint-plan-index: no $INDEX" >&2
	exit 1
fi

# One "<plan-file><TAB><section>" line per index row whose last cell links a plan.
rows="$(awk '
	{ sub(/\r$/, "") }
	/^```|^~~~/ { fence = !fence; next }
	fence { next }
	/^## / { section = substr($0, 4); next }
	/^\|/ && match($0, /\[plan\]\([^)]*\.md\)[ \t]*\|[ \t]*$/) {
		link = substr($0, RSTART, RLENGTH)
		sub(/^\[plan\]\(/, "", link)
		sub(/\)[ \t]*\|[ \t]*$/, "", link)
		printf "%s\t%s\n", link, section
	}
' "$INDEX")"

shopt -s nullglob
plans=("$PLANS_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-*.md)
if [[ "${#plans[@]}" -eq 0 ]]; then
	echo "lint-plan-index: no plans under $PLANS_DIR" >&2
	exit 1
fi

for file in "${plans[@]}"; do
	name="$(basename "$file")"
	section="$(printf '%s\n' "$rows" | awk -F'\t' -v n="$name" '$1 == n { print $2; exit }')"
	if [[ -z "$section" ]]; then
		fail "$name" "no row in the plans index"
		continue
	fi
	format=1
	if [[ "$(plan_header_field "$file" format-count)" -gt 0 ]]; then
		raw="$(plan_header_field "$file" format)"
		[[ "$raw" =~ ^[0-9]+$ ]] && format="$(plan_header_format_int "$raw")"
	fi
	rc=0
	status="$(plan_header_field "$file" status)" || rc=$?
	if [[ "$rc" -gt 1 ]]; then
		fail "$name" "cannot read the Status line"
		continue
	fi
	if [[ "$rc" -eq 1 ]]; then
		if [[ "$format" -eq 2 ]]; then
			fail "$name" "missing Status line (format 2)"
		else
			note "$name" "format 1, no Status line; skipped"
		fi
		continue
	fi
	if ! want="$(expected_section "$status")"; then
		if [[ "$format" -eq 2 ]]; then
			fail "$name" "Status '$status' maps to no index section"
		else
			note "$name" "format 1, Status leading word matches no index section: $status"
		fi
		continue
	fi
	if [[ "$section" != "$want" ]]; then
		fail "$name" "Status '$status' belongs under '$want' but its index row is under '$section'"
	fi
done

if [[ "$failures" -gt 0 ]]; then
	exit 1
fi
