#!/usr/bin/env bash
# Executes the Claude SKILL.md terminal design delta sink fence in scratch
# repos. The Codex twin is pinned by string assertions only; nothing else runs
# the Claude block, so its base/head/branch derivation for `pr:<N>`, a branch
# and a range had no executed coverage.
# shellcheck disable=SC2016,SC2030,SC2031,SC2034  # literal fixtures; per-case subshells set CLAUDE_PLUGIN_ROOT; PLAN_PATH is read by the sourced SKILL.md fence.

set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
PLUGIN_ROOT="$ROOT_DIR/plugins/skein"
# SKILL_MD may be overridden to run the suite against a mutated copy.
SKILL_MD="${SKILL_MD:-$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")/plugins/skein/skills/review-gauntlet/SKILL.md}"
LIB="$PLUGIN_ROOT/skills/review-gauntlet/lib"
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/skein-sink-claude.XXXXXX")"
trap 'rm -rf "$WORKDIR"' EXIT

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

check() {
	local label="$1"
	shift
	if "$@"; then
		pass "$label"
	else
		fail "$label"
	fi
}

# The fence defines run_design_delta_sink and then calls it. Keep only the
# definition so each case can set its inputs first.
SINK_FN="$WORKDIR/sink-fn.sh"
sed -n '/^run_design_delta_sink() {$/,/^run_design_delta_sink || true$/p' "$SKILL_MD" | sed '$d' >"$SINK_FN"
if [[ ! -s "$SINK_FN" ]] || ! grep -q '^}$' "$SINK_FN"; then
	echo "FAIL: could not extract run_design_delta_sink from $SKILL_MD"
	exit 1
fi
AUTO_FN="$WORKDIR/auto-fn.sh"
sed -n '/^prepare_auto_chain_full_state() {$/,/^}$/p' "$SKILL_MD" >"$AUTO_FN"
if [[ ! -s "$AUTO_FN" ]] || ! grep -q '^}$' "$AUTO_FN"; then
	echo "FAIL: could not extract prepare_auto_chain_full_state from $SKILL_MD"
	exit 1
fi

PLAN_NAME=20261016-feature-widget.md
RANGE_PLAN=20261016-unrelated-name.md

init_repo() {
	local repo="$1"
	mkdir -p "$repo/docs/dev_plans"
	git -C "$repo" init -q -b main
	git -C "$repo" config user.name test
	git -C "$repo" config user.email test@example.invalid
	git -C "$repo" config commit.gpgsign false
	printf '# Plans\n' >"$repo/docs/dev_plans/README.md"
	git -C "$repo" add docs/dev_plans/README.md
	git -C "$repo" commit -qm base
}

write_plan() {
	local repo="$1" name="$2"
	printf '# Plan\n\n## Objective\n\nx\n\n<!-- reviewed: 2026-10-16 @ aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa -->\n\n## Findings\n\nExisting.\n\n## Progress\n\nDone.\n' \
		>"$repo/docs/dev_plans/$name"
	git -C "$repo" add "docs/dev_plans/$name"
	git -C "$repo" commit -qm "plan $name"
}

# new_fixture <name> <plan-name> -> repo on feature/widget with one changed plan
new_fixture() {
	local repo="$WORKDIR/$1"
	init_repo "$repo"
	git -C "$repo" switch -qc feature/widget
	write_plan "$repo" "$2"
	printf '%s\n' "$repo"
}

# write_round <run-dir> <n> <summary>
write_round() {
	mkdir -p "$1/round-$2"
	jq -cn --arg summary "$3" \
		'{claimed:[],design_deltas:[{file:"lib/a.sh",summary:$summary,decision:"d",rationale:"r",cells:"c"}]}' \
		>"$1/round-$2/fixer-report.json"
}

# run_sink <repo> <target> <rounds> [plan-path] [path-prefix]
# Prints the sink's stdout then "rc=<n>"; stderr goes to $WORKDIR/sink.err.
# The ledger gets <rounds> completed-round entries. A setup_hook function
# defined by the caller runs with the run dir to create the round dirs.
run_sink() {
	local repo="$1" target="$2" rounds="$3" plan="${4:-}" prefix="${5:-}"
	(
		cd "$repo"
		export CLAUDE_PLUGIN_ROOT="${SINK_PLUGIN_ROOT:-$PLUGIN_ROOT}"
		[[ -z "$prefix" ]] || export PATH="$prefix:$PATH"
		# shellcheck source=/dev/null
		. "$LIB/gauntlet-common.sh"
		canonical_target="$target"
		ledger_path="$(gc_ledger_path "$canonical_target" claude)"
		"$LIB/convergence-ledger.sh" --init --force --ledger "$ledger_path" --target "$canonical_target" >/dev/null
		run_dir="$("$LIB/convergence-ledger.sh" --run-dir --ledger "$ledger_path")"
		jq --argjson n "$rounds" '.rounds = [range($n) | {}]' "$ledger_path" >"$ledger_path.tmp"
		mv "$ledger_path.tmp" "$ledger_path"
		if declare -F setup_hook >/dev/null; then setup_hook "$run_dir"; fi
		PLAN_PATH="$plan"
		# shellcheck source=/dev/null
		. "$SINK_FN"
		case "${SINK_ENV_MODE:-}" in
		no-python)
			mkdir "$repo/bin"
			for tool in awk bash basename cat chmod cmp cp cut dirname env find git grep head iconv jq mkdir mktemp mv rm sed shasum sort stat tail tr wc; do
				ln -s "$(command -v "$tool")" "$repo/bin/$tool"
			done
			PATH="$repo/bin"
			! command -v python3 || exit 1
			;;
		scrubbed-env)
			mkdir "$repo/nested"
			cd "$repo/nested"
			export GIT_CEILING_DIRECTORIES="$repo" GIT_WORK_TREE="$WORKDIR"
			;;
		esac
		set +e
		if [[ "${SINK_HOSTILE_GIT:-false}" == true ]]; then
			GIT_INDEX_FILE=/nonexistent GIT_DIR=/nonexistent GIT_WORK_TREE="$WORKDIR" \
				GIT_CEILING_DIRECTORIES="$repo" GIT_LITERAL_PATHSPECS=1 run_design_delta_sink
		else
			run_design_delta_sink
		fi
		echo "rc=$?"
	) 2>"$WORKDIR/sink.err"
}

# plan_has <repo> <needle> [plan-name]
plan_has() {
	grep -Fq -- "$2" "$1/docs/dev_plans/${3:-$PLAN_NAME}"
}

# --- 1. implicit branch target: plan found from the diff, rounds in order ----
repo="$(new_fixture implicit "$PLAN_NAME")"
setup_hook() {
	write_round "$1" 2 round-two
	write_round "$1" 10 round-ten
	write_round "$1" 11 beyond-ledger
}
out="$(run_sink "$repo" branch:feature/widget 10)"
unset -f setup_hook
check "implicit branch: prints the plan path" grep -Fq "Design deltas: docs/dev_plans/$PLAN_NAME" <<<"$out"
check "implicit branch: sink exits 0" grep -Fq 'rc=0' <<<"$out"
check "implicit branch: round 2 delta written" plan_has "$repo" 'Summary: "round-two"'
check "implicit branch: round 10 delta written" plan_has "$repo" 'Summary: "round-ten"'
check "implicit branch: a round beyond the ledger is not read" bash -c '! grep -Fq "beyond-ledger" "$1"' _ "$repo/docs/dev_plans/$PLAN_NAME"
check "implicit branch: rounds are in numeric order" bash -c '
	two="$(grep -n "Summary: \"round-two\"" "$1" | cut -d: -f1)"
	ten="$(grep -n "Summary: \"round-ten\"" "$1" | cut -d: -f1)"
	[[ -n "$two" && -n "$ten" && "$two" -lt "$ten" ]]' _ "$repo/docs/dev_plans/$PLAN_NAME"

