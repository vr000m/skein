#!/usr/bin/env bash
# ci-reachable.sh — the one implementation of "which recipes does `just ci`
# run". Built on `just --dump --dump-format json` and jq (the way conduct's
# repo_probes.py reads parameters, attributes and dependencies). Each recipe
# body is read as shell: just's `@`/`-` line prefixes go, then a tokenizer
# splits it into simple commands of words (quotes removed, `#` comments
# dropped, `;`, `&`, `|`, newlines and parentheses ending a command, `$(...)`,
# backticks and `<(...)` read as nested commands, redirection targets dropped).
# A word holding a substitution or a `{{...}}` interpolation never equals a
# literal. Leading `VAR=value` words and `if`/`!`/`then`/`do`/`exec`/`env`-style
# keywords are skipped to reach the command word. Edges are the declared
# dependencies plus `just NAME` commands; a test path is registered only as a
# word of a command that runs something (not `echo`, `printf`, `:`, `true`,
# `false`, `test` or `[`). Text inside quotes or comments, and a command that
# only runs when another fails (`a || just b`), is therefore never a call or a
# registration; a call the tokenizer misses leaves the callee
# unreachable, which the coverage check reports instead of passing.
#
# Source it for the functions, or run it:
#   bash scripts/lib/ci-reachable.sh reachable | registered PATH | deps NAME | unsupported | model
#
# CI_JUSTFILE overrides the justfile (default: the repo root's); the tests
# point it at scratch justfiles. Exit codes of the predicate and the CLI: 0 yes,
# 1 no, 2 usage or `just`/`jq` failure. bash 3.2 and jq 1.7.1 compatible.

# shellcheck disable=SC2016  # jq programs in single quotes: $ is jq syntax, not a shell expansion

_CI_REACH_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Shell reading of a recipe body. Frames (k): top, cs (`$(` or `<(`), bt
# (backtick); each holds its quote state (q), the word being built (w), the
# command's words (ws), a pending backslash (esc), a pending redirection target
# (rd), the plain-parenthesis depth (dp) and whether the last character was an
# unquoted `$` (dl). shell_commands turns a script text into its simple
# commands; _cmd_head drops leading assignments and keywords. The alternative of
# a `||` (and what follows `false &&`) runs only when the left side fails, so it
# is dropped, through the end of a `{ }` or `( )` list it opens and across a
# pipeline it starts, `|` or bash 4's pipe-ampersand (bd: brace depth, pc:
# previous operator character, last: the previous command, drop: the depths to
# return to). A nested frame opened inside a dropped command inherits the drop
# (inh), since bash never expands it. Accepted residuals,
# all credited: other conditional reachability (`if false`, a branch of `case`);
# any never-running left side but a literal `false` (`! true && x`); a `( )`
# group closed directly before a pipe (`a || (b) | just c`).
_CI_SHELL_JQ='
def _fr($k): {k: $k, q: null, w: null, ws: [], esc: false, rd: false, dp: 0, dl: false,
             bd: 0, pc: null, last: null, drop: null, inh: false};
def _fw:
  if .f[-1].w == null then .
  elif .f[-1].rd then .f[-1].w = null | .f[-1].rd = false
  else .f[-1].ws += [.f[-1].w] | .f[-1].w = null end;
