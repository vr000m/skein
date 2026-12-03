#!/usr/bin/env bash
# ci-tools.sh — sourced by recipes and scripts that need the pinned CI tool
# versions. Exports every SKEIN_CI_* key from ci-tools.env. The file is
# sourced, not loaded through just's dotenv settings, because those would stop
# `.env` loading (`set dotenv-load` reads one file or the other).
# bash 3.2 compatible.

_ci_tools_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
set -a
# shellcheck source=/dev/null
. "$_ci_tools_root/ci-tools.env"
set +a
unset _ci_tools_root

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
