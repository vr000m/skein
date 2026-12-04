#!/usr/bin/env bash
# ci-last-full-run.sh <sha> [--max-age-days N] — find a green full CI run.
#
# Exit 0 and print the run id alone when, on exactly <sha>, a push, schedule or
# workflow_dispatch run under the age limit (default 6 days) succeeded, in the
# run list and again in `gh run view` (the latest attempt, read with its jobs),
# with a successful `group (<leg>)` job for every leg in the group map, and it
# is not the current run (GITHUB_RUN_ID). Exit 1: no qualifying run. Exit 2:
# usage error or the checkout HEAD is not <sha> (HEAD is resolved once to a
# commit id and the leg list is read from the group map committed in that
# commit, `git show <id>:scripts/lib/ci-groups.sh`, never from the working tree
# or a second HEAD read; git replacement refs are ignored for both reads).
# Exit 3: a gh or jq failure (blank `gh run list` output included: an empty
# list is `[]`), or a leg list that cannot be read or is empty. Stdout is empty
# on every non-zero exit.
#
# CI_GH_TIMEOUT_SECONDS (default 60) bounds each gh call; past it gh gets TERM,
# then KILL after a short grace, and the lookup exits 3 even if gh then exits 0.
#
# Test seams (stderr notice for each active one): SKEIN_TEST_NOW (epoch
# seconds), SKEIN_TEST_HEAD (overrides the HEAD read), SKEIN_TEST_LEGS_FILE
# (one leg name per line). Needs gh, jq and git only; bash 3.2 compatible.

set -u

# refs/replace/* would let a local replacement object stand in for the commit
# or the map blob, so the same SHA could require a different leg set.
export GIT_NO_REPLACE_OBJECTS=1

usage() {
	echo "usage: ci-last-full-run.sh <sha> [--max-age-days N]" >&2
	exit 2
}

sha=""
max_age=6
while [ "$#" -gt 0 ]; do
	case "$1" in
	--max-age-days)
		[ "$#" -ge 2 ] || usage
		max_age="$2"
		shift 2
		;;
	-*) usage ;;
	*)
		[ -z "$sha" ] || usage
		sha="$1"
		shift
		;;
	esac
done
[ -n "$sha" ] || usage
case "$max_age" in
'' | *[!0-9]*) usage ;;
esac

[ -z "${SKEIN_TEST_NOW:-}" ] || echo "ci-last-full-run: test seam SKEIN_TEST_NOW active" >&2
[ -z "${SKEIN_TEST_HEAD:-}" ] || echo "ci-last-full-run: test seam SKEIN_TEST_HEAD active" >&2
[ -z "${SKEIN_TEST_LEGS_FILE:-}" ] || echo "ci-last-full-run: test seam SKEIN_TEST_LEGS_FILE active" >&2

head_sha="${SKEIN_TEST_HEAD:-}"
if [ -z "$head_sha" ]; then
	head_sha="$(git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null)" || {
		echo "ci-last-full-run: cannot read HEAD" >&2
		exit 2
	}
fi
if [ "$head_sha" != "$sha" ]; then
	echo "ci-last-full-run: checkout HEAD $head_sha is not $sha" >&2
	exit 2
fi

if [ -n "${SKEIN_TEST_LEGS_FILE:-}" ]; then
	legs="$(cat "$SKEIN_TEST_LEGS_FILE" 2>/dev/null)" || {
		echo "ci-last-full-run: cannot read SKEIN_TEST_LEGS_FILE" >&2
		exit 3
	}
else
	# The map as committed in the commit the check above resolved, not HEAD
	# again: a checkout between two HEAD reads could swap in another map, and
	# an uncommitted edit must not change which legs a run needs either.
	mapf="$(mktemp "${TMPDIR:-/tmp}/ci-last-full-run-map.XXXXXX")" || exit 3
	if ! git show "$head_sha:scripts/lib/ci-groups.sh" >"$mapf" 2>/dev/null; then
		rm -f "$mapf"
		echo "ci-last-full-run: cannot read scripts/lib/ci-groups.sh at $head_sha" >&2
		exit 3
	fi
	# shellcheck source=/dev/null
	legs="$(. "$mapf" && ci_legs)" || legs=""
	rm -f "$mapf"
fi
nlegs=0
for leg in $legs; do
	nlegs=$((nlegs + 1))
done
[ "$nlegs" -gt 0 ] || {
	echo "ci-last-full-run: empty leg list" >&2
	exit 3
}

now="${SKEIN_TEST_NOW:-$(date +%s)}"
case "$now" in
'' | *[!0-9]*)
	echo "ci-last-full-run: SKEIN_TEST_NOW is not epoch seconds" >&2
	exit 2
	;;
esac

