#!/usr/bin/env bash
# Deterministic git-state builder for the release-skill fixture tests
# (docs/dev_plans/20260917-refactor-release-skill-structure.md).
# Static inputs live in
# tests/release/fixtures/; this builds git state only where a script genuinely
# needs it, in a caller-supplied empty directory. Nothing under tests/ ever
# carries a nested .git.
#
# Determinism: no ambient git config, fixed identity and dates, SHA-1 object
# format, fixed branch name, signing off. Two builds of the same case yield the
# same HEAD SHA (asserted by tests/release/test-lib.sh).

RELEASE_FIXTURES_DIR="${RELEASE_FIXTURES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures}"

release_test_scratch() {
	local dir
	if ! dir="$(mktemp -d "$1")" || [[ "$dir" != /* || ! -d "$dir" || "$dir" -ef / ]]; then
		printf 'FAIL: could not allocate an absolute release test scratch directory\n' >&2
		return 2
	fi
	printf '%s\n' "$dir"
}

release_test_clean_git_env() {
	unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
		GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_PREFIX GIT_CEILING_DIRECTORIES \
		GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS \
		GIT_TEMPLATE_DIR
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
}

release_test_git() {
	local executable="$1"
	shift
	"$executable" -c core.hooksPath=/dev/null -c commit.gpgsign=false -c tag.gpgsign=false "$@"
}

release_git_env() {
	release_test_clean_git_env
	export GIT_AUTHOR_NAME="Release Fixture"
	export GIT_AUTHOR_EMAIL="fixture@example.invalid"
	export GIT_COMMITTER_NAME="Release Fixture"
	export GIT_COMMITTER_EMAIL="fixture@example.invalid"
}

# release_commit <repo> <message> <iso-date>
release_commit() (
	release_test_clean_git_env
	[[ "$1" == /* && -d "$1" && ! "$1" -ef / ]] || return 2
	GIT_AUTHOR_DATE="$3" GIT_COMMITTER_DATE="$3" \
		release_test_git git -C "$1" commit -q --no-verify -m "$2"
)

# release_build_repo <case-name> <empty-dest-dir>
# <case-name> is any directory under fixtures/ (e.g. templated, untemplated,
# none-label). Commit 1 carries CHANGELOG.md (+ .release-template.json when
# the fixture has one); commit 2 adds NOTES.md. Prints nothing; HEAD is
# commit 2.
release_build_repo() {
	local case_name="$1" dest="$2" src
	[[ "$dest" == /* && ! "$dest" -ef / ]] || return 2
	src="$RELEASE_FIXTURES_DIR/$case_name"
	[[ -d "$src" ]] || {
		echo "unknown fixture case: $case_name" >&2
		return 2
	}
	(
		release_git_env
		release_test_git git init -q --object-format=sha1 -b main "$dest" || exit 1
		cp "$src/CHANGELOG.md" "$dest/CHANGELOG.md"
		git -C "$dest" add CHANGELOG.md
		if [[ -f "$src/.release-template.json" ]]; then
			cp "$src/.release-template.json" "$dest/.release-template.json"
			git -C "$dest" add .release-template.json
		fi
		release_commit "$dest" "release fixture: commit 1" "2026-01-01T00:00:00Z" || exit 1
		printf 'notes\n' >"$dest/NOTES.md"
		git -C "$dest" add NOTES.md
		release_commit "$dest" "release fixture: commit 2" "2026-02-01T00:00:00Z" || exit 1
	)
}

# release_peeled_commits <repo> : prints `<commit1> <commit2>` (oldest first).
release_peeled_commits() (
	release_test_clean_git_env
	git -C "$1" rev-list --reverse HEAD | tr '\n' ' ' | sed 's/ $//'
	echo
)

# --- opt-in release-preflight.sh fixtures ---
#
# release_build_preflight_repo <profile> <empty-dest-dir> builds a repo with
# version manifests, local tags and (per profile) a tracked uv.lock. Manifest
# bodies are generated here, not stored under fixtures/, so no stray
# plugin.json lives in the skein tree. The CHANGELOG is the static
# fixtures/preflight/CHANGELOG.md. Profiles:
#   bare  one commit: CHANGELOG.md only (no manifest, no lockfile, no tag)
#   ok    one commit: CHANGELOG.md, pyproject.toml and the three discoverable
#         manifests at 1.2.3 (.claude-plugin/plugin.json,
#         plugins/demo/.claude-plugin/plugin.json,
#         plugins/demo/.codex-plugin/plugin.json); no lockfile, no tag
#   lock  two commits: 1.2.2 (manifests, pyproject.toml, uv.lock; lightweight
#         tag v1.2.2), then the manifests bumped to 1.2.3. HEAD is the second.
# Helpers below add variations on top of a built profile; every commit takes a
# date derived from its position, so two builds of the same recipe yield the
# same HEAD SHA.

# release_pf_write <repo> <path> <content> : write content verbatim (printf %s).
release_pf_write() {
	[[ "$1" == /* && -d "$1" && ! "$1" -ef / ]] || return 2
	mkdir -p "$(dirname "$1/$2")" && printf '%s' "$3" >"$1/$2"
}

# release_pf_manifest_body <version> : the generated manifest body.
release_pf_manifest_body() {
	printf '{\n  "name": "demo",\n  "version": "%s"\n}\n' "$1"
}

# release_pf_set_versions <repo> <version> : (re)write the three manifests.
release_pf_set_versions() {
	local p
	for p in .claude-plugin/plugin.json plugins/demo/.claude-plugin/plugin.json plugins/demo/.codex-plugin/plugin.json; do
		release_pf_write "$1" "$p" "$(release_pf_manifest_body "$2")
"
	done
}

# release_pf_commit <repo> <message> : stage every worktree change and commit
# with a date from the commit count (deterministic, strictly increasing).
release_pf_commit() {
	[[ "$1" == /* && -d "$1" && ! "$1" -ef / ]] || return 2
	(
		release_git_env
		local n date
		n="$(git -C "$1" rev-list --count HEAD 2>/dev/null || echo 0)"
		printf -v date '2026-03-%02dT00:00:00Z' "$((n + 1))"
		# Explicit paths only: new and changed files, then tracked deletions.
		(cd "$1" && find . -path ./.git -prune -o \( -type f -o -type l \) -print0 | xargs -0 git add -f --) || exit 1
		git -C "$1" add -u >/dev/null 2>&1 || exit 1
		release_commit "$1" "$2" "$date"
	)
}

# release_pf_tag <repo> <tag> [rev] : lightweight tag (default HEAD).
release_pf_tag() {
	[[ "$1" == /* && -d "$1" && ! "$1" -ef / ]] || return 2
	(
		release_git_env
		release_test_git git -C "$1" tag "$2" "${3:-HEAD}"
	)
}

release_build_preflight_repo() {
	local profile="$1" dest="$2"
	[[ "$dest" == /* && ! "$dest" -ef / ]] || return 2
	(
		release_git_env
		release_test_git git init -q --object-format=sha1 -b main "$dest" || exit 1
		cp "$RELEASE_FIXTURES_DIR/preflight/CHANGELOG.md" "$dest/CHANGELOG.md" || exit 1
		case "$profile" in
		bare) release_pf_commit "$dest" "preflight fixture: bare" ;;
		ok)
			release_pf_set_versions "$dest" 1.2.3
			release_pf_write "$dest" pyproject.toml $'[project]\nname = "demo"\n'
			release_pf_commit "$dest" "preflight fixture: ok"
			;;
		lock)
			release_pf_set_versions "$dest" 1.2.2
			release_pf_write "$dest" pyproject.toml $'[project]\nname = "demo"\n'
			release_pf_write "$dest" uv.lock $'version = 1\n'
			release_pf_commit "$dest" "preflight fixture: lock 1.2.2" || exit 1
			release_pf_tag "$dest" v1.2.2 || exit 1
			release_pf_set_versions "$dest" 1.2.3
			release_pf_commit "$dest" "preflight fixture: lock 1.2.3"
			;;
		*)
			echo "unknown preflight profile: $profile" >&2
			exit 2
			;;
		esac
	)
}
