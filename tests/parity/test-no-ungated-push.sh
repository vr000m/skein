#!/usr/bin/env bash
# test-no-ungated-push.sh — drift guard: no new `git push` can enter plugins/.
#
# Owns EVERY per-file push count (test-fanout-no-push.sh owns fan-out position
# and wording). A push is PUSH_RE / ARGV_PUSH_RE from tests/parity/push-lib.sh,
# counted as occurrences, not lines, after join_tree joins continuation lines
# so a command split across lines still counts. Requires:
#   - each file's occurrence count equals its pinned allowlist count; a file
#     not on the allowlist must have zero;
#   - zero push occurrences in non-Markdown files (.sh, .py, .js, lib files),
#     including argv-form pushes, with one carve-out: each mirror's
#     fan-out.sh, whose `publish` subcommand (option 2) holds exactly two
#     shell-form pushes (base, then the approved task OID) and no argv push;
#   - the four conduct worker prompts keep their push on a "Do NOT run" line.
# Tables pin what the two patterns match, on single lines and across joined
# continuation lines. Mutants run against scratch copies
# of plugins/ and must each fail naming the mutated file and the rule. Also
# asserts this script is registered in the justfile.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal text containing backticks, not expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# shellcheck source=tests/parity/push-lib.sh
. "$ROOT_DIR/tests/parity/push-lib.sh"
# `just push` runs `git push` after ci-fast, so a skill prompt that tells an
# agent to run it routes around the decision record. Kept out of the frozen
# shared PUSH_RE; zero tolerance in every file type under plugins/.
JUST_PUSH_RE='(^|[^A-Za-z0-9_-])just[[:blank:]]+push([^A-Za-z0-9_-]|$)'
pass_count=0
fail_count=0
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

# count|path inventory of every file under plugins/ allowed to mention a push.
ALLOWLIST=(
	# Worker prompts: the push appears only inside a "Do NOT run" prohibition.
	"1|plugins/skein/skills/conduct/implementer-prompt.md"
	"1|plugins/skein/skills/conduct/test-writer-prompt.md"
	"1|plugins/skein/skills/fan-out/agent-prompt.md"
	"1|plugins/skein-codex/skills/conduct/implementer-prompt.md"
	"1|plugins/skein-codex/skills/conduct/test-writer-prompt.md"
	"1|plugins/skein-codex/skills/fan-out/agent-prompt.md"
	# Fan-out option 2: `fan-out.sh publish` pushes the base branch, then the
	# approved task OID, per mirror. Both fan-out SKILL.md files hold none.
	"2|plugins/skein/skills/fan-out/fan-out.sh"
	"2|plugins/skein-codex/skills/fan-out/fan-out.sh"
	# Release skills: the release flow legitimately pushes the tag.
	"7|plugins/skein/skills/release/references/step-2-repository.md"
	"2|plugins/skein/skills/release/references/step-4-confirm.md"
	"6|plugins/skein/skills/release/references/step-5-tag.md"
	"7|plugins/skein-codex/skills/release/references/step-2-repository.md"
	"2|plugins/skein-codex/skills/release/references/step-4-confirm.md"
	"6|plugins/skein-codex/skills/release/references/step-5-tag.md"
	"1|plugins/skein-pi/skills/release/SKILL.md"
)
# The fan-out agent-prompt.md pair is checked by test-fanout-no-push.sh.
PROHIBITION_ONLY=(
	"plugins/skein/skills/conduct/implementer-prompt.md"
	"plugins/skein/skills/conduct/test-writer-prompt.md"
	"plugins/skein-codex/skills/conduct/implementer-prompt.md"
	"plugins/skein-codex/skills/conduct/test-writer-prompt.md"
)
FANOUT_SKILLS=(
	"plugins/skein/skills/fan-out/SKILL.md"
	"plugins/skein-codex/skills/fan-out/SKILL.md"
)
# The only non-Markdown files exempt from zero tolerance (shell form only;
# their count is still pinned by ALLOWLIST).
SCRIPT_CARVE_OUT=(
	"plugins/skein/skills/fan-out/fan-out.sh"
	"plugins/skein-codex/skills/fan-out/fan-out.sh"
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
	local root="$1" found=0 count file expected line joined
	local seen=()
	joined="$(mktemp -d "$SCRATCH/j.XXXXXX")"
	join_tree "$root" "$joined" plugins
	while read -r count file; do
		[[ -n "$file" ]] || continue
		seen+=("$file")
		expected="$(pinned_count "$file")"
		if [[ "$file" != *.md ]] && ! in_list "$file" "${SCRIPT_CARVE_OUT[@]}"; then
			echo "VIOLATION $file: [non-markdown] $count push occurrence(s) in a non-Markdown file (zero tolerance)"
			found=1
		elif [[ "$expected" -eq 0 ]]; then
			echo "VIOLATION $file: [unlisted-file] $count push occurrence(s) in a file not on the allowlist"
			found=1
		elif [[ "$count" -ne "$expected" ]]; then
			echo "VIOLATION $file: [pinned-count] $count push occurrence(s), pinned at $expected"
			found=1
		fi
	done < <(cd "$joined" && grep -rIoE "$PUSH_RE" plugins | cut -d: -f1 | sort | uniq -c | awk '{print $1, $2}')

	while read -r count file; do
		[[ -n "$file" ]] || continue
		echo "VIOLATION $file: [non-markdown] $count argv-form push occurrence(s) in a non-Markdown file (zero tolerance)"
		found=1
	done < <(cd "$joined" && grep -rIoE --exclude='*.md' "$ARGV_PUSH_RE" plugins | cut -d: -f1 | sort | uniq -c | awk '{print $1, $2}')

	while read -r count file; do
		[[ -n "$file" ]] || continue
		echo "VIOLATION $file: [just-push] $count 'just push' occurrence(s) under plugins/ (zero tolerance)"
		found=1
	done < <(cd "$joined" && grep -rIoE "$JUST_PUSH_RE" plugins | cut -d: -f1 | sort | uniq -c | awk '{print $1, $2}')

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
		done < <(grep -E "$PUSH_RE" "$joined/$file" || true)
	done
	return "$found"
}

