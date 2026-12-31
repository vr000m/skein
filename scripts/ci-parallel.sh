#!/usr/bin/env bash
# ci-parallel.sh [GROUP...] — run CI groups side by side on this machine, as the
# CI matrix does on separate runners: one `just ci-group <name>` per group, each
# with its own log and its own TMPDIR. With no arguments it runs every group
# except the CI-only `extra` ones, which check-ci-coverage.sh proves is the same
# set of recipes as `just ci`. A named extra group (py313) is run.
#
# Every group runs to its end even when another fails (CI has fail-fast off).
# The logs are kept, and their directory printed, only when a group fails.
# Exit: 0 all passed, 1 a group failed, 2 bad invocation or no scratch space,
# 129/130/143 on HUP/INT/TERM, after stopping every group's process group.
# bash 3.2 compatible.
# shellcheck disable=SC1091  # sourced libs are inputs of lint-scripts
set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
. scripts/lib/ci-tools.sh
. scripts/lib/ci-groups.sh
ci_refuse_just_env ci-parallel || exit 2

names=()
if [ "$#" -eq 0 ]; then
	for name in $(ci_legs); do
		if ! ci_group_extra "$name"; then names+=("$name"); fi
	done
else
	seen=" "
	for name in "$@"; do
		if ! ci_group_exists "$name"; then
			echo "ci-parallel: unknown group '$name'" >&2
			exit 2
		fi
		case "$seen" in *" $name "*) continue ;; esac
		seen="$seen$name "
		names+=("$name")
	done
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/ci-parallel.XXXXXX")" || {
	echo "ci-parallel: cannot create a scratch directory" >&2
	exit 2
}
pids=()

# shellcheck disable=SC2329  # called from the traps below
stop() {
	trap '' HUP INT TERM
	local pid
	for pid in ${pids[@]+"${pids[@]}"}; do
		kill -TERM -- "-$pid" 2>/dev/null || true
	done
	wait 2>/dev/null || true
	echo "ci-parallel: stopped; logs in $work" >&2
	exit "$1"
}
trap 'stop 129' HUP
trap 'stop 130' INT
trap 'stop 143' TERM

run_group() {
	local name="$1" start=$SECONDS rc=0
	mkdir "$work/$name.tmp"
	# No bytecode: a .pyc being renamed into plugins/ or scripts/ by one group
	# fails a `cp -R` of that tree in another.
	TMPDIR="$work/$name.tmp" PYTHONDONTWRITEBYTECODE=1 \
		just ci-group "$name" >"$work/$name.log" 2>&1 </dev/null || rc=$?
	if [ "$rc" -eq 0 ]; then
		echo "ci-parallel: PASS $name ($((SECONDS - start))s)"
	else
		echo "ci-parallel: FAIL $name ($((SECONDS - start))s, exit $rc)"
	fi
	return "$rc"
}

echo "ci-parallel: running ${names[*]}; logs in $work"
# Job control gives each group its own process group, so stop() reaches the
# whole tree under it.
set -m
for name in "${names[@]}"; do
	run_group "$name" &
	pids+=("$!")
done
set +m

failed=()
i=0
for name in "${names[@]}"; do
	wait "${pids[$i]}" || failed+=("$name")
	i=$((i + 1))
done

if [ "${#failed[@]}" -eq 0 ]; then
	# A leftover the tests made read-only must not turn a green run red.
	rm -rf "$work" 2>/dev/null || echo "ci-parallel: could not remove $work" >&2
	echo "ci-parallel: all ${#names[@]} groups passed in ${SECONDS}s"
	exit 0
fi
for name in "${failed[@]}"; do
	echo "--- $name: last 40 lines of $work/$name.log"
	tail -n 40 "$work/$name.log" || true
done
echo "ci-parallel: failed: ${failed[*]} (${SECONDS}s); logs in $work" >&2
exit 1
