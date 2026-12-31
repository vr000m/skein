#!/usr/bin/env bash
# test-fanout-record-parity.sh — the fan-out run-record contract is one contract.
#
# Both fan-out.sh mirrors read and write the same record directory
# (<git-common-dir>/skein-fanout), so a record written by one mirror must parse
# in the other mirror at the same plugin version. There is no backward-read
# obligation: a `v=` bump strands older records, and `cleanup` lists each one
# with its manual removal command. Every function that derives the record key,
# writes, reads or walks records (and the slug regex they share) must therefore
# be byte-identical in the two copies. So must the commands that act on a
# record (setup, publish, merge, cleanup), the checkout-root and origin
# resolution they share, and every runtime-neutral helper they call:
# fanout_validate_task hands base and record_* back through the caller's
# locals, so its callers are one contract with it. Only usage, spawn and cancel
# differ between the copies. Functions are extracted by name; a missing
# function fails. A mutant changing one character in one copy must fail naming
# the function. The behavioural suite (tests/test_cadence.py) is one suite run
# against each copy, so the two files must be byte-identical too.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal shell text, not expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
CLAUDE_SH="$ROOT_DIR/plugins/skein/skills/fan-out/fan-out.sh"
CODEX_SH="$ROOT_DIR/plugins/skein-codex/skills/fan-out/fan-out.sh"
CLAUDE_CADENCE="$ROOT_DIR/plugins/skein/skills/fan-out/tests/test_cadence.py"
CODEX_CADENCE="$ROOT_DIR/plugins/skein-codex/skills/fan-out/tests/test_cadence.py"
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

RECORD_FUNCTIONS=(
	slugify
	fanout_base_is_valid
	fanout_base_digest
	fanout_branch_for
	fanout_path_for
	fanout_records_dir
	fanout_write_record
	fanout_read_record
	fanout_checkout_root
	fanout_common_dir
	cmd_inventory
	fanout_validate_task
	fanout_origin_push_url
	cmd_publish
	cmd_merge
	fanout_cleanup_branches
	cmd_cleanup
	cmd_setup
	cmd_tasks
	fanout_error
	fanout_primary_root
	fanout_rebase_is_clear
	fanout_worktree_is_ours
	fanout_canonical_worktree
	fanout_canonical_path
	fanout_normalise_path
	fanout_assert_inside_repo
	fanout_snapshot_plan
	fanout_task_record
	fanout_checklist_lines
	fanout_plan_sha256
	fanout_task_slug
	cmd_status
	command_supports_effort
	fanout_require_git_floor
	cmd_primary_root
)

# Functions deliberately allowed to differ between the mirrors. Any other
# column-zero function in either copy must be in RECORD_FUNCTIONS.
# command_supports_auto_mode and session_permission_mode are Claude-only: Codex
# workers have no such mode.
EXEMPT_FUNCTIONS=(usage cmd_spawn cmd_cancel command_supports_auto_mode session_permission_mode)

# extract FILE NAME -> the function NAME from its column-zero header to the
# first column-zero closing brace or parenthesis; empty when absent.
extract() {
	awk -v name="$2" '
		!on && index($0, name "() ") == 1 { on = 1; close_char = substr($0, length($0), 1) == "(" ? ")" : "}" }
		on { print }
		on && $0 == close_char { exit }
	' "$1"
}

# record_violations A B -> one "VIOLATION [name]" line per differing or missing
# record function; exit status 1 when any were printed.
record_violations() {
	local a="$1" b="$2" found=0 name body_a body_b
	for name in "${RECORD_FUNCTIONS[@]}"; do
		body_a="$(extract "$a" "$name")"
		body_b="$(extract "$b" "$name")"
		if [[ -z "$body_a" || -z "$body_b" ]]; then
			echo "VIOLATION [$name] missing from a fan-out.sh copy"
			found=1
		elif [[ "$body_a" != "$body_b" ]]; then
			echo "VIOLATION [$name] differs between the fan-out.sh copies"
			found=1
		fi
	done
	local re_a re_b
	re_a="$(grep -E '^FANOUT_TASK_SLUG_RE=' "$a" || true)"
	re_b="$(grep -E '^FANOUT_TASK_SLUG_RE=' "$b" || true)"
	if [[ -z "$re_a" || "$re_a" != "$re_b" ]]; then
		echo "VIOLATION [FANOUT_TASK_SLUG_RE] differs or is missing"
		found=1
	fi
	local file fn listed
	for file in "$a" "$b"; do
		while IFS= read -r fn; do
			listed=0
			for name in "${RECORD_FUNCTIONS[@]}" "${EXEMPT_FUNCTIONS[@]}"; do
				[[ "$fn" == "$name" ]] && listed=1
			done
			if [[ "$listed" -eq 0 ]]; then
				echo "VIOLATION [$fn] is neither a record function nor exempt; add it to RECORD_FUNCTIONS or EXEMPT_FUNCTIONS"
				found=1
			fi
		done < <(grep -oE '^(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)|^function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*' "$file" | sed -E 's/^(function[[:space:]]+)?//; s/[[:space:]]*\(\)$//' | sort -u)
	done
	# bash runs the LAST definition of a name, extract() reads the first: a
	# listed function defined twice in one copy would be silently shadowed.
	for file in "$a" "$b"; do
		for name in "${RECORD_FUNCTIONS[@]}"; do
			if [[ "$(grep -cE "^(function[[:space:]]+)?${name}[[:space:]]*\\(\\)" "$file")" -gt 1 ]]; then
				echo "VIOLATION [$name] is defined more than once in $file"
				found=1
			fi
		done
	done
	return "$found"
}

