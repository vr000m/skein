#!/usr/bin/env bash
# Read the root causes recorded by completed gauntlet rounds.
#
# Usage:
#   root-cause-stop.sh --prior --ledger <path>
#
# Pass the convergence ledger as .gauntlet/<ledger-stem>.json. --prior prints
# one JSON object {root_cause_key, label, mechanism} per line, one per key,
# from the rounds the ledger lists, with every closing untrusted-content tag
# in label and mechanism escaped. A missing ledger prints nothing. Read-only.
# Exit 0 on success, 1 on state/I/O errors, 2 on invalid arguments.

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh disable=SC1091
. "$SCRIPT_DIR/root-causes-common.sh"

usage() {
	echo "usage: root-cause-stop.sh --prior --ledger <path>" >&2
}

fail() {
	printf 'root-cause-stop: %s\n' "$1" >&2
	exit 1
}

prior() {
	local round_count round rows all=""
	[[ -e "$ledger_path" || -L "$ledger_path" ]] || return 0
	gauntlet_assert_no_symlink "$ledger_path" root-cause-stop || exit 1
	[[ -f "$ledger_path" && -r "$ledger_path" ]] || fail "expected a readable regular file at $ledger_path"
	round_count="$(jq -ers 'if length == 1 and (.[0].rounds | type == "array")
		then .[0].rounds | length else error("no rounds array") end' "$ledger_path")" ||
		fail "cannot read ledger at $ledger_path"
	for ((round = 1; round <= round_count; round++)); do
		rows="$(root_causes_read_round "${ledger_path%.json}" "$round")" ||
			fail "cannot read the root causes of round $round"
		[[ -z "$rows" ]] || all+="$rows"$'\n'
	done
	printf '%s' "$all" | jq -cs '
		def escaped:
			gsub("<\\s*/\\s*untrusted-content\\b[^>]*>"; "<\\/untrusted-content>"; "i");
		reduce .[] as $row ([];
			if any(.[]; .root_cause_key == $row.root_cause_key) then .
			else . + [$row | {root_cause_key, label: (.label | escaped), mechanism: (.mechanism | escaped)}] end)
		| .[]
	'
}

mode=""
ledger_path=""
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
	usage
	exit 0
fi
while (($# > 0)); do
	case "$1" in
	--prior) mode=prior ;;
	--ledger)
		if [[ $# -lt 2 || -n "$ledger_path" || -z "$2" ]]; then
			usage
			exit 2
		fi
		ledger_path="$2"
		shift
		;;
	*)
		usage
		exit 2
		;;
	esac
	shift
done
ledger_name="${ledger_path##*/}"
ledger_parent="${ledger_path%/*}"
if [[ -z "$mode" || -z "${ledger_name%.json}" || "$ledger_name" != *.json || "${ledger_parent##*/}" != .gauntlet ]]; then
	usage
	exit 2
fi
[[ "$ledger_path" == /* ]] || ledger_path="$PWD/$ledger_path"
prior
