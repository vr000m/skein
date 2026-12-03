#!/usr/bin/env bash
# just-push.sh [ARGS...] — the body of `just push`, the pre-push check (not a
# hook and not the push-cadence gate). It runs `just ci-fast` and then
# `git push` with the same arguments only if the check passed.
#
# Before ci-fast it rejects (exit 2) every form that could force, mirror or
# delete without the literal `git push --force` the harness deny rules key on:
#   arguments  an allowlist: -u/--set-upstream, a remote, a refspec starting
#              with neither `+` nor `:`; any other `-` option, an empty
#              argument or one holding whitespace is rejected
#   config     remote.<name>.mirror=true, a remote.<name>.push value starting
#              with `+` or `:`, for every remote (the push may pick any of them
#              through remote.pushDefault or branch.<name>.pushRemote)
#   environment GIT_CONFIG_COUNT / GIT_CONFIG_PARAMETERS (injected config) and
#              any JUST_* variable, from the environment or .env (JUST_NO_DEPS,
#              JUST_DRY_RUN or JUST_ALLOW_MISSING turn the nested ci-fast into
#              a no-op that exits 0)
# Exit 1: ci-fast failed. Otherwise the exit status of `git push`.
# bash 3.2 compatible.

set -euo pipefail

reject() {
	echo "just push: $*" >&2
	exit 2
}

for arg in "$@"; do
	case "$arg" in
	"") reject "empty argument rejected" ;;
	*[[:space:]]*) reject "argument with whitespace rejected: '$arg'" ;;
	-u | --set-upstream) ;;
	-*) reject "option '$arg' rejected; allowed: -u, --set-upstream, a remote, a refspec" ;;
	+*) reject "forced refspec '$arg' rejected" ;;
	:*) reject "delete refspec '$arg' rejected" ;;
	esac
done

just_vars="$(compgen -e | grep '^JUST_' || true)"
if [ -n "$just_vars" ]; then
	reject "JUST_* variables change how ci-fast runs; unset them (or remove them from .env): $(printf '%s' "$just_vars" | tr '\n' ' ')"
fi

if [ -n "${GIT_CONFIG_COUNT:-}" ] || [ -n "${GIT_CONFIG_PARAMETERS:-}" ]; then
	reject "GIT_CONFIG_COUNT/GIT_CONFIG_PARAMETERS set; unset them (they can force the push)"
fi
# `git config` reads GIT_CONFIG as its only file but `git push` ignores it, so
# with it set the checks below would read a different config from the push.
unset GIT_CONFIG

tmp="$(mktemp -d "${TMPDIR:-/tmp}/just-push.XXXXXX")" || reject "cannot create a scratch directory"
trap 'rm -rf "$tmp"' EXIT

# config_records OUT GIT_CONFIG_ARGS...: `git config -z` records (KEY, newline,
# VALUE, NUL; KEY, NUL for a key without a value) in OUT. No match is an empty
# OUT; any other git failure rejects, so an unreadable config never passes.
config_records() {
	local out="$1" rc=0
	shift
	git config -z "$@" >"$out" 2>"$tmp/err" || rc=$?
	case "$rc" in
	0 | 1) ;;
	*) reject "git config $* failed (exit $rc): $(cat "$tmp/err")" ;;
	esac
}

# Keys and values are split on the record's first newline, never on a space:
# a remote name (the key's subsection) may itself hold spaces.
nl='
'
config_records "$tmp/mirror" --type=bool --get-regexp '^remote\..*\.mirror$'
while IFS= read -r -d '' rec; do
	key="${rec%%"$nl"*}"
	value=""
	case "$rec" in *"$nl"*) value="${rec#*"$nl"}" ;; esac
	if [ "$value" = true ]; then
		reject "a remote sets remote.<name>.mirror=true ('$key'); mirror pushes are rejected"
	fi
done <"$tmp/mirror"

config_records "$tmp/push" --get-regexp '^remote\..*\.push$'
while IFS= read -r -d '' rec; do
	key="${rec%%"$nl"*}"
	value=""
	case "$rec" in *"$nl"*) value="${rec#*"$nl"}" ;; esac
	spec="${value#"${value%%[![:space:]]*}"}"
	case "$spec" in
	+*) reject "remote.<name>.push has a '+' (forced) refspec: '$value' ('$key')" ;;
	:?*) reject "remote.<name>.push has a delete refspec: '$value' ('$key')" ;;
	esac
done <"$tmp/push"

if ! just ci-fast; then
	echo "just push: ci-fast failed (group: core); nothing pushed" >&2
	exit 1
fi
git push "$@"