# --- 2. a finished sink leaves the run dir clearable by a fresh --init -------
(
	cd "$repo"
	export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"
	# shellcheck source=/dev/null
	. "$LIB/gauntlet-common.sh"
	lp="$(gc_ledger_path branch:feature/widget claude)"
	"$LIB/convergence-ledger.sh" --init --force --ledger "$lp" --target branch:feature/widget >/dev/null 2>"$WORKDIR/init.err"
	echo "$lp" >"$WORKDIR/init.ledger"
)
lp="$(cat "$WORKDIR/init.ledger")"
check "fresh --init clears the stale run dir with no warning" bash -c '
	! grep -q "leaving" "$1" && [[ ! -e "${2%.json}" ]]' _ "$WORKDIR/init.err" "$lp"

# --- 3. explicit range endpoints (two-dot and three-dot) ---------------------
# The plan name has no branch-slug match, so only the range diff can find it.
range_n=0
for range in 'branch:main..feature/widget' 'branch:main...feature/widget'; do
	range_n=$((range_n + 1))
	repo="$(new_fixture "range-$range_n" "$RANGE_PLAN")"
	setup_hook() { write_round "$1" 1 range-delta; }
	out="$(run_sink "$repo" "$range" 1)"
	unset -f setup_hook
	check "range $range: plan from the range diff" grep -Fq "Design deltas: docs/dev_plans/$RANGE_PLAN" <<<"$out"
	check "range $range: delta written" plan_has "$repo" 'Summary: "range-delta"' "$RANGE_PLAN"
done

# --- 4. pr:<N> through a fake gh ---------------------------------------------
# The checkout sits on a branch with an extra, unrelated plan. A HEAD-based
# derivation would see two changed plans and report "ambiguous"; the PR's own
# base/head OIDs see exactly one.
repo="$(new_fixture pr "$RANGE_PLAN")"
base_oid="$(git -C "$repo" rev-parse main)"
head_oid="$(git -C "$repo" rev-parse feature/widget)"
git -C "$repo" switch -qc elsewhere
write_plan "$repo" 20261016-other-thing.md
fake_bin="$WORKDIR/fake-gh-bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/gh" <<EOF
#!/usr/bin/env bash
[[ "\$1 \$2 \$3" == "pr view 42" ]] || exit 2
printf '{"baseRefOid":"$base_oid","headRefOid":"$head_oid","headRefName":"feature/widget"}\n'
EOF
chmod +x "$fake_bin/gh"
setup_hook() { write_round "$1" 1 pr-delta; }
out="$(run_sink "$repo" pr:42 1 "" "$fake_bin")"
unset -f setup_hook
check "pr: plan from gh base/head OIDs, not the checked-out HEAD" grep -Fq "Design deltas: docs/dev_plans/$RANGE_PLAN" <<<"$out"
check "pr: delta written" plan_has "$repo" 'Summary: "pr-delta"' "$RANGE_PLAN"

# gh failure: the sink must degrade to the sidecar and leave the plan alone.
repo="$(new_fixture pr-fail "$RANGE_PLAN")"
fail_bin="$WORKDIR/fail-gh-bin"
mkdir -p "$fail_bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$fail_bin/gh"
chmod +x "$fail_bin/gh"
before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$RANGE_PLAN")"
setup_hook() { write_round "$1" 1 sidecar-delta; }
out="$(run_sink "$repo" pr:42 1 "" "$fail_bin")"
unset -f setup_hook
check "pr: gh failure leaves the plan unchanged" bash -c '[[ "$(git -C "$1" hash-object "$1/docs/dev_plans/$2")" == "$3" ]]' _ "$repo" "$RANGE_PLAN" "$before"
check "pr: gh failure routes deltas to the .gauntlet sidecar" bash -c 'grep -Fq "Design deltas: .gauntlet/design-deltas-" <<<"$1"' _ "$out"
check "pr: sidecar holds the delta" bash -c 'grep -Fl "Summary: \"sidecar-delta\"" "$1"/.gauntlet/design-deltas-*.md >/dev/null' _ "$repo"

# --- 5. explicit --plan ------------------------------------------------------
repo="$(new_fixture explicit 20261016-nothing-relevant.md)"
write_plan "$repo" "$PLAN_NAME"
setup_hook() { write_round "$1" 1 explicit-delta; }
out="$(run_sink "$repo" branch:feature/widget 1 "docs/dev_plans/$PLAN_NAME")"
unset -f setup_hook
check "explicit --plan wins over resolution" grep -Fq "Design deltas: docs/dev_plans/$PLAN_NAME" <<<"$out"

# --- 6. missing context: warn and skip, never write below / -----------------
repo="$(new_fixture unset "$PLAN_NAME")"
out="$(
	cd "$repo"
	export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"
	unset canonical_target ledger_path run_dir
	# shellcheck source=/dev/null
	. "$SINK_FN"
	run_design_delta_sink 2>&1
	echo "rc=$?"
)"
check "unset context: sink warns and skips" grep -Fq 'skipping' <<<"$out"
check "unset context: sink exits 0" grep -Fq 'rc=0' <<<"$out"
check "unset context: no filesystem-root write attempted" bash -c '! grep -Eq "Read-only file system|Permission denied" <<<"$1"' _ "$out"

# --- 7. a symlinked working file is refused, never followed ------------------
repo="$(new_fixture symlink "$PLAN_NAME")"
outside="$WORKDIR/outside-target"
: >"$outside"
setup_hook() {
	local target_key
	target_key="$(printf '%s' "$(basename "${ledger_path%.json}")" | gc_sha1)"
	ln -s "$outside" "${1%/*}/design-deltas-$target_key.items.jsonl"
	write_round "$1" 1 symlink-delta
}
out="$(run_sink "$repo" branch:feature/widget 1)"
unset -f setup_hook
check "symlinked working file: nothing written through the link" bash -c '[[ ! -s "$1" ]]' _ "$outside"
check "symlinked working file: sink still exits 0" grep -Fq 'rc=0' <<<"$out"
check "legacy predictable symlink is ignored by private scratch collection" plan_has "$repo" 'Summary: "symlink-delta"'

