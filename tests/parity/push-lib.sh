#!/usr/bin/env bash
# push-lib.sh — the one definition of a `git push` and of the fan-out option-2
# region, shared by the push parity tests. Sourced, not executed.
#   tests/parity/test-no-ungated-push.sh  owns every per-file count;
#   tests/parity/test-fanout-no-push.sh   owns fan-out position and wording.
# Threat model: honest drift (a contributor adding a push in ordinary shell,
# Python or prose), not adversarial evasion; no lexical guard can be complete
# against deliberate obfuscation. The patterns are frozen at the forms below.
# Change them only to fix a miss or false match on one of those forms.
# shellcheck disable=SC2034  # consumed by the sourcing scripts

_push_ws='[[:blank:]]+'
# An option value: an unquoted run, backslash-escaped characters (`path\ x`)
# or quoted strings that may hold blanks. Backticks end a value so a Markdown
# code span cannot carry one into prose. The bracket holds the backslash twice:
# grep reads both literally and awk reads one escaped backslash, so the same
# string excludes exactly a backslash in both.
_push_val="([^[:space:]\"'\`\\\\]|\\\\.|\"[^\"]*\"|'[^']*')+"
# Value-taking global options take a separate or attached value (`-C dir`,
# `-Cdir`, `-C"$dir"`); any other option is a flag or carries its value after
# "=", so `git --no-pager stash push` is no push.
_push_opt="-[Cc](${_push_ws})?${_push_val}|--(git-dir|work-tree|namespace|config-env)(=|${_push_ws})${_push_val}|--[A-Za-z][A-Za-z-]*(=${_push_val})?|-[A-Za-z]"
# The shell removes quotes around a word, so `git "push"` and `git 'push'` run
# the push subcommand too. The trailing boundary keeps "git pushes", "git pushd"
# and `git "push"x` (the word pushx) out.
_push_sub="(push|\"push\"|'push')(\$|[^A-Za-z0-9_-])"
# The leading boundary keeps "digit push" and "legit push" out; "stash" is not an
# option, so `git stash push` does not match.
PUSH_RE="(^|[^A-Za-z0-9_-])git(${_push_ws}(${_push_opt}))*${_push_ws}${_push_sub}"

# Code spawns git through argv lists: `_git(["push", ...])`, `["git", "push"]`,
# `["git", "-C", root, "push"]`, `_git(["-C", wt, "push"])`. The list starts
# at a "git" element or at the argument list of a git-named callee (`git(`,
# `_git(`, `run_git(`, `git_run(`), then holds only options before "push", so
# `events.append("push")` and `MODES = ("push", "pull")` are no pushes.
_argv_q="['\"]"
_argv_sep='[[:space:]]*,[[:space:]]*'
_argv_list='(\[[[:space:]]*)?'
_argv_elem="(f?\"[^\"]*\"|f?'[^']*'|[A-Za-z_][A-Za-z0-9_.]*([(][^()]*[)])?)"
_argv_opt="${_argv_q}(-[Cc]|--(git-dir|work-tree|namespace|config-env))${_argv_q}${_argv_sep}${_argv_elem}|${_argv_q}-[^'\"]*${_argv_q}"
_argv_start="${_argv_q}git${_argv_q}${_argv_sep}${_argv_list}|(^|[^A-Za-z0-9])git(_[A-Za-z0-9_]*)?[(][[:space:]]*${_argv_list}"
ARGV_PUSH_RE="(${_argv_start})((${_argv_opt})${_argv_sep})*${_argv_q}push${_argv_q}"

# A push split across lines is still a push. A line joins the next with a space
# when it ends in a backslash (shell continuation), in "(", "[" or "," (an argv
# list written one element per line), or in `git` plus options (`git \n push`).
# The joiner also puts a space after each unescaped ";", "&" or "|": a match
# consumes the character after "push", so in `git push;git push` the second git
# would otherwise have no leading boundary.
_GIT_PREFIX_RE="(^|[^A-Za-z0-9_-])git(${_push_ws}(${_push_opt}))*[[:blank:]]*$"
# shellcheck disable=SC2016  # awk program text, not shell expansions
_join_awk='
	function flush() { if (held != "") print held > out; held = "" }
	function spaced(s,   r, i, c, n, esc) {
		if (s !~ /[;&|]/) return s
		if (index(s, "\\") == 0) { gsub(/[;&|]/, "& ", s); return s }
		r = ""; esc = 0; n = length(s)
		for (i = 1; i <= n; i++) {
			c = substr(s, i, 1); r = r c
			if (esc) esc = 0
			else if (c == "\\") esc = 1
			else if (c == ";" || c == "&" || c == "|") r = r " "
		}
		return r
	}
	FNR == 1 {
		flush()
		if (dest == "") out = "/dev/stdout"
		else { if (out != "") close(out); out = dest "/" FILENAME }
	}
	{ cur = spaced($0); line = (held == "" ? cur : held " " cur); held = "" }
	line ~ /\\$/ { held = substr(line, 1, length(line) - 1) " "; next }
	line ~ /[(,[][[:blank:]]*$/ || line ~ ENVIRON["_push_prefix"] { held = line; next }
	{ print line > out }
	END { flush() }
'

# The prefix regex reaches awk through the environment: `awk -v` would process
# its backslash escapes and turn `\\.` (an escaped character) into `\.`.
# join_lines -> stdin with continuations joined.
join_lines() {
	_push_prefix="$_GIT_PREFIX_RE" awk -v dest= "$_join_awk"
}

# join_tree SRC DEST DIR -> copy every text file under SRC/DIR to DEST/DIR with
# continuations joined, so a line-oriented grep over DEST sees whole commands.
join_tree() {
	local src="$1" dest="$2" dir="$3"
	(cd "$src" && find "$dir" -type d -print0) | (cd "$dest" && xargs -0 mkdir -p)
	(cd "$src" && grep -rIl --null '' "$dir" | _push_prefix="$_GIT_PREFIX_RE" xargs -0 awk -v dest="$dest" "$_join_awk")
}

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
