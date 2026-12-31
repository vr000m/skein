#!/usr/bin/env bash
# test-ci-plan.sh — scripts/ci-plan.sh: event, range, draft decision, the
# last-full-run lookup, should_run, the one-line leg JSON and the `verdict`
# subcommand that decides the stable `ci-complete` check. Offline: events are
# injected as fixture files from tests/ci/fixtures/events, git is a scratch
# repo, `gh` is a stub on PATH.
#
# Run it as `/bin/bash tests/ci/test-ci-plan.sh` (bash 3.2 on macOS); the
# script under test is called as "$BASH" <script>.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted text that must stay literal
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
EVENTS="$ROOT/tests/ci/fixtures/events"
SCRATCH="$(mktemp -d)"
cd "$ROOT"
trap 'rm -rf "$SCRATCH"' EXIT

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

for tool in git jq; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

if [[ ! -f "$ROOT/scripts/ci-plan.sh" ]]; then
	fail "scripts/ci-plan.sh does not exist"
	echo "---"
	echo "Passed: $pass_count  Failed: $fail_count"
	exit 1
fi

# shellcheck source=scripts/lib/ci-groups.sh
. "$ROOT/scripts/lib/ci-groups.sh"

# The expected sets come from the map, so a rebalance does not break the table.
ALL_JSON="$(ci_legs | jq -R . | jq -sc .)"
always_groups() {
	local g
	for g in $(ci_legs); do
		if ci_group_always_on "$g"; then printf '%s\n' "$g"; fi
	done
}
SITE_OWNER="$(ci_group_owning site-tests)"
# The site rule's expected legs, in map order.
SITE_JSON="$(
	for g in $(ci_legs); do
		if ci_group_always_on "$g" || [ "$g" = "$SITE_OWNER" ]; then printf '%s\n' "$g"; fi
	done | jq -R . | jq -sc .
)"

OUT="" RC=0 SHOULD="" LEGS="" OUTFILE_LINES=0

# --- scratch repo --------------------------------------------------------

REPO="$SCRATCH/repo"
mkdir -p "$REPO/scripts/lib" "$REPO/site" "$REPO/tests" "$REPO/docs"
cp "$ROOT/scripts/ci-plan.sh" "$ROOT/scripts/ci-select.sh" "$REPO/scripts/"
[[ ! -f "$ROOT/scripts/ci-last-full-run.sh" ]] || cp "$ROOT/scripts/ci-last-full-run.sh" "$REPO/scripts/"
cp "$ROOT/scripts/lib/ci-groups.sh" "$REPO/scripts/lib/"
printf 'readme\n' >"$REPO/README.md"
printf 'site a\n' >"$REPO/site/a.txt"
printf 'test\n' >"$REPO/tests/t.sh"
printf 'line %s of a file the base branch moves out of site/\n' 1 2 3 4 5 6 7 8 9 10 >"$REPO/site/r.txt"
git -C "$REPO" init -q
git -C "$REPO" symbolic-ref HEAD refs/heads/main
git -C "$REPO" config user.name t
git -C "$REPO" config user.email t@example.invalid
git -C "$REPO" config commit.gpgsign false
git -C "$REPO" add -A
git -C "$REPO" commit -q -m seed
M0="$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" checkout -q -b site-only "$M0"
printf 'edit\n' >>"$REPO/site/a.txt"
git -C "$REPO" commit -q -am site
S_SHA="$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" checkout -q -b tests-change "$M0"
printf 'edit\n' >>"$REPO/tests/t.sh"
git -C "$REPO" commit -q -am tests
T_SHA="$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" checkout -q main
printf 'edit\n' >>"$REPO/README.md"
git -C "$REPO" commit -q -am readme
M1="$(git -C "$REPO" rev-parse HEAD)"

git -C "$REPO" checkout -q --orphan unrelated
git -C "$REPO" rm -rfq --cached . >/dev/null
printf 'other\n' >"$REPO/other.txt"
git -C "$REPO" add other.txt
git -C "$REPO" commit -q -m unrelated
O_SHA="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q -f main
git -C "$REPO" clean -fdq
git -C "$REPO" checkout -q --detach "$M1"
HEAD_SHA="$M1"

# GitHub's pull_request GITHUB_SHA is a merge of the PR head into the base;
# merge_into BASE HEAD prints such a merge (base first parent, head second).
merge_into() {
	git -C "$REPO" checkout -q --detach "$1"
	git -C "$REPO" merge -q --no-ff --no-edit -m merge "$2" >/dev/null
	git -C "$REPO" rev-parse HEAD
}
MS="$(merge_into "$M1" "$S_SHA")"
MT="$(merge_into "$M1" "$T_SHA")"