# --- 8. seam-tripwire escalation is sidecar-only -----------------------------
# The escalation is resumable, and apply-auto-fix-code.sh refuses a dirty
# worktree on --resume, so even a diff-touched plan must stay byte-identical.
# probe_seam [sink-fn] [reason] -> 0 when no tracked file changed, the sidecar
# holds the delta and the sink prints the escalation reason
probe_seam() {
	local repo before out reason="${2:-seam-tripwire escalation is sidecar-only}"
	repo="$(new_fixture "seam-$RANDOM" "$PLAN_NAME")"
	before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")"
	setup_hook() { write_round "$1" 1 seam-delta; }
	out="$(SINK_FN="${1:-$SINK_FN}" design_delta_sidecar_reason="$reason" run_sink "$repo" branch:feature/widget 1)"
	unset -f setup_hook
	[[ "$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")" == "$before" ]] &&
		git -C "$repo" diff --quiet &&
		grep -Fq 'Design deltas: .gauntlet/design-deltas-' <<<"$out" &&
		grep -Fq "($reason)" <<<"$out" &&
		grep -Fl 'Summary: "seam-delta"' "$repo"/.gauntlet/design-deltas-*.md >/dev/null 2>&1
}
check "seam escalation: plan bytes unchanged, delta lands in the sidecar" probe_seam
# Control: the same fixture without the flag edits the plan, so the probe is not vacuous.
repo="$(new_fixture seam-control "$PLAN_NAME")"
setup_hook() { write_round "$1" 1 seam-delta; }
out="$(run_sink "$repo" branch:feature/widget 1)"
unset -f setup_hook
check "seam control: without the flag the diff-touched plan is the sink" plan_has "$repo" 'Summary: "seam-delta"'
seam_mutant="$WORKDIR/seam-mutant.sh"
sed 's/if \[\[ -n "${design_delta_sidecar_reason:-}" \]\]; then/if false; then/' "$SINK_FN" >"$seam_mutant"
check "mutation: dropping the sidecar-only branch is caught" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$seam_mutant"
if probe_seam "$seam_mutant"; then
	fail "mutation seam-sidecar-only survived its regression probe"
else
	pass "mutation seam-sidecar-only is caught by the executed sink probe"
fi
check "root-cause escalation publishes its own sidecar reason" \
	probe_seam "$SINK_FN" "root-cause stop escalation is sidecar-only"
reason_mutant="$WORKDIR/sidecar-reason-mutant.sh"
sed 's/--sidecar-only "$design_delta_sidecar_reason"/--sidecar-only "seam-tripwire escalation is sidecar-only"/' "$SINK_FN" >"$reason_mutant"
check "mutation: the sidecar reason was hardcoded" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$reason_mutant"
if probe_seam "$reason_mutant" "root-cause stop escalation is sidecar-only"; then
	fail "root-cause escalation reason mutant survived"
else
	pass "root-cause escalation detects a hardcoded seam-tripwire reason"
fi

# The writer must receive --sidecar-only (never a forged --resolution) and
# report its own reason. A shim plugin root logs the writer's argv and stdout.
shim_root="$WORKDIR/shim-root"
mkdir -p "$shim_root/skills/review-gauntlet"
cp -R "$LIB" "$shim_root/skills/review-gauntlet/lib"
cat >"$shim_root/skills/review-gauntlet/lib/write-design-deltas.sh" <<SHIM
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$WORKDIR/writer.args"
"$LIB/write-design-deltas.sh" "\$@" | tee "$WORKDIR/writer.out"
exit "\${PIPESTATUS[0]}"
SHIM
chmod +x "$shim_root/skills/review-gauntlet/lib/write-design-deltas.sh"
# probe_seam_handoff [sink-fn] -> 0 when the writer ran in sidecar-only mode and gave the reason
probe_seam_handoff() {
	local repo before out
	repo="$(new_fixture "seam-handoff-$RANDOM" "$PLAN_NAME")"
	before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")"
	: >"$WORKDIR/writer.args"
	: >"$WORKDIR/writer.out"
	setup_hook() { write_round "$1" 1 seam-delta; }
	out="$(SINK_FN="${1:-$SINK_FN}" SINK_PLUGIN_ROOT="$shim_root" design_delta_sidecar_reason="seam-tripwire escalation is sidecar-only" run_sink "$repo" branch:feature/widget 1)"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		[[ "$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")" == "$before" ]] &&
		grep -Fq -- '--sidecar-only' "$WORKDIR/writer.args" &&
		! grep -Fq -- '--resolution' "$WORKDIR/writer.args" &&
		[[ "$(jq -r '.reason' "$WORKDIR/writer.out")" == 'seam-tripwire escalation is sidecar-only' ]] &&
		grep -Fl 'Summary: "seam-delta"' "$repo"/.gauntlet/design-deltas-*.md >/dev/null 2>&1
}
check "seam escalation: writer gets --sidecar-only and reports its own reason" probe_seam_handoff
# Mutant: the previous forged status-none resolution passed through --resolution.
forged_mutant="$WORKDIR/forged-mutant.sh"
forged_src="$(cat "$SINK_FN")"
forged_old='writer_args+=(--sidecar-only "$design_delta_sidecar_reason")'
forged_new='jq -cn '"'"'{status:"none",plan:"",reason:"seam-tripwire escalation is sidecar-only"}'"'"' >"$resolution_file"; writer_args+=(--resolution "$resolution_file")'
printf '%s\n' "${forged_src/"$forged_old"/$forged_new}" >"$forged_mutant"
check "mutation: sidecar-only handoff was rewritten" bash -c 'grep -Fq -- "$3" "$1" && ! grep -Fq -- "$3" "$2"' _ "$SINK_FN" "$forged_mutant" "$forged_old"
if probe_seam_handoff "$forged_mutant"; then
	fail "mutation forged-resolution survived its regression probe"
else
	pass "mutation forged-resolution is caught by the executed sink probe"
fi

# --- 9. a non-integer ledger round count fails closed ------------------------
# probe_rounds [sink-fn] -> 0 when the sink warns, exits 0 and leaves the plan alone
probe_rounds() {
	local repo before out
	repo="$(new_fixture "rounds-$RANDOM" "$PLAN_NAME")"
	before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")"
	setup_hook() {
		write_round "$1" 1 rounds-delta
		# `.rounds | length` of a number is its absolute value: 1.5 here.
		jq '.rounds = 1.5' "$ledger_path" >"$ledger_path.tmp" && mv "$ledger_path.tmp" "$ledger_path"
	}
	out="$(SINK_FN="${1:-$SINK_FN}" run_sink "$repo" branch:feature/widget 1)"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		grep -Fq 'ledger round count is not an integer' "$WORKDIR/sink.err" &&
		[[ "$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")" == "$before" ]]
}
check "non-integer round count: warning, exit 0, plan unchanged" probe_rounds
# probe_rounds_array [sink-fn] -> 0 when a non-array .rounds fails closed.
# `.rounds | length` of the string "x" is the integer 1, so only the array
# check refuses it.
probe_rounds_array() {
	local repo before out
	repo="$(new_fixture "rounds-array-$RANDOM" "$PLAN_NAME")"
	before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")"
	setup_hook() {
		write_round "$1" 1 rounds-delta
		jq '.rounds = "x"' "$ledger_path" >"$ledger_path.tmp" && mv "$ledger_path.tmp" "$ledger_path"
	}
	out="$(SINK_FN="${1:-$SINK_FN}" run_sink "$repo" branch:feature/widget 1)"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		! grep -Fq 'Design deltas:' <<<"$out" &&
		grep -Fq 'ledger round count is not an integer' "$WORKDIR/sink.err" &&
		[[ "$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")" == "$before" ]]
}
check "non-array rounds: warning, exit 0, no Design deltas line, plan unchanged" probe_rounds_array
array_mutant="$WORKDIR/rounds-array-mutant.sh"
sed 's/\.rounds | select(type == "array") | length/.rounds | length/' "$SINK_FN" >"$array_mutant"
check "mutation: rounds array check was rewritten" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$array_mutant"
if probe_rounds_array "$array_mutant"; then
	fail "mutation rounds-array survived its regression probe"
else
	pass "mutation rounds-array is caught by the executed sink probe"
fi
rounds_mutant="$WORKDIR/rounds-mutant.sh"
sed 's/if \[\[ ! "$round_count" =~ ^\[0-9\]+\$ \]\]; then/if false; then/' "$SINK_FN" >"$rounds_mutant"
check "mutation: rounds integer check was rewritten" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$rounds_mutant"
if probe_rounds "$rounds_mutant"; then
	fail "mutation rounds-integer survived its regression probe"
else
	pass "mutation rounds-integer is caught by the executed sink probe"
fi

# --- 10. a two-dot range records its left endpoint as the review base -------
# The resolver diffs base...head, so plan resolution is the same either way;
# the observable is the persisted scope's base_oid.
# probe_two_dot [sink-fn] -> 0 when base_oid is the left endpoint, not merge-base
probe_two_dot() {
	local repo out side_oid mb_oid
	repo="$(new_fixture "two-dot-$RANDOM" "$RANGE_PLAN")"
	git -C "$repo" switch -qc side main
	printf 'side\n' >"$repo/side.txt"
	git -C "$repo" add side.txt
	git -C "$repo" commit -qm side
	git -C "$repo" switch -q feature/widget
	side_oid="$(git -C "$repo" rev-parse side)"
	mb_oid="$(git -C "$repo" merge-base side feature/widget)"
	[[ "$side_oid" != "$mb_oid" ]] || return 1
	setup_hook() { write_round "$1" 1 two-dot-delta; }
	out="$(SINK_FN="${1:-$SINK_FN}" run_sink "$repo" branch:side..feature/widget 1)"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		[[ "$(jq -r '.base_oid' "$repo"/.gauntlet/design-deltas-*.scope.json)" == "$side_oid" ]]
}
check "two-dot range: left endpoint is the recorded review base" probe_two_dot
two_dot_mutant="$WORKDIR/two-dot-mutant.sh"
sed 's/if \[\[ "$range_kind" == two-dot \]\]; then/if false; then/' "$SINK_FN" >"$two_dot_mutant"
check "mutation: two-dot base rule was rewritten" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$two_dot_mutant"
if probe_two_dot "$two_dot_mutant"; then
	fail "mutation two-dot-left-endpoint survived its regression probe"
else
	pass "mutation two-dot-left-endpoint is caught by the executed sink probe"
fi

# --- 11. option guards on range ends and PR numbers --------------------------
real_git="$(command -v git)"
log_bin="$WORKDIR/log-bin"
mkdir -p "$log_bin"
cat >"$log_bin/git" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$WORKDIR/git.log"
exec "$real_git" "\$@"
EOF
cat >"$log_bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$WORKDIR/gh.log"
exit 1
EOF
chmod +x "$log_bin/git" "$log_bin/gh"

# probe_dash_range <target> [sink-fn] -> 0 when the dash end only reaches git after --end-of-options
probe_dash_range() {
	local repo before out
	repo="$(new_fixture "dash-$RANDOM" "$PLAN_NAME")"
	before="$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")"
	: >"$WORKDIR/git.log"
	setup_hook() { write_round "$1" 1 dash-delta; }
	out="$(SINK_FN="${2:-$SINK_FN}" run_sink "$repo" "$1" 1 "" "$log_bin")"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		[[ "$(git -C "$repo" hash-object "$repo/docs/dev_plans/$PLAN_NAME")" == "$before" ]] &&
		grep -Eq '^(-C [^ ]+ )?(merge-base|rev-parse --verify --quiet) .*--all' "$WORKDIR/git.log" &&
		! grep -E '^(-C [^ ]+ )?(merge-base|rev-parse --verify --quiet) ' "$WORKDIR/git.log" | grep -F -- '--all' | grep -vqF -- '--end-of-options'
}
dash_mutant="$WORKDIR/dash-mutant.sh"
sed 's/ --end-of-options / /' "$SINK_FN" >"$dash_mutant"
check "mutation: option guard was removed" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$dash_mutant"
for dash_target in 'branch:--all..feature/widget' 'branch:main..--all'; do
	check "dash range end $dash_target: reaches git only after --end-of-options" probe_dash_range "$dash_target"
	if probe_dash_range "$dash_target" "$dash_mutant"; then
		fail "mutation option-guard survived for $dash_target"
	else
		pass "mutation option-guard is caught for $dash_target"
	fi
done

# probe_dropped [sink-fn] -> 0 when a writer "dropped" result prints count + reason, never "none"
probe_dropped() {
	local repo out slug reason dropped_root
	for slug in sidecar sidecar-temp became-tracked; do
		case "$slug" in
		sidecar) reason="design-delta sidecar is tracked, non-regular, or cannot be classified" ;;
		sidecar-temp) reason="design-delta sidecar temp path is tracked, non-regular, indeterminate, or occupied" ;;
		became-tracked) reason="design-delta sidecar became tracked, non-regular, or indeterminate before replace" ;;
		esac
		dropped_root="$WORKDIR/dropped-root-$slug-$RANDOM"
		mkdir -p "$dropped_root/skills/review-gauntlet"
		cp -R "$LIB" "$dropped_root/skills/review-gauntlet/lib"
		cat >"$dropped_root/skills/review-gauntlet/lib/write-design-deltas.sh" <<SHIM
#!/usr/bin/env bash
jq -cn --arg reason "$reason" '{sink:"dropped",path:"",reason:\$reason}'
SHIM
		chmod +x "$dropped_root/skills/review-gauntlet/lib/write-design-deltas.sh"
		repo="$(new_fixture "dropped-$slug-$RANDOM" "$PLAN_NAME")"
		setup_hook() { write_round "$1" 1 dropped-delta; }
		out="$(SINK_FN="${1:-$SINK_FN}" SINK_PLUGIN_ROOT="$dropped_root" run_sink "$repo" branch:feature/widget 1)"
		unset -f setup_hook
		grep -Fq 'rc=0' <<<"$out" || return 1
		grep -Fxq "warning: Design deltas: 1 dropped — $reason" "$WORKDIR/sink.err" || return 1
		! grep -Fq 'Design deltas: none' <<<"$out" || return 1
	done
}
check "dropped writer results print their count and reason, never 'none'" probe_dropped
dropped_mutant="$WORKDIR/dropped-mutant.sh"
sed 's/elif \[\[ "\$sink_name" == "dropped" \]\]; then/elif false; then/' "$SINK_FN" >"$dropped_mutant"
check "mutation: dropped branch was rewritten" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$dropped_mutant"
if probe_dropped "$dropped_mutant"; then
	fail "mutation dropped-reporting survived its regression probe"
