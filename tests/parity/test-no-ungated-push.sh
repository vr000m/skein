#!/usr/bin/env bash
# test-no-ungated-push.sh — drift guard: no new `git push` can enter plugins/.
#
# Owns EVERY per-file push count (test-fanout-no-push.sh owns position and
# wording only). Scans all files under plugins/ for `git push` and
# `git -C <path> push` (occurrences, not lines; `git stash push` is not a push)
# and requires:
#   - each file's occurrence count equals its pinned allowlist count; a file
#     not on the allowlist must have zero;
#   - zero push occurrences in non-Markdown files (.sh, .py, .js, lib files);
#   - the six prompt files that carry a push only as a prohibition keep it on a
#     "Do NOT run" line;
#   - every fan-out SKILL.md push sits inside the "For option 2 (PRs)" paragraph.
# Mutants run against scratch copies of plugins/ and must each fail naming the
# mutated file and the rule. Also asserts AGENTS.md / CHANGELOG.md carry the
# invariant text and that this script is registered in the justfile.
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

# A leading boundary keeps "digit push" out; the option group covers `git -C dir`,
# `git -c k=v` and bare long options such as `git --no-pager`. `git stash push` is
# not a push, so "stash" is deliberately not an option.
PUSH_RE='(^|[^A-Za-z0-9_-])git( +-[Cc] +[^ ]+| +--[a-z=./-]+)* +push'
# Code spawns git through argv arrays: `_git(["push", ...])`, `["git", "push"]`.
# `["stash", "push"]` has "push" second, so it does not match.
ARGV_PUSH_RE="\\[ *['\"]push['\"]|['\"]git['\"] *, *['\"]push['\"]"

# count|path inventory of every file under plugins/ allowed to mention a push.
ALLOWLIST=(
	# Worker prompts: the push appears only inside a "Do NOT run" prohibition.
	"1|plugins/skein/skills/conduct/implementer-prompt.md"
	"1|plugins/skein/skills/conduct/test-writer-prompt.md"
	"1|plugins/skein/skills/fan-out/agent-prompt.md"
	"1|plugins/skein-codex/skills/conduct/implementer-prompt.md"
	"1|plugins/skein-codex/skills/conduct/test-writer-prompt.md"
	"1|plugins/skein-codex/skills/fan-out/agent-prompt.md"
	# Fan-out option 2: base branch push + task branch push, per mirror.
	"2|plugins/skein/skills/fan-out/SKILL.md"
	"2|plugins/skein-codex/skills/fan-out/SKILL.md"
	# Release skills: the release flow legitimately pushes the tag.
	"15|plugins/skein/skills/release/SKILL.md"
	"15|plugins/skein-codex/skills/release/SKILL.md"
	"1|plugins/skein-pi/skills/release/SKILL.md"
)
PROHIBITION_ONLY=(
	"plugins/skein/skills/conduct/implementer-prompt.md"
	"plugins/skein/skills/conduct/test-writer-prompt.md"
	"plugins/skein/skills/fan-out/agent-prompt.md"
	"plugins/skein-codex/skills/conduct/implementer-prompt.md"
	"plugins/skein-codex/skills/conduct/test-writer-prompt.md"
	"plugins/skein-codex/skills/fan-out/agent-prompt.md"
)
FANOUT_SKILLS=(
	"plugins/skein/skills/fan-out/SKILL.md"
	"plugins/skein-codex/skills/fan-out/SKILL.md"
)

pinned_count() {
	local entry
	for entry in "${ALLOWLIST[@]}"; do
		if [[ "${entry#*|}" == "$1" ]]; then
			echo "${entry%%|*}"
			return
		fi
	done
	echo 0
}

in_list() {
	local needle="$1" item
	shift
	for item in "$@"; do
		[[ "$item" == "$needle" ]] && return 0
	done
	return 1
}