# 0. What the two patterns match. Each row: expected occurrence count, pattern
# (shell|argv), input line.
PATTERN_TABLE=(
	"1|shell|git push origin main"
	"1|shell|git"$'\t'"push origin main"
	"1|shell|git  push"
	"1|shell|git -C dir push"
	"1|shell|git -C \"my repo\" push origin topic"
	"1|shell|git -C 'my repo' push"
	"1|shell|git"$'\t'"-C"$'\t'"dir"$'\t'"push"
	"1|shell|git -c advice.x=false push"
	"1|shell|git --no-pager push"
	"1|shell|git --git-dir /x push"
	"1|shell|git --git-dir=\"\$D\" push"
	"1|shell|git --git-dir \"\$D\" push"
	"1|shell|git --work-tree /x push"
	"1|shell|git --namespace ns push"
	"1|shell|git -C a -c b=c --no-pager push"
	"1|shell|git -C\"\$dir\" push"
	"1|shell|git -Cdir push"
	"1|shell|git -c'a=b' push"
	"1|shell|git -Ca -cb=c push"
	"1|shell|run \`git push\` now"
	"1|shell|(git push)"
	"2|shell|git push; git -C wt push"
	"1|shell|git \"push\" origin topic"
	"1|shell|git 'push' origin topic"
	"1|shell|git -C dir \"push\""
	"0|shell|git \"stash\" push"
	"0|shell|git stash push -m scratch"
	"0|shell|git --no-pager stash push"
	"0|shell|git -C dir stash push"
	"0|shell|git -Cdir stash push"
	"0|shell|digit push"
	"0|shell|legit push"
	"0|shell|git pull"
	"0|shell|\`git -C <path>\` pushes"
	"0|shell|the worker never git pushes"
	"0|shell|git pushd"
	"0|shell|git push-notes"
	"0|shell|git -C dir \"push\"x"
	"1|shell|git push, then stop"
	"1|shell|git -C path\\ with\\ spaces push origin topic"
	"1|shell|git -C\\ dir push"
	"0|shell|git -C path\\ with\\ spaces stash push"
	"1|argv|_git([\"push\", \"-u\", \"origin\", branch], root)"
	"1|argv|[\"git\", \"push\"]"
	"1|argv|(\"git\", \"push\")"
	"1|argv|spawn(\"git\", [\"push\", \"origin\"]);"
	"1|argv|subprocess.run([\"git\", \"-C\", root, \"push\"])"
	"1|argv|_git([\"-C\", wt, \"push\"])"
	"1|argv|[\"git\", \"-C\", str(root), \"push\"]"
	"1|argv|['git', '-c', 'a=b', 'push']"
	"1|argv|[\"git\", \"--git-dir\", \"/x\", \"push\"]"
	"1|argv|[\"git\", \"--work-tree=/x\", \"push\"]"
	"1|argv|[\"git\", \"--no-pager\", \"push\"]"
	"1|argv|[\"git\", \"-Cdir\", \"push\"]"
	"0|argv|[\"stash\", \"push\"]"
	"0|argv|[\"git\", \"stash\", \"push\"]"
	"0|argv|[\"git\", \"--no-pager\", \"stash\", \"push\"]"
	"0|argv|[\"pull\"]"
	"0|argv|events.append(\"push\")"
	"0|argv|sub.add_parser(\"push\", help=x)"
	"0|argv|MODES = (\"push\", \"pull\")"
	"0|argv|digit([\"push\"])"
	"0|argv|[\"push\", \"origin\"]"
	"1|argv|run_git([\"push\"])"
	"1|argv|self._git([\"push\", \"origin\"])"
	"1|argv|git_run(\"push\", \"origin\")"
)
for row in "${PATTERN_TABLE[@]}"; do
	expected="${row%%|*}"
	rest="${row#*|}"
	kind="${rest%%|*}"
	input="${rest#*|}"
	if [[ "$kind" == argv ]]; then re="$ARGV_PUSH_RE"; else re="$PUSH_RE"; fi
	got="$({ grep -oE "$re" <<<"$input" || true; } | wc -l | tr -d ' ')"
	if [[ "$got" -eq "$expected" ]]; then
		pass "pattern ($kind): $expected match(es) in: $input"
	else
		fail "pattern ($kind): expected $expected match(es), got $got in: $input"
	fi
