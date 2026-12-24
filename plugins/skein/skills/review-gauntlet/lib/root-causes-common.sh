#!/usr/bin/env bash
# root-causes-common.sh — the one reader of round-N/root-causes.jsonl, so that
# every consumer skips the same files and rows.
#
# Lives in review-gauntlet's lib/ dir in BOTH plugin mirrors, byte-identical.
# Source this file; it has no top-level side effects beyond sourcing
# state-path-guard.sh. Never uses `exit`.
#
# Provides:
#   root_causes_read_round <run-dir> <round>
#     Prints the round's usable rows as JSON Lines, with `round` set to
#     <round>. A missing file prints nothing. A file that is a symlink, is not
#     a regular file or cannot be read is warned about and not read. Blank
#     lines are skipped; malformed rows are warned about and skipped.
#     Returns 1 only when the read itself fails.

# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "${BASH_SOURCE[0]%/*}/state-path-guard.sh"

root_causes_read_round() {
	local file="$1/round-$2/root-causes.jsonl" out skipped
	[[ -e "$file" || -L "$file" ]] || return 0
	if ! gauntlet_assert_no_symlink "$file" root-causes || [[ ! -f "$file" || ! -r "$file" ]]; then
		printf 'root-causes: warning: not reading unusable %s\n' "$file" >&2
		return 0
	fi
	out="$(jq -cRs --argjson round "$2" '
		def text: type == "string";
		def labels: ["validation-gap", "contract-mismatch", "state-machine", "encoding",
			"ordering", "path-safety", "parity-drift", "error-handling", "spec-prose",
			"test-gap", "other"];
		[split("\n")[] | select(test("^[ \t\r]*$") | not) | (try fromjson catch null)] as $all
		| [$all[]
			| select(type == "object"
				and (.finding_key | text and test("\\A[0-9a-f]{40}\\z"))
				and (.file | text)
				and (.root_cause_key | text and test("\\A[0-9a-f]{64}\\z"))
				and (.label as $label | labels | index([$label]) != null)
				and (.text | text and (explode | all(. != 0)))
				and (.mechanism | text and utf8bytelength <= 120
					and (explode | all(. != 0)) and test("[A-Za-z0-9]")))
			| .round = $round] as $good
		| (($all | length) - ($good | length)), $good[]
	' "$file")" || return 1
	skipped="${out%%$'\n'*}"
	if [[ "$skipped" != 0 ]]; then
		printf 'root-causes: warning: skipping %s malformed row(s) in %s\n' "$skipped" "$file" >&2
	fi
	[[ "$out" != *$'\n'* ]] || printf '%s\n' "${out#*$'\n'}"
}
