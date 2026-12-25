#!/usr/bin/env bash
# Usage: bash publish-fixer-report.sh <target> <raw-report> [<raw-report> ...]
set -euo pipefail
unset CDPATH
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"

[[ $# -ge 2 ]] || exit 2
target="$1"
shift
snapshots=()
for raw_report in "$@"; do
	gauntlet_assert_no_symlink "$raw_report" fixer-report || exit 1
	[[ -f "$raw_report" ]] || exit 1
	# The sentinel protects trailing newlines from command substitution.
	snapshot="$(iconv -f UTF-8 -t UTF-8 <"$raw_report" |
		jq -ejRs -L "$SCRIPT_DIR" '
			include "strict-report";
			. as $raw | strict_report
			| if all(.claimed, .quarantined, .design_deltas; type == "array")
			  then $raw + "." else error("expected fixer report arrays") end
		')" || exit 1
	snapshots+=("${snapshot%.}")
done

if [[ "${#snapshots[@]}" -eq 1 ]]; then
	gauntlet_guarded_atomic_write "$target" "" fixer-report replace "${snapshots[0]}"
else
	merged="$(printf '%s\n' "${snapshots[@]}" |
		jq -cs 'reduce .[] as $report ({claimed: [], quarantined: [], design_deltas: []};
			.claimed += $report.claimed | .quarantined += $report.quarantined | .design_deltas += $report.design_deltas)')" ||
		exit 1
	gauntlet_guarded_atomic_write "$target" "" fixer-report replace "$merged"$'\n'
fi