# The base moves site/r.txt to scripts/ while the PR edits it at the old path:
# the merge carries the edit to scripts/r.txt, which merge-base..head never
# shows (that range holds only site/r.txt).
git -C "$REPO" checkout -q --detach "$M1"
git -C "$REPO" mv site/r.txt scripts/r.txt
git -C "$REPO" commit -q -m "move r out of site"
MV_BASE="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q --detach "$M1"
printf 'edit\n' >>"$REPO/site/r.txt"
git -C "$REPO" commit -q -am "edit r at its old path"
R_SHA="$(git -C "$REPO" rev-parse HEAD)"
MR="$(merge_into "$MV_BASE" "$R_SHA")"
if git -C "$REPO" diff --quiet "$MV_BASE" "$MR" -- scripts/r.txt; then
	fail "fixture: the merge did not carry the site/r.txt edit to scripts/r.txt"
fi
git -C "$REPO" checkout -q --detach "$M0"
cmd_name=$'other/x\n::error::forged'
mkdir -p "$REPO/other"
printf 'x\n' >"$REPO/$cmd_name"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m "a path name holding a workflow command"
CMD_SHA="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q --detach "$M1"

# --- stub gh -------------------------------------------------------------

STUB="$SCRATCH/stub"
GHDIR="$SCRATCH/ghdata"
mkdir -p "$STUB" "$GHDIR"
cat >"$STUB/gh" <<'EOF'
#!/bin/sh
echo "$*" >>"$STUB_LOG"
case "$1" in
--version)
	echo "gh version 2.99.0 (stub)"
	exit 0
	;;
esac
if [ -f "$STUB_DIR/all.fail" ]; then
	exit 1
fi
case "$1 $2" in
"run list")
	[ -f "$STUB_DIR/list.json" ] || exit 1
	cat "$STUB_DIR/list.json"
	;;
"run view")
	[ -f "$STUB_DIR/view-$3.json" ] || exit 1
	cat "$STUB_DIR/view-$3.json"
	;;
*) exit 1 ;;
esac
EOF
chmod +x "$STUB/gh"
export STUB_DIR="$GHDIR" STUB_LOG="$SCRATCH/gh.log"

