#!/usr/bin/env bash
# Self-test for tests/release/lib.sh: deterministic builds, committed template
# blob resolvable via `git cat-file`, and recorded peeled SHAs match the builder.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/release/lib.sh
. "$HERE/lib.sh"
release_unset_git_locations

TMP="$(release_test_scratch "${TMPDIR:-/tmp}/skein-release-lib.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT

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

exit "$fail"
