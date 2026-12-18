#!/usr/bin/env bash
# ci-reachable.sh — the one implementation of "which recipes does `just ci`
# run". Built on `just --dump --dump-format json` and jq (the way conduct's
# repo_probes.py reads parameters, attributes and dependencies). Recipe bodies
# are parsed by the pinned shfmt (`shfmt --tojson`), not by hand: bash's grammar
# is too large to tokenize correctly, and every hand-written form missed the
# next one. just's own syntax is removed first: `@`/`-` line prefixes go and each
# `{{...}}` interpolation becomes a \x01 byte, which no literal word holds. All
# bodies go to shfmt as one script, each behind a `: __skein_recipe__ NAME`
# marker, so a model costs one parse; a body that does not parse, or that
# swallows the next marker, fails the model (exit 2) rather than reading empty.
#
# Edges are the declared dependencies plus `just NAME` commands; a test path is
# registered only as a word of a command that runs something (not `echo`,
# `printf`, `:`, `true`, `false`, `test` or `[`). A word is literal only when it
# is plain or quoted text (no expansion, no backslash, no interpolation).
# Commands are credited on the success path: the right side of `||` is never
# credited, the right side of `&&` is not when its left can never succeed
# (`false`, `! true`, `! :`), both sides of a pipe (`|`, or bash 4's pipe with
# stderr) are. A dropped command drops what it nests (`$(...)`, backticks,
# `<(...)`); here-document bodies are text. `if`/`elif`/`else`, `case`, loop and function bodies are all credited,
# whichever branch runs, so the model may still credit a never-run branch there
# (`if false; then just x; fi`); everywhere else it errs only by missing a call,
# which leaves the callee unreachable and the coverage check reports it. A
# shebang or `[script(...)]` recipe whose interpreter is not a shell has no
# commands (the dump does not show `script-interpreter`, so a bare `[script]` is
# read as shell).
#
# Source it for the functions, or run it:
#   bash scripts/lib/ci-reachable.sh reachable | registered PATH | deps NAME | unsupported | model
#
# CI_JUSTFILE overrides the justfile (default: the repo root's); the tests
# point it at scratch justfiles. Exit codes of the predicate and the CLI: 0 yes,
# 1 no, 2 usage or `just`/`jq`/`shfmt` failure. bash 3.2 and jq 1.7.1 compatible.

# shellcheck disable=SC2016  # jq programs in single quotes: $ is jq syntax, not a shell expansion

_CI_REACH_ROOT="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
_CI_REACH_SHFMT="${_CI_REACH_SHFMT:-}"
_ci_reach_shfmt_checked=""
_CI_REACH_MARK="__skein_recipe__"