else
	pass "mutation dropped-reporting is caught by the executed sink probe"
fi

# probe_pr_suffix [sink-fn] -> 0 when a non-numeric PR suffix never reaches gh
probe_pr_suffix() {
	local repo out
	repo="$(new_fixture "prsuffix-$RANDOM" "$PLAN_NAME")"
	: >"$WORKDIR/gh.log"
	setup_hook() { write_round "$1" 1 suffix-delta; }
	out="$(SINK_FN="${1:-$SINK_FN}" run_sink "$repo" 'pr:--repo=evil/x' 1 "" "$log_bin")"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		grep -Fq 'refused non-numeric PR target' "$WORKDIR/sink.err" &&
		[[ ! -s "$WORKDIR/gh.log" ]]
}
check "pr: a non-numeric suffix is refused before gh runs" probe_pr_suffix
pr_mutant="$WORKDIR/pr-mutant.sh"
sed 's/if \[\[ ! "$pr_number" =~ ^\[0-9\]+\$ \]\]; then/if false; then/' "$SINK_FN" >"$pr_mutant"
check "mutation: PR number check was rewritten" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$pr_mutant"
if probe_pr_suffix "$pr_mutant"; then
	fail "mutation pr-numeric survived its regression probe"
else
	pass "mutation pr-numeric is caught by the executed sink probe"
fi

# --- 12. a failed working-file reset never consumes stale state ---------------
# probe_reset [sink-fn] -> 0 when an unwritable stale items file aborts the sink
probe_reset() {
	local repo out
	repo="$(new_fixture "reset-$RANDOM" "$PLAN_NAME")"
	setup_hook() {
		local target_key items
		target_key="$(printf '%s' "$(basename "${ledger_path%.json}")" | gc_sha1)"
		items="${1%/*}/design-deltas-$target_key.items.jsonl"
		write_round "$1" 1 current-delta
		jq -cn '{file:"stale",summary:"stale-delta",decision:"d",rationale:"r",cells:"c"}' >"$items"
		chmod 400 "$items"
	}
	out="$(SINK_FN="${1:-$SINK_FN}" run_sink "$repo" branch:feature/widget 1)"
	unset -f setup_hook
	grep -Fq 'rc=0' <<<"$out" &&
		plan_has "$repo" 'Summary: "current-delta"' &&
		! grep -rqF 'stale-delta' "$repo/.gauntlet" --include='design-deltas-*.md'
}
check "legacy predictable scratch files are ignored while private collection succeeds" probe_reset

# Parameterised twin of the Codex collection-failure cell. This intentionally
# fails until the conductor mirrors the Codex sink block into the Claude skill.
probe_collection_failure() {
	local repo out shim_dir jq_real
	repo="$(new_fixture "collection-failure-$RANDOM" "$PLAN_NAME")"
	shim_dir="$repo/jq-shim"
	jq_real="$(command -v jq)"
	mkdir -p "$shim_dir"
	cat >"$shim_dir/jq" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == -s ]] && exit 9
exec "$REAL_JQ" "$@"
SH
	chmod +x "$shim_dir/jq"
	setup_hook() { write_round "$1" 1 current-delta; }
	out="$(REAL_JQ="$jq_real" SINK_FN="${1:-$SINK_FN}" run_sink "$repo" branch:feature/widget 1 "" "$shim_dir")"
	unset -f setup_hook
	grep -Fq 'Design deltas: unknown — collection failed or the items file is unreadable' "$WORKDIR/sink.err" &&
		! grep -Fq 'Design deltas: none' <<<"$out"
}