reset_gh() {
	rm -f "$GHDIR"/* "$STUB_LOG"
	echo '[]' >"$GHDIR/list.json"
}

# mk_full_run ID AGE_SECONDS [EVENT]: a green full run on HEAD_SHA, created
# AGE_SECONDS ago on the real clock (ci-plan unsets every clock seam).
mk_full_run() {
	local id="$1" age="$2" event="${3:-push}" leg
	jq -n --argjson id "$id" --argjson now "$(date +%s)" --argjson age "$age" --arg sha "$HEAD_SHA" --arg ev "$event" \
		'[{databaseId:$id,status:"completed",conclusion:"success",createdAt:(($now-$age)|todate),headSha:$sha,event:$ev}]' >"$GHDIR/list.json"
	{
		echo '{"status":"completed","conclusion":"success","jobs":[{"name":"plan","status":"completed","conclusion":"success"}'
		for leg in $(ci_legs); do
			printf ',{"name":"group (%s)","status":"completed","conclusion":"success"}\n' "$leg"
		done
		echo ',{"name":"ci-complete","status":"completed","conclusion":"success"}]}'
	} >"$GHDIR/view-$id.json"
}

# --- minimal PATH without just and uv ------------------------------------

# The plan and ci-complete jobs have no just or uv; this PATH proves the
# scripts do not need them. bash resolves to the interpreter running this suite.
MINI="$SCRATCH/mini"
mkdir -p "$MINI"
for t in git jq sed awk date mktemp cat grep tr sort uniq head tail wc cut dirname basename rm mkdir cp mv env sh ls chmod tee find diff cmp expr test true false sleep printf; do
	p="$(command -v "$t" 2>/dev/null || true)"
	[[ -n "$p" && "$p" = /* ]] && ln -sf "$p" "$MINI/$t"
done
ln -sf "$BASH" "$MINI/bash"
cp "$STUB/gh" "$MINI/gh"
if PATH="$MINI" command -v just >/dev/null 2>&1 || PATH="$MINI" command -v uv >/dev/null 2>&1; then
	fail "the minimal PATH still resolves just or uv"
fi

# --- runner ---------------------------------------------------------------

# run_plan EVENT_NAME EVENT_FILE [VAR=VALUE ...]: run ci-plan.sh in the scratch
# repo; sets OUT (stdout and stderr), RC, SHOULD, LEGS and OUTFILE_LINES.
# PLAN_PATH selects the PATH (default: the stub first, then the host PATH).
PLAN_PATH=""
run_plan() {
	local name="$1" evfile="$2"
	shift 2
	rm -f "$SCRATCH/gho"
	set +e
	OUT="$(cd "$REPO" && env GITHUB_EVENT_NAME="$name" GITHUB_EVENT_PATH="$evfile" GITHUB_SHA="$HEAD_SHA" \
		GITHUB_OUTPUT="$SCRATCH/gho" GITHUB_RUN_ID=999 PATH="${PLAN_PATH:-$STUB:$PATH}" "$@" \
		"$BASH" scripts/ci-plan.sh 2>&1)"
	RC=$?
	set -e
	SHOULD=""
	LEGS=""
	OUTFILE_LINES=0
	if [[ -f "$SCRATCH/gho" ]]; then
		SHOULD="$(sed -n 's/^should_run=//p' "$SCRATCH/gho")"
		LEGS="$(sed -n 's/^legs=//p' "$SCRATCH/gho")"
		OUTFILE_LINES="$(wc -l <"$SCRATCH/gho" | tr -d ' ')"
	fi
	return 0
}

# mk_event TEMPLATE OUT [BASE HEAD BEFORE AFTER]: fill a fixture's placeholders.
mk_event() {
	sed -e "s/@BASE@/${3:-}/" -e "s/@HEAD@/${4:-}/" -e "s/@BEFORE@/${5:-}/" -e "s/@AFTER@/${6:-}/" "$EVENTS/$1" >"$2"
}

# legs_ok JSON: a one-line, valid, non-empty {"group":[...]} object.
legs_ok() {
	[[ "$1" != *$'\n'* ]] && printf '%s' "$1" | jq -e '.group | type == "array" and length > 0' >/dev/null 2>&1
}

legs_equal() {
	[[ "$(printf '%s' "$1" | jq -c .group 2>/dev/null)" = "$2" ]]
}

# expect_plan LABEL SHOULD LEGS_JSON: the last run_plan exited 0 with these outputs.
expect_plan() {
	local label="$1" want_should="$2" want_legs="$3"
	if [[ "$RC" -ne 0 ]]; then
		fail "$label: exit $RC (the plan job must never fail): $OUT"
	elif [[ "$SHOULD" != "$want_should" ]]; then
		fail "$label: should_run '$SHOULD', want '$want_should': $OUT"
	elif ! legs_ok "$LEGS"; then
		fail "$label: legs is not one-line valid non-empty JSON: '$LEGS'"
	elif ! legs_equal "$LEGS" "$want_legs"; then
		fail "$label: legs $LEGS, want $want_legs"
	elif [[ "$OUTFILE_LINES" -ne 2 ]]; then
		fail "$label: GITHUB_OUTPUT holds $OUTFILE_LINES lines, want exactly 2 (should_run and legs)"
	else
		pass "$label"
	fi
}

# expect_reason LABEL: the last run printed a reason (fail-safe and skip paths).
expect_reason() {
	if printf '%s' "$OUT" | grep -qiE '(ci-plan|ci-select):.*(running every group|skipping|draft|full run|selecting every group)'; then
		pass "$1 prints a reason"
	else
		fail "$1 printed no reason: $OUT"
	fi
}

# --- pull_request --------------------------------------------------------

mk_event pull_request.json "$SCRATCH/pr-site.json" "$M1" "$S_SHA"
reset_gh
run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
expect_plan "pull_request, site-only change behind a moved base (the merge against its first parent, not the tip diff): site group plus core" true "$SITE_JSON"

mk_event pull_request.json "$SCRATCH/pr-tests.json" "$M1" "$T_SHA"
run_plan pull_request "$SCRATCH/pr-tests.json" GITHUB_SHA="$MT"
expect_plan "pull_request, tests/ edit selects every group" true "$ALL_JSON"

mk_event pull_request.json "$SCRATCH/pr-moved.json" "$MV_BASE" "$R_SHA"
run_plan pull_request "$SCRATCH/pr-moved.json" GITHUB_SHA="$MR"
expect_plan "pull_request whose site/ edit the merge carries out of site/ (base-side rename) selects every group" true "$ALL_JSON"

run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$M1"
expect_plan "pull_request whose GITHUB_SHA is not a merge commit selects every group" true "$ALL_JSON"
expect_reason "non-merge GITHUB_SHA"

run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MT"
expect_plan "pull_request whose GITHUB_SHA merges a different head selects every group" true "$ALL_JSON"
expect_reason "merge of another head"

run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA=0123456789012345678901234567890123456789
expect_plan "pull_request whose GITHUB_SHA does not resolve selects every group" true "$ALL_JSON"

run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA=
expect_plan "pull_request with GITHUB_SHA empty selects every group" true "$ALL_JSON"

mk_event pull_request-draft.json "$SCRATCH/pr-draft.json" "$M1" "$T_SHA"
run_plan pull_request "$SCRATCH/pr-draft.json"
expect_plan "draft pull_request: should_run=false with legs still valid and non-empty" false "$ALL_JSON"
expect_reason "draft pull_request"

mk_event pull_request.json "$SCRATCH/pr-orphan.json" "$O_SHA" "$T_SHA"
run_plan pull_request "$SCRATCH/pr-orphan.json"
expect_plan "pull_request with no merge-base selects every group" true "$ALL_JSON"
expect_reason "no merge-base"

mk_event pull_request.json "$SCRATCH/pr-badbase.json" "0123456789012345678901234567890123456789" "$T_SHA"
run_plan pull_request "$SCRATCH/pr-badbase.json"
expect_plan "pull_request whose base sha does not exist selects every group" true "$ALL_JSON"

# --- push ----------------------------------------------------------------

mk_event push.json "$SCRATCH/push-site.json" "" "" "$M0" "$S_SHA"
run_plan push "$SCRATCH/push-site.json"
expect_plan "push to main with a site-only range: site group plus core" true "$SITE_JSON"

mk_event push.json "$SCRATCH/push-tests.json" "" "" "$M0" "$T_SHA"
run_plan push "$SCRATCH/push-tests.json"
expect_plan "push to main with a tests/ edit selects every group" true "$ALL_JSON"

mk_event push-new-branch.json "$SCRATCH/push-new.json" "" "" "" "$S_SHA"
run_plan push "$SCRATCH/push-new.json"
expect_plan "push with an all-zero before selects every group" true "$ALL_JSON"
expect_reason "all-zero before"

mk_event push.json "$SCRATCH/push-badbefore.json" "" "" "0123456789012345678901234567890123456789" "$S_SHA"
run_plan push "$SCRATCH/push-badbefore.json"
expect_plan "push with an unknown before sha selects every group" true "$ALL_JSON"

# The plan replays ci-select.sh's stderr into the Actions log: a changed path
# whose name holds a newline and a workflow command must not reach a line start.
mk_event push.json "$SCRATCH/push-cmd.json" "" "" "$M0" "$CMD_SHA"
run_plan push "$SCRATCH/push-cmd.json"
expect_plan "push whose changed path names a workflow command selects every group" true "$ALL_JSON"
if printf '%s\n' "$OUT" | grep -qF '::'; then
	fail "a changed path name put workflow command text ('::') in the plan log: $OUT"
else
	pass "a changed path name cannot forge a workflow command anywhere in the plan log"
fi

# --- schedule ------------------------------------------------------------

cp "$EVENTS/schedule.json" "$SCRATCH/schedule.json"
reset_gh
mk_full_run 5001 86400 push
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "schedule with a green full run on this SHA under 6 days old skips" false "$ALL_JSON"
expect_reason "skipped schedule run"

reset_gh
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "schedule with no runs listed runs every group" true "$ALL_JSON"
expect_reason "schedule without a full run"

reset_gh
mk_full_run 5002 $((7 * 86400)) push
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "schedule with a full run older than 6 days runs every group" true "$ALL_JSON"

reset_gh
mk_full_run 5003 86400 pull_request
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "schedule with only a pull_request full run runs every group" true "$ALL_JSON"

reset_gh
mk_full_run 5004 86400 push
: >"$GHDIR/all.fail"
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "schedule with a failing gh call runs every group and never fails the job" true "$ALL_JSON"
expect_reason "failed gh call"

# --- workflow_dispatch and unknown events --------------------------------

cp "$EVENTS/workflow_dispatch.json" "$SCRATCH/dispatch.json"
reset_gh
run_plan workflow_dispatch "$SCRATCH/dispatch.json"
expect_plan "workflow_dispatch runs every group" true "$ALL_JSON"
if printf '%s' "$OUT" | grep -qE 'report-only.*exit=1'; then
	pass "dispatch prints the report-only lookup result (no run found: exit 1)"
else
	fail "dispatch did not print the lookup result line: $OUT"
fi

reset_gh
mk_full_run 5005 86400 push
run_plan workflow_dispatch "$SCRATCH/dispatch.json"
expect_plan "workflow_dispatch with a green full run still runs every group (report-only)" true "$ALL_JSON"
if printf '%s' "$OUT" | grep -qE 'exit=0 run=5005'; then
	pass "dispatch prints the lookup exit code and the matching run id"
else
	fail "dispatch lookup line lacks exit 0 and run id 5005: $OUT"
fi

reset_gh
: >"$GHDIR/all.fail"
run_plan workflow_dispatch "$SCRATCH/dispatch.json"
expect_plan "workflow_dispatch with a failing gh lookup changes nothing" true "$ALL_JSON"
if printf '%s' "$OUT" | grep -qE 'report-only.*exit=3'; then
	pass "dispatch prints the failing lookup's exit code"
else
	fail "dispatch lookup line lacks exit 3: $OUT"
fi

reset_gh
run_plan merge_group "$SCRATCH/dispatch.json"
expect_plan "an unknown event selects every group" true "$ALL_JSON"
expect_reason "unknown event"

run_plan "" "$SCRATCH/dispatch.json"
expect_plan "an unset event name selects every group" true "$ALL_JSON"

# --- job outputs that cannot be written -----------------------------------

# Every emit path (run every group, a selection, a draft skip, a covered
# schedule skip) fails the job when GITHUB_OUTPUT cannot be written: the matrix
# would otherwise start from a green plan without its inputs.
mkdir -p "$SCRATCH/gho-dir"
gho_bad=""
for row in "merge_group dispatch.json" "workflow_dispatch dispatch.json" "push push-site.json" \
	"pull_request pr-draft.json" "schedule schedule.json"; do
	# shellcheck disable=SC2086  # split the row into its words
	set -- $row
	reset_gh
	[[ "$1" != schedule ]] || mk_full_run 5010 86400 push
	run_plan "$1" "$SCRATCH/$2" GITHUB_OUTPUT="$SCRATCH/gho-dir"
	if [[ "$RC" -eq 0 || "$OUT" != *"cannot write the job outputs"* ]]; then
		gho_bad="$gho_bad [$1: rc $RC: $OUT]"
	fi
done
if [[ -z "$gho_bad" ]]; then
	pass "an unwritable GITHUB_OUTPUT fails the plan on every emit path"
else
	fail "unwritable GITHUB_OUTPUT:$gho_bad"
fi

# --- event file problems --------------------------------------------------

cp "$EVENTS/malformed.json" "$SCRATCH/malformed.json"
run_plan pull_request "$SCRATCH/malformed.json"
expect_plan "pull_request with a malformed event file selects every group" true "$ALL_JSON"
expect_reason "malformed event file"
# A two-value stream (ready then draft) is malformed too.
cat "$EVENTS/pull_request.json" "$SCRATCH/pr-draft.json" >"$SCRATCH/pr-stream.json"
run_plan pull_request "$SCRATCH/pr-stream.json"
expect_plan "pull_request with a two-value event stream selects every group" true "$ALL_JSON"
# The draft flag's whole state space, on a site-only merge with valid refs, so
# only the flag decides: true skips, false narrows to the site group, and any
# other value (or none) selects every group instead of narrowing.
for dv in true false DEL null '"true"' '"false"' 1 0 '"yes"' '{}' '[]'; do
	if [[ "$dv" = DEL ]]; then
		jq -c 'del(.pull_request.draft)' "$SCRATCH/pr-site.json" >"$SCRATCH/pr-draftval.json"
	else
		jq -c --argjson v "$dv" '.pull_request.draft = $v' "$SCRATCH/pr-site.json" >"$SCRATCH/pr-draftval.json"
	fi
	run_plan pull_request "$SCRATCH/pr-draftval.json" GITHUB_SHA="$MS"
	case "$dv" in
	true) expect_plan "pull_request with draft=true skips" false "$ALL_JSON" ;;
	false) expect_plan "pull_request with draft=false narrows to the site group" true "$SITE_JSON" ;;
	*)
		expect_plan "pull_request with draft=$dv selects every group" true "$ALL_JSON"
		if [[ "$OUT" != *"draft flag is missing or not a boolean"* ]]; then
			fail "pull_request with draft=$dv: wrong reason: $OUT"
		fi
		;;
	esac
done
jq -c '.pull_request = "x"' "$SCRATCH/pr-site.json" >"$SCRATCH/pr-draftval.json"
run_plan pull_request "$SCRATCH/pr-draftval.json" GITHUB_SHA="$MS"
expect_plan "pull_request whose PR value is not an object selects every group" true "$ALL_JSON"

run_plan pull_request "$SCRATCH/does-not-exist.json"
expect_plan "pull_request with a missing event file selects every group" true "$ALL_JSON"

run_plan push "$SCRATCH/malformed.json"
expect_plan "push with a malformed event file selects every group" true "$ALL_JSON"

run_plan push ""
expect_plan "push with GITHUB_EVENT_PATH empty selects every group" true "$ALL_JSON"

printf '{}\n' >"$SCRATCH/empty-obj.json"
run_plan push "$SCRATCH/empty-obj.json"
expect_plan "push whose event lacks before and after selects every group" true "$ALL_JSON"
run_plan pull_request "$SCRATCH/empty-obj.json"
expect_plan "pull_request whose event lacks the PR object selects every group" true "$ALL_JSON"

# --- ci-select.sh failures ------------------------------------------------

REPO_BAK="$REPO/scripts/ci-select.sh"
cp "$REPO_BAK" "$SCRATCH/ci-select.real"
printf '#!/usr/bin/env bash\necho "boom" >&2\nexit 4\n' >"$REPO_BAK"
run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
expect_plan "a non-zero ci-select.sh exit selects every group" true "$ALL_JSON"
expect_reason "ci-select.sh failure"

printf '#!/usr/bin/env bash\nprintf "core\\nno-such-group\\n"\n' >"$REPO_BAK"
run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
expect_plan "an unknown group name on ci-select.sh stdout selects every group" true "$ALL_JSON"
expect_reason "unknown group name"

printf '#!/usr/bin/env bash\nexit 0\n' >"$REPO_BAK"
run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
expect_plan "an empty ci-select.sh stdout selects every group (the matrix is never empty)" true "$ALL_JSON"

# Output with no group name in it (blanks, tabs, newlines only) is the same
# failure: the planner never emits an empty matrix.
for ws in '   ' '\t' '\n\n' ' \n\t \n'; do
	printf '#!/usr/bin/env bash\nprintf "%s"\n' "$ws" >"$REPO_BAK"
	run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
	expect_plan "a whitespace-only ci-select.sh stdout ('$ws') selects every group" true "$ALL_JSON"
done

cp "$SCRATCH/ci-select.real" "$REPO_BAK"

# --- leg JSON, versions, seams -------------------------------------------

run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
if [[ "$LEGS" != *$'\n'* && "$LEGS" = '{"group":['*']}' ]]; then
	pass "legs has the {\"group\":[...]} shape on one line"
else
	fail "legs shape is wrong: $LEGS"
fi

if printf '%s' "$OUT" | grep -qE 'jq-[0-9]' && printf '%s' "$OUT" | grep -q 'gh version'; then
	pass "the plan run prints jq --version and gh --version"
else
	fail "the version lines are missing from the plan output: $OUT"
fi

reset_gh
mk_full_run 5006 86400 push
run_plan schedule "$SCRATCH/schedule.json" SKEIN_TEST_NOW=0 SKEIN_TEST_HEAD=deadbeef SKEIN_TEST_LEGS_FILE="$SCRATCH/no-such-legs.txt"
expect_plan "all three SKEIN_TEST_ seams exported: ci-plan returns the unseamed result" false "$ALL_JSON"
if printf '%s' "$OUT" | grep -q 'test seam'; then
	fail "ci-plan leaked an active test seam into its lookup: $OUT"
else
	pass "no seam notice reaches the lookup under ci-plan"
fi

# A gh that hangs ends the lookup within its bound; the plan job still exits 0
# and runs every group (schedule) or reports the failed lookup (dispatch).
HANG="$SCRATCH/hang"
mkdir -p "$HANG"
cat >"$HANG/gh" <<'HANGEOF'
#!/bin/sh
[ "$1" = "--version" ] && { echo "gh version 2.99.0 (stub)"; exit 0; }
exec sleep 30
HANGEOF
chmod +x "$HANG/gh"
PLAN_PATH="$HANG:$PATH"
start="$(date +%s)"
run_plan schedule "$SCRATCH/schedule.json" CI_GH_TIMEOUT_SECONDS=1
expect_plan "schedule with a hanging gh runs every group and the plan job still exits 0" true "$ALL_JSON"
run_plan workflow_dispatch "$SCRATCH/schedule.json" CI_GH_TIMEOUT_SECONDS=1
expect_plan "workflow_dispatch with a hanging gh runs every group" true "$ALL_JSON"
if [[ $(($(date +%s) - start)) -lt 20 ]]; then
	pass "a hanging gh is bounded: the plan runs return within the timeout"
else
	fail "the plan runs took $(($(date +%s) - start))s with a hanging gh"
fi
PLAN_PATH=""

# --- no just, no uv on PATH ----------------------------------------------

PLAN_PATH="$MINI"
reset_gh
run_plan pull_request "$SCRATCH/pr-site.json" GITHUB_SHA="$MS"
expect_plan "without just and uv on PATH a site-only PR still narrows (no fail-safe)" true "$SITE_JSON"
if printf '%s' "$OUT" | grep -q 'running every group'; then
	fail "the just-free run took a fail-safe path: $OUT"
else
	pass "the just-free site-only run printed no fail-safe reason"
fi
run_plan push "$SCRATCH/push-site.json"
expect_plan "without just and uv on PATH a site-only push still narrows" true "$SITE_JSON"
mk_full_run 5007 86400 push
run_plan schedule "$SCRATCH/schedule.json"
expect_plan "without just and uv on PATH the lookup still skips a covered schedule run" false "$ALL_JSON"
run_plan pull_request "$SCRATCH/pr-draft.json"
expect_plan "without just and uv on PATH a draft PR still reports should_run=false" false "$ALL_JSON"
PLAN_PATH=""

# --- verdict --------------------------------------------------------------

# run_verdict PLAN SHOULD GROUP [EVENT [EVENT_PATH]]: env-driven, like
# ci-complete. EVENT_PATH defaults to the draft pull request payload (the
# payload dimension has its own table below); an empty one unsets it.
DRAFT_EVENT="$EVENTS/pull_request-draft.json"
run_verdict() {
	local evp="${5-$DRAFT_EVENT}"
	set +e
	OUT="$(cd "$REPO" && env PLAN_RESULT="$1" SHOULD_RUN="$2" GROUP_RESULT="$3" GITHUB_EVENT_NAME="${4-push}" \
		${evp:+GITHUB_EVENT_PATH="$evp"} PATH="$STUB:$PATH" "$BASH" scripts/ci-plan.sh verdict 2>&1)"
	RC=$?
	set -e
}

# verdict_row PLAN SHOULD GROUP WANT_RC [EVENT]
verdict_row() {
	run_verdict "$1" "$2" "$3" "${5-push}"
	local want="$4" label="verdict plan=$1 should_run='$2' group=$3 event=${5-push}"
	if [[ "$want" = 0 && "$RC" -eq 0 ]] || [[ "$want" = nonzero && "$RC" -ne 0 ]]; then
		pass "$label -> $want"
	else
		fail "$label -> exit $RC, want $want: $OUT"
	fi
}

for g in success failure cancelled skipped; do
	case "$g" in success) w=0 ;; *) w=nonzero ;; esac
	verdict_row success true "$g" "$w"
done
for p in skipped failure cancelled; do
	verdict_row "$p" true success nonzero
	verdict_row "$p" false skipped nonzero pull_request
	verdict_row "$p" false success nonzero
done
# should_run=false is green only on the two events that set it, with the legs
# skipped: a group that ran (whatever its result) or another event is red.
verdict_row success false skipped 0 pull_request
verdict_row success false skipped 0 schedule
verdict_row success false '' 0 schedule
verdict_row success false failure nonzero schedule
verdict_row success false failure nonzero pull_request
verdict_row success false success nonzero pull_request
verdict_row success false cancelled nonzero schedule
verdict_row success false failure nonzero push
verdict_row success false success nonzero push
verdict_row success false skipped nonzero push
verdict_row success false skipped nonzero workflow_dispatch
verdict_row success false skipped nonzero ''
verdict_row success '' success 0
verdict_row success '' failure nonzero
verdict_row success '' skipped nonzero
verdict_row success '' cancelled nonzero
verdict_row '' true success nonzero

# The whole state space against the rule, one assertion over every cell:
# green iff plan=success and either (should_run=false, event pull_request or
# schedule, group skipped or empty) or (should_run not false, group success).
verdict_want() {
	[[ "$1" == success ]] || return 1
	if [[ "$2" == false ]]; then
		[[ "$4" == pull_request || "$4" == schedule ]] && [[ "$3" == skipped || -z "$3" ]]
	else
		[[ "$3" == success ]]
	fi
}
cells=0
bad=""
for p in success failure cancelled skipped ''; do
	for sr in true false ''; do
		for g in success failure cancelled skipped ''; do
			for e in pull_request schedule push workflow_dispatch merge_group ''; do
				cells=$((cells + 1))
				run_verdict "$p" "$sr" "$g" "$e"
				if verdict_want "$p" "$sr" "$g" "$e"; then w=0; else w=1; fi
				if [[ "$w" -eq 0 && "$RC" -ne 0 ]] || [[ "$w" -ne 0 && "$RC" -eq 0 ]]; then
					bad="$bad [plan=$p should=$sr group=$g event=$e exit=$RC]"
				fi
			done
		done
	done
done
if [[ -z "$bad" ]]; then
	pass "verdict matches the rule in all $cells cells (plan x should_run x group x event)"
else
	fail "verdict differs from the rule in:$bad"
fi

# The payload dimension: should_run=false on a pull_request is green only when
# the event payload says `.pull_request.draft == true`. A ready pull request
# (the planner claiming a skip it had no ground for), a draft flag that is
# missing or not the boolean true, and an unset, missing or malformed payload
# are all red; schedule and push ignore the payload.
printf '{"pull_request":{"number":1}}\n' >"$SCRATCH/ev-nodraft.json"
printf '{"pull_request":{"draft":"true"}}\n' >"$SCRATCH/ev-draftstr.json"
# Multi-value streams (jq -e alone reports only the last value), a non-object
# top level or pull_request, and an empty file are malformed, not draft.
cat "$EVENTS/pull_request.json" "$DRAFT_EVENT" >"$SCRATCH/ev-stream.json"
cat "$DRAFT_EVENT" "$DRAFT_EVENT" >"$SCRATCH/ev-twodrafts.json"
printf '[{"pull_request":{"draft":true}}]\n' >"$SCRATCH/ev-array.json"
printf '{"pull_request":[{"draft":true}]}\n' >"$SCRATCH/ev-prarray.json"
printf '{"pull_request":{"draft":1}}\n' >"$SCRATCH/ev-draftnum.json"
: >"$SCRATCH/ev-empty.json"
PAYLOADS="draft|$DRAFT_EVENT
stream|$SCRATCH/ev-stream.json
twodrafts|$SCRATCH/ev-twodrafts.json
array|$SCRATCH/ev-array.json
prarray|$SCRATCH/ev-prarray.json
number|$SCRATCH/ev-draftnum.json
empty|$SCRATCH/ev-empty.json
ready|$EVENTS/pull_request.json
nofield|$SCRATCH/ev-nodraft.json
string|$SCRATCH/ev-draftstr.json
malformed|$EVENTS/malformed.json
missing|$SCRATCH/no-such-event.json
unset|"
payload_want() {
	[[ "$1" == success ]] || return 1
	if [[ "$2" == false ]]; then
		[[ "$3" == skipped || -z "$3" ]] || return 1
		case "$4" in
		pull_request) [[ "$5" == draft ]] ;;
		schedule) return 0 ;;
		*) return 1 ;;
		esac
	else
		[[ "$3" == success ]]
	fi
}
cells=0
bad=""
for p in success failure; do
	for sr in false true ''; do
		for g in skipped '' success; do
			for e in pull_request schedule push; do
				while IFS='|' read -r pname ppath; do
					cells=$((cells + 1))
					run_verdict "$p" "$sr" "$g" "$e" "$ppath"
					if payload_want "$p" "$sr" "$g" "$e" "$pname"; then w=0; else w=1; fi
					if [[ "$w" -eq 0 && "$RC" -ne 0 ]] || [[ "$w" -ne 0 && "$RC" -eq 0 ]]; then
						bad="$bad [plan=$p should=$sr group=$g event=$e payload=$pname exit=$RC]"
					fi
				done <<<"$PAYLOADS"
			done
		done
	done
done
if [[ -z "$bad" ]]; then
	pass "verdict matches the payload rule in all $cells cells (plan x should_run x group x event x payload)"
else
	fail "verdict differs from the payload rule in:$bad"
fi
run_verdict success false skipped pull_request "$EVENTS/pull_request.json"
if [[ "$RC" -ne 0 ]] && printf '%s\n' "$OUT" | grep -q 'does not say draft'; then
	pass "a ready pull request with should_run=false and skipped legs is red and says why"
else
	fail "ready pull request skip verdict ($RC): $OUT"
fi

run_verdict success false skipped pull_request
if [[ "$RC" -eq 0 ]] && printf '%s\n' "$OUT" | grep -qiE '^::notice::.*draft'; then
	pass "verdict with should_run=false on pull_request prints a ::notice:: naming the draft"
else
	fail "draft verdict notice missing ($RC): $OUT"
fi
run_verdict success false skipped schedule
if [[ "$RC" -eq 0 ]] && printf '%s\n' "$OUT" | grep -qiE '^::notice::.*full run'; then
	pass "verdict with should_run=false on schedule prints a ::notice:: naming the full run"
else
	fail "schedule verdict notice missing ($RC): $OUT"
fi
run_verdict success true success push
if printf '%s' "$OUT" | grep -q '::notice::'; then
	fail "a verdict with tests run must not print the no-tests notice: $OUT"
else
	pass "a verdict with should_run=true prints no no-tests notice"
fi

# verdict needs only bash and jq, never calls gh and runs without just or uv.
cat >"$MINI/gh" <<'EOF'
#!/bin/sh
echo called >>"$STUB_LOG.verdict"
exit 99
EOF
chmod +x "$MINI/gh"
rm -f "$STUB_LOG.verdict"
set +e
OUT="$(cd "$REPO" && env PLAN_RESULT=success SHOULD_RUN=true GROUP_RESULT=success GITHUB_EVENT_NAME=push PATH="$MINI" \
	"$BASH" scripts/ci-plan.sh verdict 2>&1)"
RC=$?
set -e
if [[ "$RC" -eq 0 && ! -f "$STUB_LOG.verdict" ]]; then
	pass "verdict passes without just, uv or a gh call"
else
	fail "verdict touched gh or failed on a minimal PATH ($RC): $OUT"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
