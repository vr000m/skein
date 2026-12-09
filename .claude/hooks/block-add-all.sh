#!/usr/bin/env bash
# PreToolUse hook for Bash: block `git add -A`, `git add --all` and `git add .`
# so untracked scratch and dev-plan files cannot be swept into a commit.
# Stage explicit paths instead. `git add ./path` is allowed.
cmd="$(jq -r '.tool_input.command // empty')"
[[ -n "$cmd" ]] || exit 0
if grep -qE '(^|[;&|[:space:]])git[[:space:]]+add[[:space:]]+(-A([[:space:]]|$)|--all([[:space:]]|$)|\.([[:space:]]|$|;))' <<<"$cmd"; then
	echo "Blocked: stage explicit paths, not 'git add -A', '--all' or '.'." >&2
	exit 2
fi