probe_report_failure_matrix() {
	local sink_fn="$1" states="${2:-unsafe malformed non-array directory fifo socket}" state repo out report
	for state in $states; do
		repo="$(new_fixture "report-failure-$state-$RANDOM" "$PLAN_NAME")"
		setup_hook() {
			report="$1/round-1/fixer-report.json"
			mkdir -p "${report%/*}"
			case "$state" in
			unsafe)
				printf '{"design_deltas":[]}\n' >"$repo/outside-report.json"
				ln -s "$repo/outside-report.json" "$report"
				;;
			malformed) printf '{bad json\n' >"$report" ;;
			non-array) printf '{"design_deltas":{}}\n' >"$report" ;;
			directory) mkdir "$report" ;;
			fifo) mkfifo "$report" ;;
			socket)
				(cd "${report%/*}" && python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "${report##*/}") || {
					: >"$repo/socket-unavailable"
					return 0
				}
				;;
			esac
		}
		out="$(SINK_FN="$sink_fn" run_sink "$repo" branch:feature/widget 1)" || return 1
		unset -f setup_hook
		[[ "$state" == socket && -f "$repo/socket-unavailable" ]] && continue
		grep -Fq 'Design deltas: unknown — one or more selected fixer reports could not be collected' "$WORKDIR/sink.err" || return 1
		! grep -Fq 'Design deltas: none' <<<"$out" || return 1
	done
}

check "Claude full-mode report-failure table maps unsafe, malformed, non-array, and non-regular inputs to unknown" probe_report_failure_matrix "$SINK_FN"
collection_total_mutant="$WORKDIR/collection-total-mutant.sh"
sed '/if \[\[ "\$collection_complete" != true \]\]; then/,/^[[:space:]]*fi$/d' "$SINK_FN" >"$collection_total_mutant"
if probe_report_failure_matrix "$collection_total_mutant"; then
	fail "mutation removing total collection completeness survived the Claude report-failure table"
else
	pass "Claude report-failure table catches removal of total collection completeness"
fi
nonregular_report_mutant="$WORKDIR/nonregular-report-mutant.sh"
awk '
	/if \[\[ ! -f "\$report" \]\]; then/ {
		print "    [[ -f \"$report\" ]] || continue"
		skipping = 1
		next
	}
	skipping && /^[[:space:]]*fi$/ { skipping = 0; next }
	!skipping { print }
' "$SINK_FN" >"$nonregular_report_mutant"
if probe_report_failure_matrix "$nonregular_report_mutant" directory; then
	fail "mutation accepting existing non-regular fixer reports survived the Claude state table"
else
	pass "Claude report-failure table catches removal of the regular-file predicate"
fi
check "Claude mirror pending: failed jq collection with non-empty items reports unknown, never none" probe_collection_failure

# --- 12b. triage reports are selected by the stop record ---------------------
# Invariant: a round contributes one strict report per `triaged` stop with
# `triage_path: fixer` at that stop_round, keyed by the first 12 hex of its
# key; the legacy name stands in only for a lone qualifying stop. A selected
# report that is missing or malformed makes the collection unknown; a missing
# ordinary fixer-report.json stays a known empty contribution.
TK1="$(printf '1%.0s' {1..64})"
TK2="$(printf '2%.0s' {1..64})"

# triage_report <path> <summary> — a one-delta report.
triage_report() {
	jq -cn --arg summary "$2" \
		'{claimed:[],design_deltas:[{file:"lib/t.sh",summary:$summary,decision:"d",rationale:"r",cells:"c"}]}' >"$1"
}

# stops <run-dir> <spec>... — spec is "key status path stop_round [triage_round]";
# path - is none. A closed stop's triage_round defaults to its stop_round, the
# only value the helper's record validator accepts; pass a JSON value to break it.
stops() {
	local run="$1" spec key status path round triage
	shift
	for spec in "$@"; do
		read -r key status path round triage <<<"$spec"
		jq -cn --arg k "$key" --arg s "$status" --arg p "$path" --argjson r "$round" \
			--argjson t "${triage:-$round}" \
			'{key: $k, cluster: {}, status: $s, stop_round: $r}
			 + (if $p == "-" then {} else {triage_path: $p} end)
			 + (if $s == "triaged" then {triage_commit: ($k[:40])} else {} end)
			 + (if $s == "triaged" or $s == "waived" then {triage_round: $t} else {} end)'
	done | jq -cs '{v: 1, stops: .}' >"$run/root-cause-stop.json"
}

# provenance_setup <run-dir> <cell> — the stop record and reports of one cell.
provenance_setup() {
	local r1="$1/round-1" number
	mkdir -p "$r1"
	case "$2" in
	keyed)
		stops "$1" "$TK1 triaged fixer 1"
		triage_report "$r1/triage-report-${TK1:0:12}.json" keyed-delta
		triage_report "$r1/triage-report.json" legacy-shadowed
		;;
	legacy)
		stops "$1" "$TK1 triaged fixer 1"
		triage_report "$r1/triage-report.json" legacy-delta
		;;
	multiple)
		stops "$1" "$TK1 triaged fixer 1" "$TK2 triaged fixer 1"
		triage_report "$r1/triage-report-${TK1:0:12}.json" first-delta
		triage_report "$r1/triage-report-${TK2:0:12}.json" second-delta
		;;
	multiple-legacy)
		stops "$1" "$TK1 triaged fixer 1" "$TK2 triaged fixer 1"
		triage_report "$r1/triage-report.json" legacy-delta
		;;
	missing) stops "$1" "$TK1 triaged fixer 1" ;;
	two-objects)
		stops "$1" "$TK1 triaged fixer 1"
		printf '{"design_deltas":[]} {"design_deltas":[]}\n' >"$r1/triage-report-${TK1:0:12}.json"
		;;
	nan)
		stops "$1" "$TK1 triaged fixer 1"
		printf '{"design_deltas":[],"n":NaN}\n' >"$r1/triage-report-${TK1:0:12}.json"
		;;
	ordinary-finite | ordinary-nan | ordinary-infinity | ordinary-overflow)
		case "$2" in
		ordinary-finite) number='0,1e308' ;;
		ordinary-nan) number=NaN ;;
		ordinary-infinity) number=-Infinity ;;
		ordinary-overflow) number=1e400 ;;
		esac
		printf '{"design_deltas":[{"file":"a.sh","summary":"numeric-report-delta","decision":"d","rationale":"r","cells":"c"}],"metadata":{"numbers":[%s]}}\n' \
			"$number" >"$r1/fixer-report.json"
		;;
	ordinary-lone-low | ordinary-lone-key | ordinary-duplicate | ordinary-shadowed-nan | ordinary-valid-unicode)
		case "$2" in
		ordinary-lone-low) bad='"metadata":{"array":["\udc00"]}' ;;
		ordinary-lone-key) bad='"metadata":{"\udfff":1}' ;;
		ordinary-duplicate) bad='"metadata":{"😀":1,"\ud83d\ude00":2}' ;;
		ordinary-shadowed-nan) bad='"metadata":{"n":NaN,"n":0}' ;;
		ordinary-valid-unicode) bad='"metadata":{"n":"\ud83d\ude00","s":"\\udc00","a":[{"n":1},{"\u006e":2}]}' ;;
		esac
		printf '{%s,"design_deltas":[{"file":"a.sh","summary":"numeric-report-delta","decision":"d","rationale":"r","cells":"c"}]}\n' \
			"$bad" >"$r1/fixer-report.json"
		;;
	bad-record) printf '{"v":1,"stops":[\n' >"$1/root-cause-stop.json" ;;
	ordinary) ;;
	no-python)
		stops "$1" "$TK1 triaged fixer 1"
		triage_report "$r1/triage-report-${TK1:0:12}.json" no-python-delta
		;;
	scrubbed-env) write_round "$1" 1 "$2-delta" ;;
	triage-duplicate)
		stops "$1" "$TK1 triaged fixer 1"
		printf '%s\n' '{"design_deltas":[],"m":{"n":1,"n":2}}' >"$r1/triage-report-${TK1:0:12}.json"
		;;
	not-selected)
		stops "$1" "$TK1 escalated - 1" "$TK2 waived - 1"
		triage_report "$r1/triage-report.json" leaked-delta
		triage_report "$r1/triage-report-${TK1:0:12}.json" leaked-delta
		triage_report "$r1/triage-report-${TK2:0:12}.json" leaked-delta
		;;
	redesign)
		stops "$1" "$TK1 triaged redesign 1"
		triage_report "$r1/triage-report.json" leaked-delta
		;;
	other-round)
		stops "$1" "$TK1 triaged fixer 2"
		triage_report "$r1/triage-report-${TK1:0:12}.json" leaked-delta
		mkdir -p "$1/round-2"
		triage_report "$1/round-2/triage-report-${TK1:0:12}.json" round-two-delta
		;;
	lone-high | lone-low | lone-key | long-integer | overflow | null-deltas)
		stops "$1" "$TK1 triaged fixer 1"
		case "$2" in
		lone-high) bad='"x":"\ud800"' ;;
		lone-low) bad='"x":["\udc00"]' ;;
		lone-key) bad='"\udfff":1' ;;
		long-integer) bad="\"x\":$(printf '9%.0s' {1..309})" ;;
		overflow) bad='"x":1e400' ;;
		null-deltas) bad='"design_deltas":null,"y":1' ;;
		esac
		printf '{%s,"design_deltas":[{"file":"lib/t.sh","summary":"legacy-delta","decision":"d","rationale":"r","cells":"c"}]}\n' "$bad" \
			>"$r1/triage-report-${TK1:0:12}.json"
		[[ "$2" != null-deltas ]] || printf '{"design_deltas":null}\n' >"$r1/triage-report-${TK1:0:12}.json"
		;;
	valid-pair | integer-limit)
		stops "$1" "$TK1 triaged fixer 1"
		if [[ "$2" == valid-pair ]]; then bad='"x":"\ud83d\ude00"'; else bad="\"x\":-$(printf '9%.0s' {1..308})"; fi
		printf '{%s,"design_deltas":[{"file":"lib/t.sh","summary":"%s-delta","decision":"d","rationale":"r","cells":"c"}]}\n' "$bad" "$2" \
			>"$r1/triage-report-${TK1:0:12}.json"
		;;
	string-round)
		stops "$1" "$TK1 triaged fixer 1 \"1\""
		triage_report "$r1/triage-report-${TK1:0:12}.json" legacy-delta
		;;
	mismatched-round)
		stops "$1" "$TK1 triaged fixer 1 2"
		triage_report "$r1/triage-report-${TK1:0:12}.json" legacy-delta
		;;
	unlisted-round)
		stops "$1" "$TK1 triaged fixer 3"
		mkdir -p "$1/round-3"
		triage_report "$1/round-3/triage-report-${TK1:0:12}.json" legacy-delta
		;;
	esac
}

