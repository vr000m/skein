#!/usr/bin/env bash
# just-push.sh [ARGS...] — the body of `just push`, the pre-push check (not a
# hook and not the push-cadence gate). It runs `just ci-fast` and then
# `git push` with the same arguments only if the check passed.
#
# Invariant: `git push ARGS` runs only after ci-fast really ran the core group
# and passed, and only when, checked before ci-fast and again right before the
# push, the push cannot force, delete or mirror. Everything that can make it do
# so without the literal `git push --force` the harness deny rules key on is
# rejected (exit 2):
#   arguments   an allowlist: -u/--set-upstream, a remote, a refspec starting
#               with neither `+` nor `:`; any other `-` option, an empty
#               argument or one holding whitespace is rejected
#   effect      git's own reading of the same command, `git push --porcelain
#               --dry-run ARGS` (every config source, the legacy
#               $GIT_DIR/remotes/<name> files, the command line): any ref it
#               would force-update (+), delete (-) or have rejected (!) fails
#   config      remote.<name>.mirror=true, a `+` or `:dst` refspec in any
#               remote.<name>.push value or legacy `Push:` line, for every
#               remote: a forcing refspec is refused even while its update
#               happens to be a fast-forward, so a remote that moves between
#               the last check and the push cannot be overwritten
#   environment for this script and for the nested `just ci-fast` as it will
#               run (`just --command env`, which loads .env the same way):
#               JUST_* (JUST_NO_DEPS, JUST_DRY_RUN, ... make ci-fast a no-op
#               that exits 0), the bash startup hooks BASH_ENV, ENV,
#               SHELLOPTS, BASHOPTS and exported functions (they could shadow
#               `git` or `just`), GIT_CONFIG_COUNT/GIT_CONFIG_PARAMETERS
#               (injected config) and GIT_EXEC_PATH (a replaced git-push)
# The push recipe starts this script with BASH_ENV, ENV, SHELLOPTS and
# BASHOPTS removed (bash reads them before any line here runs); git and just
# are called through `command`.
#
# Threat model: the checks guard against accidents by the maintainer, not
# against a hostile git config, checkout or PR author (a PR author already
# controls ci.yml and the justfile in their own PR, and plain `git push` and
# `--no-verify` stay available). Known limits: a modified justfile or script,
# a dynamic-loader environment (LD_PRELOAD, DYLD_*), forced-update settings in
# a legacy $GIT_DIR/remotes/<name> file reached through a symlink (the config
# check reads regular files only), push.recurseSubmodules (a nested submodule
# push uses the submodule's own config and is seen by neither check), and git
# config that runs commands (core.sshCommand, credential.helper,
# core.hooksPath).
# Exit 1: ci-fast failed. Otherwise the exit status of `git push`.
# bash 3.2 compatible.

set -euo pipefail

# Exported functions are defined before the first line runs; none is defined
# here yet, so any that exists came from the environment.
if [ -n "$(compgen -A function)" ]; then
	echo "just push: exported shell functions in the environment could shadow git or just; unset them: $(compgen -A function | tr '\n' ' ')" >&2
	exit 2
fi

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

DENY_ENV='^(JUST_.*|BASH_ENV|ENV|SHELLOPTS|BASHOPTS|BASH_FUNC_.*|GIT_CONFIG_COUNT|GIT_CONFIG_PARAMETERS|GIT_EXEC_PATH)$'

denied="$(compgen -e | grep -E "$DENY_ENV" || true)"
if [ -n "$denied" ]; then
	reject "environment variables that can force the push or skip ci-fast; unset them (or remove them from .env): $(printf '%s' "$denied" | tr '\n' ' ')"
fi
# `git config` reads GIT_CONFIG as its only file but `git push` ignores it, so
# with it set the config checks would read a different config from the push.
unset GIT_CONFIG

tmp="$(mktemp -d "${TMPDIR:-/tmp}/just-push.XXXXXX")" || reject "cannot create a scratch directory"
trap 'rm -rf "$tmp"' EXIT

nl='
'
tab='	'

# config_records OUT GIT_CONFIG_ARGS...: `git config -z` records (KEY, newline,
# VALUE, NUL; KEY, NUL for a key without a value) in OUT. No match is an empty
# OUT; any other git failure rejects, so an unreadable config never passes.
config_records() {
	local out="$1" rc=0
	shift
	command git config -z "$@" >"$out" 2>"$tmp/err" || rc=$?
	case "$rc" in
	0 | 1) ;;
	*) reject "git config $* failed (exit $rc): $(cat "$tmp/err")" ;;
	esac
}

# refspec_form SPEC WHERE: reject a forcing or deleting refspec.
refspec_form() {
	local spec="${1#"${1%%[![:space:]]*}"}"
	case "$spec" in
	+*) reject "$2 has a '+' (forced) refspec: '$1'" ;;
	:?*) reject "$2 has a delete refspec: '$1'" ;;
	esac
}