if out="$(record_violations "$CLAUDE_SH" "$CODEX_SH")"; then
	pass "record functions are byte-identical in both fan-out.sh copies"
else
	fail "record functions drifted:"
	echo "$out"
fi

if grep -qF "printf 'v=1\\n" <<<"$(extract "$CLAUDE_SH" fanout_write_record)" &&
	grep -qF '[[ "$line" != v=1 ]]' <<<"$(extract "$CLAUDE_SH" fanout_read_record)"; then
	pass "the writer emits v=1 and the reader requires it"
else
	fail "fanout_write_record must emit v=1 and fanout_read_record must require it"
fi

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

# expect_violation LABEL FILE RULE -> comparing FILE with the Codex copy must
# fail naming RULE.
expect_violation() {
	local label="$1" file="$2" rule="$3" out
	if out="$(record_violations "$file" "$CODEX_SH")"; then
		fail "mutant ($label): parity check passed but should fail"
	elif grep -qF "[$rule]" <<<"$out"; then
		pass "mutant ($label): fails naming [$rule]"
	else
		fail "mutant ($label): failed without naming [$rule]: $out"
	fi
}

mutant="$SCRATCH/fan-out.sh"
sed 's/^\tprintf '"'"'v=1\\n/\tprintf '"'"'v=2\\n/' "$CLAUDE_SH" >"$mutant"
expect_violation "writer version line changed in one copy" "$mutant" fanout_write_record

sed 's/\[\[ "\$line" != v=1 \]\]/[[ "$line" != v=2 ]]/' "$CLAUDE_SH" >"$mutant"
expect_violation "reader version check changed in one copy" "$mutant" fanout_read_record

sed 's|printf '"'"'%s/skein-fanout'"'"' "\$common"|printf '"'"'%s/skein-fanoux'"'"' "$common"|' "$CLAUDE_SH" >"$mutant"
expect_violation "record directory renamed in one copy" "$mutant" fanout_records_dir

sed 's|printf '"'"'fanout/%s-%s%s'"'"'|printf '"'"'fanout/%s_%s%s'"'"'|' "$CLAUDE_SH" >"$mutant"
expect_violation "record key derivation changed in one copy" "$mutant" fanout_branch_for

awk '/^fanout_read_record\(\) \{/ { on = 1 } on && /^}/ { on = 0 } !on || !/^\t\[\[ "\$raw" == \*\$/ { print }' "$CLAUDE_SH" >"$mutant"
expect_violation "reader line dropped in one copy" "$mutant" fanout_read_record

sed 's/--state open --base "\$base" /--state open /' "$CLAUDE_SH" >"$mutant"
expect_violation "publish PR lookup loses its base filter in one copy" "$mutant" cmd_publish

sed 's/git merge --quiet --no-squash --no-ff --commit /git merge --quiet --no-ff /' "$CLAUDE_SH" >"$mutant"
expect_violation "merge stops forcing a merge commit in one copy" "$mutant" cmd_merge

sed 's/! \. -ef "\$top" ||/"$PWD" != "$top" ||/' "$CLAUDE_SH" >"$mutant"
expect_violation "checkout-root identity compares spellings in one copy" "$mutant" fanout_checkout_root

sed 's/git remote get-url --push --all origin/git remote get-url --push origin/' "$CLAUDE_SH" >"$mutant"
expect_violation "origin push URL lookup drops --all in one copy" "$mutant" fanout_origin_push_url

sed 's/merge-base --is-ancestor "\$tip" "\$base_ref"/merge-base --is-ancestor "$tip" HEAD/' "$CLAUDE_SH" >"$mutant"
expect_violation "cleanup checks HEAD instead of the recorded base in one copy" "$mutant" fanout_cleanup_branches

sed 's/fanout_error "cleanup takes at most one state file"/fanout_error "cleanup takes one state file"/' "$CLAUDE_SH" >"$mutant"
expect_violation "cleanup entry changed in one copy" "$mutant" cmd_cleanup

