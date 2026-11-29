#!/usr/bin/env bash
# test-fanout-no-push.sh — fan-out never pushes before the batched push gate.
#
# Owns fan-out POSITION and WORDING, not counts (the per-file push counts belong
# to tests/parity/test-no-ungated-push.sh). A push is PUSH_RE, counted after
# join_lines joins continuation lines, and the option-2 region is
# option2_region, all from tests/parity/push-lib.sh. Both mirrors:
#   - position: the worker prompt has no push outside the "Do NOT run
#     `git push`" prohibition; Phase 5 has no push; every SKILL.md push sits
#     inside the option-2 region (its paragraph and the code blocks it
#     introduces, not the text after them);
#   - wording: the worker prompt carries the prohibition; the Phase 5 summary
#     example says `local`, not `pushed`, and Phase 5 states that options 1, 3
#     and 4 push nothing; Phase 6 states the merge path never pushes; the option-2
#     region says `pushed`; Phase 7 says unmerged `fanout/*` branches stay local.
# Position mutants run against scratch copies and must each fail naming the rule.
# Also checks that just ci runs each mirror's whole fan-out pytest directory.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal text containing backticks, not expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# shellcheck source=tests/parity/push-lib.sh
. "$ROOT_DIR/tests/parity/push-lib.sh"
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

PROHIBITION='Do NOT run `git push`'

# section FILE START_RE -> text from the first line matching START_RE up to
# (excluding) the next "### " heading.
section() {
	awk -v start="$2" '
		$0 ~ start && !on { on = 1; print; next }
		on && /^### / { exit }
		on { print }
	' "$1"
}

# count_pushes -> push occurrences on stdin, after continuation lines are joined
# so a command split across lines counts where it starts.
count_pushes() {
	{ join_lines | grep -oE "$PUSH_RE" || true; } | wc -l | tr -d ' '
}

# position_violations DIR -> one "VIOLATION [rule] detail" line per breach in
# the fan-out skill directory DIR; exit status 1 when any were printed.
position_violations() {
	local dir="$1" found=0 stray total opt2
	stray="$({ join_lines <"$dir/agent-prompt.md" | grep -vF "$PROHIBITION" || true; } | count_pushes)"
	if [[ "$stray" -ne 0 ]]; then
		echo "VIOLATION [prompt-prohibition] $stray push occurrence(s) in agent-prompt.md outside the prohibition"
		found=1
	fi
	if [[ "$(section "$dir/SKILL.md" '^### Phase 5' | count_pushes)" -ne 0 ]]; then
		echo "VIOLATION [phase5-push] Phase 5 contains a push command"
		found=1
	fi
	total="$(count_pushes <"$dir/SKILL.md")"
	opt2="$(option2_region "$dir/SKILL.md" | count_pushes)"
	if [[ "$opt2" -lt 1 || "$total" -ne "$opt2" ]]; then
		echo "VIOLATION [option2-region] $total push occurrence(s) in SKILL.md, only $opt2 inside the option-2 region"
		found=1
	fi
	return "$found"
}

check_wording() {
	local label="$1" dir="$2" prompt skill p5 p6 opt2 p7
	prompt="$dir/agent-prompt.md"
	skill="$dir/SKILL.md"

	if grep -qF "$PROHIBITION"'; commit on your branch only' "$prompt"; then
		pass "$label: worker prompt carries the git push prohibition"
	else
		fail "$label: worker prompt lacks the '$PROHIBITION' prohibition"
	fi

	p5="$(section "$skill" '^### Phase 5')"
	if [[ -z "$p5" ]]; then
		fail "$label: could not extract Phase 5"
	else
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

	p6="$(section "$skill" '^### Phase 6')"
	if grep -qF 'The merge path never pushes' <<<"$p6"; then
		pass "$label: Phase 6 states the merge path never pushes"
	else
		fail "$label: Phase 6 must state that the merge path never pushes"
	fi
	opt2="$(option2_region "$skill")"
	if [[ -z "$opt2" ]]; then
		fail "$label: could not extract the 'For option 2 (PRs)' region"
	elif grep -qF '`pushed`' <<<"$opt2"; then
		pass "$label: option-2 region reports branches as pushed"
	else
		fail "$label: option-2 region must say branches are reported as \`pushed\`"
	fi

	p7="$(awk '/^### Phase 7/{on=1} on{print}' "$skill")"
	if grep -qF 'unmerged `fanout/*` branches' <<<"$p7"; then
		pass "$label: Phase 7 says unmerged fanout branches stay local"
	else
		fail "$label: Phase 7 must say unmerged \`fanout/*\` branches stay local"
	fi
}

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