# provenance_expected <cell> <sink-stdout> <sink-stderr-file> <plan> — 0 when the cell behaves.
provenance_expected() {
	grep -Fq 'rc=0' <<<"$2" || return 1
	case "$1" in
	keyed) grep -Fq 'Summary: "keyed-delta"' "$4" && ! grep -Fq legacy-shadowed "$4" ;;
	legacy) grep -Fq 'Summary: "legacy-delta"' "$4" ;;
	multiple) grep -Fq 'Summary: "first-delta"' "$4" && grep -Fq 'Summary: "second-delta"' "$4" ;;
	other-round) grep -Fq 'Summary: "round-two-delta"' "$4" && ! grep -Fq leaked-delta "$4" ;;
	valid-pair | integer-limit) grep -Fq "Summary: \"$1-delta\"" "$4" ;;
	no-python)
		# Without the plan marker validator, the writer publishes to its sidecar.
		grep -Fqs 'Summary: "no-python-delta"' "${4%/docs/dev_plans/*}"/.gauntlet/design-deltas-*.md
		;;
	scrubbed-env) grep -Fq 'Summary: "scrubbed-env-delta"' "$4" ;;
	multiple-legacy | missing | two-objects | nan | bad-record | string-round | mismatched-round | unlisted-round | \
		lone-high | lone-low | lone-key | long-integer | overflow | null-deltas | triage-duplicate)
		grep -Fq 'Design deltas: unknown' "$3" && ! grep -Fq 'Design deltas: none' <<<"$2" && ! grep -Fq legacy-delta "$4"
		;;
	ordinary-nan | ordinary-infinity | ordinary-overflow | ordinary-lone-low | ordinary-lone-key | ordinary-duplicate | ordinary-shadowed-nan)
		grep -Fq 'Design deltas: unknown' "$3" && ! grep -Fq 'Design deltas:' <<<"$2" && ! grep -Fq numeric-report-delta "$4"
		;;
	ordinary-finite | ordinary-valid-unicode) grep -Fq 'Summary: "numeric-report-delta"' "$4" ;;
	ordinary | not-selected | redesign)
		grep -Fq 'Design deltas: none' <<<"$2" && ! grep -Fq leaked-delta "$4"
		;;
	esac
}

PROVENANCE_CELLS="keyed legacy multiple multiple-legacy missing two-objects nan bad-record ordinary no-python scrubbed-env not-selected redesign other-round string-round mismatched-round unlisted-round lone-high lone-low lone-key long-integer overflow null-deltas valid-pair integer-limit"

# probe_triage_provenance <cell> [sink-fn]
probe_triage_provenance() {
	local cell="$1" sink_fn="${2:-$SINK_FN}" repo out
	repo="$(new_fixture "provenance-$cell-$RANDOM" "$PLAN_NAME")"
	setup_hook() { provenance_setup "$1" "$cell"; }
	local env_mode=""
	[[ "$cell" != no-python && "$cell" != scrubbed-env ]] || env_mode="$cell"
	out="$(SINK_FN="$sink_fn" SINK_ENV_MODE="$env_mode" run_sink "$repo" branch:feature/widget 2)" || return 1
	unset -f setup_hook
	provenance_expected "$cell" "$out" "$WORKDIR/sink.err" "$repo/docs/dev_plans/$PLAN_NAME"
}

for provenance_cell in $PROVENANCE_CELLS; do
	check "triage provenance: $provenance_cell" probe_triage_provenance "$provenance_cell"
done
for ordinary_cell in ordinary-nan ordinary-infinity ordinary-overflow ordinary-lone-low ordinary-lone-key ordinary-duplicate ordinary-shadowed-nan; do
	check "ordinary report rejects ${ordinary_cell#ordinary-}" probe_triage_provenance "$ordinary_cell"
done
check "triage report rejects duplicate keys" probe_triage_provenance triage-duplicate
check "ordinary report with finite numbers publishes its delta" probe_triage_provenance ordinary-finite
check "ordinary report accepts surrogate pairs and distinct object scopes" probe_triage_provenance ordinary-valid-unicode

normalize_only="$WORKDIR/normalize-only-sink.sh"
sed 's/strict_report | if has/fromjson | if has/' "$SINK_FN" >"$normalize_only"
check "mutation: the strict parse was replaced by fromjson" bash -c '! cmp -s "$1" "$2"' _ "$SINK_FN" "$normalize_only"
for ordinary_cell in ordinary-lone-low ordinary-duplicate ordinary-shadowed-nan triage-duplicate; do
	if probe_triage_provenance "$ordinary_cell" "$normalize_only"; then
		fail "report $ordinary_cell normalization mutant survived"
	else
		pass "report $ordinary_cell catches parse-before-validation"
	fi
done

