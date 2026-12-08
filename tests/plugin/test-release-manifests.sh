#!/usr/bin/env bash
# Release-readiness contract for the two skein plugin manifests and the docs
# that describe the release preflight.
#
# 1. Both plugin manifests exist and carry a string `version`.
# 2. The two versions are equal (a release bumps both; v0.2.1 missed one).
# 3. A negative self-check proves the comparison can fail: a scratch copy with
#    differing versions must be rejected.
# 4. AGENTS.md, README.md, CHANGELOG.md and site/graph.json each mention the
#    release preflight.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

CLAUDE_PLUGIN="plugins/skein/.claude-plugin/plugin.json"
CODEX_PLUGIN="plugins/skein-codex/.codex-plugin/plugin.json"

pass_count=0
fail_count=0
pass() {
	echo "PASS: $*"
	pass_count=$((pass_count + 1))
}
fail() {
	echo "FAIL: $*" >&2
	fail_count=$((fail_count + 1))
}

command -v jq >/dev/null 2>&1 || {
	echo "FAIL: jq is required for this test" >&2
	exit 1
}

# manifest_versions_match <root>: succeed when both manifests under <root> exist,
# carry a string .version, and the two versions are equal. Prints the reason to
# stderr on failure.
manifest_versions_match() {
	local root="$1" m claude codex
	for m in "$CLAUDE_PLUGIN" "$CODEX_PLUGIN"; do
		if [[ ! -f "$root/$m" ]]; then
			echo "missing manifest: $m" >&2
			return 1
		fi
		if [[ "$(jq -r '.version | type' "$root/$m" 2>/dev/null)" != "string" ]]; then
			echo "$m has no string .version" >&2
			return 1
		fi
	done
	claude="$(jq -c '.version' "$root/$CLAUDE_PLUGIN")" || return 1
	codex="$(jq -c '.version' "$root/$CODEX_PLUGIN")" || return 1
	if [[ "$claude" != "$codex" ]]; then
		echo "version mismatch: $CLAUDE_PLUGIN=$claude $CODEX_PLUGIN=$codex" >&2
		return 1
	fi
}

# --- 1 + 2. Real manifests ---------------------------------------------------
if err="$(manifest_versions_match "$ROOT_DIR" 2>&1)"; then
	pass "both plugin manifests carry the same version ($(jq -r '.version' "$ROOT_DIR/$CLAUDE_PLUGIN"))"
else
	fail "$err"
fi

# --- 3. Negative self-check --------------------------------------------------
if ! scratch="$(mktemp -d "${TMPDIR:-/tmp}/skein-manifests.XXXXXX")" ||
	[[ "$scratch" != /* || ! -d "$scratch" || "$scratch" -ef / ]]; then
	printf 'FAIL: could not allocate an absolute manifest test scratch directory\n' >&2
	exit 2
fi
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/$(dirname "$CLAUDE_PLUGIN")" "$scratch/$(dirname "$CODEX_PLUGIN")" || exit 2
cp "$ROOT_DIR/$CLAUDE_PLUGIN" "$scratch/$CLAUDE_PLUGIN"
jq '.version = "0.0.0-mismatch"' "$ROOT_DIR/$CODEX_PLUGIN" >"$scratch/$CODEX_PLUGIN"
if manifest_versions_match "$scratch" 2>/dev/null; then
	fail "self-check: differing versions were accepted"
else
	pass "self-check: differing versions are rejected"
fi

jq '.version += "\n"' "$ROOT_DIR/$CLAUDE_PLUGIN" >"$scratch/$CODEX_PLUGIN"
if manifest_versions_match "$scratch" 2>/dev/null; then
	fail "self-check: versions differing by a trailing newline were accepted"
else
	pass "self-check: versions differing by a trailing newline are rejected"
fi

jq 'del(.version)' "$ROOT_DIR/$CODEX_PLUGIN" >"$scratch/$CODEX_PLUGIN"
if manifest_versions_match "$scratch" 2>/dev/null; then
	fail "self-check: a manifest without .version was accepted"
else
	pass "self-check: a manifest without .version is rejected"
fi

rm -f "$scratch/$CODEX_PLUGIN"
if manifest_versions_match "$scratch" 2>/dev/null; then
	fail "self-check: a missing manifest was accepted"
else
	pass "self-check: a missing manifest is rejected"
fi

# --- 4. Docs mention the release preflight -----------------------------------
# AGENTS.md already says "executable preflight" for the Codex lib launch, so the
# Markdown docs are pinned on the mode's slash command; graph.json had no
# "preflight" text before this feature.
for doc in AGENTS.md README.md CHANGELOG.md site/graph.json; do
	needle="/release preflight"
	[[ "$doc" == site/graph.json ]] && needle="preflight"
	if [[ ! -f "$ROOT_DIR/$doc" ]]; then
		fail "missing file $doc"
	elif grep -qF -- "$needle" "$ROOT_DIR/$doc"; then
		pass "$doc mentions the release preflight"
	else
		fail "$doc does not mention the release preflight"
	fi
done

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
