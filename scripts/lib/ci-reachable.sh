#!/usr/bin/env bash
# ci-reachable.sh — the one implementation of "which recipes does `just ci`
# run". Built on `just --dump --dump-format json` and jq (the way conduct's
# repo_probes.py reads parameters, attributes and dependencies). Edges are the
# declared dependencies plus `just NAME` calls in command position on
# non-comment body lines: at the line start (after just's `@`/`-` prefixes) or
# after `;`, `&`, `|`, `(`, a backtick or `{`, past any `if`/`!`/`then`/`do`/
# `exec`/`env`-style keyword or `VAR=value` prefix. Quoted text is dropped
# first (a double-quoted string only when it holds no `$(` or backtick), so an
# `echo "... just NAME"` is never an edge; a call the matcher misses leaves the
# callee unreachable, which the coverage check reports instead of passing.
#
# Source it for the functions, or run it:
#   bash scripts/lib/ci-reachable.sh reachable | registered PATH | deps NAME | unsupported | model
#
# CI_JUSTFILE overrides the justfile (default: the repo root's). Exit codes of
# the predicate and the CLI: 0 yes, 1 no, 2 usage or `just`/`jq` failure.
# bash 3.2 and jq 1.7.1 compatible.

# shellcheck disable=SC2016  # jq programs in single quotes: $ is jq syntax, not a shell expansion

_CI_REACH_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# One object per recipe: declared deps (in order), `just NAME` calls to known
# recipes, the non-blank non-comment body lines, and three properties
# (required parameter, dependency with arguments, confirm). The rule built on
# them (ci_unsupported_reachable) is deliberately stricter than conduct's
# repo_probes.justfile_has_recipe, which checks parameters on the root recipe
# only and accepts argument-carrying dependencies: a group runs each recipe as
# a bare `just NAME`, so every reachable recipe must run without arguments.
# test-ci-groups.sh runs both on scratch justfiles to pin that relation.
_CI_MODEL_JQ='
.recipes as $r
| $r
| with_entries(
    .value as $v
    | ([$v.body[] | map(select(type == "string")) | join("")]
       | map(select(test("^[ \\t]*($|#)") | not))) as $code
    | {key: .key, value: {
        deps: [$v.dependencies[] | .recipe],
        arg_deps: [$v.dependencies[] | select((.arguments | length) > 0) | .recipe],
        calls: ([$code[]
                 | gsub("\u0027[^\u0027]*\u0027"; "")
                 | gsub("\"(?:[^\"\\\\$`]|\\\\.|\\$(?!\\())*\""; "")
                 | scan("(?:^[ \\t]*[@-]*|[;&|(`{][ \\t]*)(?:(?:then|do|else|elif|if|while|until|time|exec|command|env|!)[ \\t]+|[A-Za-z_][A-Za-z0-9_]*=[^ \\t;&|]*[ \\t]+)*just[ \\t]+([A-Za-z0-9_-]+)")
                 | .[0]]
                | map(select($r[.] != null)) | unique),
        code: $code,
        required: [$v.parameters[]
                   | select((.default == null) and ((.kind != "star") or ((.min // 0) > 0)))
                   | .name],
        confirm: (([$v.attributes[] | (if type == "object" then keys[] else . end)]
                   | any(.[]; . == "confirm"))),
        shebang: $v.shebang
      }})
| map_values(.edges = ((.deps + .calls) | unique))
'

_CI_REACH_JQ_DEFS='
def reach($m; $start):
  {seen: [], todo: [$start]}
  | until(.todo | length == 0;
      .todo[0] as $n
      | .todo |= .[1:]
      | if (any(.seen[]; . == $n)) or ($m[$n] == null) then .
        else .seen += [$n] | .todo += $m[$n].edges end)
  | .seen;
'

ci_justfile() {
	printf '%s\n' "${CI_JUSTFILE:-$_CI_REACH_ROOT/justfile}"
}

# Prints the model JSON (see _CI_MODEL_JQ) on one line.
ci_model() {
	local jf out
	jf="$(ci_justfile)"
	if ! out="$(just --justfile "$jf" --dump --dump-format json 2>&1)"; then
		echo "ci-reachable: just --dump failed for $jf: $out" >&2
		return 2
	fi
	printf '%s\n' "$out" | jq -c "$_CI_MODEL_JQ"
}

# Recipes reachable from `ci:` (itself included), one per line.
ci_reachable_from_ci() {
	local model
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r "$_CI_REACH_JQ_DEFS"'
		if .ci == null then error("justfile has no `ci` recipe") else reach(.; "ci")[] end' || return 2
}

# Declared direct dependencies of one recipe, one per line, in order.
ci_direct_deps() {
	local model
	[ -n "${1:-}" ] || return 2
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r --arg n "$1" '.[$n].deps[]?'
}

# One "recipe: reason" line per recipe reachable from `ci:` that has a
# required parameter, a dependency carrying arguments, or `confirm` (a
# superset of what conduct's probe rejects; see _CI_MODEL_JQ).
ci_unsupported_reachable() {
	local model
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r "$_CI_REACH_JQ_DEFS"'
		. as $m
		| reach($m; "ci")[] as $n
		| $m[$n] as $v
		| (if ($v.required | length) > 0 then "\($n): required parameter \($v.required | join(", "))" else empty end),
		  (if ($v.arg_deps | length) > 0 then "\($n): dependency with arguments on \($v.arg_deps | join(", "))" else empty end),
		  (if $v.confirm then "\($n): confirm attribute" else empty end)'
}

# ci_recipe_registered <repo-relative test path>: 0 when the path is a whole
# token (delimited by whitespace or quotes) on a non-comment body line of a
# recipe reachable from `ci:`; 1 when not; 2 on a usage error.
ci_recipe_registered() {
	local model verdict
	case "${1:-}" in
	'' | *[[:space:]]*)
		echo "ci_recipe_registered: usage: ci_recipe_registered <repo-relative path>" >&2
		return 2
		;;
	esac
	model="$(ci_model)" || return 2
	verdict="$(printf '%s\n' "$model" | jq -r --arg p "$1" "$_CI_REACH_JQ_DEFS"'
		. as $m
		| if $m.ci == null then "nociproot" else
		  ([reach($m; "ci")[] | $m[.].code[]
		    | split("[ \\t\"\u0027]+"; null) | any(.[]; . == $p)] | any)
		  | if . then "yes" else "no" end end')" || return 2
	case "$verdict" in
	yes) return 0 ;;
	no) return 1 ;;
	*)
		echo "ci_recipe_registered: justfile has no ci recipe" >&2
		return 2
		;;
	esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	set -euo pipefail
	case "${1:-}" in
	reachable) ci_reachable_from_ci ;;
	registered)
		rc=0
		ci_recipe_registered "${2:-}" || rc=$?
		exit "$rc"
		;;
	deps) ci_direct_deps "${2:-}" ;;
	unsupported) ci_unsupported_reachable ;;
	model) ci_model ;;
	*)
		echo "usage: ci-reachable.sh reachable | registered PATH | deps NAME | unsupported | model" >&2
		exit 2
		;;
	esac
fi