# Which recipes are shell, and the script handed to shfmt.
_CI_SCRIPT_JQ='
def _shell($argv):
  ($argv // []) as $a
  | (if ($a[0] // "" | sub(".*/"; "")) == "env" then [$a[1:][] | select(startswith("-") | not)][0] else $a[0] end)
  | (. // "sh" | sub(".*/"; "")) as $b
  | ["sh", "bash", "dash", "ksh", "zsh"] | any(.[]; . == $b);
def _is_shell($set):
  if any(.attributes[]; type == "object" and has("script")) then
    ([.attributes[] | select(type == "object" and has("script")) | .script][0]
     | if . == null then true else _shell([.command] + .arguments) end)
  elif .shebang then
    _shell(.body[0] | map(select(type == "string")) | join("") | sub("^#![ \t]*"; "") | [splits("[ \t]+")])
  else _shell(if $set.shell == null then null else [$set.shell.command] end) end;
'
_CI_BODIES_JQ="$_CI_SCRIPT_JQ"'
.settings as $set
| .recipes | to_entries[]
| ": '"$_CI_REACH_MARK"' \(.key)\n"
  + (if (.value | _is_shell($set)) then
       [.value.body[] | map(if type == "string" then . else "\u0001" end) | join("")
        | sub("^[ \\t]*[@-]*"; "")] | join("\n")
     else "" end)
  + "\n\n"
'

# Input: [dump, shfmt syntax tree]. Output: one object per recipe: declared
# deps (in order), `just NAME` commands to known recipes, the non-blank
# non-comment body lines (code), the credited commands (cmds, each from its
# command word on, a non-literal word as "\u0001"), and three properties
# (required parameter, dependency with arguments, confirm). The rule built on
# them (ci_unsupported_reachable) is deliberately stricter than conduct's
# repo_probes.justfile_has_recipe, which checks parameters on the root recipe
# only and accepts argument-carrying dependencies: a group runs each recipe as
# a bare `just NAME`, so every reachable recipe must run without arguments.
# test-ci-groups.sh runs both on scratch justfiles to pin that relation.
_CI_MODEL_JQ='
def _lit:
  [.Parts[]? | if .Type == "Lit" then .Value
               elif .Type == "SglQuoted" and (.Dollar | not) then .Value
               elif .Type == "DblQuoted" and (.Dollar | not) then
                 ([.Parts[]? | if .Type == "Lit" then .Value else null end]
                  | if any(.[]; . == null) then null else join("") end)
               else null end]
  | if any(.[]; . == null) then null else join("") end
  | if . != null and test("[\\\\\u0001]") then null else . end;
def _word: _lit // "\u0001";
# Stmt -> "ok" when it always succeeds, "fail" when it never does, else "any".
def _status:
  .Cmd as $c
  | (if $c == null then "any"
     elif $c.Type == "CallExpr" then
       (($c.Args // [])[0] | if . == null then null else _lit end) as $h
       | if $h == "false" then "fail" elif $h == "true" or $h == ":" then "ok" else "any" end
     elif $c.Type == "Block" or $c.Type == "Subshell" then
       (($c.Stmts // [])[-1] | if . == null then "any" else _status end)
     elif $c.Type == "BinaryCmd" then
       ($c.X | _status) as $x | ($c.Y | _status) as $y
       | if $c.Op == "&&" then
           (if $x == "fail" or $y == "fail" then "fail" elif $x == "ok" and $y == "ok" then "ok" else "any" end)
         elif $c.Op == "||" then
           (if $x == "ok" or $y == "ok" then "ok" elif $x == "fail" and $y == "fail" then "fail" else "any" end)
         else (if $x == "ok" and $y == "ok" then "ok" elif $y == "fail" then "fail" else "any" end) end
     else "any" end) as $s
  | if .Background then "ok"
    elif .Negated then ({"ok": "fail", "fail": "ok"}[$s] // "any")
    else $s end;
def _cmd_head:
  until(length == 0
        or ((.[0] | test("^[A-Za-z_][A-Za-z0-9_]*=")
             or (. as $w | ["exec", "command", "env", "nohup", "time"] | any(.[]; . == $w)))
            | not);
        .[1:]);
# Stmt -> its credited commands, each an array of words.
def _cmds:
  def subs:
    if type == "object" then
      if .Type == "CmdSubst" or .Type == "ProcSubst" then .Stmts[]? | _cmds
      elif has("Offset") then empty
      else del(.Hdoc) | .[] | subs end
    elif type == "array" then .[] | subs
    else empty end;
  def sts: .[]? | _cmds;
  def ifc: (.Cond | sts), (.Then | sts), (.Else | if . == null then empty else ifc end);
  (.Redirs | subs),
  (.Cmd as $c
   | if $c == null then empty
     elif $c.Type == "CallExpr" then
       ($c.Assigns | subs), ($c.Args | subs),
       ([$c.Args[]? | _word] | _cmd_head | select(length > 0))
     elif $c.Type == "BinaryCmd" then
       ($c.X | _cmds),
       (if $c.Op == "||" or ($c.Op == "&&" and ($c.X | _status) == "fail") then empty
        else $c.Y | _cmds end)
     elif $c.Type == "Block" or $c.Type == "Subshell" then $c.Stmts | sts
     elif $c.Type == "IfClause" then $c | ifc
     elif $c.Type == "WhileClause" then ($c.Cond | sts), ($c.Do | sts)
     elif $c.Type == "ForClause" then ($c.Loop | subs), ($c.Do | sts)
     elif $c.Type == "CaseClause" then ($c.Word | subs), ($c.Items[]? | (.Patterns | subs), (.Stmts | sts))
     elif $c.Type == "FuncDecl" then $c.Body | _cmds
     elif $c.Type == "TimeClause" or $c.Type == "CoprocClause" then $c.Stmt | if . == null then empty else _cmds end
     else $c | subs end);
.[0].recipes as $r
| (reduce (.[1].Stmts // [])[] as $s ({cur: null, order: [], by: {}};
     ([$s.Cmd.Args[]? | _lit]) as $w
     | if $s.Cmd.Type == "CallExpr" and ($w | length) == 3 and $w[0] == ":" and $w[1] == "'"$_CI_REACH_MARK"'"
          and ($s.Redirs == null) and ($s.Negated | not) and ($s.Background | not) then
         .cur = $w[2] | .order += [$w[2]] | .by[$w[2]] = []
       elif .cur == null then error("ci-reachable: script text before the first recipe marker")
       else .by[.cur] += [$s] end)) as $p
| ($r | keys_unsorted) as $k
| if $p.order != $k then
    ([range(0; $k | length) | select($p.order[.] != $k[.])][0]) as $i
    | error("ci-reachable: the body of recipe \(if $i > 0 then $k[$i - 1] else "?" end) runs on into the marker of recipe \($k[$i]) (an unclosed quote or construct)")
  else . end
| $r
| with_entries(
    .value as $v
    | ([$v.body[] | map(select(type == "string")) | join("")]
       | map(select(test("^[ \\t]*($|#)") | not))) as $code
    | [$p.by[.key][] | _cmds] as $cmds
    | {key: .key, value: {
        deps: [$v.dependencies[] | .recipe],
        arg_deps: [$v.dependencies[] | select((.arguments | length) > 0) | .recipe],
        calls: ([$cmds[] | select(.[0] == "just" and length > 1) | .[1]]
                | map(select($r[.] != null)) | unique),
        code: $code,
        cmds: $cmds,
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
def _ci_runs: (.[0] as $h | ["echo", "printf", ":", "true", "false", "test", "["] | any(.[]; . == $h)) | not;
'

ci_justfile() {
	printf '%s\n' "${CI_JUSTFILE:-$_CI_REACH_ROOT/justfile}"
}

# Sets _CI_REACH_SHFMT to the pinned shfmt binary. Resolving it through `uv
# tool run` costs about 0.2 s, and models are computed in subshells and child
# scripts that cannot hand a cache back, so it runs once when this file is
# sourced and the result is exported with its pin; a child reuses it only
# while ci-tools.env still names that pin.
_ci_reach_shfmt() {
	local p pin
	[ -n "$_CI_REACH_SHFMT" ] && [ "$_CI_REACH_SHFMT" = "${_ci_reach_shfmt_checked:-}" ] && return 0
	pin="$(
		# Not followed: ci-tools.sh is linted alone, and following it into this
		# subshell flags its variables as subshell-lost in every sourcing script.
		# shellcheck source=/dev/null
		. "$_CI_REACH_ROOT/scripts/lib/ci-tools.sh" && printf '%s' "${SKEIN_CI_SHFMT_PY:-}"
	)" || pin=""
	if [ -n "$pin" ] && [ "${_CI_REACH_SHFMT_PIN:-}" = "$pin" ] &&
		[ "${_CI_REACH_SHFMT##*/}" = shfmt ] && [ -x "$_CI_REACH_SHFMT" ]; then
		_ci_reach_shfmt_checked="$_CI_REACH_SHFMT"
		return 0
	fi
	if [ -z "$pin" ] || ! p="$(
		# shellcheck source=/dev/null
		. "$_CI_REACH_ROOT/scripts/lib/ci-tools.sh" &&
			ci_pinned_tool shfmt-py "$pin" SKEIN_CI_SHFMT_PY \
				python -c 'import os, sys; print(os.path.join(os.path.dirname(sys.executable), "shfmt"))'
	)" || [ ! -x "$p" ]; then
		echo "ci-reachable: cannot run the pinned shfmt (SKEIN_CI_SHFMT_PY in ci-tools.env)" >&2
		return 2
	fi
	_CI_REACH_SHFMT="$p"
	_CI_REACH_SHFMT_PIN="$pin"
	_ci_reach_shfmt_checked="$p"
	export _CI_REACH_SHFMT _CI_REACH_SHFMT_PIN
}
_ci_reach_shfmt 2>/dev/null || true

# Prints the model JSON (see _CI_MODEL_JQ) on one line.
ci_model() {
	local jf dump script tree err line recipe
	_ci_reach_shfmt || return 2
	jf="$(ci_justfile)"
	if ! dump="$(just --justfile "$jf" --dump --dump-format json 2>&1)"; then
		echo "ci-reachable: just --dump failed for $jf: $dump" >&2
		return 2
	fi
	script="$(printf '%s\n' "$dump" | jq -j "$_CI_BODIES_JQ")" || return 2
	if ! tree="$(printf '%s\n' "$script" | "$_CI_REACH_SHFMT" --tojson -ln bash 2>&1)"; then
		err="$tree"
		line="$(printf '%s\n' "$err" | sed -n 's/^\(<standard input>:\)\{0,1\}\([0-9][0-9]*\):[0-9].*/\2/p' | sed -n 1p)"
		recipe="$(printf '%s\n' "$script" | sed -n "1,${line:-1}p" | sed -n "s/^: $_CI_REACH_MARK //p" | tail -n 1)"
		echo "ci-reachable: shfmt cannot parse the body of recipe ${recipe:-?} in $jf: $err" >&2
		return 2
	fi
	printf '%s\n%s\n' "$dump" "$tree" | jq -s -c "$_CI_MODEL_JQ" || return 2
}

# Recipes reachable from `ci:` (itself included), one per line.
ci_reachable_from_ci() {
	local model
	_ci_reach_shfmt || return 2
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r "$_CI_REACH_JQ_DEFS"'
		if .ci == null then error("justfile has no `ci` recipe") else reach(.; "ci")[] end' || return 2
}

# Declared direct dependencies of one recipe, one per line, in order.
ci_direct_deps() {
	local model
	[ -n "${1:-}" ] || return 2
	_ci_reach_shfmt || return 2
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r --arg n "$1" '.[$n].deps[]?' || return 2
}

# One "recipe: reason" line per recipe reachable from `ci:` that has a
# required parameter, a dependency carrying arguments, or `confirm` (a
# superset of what conduct's probe rejects; see _CI_MODEL_JQ).
ci_unsupported_reachable() {
	local model
	_ci_reach_shfmt || return 2
	model="$(ci_model)" || return 2
	printf '%s\n' "$model" | jq -r "$_CI_REACH_JQ_DEFS"'
		. as $m
		| reach($m; "ci")[] as $n
		| $m[$n] as $v
		| (if ($v.required | length) > 0 then "\($n): required parameter \($v.required | join(", "))" else empty end),
		  (if ($v.arg_deps | length) > 0 then "\($n): dependency with arguments on \($v.arg_deps | join(", "))" else empty end),
		  (if $v.confirm then "\($n): confirm attribute" else empty end)' || return 2
}

# ci_recipe_registered <repo-relative test path>: 0 when the path is a whole
# literal word of a credited command that runs something (see the header) in a
# recipe reachable from `ci:`; 1 when not; 2 on a usage error.
ci_recipe_registered() {
	local model verdict
	case "${1:-}" in
	'' | *[[:space:]]*)
		echo "ci_recipe_registered: usage: ci_recipe_registered <repo-relative path>" >&2
		return 2
		;;
	esac
	_ci_reach_shfmt || return 2
	model="$(ci_model)" || return 2
	verdict="$(printf '%s\n' "$model" | jq -r --arg p "$1" "$_CI_REACH_JQ_DEFS"'
		. as $m
		| if $m.ci == null then "nociproot" else
		  ([reach($m; "ci")[] | $m[.].cmds[] | select(_ci_runs) | any(.[]; . == $p)] | any)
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