done

# 0b. Commands split across lines, after join_lines. Same row shape; the input
# goes through printf %b, so "\n" is a line break and "\\" one backslash.
JOIN_TABLE=(
	'1|shell|git \\\npush origin main'
	'1|shell|git -C dir \\\n  push'
	'1|shell|git\npush origin'
	'1|shell|git -C dir\npush'
	'1|shell|git -C\ndir push'
	'1|shell|git -Cdir \\\n--no-pager \\\npush'
	'2|shell|git push \\\n  && git -C wt \\\n  push'
	'1|shell|git \\\n  "push" origin'
	'0|shell|git stash \\\npush'
	'0|shell|git\nstash push'
	'0|shell|legit\npush'
	'0|shell|git status\npush notes'
	'0|shell|git pull \\\n  origin'
	'1|shell|git -C path\\ with\\ spaces\npush origin'
	'0|shell|git -C path\\ with\\ spaces\nstash push'
	'2|shell|git push;git push'
	'2|shell|git push&&git push'
	'2|shell|git push||git push'
	'2|shell|git push|git push'
	'1|shell|git -C a\\;b push'
	'1|argv|subprocess.run(\n    [\n        "git",\n        "push",\n    ]\n)'
	'1|argv|_git(\n    ["-C", wt,\n     "push"]\n)'
	'1|argv|["git",\n "push"]'
	'1|argv|["git", "-C",\n root, "push"]'
	'0|argv|[\n  "git",\n  "stash",\n  "push",\n]'
	'0|argv|["git",\n "pull"]'
)
for row in "${JOIN_TABLE[@]}"; do
	expected="${row%%|*}"
	rest="${row#*|}"
	kind="${rest%%|*}"
	input="${rest#*|}"
	if [[ "$kind" == argv ]]; then re="$ARGV_PUSH_RE"; else re="$PUSH_RE"; fi
	got="$({ printf '%b\n' "$input" | join_lines | grep -oE "$re" || true; } | wc -l | tr -d ' ')"
	if [[ "$got" -eq "$expected" ]]; then
		pass "joined pattern ($kind): $expected match(es) in: $input"
	else
		fail "joined pattern ($kind): expected $expected match(es), got $got in: $input"
	fi
