#!/usr/bin/env bash
# ci-plan.sh — decide what the CI run does; `ci-plan.sh verdict` decides the
# final `ci-complete` status. No decision lives in workflow YAML.
#
# Plan mode reads GITHUB_EVENT_NAME, GITHUB_SHA and the JSON at
# GITHUB_EVENT_PATH, and writes `should_run` and `legs` (one-line JSON,
# {"group":[...]}, never empty) to $GITHUB_OUTPUT (stdout when unset). Every
# failure to decide selects every group and never fails the job; a failure to
# write $GITHUB_OUTPUT does (exit 1), since the matrix would start without its
# inputs. Reasons and the tool versions are printed on stdout.
#   pull_request     draft => should_run=false; a draft flag that is not a
#                    boolean => every group; else ci-select.sh over the first
#                    parent of GITHUB_SHA (GitHub's merge commit, which the group
#                    jobs check out) to GITHUB_SHA, once its second parent is the
#                    PR head
#   push             ci-select.sh over before..after
#   schedule         skip (should_run=false) when ci-last-full-run.sh finds a full run
#   workflow_dispatch every group; the last-full-run lookup is report-only
#   anything else    every group
#
# verdict [PLAN_RESULT SHOULD_RUN GROUP_RESULT] reads the same three values from
# PLAN_RESULT, SHOULD_RUN and GROUP_RESULT when no arguments are given, plus
# GITHUB_EVENT_NAME and, on pull_request, the payload at GITHUB_EVENT_PATH.
# Green only when the plan succeeded and either the group result is success
# (should_run not false) or should_run=false with the group legs skipped on a
# pull_request whose payload is one JSON object with `.pull_request.draft` the
# boolean true (an unreadable, malformed or multi-value payload is red) or on a schedule event. The verdict never calls
# gh, so it cannot re-check the schedule lookup; a skipped schedule run is never
# a full run for ci-last-full-run.sh either way.
# Needs bash, git, jq (and gh for the lookup) only. bash 3.2 compatible.

set -u
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$_here/lib/ci-groups.sh"

verdict() {
	local plan="${1-${PLAN_RESULT:-}}" should="${2-${SHOULD_RUN:-}}" group="${3-${GROUP_RESULT:-}}"
	if [ "$plan" != success ]; then
		echo "ci-complete: plan job result is '${plan:-empty}', not success" >&2
		return 1
	fi
	if [ "$should" = false ]; then
		# The plan sets should_run=false only for a draft pull request or a
		# covered schedule run, and the group job's `if` then skips every leg. A
		# pull request skip is green only when the event payload itself says
		# draft: should_run is the planner's claim, the payload is GitHub's.
		local reason
		case "${GITHUB_EVENT_NAME:-}" in
		pull_request)
			if [ -z "${GITHUB_EVENT_PATH:-}" ] || [ ! -f "$GITHUB_EVENT_PATH" ] ||
				! jq -e -n '[inputs] | length == 1 and (.[0] | type == "object")
					and (.[0].pull_request | type == "object") and .[0].pull_request.draft == true' \
					"$GITHUB_EVENT_PATH" >/dev/null 2>&1; then
				echo "ci-complete: should_run=false on a pull_request whose event payload (GITHUB_EVENT_PATH '${GITHUB_EVENT_PATH:-unset}') does not say draft; a ready pull request must run the tests" >&2
				return 1
			fi
			reason="the pull request is a draft (mark it ready to test)"
			;;
		schedule) reason="a full run already exists for this SHA" ;;
		*)
			echo "ci-complete: should_run=false on event '${GITHUB_EVENT_NAME:-unset}'; only a draft pull_request or a covered schedule run may skip the tests" >&2
			return 1
			;;
		esac
		case "$group" in
		skipped | "")
			echo "::notice::ci-complete: no tests ran; $reason"
			return 0
			;;
		esac
		echo "ci-complete: should_run=false but the group result is '$group', not skipped" >&2
		return 1
	fi
	if [ "$group" = success ]; then
		return 0
	fi
	echo "ci-complete: group result is '${group:-empty}', not success" >&2
	return 1
}

if [ "${1:-}" = verdict ]; then
	shift
	if [ "$#" -gt 0 ]; then
		verdict "$@"
	else
		verdict
	fi
	exit $?
fi
[ "$#" -eq 0 ] || {
	echo "usage: ci-plan.sh | ci-plan.sh verdict [PLAN_RESULT SHOULD_RUN GROUP_RESULT]" >&2
	exit 2
}

legs_json() {
	local out="" leg
	for leg in "$@"; do
		out="$out${out:+,}\"$leg\""
	done
	printf '{"group":[%s]}' "$out"
}

all_legs_json() {
	# shellcheck disable=SC2046
	legs_json $(ci_legs)
}

emit_outputs() {
	local should="$1" legs="$2"
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		if ! printf 'should_run=%s\nlegs=%s\n' "$should" "$legs" >>"$GITHUB_OUTPUT"; then
			echo "ci-plan: cannot write the job outputs to GITHUB_OUTPUT '$GITHUB_OUTPUT'" >&2
			exit 1
		fi
	else
		printf 'should_run=%s\nlegs=%s\n' "$should" "$legs"
	fi
	echo "ci-plan: should_run=$should legs=$legs"
	exit 0
}

