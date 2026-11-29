#!/usr/bin/env bash
# push-lib.sh — the one definition of a `git push` and of the fan-out option-2
# region, shared by the push parity tests. Sourced, not executed.
#   tests/parity/test-no-ungated-push.sh  owns every per-file count;
#   tests/parity/test-fanout-no-push.sh   owns fan-out position and wording.
# shellcheck disable=SC2034  # consumed by the sourcing scripts

_push_ws='[[:blank:]]+'
# An option value: an unquoted run or quoted strings that may hold blanks.
# Backticks end a value so a Markdown code span cannot carry one into prose.
_push_val="([^[:space:]\"'\`]|\"[^\"]*\"|'[^']*')+"
# Value-taking global options may take a separate value; any other option is a
# flag or carries its value after "=", so `git --no-pager stash push` is no push.
_push_opt="-[Cc]${_push_ws}${_push_val}|--(git-dir|work-tree|namespace|config-env)(=|${_push_ws})${_push_val}|--[A-Za-z][A-Za-z-]*(=${_push_val})?|-[A-Za-z]"
# The leading boundary keeps "digit push" and "legit push" out; "stash" is not an
# option, so `git stash push` does not match.
PUSH_RE="(^|[^A-Za-z0-9_-])git(${_push_ws}(${_push_opt}))*${_push_ws}push"

# Code spawns git through argv lists: `_git(["push", ...])`, `["git", "push"]`,
# `["git", "-C", root, "push"]`, `_git(["-C", wt, "push"])`. The list either
# starts at "git" or at the bracket, then holds only options before "push".
_argv_q="['\"]"
_argv_sep='[[:space:]]*,[[:space:]]*'
_argv_elem="(f?\"[^\"]*\"|f?'[^']*'|[A-Za-z_][A-Za-z0-9_.]*([(][^()]*[)])?)"
_argv_opt="${_argv_q}(-[Cc]|--(git-dir|work-tree|namespace|config-env))${_argv_q}${_argv_sep}${_argv_elem}|${_argv_q}-[^'\"]*${_argv_q}"
ARGV_PUSH_RE="(${_argv_q}git${_argv_q}${_argv_sep}|(\\[|[(])[[:space:]]*)((${_argv_opt})${_argv_sep})*${_argv_q}push${_argv_q}"

# option2_region FILE -> the "For option 2 (PRs)" paragraph and the code blocks
# it introduces. A later paragraph stays in the region only when a code fence
# follows it directly; a blank line or heading before any fence ends the region.
option2_region() {
	awk '
		function flush() { printf "%s", buf; buf = "" }
		!on && /^For option 2 \(PRs\)/ { on = 1; print; next }
		!on { next }
		fence { print; if ($0 ~ /^```/) fence = 0; next }
		/^```/ { flush(); print; fence = 1; seen = 1; next }
		/^#/ { exit }
		/^[[:space:]]*$/ { if (buf != "" || !seen) exit; next }
		{ buf = buf $0 "\n" }
	' "$1"
}
