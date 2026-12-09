#!/usr/bin/env bash
# Contract test for the upgrade-together rule and minimum versions.
#
# AGENTS.md, README.md and CHANGELOG.md must each state the upgrade-together rule
# and the Pi install guidance verbatim; AGENTS.md must describe the masked rule
# and the 12-copy mirror count; both plugin manifests must be at 0.16.0 and the
# changelog must carry the 0.15.0 heading.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

pass_count=0
fail_count=0
pass() {
	echo "PASS: $*"
	pass_count=$((pass_count + 1))
}
fail() {
	echo "FAIL: $*" >&2
	fail_count=$((fail_count + 1))
}

# has <file> <fixed string> <label>
has() {
	if [[ ! -f "$ROOT_DIR/$1" ]]; then
		fail "$3: missing file $1"
	elif grep -qF -- "$2" "$ROOT_DIR/$1"; then
		pass "$3: $1"
	else
		fail "$3: $1 does not contain: $2"
	fi
}

# lacks <file> <fixed string> <label>
lacks() {
	if [[ ! -f "$ROOT_DIR/$1" ]]; then
		fail "$3: missing file $1"
	elif grep -qF -- "$2" "$ROOT_DIR/$1"; then
		fail "$3: $1 still contains: $2"
	else
		pass "$3: $1"
	fi
}

UPGRADE_RULE='All three harness plugins must be at 0.15.0 or later before any plan is re-signed.'
# Single quotes on purpose: the backticks are literal text, not command substitution.
# shellcheck disable=SC2016
PI_RULE='Pi has no version field: install the release tag `v0.15.0` or its commit SHA, and do not sign a plan from a Pi local checkout of this branch before the release.'

for doc in AGENTS.md README.md CHANGELOG.md; do
	has "$doc" "$UPGRADE_RULE" "upgrade-together rule stated"
	has "$doc" "$PI_RULE" "Pi install guidance stated"
done

has "AGENTS.md" "lifecycle mask" "masked rule described"
has "AGENTS.md" "12 copies" "mirror copy count current"
lacks "AGENTS.md" "8 copies" "stale mirror copy count gone"
lacks "AGENTS.md" \
	"take the plan with the marker line and everything after it stripped" \
	"old byte-faithful-only recipe gone"

has "plugins/skein/.claude-plugin/plugin.json" '"version": "0.16.0"' "Claude manifest version"
has "plugins/skein-codex/.codex-plugin/plugin.json" '"version": "0.16.0"' "Codex manifest version"
has "CHANGELOG.md" "## [0.15.0]" "changelog 0.15.0 heading"

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