# scan_tree ROOT -> prints one "VIOLATION <file>: [rule] detail" line per
# breach; exit status 1 when any were printed.
scan_tree() {
	local root="$1" found=0 count file expected line opt2_count total_count
	local seen=()
	while read -r count file; do
		[[ -n "$file" ]] || continue
		seen+=("$file")
		expected="$(pinned_count "$file")"
		if [[ "$file" != *.md ]]; then
			echo "VIOLATION $file: [non-markdown] $count push occurrence(s) in a non-Markdown file (zero tolerance)"
			found=1
		elif [[ "$expected" -eq 0 ]]; then
			echo "VIOLATION $file: [unlisted-file] $count push occurrence(s) in a file not on the allowlist"
			found=1
		elif [[ "$count" -ne "$expected" ]]; then
			echo "VIOLATION $file: [pinned-count] $count push occurrence(s), pinned at $expected"
			found=1
		fi
	done < <(cd "$root" && grep -rIoE "$PUSH_RE" plugins | cut -d: -f1 | sort | uniq -c | awk '{print $1, $2}')

	while read -r count file; do
		[[ -n "$file" ]] || continue
		echo "VIOLATION $file: [non-markdown] $count argv-form push occurrence(s) in a non-Markdown file (zero tolerance)"
		found=1
	done < <(cd "$root" && grep -rIoE --exclude='*.md' "$ARGV_PUSH_RE" plugins | cut -d: -f1 | sort | uniq -c | awk '{print $1, $2}')

	for entry in "${ALLOWLIST[@]}"; do
		file="${entry#*|}"
		if ! in_list "$file" ${seen[@]+"${seen[@]}"}; then
			echo "VIOLATION $file: [pinned-count] 0 push occurrence(s), pinned at ${entry%%|*}"
			found=1
		fi
	done

	for file in "${PROHIBITION_ONLY[@]}"; do
		[[ -f "$root/$file" ]] || continue
		while IFS= read -r line; do
			if [[ "$line" != *'Do NOT run'* ]]; then
				echo "VIOLATION $file: [prohibition-line] push outside a 'Do NOT run' prohibition"
				found=1
			fi
		done < <(grep -E "$PUSH_RE" "$root/$file" || true)
	done

	for file in "${FANOUT_SKILLS[@]}"; do
		[[ -f "$root/$file" ]] || continue
		total_count="$(grep -oE "$PUSH_RE" "$root/$file" | wc -l | tr -d ' ')"
		opt2_count="$(awk '/^For option 2 \(PRs\)/{on=1} on && /^### /{exit} on{print}' "$root/$file" | grep -oE "$PUSH_RE" | wc -l | tr -d ' ')"
		if [[ "$opt2_count" -ne "$total_count" ]]; then
			echo "VIOLATION $file: [option2-paragraph] $total_count push occurrence(s), only $opt2_count inside the 'For option 2 (PRs)' paragraph"
			found=1
		fi
	done
	return "$found"
}

# 1. The real tree matches the pinned inventory.
if out="$(scan_tree "$ROOT_DIR")"; then
	pass "plugins/ matches the pinned push inventory"
else
	fail "plugins/ drifted from the pinned push inventory:"
	echo "$out"
fi

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/clean"
cp -R "$ROOT_DIR/plugins" "$SCRATCH/clean/plugins"

fresh() {
	local d
	d="$(mktemp -d "$SCRATCH/m.XXXXXX")"
	cp -R "$SCRATCH/clean/plugins" "$d/plugins"
	echo "$d"
}

# 2. Positive controls.
if scan_tree "$SCRATCH/clean" >/dev/null; then
	pass "positive control: clean copy of plugins/ passes"
else
	fail "positive control: clean copy of plugins/ should pass"
fi
d="$(fresh)"
echo 'git stash push -m scratch' >>"$d/plugins/skein/skills/conduct/SKILL.md"
if scan_tree "$d" >/dev/null; then
	pass "positive control: a 'git stash push' line is not a push"
else
	fail "positive control: 'git stash push' must not count as a push"
fi

# expect_fail LABEL ROOT FILE RULE -> scan must fail and name FILE and RULE.
expect_fail() {
	local label="$1" root="$2" file="$3" rule="$4" out
	if out="$(scan_tree "$root")"; then
		fail "mutant ($label): guard passed but should fail"
	elif grep -F "VIOLATION $file:" <<<"$out" | grep -qF "[$rule]"; then
		pass "mutant ($label): fails naming $file and [$rule]"
	else
		fail "mutant ($label): failed without naming $file and [$rule]: $out"
	fi
}

# append_push_to_first_line ROOT FILE: add a second push to a line that already has one.
append_push_to_first_line() {
	local f="$1/$2"
	awk -v re="$PUSH_RE" '!done && $0 ~ re { print $0 " git push origin extra"; done = 1; next } { print }' "$f" >"$f.new"
	mv "$f.new" "$f"
}

# 3. Mutants.
d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
echo 'Then run git push origin main.' >>"$d/$f"
expect_fail "push in an unlisted skill file" "$d" "$f" unlisted-file

for f in plugins/skein/skills/release/SKILL.md plugins/skein-codex/skills/release/SKILL.md plugins/skein-pi/skills/release/SKILL.md; do
	d="$(fresh)"
	append_push_to_first_line "$d" "$f"
	expect_fail "extra push on an existing line of $f" "$d" "$f" pinned-count
	d="$(fresh)"
	echo 'git push origin main' >>"$d/$f"
	expect_fail "added push line in $f" "$d" "$f" pinned-count
