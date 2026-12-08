#!/usr/bin/env bash
# Git isolation for scratch repositories in shell tests.

release_test_clean_git_env() {
	local git_setting
	while IFS= read -r git_setting; do
		unset "$git_setting"
	done < <(compgen -e GIT_)
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
}

release_test_git() {
	local executable="$1"
	shift
	"$executable" -c core.hooksPath=/dev/null -c commit.gpgsign=false -c tag.gpgsign=false "$@"
}
