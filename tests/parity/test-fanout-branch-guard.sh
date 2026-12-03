#!/usr/bin/env bash
# test-fanout-branch-guard.sh — fan-out.sh setup warns before resetting a kept
# `fanout/*` branch that holds unmerged commits (plan D12).
#
# Removing the worker push removed the remote copy that covered
# `git worktree add -B`'s reset of a kept branch, so setup must name the branch,
# the unmerged commit count and the old tip SHA on stderr, then continue. It
# stays silent for a fresh branch and for a fully merged one. Both mirrors.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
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

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

g() { git -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false "$@"; }

# setup_in SCRIPT REPO -> sets SETUP_ERR (stderr) and SETUP_RC for `setup 1-foo REPO` (base: the checked-out main).
# Not run in a command substitution, so SETUP_RC survives in this shell.
setup_in() {
	local script="$1" repo="$2" errfile="$TMP_ROOT/setup.err"
	FANOUT_TEST_LITERAL_SLUG=1 bash "$script" setup 1-foo "$repo" >/dev/null 2>"$errfile" && SETUP_RC=0 || SETUP_RC=$?
	SETUP_ERR="$(cat "$errfile")"
}

new_repo() {
	local dir="$1"
	mkdir -p "$dir"
	g -C "$dir" init -q -b main
	echo base >"$dir/f"
	g -C "$dir" add f
	g -C "$dir" commit -q -m base
}

run_mirror() {
	local label="$1" script="$2" case_dir repo wt err old_tip

	# Fresh branch: silent.
	case_dir="$TMP_ROOT/$label-fresh"
	mkdir -p "$case_dir"
	repo="$case_dir/repo"
	new_repo "$repo"
	setup_in "$script" "$repo"
	err="$SETUP_ERR"
	if [[ "$SETUP_RC" -eq 0 && "$err" != *warning* ]]; then
		pass "$label: fresh branch resets silently"
	else
		fail "$label: fresh branch should be silent (rc=$SETUP_RC): $err"
	fi

	# Kept branch with one unmerged commit: warns, names branch/count/tip, continues.
	case_dir="$TMP_ROOT/$label-unmerged"
	mkdir -p "$case_dir"
	repo="$case_dir/repo"
	new_repo "$repo"
	setup_in "$script" "$repo"
	wt="$case_dir/repo-fanout-1-foo"
	[[ -d "$wt" ]] || wt="$(g -C "$repo" worktree list --porcelain | awk '/^worktree /{print $2}' | grep fanout | head -1)"
	echo work >"$wt/g"
	g -C "$wt" add g
	g -C "$wt" commit -q -m work
	old_tip="$(g -C "$wt" rev-parse HEAD)"
	g -C "$repo" worktree remove --force "$wt"
	setup_in "$script" "$repo"
	err="$SETUP_ERR"
	if [[ "$SETUP_RC" -ne 0 ]]; then
		fail "$label: setup must continue after the warning (rc=$SETUP_RC): $err"
	elif [[ "$err" == *warning* && "$err" == *fanout/main-1-foo* && "$err" == *"1 unmerged"* && "$err" == *"$old_tip"* ]]; then
		pass "$label: unmerged kept branch warns with branch, count and old tip"
	else
		fail "$label: expected warning naming branch, '1 unmerged' and $old_tip; got: $err"
	fi

	# Kept branch fully merged into base: silent.
	case_dir="$TMP_ROOT/$label-merged"
	mkdir -p "$case_dir"
	repo="$case_dir/repo"
	new_repo "$repo"
	setup_in "$script" "$repo"
	wt="$case_dir/repo-fanout-1-foo"
	g -C "$repo" worktree remove --force "$wt"
	setup_in "$script" "$repo"
	err="$SETUP_ERR"
	if [[ "$SETUP_RC" -eq 0 && "$err" != *warning* ]]; then
		pass "$label: fully merged kept branch resets silently"
	else
		fail "$label: merged kept branch should be silent (rc=$SETUP_RC): $err"
	fi
}

run_mirror claude "$ROOT_DIR/plugins/skein/skills/fan-out/fan-out.sh"
run_mirror codex "$ROOT_DIR/plugins/skein-codex/skills/fan-out/fan-out.sh"

# Registration: this script must run under `just ci`.
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-fanout-branch-guard.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-fanout-branch-guard.sh is not registered in any recipe reachable from ci"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
