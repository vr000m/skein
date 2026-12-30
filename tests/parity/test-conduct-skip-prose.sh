#!/usr/bin/env bash
# test-conduct-skip-prose.sh — pin the conduct handback and test command prose,
# the dev-plan Validation cmd wording, the README conduct row's harness scope,
# and the AGENTS.md conduct summary (found by its `skein:conduct` token).
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal text containing backticks
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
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

has() {
	local body="$1" needle="$2" description="$3"
	if grep -qF -- "$needle" <<<"$body"; then
		pass "$description"
	else
		fail "$description (missing $needle)"
	fi
}

has_content() {
	local content="$1" label="$2" name="$3"
	if [[ "$content" =~ [^[:space:]] ]]; then
		pass "$label: $name section has content"
	else
		fail "$label: could not extract $name section content"
	fi
}

check_old_prose() {
	local path="$1" label="$2"
	if grep -qiE 'skipped with warning|skip flag|skipped-with-warning|falls back to safe defaults' "$path"; then
		fail "$label: old skip prose remains"
	else
		pass "$label: old skip prose is absent"
	fi
}

section() {
	awk -v heading="$2" '
		$0 == heading { found = 1; next }
		found && /^#{1,4} / { exit }
		found { print }
	' "$1"
}

line_of() {
	awk -v text="$2" 'index($0, text) { print NR; exit }' <<<"$1"
}

check_mirror() {
	local label="$1" skill="$2" body resolve_heading spawn_heading resolve spawn run commit fallbacks resolve_line spawn_line
	local override slot npm pytest make just
	body="$(cat "$skill")"
	resolve_heading='### Step 2b — Resolve the test command'
	spawn_heading='### Step 3 — Fill and spawn subagent prompts'
	resolve="$(section "$skill" "$resolve_heading")"
	spawn="$(section "$skill" "$spawn_heading")"
	run="$(section "$skill" '### Step 5 — Run tests')"
	commit="$(section "$skill" '### Step 8 — Phase-boundary commit')"
	fallbacks="$(section "$skill" '## Fallbacks')"

	has_content "$resolve" "$label" resolve
	has_content "$spawn" "$label" spawn
	has_content "$run" "$label" run
	has_content "$commit" "$label" commit
	has_content "$fallbacks" "$label" fallbacks

	resolve_line="$(line_of "$body" "$resolve_heading")"
	spawn_line="$(line_of "$body" "$spawn_heading")"
	if [[ -n "$resolve_line" && -n "$spawn_line" && "$resolve_line" -lt "$spawn_line" ]]; then
		pass "$label: resolve heading precedes spawn heading"
	else
		fail "$label: resolve heading must precede spawn heading"
	fi
	check_old_prose "$skill" "$label conduct"

	if grep -qE '^\| `--no-tests` \|' "$skill"; then
		pass "$label: flag table lists --no-tests"
	else
		fail "$label: flag table lacks --no-tests"
	fi
	if grep -qE '^argument-hint:.*\[--no-tests\]' "$skill"; then
		pass "$label: argument-hint lists --no-tests"
	else
		fail "$label: argument-hint lacks --no-tests"
	fi
	has "$resolve" 'hand back before spawning any worker' "$label: missing command hands back before spawning"
	has "$resolve" "/conduct --resume <plan-path> --test-cmd '<cmd>'" "$label: handback gives the test override command"
	has "$resolve" 'Add a **Test command:** slot, then resume: /conduct --resume <plan-path>' "$label: handback gives the plan-edit command"
	has "$resolve" '/conduct --resume <plan-path> --no-tests' "$label: handback gives the explicit skip command"
	has "$commit" '`Tests: skipped (no test command)` in that paragraph immediately before `Conducted-By`' "$label: skip trailer precedes Conducted-By"
	has "$fallbacks" '`--no-tests` allows that phase to proceed' "$label: Fallbacks describes the opt-in"

	override="$(line_of "$resolve" '`--test-cmd CMD`')"
	slot="$(line_of "$resolve" '`**Test command:**` slot')"
	npm="$(line_of "$resolve" '`package.json` with a `scripts.test` entry')"
	pytest="$(line_of "$resolve" '`pyproject.toml` with `[tool.pytest.ini_options]`')"
	make="$(line_of "$resolve" '`Makefile` with an explicit `test` rule in Make'"'"'s parsed database')"
	just="$(line_of "$resolve" '→ `just test`')"
	if [[ -n "$override" && -n "$slot" && -n "$npm" && -n "$pytest" && -n "$make" && -n "$just" &&
		"$override" -lt "$slot" && "$slot" -lt "$npm" && "$npm" -lt "$pytest" &&
		"$pytest" -lt "$make" && "$make" -lt "$just" ]]; then
		pass "$label: resolve step probes in order through just test"
	else
		fail "$label: resolve step must check flag, slot, package.json, pyproject, Makefile, then just test"
	fi
	has "$run" 'Run the resolved command' "$label: Step 5 runs the resolved command"
	if grep -qF 'just ci' <<<"$resolve"$'\n'"$run" ||
		grep -qE 'package\.json|pyproject\.toml|Makefile|[Jj]ustfile|just test|--test-cmd' <<<"$run"; then
		fail "$label: probe list belongs in the resolve step and must exclude just ci"
	else
		pass "$label: Step 5 has no probes and neither step contains just ci"
	fi
	if grep -qF 'Runs after tests pass, before the boundary commit' "$skill"; then
		fail "$label: Validation cmd slot omits the --no-tests skip path"
	else
		pass "$label: Validation cmd slot does not claim it runs only after passing tests"
	fi
}

