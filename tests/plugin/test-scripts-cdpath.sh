#!/usr/bin/env bash
# test-scripts-cdpath.sh — an inherited CDPATH changes no canonical script.
#
# With CDPATH set, `cd` on a relative directory searches CDPATH first and
# prints the directory it found, so `$(cd dir && pwd)` can name a decoy or
# return two lines. Every vector runs a script by a relative path with
# CDPATH=<decoy>:. and requires the exit code, stdout and stderr it gives
# with CDPATH unset. The decoy holds a scripts/ tree whose libraries exit 97,
# and a sub/ directory. A static pass then requires every `cd` in
# scripts/*.sh and scripts/lib/*.sh to follow `unset CDPATH` or carry
# `CDPATH=''`. The bundled copies are byte-identical (just check-sync); one
# is run from its skill directory as well.
#
# bundle-appliers.sh rewrites the plugin trees, so it is checked statically
# only.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
# shellcheck source=tests/lib/git-env.sh
. "$ROOT/tests/lib/git-env.sh"
test_clean_git_env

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
assert_eq() {
	if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
TMP="$(CDPATH='' cd -- "$TMP" && pwd -P)"

decoy="$TMP/decoy"
mkdir -p "$decoy/scripts/lib" "$decoy/sub"
for f in auto-fix-common.sh persist-common.sh lens-common.sh plan-header.sh ci-groups.sh ci-tools.sh ci-reachable.sh decisions-common.sh; do
	printf 'echo DECOY >&2\nexit 97\n' >"$decoy/scripts/lib/$f"
done

# A scratch repo with an untracked envelope in a tracked directory: the
# applier skips that envelope in its dirty-tree check only when it resolves
# the envelope's relative directory correctly.
repo="$TMP/repo"
mkdir -p "$repo/sub"
test_git git init -q "$repo"
printf '.deep-review/\n' >"$repo/.gitignore"
printf 'x\n' >"$repo/sub/f.txt"
test_git git -C "$repo" add .gitignore sub/f.txt
test_git git -C "$repo" -c user.email=t@example.invalid -c user.name=t commit -q -m init
printf '{"schema_version":2,"findings":[]}\n' >"$repo/sub/env.json"
plans="$TMP/plans"
mkdir -p "$plans"

# outcome DIR CDPATH-VALUE CMD... — rc, stdout and stderr of CMD run from DIR
# with CDPATH set to the value, or unset when it is empty. Manifest names
# carry a timestamp and a PID, so they are normalised.
outcome() {
	local dir="$1" cdpath="$2" out err rc
	shift 2
	out="$(mktemp "$TMP/out.XXXXXX")"
	err="$(mktemp "$TMP/err.XXXXXX")"
	set +e
	if [[ -n "$cdpath" ]]; then
		(CDPATH='' cd -- "$dir" && CDPATH="$cdpath" "$@") >"$out" 2>"$err"
	else
		(CDPATH='' cd -- "$dir" && env -u CDPATH "$@") >"$out" 2>"$err"
	fi
	rc=$?
	set -e
	printf 'rc=%s\nout=%s\nerr=%s\n' "$rc" "$(cat "$out")" "$(cat "$err")" |
		sed -E 's/auto-fix-[0-9]+-[0-9]+\.json/auto-fix-N.json/g'
	rm -f "$out" "$err"
}

# check LABEL DIR CMD... — the CDPATH run matches the unset run.
check() {
	local label="$1" dir="$2"
	shift 2
	assert_eq "$(outcome "$dir" "$decoy:." "$@")" "$(outcome "$dir" "" "$@")" "CDPATH=<decoy>:. leaves '$label' unchanged"
}

# shellcheck disable=SC2016  # the bash -c programs expand in the child shell
{
	check "apply-auto-fix-code.sh --bogus" "$ROOT" bash scripts/apply-auto-fix-code.sh --bogus
	check "apply-auto-fix-code.sh <relative envelope>" "$repo" bash "$ROOT/scripts/apply-auto-fix-code.sh" --test-cmd true sub/env.json
	check "apply-auto-fix-plan.sh --bogus" "$ROOT" bash scripts/apply-auto-fix-plan.sh --bogus
	check "audit-auto-fix-eligibility.sh --bogus" "$ROOT" bash scripts/audit-auto-fix-eligibility.sh --bogus
	check "collect-lens-results.sh --bogus" "$ROOT" bash scripts/collect-lens-results.sh --bogus
	check "persist-lens-result.sh --bogus" "$ROOT" bash scripts/persist-lens-result.sh --bogus
	check "persist-review-state.sh --bogus" "$ROOT" bash scripts/persist-review-state.sh --bogus
	check "persist-deep-review-state.sh --bogus" "$ROOT" bash scripts/persist-deep-review-state.sh --bogus
	check "report-hook.sh --root --out" "$ROOT" bash scripts/report-hook.sh --root "$repo" --out "$repo/.gauntlet/r.html"
	check "bundled review-gauntlet report-hook.sh --root --out" "$ROOT/plugins/skein/skills/review-gauntlet" bash scripts/report-hook.sh --root "$repo" --out "$repo/.gauntlet/r.html"
	check "check-sync.sh" "$ROOT" bash scripts/check-sync.sh
	check "check-prompt-parity.sh" "$ROOT" bash scripts/check-prompt-parity.sh
	check "check-ci-coverage.sh" "$ROOT" bash scripts/check-ci-coverage.sh
	check "check-report-templates.sh" "$ROOT" bash scripts/check-report-templates.sh
	check "lint-temp-paths.sh" "$ROOT" bash scripts/lint-temp-paths.sh
	check "lint-plan-checklist.sh <dir>" "$ROOT" bash scripts/lint-plan-checklist.sh "$plans"
	check "lint-plan-vocabulary.sh <dir>" "$ROOT" bash scripts/lint-plan-vocabulary.sh "$plans"
	check "lint-plan-index.sh <dir>" "$ROOT" bash scripts/lint-plan-index.sh "$plans"
	check "ci-plan.sh verdict" "$ROOT" env -u GITHUB_OUTPUT -u GITHUB_EVENT_NAME -u GITHUB_EVENT_PATH bash scripts/ci-plan.sh verdict success true success
	check "ci-select.sh --base HEAD" "$ROOT" bash scripts/ci-select.sh --base HEAD --head HEAD
	check "count-added-comments.sh HEAD HEAD" "$ROOT" bash scripts/count-added-comments.sh HEAD HEAD
	check "check-decisions.sh" "$ROOT" bash scripts/check-decisions.sh
	check "sourced auto-fix-common.sh" "$ROOT" bash -c '. scripts/lib/auto-fix-common.sh && printf "%s\n" "$AF_LIB_ROOT"'
	check "sourced plan-header.sh" "$ROOT" bash -c '. scripts/lib/plan-header.sh && printf "%s\n" "$_PLAN_HEADER_DIR"'
	check "sourced ci-tools.sh" "$ROOT" bash -c '. scripts/lib/ci-tools.sh && printf "%s\n" "$_ci_tools_root"'
	check "sourced ci-reachable.sh" "$ROOT" bash -c '. scripts/lib/ci-reachable.sh && printf "%s\n" "$_CI_REACH_ROOT"'
	check "sourced lens-common.sh" "$ROOT" bash -c '. scripts/lib/lens-common.sh && printf "%s\n" "$_LENS_COMMON_DIR"'
	check "af_canonical_existing_path <relative>" "$repo" bash -c '. "$1/scripts/lib/auto-fix-common.sh" && af_canonical_existing_path sub/f.txt sub' _ "$ROOT"
	check "persist_path_physical_match <relative>" "$repo" bash -c '. "$1/scripts/lib/lens-common.sh" && persist_path_physical_match sub/f.txt "$2/sub" && echo inside' _ "$ROOT" "$repo"
}
# shellcheck disable=SC2016  # expands in the child shell
assert_eq "$(outcome "$ROOT" "$decoy:." bash -c '. scripts/lib/auto-fix-common.sh && printf "%s\n" "$AF_LIB_ROOT"' | sed -n 2p)" "out=$ROOT" "AF_LIB_ROOT is the real checkout under CDPATH"

bad=""
for f in "$ROOT"/scripts/*.sh "$ROOT"/scripts/lib/*.sh; do
	unset_line="$(grep -n '^unset CDPATH' "$f" | head -1 | cut -d: -f1 || true)"
	while IFS=: read -r line text; do
		[[ "$text" =~ ^[[:space:]]*# ]] && continue
		[[ "$text" == *"CDPATH='' cd -- "* ]] && continue
		[[ -n "$unset_line" && "$line" -gt "$unset_line" ]] && continue
		bad+=" ${f#"$ROOT"/}:$line"
	done < <(grep -nE '(^|[(;&|[:space:]])cd[[:space:]]' "$f" || true)
done
assert_eq "$bad" "" "every cd in scripts/*.sh and scripts/lib/*.sh follows unset CDPATH or carries CDPATH=''"

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
