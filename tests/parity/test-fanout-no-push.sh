#!/usr/bin/env bash
# test-fanout-no-push.sh — fan-out never pushes before the batched push gate.
#
# Owns fan-out POSITION and WORDING, not counts (the per-file push counts belong
# to tests/parity/test-no-ungated-push.sh). A push is PUSH_RE, counted after
# join_lines joins continuation lines, and the option-2 region is
# option2_region, all from tests/parity/push-lib.sh. Option 2 publishes through
# `fan-out.sh publish`, so SKILL.md itself holds no push. Both mirrors:
#   - position: the worker prompt has no push outside the "Do NOT run
#     `git push`" prohibition; Phase 5 has no push; SKILL.md has no push outside
#     a prohibition line; every fan-out.sh push sits inside cmd_publish;
#   - helper scope: every `fan-out.sh publish` mention in the skill directory
#     sits in the option-2 region, and every `fan-out.sh merge` mention sits in
#     Phase 6 before that region, so no other step publishes or merges;
#   - wording: the worker prompt carries the prohibition; the Phase 5 summary
#     example says `local`, not `pushed`, and Phase 5 states that options 1, 3
#     and 4 push nothing and runs `fan-out.sh inventory`; Phase 6 states the
#     merge path never pushes; the option-2 region runs `fan-out.sh publish`
#     with the approved slug and tip OID and says `pushed`; Phase 7 says
#     unmerged `fanout/*` branches stay local; SKILL.md spells no base-branch
#     literal for the model to substitute.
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

# publish_function FILE -> the cmd_publish function body, from its opening line
# to the first column-zero closing brace.
publish_function() {
	awk '/^cmd_publish\(\) \{/ { on = 1 } on { print } on && /^\}/ { exit }' "$1"
}

# count_helper SUBCOMMAND -> `fan-out.sh SUBCOMMAND` mentions on stdin, code or
# prose, after continuation lines are joined.
count_helper() {
	{ join_lines | grep -oE "fan-out\.sh\"?[[:blank:]]+$1([^[:alnum:]_-]|\$)" || true; } | wc -l | tr -d ' '
}

# merge_region FILE -> Phase 6 up to the option-2 region.
merge_region() {
	awk '/^### Phase 6/ { on = 1 } on && /^For option 2 \(PRs\)/ { exit } on && /^### / && !/^### Phase 6/ { exit } on { print }' "$1"
}

# helper_violations DIR -> one "VIOLATION [rule]" line per publish or merge
# mention outside its single allowed region; exit status 1 when any were printed.
helper_violations() {
	local dir="$1" found=0 sub region inside total others
	for sub in publish merge; do
		if [[ "$sub" == publish ]]; then
			region="$(option2_region "$dir/SKILL.md")"
		else
			region="$(merge_region "$dir/SKILL.md")"
		fi
		inside="$(count_helper "$sub" <<<"$region")"
		total="$(count_helper "$sub" <"$dir/SKILL.md")"
		others="$(find "$dir" -type f -name '*.md' ! -path "$dir/SKILL.md" -exec cat {} + | count_helper "$sub")"
		if [[ "$inside" -lt 1 || "$total" -ne "$inside" || "$others" -ne 0 ]]; then
			echo "VIOLATION [helper-$sub-scope] $total fan-out.sh $sub mention(s) in SKILL.md, $inside in the allowed region, $others in other skill files"
			found=1
		fi
	done
	return "$found"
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
	stray="$({ join_lines <"$dir/SKILL.md" | grep -vF "$PROHIBITION" || true; } | count_pushes)"
	if [[ "$stray" -ne 0 ]]; then
		echo "VIOLATION [skill-push] $stray push occurrence(s) in SKILL.md (option 2 publishes through fan-out.sh)"
		found=1
	fi
	total="$(count_pushes <"$dir/fan-out.sh")"
	opt2="$(publish_function "$dir/fan-out.sh" | count_pushes)"
	if [[ "$opt2" -lt 1 || "$total" -ne "$opt2" ]]; then
		echo "VIOLATION [publish-function] $total push occurrence(s) in fan-out.sh, only $opt2 inside cmd_publish"
		found=1
	fi
	helper_violations "$dir" || found=1
	return "$found"
}

