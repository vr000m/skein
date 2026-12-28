#!/usr/bin/env bash
# Per-mirror contract test for the review-marker lifecycle mask prose.
#
# The skills that describe the hash rule (conduct, review-plan, update-docs,
# dev-plan) and Pi's extension prompt must state the masked rule in every
# harness mirror, and the update-docs and dev-plan lifecycle carve-out must carry
# its defer and restore sentences. The old byte-faithful-only recipe sentence
# must be gone from every conduct mirror. The behaviour itself is model-executed
# prose, so this is a grep contract: the predicate, locator and digest it
# describes are tested in test-marker-mask.sh.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
MIRRORS=(plugins/skein plugins/skein-codex plugins/skein-pi)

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

# has <file> <fixed string> <label>
has() {
	if [[ ! -f "$SKILL_VIEW/$1" ]]; then
		fail "$3: missing file $1"
	elif grep -qF -- "$2" "$SKILL_VIEW/$1"; then
		pass "$3: $1"
	else
		fail "$3: $1 does not contain: $2"
	fi
}

# lacks <file> <fixed string> <label>
lacks() {
	if [[ ! -f "$SKILL_VIEW/$1" ]]; then
		fail "$3: missing file $1"
	elif grep -qF -- "$2" "$SKILL_VIEW/$1"; then
		fail "$3: $1 still contains: $2"
	else
		pass "$3: $1"
	fi
}

for mirror in "${MIRRORS[@]}"; do
	for skill in conduct review-plan update-docs dev-plan; do
		has "$mirror/skills/$skill/SKILL.md" "lifecycle mask" "masked rule stated"
	done
	lacks "$mirror/skills/conduct/SKILL.md" \
		"take the plan with the marker line and everything after it stripped" \
		"old byte-faithful-only recipe gone"
	for skill in update-docs dev-plan; do
		has "$mirror/skills/$skill/SKILL.md" "defer the whole edit" "defer sentence"
		has "$mirror/skills/$skill/SKILL.md" "restore the saved bytes" "restore sentence"
	done
	has "$mirror/skills/update-docs/SKILL.md" \
		"Both lines must exist even for a Status-only edit." "both lifecycle fields required"
	has "$mirror/skills/update-docs/SKILL.md" "mask_lifecycle=True" "masked lifecycle check"
	has "$mirror/skills/update-docs/SKILL.md" "mask_lifecycle=False" "exact promotion check"
	has "$mirror/skills/dev-plan/SKILL.md" \
		"add or convert the header line by hand, then re-sign" "repair missing fields before re-signing"
	lacks "$mirror/skills/review-plan/SKILL.md" \
		'hashes the bytes above it **verbatim**' "writer description applies the mask"
done

has "plugins/skein-pi/extension.ts" "lifecycle mask" "Pi extension prompt states the masked rule"

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
