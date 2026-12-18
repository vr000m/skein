#!/usr/bin/env bash
# ci-tools.sh — sourced by recipes and scripts that need the pinned CI tool
# versions. Exports every SKEIN_CI_* key from ci-tools.env. The file is read
# here, not through just's dotenv settings, because those would stop `.env`
# loading (`set dotenv-load` reads one file or the other).
#
# Every line must be `SKEIN_CI_<KEY>=<value>` (value of [A-Za-z0-9._-]), each
# key once, or the load fails and nothing is exported: the file reaches every recipe's
# environment and the workflow's $GITHUB_ENV, so a line such as
# JUST_DRY_RUN=true would turn each nested `just` into a no-op that exits 0.
#
#   scripts/lib/ci-tools.sh github-env FILE   print FILE's lines once all
#                                             pass (the ci.yml pin step)
# bash 3.2 compatible.

# ci_tools_env_lines FILE: FILE's lines on stdout when every one is a pin line;
# otherwise nothing on stdout, the first bad line on stderr, and status 1.
ci_tools_env_lines() {
	local file="$1" line out="" n=0 seen=" " nl='
'
	[ -f "$file" ] || {
		echo "ci-tools: $file not found" >&2
		return 1
	}
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		case "$line" in
		SKEIN_CI_*=*) ;;
		*)
			echo "ci-tools: $file line $n is not a SKEIN_CI_<KEY>=<value> pin: '$line'" >&2
			return 1
			;;
		esac
		case "${line%%=*}" in
		SKEIN_CI_ | *[!A-Z0-9_]*)
			echo "ci-tools: $file line $n has an invalid key: '$line'" >&2
			return 1
			;;
		esac
		case "${line#*=}" in
		'' | *[!A-Za-z0-9._-]*)
			echo "ci-tools: $file line $n has an empty value or one outside [A-Za-z0-9._-]: '$line'" >&2
			return 1
			;;
		esac
		# A repeated key would be exported last-wins while the pin tests read
		# the first copy, so lint and the pre-commit parity check could diverge.
		case "$seen" in
		*" ${line%%=*} "*)
			echo "ci-tools: $file line $n repeats key ${line%%=*}: '$line'" >&2
			return 1
			;;
		esac
		seen="$seen${line%%=*} "
		out="$out$line$nl"
	done <"$file"
	[ -n "$out" ] || {
		echo "ci-tools: $file holds no pins" >&2
		return 1
	}
	printf '%s' "$out"
}

_ci_tools_root="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
_ci_tools_lines="$(ci_tools_env_lines "$_ci_tools_root/ci-tools.env")" || {
	unset _ci_tools_root _ci_tools_lines
	# shellcheck disable=SC2317  # exit is reached only when run, not sourced
	return 1 2>/dev/null || exit 1
}
while IFS= read -r _ci_tools_line; do
	export "${_ci_tools_line?}"
done <<EOF
$_ci_tools_lines
EOF
unset _ci_tools_root _ci_tools_lines _ci_tools_line

# ci_refuse_just_env WHO: status 1, naming them, when any JUST_* variable is in
# the environment. A recipe that runs nested `just` calls checks first: `set
# dotenv-load` exports .env into recipe environments, and a JUST_DRY_RUN or
# JUST_NO_DEPS there turns every nested `just` into a no-op that exits 0.
ci_refuse_just_env() {
	local names
	names="$(compgen -e | grep '^JUST_' || true)"
	[ -n "$names" ] || return 0
	echo "$1: JUST_* variables in the environment would make the nested just calls no-ops that exit 0; unset them (or remove them from .env): $(printf '%s' "$names" | tr '\n' ' ')" >&2
	return 1
}

# ci_pinned_tool PKG VERSION KEY TOOL [ARGS...]: run TOOL from the pinned PyPI
# package through `uv tool run`, so the host needs no copy and cannot differ
# from CI. A probe first, so a pin uv cannot resolve fails naming the pin
# (and its ci-tools.env key) instead of looking like a lint finding.
ci_pinned_tool() {
	local pkg="$1" ver="$2" key="$3" tool="$4"
	shift 4
	if ! uv tool run --from "$pkg==$ver" "$tool" --version >/dev/null 2>&1; then
		echo "ci-tools: cannot run pinned $pkg==$ver ($key in ci-tools.env) through 'uv tool run'" >&2
		return 1
	fi
	uv tool run --from "$pkg==$ver" "$tool" "$@"
}

ci_ruff() { ci_pinned_tool ruff "${SKEIN_CI_RUFF:?}" SKEIN_CI_RUFF ruff "$@"; }
ci_shellcheck() { ci_pinned_tool shellcheck-py "${SKEIN_CI_SHELLCHECK_PY:?}" SKEIN_CI_SHELLCHECK_PY shellcheck "$@"; }
ci_shfmt() { ci_pinned_tool shfmt-py "${SKEIN_CI_SHFMT_PY:?}" SKEIN_CI_SHFMT_PY shfmt "$@"; }

# ci_pyyaml_python ARGS...: a Python with the pinned PyYAML, for tests that read YAML.
ci_pyyaml_python() {
	uv run --no-project --with "pyyaml==${SKEIN_CI_PYYAML:?}" python "$@"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	case "${1:-}" in
	github-env)
		[ "$#" -eq 2 ] || {
			echo "usage: ci-tools.sh github-env FILE" >&2
			exit 2
		}
		ci_tools_env_lines "$2"
		;;
	*)
		echo "usage: ci-tools.sh github-env FILE" >&2
		exit 2
		;;
	esac
fi