done

# 1. The real tree matches the pinned inventory.
if out="$(scan_tree "$ROOT_DIR")"; then
	pass "plugins/ matches the pinned push inventory"
else
	fail "plugins/ drifted from the pinned push inventory:"
	echo "$out"
fi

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
	re="$PUSH_RE" awk '!done && $0 ~ ENVIRON["re"] { print $0 " git push origin extra"; done = 1; next } { print }' "$f" >"$f.new"
	mv "$f.new" "$f"
}

# 3. Mutants.
d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
echo 'Then run git push origin main.' >>"$d/$f"
expect_fail "push in an unlisted skill file" "$d" "$f" unlisted-file

for f in plugins/skein/skills/release/references/step-5-tag.md plugins/skein-codex/skills/release/references/step-5-tag.md plugins/skein-pi/skills/release/SKILL.md; do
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
	expect_fail "push in fan-out $f (option 2 lives in fan-out.sh)" "$d" "$f" unlisted-file
	d="$(fresh)"
	echo 'git -C "$worktree" push origin main' >>"$d/$f"
	expect_fail "git -C form push in fan-out $f" "$d" "$f" unlisted-file
done

for f in "${SCRIPT_CARVE_OUT[@]}"; do
	d="$(fresh)"
	printf '%s\n' 'git push origin main' >>"$d/$f"
	expect_fail "third push in $f" "$d" "$f" pinned-count
	d="$(fresh)"
	awk '!done && sub(/^\tgit push --no-follow-tags/, "\tgit push;git push --no-follow-tags") { done = 1 } { print }' "$d/$f" >"$d/$f.new"
	mv "$d/$f.new" "$d/$f"
	expect_fail "adjacent push after ';' on the publish base push line of $f" "$d" "$f" pinned-count
	d="$(fresh)"
	awk '!done && /^\tgit push --no-follow-tags/ { done = 1; next } { print }' "$d/$f" >"$d/$f.new"
	mv "$d/$f.new" "$d/$f"
	expect_fail "publish push removed from $f" "$d" "$f" pinned-count
	d="$(fresh)"
	printf '%s\n' 'run(["git", "push", "origin"])' >>"$d/$f"
	expect_fail "argv-form push in $f (no argv carve-out)" "$d" "$f" non-markdown
done

d="$(fresh)"
f=plugins/skein/skills/fan-out/publish-helper.sh
printf '#!/usr/bin/env bash\ngit push origin main\n' >"$d/$f"
expect_fail "push in a sibling script of fan-out.sh (carve-out is one file)" "$d" "$f" non-markdown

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
f=plugins/skein/skills/review-gauntlet/SKILL.md
echo 'Then run just push origin main.' >>"$d/$f"
expect_fail "just push in an unlisted skill file" "$d" "$f" just-push

d="$(fresh)"
f=plugins/skein/skills/conduct/lib/helper.sh
mkdir -p "$(dirname "$d/$f")"
printf '#!/usr/bin/env bash\njust push\n' >"$d/$f"
expect_fail "just push in a .sh file" "$d" "$f" just-push

d="$(fresh)"
printf '%s\n' 'Run just pushd or just push-notes, never a pushed tag.' >>"$d/plugins/skein/skills/review-gauntlet/SKILL.md"
if scan_tree "$d" >/dev/null; then
	pass "positive control: just pushd and just push-notes are not 'just push'"
else
	fail "positive control: 'just pushd' and 'just push-notes' must not count as 'just push'"
fi

if [[ -z "$(grep -rIE "$JUST_PUSH_RE" "$ROOT_DIR/plugins" || true)" ]]; then
	pass "the real plugins/ tree has zero 'just push' occurrences"
else
	fail "the real plugins/ tree must hold zero 'just push' occurrences"
fi

d="$(fresh)"
f=plugins/skein/skills/release/references/step-5-tag.md
echo 'Then run git -c advice.x=false push origin main.' >>"$d/$f"
expect_fail "git -c option form push in $f" "$d" "$f" pinned-count

