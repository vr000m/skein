#!/usr/bin/env bash
# check-ci-coverage.sh — prove the CI group map (scripts/lib/ci-groups.sh) and
# the hand-written `ci:` recipe in the justfile cover the same leaf recipes,
# in both directions:
#   - every leaf recipe reachable from `ci:` sits in exactly one group (a group
#     may list an aggregate or its leaves, never both);
#   - every recipe a regular group lists is reachable from `ci:`;
#   - a recipe reachable from `ci:` that has dependencies and a non-empty body
#     is listed by a group itself (the legs run only shards and never its body);
#   - nothing reachable from `ci:` has a required parameter, an argument-carrying
#     dependency or `confirm` (conduct's repo_probes.py rejects those);
#   - an `extra` group (CI-only) lists existing recipes that `ci:` does not reach.
# Reachability comes from scripts/lib/ci-reachable.sh, the one implementation.
# Exit: 0 covered, 1 a coverage failure (each named on stderr), 2 tool failure.
# shellcheck disable=SC2016,SC1091  # jq program text; sourced libs are inputs of lint-scripts
set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/ci-groups.sh
. "$ROOT/scripts/lib/ci-groups.sh"
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT/scripts/lib/ci-reachable.sh"

model="$(ci_model)" || exit 2

groups="$(
	for leg in $(ci_legs); do
		extra=0
		if ci_group_extra "$leg"; then extra=1; fi
		printf '%s\t%s\t%s\n' "$leg" "$extra" "$(ci_group_recipes "$leg" | tr '\n' ' ')"
	done | jq -nRc '[inputs | split("\t") | {name: .[0], extra: (.[1] == "1"), recipes: (.[2] | split(" ") | map(select(length > 0)))}]'
)"

errors="$(
	jq -nr --argjson m "$model" --argjson g "$groups" "$_CI_REACH_JQ_DEFS"'
	def listed($extra): [$g[] | select(.extra == $extra) | .name as $gn | .recipes[] | {g: $gn, r: .}];
	if $m.ci == null then "justfile has no ci recipe" else
	  reach($m; "ci") as $reach
	  | def reachable($n): any($reach[]; . == $n);
	  listed(false) as $listed
	  | [$listed[] | select($m[.r] != null) | . + {c: reach($m; .r)}] as $closures
	  | (
	    ($g[] | select((.recipes | length) == 0) | "group \(.name) lists no recipe"),
	    ($listed[] | select($m[.r] == null) | "group \(.g) lists unknown recipe \(.r)"),
	    ($listed[] | select(.r == "ci") | "group \(.g) lists ci itself"),
	    ($listed[] | select($m[.r] != null and .r != "ci" and (reachable(.r) | not))
	      | "group \(.g) lists \(.r), which is not reachable from ci"),
	    (listed(true)[] | select($m[.r] == null) | "extra group \(.g) lists unknown recipe \(.r)"),
	    (listed(true)[] | select($m[.r] != null and reachable(.r))
	      | "extra group \(.g) lists \(.r), which ci reaches (an extra group is CI-only)"),
	    (if ($m.ci.code | length) > 0 then "ci has dependencies and a non-empty body" else empty end),
	    ($reach[] | select(. != "ci") | . as $n
	      | $m[$n] as $v
	      | [$closures[] | select(any(.c[]; . == $n))] as $cov
	      | ([$listed[] | select(.r == $n)] | length > 0) as $self
	      | if $self or ($v.edges | length) == 0 then
	          (if ($cov | length) == 0 then "\($n) is reachable from ci but in no group"
	           elif ($cov | length) > 1 then
	             "\($n) is covered more than once: " + ([$cov[] | "group \(.g) via \(.r)"] | join(", "))
	           else empty end)
	        elif ($cov | length) == 0 and ($v.code | length) > 0 then
	          "\($n) has dependencies and a non-empty body that no group lists"
	        else empty end)
	  )
	end'
)" || exit 2

unsupported="$(ci_unsupported_reachable)" || exit 2
if [ -n "$unsupported" ]; then
	errors="${errors}${errors:+
}$(printf '%s\n' "$unsupported" | sed 's/^/not runnable by a bare `just ci`: /')"
fi

if [ -n "$errors" ]; then
	printf '%s\n' "$errors" | sed 's/^/check-ci-coverage: /' >&2
	exit 1
fi
echo "check-ci-coverage passed"
