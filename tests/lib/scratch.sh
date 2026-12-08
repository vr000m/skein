#!/usr/bin/env bash

test_scratch() {
	local dir
	if ! dir="$(mktemp -d "$1")" || [[ "$dir" != /* || ! -d "$dir" || "$dir" -ef / ]]; then
		printf 'FAIL: could not allocate an absolute test scratch directory\n' >&2
		return 2
	fi
	printf '%s\n' "$dir"
}
