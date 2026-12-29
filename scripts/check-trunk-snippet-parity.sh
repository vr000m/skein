#!/usr/bin/env bash
# check-trunk-snippet-parity.sh
#
# Verify that each form of the trunk-resolution snippet is byte-identical in
# every skill file that copies it. There are three forms on purpose:
#
#   branch name   update-docs and deep-review. Five lines from
#                 `BASE=$(git symbolic-ref refs/remotes/origin/HEAD` to the
#                 closing `fi` of the main/master fallback. They need the
#                 branch's name to compare with the current branch.
#   trunk commit  review-plan. The block from `merge_base=""` to the `done` of
#                 its loop over the trunk refs. It needs only a commit, so it
#                 never puts a branch name in a shell word.
#   checklist     deep-review's dispatch recipe. The same loop from
#                 `checklist_base=""` to its `done`, against the reviewed head
#                 instead of HEAD.
#
# Add more skills to the lists below as a form spreads.
#
# Usage: check-trunk-snippet-parity.sh [repo root]
#
# Exits 0 on parity, 1 on drift. Output is silent on parity, lists the
# offending skills + a unified diff against the canonical (first) copy
# on drift.

set -euo pipefail

SCRIPTS="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${1:-$(git rev-parse --show-toplevel)}"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$SCRIPTS/assemble-skill.py" --view "$REPO_ROOT")"
drift=0

# shellcheck disable=SC2329  # compare calls it by name
branch_name_form() {
	awk '/BASE=\$\(git symbolic-ref refs\/remotes\/origin\/HEAD/ {found=1; n=0}
         found {print; n++; if (n==5) exit}' "$1"
}

# Prints nothing when the loop never closes, so a cut-off copy is "not found".
# shellcheck disable=SC2329  # the forms below call it
trunk_loop_from() {
	awk -v first="$1" '$0 == first {found=1; block=""}
         found {block = block $0 "\n"}
         found && /^done$/ {printf "%s", block; exit}' "$2"
}

# shellcheck disable=SC2329  # compare calls it by name
trunk_commit_form() {
	trunk_loop_from 'merge_base=""' "$1"
}

# shellcheck disable=SC2329  # compare calls it by name
checklist_form() {
	trunk_loop_from 'checklist_base=""' "$1"
}

compare() {
	local extract="$1" skill mirror path snippet canonical="" canonical_path=""
	shift
	for mirror in skein skein-codex; do
		for skill in "$@"; do
			path="$SKILL_VIEW/plugins/$mirror/skills/$skill/SKILL.md"
			if [[ ! -f "$path" ]]; then
				echo "missing: $path" >&2
				drift=1
				continue
			fi
			snippet="$("$extract" "$path")"
			if [[ -z "$snippet" ]]; then
				echo "snippet not found in $path" >&2
				drift=1
			elif [[ -z "$canonical" ]]; then
				canonical="$snippet"
				canonical_path="$path"
			elif [[ "$snippet" != "$canonical" ]]; then
				echo "drift: $path differs from $canonical_path" >&2
				diff <(echo "$canonical") <(echo "$snippet") || true
				drift=1
			fi
		done
	done
}

compare branch_name_form update-docs deep-review
compare trunk_commit_form review-plan
compare checklist_form deep-review

exit "$drift"