# Executes the entry block that defines resolve_review_scope and the terminal
# report fence under a Git environment redirected at a foreign checkout.
probe_checkout_wiring() (
	local entry_md="$1" fixture_id="$RANDOM"
	local repo alias="$WORKDIR/bound-checkout-$fixture_id" foreign
	local scope_entry report_fence own_base own_head ledger_path run_dir checkout_root=""
	repo="$(new_fixture "Bound-Checkout-$fixture_id" "$PLAN_NAME")"
	foreign="$(new_fixture "foreign-checkout-$fixture_id" "$PLAN_NAME")"
	git -C "$foreign" commit -q --allow-empty -m foreign-head || exit 1
	[[ "$alias" -ef "$repo" ]] || alias="$repo"
	own_base="$(git -C "$repo" rev-parse main)"
	own_head="$(git -C "$repo" rev-parse HEAD)"
	scope_entry="$(awk '
		/^```bash$/ { block = ""; in_block = 1; next }
		/^```$/ {
			if (in_block && block ~ /\nresolve_review_scope\(\) \{\n/) { printf "%s", block; exit }
			in_block = 0
		}
		in_block { block = block $0 "\n" }
	' "$entry_md" | sed 's|<pr:N-or-branch:name>|branch:feature/widget|')"
	[[ -n "$scope_entry" ]] || exit 1
	# The Claude report fence carries placeholders for further rounds and the
	# optional scope pair; make it the concrete one-round call with both OIDs.
	report_fence="$(sed -n '/^### Terminal report step/,/^4\. Relay the hook/p' "$SKILL_MD" |
		sed -n '/^```bash$/,/^```$/p' | sed '/^```/d' |
		sed 's| \[--round N=\.\.\. for each further round\] \\$| \\|; s|^  \[--base "<base-oid>" --head "<head-oid>"\]$|  --base "$BASE_OID" --head "$HEAD_OID"|')"
	grep -Fq -- '--base "$BASE_OID" --head "$HEAD_OID"' <<<"$report_fence" || exit 1
	mkdir -p "$alias/nested"
	cd "$alias/nested" || exit 1
	export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"
	export GIT_WORK_TREE="$foreign" GIT_CEILING_DIRECTORIES="$alias" GIT_INDEX_FILE=/dev/null
	eval "$scope_entry" || exit 1
	# The fallback would discover the foreign checkout from this directory.
	cd "$foreign" || exit 1
	resolve_review_scope || exit 1
	[[ "$resolved_base_oid:$resolved_head_oid:$review_branch" == "$own_base:$own_head:feature/widget" ]] || exit 1
	[[ "$checkout_root" == "${ledger_path%/.gauntlet/*}" && "$checkout_root" -ef "$repo" ]] || exit 1
	run_dir="${ledger_path%.json}"
	"$LIB/convergence-ledger.sh" --init --ledger "$ledger_path" --target "$canonical_target" >/dev/null || exit 1
	BASE_OID="$own_base"
	HEAD_OID="$own_head"
	eval "$report_fence"
	[[ -s "${ledger_path%.json}.report.html" ]] &&
		grep -Fq "$PLAN_NAME" "${ledger_path%.json}.report.html"
)
if probe_checkout_wiring "$SKILL_MD"; then
	pass "Claude scope resolution and terminal HTML use the ledger checkout under redirected Git"
	wiring_mutant="$WORKDIR/checkout-wiring-mutant.md"
	awk '/^ledger_path=.*gc_ledger_path.*claude/{entry=1; print; next} entry && /^checkout_root=/{entry=0; next} {entry=0; print}' \
		"$SKILL_MD" >"$wiring_mutant"
	if cmp -s "$SKILL_MD" "$wiring_mutant" || probe_checkout_wiring "$wiring_mutant"; then
		fail "Claude scope wiring test missed the deleted entry checkout_root assignment"
	else
		pass "Claude scope wiring test catches the deleted entry checkout_root assignment"
	fi
else
	fail "Claude scope resolution and terminal HTML use the ledger checkout under redirected Git"
fi

probe_case_alias_publication() (
	local repo alias="$WORKDIR/plan-checkout" base head ledger_path run_dir
	repo="$(new_fixture Plan-Checkout "$PLAN_NAME")"
	if [[ ! "$alias" -ef "$repo" ]]; then
		exit 77
	fi
	cd "$alias" || exit 1
	export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"
	# shellcheck source=/dev/null
	. "$LIB/gauntlet-common.sh"
	# shellcheck source=/dev/null
	. "$SINK_FN"
	canonical_target=branch:feature/widget
	ledger_path="$(gc_ledger_path "$canonical_target" claude)" || exit 1
	checkout_root="$alias"
	base="$(git -C "$repo" rev-parse main)"
	head="$(git -C "$repo" rev-parse HEAD)"
	"$LIB/convergence-ledger.sh" --init --ledger "$ledger_path" --target "$canonical_target" \
		--review-base "$base" --review-head "$head" --review-branch feature/widget >/dev/null || exit 1
	run_dir="$("$LIB/convergence-ledger.sh" --run-dir --ledger "$ledger_path")" || exit 1
	jq '.rounds = [{}]' "$ledger_path" >"$ledger_path.tmp" && mv "$ledger_path.tmp" "$ledger_path" || exit 1
	write_round "$run_dir" 1 aliased-checkout-delta
	PLAN_PATH=""
	run_design_delta_sink >"$WORKDIR/alias.out" 2>"$WORKDIR/alias.err" || exit 1
	grep -Fq "Design deltas: docs/dev_plans/$PLAN_NAME" "$WORKDIR/alias.out" &&
		grep -Fq 'Summary: "aliased-checkout-delta"' "$repo/docs/dev_plans/$PLAN_NAME"
)
alias_rc=0
probe_case_alias_publication || alias_rc=$?
case "$alias_rc" in
0) pass "Claude case-alias checkout publishes into its reviewed plan" ;;
77) echo "SKIP: case-alias publication needs a case-insensitive filesystem" ;;
*) fail "Claude case-alias checkout publishes into its reviewed plan" ;;
esac

probe_scrubbed_commit_identity() (
	local repo foreign foreign_head actual rc=0
	repo="$(new_fixture identity-checkout "$PLAN_NAME")"
	foreign="$(new_fixture identity-foreign "$PLAN_NAME")"
	foreign_head="$(git -C "$foreign" rev-parse HEAD)" || exit 1
	git -C "$repo" config --unset user.name && git -C "$repo" config --unset user.email || exit 1
	git -C "$repo" config user.useConfigOnly true || exit 1
	mkdir "$WORKDIR/identity-home" || exit 1
	export HOME="$WORKDIR/identity-home" XDG_CONFIG_HOME="$WORKDIR/identity-home"
	printf 'verified fix\n' >"$repo/fix.txt" || exit 1
	# shellcheck source=/dev/null
	. "$LIB/state-path-guard.sh"
	export GIT_AUTHOR_NAME="Fix Author" GIT_AUTHOR_EMAIL=author@example.invalid GIT_AUTHOR_DATE="1700000000 +0000"
	export GIT_COMMITTER_NAME="Fix Committer" GIT_COMMITTER_EMAIL=committer@example.invalid GIT_COMMITTER_DATE="1700000100 +0000"
	export GIT_DIR="$foreign/.git" GIT_WORK_TREE="$foreign" GIT_INDEX_FILE="$foreign/.git/index"
	export GIT_COMMON_DIR="$foreign/.git" GIT_OBJECT_DIRECTORY="$foreign/.git/objects"
	export GIT_ALTERNATE_OBJECT_DIRECTORIES="$foreign/.git/objects" GIT_CEILING_DIRECTORIES="$WORKDIR"
	export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$foreign"
	gauntlet_clean_git -C "$repo" add -- fix.txt || exit 1
	gauntlet_clean_git -C "$repo" commit -qm "verified fix" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		echo "scrubbed commit exited $rc" >&2
		exit 1
	fi
	actual="$(gauntlet_clean_git -C "$repo" log -1 --format='%an|%ae|%at|%cn|%ce|%ct' --name-only)" || exit 1
	[[ "$actual" == 'Fix Author|author@example.invalid|1700000000|Fix Committer|committer@example.invalid|1700000100'$'\n\nfix.txt' ]] &&
		[[ "$(gauntlet_clean_git -C "$foreign" rev-parse HEAD)" == "$foreign_head" ]] &&
		[[ -z "$(gauntlet_clean_git -C "$foreign" status --short)" ]]
)
check "Claude scrubbed commits preserve all six identity fields under redirected Git" probe_scrubbed_commit_identity

