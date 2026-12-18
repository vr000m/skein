#!/usr/bin/env bash
# ci-select.sh --base <ref> [--head <ref>] — print the CI groups a change set
# selects, one per line on stdout; every reason goes to stderr only.
#
# Selection is a pure function of the changed paths. Rules, applied per path
# and unioned: `site/**` selects the group that owns `site-tests`; any other
# path selects every group (the first version is deliberately conservative).
# Groups the map marks always_on are in every result. Anything this script
# cannot place (a missing ref, an all-zero base, a diff error) selects every
# group. Needs only git and bash: the `plan` job has neither just nor uv.
# bash 3.2 compatible.

set -u
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_here/lib/ci-groups.sh"

usage() {
	echo "usage: ci-select.sh --base <ref> [--head <ref>]" >&2
	exit 2
}

base=""
head=""
while [ "$#" -gt 0 ]; do
	case "$1" in
	--base)
		[ "$#" -ge 2 ] || usage
		base="$2"
		shift 2
		;;
	--head)
		[ "$#" -ge 2 ] || usage
		head="$2"
		shift 2
		;;
	*) usage ;;
	esac
done
[ -n "$base" ] || usage

emit() {
	local leg
	for leg in $(ci_legs); do
		if [ "$1" = all ] || ci_group_always_on "$leg"; then
			printf '%s\n' "$leg"
		else
			case " $2 " in *" $leg "*) printf '%s\n' "$leg" ;; esac
		fi
	done
}

select_all() {
	echo "ci-select: selecting every group: $1" >&2
	emit all ""
	exit 0
}

# quote TEXT: TEXT with each control character (newline and CR included) as
# `?`, so a path or ref echoed into the Actions log cannot start a line of its
# own, and with `::` as `:?`, `##[` as `#?[` and `%` as `?`: the runner also
# finds a workflow command (`::error::`, legacy `##[...]`) inside a line, and
# `%0A`/`%0D`/`%25` are its escapes for command data.
quote() {
	printf '%s' "$1" | tr '\001-\037\177%' '?' | LC_ALL=C sed -e 's/::/:?/g' -e 's/##\[/#?[/g'
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/ci-select.XXXXXX")" || select_all "cannot create a scratch directory"
trap 'rm -rf "$tmp"' EXIT

git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1 || select_all "base ref '$(quote "$base")' does not resolve"

# Copy detection against every file, changed or not: a copy of an unchanged
# docs/ file into site/ is otherwise a plain site/ addition, and its source
# path never reaches the rules below. --no-relative: with diff.relative set, a
# run from a subdirectory would list only that subdirectory's changes.
diff_opts="--no-relative --name-status -z -M -C --find-copies-harder"
if [ -n "$head" ]; then
	git rev-parse --verify -q "$head^{commit}" >/dev/null 2>&1 || select_all "head ref '$(quote "$head")' does not resolve"
	# shellcheck disable=SC2086  # diff_opts is a fixed word list
	git diff $diff_opts "$base" "$head" >"$tmp/status" 2>/dev/null || select_all "git diff $(quote "$base") $(quote "$head") failed"
else
	mb="$(git merge-base "$base" HEAD 2>/dev/null)" || select_all "no merge-base between '$(quote "$base")' and HEAD"
	# shellcheck disable=SC2086  # diff_opts is a fixed word list
	git diff $diff_opts "$mb" >"$tmp/status" 2>/dev/null || select_all "git diff against the working tree failed"
	git ls-files --full-name --others --exclude-standard -z -- ':/' >"$tmp/untracked" 2>/dev/null || select_all "git ls-files failed"
fi

site_group="$(ci_group_owning site-tests)" || select_all "no group owns site-tests"

picked=""
count=0
classify() {
	count=$((count + 1))
	case "$1" in
	site/*) picked="$picked $site_group" ;;
	*) select_all "'$(quote "$1")' is not a site/ path" ;;
	esac
}

# Paths are classified straight from git's own output files, with no copy in
# between whose write could fail and leave a truncated, narrower list.
# name-status -z records: STATUS NUL PATH NUL, or STATUS NUL OLD NUL NEW NUL
# for renames and copies. Every path counts.
while IFS= read -r -d '' status; do
	IFS= read -r -d '' first || select_all "malformed git diff output"
	classify "$first"
	case "$status" in
	R* | C*)
		IFS= read -r -d '' second || select_all "malformed git diff output"
		classify "$second"
		;;
	esac
done <"$tmp/status"
if [ -f "$tmp/untracked" ]; then
	while IFS= read -r -d '' path; do
		classify "$path"
	done <"$tmp/untracked"
fi

if [ "$count" -eq 0 ]; then
	echo "ci-select: empty diff; selecting the always-on groups only" >&2
else
	echo "ci-select: only site/ paths changed" >&2
fi
emit some "$picked"
