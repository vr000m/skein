#!/usr/bin/env bash
# Persist the root causes of a round's verified substantive claims.
#
# Usage:
#   write-root-causes.sh --run-dir <dir> --round <N> [--manifest <auto-fix-manifest.json>] [--verified-claims]
#
# Reads fixer-report.json, claimed-keys.txt and quarantine.jsonl from
# <dir>/round-<N>/, open-guardrail8.jsonl from <dir>, and the applier manifest
# when named, joined to <dir>/round-<N>/annotated-envelope.json to key the
# applier's findings (an absent envelope means it owns none). Writes <dir>/round-<N>/root-causes.jsonl once: an existing file
# is refused. A row needs a fixer-report `claimed` entry whose finding key is
# in claimed-keys.txt, in neither quarantine.jsonl nor open-guardrail8.jsonl,
# not applied by the applier, and with a well-formed `root_cause`.
# With --verified-claims, read the conductor's claimed-findings.jsonl instead
# of the raw fixer report, so claims sharing a key cannot substitute for one another.
#
# Stdout: the count of claims that meet every condition but the last.
# Exit 0 on success, 1 on state/I/O errors, 2 on invalid arguments.

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh disable=SC1091
. "$SCRIPT_DIR/gauntlet-common.sh"

usage() {
	echo "usage: write-root-causes.sh --run-dir <dir> --round <N> [--manifest <path>] [--verified-claims]" >&2
}

fail() {
	printf 'write-root-causes: %s\n' "$1" >&2
	exit 1
}

run_dir=""
round=""
manifest=""
verified_claims=false
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
	usage
	exit 0
fi
while (($# > 0)); do
	if [[ "$1" == --verified-claims ]]; then
		verified_claims=true
		shift
		continue
	fi
	if [[ $# -lt 2 || -z "$2" ]]; then
		usage
		exit 2
	fi
	case "$1" in
	--run-dir) run_dir="$2" ;;
	--round) round="$2" ;;
	--manifest) manifest="$2" ;;
	*)
		usage
		exit 2
		;;
	esac
	shift 2
done
if [[ -z "$run_dir" || ! "$round" =~ ^[1-9][0-9]{0,14}$ ]]; then
	usage
	exit 2
fi
command -v jq >/dev/null 2>&1 || fail "jq is required"
FINDING_KEY="$(gc_bundled_script finding-key.sh)" || fail "cannot resolve finding-key.sh"
ROOT_CAUSE_KEY="$(gc_bundled_script root-cause-key.sh)" || fail "cannot resolve root-cause-key.sh"
CLAIMED_FINDINGS="$(gc_bundled_script claimed-findings.sh)" || fail "cannot resolve claimed-findings.sh"

round_dir="$run_dir/round-$round"
target="$round_dir/root-causes.jsonl"
tmp="$round_dir/.root-causes.tmp"

# 0 when the input exists and is safe to read, 1 when it is absent.
input_present() {
	[[ -e "$1" || -L "$1" ]] || return 1
	gauntlet_assert_no_symlink "$1" write-root-causes || exit 1
	[[ -f "$1" && -r "$1" ]] || fail "expected a readable regular file at $1"
}

keyed_rows() {
	input_present "$1" || return 0
	jq -rRs '
		split("\n")[] | select(test("^[ \t\r]*$") | not) | fromjson
		| if type == "object" and (.key | type == "string" and length > 0)
		  then .key else error("expected a keyed object") end
	' "$1" || fail "invalid keyed JSONL at $1"
}

[[ -d "$round_dir" ]] || fail "no round directory at $round_dir"
claimed_file="$round_dir/claimed-keys.txt"
input_present "$claimed_file" || fail "file not found: $claimed_file"
excluded="$(keyed_rows "$round_dir/quarantine.jsonl")" || exit 1
open_keys="$(keyed_rows "$run_dir/open-guardrail8.jsonl")" || exit 1
excluded+=$'\n'"$open_keys"

if [[ -n "$manifest" ]]; then
	input_present "$manifest" || fail "file not found: $manifest"
	envelope="$round_dir/annotated-envelope.json"
	# The ledger's own join, not (file, line): a fixer finding may share a
	# position with an applier one.
	if input_present "$envelope"; then
		applied_keys="$("$CLAIMED_FINDINGS" --envelope "$envelope" --manifest "$manifest" | "$FINDING_KEY" -)" ||
			fail "cannot key the applier's findings from $manifest and $envelope"
		excluded+=$'\n'"$applied_keys"
	fi
fi

claims=""
report="$round_dir/fixer-report.json"
if [[ "$verified_claims" == true ]]; then
	report="$round_dir/claimed-findings.jsonl"
	input_present "$report" || fail "file not found: $report"
	claims="$(jq -cs 'if all(.[]; type == "object") then .[] else error("invalid claim") end' "$report")" ||
		fail "invalid verified claims at $report"
elif input_present "$report" && [[ -s "$report" ]]; then
	claims="$(jq -cs '
		if length == 1 and (.[0] | type == "object") and (.[0].claimed // [] | type == "array")
		then .[0].claimed // [] | .[]
		else error("invalid fixer report") end
	' "$report")" || fail "invalid fixer report at $report"
fi

rows=""
claim_keys=$'\n'
reported=$'\n'
while IFS= read -r claim; do
	[[ -n "$claim" ]] || continue
	key="$(printf '%s\n' "$claim" | "$FINDING_KEY" -)" || fail "cannot key a claim in $report"
	[[ -n "$key" ]] || continue
	grep -Fxq -- "$key" "$claimed_file" || continue
	! grep -Fxq -- "$key" <<<"$excluded" || continue
	[[ "$claim_keys" == *$'\n'"$key"$'\n'* ]] || claim_keys+="$key"$'\n'
	[[ "$reported" != *$'\n'"$key"$'\n'* ]] || continue

	# root-cause-key.sh judges label and mechanism; text never reaches it.
	cause="$(jq -c '.root_cause
		| select(type == "object" and (.text | type == "string" and (explode | any(. == 0) | not)))' \
		<<<"$claim")" || fail "cannot read a claim in $report"
	[[ -n "$cause" ]] || continue
	key_rc=0
	cause_key="$(printf '%s\n' "$cause" | "$ROOT_CAUSE_KEY")" || key_rc=$?
	case "$key_rc" in
	0) ;;
	1) continue ;;
	*) fail "cannot derive a root_cause_key" ;;
	esac
	row="$(jq -c --arg finding_key "$key" --arg root_cause_key "$cause_key" --argjson round "$round" '{
		v: 1, finding_key: $finding_key, file: (.file // ""), root_cause_key: $root_cause_key,
		label: .root_cause.label, mechanism: .root_cause.mechanism, text: .root_cause.text,
		round: $round
	}' <<<"$claim")" || fail "cannot build a row"
	rows+="$row"$'\n'
	reported+="$key"$'\n'
done <<<"$claims"

unreported=0
while IFS= read -r key; do
	[[ -n "$key" && "$reported" != *$'\n'"$key"$'\n'* ]] || continue
	unreported=$((unreported + 1))
done <<<"$claim_keys"

gauntlet_guarded_atomic_write "$target" "$tmp" write-root-causes once "$rows" ||
	fail "cannot create $target"

if [[ "$unreported" -gt 0 ]]; then
	printf 'write-root-causes: warning: %s verified substantive claim(s) without a usable root_cause\n' "$unreported" >&2
fi
printf '%s\n' "$unreported"