d="$(fresh)"
f=plugins/skein/skills/release/references/step-5-tag.md
echo 'Then run git --no-pager push origin main.' >>"$d/$f"
expect_fail "git --long-option form push in $f" "$d" "$f" pinned-count

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
printf 'Then run git\tpush origin main.\n' >>"$d/$f"
expect_fail "tab-separated push in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
echo 'Then run git -C "my repo" push origin topic.' >>"$d/$f"
expect_fail "quoted-path git -C push in an unlisted skill file" "$d" "$f" unlisted-file

for form in 'git --work-tree /x push origin main' 'git --git-dir="$D" push origin main'; do
	d="$(fresh)"
	f=plugins/skein-codex/skills/release/references/step-5-tag.md
	echo "Then run $form." >>"$d/$f"
	expect_fail "separate or quoted long-option value ($form) in $f" "$d" "$f" pinned-count
done

for form in 'git "push" origin topic' "git 'push' origin topic"; do
	d="$(fresh)"
	f=plugins/skein/skills/review-gauntlet/SKILL.md
	echo "Then run $form." >>"$d/$f"
	expect_fail "quoted push subcommand ($form) in an unlisted skill file" "$d" "$f" unlisted-file
done

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
echo 'Then run git -C"$dir" push origin topic.' >>"$d/$f"
expect_fail "attached-value git -C push in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
printf 'Then run git \\\n  push origin main.\n' >>"$d/$f"
expect_fail "backslash-continued push in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
printf 'Then run git -C dir\npush origin main.\n' >>"$d/$f"
expect_fail "push split after git options in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
f=plugins/skein/skills/conduct/lib/helper.py
mkdir -p "$(dirname "$d/$f")"
printf 'subprocess.run(\n    [\n        "git",\n        "push",\n    ]\n)\n' >"$d/$f"
expect_fail "argv push with one element per line in a .py file" "$d" "$f" non-markdown

for code in 'subprocess.run(["git", "-C", root, "push"])' '_git(["-C", wt, "push"])' 'run(["git", "--git-dir", "/x", "push"])'; do
	d="$(fresh)"
	f=plugins/skein/skills/conduct/lib/helper.py
	mkdir -p "$(dirname "$d/$f")"
	printf '%s\n' "$code" >"$d/$f"
	expect_fail "argv push with options before push ($code) in a .py file" "$d" "$f" non-markdown
done

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
printf '%s\n' 'Then run git -C path\ with\ spaces push origin topic.' >>"$d/$f"
expect_fail "escaped-space git -C push in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
f=plugins/skein/skills/review-gauntlet/SKILL.md
printf '%s\n' 'Then run git -C path\ with\ spaces' 'push origin topic.' >>"$d/$f"
expect_fail "escaped-space git -C push split across lines in an unlisted skill file" "$d" "$f" unlisted-file

d="$(fresh)"
printf '%s\n' 'The worker never git pushes; git pushd is a shell builtin.' >>"$d/plugins/skein/skills/review-gauntlet/SKILL.md"
f=plugins/skein/skills/conduct/lib/helper.py
mkdir -p "$(dirname "$d/$f")"
printf '%s\n' 'events.append("push")' 'sub.add_parser("push", help=x)' 'MODES = ("push", "pull")' >"$d/$f"
if scan_tree "$d" >/dev/null; then
	pass "positive control: push-like prose and non-git \"push\" calls are not pushes"
else
	fail "positive control: 'git pushes', 'git pushd' and non-git (\"push\", ...) calls must not count as pushes"
fi

d="$(fresh)"
printf '%s\n' 'git --no-pager stash push' >>"$d/plugins/skein/skills/conduct/SKILL.md"
f=plugins/skein/skills/conduct/lib/helper.py
mkdir -p "$(dirname "$d/$f")"
printf '%s\n' '_git(["stash", "push"])' 'run(["git", "--no-pager", "stash", "push"])' >"$d/$f"
if scan_tree "$d" >/dev/null; then
	pass "positive control: option-form and argv-form stash pushes are not pushes"
else
	fail "positive control: option-form and argv-form stash pushes must not count as pushes"
fi

# 5. Registration.
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-no-ungated-push.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-no-ungated-push.sh is not registered in any recipe reachable from ci"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
