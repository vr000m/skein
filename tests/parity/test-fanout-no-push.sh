#!/usr/bin/env bash
# test-fanout-no-push.sh — fan-out never pushes before the batched push gate.
#
# Owns POSITION and WORDING only, not counts (the per-file push counts belong to
# tests/parity/test-no-ungated-push.sh). Both mirrors:
#   - the worker prompt carries the "Do NOT run `git push`" prohibition and no
#     other push;
#   - the Phase 5 summary example says `local`, not `pushed`, and Phase 5 states
#     that options 1, 3 and 4 push nothing;
#   - Phase 6 states the merge path never pushes;
#   - every conductor push sits inside the "For option 2 (PRs)" paragraph, which
#     says `pushed` after its pushes;
#   - Phase 7 says unmerged `fanout/*` branches stay local after cleanup.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal text containing backticks, not expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
pass_count=0
fail_count=0

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

PUSH_RE='git( -C [^ ]+)? push'

# section FILE START_RE -> text from the first line matching START_RE up to
# (excluding) the next "### " heading.
section() {
	awk -v start="$2" '
		$0 ~ start && !on { on = 1; print; next }
		on && /^### / { exit }
		on { print }
	' "$1"
}

check_mirror() {
	local label="$1" dir="$2" prompt skill p5 p6 opt2 p7 total_push opt2_push non_prohibition
	prompt="$dir/agent-prompt.md"
	skill="$dir/SKILL.md"

	# Worker prompt: the prohibition is present and no other push mention exists.
	if grep -qF 'Do NOT run `git push`; commit on your branch only' "$prompt"; then
		pass "$label: worker prompt carries the git push prohibition"
	else
		fail "$label: worker prompt lacks the 'Do NOT run \`git push\`' prohibition"
	fi
	non_prohibition="$(grep -E "$PUSH_RE" "$prompt" | grep -vcF 'Do NOT run `git push`' || true)"
	if [[ "$non_prohibition" -eq 0 ]]; then
		pass "$label: worker prompt has no push outside the prohibition"
	else
		fail "$label: worker prompt has $non_prohibition push line(s) outside the prohibition"
	fi

	# Phase 5.
	p5="$(section "$skill" '^### Phase 5')"
	if [[ -z "$p5" ]]; then
		fail "$label: could not extract Phase 5"
	else
		if grep -qE "$PUSH_RE" <<<"$p5"; then
			fail "$label: Phase 5 still contains a push command"
		else
			pass "$label: Phase 5 contains no push command"
		fi
		if grep -qE ', local\)' <<<"$p5" && ! grep -qE ', pushed\)' <<<"$p5"; then
			pass "$label: Phase 5 summary example says local, not pushed"
		else
			fail "$label: Phase 5 summary example must say 'local' and not 'pushed'"
		fi
		if grep -qF 'Options 1, 3 and 4 push nothing' <<<"$p5"; then
			pass "$label: Phase 5 states options 1, 3 and 4 push nothing"
		else
			fail "$label: Phase 5 must state that options 1, 3 and 4 push nothing"
		fi
	fi

	# Phase 6 merge path + option-2 paragraph.
	p6="$(section "$skill" '^### Phase 6')"
	if grep -qF 'The merge path never pushes' <<<"$p6"; then
		pass "$label: Phase 6 states the merge path never pushes"
	else
		fail "$label: Phase 6 must state that the merge path never pushes"
	fi
	opt2="$(awk '/^For option 2 \(PRs\)/{on=1} on && /^### /{exit} on{print}' "$skill")"
	if [[ -z "$opt2" ]]; then
		fail "$label: could not extract the 'For option 2 (PRs)' paragraph"
	else
		total_push="$(grep -cE "$PUSH_RE" "$skill" || true)"
		opt2_push="$(grep -cE "$PUSH_RE" <<<"$opt2" || true)"
		if [[ "$opt2_push" -ge 1 && "$total_push" -eq "$opt2_push" ]]; then
			pass "$label: every conductor push sits inside the option-2 paragraph"
		else
			fail "$label: $total_push push line(s) in SKILL.md, only $opt2_push inside the option-2 paragraph"
		fi
		if grep -qF '`pushed`' <<<"$opt2"; then
			pass "$label: option-2 paragraph reports branches as pushed"
		else
			fail "$label: option-2 paragraph must say branches are reported as \`pushed\`"
		fi
	fi

	# Phase 7.
	p7="$(awk '/^### Phase 7/{on=1} on{print}' "$skill")"
	if grep -qF 'unmerged `fanout/*` branches' <<<"$p7"; then
		pass "$label: Phase 7 says unmerged fanout branches stay local"
	else
		fail "$label: Phase 7 must say unmerged \`fanout/*\` branches stay local"
	fi
}

check_mirror claude "$ROOT_DIR/plugins/skein/skills/fan-out"
check_mirror codex "$ROOT_DIR/plugins/skein-codex/skills/fan-out"

# Registration: this script must run under `just ci`.
if sed -n '/^parity-tests:/,/^$/p' "$ROOT_DIR/justfile" | grep -qF 'tests/parity/test-fanout-no-push.sh'; then
	pass "registered in justfile parity-tests"
else
	fail "tests/parity/test-fanout-no-push.sh is not registered in justfile parity-tests"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
