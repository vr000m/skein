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