done

for f in "${FANOUT_SKILLS[@]}"; do
	d="$(fresh)"
	echo 'git push origin main' >>"$d/$f"
	expect_fail "second fan-out push outside option 2 in $f" "$d" "$f" pinned-count
	# Same count, wrong place: move a push out of the option-2 paragraph.
	d="$(fresh)"
	grep -vF 'git push -u origin <base-branch>' "$d/$f" >"$d/$f.new"
	mv "$d/$f.new" "$d/$f"
	echo 'git push -u origin <base-branch>' >>"$d/$f"
	expect_fail "push moved outside option 2 in $f" "$d" "$f" option2-paragraph
done

d="$(fresh)"
f=plugins/skein/skills/fan-out/SKILL.md
sed 's#git -C <worktree> push#git -C WT push#' "$d/$f" >"$d/$f.new"
mv "$d/$f.new" "$d/$f"
echo 'git -C OTHER push origin main' >>"$d/$f"
expect_fail "git -C form push added" "$d" "$f" pinned-count

for f in plugins/skein/skills/conduct/implementer-prompt.md plugins/skein-codex/skills/conduct/test-writer-prompt.md; do
	d="$(fresh)"
	echo 'Never skip review, but git push origin main when done.' >>"$d/$f"
	expect_fail "push on a line containing 'never' in $f" "$d" "$f" pinned-count
	expect_fail "push on a line containing 'never' in $f (prohibition rule)" "$d" "$f" prohibition-line
done

d="$(fresh)"
f=plugins/skein/skills/conduct/lib/helper.sh
mkdir -p "$(dirname "$d/$f")"
printf '#!/usr/bin/env bash\ngit push origin main\n' >"$d/$f"
expect_fail "push in a .sh file" "$d" "$f" non-markdown

d="$(fresh)"
f=plugins/skein-pi/lib/helper.ts
mkdir -p "$(dirname "$d/$f")"
printf 'exec("git push origin main");\n' >"$d/$f"
expect_fail "push in a plugins/skein-pi/lib file" "$d" "$f" non-markdown

d="$(fresh)"
f=plugins/skein/skills/conduct/lib/helper.py
mkdir -p "$(dirname "$d/$f")"
printf '_git(["push", "-u", "origin", branch], root)\n' >"$d/$f"
expect_fail "argv-form push in a .py file" "$d" "$f" non-markdown

d="$(fresh)"
f=plugins/skein-pi/lib/helper.ts
mkdir -p "$(dirname "$d/$f")"
printf 'spawn("git", ["push", "origin"]);\n' >"$d/$f"
expect_fail "argv-form push in a plugins/skein-pi/lib file" "$d" "$f" non-markdown

d="$(fresh)"
f=plugins/skein/skills/release/SKILL.md
echo 'Then run git -c advice.x=false push origin main.' >>"$d/$f"
expect_fail "git -c option form push in $f" "$d" "$f" pinned-count

d="$(fresh)"
f=plugins/skein/skills/release/SKILL.md
echo 'Then run git --no-pager push origin main.' >>"$d/$f"
expect_fail "git --long-option form push in $f" "$d" "$f" pinned-count

# 4. Invariant text.
if grep -qF 'tests/parity/test-no-ungated-push.sh' "$ROOT_DIR/AGENTS.md"; then
	pass "AGENTS.md names the guard path"
else
	fail "AGENTS.md must name tests/parity/test-no-ungated-push.sh"
fi
if grep -qF 'push only at a gate' "$ROOT_DIR/AGENTS.md"; then
	pass "AGENTS.md states 'push only at a gate'"
else
	fail "AGENTS.md must contain the phrase 'push only at a gate'"
fi
if awk '/^## \[Unreleased\]/{on=1; next} on && /^## \[/{exit} on{print}' "$ROOT_DIR/CHANGELOG.md" | grep -qF -- '--no-tests'; then
	pass "CHANGELOG.md [Unreleased] mentions --no-tests"
else
	fail "CHANGELOG.md [Unreleased] must mention --no-tests"
fi

# 5. Registration.
if sed -n '/^parity-tests:/,/^$/p' "$ROOT_DIR/justfile" | grep -qF 'tests/parity/test-no-ungated-push.sh'; then
	pass "registered in justfile parity-tests"
else
	fail "tests/parity/test-no-ungated-push.sh is not registered in justfile parity-tests"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