# insert_before FILE HEADING_RE TEXT: insert TEXT and a blank line above the
# first matching line.
insert_before() {
	awk -v re="$2" -v text="$3" '!done && $0 ~ re { print text; print ""; done = 1 } { print }' "$1" >"$1.new"
	mv "$1.new" "$1"
}

# expect_violation LABEL DIR RULE -> the position check must fail naming RULE.
expect_violation() {
	local label="$1" dir="$2" rule="$3" out
	if out="$(position_violations "$dir")"; then
		fail "mutant ($label): position check passed but should fail"
	elif grep -qF "[$rule]" <<<"$out"; then
		pass "mutant ($label): fails naming [$rule]"
	else
		fail "mutant ($label): failed without naming [$rule]: $out"
	fi
}

for mirror in claude:plugins/skein/skills/fan-out codex:plugins/skein-codex/skills/fan-out; do
	label="${mirror%%:*}"
	dir="$ROOT_DIR/${mirror#*:}"

	if out="$(position_violations "$dir")"; then
		pass "$label: worker prompt, Phase 5 and option-2 push positions hold"
	else
		fail "$label: push position drifted:"
		echo "$out"
	fi
	check_wording "$label" "$dir"

	clean="$SCRATCH/$label-clean"
	cp -R "$dir" "$clean"
	fresh() {
		local d
		d="$(mktemp -d "$SCRATCH/m.XXXXXX")"
		cp -R "$clean/." "$d"
		echo "$d"
	}

	# Same count, wrong place: the base push leaves option 2 for the file end.
	base_push='git push --no-follow-tags --recurse-submodules=no origin "refs/heads/$base_branch:refs/heads/$base_branch"'
	grep -qF "$base_push" "$clean/SKILL.md" || fail "$label: option 2 lacks the base push line $base_push"
	d="$(fresh)"
	grep -vF "$base_push" "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	echo "$base_push" >>"$d/SKILL.md"
	expect_violation "$label: base push moved to the end of SKILL.md" "$d" option2-region

	# Same count, text after the option-2 code blocks but before the next heading.
	d="$(fresh)"
	grep -vF "$base_push" "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	insert_before "$d/SKILL.md" '^### Review Gauntlet Auto-Chain' \
		"For every option, first run \`$base_push\`."
	expect_violation "$label: base push moved below the option-2 code blocks" "$d" option2-region

	# Same count, wrong place, split across lines: only the joined count sees it.
	d="$(fresh)"
	grep -vF "$base_push" "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	printf '%s\n' "git \\" '  push origin "$base_branch"' >>"$d/SKILL.md"
	expect_violation "$label: base push moved to the end of SKILL.md as a continued command" "$d" option2-region

	d="$(fresh)"
	insert_before "$d/SKILL.md" '^### Phase 6' 'Then run `git'$'\t''push -u origin <branch>`.'
	expect_violation "$label: tab-separated push in Phase 5" "$d" phase5-push

	d="$(fresh)"
	echo 'When done, run git -C "my worktree" push origin HEAD.' >>"$d/agent-prompt.md"
	expect_violation "$label: quoted-path push in the worker prompt" "$d" prompt-prohibition

	d="$(fresh)"
	printf '%s\n' "When done, run git \\" '  push origin HEAD.' >>"$d/agent-prompt.md"
	expect_violation "$label: continued push in the worker prompt" "$d" prompt-prohibition

	d="$(fresh)"
	insert_before "$d/SKILL.md" '^### Phase 6' "$(printf '%s\n' 'git -C "$worktree"'" \\" '  push origin HEAD')"
	expect_violation "$label: continued push in Phase 5" "$d" phase5-push
done

# Registration: this script must run under `just ci`.
if sed -n '/^parity-tests:/,/^$/p' "$ROOT_DIR/justfile" | grep -qF 'tests/parity/test-fanout-no-push.sh'; then
	pass "registered in justfile parity-tests"
else
	fail "tests/parity/test-fanout-no-push.sh is not registered in justfile parity-tests"
fi

# The option-2 executable tests live in each mirror's fan-out tests/; just ci must
# collect the whole skill directory so a new test module there runs too.
pytest_recipe="$(sed -n '/^pytest-tests:/,/^$/p' "$ROOT_DIR/justfile")"
for tree in plugins/skein/skills/fan-out plugins/skein-codex/skills/fan-out; do
	if grep -qE "pytest $tree -q\$" <<<"$pytest_recipe"; then
		pass "justfile pytest-tests runs the $tree directory"
	else
		fail "justfile pytest-tests must run pytest on the $tree directory, not a single file"
	fi
done

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
