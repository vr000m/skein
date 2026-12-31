#!/usr/bin/env bash
# ci-groups.sh — the CI group map. Sourced, never executed; pure bash (no
# `just`, no `jq`), because the `plan` job has neither on its PATH.
#
# The map is the single source for the CI matrix legs, `just ci-group NAME` and
# the owner lookup. `ci:` in the justfile stays hand-written and
# scripts/check-ci-coverage.sh proves it equal to this map in both directions.
# The map holds no path globs: path selection lives only in ci-select.sh.
#
# Group names are stable identifiers (they become job names `group (<name>)`).
# An `extra` group is CI-only: its recipes are not reachable from `ci:` and it
# runs under SKEIN_CI_PY_EXTRA. An `always_on` group is in every selection.
# bash 3.2 compatible: nothing newer than bash 3.2 syntax.

# Every leg, one per line: the regular groups in order, then the extra ones.
ci_legs() {
	printf '%s\n' core parity-release parity gauntlet-a gauntlet-b gauntlet-c pytest docs py313
}

ci_group_exists() {
	local leg
	[ -n "${1:-}" ] || return 1
	for leg in $(ci_legs); do
		[ "$leg" = "$1" ] && return 0
	done
	return 1
}

# Recipes of one group, one per line. A group lists an aggregate or its leaves,
# never both. Shards are balanced on the Ubuntu timings in
# tests/ci/fixtures/timings.txt: tests/release/test-scripts.sh alone takes
# about ten minutes, so parity-release holds only the slow-leaning release
# recipe; the release preflight test runs in the lightest regular group, pytest.
# `docs` holds every test that reads a file ci-select.sh treats as docs-only.
ci_group_recipes() {
	case "${1:-}" in
	core) printf '%s\n' lint check-sync check-decisions check-plan-vocabulary check-trunk-snippet-parity release-baseline-check check-ci-coverage ;;
	parity-release) printf '%s\n' parity-tests-release ;;
	parity) printf '%s\n' parity-tests-scripts parity-tests-pytest lens-tests reconciliation-tests ci-tests ;;
	gauntlet-a) printf '%s\n' gauntlet-tests-a pi-tests ;;
	gauntlet-b) printf '%s\n' gauntlet-tests-b ;;
	gauntlet-c) printf '%s\n' gauntlet-tests-c ;;
	pytest) printf '%s\n' pytest-tests parity-tests-release-preflight ;;
	docs) printf '%s\n' docs-tests plugin-tests site-tests ;;
	py313) printf '%s\n' pytest-py313-tests ;;
	*) return 1 ;;
	esac
}

ci_group_always_on() {
	[ "${1:-}" = core ]
}

ci_group_extra() {
	[ "${1:-}" = py313 ]
}

# The first group that lists RECIPE; non-zero when none does.
ci_group_owning() {
	local leg recipe
	for leg in $(ci_legs); do
		for recipe in $(ci_group_recipes "$leg"); do
			if [ "$recipe" = "${1:-}" ]; then
				printf '%s\n' "$leg"
				return 0
			fi
		done
	done
	return 1
}

# Aggregates whose direct dependencies are shards. test_manifests.sh, the
# pre-split fixtures and the shard-union test all read this one list.
ci_sharded_aggregates() {
	printf '%s\n' parity-tests gauntlet-tests
}
