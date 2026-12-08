#!/usr/bin/env bash
# Self-test for tests/release/lib.sh: deterministic builds, committed template
# blob resolvable via `git cat-file`, and recorded peeled SHAs match the builder.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RELEASE_FIXTURES_DIR="${RELEASE_FIXTURES_DIR:-$HERE/fixtures}"
# shellcheck source=tests/release/lib.sh
. "${RELEASE_TEST_LIB:-$HERE/lib.sh}"
test_clean_git_env

TMP="$(release_test_scratch "${TMPDIR:-/tmp}/skein-release-lib.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
physical_tmp="$(cd -P "$TMP" && pwd -P)" && [[ "$physical_tmp" == /* && -d "$physical_tmp" ]] || exit 2
TMP="$physical_tmp"

fail=0
check() {
	if [[ "$2" == "$3" ]]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1 (got '$2', want '$3')" >&2
		fail=1
	fi
}

# Every release-repo fixture case (one with a CHANGELOG.md, buildable via
# release_build_repo) is listed here explicitly — not auto-globbed, since
# fixtures/ also holds non-repo fixtures (invalid/, presence/) that would
# break release_build_repo if picked up. Add new release-repo fixture names
# to this list so they get the same determinism + blob-identity coverage
# without a second, parallel harness.
for case_name in templated untemplated none-label; do
	release_build_repo "$case_name" "$TMP/$case_name.a"
	release_build_repo "$case_name" "$TMP/$case_name.b"
	head_a="$(git -C "$TMP/$case_name.a" rev-parse HEAD)"
	head_b="$(git -C "$TMP/$case_name.b" rev-parse HEAD)"
	check "$case_name: two builds yield the same HEAD SHA" "$head_a" "$head_b"
	check "$case_name: SHA-1 object format" "${#head_a}" "40"

	if [[ -f "$HERE/fixtures/$case_name/.release-template.json" ]]; then
		blob="$(cat "$HERE/fixtures/$case_name/template-blob-sha.txt")"
		check "$case_name: marker blob SHA resolves via git cat-file" \
			"$(git -C "$TMP/$case_name.a" cat-file -t "$blob")" "blob"
		check "$case_name: template blob is addressed at HEAD" \
			"$(git -C "$TMP/$case_name.a" rev-parse "HEAD:.release-template.json")" "$blob"
	else
		check "$case_name: no template at HEAD" \
			"$(git -C "$TMP/$case_name.a" ls-tree HEAD -- .release-template.json)" ""
	fi
done

# Recorded peeled commits (static fixture) must equal what the builder emits.
recorded="$(jq -r '[.[]] | unique | join(" ")' "$HERE/fixtures/templated/peeled-commits.json")"
built="$(release_peeled_commits "$TMP/templated.a" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
check "templated: peeled-commits.json matches the builder" "$recorded" "$built"

# Opt-in release-preflight profiles (release_build_preflight_repo), listed
# explicitly like the cases above. These carry manifests, tags and a lockfile,
# so they get their own loop and never touch release_build_repo's recorded SHAs.
for profile in bare ok lock; do
	release_build_preflight_repo "$profile" "$TMP/pf-$profile.a"
	release_build_preflight_repo "$profile" "$TMP/pf-$profile.b"
	head_a="$(git -C "$TMP/pf-$profile.a" rev-parse HEAD)"
	head_b="$(git -C "$TMP/pf-$profile.b" rev-parse HEAD)"
	check "preflight $profile: two builds yield the same HEAD SHA" "$head_a" "$head_b"
	check "preflight $profile: SHA-1 object format" "${#head_a}" "40"
	check "preflight $profile: tags are deterministic" \
		"$(git -C "$TMP/pf-$profile.a" tag -l | tr '\n' ' ')" "$(git -C "$TMP/pf-$profile.b" tag -l | tr '\n' ' ')"
done
check "preflight bare: no manifest at HEAD" \
	"$(git -C "$TMP/pf-bare.a" ls-tree -r --name-only HEAD | tr '\n' ' ')" "CHANGELOG.md "
check "preflight ok: three manifests, pyproject.toml, no lockfile" \
	"$(git -C "$TMP/pf-ok.a" ls-tree -r --name-only HEAD | tr '\n' ' ')" \
	".claude-plugin/plugin.json CHANGELOG.md plugins/demo/.claude-plugin/plugin.json plugins/demo/.codex-plugin/plugin.json pyproject.toml "
check "preflight lock: uv.lock tracked at HEAD" \
	"$(git -C "$TMP/pf-lock.a" cat-file -t HEAD:uv.lock)" "blob"
check "preflight lock: v1.2.2 tags the first commit, HEAD is the second" \
	"$(git -C "$TMP/pf-lock.a" rev-parse v1.2.2) $(git -C "$TMP/pf-lock.a" rev-list --count HEAD)" \
	"$(git -C "$TMP/pf-lock.a" rev-list --max-parents=0 HEAD) 2"
check "preflight lock: HEAD manifests are at 1.2.3" \
	"$(git -C "$TMP/pf-lock.a" show HEAD:.claude-plugin/plugin.json | jq -r .version)" "1.2.3"

hooks="$TMP/hooks"
hook_marker="$TMP/hook-ran"
hostile_config="$TMP/hostile.gitconfig"
mkdir "$hooks"
cat >"$hooks/post-commit" <<'EOF'
#!/bin/sh
: >"$HOOK_MARKER"
EOF
chmod +x "$hooks/post-commit"
git config --file "$hostile_config" core.hooksPath "$hooks"
git config --file "$hostile_config" commit.gpgsign true
git config --file "$hostile_config" tag.gpgsign true
printf 'direct commit fixture\n' >"$TMP/pf-bare.a/direct.txt"
git -C "$TMP/pf-bare.a" add direct.txt
for origin in global system command local; do
	hook_rc=0
	(
		export HOOK_MARKER="$hook_marker"
		case "$origin" in
		global)
			release_git_env
			GIT_CONFIG_GLOBAL="$hostile_config" release_commit "$TMP/pf-bare.a" "direct fixture commit" "2026-03-02T00:00:00Z"
			;;
		system)
			GIT_CONFIG_NOSYSTEM=0 GIT_CONFIG_SYSTEM="$hostile_config" \
				release_build_preflight_repo lock "$TMP/hostile-$origin"
			;;
		command)
			GIT_CONFIG_GLOBAL="$hostile_config" GIT_CONFIG_COUNT=2 \
				GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$hooks" \
				GIT_CONFIG_KEY_1=tag.gpgsign GIT_CONFIG_VALUE_1=true \
				release_build_preflight_repo lock "$TMP/hostile-$origin"
			;;
		local)
			release_build_preflight_repo bare "$TMP/hostile-$origin"
			git -C "$TMP/hostile-$origin" config core.hooksPath "$hooks"
			git -C "$TMP/hostile-$origin" config commit.gpgsign true
			git -C "$TMP/hostile-$origin" config tag.gpgsign true
			release_pf_write "$TMP/hostile-$origin" local.txt "local config fixture"
			release_pf_commit "$TMP/hostile-$origin" "local fixture commit" || exit 1
			release_pf_tag "$TMP/hostile-$origin" v1.2.3
			;;
		esac
	) >"$TMP/hostile.log" 2>&1 || hook_rc=$?
	hook_state=untouched
	if [[ -e "$hook_marker" ]]; then
		hook_state=ran
		rm -f -- "$hook_marker"
	fi
	check "fixture config isolation ($origin): hook" "$hook_state" untouched
	check "fixture config isolation ($origin): build" "$hook_rc" 0
done

git_settings=(GIT_DIR GIT_PREFIX GIT_INDEX_FILE GIT_CEILING_DIRECTORIES GIT_NAMESPACE
	GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
	GIT_SHALLOW_FILE GIT_ATTR_SOURCE GIT_TRACE2_EVENT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
	GIT_SSH_COMMAND GIT_ASKPASS GIT_FUTURE_READ_SETTING)
git_injections=()
for setting in "${git_settings[@]}"; do
	git_injections+=("$setting=inherited")
	scrubbed="$(
		printf -v "$setting" '%s' inherited
		export "${setting?}"
		test_clean_git_env
		printf '%s' "${!setting-unset}"
	)"
	check "fixture Git environment scrub ($setting)" "$scrubbed" unset
done
product="$HERE/../../plugins/skein-codex/skills/release/lib/release-preflight.sh"
cat >"$TMP/git-probe" <<'EOF'
#!/bin/bash
for name in $TEST_GIT_SETTINGS; do
	if [[ "$name" == GIT_TRACE2_EVENT ]]; then
		[[ "${!name}" == 0 ]] || exit 91
	else
		[[ -z "${!name+x}" ]] || exit 91
	fi
done
exec "$TEST_REAL_GIT" "$@"
EOF
chmod +x "$TMP/git-probe"
product_rc=0
env -i HOME="$TMP" PATH="$PATH" RELEASE_GIT="$TMP/git-probe" \
	TEST_GIT_SETTINGS="${git_settings[*]}" TEST_REAL_GIT="$(command -v git)" "${git_injections[@]}" \
	"$product" --site step4-manifest --repo "$TMP/pf-bare.a" --head-sha "$(git -C "$TMP/pf-bare.a" rev-parse HEAD)" --version 1.2.3 \
	>"$TMP/product.json" 2>"$TMP/product.stderr" || product_rc=$?
check 'product scrubs the Git namespace at the pinned executable' "$product_rc" 0
if ((product_rc != 0)); then
	cat "$TMP/product.stderr" >&2
fi
config_scrubbed="$(
	export GIT_CONFIG_GLOBAL="$hostile_config" GIT_CONFIG_SYSTEM="$hostile_config" GIT_CONFIG_NOSYSTEM=0
	export GIT_CONFIG_COUNT=1 GIT_CONFIG_PARAMETERS=hostile
	test_clean_git_env
	printf '%s\n' "$GIT_CONFIG_GLOBAL:$GIT_CONFIG_SYSTEM:$GIT_CONFIG_NOSYSTEM:${GIT_CONFIG_COUNT-unset}:${GIT_CONFIG_PARAMETERS-unset}"
)"
check 'fixture Git config scrub' "$config_scrubbed" /dev/null:/dev/null:1:unset:unset
local_pin="$(
	GIT_TEST_LOCAL_PIN=fixture
	test_clean_git_env
	printf '%s' "${GIT_TEST_LOCAL_PIN-unset}"
)"
check 'fixture Git scrub preserves unexported variables' "$local_pin" fixture

neutral_rc=0
# shellcheck disable=SC2016 # The child shell expands the library path.
env -u RELEASE_FIXTURES_DIR bash -c '
	. "$1"
	[[ -z "${RELEASE_FIXTURES_DIR+x}" ]] && ! declare -F release_build_repo &&
		declare -F test_clean_git_env test_git >/dev/null
' bash "$HERE/../lib/git-env.sh" || neutral_rc=$?
check 'Git helper loads without release fixtures' "$neutral_rc" 0

# Simulate hook Git state with a disposable caller and an alternate index.
caller="$TMP/untemplated.a"
caller_head="$(git -C "$caller" rev-parse HEAD)"
caller_index="$TMP/caller.index"
for builder in release_build_repo release_build_preflight_repo release_pf_commit; do
	for origin in index index-and-repo; do
		dest="$TMP/$builder-$origin"
		case "$builder" in
		release_build_repo) args=(templated "$dest") ;;
		release_build_preflight_repo) args=(lock "$dest") ;;
		release_pf_commit)
			release_build_preflight_repo bare "$dest"
			printf 'new fixture file\n' >"$dest/added.txt"
			args=("$dest" "add fixture file")
			;;
		esac
		cp "$caller/.git/index" "$caller_index"
		rc=0
		if [[ "$origin" == index ]]; then
			GIT_INDEX_FILE="$caller_index" "$builder" "${args[@]}" >"$TMP/inherited.log" 2>&1 || rc=$?
		else
			GIT_INDEX_FILE="$caller_index" GIT_DIR="$caller/.git" GIT_WORK_TREE="$caller" \
				"$builder" "${args[@]}" >"$TMP/inherited.log" 2>&1 || rc=$?
		fi
		index_state=changed
		cmp -s "$caller_index" "$caller/.git/index" && index_state=unchanged
		check "$builder ($origin): caller index untouched" "$index_state" unchanged
		check "$builder ($origin): caller HEAD untouched" "$(git -C "$caller" rev-parse HEAD)" "$caller_head"
		check "$builder ($origin): built fixture" "$rc" 0
	done
done

if [[ -z "${RELEASE_TEST_LIB:-}" ]]; then
	for mutation in hooks locations; do
		case "$mutation" in
		hooks)
			program='{ sub(/ -c core.hooksPath=\/dev\/null/, "") } { print }'
			want='FAIL: fixture config isolation (local): hook'
			;;
		locations)
			program='{ sub(/compgen -e GIT_/, "printf \047%s\\n\047 GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE") } { print }'
			want='FAIL: fixture Git environment scrub (GIT_ICASE_PATHSPECS)'
			;;
		esac
		mutated_lib="$TMP/$mutation/release/lib.sh"
		mkdir -p "$TMP/$mutation/release" "$TMP/$mutation/lib"
		cp "$HERE/lib.sh" "$mutated_lib"
		awk "$program" "$HERE/../lib/git-env.sh" >"$TMP/$mutation/lib/git-env.sh"
		test_rc=0
		RELEASE_TEST_LIB="$mutated_lib" bash "${BASH_SOURCE[0]}" >"$TMP/$mutation.log" 2>&1 || test_rc=$?
		check "fixture isolation mutation ($mutation): exit" "$test_rc" 1
		check "fixture isolation mutation ($mutation): detected" "$(grep -Fc "$want" "$TMP/$mutation.log")" 1
	done
fi

exit "$fail"