# primary_root_violations DIR -> one "VIOLATION [rule]" line per breach of the
# primary-root contract: SKILL.md runs `fan-out.sh primary-root`, says its output
# feeds only the state file's repo_root, spells no manual worktree-list
# derivation, and `fan-out.sh help` lists the subcommand.
primary_root_violations() {
	local dir="$1" skill="$1/SKILL.md"
	grep -qE 'fan-out\.sh"? primary-root' "$skill" || echo "VIOLATION [primary-root-call] SKILL.md does not run fan-out.sh primary-root"
	grep -qF "only for the state file's \`repo_root\`" "$skill" || echo "VIOLATION [primary-root-scope] SKILL.md does not say primary-root output feeds only the state file's repo_root"
	if grep -qE 'git worktree list --porcelain' "$skill"; then
		echo "VIOLATION [primary-root-manual] SKILL.md still spells a manual worktree-list derivation of repo_root"
	fi
	grep -qE '^  primary-root ' "$dir/fan-out.sh" || echo "VIOLATION [primary-root-help] fan-out.sh usage does not list primary-root"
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
		if grep -qE '^"[^"]*/fan-out\.sh" inventory$' <<<"$p5"; then
			pass "$label: Phase 5 lists candidates with fan-out.sh inventory"
		else
			fail "$label: Phase 5 must run fan-out.sh inventory"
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
	else
		if grep -qF '`pushed`' <<<"$opt2"; then
			pass "$label: option-2 region reports branches as pushed"
		else
			fail "$label: option-2 region must say branches are reported as \`pushed\`"
		fi
		if grep -qF 'also pushes the checked-out base branch to `origin` at its current tip' <<<"$opt2" &&
			grep -qF 'Only the task tips are OID-pinned' <<<"$opt2"; then
			pass "$label: option-2 consent discloses the base-branch push and that only task tips are pinned"
		else
			fail "$label: option-2 consent must disclose the base-branch push at its current tip and that only task tips are OID-pinned"
		fi
		if grep -qE '^"[^"]*/fan-out\.sh" publish "\$TASK_SLUG" "\$EXPECTED_TIP_OID"$' <<<"$opt2"; then
			pass "$label: option-2 region publishes through fan-out.sh with the approved slug and tip OID"
		else
			fail "$label: option-2 region must run fan-out.sh publish \"\$TASK_SLUG\" \"\$EXPECTED_TIP_OID\""
		fi
	fi
	if grep -qE "BASE_BRANCH=|<resolved-base-branch>|base_branch=" "$skill"; then
		fail "$label: SKILL.md spells a base-branch value for the model to substitute"
	else
		pass "$label: SKILL.md leaves the base branch to fan-out.sh (no substituted literal)"
	fi

	if pr_out="$(primary_root_violations "$dir")" && [[ -z "$pr_out" ]]; then
		pass "$label: SKILL.md derives repo_root through fan-out.sh primary-root, and help lists it"
	else
		fail "$label: primary-root contract drifted: $pr_out"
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

	# Same count, wrong place: a publish push moves out of cmd_publish.
	task_push_re='^[[:blank:]]*git push --no-follow-tags --recurse-submodules=no -- origin "\$expected_tip_oid:'
	grep -qE "$task_push_re" "$clean/fan-out.sh" || fail "$label: cmd_publish lacks the OID-bound task push"
	d="$(fresh)"
	moved="$(grep -E "$task_push_re" "$d/fan-out.sh")"
	grep -vE "$task_push_re" "$d/fan-out.sh" >"$d/fan-out.sh.new"
	printf '%s\n' "$moved" >>"$d/fan-out.sh.new"
	mv "$d/fan-out.sh.new" "$d/fan-out.sh"
	expect_violation "$label: task push moved out of cmd_publish to the end of fan-out.sh" "$d" publish-function

	d="$(fresh)"
	moved="$(grep -E "$task_push_re" "$d/fan-out.sh")"
	grep -vE "$task_push_re" "$d/fan-out.sh" | awk -v line="$moved" '{ print } /^cmd_inventory\(\) \{/ { print line }' >"$d/fan-out.sh.new"
	mv "$d/fan-out.sh.new" "$d/fan-out.sh"
	expect_violation "$label: task push moved into cmd_inventory" "$d" publish-function

	# A push back in SKILL.md, plain, inside the option-2 block, or continued.
	d="$(fresh)"
	echo 'git push --no-follow-tags origin "refs/heads/main:refs/heads/main"' >>"$d/SKILL.md"
	expect_violation "$label: push appended to SKILL.md" "$d" skill-push

	d="$(fresh)"
	awk '{ print } /fan-out\.sh" publish "\$TASK_SLUG"/ { print "git push origin \"$TASK_BRANCH\"" }' "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	expect_violation "$label: push added inside the option-2 code block" "$d" skill-push

	d="$(fresh)"
	printf '%s\n' "git \\" '  push origin "$TASK_BRANCH"' >>"$d/SKILL.md"
	expect_violation "$label: continued push appended to SKILL.md" "$d" skill-push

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

	# Publication or merge through the helper outside its one block.
	d="$(fresh)"
	insert_before "$d/SKILL.md" '^### Phase 6' '"$FANOUT/fan-out.sh" publish "$TASK_SLUG" "$EXPECTED_TIP_OID"'
	expect_violation "$label: helper publish added to Phase 5" "$d" helper-publish-scope

	d="$(fresh)"
	# shellcheck disable=SC1003  # a literal trailing backslash, not an escaped quote
	printf '%s\n' '"$FANOUT/fan-out.sh" \' '  publish "$TASK_SLUG" "$EXPECTED_TIP_OID"' >"$d/continued"
	awk -v f="$d/continued" '!done && /^### Phase 6/ { while ((getline l <f) > 0) print l; print ""; done = 1 } { print }' "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	rm "$d/continued"
	expect_violation "$label: continued helper publish in Phase 5" "$d" helper-publish-scope

	d="$(fresh)"
	echo 'Then run `fan-out.sh publish` for your slug.' >>"$d/agent-prompt.md"
	expect_violation "$label: helper publish added to agent-prompt.md" "$d" helper-publish-scope

	d="$(fresh)"
	insert_before "$d/SKILL.md" '^### Phase 7' '"$FANOUT/fan-out.sh" merge "$TASK_SLUG" "$EXPECTED_TIP_OID"'
	expect_violation "$label: helper merge added outside Phase 6" "$d" helper-merge-scope

	d="$(fresh)"
	awk '{ print } /fan-out\.sh" publish "\$TASK_SLUG"/ { print "\"$FANOUT/fan-out.sh\" merge \"$TASK_SLUG\" \"$EXPECTED_TIP_OID\"" }' "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	expect_violation "$label: helper merge added inside the option-2 block" "$d" helper-merge-scope
	# expect_primary_violation LABEL DIR RULE -> the primary-root contract must fail naming RULE.
	expect_primary_violation() {
		local mlabel="$1" mdir="$2" rule="$3" out
		out="$(primary_root_violations "$mdir")"
		if grep -qF "[$rule]" <<<"$out"; then
			pass "mutant ($mlabel): fails naming [$rule]"
		else
			fail "mutant ($mlabel): did not fail naming [$rule]: $out"
		fi
	}

	d="$(fresh)"
	grep -vE 'fan-out\.sh"? primary-root' "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	expect_primary_violation "$label: SKILL.md stops running primary-root" "$d" primary-root-call

	d="$(fresh)"
	sed "s/only for the state file's \`repo_root\`/for the state file/" "$d/SKILL.md" >"$d/SKILL.md.new"
	mv "$d/SKILL.md.new" "$d/SKILL.md"
	expect_primary_violation "$label: SKILL.md drops the state-file-only sentence" "$d" primary-root-scope

	d="$(fresh)"
	echo 'Start with the first `worktree` entry from `git worktree list --porcelain`.' >>"$d/SKILL.md"
	expect_primary_violation "$label: SKILL.md regains the manual derivation" "$d" primary-root-manual

	d="$(fresh)"
	grep -vE '^  primary-root ' "$d/fan-out.sh" >"$d/fan-out.sh.new"
	mv "$d/fan-out.sh.new" "$d/fan-out.sh"
	expect_primary_violation "$label: usage stops listing primary-root" "$d" primary-root-help
done

# Registration: this script must run under `just ci`.
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-fanout-no-push.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-fanout-no-push.sh is not registered in any recipe reachable from ci"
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