check_template() {
	local label="$1" path="$2"
	check_old_prose "$path" "$label dev-plan template"
	has "$(cat "$path")" 'If no test command resolves for a phase, `/conduct` hands back to the user before spawning workers.' "$label: dev-plan template describes the handback"
	has "$(cat "$path")" 'a check that runs after tests pass or after an explicit test skip the runner allows, before the boundary commit' "$label: dev-plan template Validation cmd covers an allowed test skip"
}

check_dev_plan_skill() {
	local label="$1" path="$2"
	check_old_prose "$path" "$label dev-plan SKILL.md"
	if grep -qiE 'degraded-mode warning' "$path"; then
		fail "$label dev-plan SKILL.md: still promises a degraded-mode warning"
	else
		pass "$label dev-plan SKILL.md: no degraded-mode warning promised"
	fi
	has "$(cat "$path")" 'If no test command resolves for a phase, `/conduct` hands back to the user before spawning workers.' "$label: dev-plan SKILL.md describes the handback"
	has "$(cat "$path")" 'after tests pass or are explicitly skipped under `--no-tests`' "$label: dev-plan SKILL.md Validation cmd covers --no-tests"
}

check_mirror claude "$SKILL_VIEW/plugins/skein/skills/conduct/SKILL.md"
check_mirror codex "$SKILL_VIEW/plugins/skein-codex/skills/conduct/SKILL.md"
check_dev_plan_skill claude "$SKILL_VIEW/plugins/skein/skills/dev-plan/SKILL.md"
check_dev_plan_skill codex "$SKILL_VIEW/plugins/skein-codex/skills/dev-plan/SKILL.md"
check_template claude "$ROOT_DIR/plugins/skein/skills/dev-plan/template.md"
check_template codex "$ROOT_DIR/plugins/skein-codex/skills/dev-plan/template.md"
check_template pi "$ROOT_DIR/plugins/skein-pi/skills/dev-plan/references/template.md"

# README conduct row: --test-cmd/--no-tests and the no-command handback are
# Claude and Codex only (Pi conduct is unchanged, D4).
conduct_row="$(grep -E '^\| conduct \|' "$ROOT_DIR/README.md" || true)"
has "$conduct_row" 'on Claude and Codex, hands back before spawning when no test command resolves' "README conduct row scopes the handback to Claude and Codex"
has "$conduct_row" 'Pi has neither flag' "README conduct row says Pi lacks --test-cmd and --no-tests"

# The AGENTS.md summary is found by its `skein:conduct` token, not its list
# number, so renumbering the workflow list cannot break or blind this check.
agents_conduct_entry() {
	grep -E '^[0-9]+\. `skein:conduct`' "$1" || true
}
agents_conduct="$(agents_conduct_entry "$ROOT_DIR/AGENTS.md")"
has "$agents_conduct" 'test command does not resolve' "AGENTS.md conduct summary names the no-test-command handback"
has "$agents_conduct" '`--no-tests` is the explicit opt-in' "AGENTS.md conduct summary names the --no-tests opt-in"
renumbered="$(mktemp)"
sed -E 's/^[0-9]+\. `skein:conduct`/99. `skein:conduct`/' "$ROOT_DIR/AGENTS.md" >"$renumbered"
has "$(agents_conduct_entry "$renumbered")" '`--no-tests` is the explicit opt-in' "AGENTS.md conduct summary is still found after the list is renumbered"
rm -f "$renumbered"

# No CHANGELOG pin: a version-bounded region goes blind after the next release,
# and an [Unreleased]-bounded one fails once the release moves the entry.

# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT_DIR/scripts/lib/ci-reachable.sh"
if CI_JUSTFILE="$ROOT_DIR/justfile" ci_recipe_registered tests/parity/test-conduct-skip-prose.sh; then
	pass "registered in a recipe reachable from ci"
else
	fail "tests/parity/test-conduct-skip-prose.sh is not registered in any recipe reachable from ci"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