# --- 13. tracked working paths are immutable under clean/hostile Git env ----
probe_tracked_working_path() {
	local kind="$1" env_mode="$2" repo out path before_path
	repo="$(new_fixture "tracked-$kind-$env_mode-$RANDOM" "$PLAN_NAME")"
	setup_hook() {
		local run_dir="$1" target_key ledger_run_id run_id state_dir rel
		write_round "$run_dir" 1 tracked-delta
		target_key="$(printf '%s' "$(basename "${ledger_path%.json}")" | gc_sha1)"
		ledger_run_id="$(jq -r .run_id "$ledger_path")"
		run_id="claude-${ledger_run_id:0:12}"
		state_dir="$(dirname "$ledger_path")"
		case "$kind" in
		items) path="$state_dir/design-deltas-$target_key.items.jsonl" ;;
		deltas) path="$state_dir/design-deltas-$target_key.deltas.json" ;;
		resolution) path="$state_dir/design-deltas-$target_key.resolution.json" ;;
		scope) path="$state_dir/design-deltas-$target_key-$run_id.scope.json" ;;
		esac
		if [[ "$kind" == scope ]]; then
			jq -cn --arg run_id "$run_id" --arg target branch:feature/widget \
				'{run_id:$run_id,target:$target,base_oid:"",head_oid:"",branch:"feature/widget"}' >"$path"
		else
			printf 'tracked-%s-%s\n' "$kind" "$env_mode" >"$path"
		fi
		rel="${path#"$repo"/}"
		git -C "$repo" add -f -- "$rel"
		printf '%s\n%s\n' "$path" "$(git -C "$repo" hash-object "$path")" >"$WORKDIR/tracked-path-state"
	}
	if [[ "$env_mode" == hostile ]]; then
		out="$(SINK_HOSTILE_GIT=true run_sink "$repo" branch:feature/widget 1)"
	else
		out="$(run_sink "$repo" branch:feature/widget 1)"
	fi
	unset -f setup_hook
	path="$(sed -n '1p' "$WORKDIR/tracked-path-state")"
	before_path="$(sed -n '2p' "$WORKDIR/tracked-path-state")"
	grep -Fq 'rc=0' <<<"$out" &&
		[[ "$before_path" == "$(git -C "$repo" hash-object "$path")" ]] &&
		grep -Eq 'tracked or indeterminate design delta|refusing to write tracked design delta path' "$WORKDIR/sink.err"
}

probe_private_temp_hardlink() {
	local sink_fn="$1" pattern="$2" repo source before shim out
	local SINK_FN="$sink_fn"
	repo="$(new_fixture "hardlink-${pattern//[^a-z]/-}-$RANDOM" "$PLAN_NAME")"
	source="$repo/hardlink-source"
	printf 'external-or-tracked-bytes\n' >"$source"
	git -C "$repo" add hardlink-source
	before="$(git -C "$repo" hash-object "$source")"
	shim="$repo/shim"
	mkdir -p "$shim"
	cat >"$shim/mktemp" <<'SH'
#!/usr/bin/env bash
path="$($REAL_MKTEMP "$@")" || exit 1
if [[ "$1" == *"$ATTACK_PATTERN"* ]]; then
  rm -f -- "$path"
  ln "$HARDLINK_SOURCE" "$path"
fi
printf '%s\n' "$path"
SH
	chmod +x "$shim/mktemp"
	setup_hook() { write_round "$1" 1 hardlink-delta; }
	export REAL_MKTEMP ATTACK_PATTERN HARDLINK_SOURCE
	REAL_MKTEMP="$(command -v mktemp)"
	ATTACK_PATTERN="$pattern"
	HARDLINK_SOURCE="$source"
	out="$(run_sink "$repo" branch:feature/widget 1 "docs/dev_plans/$PLAN_NAME" "$shim")"
	unset -f setup_hook
	unset REAL_MKTEMP ATTACK_PATTERN HARDLINK_SOURCE
	grep -Fq 'rc=0' <<<"$out" && [[ "$before" == "$(git -C "$repo" hash-object "$source")" ]]
}

probe_auto_scope_generation() {
	local terminal="$1" repo base_oid old_head new_head canonical_path before selected
	repo="$(new_fixture "auto-scope-$terminal-$RANDOM" "$PLAN_NAME")"
	base_oid="$(git -C "$repo" rev-parse main)"
	old_head="$(git -C "$repo" rev-parse feature/widget)"
	printf 'advance\n' >"$repo/advance"
	git -C "$repo" add advance
	git -C "$repo" commit -qm advance
	new_head="$(git -C "$repo" rev-parse feature/widget)"
	(
		cd "$repo"
		export CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT"
		# Extracted fixture functions are runtime paths.
		# shellcheck disable=SC1091
		. "$LIB/gauntlet-common.sh"
		# shellcheck disable=SC1090
		. "$AUTO_FN"
		canonical_target=branch:feature/widget
		canonical_path="$(gc_ledger_path "$canonical_target" claude)"
		"$LIB/convergence-ledger.sh" --init --ledger "$canonical_path" --target "$canonical_target" \
			--review-base "$base_oid" --review-head "$old_head" --review-branch feature/widget >/dev/null
		if [[ "$terminal" == terminal ]]; then
			"$LIB/convergence-ledger.sh" --ledger "$canonical_path" --target "$canonical_target" --count 0 \
				--structural 0 --local 0 --pass-type full --quarantine 0 --unresolved 0 >/dev/null
		fi
		before="$(git hash-object "$canonical_path")"
		resolved_base_oid="$base_oid"
		resolved_head_oid="$new_head"
		review_branch=feature/widget
		prepare_auto_chain_full_state
		[[ "$ledger_path" != "$canonical_path" && "$before" == "$(git hash-object "$canonical_path")" ]] || exit 1
		jq -e --arg head "$new_head" '.review_scope.head_oid == $head' "$ledger_path" >/dev/null || exit 1
		selected="$ledger_path"
		prepare_auto_chain_full_state
		[[ "$ledger_path" == "$selected" ]] || exit 1
	)
}

for hardlink_pattern in .design-delta-items. .design-delta-array. .design-delta-resolution. .design-delta-scope.; do
	check "private sink temp $hardlink_pattern refuses a hardlink alias without changing its tracked source" \
		probe_private_temp_hardlink "$SINK_FN" "$hardlink_pattern"
done

for auto_state in nonterminal terminal; do
	check "Claude auto-chain selects and reuses a new generation after a $auto_state ledger's scope moves" \
		probe_auto_scope_generation "$auto_state"
done

# The sink's single-link predicate delegates to the shared writable predicate,
# so the guard's link check is the only one, and removing it must let the
# items-temp hardlink through.
if grep -Eq "stat -[cf] '%[hl]'" "$SINK_FN"; then
	fail "the Claude sink counts links itself instead of using the shared writable predicate"
else
	pass "the Claude sink has no link count of its own"
fi
nolink_lib="$WORKDIR/nolink-lib"
mkdir -p "$nolink_lib"
cp -R "$LIB"/. "$nolink_lib"/
sed 's/\[\[ -z "$links" \]\] || return 2/true/' "$LIB/state-path-guard.sh" >"$nolink_lib/state-path-guard.sh"
nolink_mutant="$WORKDIR/nolink-mutant.sh"
sed "s#\"\${CLAUDE_PLUGIN_ROOT}\"/skills/review-gauntlet/lib/state-path-guard.sh#$nolink_lib/state-path-guard.sh#" "$SINK_FN" >"$nolink_mutant"
if cmp -s "$LIB/state-path-guard.sh" "$nolink_lib/state-path-guard.sh" || cmp -s "$SINK_FN" "$nolink_mutant"; then
	fail "the single-link mutation produced a byte-identical mutant"
elif probe_private_temp_hardlink "$nolink_mutant" .design-delta-items.; then
	fail "mutation removing the shared single-link check survived the Claude items-temp hardlink cell"
else
	pass "Claude items-temp hardlink cell catches removal of the shared single-link check"
fi

echo
echo "$pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