run_all() {
	echo "ci-plan: running every group: $1"
	emit_outputs true "$(all_legs_json)"
}

# Pass the selection through only when it is a non-empty list of known groups.
run_selected() {
	local sel="$1" leg known=""
	for leg in $sel; do
		ci_group_exists "$leg" || run_all "ci-select.sh printed unknown group '$leg'"
		known="$known $leg"
	done
	[ -n "$known" ] || run_all "ci-select.sh printed no groups"
	# shellcheck disable=SC2086
	emit_outputs true "$(legs_json $known)"
}

select_range() {
	local sel errf
	errf="$(mktemp "${TMPDIR:-/tmp}/ci-plan-select.XXXXXX")" || run_all "cannot create a scratch file"
	sel="$("$_here/ci-select.sh" --base "$1" --head "$2" 2>"$errf")"
	local rc=$?
	cat "$errf"
	rm -f "$errf"
	[ "$rc" -eq 0 ] || run_all "ci-select.sh exited $rc"
	run_selected "$sel"
}

# Lookup of a full run on this SHA, with every test seam cleared so a stray
# SKEIN_TEST_* in the environment cannot change the decision.
lookup() {
	(
		unset SKEIN_TEST_NOW SKEIN_TEST_HEAD SKEIN_TEST_LEGS_FILE
		"$_here/ci-last-full-run.sh" "${GITHUB_SHA:-}"
	)
}

echo "ci-plan: jq $(jq --version 2>&1 | head -1)"
echo "ci-plan: $(gh --version 2>&1 | head -1)"

event="${GITHUB_EVENT_NAME:-}"
echo "ci-plan: event=${event:-unset} sha=${GITHUB_SHA:-unset}"

evfile="${GITHUB_EVENT_PATH:-}"
ev() {
	[ -n "$evfile" ] && [ -f "$evfile" ] && jq -er "$1" "$evfile" 2>/dev/null
}

case "$event" in
pull_request)
	# The same payload test as the verdict's: one JSON object, and only the
	# boolean true is a draft, so the plan never skips what the verdict rejects.
	if [ -z "$evfile" ] || ! jq -e -n '[inputs] | length == 1 and (.[0] | type == "object")' "$evfile" >/dev/null 2>&1; then
		run_all "event file missing or malformed"
	fi
	# Only a boolean flag may narrow the matrix; missing, null, 1 or "true"
	# is not GitHub's shape, so it runs every group rather than guess.
	draft="$(ev '.pull_request.draft | if type == "boolean" then tostring else error end')" ||
		run_all "the draft flag is missing or not a boolean"
	if [ "$draft" = true ]; then
		echo "ci-plan: draft pull request; skipping the test groups"
		emit_outputs false "$(all_legs_json)"
	fi
	base="$(ev '.pull_request.base.sha')" || run_all "no base sha in the event"
	head="$(ev '.pull_request.head.sha')" || run_all "no head sha in the event"
	git merge-base "$base" "$head" >/dev/null 2>&1 || run_all "no merge-base for $base and $head"
	# The group jobs test GITHUB_SHA, GitHub's merge of the head into the base,
	# so the range is that merge against its first parent: merge-base..head
	# misses what the merge itself moves (a base-side rename of a file the PR
	# edits lands the edit outside the paths the PR touched).
	head="$(git rev-parse --verify -q "$head^{commit}" 2>/dev/null)" || run_all "head sha does not resolve"
	merge="${GITHUB_SHA:-}"
	[ -n "$merge" ] || run_all "GITHUB_SHA is unset"
	parents="$(git rev-list --parents -n 1 "$merge^{commit}" 2>/dev/null)" || run_all "GITHUB_SHA $merge does not resolve"
	# shellcheck disable=SC2086  # commit id then parent ids, space-separated
	set -- $parents
	if [ "$#" -ne 3 ] || [ "$3" != "$head" ]; then
		run_all "GITHUB_SHA $merge is not a two-parent merge of the PR head $head"
	fi
	select_range "$2" "$1"
	;;
push)
	before="$(ev '.before')" || run_all "no before sha in the event"
	after="$(ev '.after')" || run_all "no after sha in the event"
	select_range "$before" "$after"
	;;
schedule)
	if id="$(lookup)"; then
		echo "ci-plan: full run $id already covers ${GITHUB_SHA:-}; skipping"
		emit_outputs false "$(all_legs_json)"
	else
		rc=$?
		run_all "no full run found on this SHA (lookup exit $rc)"
	fi
	;;
workflow_dispatch)
	id="$(lookup)"
	rc=$?
	echo "ci-plan: report-only last-full-run lookup: exit=$rc run=${id:-none}"
	run_all "workflow_dispatch runs every group"
	;;
*)
	run_all "unhandled event '${event:-unset}'"
	;;
esac
