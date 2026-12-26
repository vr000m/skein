#!/usr/bin/env bash
# Validate and publish one fixer report or merge several verified reports.
#
# Usage: publish-fixer-report.sh <target> <raw-report> [<raw-report> ...]
#
# Exit 0 on success, 1 on invalid reports or state/I/O errors, 2 on invalid arguments.

set -euo pipefail
unset CDPATH
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"

usage() {
	printf 'usage: publish-fixer-report.sh <target> <raw-report> [<raw-report> ...]\n'
}

fail() {
	printf 'publish-fixer-report: %s\n' "$1" >&2
	exit 1
}

case "${1:-}" in
--help | -h)
	if [[ $# -eq 1 ]]; then
		usage
		exit 0
	fi
	usage >&2
	exit 2
	;;
esac
if [[ $# -lt 2 || -z "$1" ]]; then
	usage >&2
	exit 2
fi
target="$1"
shift
snapshots=()
for raw_report in "$@"; do
	gauntlet_assert_no_symlink "$raw_report" fixer-report || exit 1
	[[ -f "$raw_report" && -r "$raw_report" ]] || fail "expected a readable regular report at $raw_report"
	# The sentinel protects trailing newlines from command substitution.
	snapshot="$(iconv -f UTF-8 -t UTF-8 <"$raw_report" |
		jq -ejRs -L "$SCRIPT_DIR" '
			include "strict-report";
			. as $raw | strict_report
			| if all(.claimed, .quarantined, .design_deltas; type == "array")
			  then $raw + "." else error("expected fixer report arrays") end
		')" || fail "invalid fixer report at $raw_report"
	snapshots+=("${snapshot%.}")
done

if [[ "${#snapshots[@]}" -eq 1 ]]; then
	gauntlet_guarded_atomic_write "$target" "" fixer-report replace "${snapshots[0]}" ||
		fail "cannot publish $target"
else
	merged="$(printf '%s\n' "${snapshots[@]}" |
		jq -cs 'reduce .[] as $report ({claimed: [], quarantined: [], design_deltas: []};
			.claimed += $report.claimed | .quarantined += $report.quarantined | .design_deltas += $report.design_deltas)')" ||
		fail "cannot merge fixer reports"
	gauntlet_guarded_atomic_write "$target" "" fixer-report replace "$merged"$'\n' ||
		fail "cannot publish $target"
fi