sed 's|rebase-{merge,apply}/head-name|rebase-merge/head-name|' "$CLAUDE_SH" >"$mutant"
expect_violation "cleanup ignores rebase-apply state in one copy" "$mutant" fanout_rebase_is_clear

sed 's|rebase-{merge,apply}/head-name,BISECT_START}|rebase-{merge,apply}/head-name}|' "$CLAUDE_SH" >"$mutant"
expect_violation "cleanup ignores a paused bisect in one copy" "$mutant" fanout_rebase_is_clear

sed 's/rev-parse --path-format=absolute --git-common-dir/rev-parse --git-common-dir/' "$CLAUDE_SH" >"$mutant"
expect_violation "common dir lookup drops the absolute path format in one copy" "$mutant" fanout_common_dir

sed 's/if \[\[ "\$primary" -ef "\$common" || "\$primary" == "\$common\/"\* \]\]; then/if [[ "$primary" -ef "$common" ]]; then/' "$CLAUDE_SH" >"$mutant"
expect_violation "primary root stops resolving a git-dir-only first entry in one copy" "$mutant" fanout_primary_root

sed 's/\[\[ "\$repo_root" -ef "\$primary" \]\] ||$/[[ -d "$repo_root" ]] ||/' "$CLAUDE_SH" >"$mutant"
expect_violation "cleanup stops binding the state file to the caller's repository in one copy" "$mutant" cmd_cleanup

awk '/^fanout_plan_sha256\(\) / { hit = 1; print; next } hit { $0 = $0 " #mutant"; hit = 0 } { print }' "$CLAUDE_SH" >"$mutant"
expect_violation "plan digest body edited in one copy" "$mutant" fanout_plan_sha256

{
	cat "$CLAUDE_SH"
	printf 'fanout_unlisted_new_function() {\n\ttrue\n}\n'
} >"$mutant"
expect_violation "unlisted new function added to one copy" "$mutant" fanout_unlisted_new_function

sed 's/^\(.*\)local -r floor="2.36"$/\1local -r floor="2.35"/' "$CLAUDE_SH" >"$mutant"
expect_violation "git floor value changed in one copy" "$mutant" fanout_require_git_floor

awk '/^cmd_primary_root\(\) / { hit = 1; print; next } hit { $0 = $0 " #mutant"; hit = 0 } { print }' "$CLAUDE_SH" >"$mutant"
expect_violation "primary-root body edited in one copy" "$mutant" cmd_primary_root

{
	cat "$CLAUDE_SH"
	printf 'function fanout_unlisted_keyword_form {\n\ttrue\n}\n'
} >"$mutant"
expect_violation "unlisted function in the function-keyword form added to one copy" "$mutant" fanout_unlisted_keyword_form

{
	cat "$CLAUDE_SH"
	printf 'fanout_unlisted_spaced () {\n\ttrue\n}\n'
} >"$mutant"
expect_violation "unlisted function with a space before the parentheses added to one copy" "$mutant" fanout_unlisted_spaced

{
	cat "$CLAUDE_SH"
	printf 'fanout_task_slug() {\n\ttrue\n}\n'
} >"$mutant"
expect_violation "listed function redefined later in one copy (shadows the checked first definition)" "$mutant" fanout_task_slug

# Every listed function: a one-line edit to its first body line in one copy
# must fail naming it, so no member is silently unextractable or unchecked.
for name in "${RECORD_FUNCTIONS[@]}"; do
	awk -v name="$name" '
		hit && !done { $0 = $0 " #mutant"; done = 1 }
		{ print }
		!hit && index($0, name "() ") == 1 { hit = 1 }
	' "$CLAUDE_SH" >"$mutant"
	expect_violation "first body line of $name edited in one copy" "$mutant" "$name"
done

# cadence_violation A B -> prints a violation when the two suites differ.
cadence_violation() {
	if ! cmp -s "$1" "$2"; then
		echo "VIOLATION [test_cadence.py] differs between the fan-out mirrors"
		return 1
	fi
}

if out="$(cadence_violation "$CLAUDE_CADENCE" "$CODEX_CADENCE")"; then
	pass "fan-out tests/test_cadence.py is byte-identical in both mirrors"
else
	fail "$out"
fi

sed '$ s/$/ # mutant/' "$CLAUDE_CADENCE" >"$SCRATCH/test_cadence.py"
if out="$(cadence_violation "$SCRATCH/test_cadence.py" "$CODEX_CADENCE")"; then
	fail "mutant (test_cadence.py edited in one mirror): parity check passed but should fail"
elif grep -qF "[test_cadence.py]" <<<"$out"; then
	pass "mutant (test_cadence.py edited in one mirror): fails naming [test_cadence.py]"
else
	fail "mutant (test_cadence.py edited in one mirror): failed without naming [test_cadence.py]: $out"
fi

# Registration: this script must run under `just ci`.
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-fanout-record-parity.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-fanout-record-parity.sh is not registered in any recipe reachable from ci"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