# gh_bounded ARGS...: gh with a wall-clock bound (CI_GH_TIMEOUT_SECONDS, default
# 60). A hang or a timeout is a non-zero exit, which every caller maps to exit 3,
# so ci-plan.sh runs every group instead of the plan job stalling. Past the
# bound gh gets TERM, then KILL 2 s later, because the caller waits for it to
# exit and a gh that ignored TERM would hold the bound open. Pure bash: macOS
# has no timeout(1).
gh_bounded() {
	local limit="${CI_GH_TIMEOUT_SECONDS:-60}" dir outf pid wd rc
	# One private directory holds the output and the timeout marker, so the
	# marker is never a guessable name beside a file in a shared temp dir.
	dir="$(mktemp -d "${TMPDIR:-/tmp}/ci-last-full-run-gh.XXXXXX")" || return 1
	outf="$dir/out"
	gh "$@" >"$outf" &
	pid=$!
	(
		# The trap goes in before any sleep starts: a TERM from the caller in
		# between would otherwise kill this shell and orphan the sleep.
		sp=""
		trap '[ -z "$sp" ] || kill "$sp" 2>/dev/null; exit 0' TERM
		sleep "$limit" &
		sp=$!
		wait "$sp"
		# Recorded before the TERM: a gh that traps it and exits 0 must still
		# count as timed out.
		: >"$dir/expired"
		kill -TERM "$pid" 2>/dev/null || exit 0
		sleep 2 &
		sp=$!
		wait "$sp"
		kill -KILL "$pid" 2>/dev/null
	) >/dev/null 2>&1 &
	wd=$!
	{ wait "$pid"; } 2>/dev/null
	rc=$?
	kill "$wd" 2>/dev/null
	{ wait "$wd"; } 2>/dev/null
	if [ -e "$dir/expired" ]; then
		rc=124
	fi
	if [ "$rc" -eq 0 ]; then
		cat "$outf"
	else
		echo "ci-last-full-run: gh $1 $2 failed or exceeded ${limit}s" >&2
	fi
	rm -rf "$dir"
	return "$rc"
}

runs="$(gh_bounded run list --workflow ci.yml --all --commit "$sha" --limit 50 --json databaseId,status,conclusion,createdAt,headSha,event)" || {
	echo "ci-last-full-run: gh run list failed" >&2
	exit 3
}
# jq reads blank input as no input and exits 0, so blank output would pass as
# "no runs" below; only `[]` means that.
case "$runs" in
*[![:space:]]*) ;;
*)
	echo "ci-last-full-run: gh run list printed nothing" >&2
	exit 3
	;;
esac

# Newest first. Strict `< max_age` and `>= 0`: a run exactly at the limit or
# dated after the clock does not qualify.
ids="$(printf '%s' "$runs" | jq -r --arg sha "$sha" --arg cur "${GITHUB_RUN_ID:-}" \
	--argjson now "$now" --argjson max "$max_age" '
	if type != "array" then error("not a run list") else . end
	| [.[]
	 | select((.databaseId | tostring) != $cur)
	 | select(.event == "push" or .event == "schedule" or .event == "workflow_dispatch")
	 | select(.headSha == $sha)
	 | select(.conclusion == "success")
	 | select(($now - (.createdAt | fromdateiso8601)) as $age | $age >= 0 and $age < ($max * 86400))]
	| sort_by(.createdAt) | reverse | .[].databaseId')" || {
	echo "ci-last-full-run: cannot parse the run list" >&2
	exit 3
}

for id in $ids; do
	jobs="$(gh_bounded run view "$id" --json status,conclusion,jobs)" || {
		echo "ci-last-full-run: gh run view $id failed" >&2
		exit 3
	}
	# The run list is read before the jobs; a re-run started or finished red
	# in between shows only here, as the latest attempt's status and conclusion.
	latest_rc=0
	printf '%s' "$jobs" | jq -e '.status == "completed" and .conclusion == "success"' >/dev/null 2>&1 || latest_rc=$?
	case "$latest_rc" in
	0) ;;
	1) continue ;;
	*)
		echo "ci-last-full-run: cannot parse the run view of run $id" >&2
		exit 3
		;;
	esac
	ok=1
	for leg in $legs; do
		leg_rc=0
		printf '%s' "$jobs" | jq -e --arg n "group ($leg)" \
			'[.jobs[] | select(.name == $n)] | length > 0 and all(.conclusion == "success")' >/dev/null 2>&1 || leg_rc=$?
		case "$leg_rc" in
		0) ;;
		1)
			ok=0
			break
			;;
		*)
			echo "ci-last-full-run: cannot parse the job list of run $id" >&2
			exit 3
			;;
		esac
	done
	if [ "$ok" -eq 1 ]; then
		printf '%s\n' "$id"
		exit 0
	fi
done
echo "ci-last-full-run: no qualifying full run on $sha" >&2
exit 1