# check_config STAGE: the mirror flag and every configured push refspec, from
# config (keys and values split on the record's first newline, never on a
# space: a remote name may hold spaces) and from the legacy remotes/ files.
check_config() {
	local stage="$1" rec key value gitpath f line
	config_records "$tmp/mirror" --type=bool --get-regexp '^remote\..*\.mirror$'
	while IFS= read -r -d '' rec; do
		key="${rec%%"$nl"*}"
		value=""
		case "$rec" in *"$nl"*) value="${rec#*"$nl"}" ;; esac
		if [ "$value" = true ]; then
			reject "$stage: a remote sets remote.<name>.mirror=true ('$key'); mirror pushes are rejected"
		fi
	done <"$tmp/mirror"

	config_records "$tmp/push" --get-regexp '^remote\..*\.push$'
	while IFS= read -r -d '' rec; do
		key="${rec%%"$nl"*}"
		value=""
		case "$rec" in *"$nl"*) value="${rec#*"$nl"}" ;; esac
		refspec_form "$value" "$stage: remote.<name>.push ('$key')"
	done <"$tmp/push"

	# git reads `Push:` lines (prefix, then optional spaces) from
	# $GIT_DIR/remotes/<name> when the push names that remote.
	gitpath="$(command git rev-parse --git-path remotes 2>"$tmp/err")" ||
		reject "$stage: git rev-parse --git-path remotes failed: $(cat "$tmp/err")"
	[ -d "$gitpath" ] || return 0
	find "$gitpath" -type f -print0 >"$tmp/legacy" 2>"$tmp/err" ||
		reject "$stage: cannot list $gitpath: $(cat "$tmp/err")"
	while IFS= read -r -d '' f; do
		[ -r "$f" ] || reject "$stage: cannot read legacy remote file '$f'"
		while IFS= read -r line || [ -n "$line" ]; do
			case "$line" in
			Push:*) refspec_form "${line#Push:}" "$stage: legacy remote file '$f'" ;;
			esac
		done <"$f"
	done <"$tmp/legacy"
}

# check_effect STAGE ARGS...: what `git push ARGS` would do, read from git
# itself. Porcelain ref lines are FLAG, tab, FROM:TO, tab, SUMMARY; a ref name
# holds no tab, so a line without one is a To/Done/upstream line. Only a
# fast-forward ( ), a new ref (*) and an up-to-date ref (=) pass. Hooks are
# skipped here: the real push runs them once.
check_effect() {
	local stage="$1" rc=0 line flag
	shift
	command git push --porcelain --dry-run --no-verify ${1+"$@"} >"$tmp/dry" 2>"$tmp/dryerr" || rc=$?
	if [ "$rc" -ne 0 ]; then
		reject "$stage: git push --dry-run${*:+ $*} fails (exit $rc), so the push would not go through: $(grep "$tab" "$tmp/dry" | tr '\t' ' ' | tr '\n' ';') $(tail -n 3 "$tmp/dryerr" | tr '\n' ' ')"
	fi
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in *"$tab"*) ;; *) continue ;; esac
		flag="${line%%"$tab"*}"
		case "$flag" in
		" " | "*" | "=") ;;
		+) reject "$stage: git push would force-update: $(printf '%s' "$line" | tr '\t' ' ')" ;;
		-) reject "$stage: git push would delete: $(printf '%s' "$line" | tr '\t' ' ')" ;;
		*) reject "$stage: git push reports '$flag' for: $(printf '%s' "$line" | tr '\t' ' ')" ;;
		esac
	done <"$tmp/dry"
}

# check_ci_fast_env: the environment the nested `just ci-fast` will give its
# recipes. It is not this script's: an outer `just --no-dotenv push` (or a
# variable this process lacks) lets the inner just load .env afresh.
check_ci_fast_env() {
	local rec name denied=""
	command just --command env -0 >"$tmp/env" 2>"$tmp/err" ||
		reject "cannot read the environment ci-fast would run with (just --command env): $(cat "$tmp/err")"
	while IFS= read -r -d '' rec; do
		name="${rec%%=*}"
		if printf '%s\n' "$name" | grep -qE "$DENY_ENV"; then
			denied="$denied $name"
		fi
	done <"$tmp/env"
	[ -z "$denied" ] ||
		reject "ci-fast would run with environment variables (from .env or the environment) that can skip its checks; remove them:$denied"
}

check_config "before ci-fast"
check_effect "before ci-fast" ${1+"$@"}
check_ci_fast_env

if ! command just ci-fast; then
	echo "just push: ci-fast failed (group: core); nothing pushed" >&2
	exit 1
fi

# ci-fast takes minutes; config, legacy files and the remote may change in
# that window, so the push is checked again right before it runs.
check_config "after ci-fast"
check_effect "after ci-fast" ${1+"$@"}
command git push ${1+"$@"}