def _lead($s): . as $a | ([range(0; length) | select($a[.] != $s)][0] // length);
def _undrop:
  if .f[-1].drop != null and (.f[-1].drop.first | not)
     and .f[-1].bd <= .f[-1].drop.b and .f[-1].dp <= .f[-1].drop.p
  then .f[-1].drop = null else . end;
def _fc($pipe):
  _fw | .f[-1].rd = false
  | if (.f[-1].ws | length) > 0 then
      .f[-1].ws as $ws
      | .f[-1].bd = ([.f[-1].bd + ($ws | _lead("{")) - (if $ws[0] == "}" then 1 else 0 end), 0] | max)
      | .f[-1].ws = []
      | .f[-1].last = $ws
      | if .f[-1].drop != null then (if $pipe then . else .f[-1].drop.first = false | _undrop end)
        elif .f[-1].inh then .
        else .out += [$ws] end
    else . end;
def _fc: _fc(false);
def _dropnext: if .f[-1].drop == null then .f[-1].drop = {b: .f[-1].bd, p: .f[-1].dp, first: true} else . end;
def _app($c): .f[-1].w = ((.f[-1].w // "") + $c);
def _open($k; $dollar):
  (.f[-1].drop != null or .f[-1].inh) as $inh
  | .f[-1].w = ((.f[-1].w // "") | if $dollar then .[:-1] else . end) + "\u0001"
  | .f += [_fr($k) | .inh = $inh];
def _close: _fc | .f = .f[:-1];
def _step($c):
  .f[-1].dl as $dl
  | .f[-1].pc as $pc
  | .f[-1].dl = false
  | .f[-1].pc = null
  | if .cm then (if $c == "\n" then .cm = false | _fc else . end)
    elif .f[-1].esc then .f[-1].esc = false | (if $c == "\n" then . else _app($c) end)
    elif .f[-1].q == "s" then (if $c == "\u0027" then .f[-1].q = null else _app($c) end)
    elif .f[-1].q == "d" then
      if $c == "\"" then .f[-1].q = null
      elif $c == "\\" then .f[-1].esc = true
      elif $c == "(" and $dl then _open("cs"; true)
      elif $c == "`" then _open("bt"; false)
      else _app($c) | .f[-1].dl = ($c == "$") end
    elif $c == "\n" then _fc
    elif $c == " " or $c == "\t" then _fw
    elif $c == "#" and .f[-1].w == null then .cm = true
    elif $c == "\u0027" then .f[-1].q = "s" | .f[-1].w = (.f[-1].w // "")
    elif $c == "\"" then .f[-1].q = "d" | .f[-1].w = (.f[-1].w // "")
    elif $c == "\\" then .f[-1].esc = true
    elif $c == "(" and $dl then _open("cs"; true)
    elif $c == "(" and .f[-1].rd and .f[-1].w == null then _open("cs"; false)
    elif $c == "(" then _fc | .f[-1].dp += 1
    elif $c == ")" then
      if .f[-1].k == "cs" and .f[-1].dp == 0 then _close
      else _fc | .f[-1].dp = ([.f[-1].dp - 1, 0] | max) | _undrop end
    elif $c == "`" then (if .f[-1].k == "bt" then _close else _open("bt"; false) end)
    elif $c == "&" and .f[-1].rd and .f[-1].w == null then .
    elif $c == "|" and $pc == "|" then _fc | _dropnext
    elif $c == "&" and $pc == "&" then _fc | (if .f[-1].last == ["false"] then _dropnext else . end)
    elif $c == "|" then _fc(true) | .f[-1].pc = $c
    elif $c == ";" or $c == "&" then _fc | .f[-1].pc = $c
    elif $c == "<" or $c == ">" then _fw | .f[-1].rd = true
    else _app($c) | .f[-1].dl = ($c == "$") end;
# Input: a script text. Output: its simple commands, each an array of words.
def shell_commands:
  reduce (explode[] | [.] | implode) as $c ({f: [_fr("top")], out: [], cm: false}; _step($c))
  | until((.f | length) == 1; _close)
  | _fc
  | .out;
def _cmd_head:
  until(length == 0
        or ((.[0] | test("^[A-Za-z_][A-Za-z0-9_]*=")
             or (. as $w | ["if", "then", "else", "elif", "do", "while", "until", "time",
                            "exec", "command", "env", "nohup", "!", "{", "}"] | any(.[]; . == $w)))
            | not);
        .[1:]);
def _ci_runs: (.[0] as $h | ["echo", "printf", ":", "true", "false", "test", "["] | any(.[]; . == $h)) | not;
# Input: body lines. Output: the same lines minus here-document bodies (each
# `<<WORD` or `<<-WORD`, WORD bare, escaped or quoted, on a line, in order,
# through its closing line; leading tabs dropped for `<<-`). A `<<` that is not one (in
# quotes, an arithmetic shift) still opens one here: that drops lines, so a
# call can only go missing (reported), never appear.
def _strip_heredocs:
  reduce .[] as $l ({out: [], pend: []};
    if (.pend | length) > 0 then
      (if .pend[0].tabs then ($l | sub("^\t+"; "")) else $l end) as $t
      | if $t == .pend[0].d then .pend |= .[1:] else . end
    else
      .out += [$l]
      | .pend = [$l | match("(?<!<)<<(-?)[ \t]*(?:\u0027([^\u0027]+)\u0027|\"([^\"]+)\"|\\\\?([A-Za-z0-9_.-]+))"; "g")
                 | {tabs: (.captures[0].string == "-"),
                    d: ([.captures[1:][] | .string | select(. != null)][0])}]
    end)
  | .out;
'

# One object per recipe: declared deps (in order), `just NAME` commands to
# known recipes, the non-blank non-comment body lines, the body's commands
# (cmds, each from its command word on), and three properties (required
# parameter, dependency with arguments, confirm). The rule built on them
# (ci_unsupported_reachable) is deliberately stricter than conduct's
# repo_probes.justfile_has_recipe, which checks parameters on the root recipe
# only and accepts argument-carrying dependencies: a group runs each recipe as
# a bare `just NAME`, so every reachable recipe must run without arguments.
# test-ci-groups.sh runs both on scratch justfiles to pin that relation.
_CI_MODEL_JQ="$_CI_SHELL_JQ"'
.recipes as $r
| $r
| with_entries(
    .value as $v
    | ([$v.body[] | map(select(type == "string")) | join("")]
       | map(select(test("^[ \\t]*($|#)") | not))) as $code
    | ([$v.body[] | map(if type == "string" then . else "\u0001" end) | join("")]
       | _strip_heredocs
       | map(sub("^[ \\t]*[@-]*"; ""))
       | join("\n") + "\n"
       | shell_commands
       | map(_cmd_head | select(length > 0))) as $cmds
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
	printf '%s\n' "$out" | jq -c "$_CI_MODEL_JQ" || return 2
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
	printf '%s\n' "$model" | jq -r --arg n "$1" '.[$n].deps[]?' || return 2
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
		  (if $v.confirm then "\($n): confirm attribute" else empty end)' || return 2
}

# ci_recipe_registered <repo-relative test path>: 0 when the path is a whole
# word (after quote removal) of a command that runs something (see the header)
# in a recipe reachable from `ci:`; 1 when not; 2 on a usage error.
ci_recipe_registered() {
	local model verdict
	case "${1:-}" in
	'' | *[[:space:]]*)
		echo "ci_recipe_registered: usage: ci_recipe_registered <repo-relative path>" >&2
		return 2
		;;
	esac
	model="$(ci_model)" || return 2
	verdict="$(printf '%s\n' "$model" | jq -r --arg p "$1" "$_CI_SHELL_JQ$_CI_REACH_JQ_DEFS"'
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
