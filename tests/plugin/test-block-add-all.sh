#!/usr/bin/env bash
# The project hook must block the sweeping git add forms and allow explicit paths,
# and .claude/settings.json must register it.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO_ROOT/.claude/hooks/block-add-all.sh"
fails=0
run() { jq -n --arg c "$1" '{tool_input: {command: $c}}' | "$HOOK" >/dev/null 2>&1 && echo 0 || echo $?; }
expect() { # expect <rc> <command>
	local got
	got="$(run "$2")"
	if [[ "$got" == "$1" ]]; then echo "ok: [$2] -> $1"; else
		echo "FAIL: [$2] want $1 got $got" >&2
		fails=$((fails + 1))
	fi
}
for c in 'git add -A' 'git add --all' 'git add .' 'git add -A && git commit -m x' 'cd x; git add .' 'git checkout -b f && git add -A' \
	'git add -A; git commit -m x' 'git add --all;git status' 'git add .&&git status' 'git add .|cat' '(git add -A)'; do expect 2 "$c"; done
for c in 'git add scripts/a.sh' 'git add ./a.sh' 'git add -- ./a.sh' 'git add .gitignore' 'git add -N a.sh' 'git commit -am x' 'git status' 'echo git add'; do expect 0 "$c"; done
if [[ -x "$HOOK" ]]; then
	echo "ok: hook is executable"
else
	echo "FAIL: $HOOK is not executable" >&2
	fails=$((fails + 1))
fi
if jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command | endswith("/.claude/hooks/block-add-all.sh"))' "$REPO_ROOT/.claude/settings.json" >/dev/null; then
	echo "ok: hook registered in .claude/settings.json"
else
	echo "FAIL: hook not registered in .claude/settings.json" >&2
	fails=$((fails + 1))
fi
[[ "$fails" -eq 0 ]]
