#!/usr/bin/env bash
# test-conduct-repo-probes-parity.sh — conduct/repo_probes.py is one module.
#
# repo_probes.py imports only the standard library and decides which test,
# lint and CI command each conduct mirror runs, so there is no
# harness-divergent idiom to justify a difference: the Claude and Codex copies
# must be byte-identical, comments and docstrings included. A mutant edit to
# one copy must fail naming the file.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLAUDE="$ROOT_DIR/plugins/skein/skills/conduct/repo_probes.py"
CODEX="$ROOT_DIR/plugins/skein-codex/skills/conduct/repo_probes.py"
pass_count=0
fail_count=0

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

# probes_violation A B -> prints a violation when the two copies differ.
probes_violation() {
	if [[ ! -f "$1" || ! -f "$2" ]]; then
		echo "VIOLATION [repo_probes.py] missing from a conduct mirror"
		return 1
	fi
	if ! cmp -s "$1" "$2"; then
		echo "VIOLATION [repo_probes.py] differs between the conduct mirrors"
		return 1
	fi
}

if out="$(probes_violation "$CLAUDE" "$CODEX")"; then
	pass "conduct repo_probes.py is byte-identical in both mirrors"
else
	fail "$out"
fi

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

# expect_violation LABEL FILE -> comparing FILE with the Codex copy must fail
# naming repo_probes.py.
expect_violation() {
	local out
	if out="$(probes_violation "$2" "$CODEX")"; then
		fail "mutant ($1): parity check passed but should fail"
	elif grep -qF "[repo_probes.py]" <<<"$out"; then
		pass "mutant ($1): fails naming [repo_probes.py]"
	else
		fail "mutant ($1): failed without naming [repo_probes.py]: $out"
	fi
}

mutant="$SCRATCH/repo_probes.py"
sed 's/"JUST_ALLOW_MISSING")/"JUST_ALLOW_MISSING", "JUST_UNSTABLE")/' "$CLAUDE" >"$mutant"
cmp -s "$mutant" "$CLAUDE" && fail "mutant (just skip-mode list): sed did not apply"
expect_violation "just skip-mode list changed in one copy" "$mutant"

sed '1 s/^"""/""" #/' "$CLAUDE" >"$mutant"
expect_violation "module docstring edited in one copy" "$mutant"

expect_violation "copy missing" "$SCRATCH/absent.py"

# Registration: this script must run under `just ci`.
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-conduct-repo-probes-parity.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-conduct-repo-probes-parity.sh is not registered in any recipe reachable from ci"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
