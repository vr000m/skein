#!/usr/bin/env bash
# lint-plan-checklist.sh — no open checkboxes in a finished format-2 plan.
#
# Usage: scripts/lint-plan-checklist.sh [plans-dir]   (default docs/dev_plans)
#
# A format-2 plan whose Status is Shipped and that has a `- [ ]` line under
# `## Testing Notes`, `## Acceptance Criteria` or `## Progress` fails. Format-1
# plans and non-final Status values are skipped. Exit 0 when clean, 1 with
# `FAIL: <file>: <reason>` lines.
set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/plan-header.sh
source "$ROOT/scripts/lib/plan-header.sh"

PLANS_DIR="${1:-docs/dev_plans}"

failures=0
fail() {
	printf 'FAIL: %s: %s\n' "$1" "$2"
	failures=$((failures + 1))
}

shopt -s nullglob
plans=("$PLANS_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-*.md)
if [[ "${#plans[@]}" -eq 0 ]]; then
	echo "lint-plan-checklist: no plans under $PLANS_DIR" >&2
	exit 1
fi

for file in "${plans[@]}"; do
	name="$(basename "$file")"
	[[ "$(plan_header_field "$file" format-count)" -gt 0 ]] || continue
	raw="$(plan_header_field "$file" format)"
	[[ "$raw" =~ ^[0-9]+$ ]] || continue
	[[ "$(plan_header_format_int "$raw")" -eq 2 ]] || continue
	rc=0
	status="$(plan_header_field "$file" status)" || rc=$?
	if [[ "$rc" -gt 1 ]]; then
		fail "$name" "cannot read the Status line"
		continue
	fi
	[[ "$status" == Shipped ]] || continue
	open="$(awk '
		/^ ? ? ?(```|~~~)/ { fence = !fence; next }
		fence { next }
		/^## / { watch = ($0 == "## Testing Notes" || $0 == "## Acceptance Criteria" || $0 == "## Progress"); next }
		watch && /^[ \t]*- \[ \]/ { printf "%d ", NR }
	' "$file")"
	if [[ -n "$open" ]]; then
		fail "$name" "Shipped plan has an unchecked box at line(s): ${open% }"
	fi
done

if [[ "$failures" -gt 0 ]]; then
	exit 1
fi
