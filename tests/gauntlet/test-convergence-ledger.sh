#!/usr/bin/env bash
# test-convergence-ledger.sh — Phase 2 acceptance: convergence-ledger.sh is a
# deterministic, pure function of {ledger state, per-round inputs} that
# always resolves to exactly one of the seven decision tokens
# (continue|restart|confirm|success|success_with_quarantine|cap|non-converge)
# and provably terminates.
#
# Plan: docs/dev_plans/20260707-feature-review-gauntlet-skill.md, Phase 2
# "Gate-runner + convergence bundled scripts (Claude)", Testing Notes
# (plateau/oscillation/monotonic-decrease/cap/clean-confirm-vs-clean-full/
# converged-with-quarantine/gate failure vectors).
#
# Every vector drives the REAL CLI:
#   convergence-ledger.sh --ledger <path> --count <N> --structural <N> \
#       --local <N> --pass-type <full|confirm> --quarantine <N> \
#       [--cap N] [--k N]
# against a fresh `mktemp` ledger, and asserts the decision token printed on
# stdout. Ledger internals (loop_counter, rounds[].count) are inspected via
# `jq` only to corroborate the monotonic-counter and running-min-stall
# invariants — the token itself is always read from stdout, never inferred.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
LEDGER_SCRIPT="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh"
CLAUDE_COMMON="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh"
CODEX_LEDGER_SCRIPT="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh"
CODEX_LEDGER_LIB="${CODEX_LEDGER_SCRIPT%/*}"

# gc_hash FILE — hash via gauntlet-common.sh's own gc_sha1 helper (not a
# hand-rolled shasum/sha1sum fallback) so this test never drifts from the
# same hashing logic gc_ledger_path relies on. Run in a subshell so sourcing
# gauntlet-common.sh here doesn't collide with its readonly GC_LIB_DIR when
# other sections below source it again in their own subshells.
gc_hash() {
	(
		# shellcheck source=plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh disable=SC1091
		. "$CLAUDE_COMMON"
		gc_sha1 <"$1"
	)
}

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

if [[ ! -x "$LEDGER_SCRIPT" ]]; then
	fail "convergence-ledger.sh missing or not executable: $LEDGER_SCRIPT"
	echo ""
	echo "Results: $pass_count passed, $fail_count failed"
	exit 1
fi

# Track every temp ledger we create so we can clean up unconditionally on
# exit, including on early failure.
TMP_LEDGERS=()
TMP_DIRS=()
# shellcheck disable=SC2317,SC2329  # invoked indirectly via trap cleanup EXIT
cleanup() {
	local f
	for f in "${TMP_DIRS[@]:-}"; do
		[[ -n "$f" && -d "$f" ]] && rm -rf "$f"
	done
	for f in "${TMP_LEDGERS[@]:-}"; do
		[[ -n "$f" && -e "$f" ]] && rm -f "$f"
	done
}
trap cleanup EXIT

# One registered sink for the handful of places that run a command purely for
# its exit status and discard its output. R5/R11: these used to be spelled
# `/tmp/gauntlet-ledger-test-*.<pid>`, a PREDICTABLE path -- on a shared host a
# pre-planted symlink there is followed by bash's `>` redirect, truncating
# whatever the test-runner user can write, and the inline `rm -f` then removes
# the evidence. Every other temp file in this file already goes through
# `mktemp`; the asymmetry was the defect. Registered in TMP_LEDGERS so cleanup
# is trap-driven and survives an early `fail`, which an inline `rm -f` does
# not.
TMP_SINK="$(mktemp)"
TMP_LEDGERS+=("$TMP_SINK")

new_ledger() {
	local f
	f="$(mktemp)"
	rm -f "$f" # convergence-ledger.sh creates it fresh on first round
	TMP_LEDGERS+=("$f")
	printf '%s\n' "$f"
}

# assert_eq ACTUAL EXPECTED LABEL
assert_eq() {
	local actual="$1" expected="$2" label="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$label"
	else
		fail "$label (expected '$expected', got '$actual')"
	fi
}

# assert_ne ACTUAL UNEXPECTED LABEL
assert_ne() {
	local actual="$1" unexpected="$2" label="$3"
	if [[ "$actual" != "$unexpected" ]]; then
		pass "$label"
	else
		fail "$label (expected token != '$unexpected', got '$actual')"
	fi
}

# assert_nonzero_exit CMD... — runs the command, asserts a non-zero exit.
# Output is discarded (stdout+stderr) since these are usage-error vectors.
assert_nonzero_exit() {
	local label="$1"
	shift
	if "$@" >"$TMP_SINK" 2>&1; then
		fail "$label (expected non-zero exit, got 0)"
	else
		pass "$label"
	fi
}

round() {
	# round LEDGER COUNT STRUCTURAL LOCAL PASS_TYPE QUARANTINE [EXTRA...]
	local ledger="$1" count="$2" structural="$3" local_="$4" pass_type="$5" quarantine="$6"
	shift 6
	"$LEDGER_SCRIPT" --ledger "$ledger" --count "$count" --structural "$structural" \
		--local "$local_" --pass-type "$pass_type" --quarantine "$quarantine" "$@"
}

# --- 1. Clean full pass -> success ---------------------------------------

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 full 0)"
assert_eq "$tok" "success" "clean full pass (count=0, pass-type=full, quarantine=0) -> success"

# --- 2. Clean full pass + quarantine -> success_with_quarantine ----------

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 full 2)"
assert_eq "$tok" "success_with_quarantine" "clean full pass with quarantine>0 -> success_with_quarantine (distinct from success)"

# --- 3. Clean confirm pass -> continue (NOT terminal) --------------------

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 confirm 0)"
assert_eq "$tok" "continue" "clean confirm pass (count=0, pass-type=confirm) -> continue, NOT success"

# --- 4. Only-local round -> confirm --------------------------------------

L="$(new_ledger)"
tok="$(round "$L" 5 0 3 full 0)"
assert_eq "$tok" "confirm" "only-local round (count>0, structural=0, local>0) -> confirm"

# --- 5. Structural fix present -> restart --------------------------------

L="$(new_ledger)"
tok="$(round "$L" 5 1 0 full 0)"
assert_eq "$tok" "restart" "structural fix present (structural>0) -> restart, regardless of local tally"

# --- 6. Plateau 3 -> 3 -> 3 => terminal non-converge ---------------------

L="$(new_ledger)"
tok1="$(round "$L" 3 0 1 confirm 0)"
tok2="$(round "$L" 3 0 1 confirm 0)"
tok3="$(round "$L" 3 0 1 confirm 0)"
assert_eq "$tok1" "confirm" "plateau round 1 (count=3, insufficient history) -> confirm, not a premature bail"
assert_eq "$tok2" "confirm" "plateau round 2 (count=3, still insufficient K+1 history) -> confirm, not a premature bail"
assert_eq "$tok3" "non-converge" "plateau round 3 (3,3,3 across the K=2 lookback window) -> terminal non-converge"

# --- 7. Sustained oscillation 5 -> 3 -> 5 -> 3 => terminal non-converge ---
# Under running-minimum-stall semantics, a lone up-tick is NOT terminal: after
# 5,3,5 the running minimum (3) has only stalled for one round, so round 3 is
# still `confirm`. It is the SECOND consecutive failure to beat the running
# minimum (round 4, giving stall streak K=2) that fires non-converge.

L="$(new_ledger)"
tok1="$(round "$L" 5 0 1 confirm 0)"
tok2="$(round "$L" 3 0 1 confirm 0)"
tok3="$(round "$L" 5 0 1 confirm 0)"
tok4="$(round "$L" 3 0 1 confirm 0)"
assert_eq "$tok1" "confirm" "oscillation round 1 (count=5, insufficient history) -> confirm"
assert_eq "$tok2" "confirm" "oscillation round 2 (count=3, new running min) -> confirm"
assert_eq "$tok3" "confirm" "oscillation round 3 (5,3,5 — running min 3 stalled only 1 round) -> confirm, NOT a premature bail"
assert_eq "$tok4" "non-converge" "oscillation round 4 (5,3,5,3 — running min 3 stalled K=2 rounds) -> terminal non-converge"

# --- 7b. Converging run with a transient blip must NOT false-bail ---------
# 5,4,5,3,2,1: a genuine convergence with one up-tick at round 3. A raw
# K-round window comparison would bail at round 3 (count[2]=5 >= count[0]=5);
# running-min-stall must not, because the running minimum keeps improving
# (5,4,4,3,2,1) so the stall streak never reaches K.

L="$(new_ledger)"
blip_bail=""
i=0
for c in 5 4 5 3 2 1; do
	i=$((i + 1))
	tok="$(round "$L" "$c" 0 1 confirm 0)"
	if [[ "$tok" == "non-converge" ]]; then
		blip_bail="round $i (count=$c)"
	fi
done
assert_eq "$blip_bail" "" "converging-with-blip 5,4,5,3,2,1 never fires non-converge (running min keeps improving)"

# --- 8. Monotonic decrease 5 -> 4 -> 3 must NOT false-positive-bail ------

L="$(new_ledger)"
tok1="$(round "$L" 5 0 1 confirm 0)"
tok2="$(round "$L" 4 0 1 confirm 0)"
tok3="$(round "$L" 3 0 1 confirm 0)"
assert_ne "$tok1" "non-converge" "monotonic decrease round 1 (count=5) must not bail"
assert_ne "$tok2" "non-converge" "monotonic decrease round 2 (count=4) must not bail"
assert_ne "$tok3" "non-converge" "monotonic decrease round 3 (5,4,3 strictly decreasing over the window) must not false-positive-bail"
assert_eq "$tok3" "confirm" "monotonic decrease round 3 correctly resolves to confirm (findings remain, no structural fix)"

# --- 9. Cap: loop_counter reaches 10 => cap is reachable -----------------
# Structural fix every round (so absent the cap, the decision would always
# be `restart`), with a strictly decreasing count sequence so the
# non-converge window check never preempts the cap/restart precedence.

L="$(new_ledger)"
last_tok=""
i=0
for c in 10 9 8 7 6 5 4 3 2 1; do
	i=$((i + 1))
	last_tok="$(round "$L" "$c" 1 0 full 0)"
	if [[ "$i" -lt 10 ]]; then
		assert_eq "$last_tok" "restart" "structural-restart-every-round: round $i (pre-cap) -> restart"
	fi
done
assert_eq "$last_tok" "cap" "structural-restart-every-round: round 10 -> cap (loop_counter reaches the hard cap of 10, restart never resets it)"

loop_counter="$(jq -r '.loop_counter' "$L")"
assert_eq "$loop_counter" "10" "monotonic loop counter after 10 rounds (including every structural restart) == 10"

# --- 9b. Restart precedes non-convergence: a stalled count with a genuine --
# structural fix must still restart, not bail to non-converge. Regression
# for a rule-ordering bug: the stall-streak check was evaluated BEFORE the
# structural-restart check, so a structural round whose count failed to beat
# the running minimum for K rounds could resolve to non-converge instead of
# restart -- contradicting Requirements' unconditional "any structural fix
# lands in a round -> restart". Same count (5) every round with structural=1
# each time reaches a stall streak of K=2 by round 3, which would have fired
# non-converge under the old precedence.

L="$(new_ledger)"
tok1="$(round "$L" 5 1 0 full 0)"
assert_eq "$tok1" "restart" "restart-precedes-non-converge round 1 (count=5, structural=1) -> restart"
tok2="$(round "$L" 5 1 0 full 0)"
assert_eq "$tok2" "restart" "restart-precedes-non-converge round 2 (count=5, structural=1, stall streak building) -> restart"
tok3="$(round "$L" 5 1 0 full 0)"
assert_ne "$tok3" "non-converge" "restart-precedes-non-converge round 3 (stall streak reaches K=2) must not bail to non-converge"
assert_eq "$tok3" "restart" "restart-precedes-non-converge round 3 (count stalled AND structural fix present) -> restart wins over non-converge"

# --- 9c. Stall streak is scoped to the post-restart epoch -----------------
# Regression for a second, distinct bug: even with restart correctly taking
# precedence (9b above), the running-minimum stall detector walked the
# ENTIRE ledger history, so a count recorded before a structural restart
# could anchor the running minimum for rounds AFTER it -- comparing a
# freshly-restarted corpus against a stale pre-restart floor from a
# different corpus state. Sequence: round 1 count=1 (no restart, sets a low
# historical floor), round 2 count=5 structural=1 (restart -- corpus
# changes), round 3 count=4 (fresh post-restart measurement, no restart).
# Under the old whole-history reduce, round 3's streak was 2 (>= K=2)
# because neither round 2's nor round 3's count beat round 1's stale
# minimum of 1, incorrectly firing non-converge on a round that has no
# structural fix and where only ONE round has occurred since the restart
# (an epoch needs its own K+1 rounds before it can stall).

L="$(new_ledger)"
tok1="$(round "$L" 1 0 1 full 0)"
assert_eq "$tok1" "confirm" "epoch-scoping round 1 (count=1, no structural, sets a low pre-restart floor) -> confirm"
tok2="$(round "$L" 5 1 0 full 0)"
assert_eq "$tok2" "restart" "epoch-scoping round 2 (count=5, structural=1) -> restart (corpus changes here)"
tok3="$(round "$L" 4 0 1 full 0)"
assert_ne "$tok3" "non-converge" "epoch-scoping round 3 (count=4, fresh post-restart, only 1 round into the new epoch) must not bail to non-converge on the stale pre-restart minimum"
assert_eq "$tok3" "confirm" "epoch-scoping round 3 resolves to confirm (findings remain, no structural fix, epoch too young to stall)"

# --- 10. Determinism: same ledger + inputs -> same token -----------------

L="$(new_ledger)"
round "$L" 5 0 2 full 0 >/dev/null
snapshot="$(mktemp)"
TMP_LEDGERS+=("$snapshot")
cp "$L" "$snapshot"
tok_a="$(round "$L" 3 0 1 confirm 0)"
cp "$snapshot" "$L"
tok_b="$(round "$L" 3 0 1 confirm 0)"
assert_eq "$tok_a" "$tok_b" "determinism: identical ledger state + identical round inputs -> identical decision token"

# --- 11. Input validation: missing/invalid flags -> non-zero exit -------

assert_nonzero_exit "missing --ledger -> non-zero exit" \
	"$LEDGER_SCRIPT" --count 1 --structural 0 --local 0 --pass-type full --quarantine 0

L="$(new_ledger)"
assert_nonzero_exit "invalid --pass-type -> non-zero exit" \
	"$LEDGER_SCRIPT" --ledger "$L" --count 1 --structural 0 --local 0 --pass-type bogus --quarantine 0

L="$(new_ledger)"
assert_nonzero_exit "non-integer --count -> non-zero exit" \
	"$LEDGER_SCRIPT" --ledger "$L" --count not-a-number --structural 0 --local 0 --pass-type full --quarantine 0

L="$(new_ledger)"
assert_nonzero_exit "--cap 0 -> non-zero exit (cap must be positive)" \
	"$LEDGER_SCRIPT" --ledger "$L" --count 1 --structural 0 --local 0 --pass-type full --quarantine 0 --cap 0

L="$(new_ledger)"
assert_nonzero_exit "non-integer --unresolved -> non-zero exit" \
	"$LEDGER_SCRIPT" --ledger "$L" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 --unresolved not-a-number

# --- 12. Unresolved gate blocks a clean full pass ------------------------
# A full pass at count=0 is `success` only when every gate produced a clean
# review. If any gate errored/skipped/deferred this round (--unresolved > 0),
# the round is NOT terminal — it must fall through to `continue` so the
# conductor re-runs the errored gate.

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 full 0 --unresolved 0)"
assert_eq "$tok" "success" "clean full pass with --unresolved 0 -> success"

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 full 0 --unresolved 1)"
assert_eq "$tok" "continue" "full pass count=0 but --unresolved 1 (a gate errored) -> continue, NOT success"

L="$(new_ledger)"
tok="$(round "$L" 0 0 0 full 2 --unresolved 1)"
assert_eq "$tok" "continue" "full pass count=0, quarantine>0, --unresolved 1 -> continue, NOT success_with_quarantine (errored gate outranks quarantine terminal)"

# --- 13. --target: first-use records, mismatch/match/legacy behavior ----

L="$(new_ledger)"
tok="$("$LEDGER_SCRIPT" --ledger "$L" --target "branch:foo" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0)"
assert_eq "$tok" "success" "--target first-use: records target on a fresh ledger, round still resolves normally"
recorded_target="$(jq -r '.target' "$L")"
assert_eq "$recorded_target" "branch:foo" "--target first-use: ledger persists the recorded target"

set +e
"$LEDGER_SCRIPT" --ledger "$L" --target "branch:bar" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 >"$TMP_SINK" 2>&1
mismatch_exit=$?
set -e
assert_eq "$mismatch_exit" "3" "--target mismatch on append exits 3 (distinct from usage-error exit 2)"

L2="$(new_ledger)"
"$LEDGER_SCRIPT" --ledger "$L2" --target "branch:foo" --count 5 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
tok="$("$LEDGER_SCRIPT" --ledger "$L2" --target "branch:foo" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0)"
assert_eq "$tok" "success" "--target matching value on a subsequent append succeeds"

L3="$(new_ledger)"
"$LEDGER_SCRIPT" --ledger "$L3" --target "branch:foo" --count 5 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
tok="$("$LEDGER_SCRIPT" --ledger "$L3" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0)"
assert_eq "$tok" "success" "omitted --target on a subsequent append skips the mismatch check entirely"

# Legacy ledger: no "target" key at all (pre-upgrade shape) — first post-upgrade
# --target call must not treat "field absent" as a mismatch.
L4="$(new_ledger)"
printf '{"loop_counter": 0, "rounds": []}\n' >"$L4"
tok="$("$LEDGER_SCRIPT" --ledger "$L4" --target "branch:legacy" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0)"
assert_eq "$tok" "success" "legacy (pre-target-field) ledger accepts any --target on first post-upgrade use"

# --target mismatch check on the --last-decision peek path too, not just append.
L5="$(new_ledger)"
"$LEDGER_SCRIPT" --ledger "$L5" --target "branch:foo" --count 5 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
set +e
"$LEDGER_SCRIPT" --last-decision --ledger "$L5" --target "branch:bar" >"$TMP_SINK" 2>&1
peek_mismatch_exit=$?
set -e
assert_eq "$peek_mismatch_exit" "3" "--target mismatch on --last-decision peek path also exits 3"

# --- 14. --last-decision: all seven tokens + no-rounds + not-found ------

# Non-terminal tokens via --last-decision (exit 0), matching the append-path
# token from section 1-5 above but read back via the read-only peek. The two
# terminal tokens (success/success_with_quarantine) are covered separately
# below alongside the other two terminal tokens (cap/non-converge).
for spec in "0 0 0 confirm 0:continue" "5 0 3 full 0:confirm" "5 1 0 full 0:restart"; do
	ledger="$(new_ledger)"
	args="${spec%%:*}"
	expected="${spec##*:}"
	# shellcheck disable=SC2086
	round "$ledger" $args >/dev/null
	peek_tok=""
	peek_exit=0
	peek_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$ledger")" || peek_exit=$?
	assert_eq "$peek_tok" "$expected" "--last-decision peek matches append-path token for '$args' -> $expected"
	assert_eq "$peek_exit" "0" "--last-decision peek for non-terminal token '$expected' exits 0"
done

# All four terminal tokens exit 5, not just success.
assert_terminal_peek() {
	local ledger="$1" expected="$2" label="$3"
	local tok exit_code
	exit_code=0
	tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$ledger")" || exit_code=$?
	assert_eq "$tok" "$expected" "$label: token"
	assert_eq "$exit_code" "5" "$label: exits 5 (terminal)"
}

L="$(new_ledger)"
round "$L" 0 0 0 full 0 >/dev/null
assert_terminal_peek "$L" "success" "--last-decision terminal: success"

L="$(new_ledger)"
round "$L" 0 0 0 full 2 >/dev/null
assert_terminal_peek "$L" "success_with_quarantine" "--last-decision terminal: success_with_quarantine"

L="$(new_ledger)"
for c in 3 3 3; do round "$L" "$c" 0 1 confirm 0 >/dev/null; done
assert_terminal_peek "$L" "non-converge" "--last-decision terminal: non-converge"

L="$(new_ledger)"
for c in 10 9 8 7 6 5 4 3 2 1; do round "$L" "$c" 1 0 full 0 >/dev/null; done
assert_terminal_peek "$L" "cap" "--last-decision terminal: cap"

# Zero-round ledger -> no-rounds, exit 0 (distinct from the not-found case).
L="$(new_ledger)"
printf '{"loop_counter": 0, "rounds": []}\n' >"$L"
no_rounds_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$L")"
no_rounds_exit=0
"$LEDGER_SCRIPT" --last-decision --ledger "$L" >/dev/null 2>&1 || no_rounds_exit=$?
assert_eq "$no_rounds_tok" "no-rounds" "--last-decision on a zero-round ledger prints no-rounds"
assert_eq "$no_rounds_exit" "0" "--last-decision on a zero-round ledger exits 0, not an error"

# Nonexistent ledger file -> distinct not-found exit code (4), different from no-rounds.
NONEXISTENT="$(mktemp -u)"
set +e
"$LEDGER_SCRIPT" --last-decision --ledger "$NONEXISTENT" >"$TMP_SINK" 2>&1
not_found_exit=$?
set -e
assert_eq "$not_found_exit" "4" "--last-decision on a genuinely nonexistent ledger file exits 4 (distinct from no-rounds/exit 0)"

# --last-decision combined with a round-input flag is a usage error.
L="$(new_ledger)"
round "$L" 0 0 0 full 0 >/dev/null
assert_nonzero_exit "--last-decision combined with --count is a usage error" \
	"$LEDGER_SCRIPT" --last-decision --ledger "$L" --count 1

# --last-decision must not mutate loop_counter/rounds (byte-identical file before/after).
L="$(new_ledger)"
round "$L" 5 0 1 confirm 0 >/dev/null
before_hash="$(gc_hash "$L")"
"$LEDGER_SCRIPT" --last-decision --ledger "$L" >/dev/null
after_hash="$(gc_hash "$L")"
assert_eq "$after_hash" "$before_hash" "--last-decision peek does not mutate the ledger file (byte-identical before/after)"

# cap-boundary off-by-one: loop_counter == cap exactly reads back as cap, verbatim.
L="$(new_ledger)"
for c in 10 9 8 7 6 5 4 3 2 1; do round "$L" "$c" 1 0 full 0 >/dev/null; done
lc="$(jq -r '.loop_counter' "$L")"
assert_eq "$lc" "10" "cap-boundary: loop_counter reads back as exactly 10 (the default cap) after 10 structural rounds"
assert_terminal_peek "$L" "cap" "cap-boundary: --last-decision at loop_counter==cap peeks as cap using the stored counter verbatim, no off-by-one"

# --- 15. --init / --force ------------------------------------------------

INIT_L="$(mktemp -u)"
TMP_LEDGERS+=("$INIT_L")
"$LEDGER_SCRIPT" --init --ledger "$INIT_L" --target "branch:init-fresh"
if [[ -e "$INIT_L" ]]; then
	pass "--init on an absent path creates a fresh ledger file"
else
	fail "--init on an absent path creates a fresh ledger file (file not created)"
fi
init_target="$(jq -r '.target' "$INIT_L")"
init_run_id="$(jq -r '.run_id' "$INIT_L")"
init_counter="$(jq -r '.loop_counter' "$INIT_L")"
init_rounds="$(jq -r '.rounds | length' "$INIT_L")"
assert_eq "$init_target" "branch:init-fresh" "--init records the given --target"
if [[ "$init_run_id" =~ ^[0-9a-f]{20}$ ]]; then
	pass "--init records a stable opaque run id"
else
	fail "--init run id has the wrong shape: $init_run_id"
fi
assert_eq "$init_counter" "0" "--init creates loop_counter == 0"
assert_eq "$init_rounds" "0" "--init creates an empty rounds array"

set +e
"$LEDGER_SCRIPT" --init --ledger "$INIT_L" --target "branch:init-fresh" >"$TMP_SINK" 2>&1
reinit_exit=$?
set -e
assert_eq "$reinit_exit" "6" "--init on an existing path without --force refuses with exit 6"

# Populate the existing ledger with a round + distinct target, then --force
# reinitialize and confirm the old state is gone.
"$LEDGER_SCRIPT" --ledger "$INIT_L" --count 5 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
assert_eq "$(jq -r '.run_id' "$INIT_L")" "$init_run_id" "appending a round preserves the run id"
"$LEDGER_SCRIPT" --init --force --ledger "$INIT_L" --target "branch:init-forced"
forced_target="$(jq -r '.target' "$INIT_L")"
forced_run_id="$(jq -r '.run_id' "$INIT_L")"
forced_counter="$(jq -r '.loop_counter' "$INIT_L")"
forced_rounds="$(jq -r '.rounds | length' "$INIT_L")"
assert_eq "$forced_target" "branch:init-forced" "--init --force truncates and reinitializes with the new target"
if [[ "$forced_run_id" =~ ^[0-9a-f]{20}$ && "$forced_run_id" != "$init_run_id" ]]; then
	pass "--init --force assigns a fresh run id"
else
	fail "--init --force did not replace the run id ($init_run_id -> $forced_run_id)"
fi
assert_eq "$forced_counter" "0" "--init --force resets loop_counter back to 0"
assert_eq "$forced_rounds" "0" "--init --force discards prior round history (old rounds gone)"

SCOPE_L="$(mktemp -u)"
TMP_LEDGERS+=("$SCOPE_L")
scope_base="$(printf 'a%.0s' {1..40})"
scope_head="$(printf 'b%.0s' {1..40})"
"$LEDGER_SCRIPT" --init --ledger "$SCOPE_L" --target "branch:scope" \
	--review-base "$scope_base" --review-head "$scope_head" --review-branch feature/scope-name
if jq -e --arg base "$scope_base" --arg head "$scope_head" \
	'.review_scope == {base_oid:$base,head_oid:$head,branch:"feature/scope-name"}' "$SCOPE_L" >/dev/null; then
	pass "--init atomically records a normal slash-and-hyphen reviewed scope"
else
	fail "--init did not record the reviewed scope"
fi
"$LEDGER_SCRIPT" --ledger "$SCOPE_L" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
if jq -e --arg head "$scope_head" '.review_scope.head_oid == $head' "$SCOPE_L" >/dev/null; then
	pass "appending a round preserves the reviewed scope"
else
	fail "appending a round changed the reviewed scope"
fi

BIND_SCOPE_L="$(mktemp -u)"
TMP_LEDGERS+=("$BIND_SCOPE_L")
"$LEDGER_SCRIPT" --init --ledger "$BIND_SCOPE_L" --target "branch:bind-scope"
"$LEDGER_SCRIPT" --ledger "$BIND_SCOPE_L" --target "branch:bind-scope" \
	--count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
bind_run_id="$(jq -r '.run_id' "$BIND_SCOPE_L")"
"$LEDGER_SCRIPT" --bind-review-scope --ledger "$BIND_SCOPE_L" --target "branch:bind-scope" \
	--review-base "$scope_base" --review-head "$scope_head" --review-branch feature/scope-name
if jq -e --arg run_id "$bind_run_id" --arg base "$scope_base" --arg head "$scope_head" '
	.run_id == $run_id
	and (.rounds | length == 1)
	and .review_scope == {base_oid:$base,head_oid:$head,branch:"feature/scope-name"}
' "$BIND_SCOPE_L" >/dev/null; then
	pass "--bind-review-scope atomically adds scope without replacing legacy run state"
else
	fail "--bind-review-scope changed legacy state beyond the scope binding"
fi
bind_hash="$(gc_hash "$BIND_SCOPE_L")"
"$LEDGER_SCRIPT" --bind-review-scope --ledger "$BIND_SCOPE_L" --target "branch:bind-scope" \
	--review-base "$scope_base" --review-head "$scope_head" --review-branch feature/scope-name
assert_eq "$(gc_hash "$BIND_SCOPE_L")" "$bind_hash" "--bind-review-scope is byte-idempotent for the same scope"
set +e
"$LEDGER_SCRIPT" --bind-review-scope --ledger "$BIND_SCOPE_L" --target "branch:bind-scope" \
	--review-base "$scope_base" --review-head "$(printf 'c%.0s' {1..40})" --review-branch feature/scope-name \
	>"$TMP_SINK" 2>&1
bind_mismatch_rc=$?
set -e
if [[ "$bind_mismatch_rc" -eq 3 && "$(gc_hash "$BIND_SCOPE_L")" == "$bind_hash" ]]; then
	pass "--bind-review-scope refuses a different scope without changing the ledger"
else
	fail "--bind-review-scope mismatch was not fail-closed (rc=$bind_mismatch_rc)"
fi

BIND_ABSENT_L="$(mktemp -u)"
TMP_LEDGERS+=("$BIND_ABSENT_L")
set +e
"$LEDGER_SCRIPT" --bind-review-scope --ledger "$BIND_ABSENT_L" --target "branch:bind-absent" \
	--review-base "$scope_base" --review-head "$scope_head" --review-branch feature/scope-name \
	>"$TMP_SINK" 2>&1
bind_absent_rc=$?
set -e
if [[ "$bind_absent_rc" -eq 4 && ! -e "$BIND_ABSENT_L" ]]; then
	pass "--bind-review-scope refuses an absent ledger without creating state"
else
	fail "--bind-review-scope absent-ledger cell was not read-before-write (rc=$bind_absent_rc)"
fi

BIND_GUARD_DIR="$(mktemp -d)"
TMP_DIRS+=("$BIND_GUARD_DIR")
bind_victim="$BIND_GUARD_DIR/victim.json"
bind_link="$BIND_GUARD_DIR/link.json"
"$LEDGER_SCRIPT" --init --ledger "$bind_victim" --target "branch:bind-guard"
bind_victim_hash="$(gc_hash "$bind_victim")"
ln -s "$bind_victim" "$bind_link"
set +e
"$LEDGER_SCRIPT" --bind-review-scope --ledger "$bind_link" --target "branch:bind-guard" \
	--review-base "$scope_base" --review-head "$scope_head" --review-branch feature/scope-name \
	>"$TMP_SINK" 2>&1
bind_symlink_rc=$?
set -e
if [[ "$bind_symlink_rc" -ne 0 && "$(gc_hash "$bind_victim")" == "$bind_victim_hash" ]]; then
	pass "--bind-review-scope refuses a symlink without changing its target"
else
	fail "--bind-review-scope symlink cell changed the target (rc=$bind_symlink_rc)"
fi

BAD_SCOPE_L="$(mktemp -u)"
TMP_LEDGERS+=("$BAD_SCOPE_L")
set +e
"$LEDGER_SCRIPT" --init --ledger "$BAD_SCOPE_L" --target "branch:bad-scope" --review-base "$scope_base" >/dev/null 2>&1
bad_scope_rc=$?
set -e
if [[ "$bad_scope_rc" -eq 2 && ! -e "$BAD_SCOPE_L" ]]; then
	pass "--init rejects a partial reviewed scope before writing"
else
	fail "--init partial reviewed scope was not rejected atomically (rc=$bad_scope_rc)"
fi

review_scope_init_control_probe() {
	local script="$1" probe_dir="$2" label value ledger rc i
	local -a labels values
	mkdir -p "$probe_dir"
	labels=(lf cr c0-01 c0-1f del)
	values=($'\n' $'\r' $'\001' $'\037' $'\177')
	for ((i = 0; i < ${#labels[@]}; i++)); do
		label="${labels[$i]}"
		value="${values[$i]}"
		ledger="$probe_dir/ledger-$label.json"
		rc=0
		"$script" --init --ledger "$ledger" --target branch:scope \
			--review-base "$scope_base" --review-head "$scope_head" \
			--review-branch "feature/x${value}bad" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 && ! -e "$ledger" ]] || return 1
	done
}

SCOPE_INIT_CONTROL_DIR="$(mktemp -d)"
TMP_DIRS+=("$SCOPE_INIT_CONTROL_DIR")
if review_scope_init_control_probe "$CODEX_LEDGER_SCRIPT" "$SCOPE_INIT_CONTROL_DIR/live"; then
	pass "--init rejects LF, CR, 0x01, 0x1f, and DEL across the whole review-branch value"
else
	fail "--init review-branch control-byte state space"
fi
pass "--init NUL argv cell is unrepresentable because exec argv strings cannot contain NUL"

SCOPE_INIT_MUTANT_LIB="$SCOPE_INIT_CONTROL_DIR/mutant-lib"
mkdir -p "$SCOPE_INIT_MUTANT_LIB"
cp "$CODEX_LEDGER_LIB"/* "$SCOPE_INIT_MUTANT_LIB/"
# shellcheck disable=SC2016  # literal sed program mutates shell source text.
sed 's/! control_free_arg "$REVIEW_BRANCH"/printf '\''%s'\'' "$REVIEW_BRANCH" | LC_ALL=C grep -q '\''[[:cntrl:]]'\''/' \
	"$CODEX_LEDGER_SCRIPT" >"$SCOPE_INIT_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$SCOPE_INIT_MUTANT_LIB/convergence-ledger.sh"
if review_scope_init_control_probe "$SCOPE_INIT_MUTANT_LIB/convergence-ledger.sh" "$SCOPE_INIT_CONTROL_DIR/mutant"; then
	fail "mutation restoring line-oriented init validation survived the LF cell"
else
	pass "mutation restoring line-oriented init validation is caught"
fi

review_scope_control_probe() {
	local script="$1" probe_dir="$2" escaped branch_json ledger rc
	mkdir -p "$probe_dir"
	for escaped in '\u0000' '\u0001' '\u001f' '\u007f' '\r' '\n'; do
		branch_json="\"feature/x${escaped}bad\""
		ledger="$probe_dir/ledger-${escaped//\\/}.json"
		jq -cn --arg base "$scope_base" --arg head "$scope_head" --argjson branch "$branch_json" \
			'{run_id:"aaaaaaaaaaaaaaaaaaaa",target:"branch:scope",review_scope:{base_oid:$base,head_oid:$head,branch:$branch},cap:10,k:2,loop_counter:0,rounds:[]}' >"$ledger"
		rc=0
		"$script" --last-decision --ledger "$ledger" >/dev/null 2>&1 || rc=$?
		[[ "$rc" -eq 2 ]] || return 1
	done
}

SCOPE_CONTROL_DIR="$(mktemp -d)"
TMP_DIRS+=("$SCOPE_CONTROL_DIR")
if review_scope_control_probe "$CODEX_LEDGER_SCRIPT" "$SCOPE_CONTROL_DIR/live"; then
	pass "review_scope.branch rejects NUL, C0, DEL, CR, and LF before consumption"
else
	fail "review_scope.branch control-byte state space"
fi

SCOPE_MUTANT_LIB="$SCOPE_CONTROL_DIR/mutant-lib"
mkdir -p "$SCOPE_MUTANT_LIB"
cp "$CODEX_LEDGER_LIB"/* "$SCOPE_MUTANT_LIB/"
sed 's/and (\.branch | control_free))/and (.branch | type == "string"))/' "$CODEX_LEDGER_SCRIPT" >"$SCOPE_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$SCOPE_MUTANT_LIB/convergence-ledger.sh"
if review_scope_control_probe "$SCOPE_MUTANT_LIB/convergence-ledger.sh" "$SCOPE_CONTROL_DIR/mutant"; then
	fail "mutation removing review_scope branch control validation survived the state-space probe"
else
	pass "mutation removing review_scope branch control validation is caught"
fi

# --- 15b. --run-dir and stale round-dir clearing (output-formats Phase 2) ---

RD_BASE="$(mktemp -d)"
RD_BASE="$(cd "$RD_BASE" && pwd -P)"
# Treat the fixture as a checkout so repo-owned ledger operations remain
# covered after the CLI requires a checkout-bound .gauntlet directory.
git init -q "$RD_BASE"
TMP_DIRS+=("$RD_BASE")
rd_tree_hash() {
	(cd "$1" && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 2>/dev/null)
}

mkdir -p "$RD_BASE/.gauntlet"
RD_L="$RD_BASE/.gauntlet/ledger-claude-x.json"
RD_STEM="$RD_BASE/.gauntlet/ledger-claude-x"
set +e
rd_out="$("$LEDGER_SCRIPT" --run-dir --ledger "$RD_L" 2>"$TMP_SINK")"
rd_rc=$?
set -e
assert_eq "$rd_rc" "0" "--run-dir exits 0"
assert_eq "$rd_out" "$RD_STEM" "--run-dir prints <ledger-stem> (ledger path without .json)"
if [[ -d "$RD_STEM" ]]; then
	pass "--run-dir creates the round directory"
else
	fail "--run-dir did not create $RD_STEM"
fi
if [[ ! -e "$RD_L" ]]; then
	pass "--run-dir never creates or touches the ledger file"
else
	fail "--run-dir created the ledger file"
fi
printf 'keep\n' >"$RD_STEM/keep.txt"
mkdir -p "$RD_STEM/round-1"
printf '{}\n' >"$RD_STEM/round-1/reconciled.json"
rd_before="$(rd_tree_hash "$RD_BASE")"
rd_out2="$("$LEDGER_SCRIPT" --run-dir --ledger "$RD_L")"
assert_eq "$rd_out2" "$RD_STEM" "--run-dir is idempotent (same directory printed)"
assert_eq "$(rd_tree_hash "$RD_BASE")" "$rd_before" "--run-dir never deletes or alters existing round files"

# The fixture ledger must reflect completed round 1 before round 2 can be
# prepared. The next round alone may be cleared and reused.
cat >"$RD_L" <<'EOF'
{"loop_counter":1,"cap":10,"k":2,"rounds":[{"count":1,"structural_tally":0,"local_tally":1,"pass_type":"confirm","quarantine_size":0}]}
EOF
mkdir -p "$RD_STEM/round-2"
printf 'keep completed\n' >"$RD_STEM/round-1/reconciled.json"
printf 'stale\n' >"$RD_STEM/round-2/fixer-report.json"
printf 'keep\n' >"$RD_STEM/notes.txt"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 2 --ledger "$RD_L") >"$TMP_SINK"
if [[ -d "$RD_STEM/round-2" ]] && [[ -z "$(find "$RD_STEM/round-2" -mindepth 1 ! -name open-guardrail8.base.jsonl -print -quit)" ]]; then
	pass "--prepare-round clears unfinished round artifacts"
else
	fail "--prepare-round left unfinished round artifacts"
fi
assert_eq "$(cat "$RD_STEM/round-1/reconciled.json")" "keep completed" "--prepare-round preserves completed rounds"
assert_eq "$(cat "$RD_STEM/notes.txt")" "keep" "--prepare-round preserves unrelated run-dir entries"
mkdir -p "$RD_BASE/subdir" "$RD_BASE/fake-bin"
cat >"$RD_BASE/fake-bin/dirname" <<'EOF'
#!/bin/sh
case "$1" in
*/convergence-ledger.sh | */gauntlet-common.sh) printf '%s\n' "${1%/*}" ;;
*) printf '%s\n' "$RD_BASE/fake-victim/.gauntlet" ;;
esac
EOF
for cmd in env git; do
	printf '#!/bin/sh\nprintf "%%s\\n" "/fake-victim"\nexit 0\n' >"$RD_BASE/fake-bin/$cmd"
done
chmod +x "$RD_BASE/fake-bin/dirname" "$RD_BASE/fake-bin/env" "$RD_BASE/fake-bin/git"
mkdir -p "$RD_BASE/fake-dirname-bin"
cp "$RD_BASE/fake-bin/dirname" "$RD_BASE/fake-dirname-bin/dirname"
(cd "$RD_BASE/subdir" && PATH="$RD_BASE/fake-dirname-bin:$PATH" "$LEDGER_SCRIPT" --prepare-round 2 --ledger "$RD_L") >"$TMP_SINK"
if [[ -d "$RD_STEM/round-2" ]]; then
	pass "--prepare-round ownership works from a checkout subdirectory without dirname"
else
	fail "--prepare-round failed from a checkout subdirectory without external ownership commands"
fi
# The round directory's trackedness proof needs Git, so a spoofed env and git
# make --prepare-round refuse; ownership still never follows the spoof.
set +e
(cd "$RD_BASE/subdir" && PATH="$RD_BASE/fake-bin:$PATH" "$LEDGER_SCRIPT" --prepare-round 2 --ledger "$RD_L") >"$TMP_SINK" 2>&1
rd_spoof_rc=$?
set -e
assert_eq "$rd_spoof_rc" "1" "--prepare-round refuses when spoofed env/git cannot prove the round directory untracked"
if [[ -d "$RD_STEM/round-2" && ! -e "$RD_BASE/fake-victim" ]]; then
	pass "--prepare-round under spoofed dirname/env/git keeps the round directory and never touches the spoofed path"
else
	fail "--prepare-round under spoofed dirname/env/git removed the round directory or touched the spoofed path"
fi
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 1 --ledger "$RD_L") >"$TMP_SINK" 2>&1
rd_completed_rc=$?
set -e
assert_eq "$rd_completed_rc" "2" "--prepare-round refuses a round already recorded complete"
assert_eq "$(cat "$RD_STEM/round-1/reconciled.json")" "keep completed" "--prepare-round leaves completed round artifacts untouched"
mkdir -p "$RD_STEM/round-4"
printf 'user data\n' >"$RD_STEM/round-4/precious.txt"
# Record rounds 2 and 3 as complete so round 4 is the next unfinished round.
jq '.rounds += [{"count":1,"structural_tally":0,"local_tally":1,"pass_type":"confirm","quarantine_size":0},{"count":1,"structural_tally":0,"local_tally":1,"pass_type":"confirm","quarantine_size":0}] | .loop_counter=3' "$RD_L" >"$TMP_SINK"
mv "$TMP_SINK" "$RD_L"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 4 --ledger "$RD_L") >"$TMP_SINK" 2>&1
rd_unknown_rc=$?
set -e
assert_eq "$rd_unknown_rc" "1" "--prepare-round refuses unknown round content"
assert_eq "$(cat "$RD_STEM/round-4/precious.txt")" "user data" "--prepare-round preserves unknown round content"
RD_PREP_TARGET="$RD_BASE/prepare-target"
mkdir -p "$RD_PREP_TARGET"
printf 'precious\n' >"$RD_PREP_TARGET/precious.txt"
ln -s "$RD_PREP_TARGET" "$RD_STEM/round-3"
# Restore progress to two completed rounds before asking to prepare round 3.
jq '.rounds |= .[:2] | .loop_counter=2' "$RD_L" >"$TMP_SINK"
mv "$TMP_SINK" "$RD_L"
rd_before="$(rd_tree_hash "$RD_PREP_TARGET")"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 3 --ledger "$RD_L") >"$TMP_SINK" 2>&1
rd_prepare_rc=$?
set -e
assert_eq "$rd_prepare_rc" "1" "--prepare-round refuses a symlinked unfinished-round directory"
assert_eq "$(rd_tree_hash "$RD_PREP_TARGET")" "$rd_before" "--prepare-round does not modify data behind a symlink"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 0 --ledger "$RD_L") >"$TMP_SINK" 2>&1
rd_prepare_bad_rc=$?
set -e
assert_eq "$rd_prepare_bad_rc" "2" "--prepare-round rejects a non-positive round number"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 2 --ledger "$RD_BASE/.gauntlet/ledger-missing.json") >"$TMP_SINK" 2>&1
rd_missing_rc=$?
set -e
assert_eq "$rd_missing_rc" "4" "--prepare-round rejects a missing ledger"
printf '{malformed\n' >"$RD_BASE/.gauntlet/ledger-malformed.json"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --prepare-round 2 --ledger "$RD_BASE/.gauntlet/ledger-malformed.json") >"$TMP_SINK" 2>&1
rd_malformed_rc=$?
set -e
assert_eq "$rd_malformed_rc" "2" "--prepare-round rejects a malformed ledger"

# A basename-shaped ledger outside a checkout must never authorize deletion.
RD_VICTIM="$(mktemp -d)"
TMP_DIRS+=("$RD_VICTIM")
mkdir -p "$RD_VICTIM/.gauntlet/ledger-attack/round-1"
printf 'precious\n' >"$RD_VICTIM/.gauntlet/ledger-attack/round-1/precious.txt"
set +e
"$LEDGER_SCRIPT" --prepare-round 1 --ledger "$RD_VICTIM/.gauntlet/ledger-attack.json" >"$TMP_SINK" 2>&1
rd_outside_rc=$?
set -e
assert_eq "$rd_outside_rc" "2" "--prepare-round rejects a .gauntlet path outside a checkout"
assert_eq "$(cat "$RD_VICTIM/.gauntlet/ledger-attack/round-1/precious.txt")" "precious" "--prepare-round preserves outside victim content"

# --init may write a caller-selected ledger path, but stale artifact cleanup
# is owned only by the active checkout. A matching external .gauntlet path
# must not authorize recursive deletion beside that ledger.
RD_INIT_VICTIM="$(mktemp -d)"
TMP_DIRS+=("$RD_INIT_VICTIM")
mkdir -p "$RD_INIT_VICTIM/.gauntlet/ledger-init-attack/round-1"
printf 'precious\n' >"$RD_INIT_VICTIM/.gauntlet/ledger-init-attack/round-1/precious.txt"
printf 'report\n' >"$RD_INIT_VICTIM/.gauntlet/ledger-init-attack.report.html"
set +e
"$LEDGER_SCRIPT" --init --force --ledger "$RD_INIT_VICTIM/.gauntlet/ledger-init-attack.json" --target t >"$TMP_SINK" 2>&1
rd_init_outside_rc=$?
set -e
assert_eq "$rd_init_outside_rc" "0" "--init --force retains its existing success behavior for an external ledger"
assert_eq "$(cat "$RD_INIT_VICTIM/.gauntlet/ledger-init-attack/round-1/precious.txt")" "precious" "--init cleanup preserves outside-checkout round content"
assert_eq "$(cat "$RD_INIT_VICTIM/.gauntlet/ledger-init-attack.report.html")" "report" "--init cleanup preserves outside-checkout report"

rd_codex_external_ledger="$RD_INIT_VICTIM/.gauntlet/ledger-codex.json"
printf '%s\n' '{"target":"before","loop_counter":1,"rounds":[{}]}' >"$rd_codex_external_ledger"
rd_codex_rc=0
(cd "$RD_INIT_VICTIM/.gauntlet" && "$CODEX_LEDGER_SCRIPT" --init --force --ledger ./ledger-codex.json --target fresh) >"$TMP_SINK" 2>&1 || rd_codex_rc=$?
if [[ "$rd_codex_rc" == 0 ]] && jq -e '.target == "fresh" and .loop_counter == 0 and .rounds == []' "$rd_codex_external_ledger" >/dev/null; then
	pass "Codex --init --force replaces an existing ledger from an external .gauntlet directory"
else
	fail "Codex --init --force did not replace the external ledger (exit $rd_codex_rc): $(cat "$TMP_SINK")"
fi

for bad in "--force" "--count 1" "--structural 0" "--local 0" "--pass-type full" "--quarantine 0"; do
	set +e
	# shellcheck disable=SC2086  # intentional word-split of the flag/value pair
	"$LEDGER_SCRIPT" --run-dir --ledger "$RD_L" $bad >"$TMP_SINK" 2>&1
	rc=$?
	set -e
	assert_eq "$rc" "2" "--run-dir rejects '$bad' with exit 2"
done
set +e
"$LEDGER_SCRIPT" --run-dir --ledger "$RD_BASE/ledger-no-ext" >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "2" "--run-dir rejects a ledger path not ending in .json (exit 2)"
if [[ ! -e "$RD_BASE/ledger-no-ext" ]]; then
	pass "--run-dir with a non-.json path creates nothing"
else
	fail "--run-dir with a non-.json path created a directory"
fi
set +e
"$LEDGER_SCRIPT" --run-dir --init --ledger "$RD_L" --target t >"$TMP_SINK" 2>&1
rc_a=$?
"$LEDGER_SCRIPT" --run-dir --last-decision --ledger "$RD_L" >"$TMP_SINK" 2>&1
rc_b=$?
set -e
assert_eq "$rc_a" "2" "--run-dir cannot be combined with --init (exit 2)"
assert_eq "$rc_b" "2" "--run-dir cannot be combined with --last-decision (exit 2)"

# Symlink refusals: exit 1, nothing created or deleted behind the link.
RD_OUT_DIR="$RD_BASE/behind-link"
mkdir -p "$RD_OUT_DIR"
printf 'precious\n' >"$RD_OUT_DIR/precious.txt"
ln -s "$RD_OUT_DIR" "$RD_BASE/ledger-sym"
rd_before="$(rd_tree_hash "$RD_OUT_DIR")"
set +e
"$LEDGER_SCRIPT" --run-dir --ledger "$RD_BASE/ledger-sym.json" >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "1" "--run-dir refuses a symlinked <stem> with exit 1"
assert_eq "$(rd_tree_hash "$RD_OUT_DIR")" "$rd_before" "--run-dir wrote nothing through the symlinked <stem>"
if [[ -L "$RD_BASE/ledger-sym" ]]; then
	pass "--run-dir left the symlinked <stem> in place (never deletes)"
else
	fail "--run-dir removed the symlinked <stem>"
fi

ln -s "$RD_OUT_DIR/report-target.html" "$RD_BASE/ledger-rep.report.html"
set +e
"$LEDGER_SCRIPT" --run-dir --ledger "$RD_BASE/ledger-rep.json" >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "1" "--run-dir refuses a symlinked <stem>.report.html with exit 1"
if [[ ! -e "$RD_OUT_DIR/report-target.html" && ! -e "$RD_BASE/ledger-rep" ]]; then
	pass "--run-dir created nothing when the report path is a symlink"
else
	fail "--run-dir proceeded despite a symlinked report path"
fi

# --init and --init --force clear a stale <stem>/ containing recognized
# writer-owned entries (round-*, open-guardrail8.jsonl, seam-tripwire.json,
# .seam-tripwire.tmp) and the stale
# <stem>.report.html, and nothing else. They only ever act inside a directory
# named .gauntlet (the shape gc_ledger_path produces).
RD_G="$RD_BASE/.gauntlet"
mkdir -p "$RD_G"
seed_stale() {
	mkdir -p "$1/round-1" "$1/round-2"
	printf '{}\n' >"$1/round-1/reconciled.json"
	printf '{}\n' >"$1/round-2/reconciled.json"
}

run_open_guardrail8_cleanup_probe() {
	local script="$1" mode="$2" repo ledger stem
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-open-$mode.json"
	stem="${ledger%.json}"
	mkdir -p "$stem/round-1"
	printf '{}\n' >"$stem/round-1/reconciled.json"
	printf '{"key":"a"}\n' >"$stem/open-guardrail8.jsonl"
	printf '{"round":1,"seams":[]}\n' >"$stem/seam-tripwire.json"
	printf 'stale temp\n' >"$stem/.seam-tripwire.tmp"
	if [[ "$mode" == force ]]; then
		printf '{"target":"old"}\n' >"$ledger"
		(cd "$repo" && "$script" --init --force --ledger "$ledger" --target fresh) >/dev/null 2>&1 || return 1
	else
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >/dev/null 2>&1 || return 1
	fi
	[[ -f "$ledger" && ! -e "$stem" ]]
}

run_open_guardrail8_unknown_probe() {
	local script="$1" mode="${2:-plain}" repo ledger stem rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-open-unknown.json"
	stem="${ledger%.json}"
	mkdir -p "$stem/round-1"
	printf '{}\n' >"$stem/round-1/reconciled.json"
	printf '{"key":"a"}\n' >"$stem/open-guardrail8.jsonl"
	printf '{"round":1,"seams":[]}\n' >"$stem/seam-tripwire.json"
	printf 'stale temp\n' >"$stem/.seam-tripwire.tmp"
	printf 'keep\n' >"$stem/unknown.txt"
	if [[ "$mode" == force ]]; then
		printf '{"target":"old"}\n' >"$ledger"
	fi
	set +e
	if [[ "$mode" == force ]]; then
		(cd "$repo" && "$script" --init --force --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	else
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	fi
	rc=$?
	set -e
	[[ "$rc" -eq 0 && -f "$ledger" && "$(jq -r .target "$ledger")" == fresh &&
	! -e "$stem/round-1" && ! -e "$stem/open-guardrail8.jsonl" &&
	! -e "$stem/seam-tripwire.json" && ! -e "$stem/.seam-tripwire.tmp" &&
	-f "$stem/unknown.txt" ]] &&
		grep -Fq "$stem/unknown.txt" "$TMP_SINK" &&
		grep -Fq 'preserving unknown stale run directory entry' "$TMP_SINK"
}

run_unknown_entry_alone_probe() {
	local script="$1" repo ledger stem rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-unknown-alone.json"
	stem="${ledger%.json}"
	mkdir -p "$stem"
	printf 'keep\n' >"$stem/unknown.txt"
	set +e
	(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	rc=$?
	set -e
	[[ "$rc" -eq 0 && -f "$ledger" && "$(cat "$stem/unknown.txt")" == keep ]] &&
		grep -Fq "$stem/unknown.txt" "$TMP_SINK"
}

run_owned_wrong_type_probe() {
	local script="$1" repo ledger stem rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-owned-wrong-type.json"
	stem="${ledger%.json}"
	mkdir -p "$stem/.seam-tripwire.tmp"
	set +e
	(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	rc=$?
	set -e
	[[ "$rc" -eq 1 && ! -e "$ledger" && -d "$stem/.seam-tripwire.tmp" ]] &&
		grep -Fq "$stem/.seam-tripwire.tmp" "$TMP_SINK"
}

run_tracked_owned_cleanup_probe() {
	local script="$1" mode="$2" name="$3" repo ledger stem owned before rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-tracked-$mode-${name//./-}.json"
	stem="${ledger%.json}"
	mkdir -p "$stem"
	owned="$stem/$name"
	printf 'force-tracked-owned-bytes\n' >"$owned"
	git -C "$repo" add -f -- "${owned#"$repo"/}"
	before="$(shasum -a 256 <"$owned")"
	[[ "$mode" == force ]] && printf '{"target":"old"}\n' >"$ledger"
	set +e
	if [[ "$mode" == force ]]; then
		(cd "$repo" && "$script" --init --force --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	else
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	fi
	rc=$?
	set -e
	[[ "$rc" -eq 1 && -f "$owned" && "$before" == "$(shasum -a 256 <"$owned")" ]] &&
		grep -Fq 'refusing to remove tracked or indeterminate stale run file' "$TMP_SINK"
}

run_open_guardrail8_symlink_probe() {
	local script="$1" repo ledger stem outside before rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-open-symlink.json"
	stem="${ledger%.json}"
	mkdir -p "$stem/round-1"
	printf '{}\n' >"$stem/round-1/reconciled.json"
	outside="$repo/outside.jsonl"
	printf 'precious\n' >"$outside"
	before="$(shasum -a 256 <"$outside")"
	ln -s "$outside" "$stem/open-guardrail8.jsonl"
	set +e
	(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	rc=$?
	set -e
	[[ "$rc" -eq 1 && ! -e "$ledger" && -L "$stem/open-guardrail8.jsonl" && "$before" == "$(shasum -a 256 <"$outside")" ]] &&
		grep -Fq 'refusing to operate on symlink' "$TMP_SINK"
}

run_seam_tripwire_symlink_probe() {
	local script="$1" repo ledger stem outside before rc
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-seam-symlink.json"
	stem="${ledger%.json}"
	mkdir -p "$stem/round-1"
	printf '{}\n' >"$stem/round-1/reconciled.json"
	outside="$repo/outside.json"
	printf 'precious\n' >"$outside"
	before="$(shasum -a 256 <"$outside")"
	ln -s "$outside" "$stem/seam-tripwire.json"
	set +e
	(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1
	rc=$?
	set -e
	[[ "$rc" -eq 1 && ! -e "$ledger" && -L "$stem/seam-tripwire.json" && "$before" == "$(shasum -a 256 <"$outside")" ]] &&
		grep -Fq 'refusing to operate on symlink' "$TMP_SINK"
}

if run_open_guardrail8_cleanup_probe "$CODEX_LEDGER_SCRIPT" plain; then
	pass "Codex --init clears round-*, open-guardrail8.jsonl, and seam-tripwire.json"
else
	fail "Codex --init did not clear every writer-owned run file"
fi
if run_open_guardrail8_cleanup_probe "$CODEX_LEDGER_SCRIPT" force; then
	pass "Codex --init --force clears round-*, open-guardrail8.jsonl, and seam-tripwire.json"
else
	fail "Codex --init --force did not clear every writer-owned run file"
fi
if run_open_guardrail8_unknown_probe "$CODEX_LEDGER_SCRIPT" plain &&
	run_open_guardrail8_unknown_probe "$CODEX_LEDGER_SCRIPT" force; then
	pass "Codex init modes remove owned state while preserving and naming unknown entries"
else
	fail "Codex init mode retained owned state or changed unknown run-dir content"
fi
if run_unknown_entry_alone_probe "$CODEX_LEDGER_SCRIPT"; then
	pass "Codex init succeeds with a warning and preserves a lone unknown entry"
else
	fail "Codex init removed or failed on a lone unknown run-dir entry"
fi
if run_open_guardrail8_symlink_probe "$CODEX_LEDGER_SCRIPT"; then
	pass "Codex stale cleanup refuses a symlinked open-guardrail8.jsonl"
else
	fail "Codex stale cleanup did not refuse a symlinked open-guardrail8.jsonl"
fi
if run_seam_tripwire_symlink_probe "$CODEX_LEDGER_SCRIPT"; then
	pass "Codex stale cleanup refuses a symlinked seam-tripwire.json"
else
	fail "Codex stale cleanup did not refuse a symlinked seam-tripwire.json"
fi
if run_owned_wrong_type_probe "$CODEX_LEDGER_SCRIPT"; then
	pass "Codex stale cleanup refuses a wrong-type owned temp entry and names it"
else
	fail "Codex stale cleanup accepted or changed a wrong-type owned temp entry"
fi
tracked_cleanup_ok=true
for tracked_mode in plain force; do
	for tracked_name in open-guardrail8.jsonl seam-tripwire.json .seam-tripwire.tmp; do
		run_tracked_owned_cleanup_probe "$CODEX_LEDGER_SCRIPT" "$tracked_mode" "$tracked_name" || tracked_cleanup_ok=false
	done
done
if [[ "$tracked_cleanup_ok" == true ]]; then
	pass "Codex init modes preserve every force-tracked writer-owned basename"
else
	fail "Codex init removed or changed a force-tracked writer-owned basename"
fi
RD_MUTANT_LIB="$(mktemp -d)"
TMP_DIRS+=("$RD_MUTANT_LIB")
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh" "$RD_MUTANT_LIB/gauntlet-common.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$RD_MUTANT_LIB/state-path-guard.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq" "$RD_MUTANT_LIB/ledger-promote.jq"
sed 's/"open-guardrail8.jsonl"/"open-guardrail8-removed.jsonl"/' "$CODEX_LEDGER_SCRIPT" >"$RD_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$RD_MUTANT_LIB/convergence-ledger.sh"
if run_open_guardrail8_cleanup_probe "$RD_MUTANT_LIB/convergence-ledger.sh" plain; then
	fail "mutation removing open-guardrail8.jsonl ownership survived stale-cleanup regression"
else
	pass "mutation removing open-guardrail8.jsonl ownership is caught by stale-cleanup regression"
fi
RD_TRACKED_MUTANT_LIB="$(mktemp -d)"
TMP_DIRS+=("$RD_TRACKED_MUTANT_LIB")
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh" "$RD_TRACKED_MUTANT_LIB/gauntlet-common.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$RD_TRACKED_MUTANT_LIB/state-path-guard.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq" "$RD_TRACKED_MUTANT_LIB/ledger-promote.jq"
# The literal shell source is the mutation target.
# shellcheck disable=SC2016
sed 's/if \[\[ ! -d "$entry" \]\] && ! runtime_path_is_untracked "$entry"; then/if false; then/' \
	"$CODEX_LEDGER_SCRIPT" >"$RD_TRACKED_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$RD_TRACKED_MUTANT_LIB/convergence-ledger.sh"
if run_tracked_owned_cleanup_probe "$RD_TRACKED_MUTANT_LIB/convergence-ledger.sh" force open-guardrail8.jsonl; then
	fail "mutation removing tracked cleanup refusal survived the force-tracked cell"
else
	pass "force-tracked cleanup cell catches removal of the trackedness refusal"
fi
RD_SEAM_MUTANT_LIB="$(mktemp -d)"
TMP_DIRS+=("$RD_SEAM_MUTANT_LIB")
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh" "$RD_SEAM_MUTANT_LIB/gauntlet-common.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$RD_SEAM_MUTANT_LIB/state-path-guard.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq" "$RD_SEAM_MUTANT_LIB/ledger-promote.jq"
sed 's/"seam-tripwire.json"/"seam-tripwire-removed.json"/' "$CODEX_LEDGER_SCRIPT" >"$RD_SEAM_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$RD_SEAM_MUTANT_LIB/convergence-ledger.sh"
if run_open_guardrail8_cleanup_probe "$RD_SEAM_MUTANT_LIB/convergence-ledger.sh" plain; then
	fail "mutation removing seam-tripwire.json ownership survived stale-cleanup regression"
else
	pass "mutation removing seam-tripwire.json ownership is caught by stale-cleanup regression"
fi
RD_TEMP_MUTANT_LIB="$(mktemp -d)"
TMP_DIRS+=("$RD_TEMP_MUTANT_LIB")
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh" "$RD_TEMP_MUTANT_LIB/gauntlet-common.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$RD_TEMP_MUTANT_LIB/state-path-guard.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq" "$RD_TEMP_MUTANT_LIB/ledger-promote.jq"
sed 's/ ".seam-tripwire.tmp"//' "$CODEX_LEDGER_SCRIPT" >"$RD_TEMP_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$RD_TEMP_MUTANT_LIB/convergence-ledger.sh"
if run_open_guardrail8_cleanup_probe "$RD_TEMP_MUTANT_LIB/convergence-ledger.sh" plain; then
	fail "mutation removing .seam-tripwire.tmp ownership survived stale-cleanup regression"
else
	pass "mutation removing .seam-tripwire.tmp ownership is caught by its cleanup cell"
fi
RD_REMOVAL_MUTANT_LIB="$(mktemp -d)"
TMP_DIRS+=("$RD_REMOVAL_MUTANT_LIB")
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh" "$RD_REMOVAL_MUTANT_LIB/gauntlet-common.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$RD_REMOVAL_MUTANT_LIB/state-path-guard.sh"
cp "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq" "$RD_REMOVAL_MUTANT_LIB/ledger-promote.jq"
awk '
  /# BEGIN OWNED ENTRY REMOVAL/ { skip = 1; next }
  /# END OWNED ENTRY REMOVAL/ { skip = 0; next }
  !skip { print }
' "$CODEX_LEDGER_SCRIPT" >"$RD_REMOVAL_MUTANT_LIB/convergence-ledger.sh"
chmod +x "$RD_REMOVAL_MUTANT_LIB/convergence-ledger.sh"
if run_open_guardrail8_unknown_probe "$RD_REMOVAL_MUTANT_LIB/convergence-ledger.sh" plain; then
	fail "mutation skipping owned-file removal survived the mixed stale-state cell"
else
	pass "mutation skipping owned-file removal is caught by the mixed stale-state cell"
fi
RD_I="$RD_G/ledger-init.json"
RD_I_STEM="$RD_G/ledger-init"
seed_stale "$RD_I_STEM"
printf 'REPORT\n' >"$RD_G/ledger-init.report.html"
printf 'OTHER\n' >"$RD_G/ledger-other.json"
mkdir -p "$RD_G/ledger-other"
printf 'sibling\n' >"$RD_G/ledger-other/round-1.json"
printf 'OTHER-REPORT\n' >"$RD_G/ledger-other.report.html"
rd_sibling="$(rd_tree_hash "$RD_G/ledger-other")$(shasum -a 256 <"$RD_G/ledger-other.json")$(shasum -a 256 <"$RD_G/ledger-other.report.html")"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_I" --target "branch:rd")
if [[ -f "$RD_I" && ! -e "$RD_I_STEM" ]]; then
	pass "--init clears a stale <stem>/ and writes the fresh ledger"
else
	fail "--init did not clear the stale <stem>/ (ledger=$([[ -f "$RD_I" ]] && echo yes || echo no), stem=$([[ -e "$RD_I_STEM" ]] && echo present || echo gone))"
fi
if [[ ! -e "$RD_G/ledger-init.report.html" ]]; then
	pass "--init removes the stale <stem>.report.html (finding 9)"
else
	fail "--init left the stale <stem>.report.html in place"
fi
assert_eq "$(rd_tree_hash "$RD_G/ledger-other")$(shasum -a 256 <"$RD_G/ledger-other.json")$(shasum -a 256 <"$RD_G/ledger-other.report.html")" "$rd_sibling" \
	"--init leaves other ledgers' round dirs, ledgers and reports untouched"

# --init refused with exit 6 touches nothing.
seed_stale "$RD_I_STEM"
printf 'REPORT\n' >"$RD_G/ledger-init.report.html"
rd_before="$(rd_tree_hash "$RD_G/ledger-init")$(shasum -a 256 <"$RD_I")$(shasum -a 256 <"$RD_G/ledger-init.report.html")"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_I" --target "branch:rd") >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "6" "--init over an existing ledger still exits 6"
assert_eq "$(rd_tree_hash "$RD_G/ledger-init")$(shasum -a 256 <"$RD_I")$(shasum -a 256 <"$RD_G/ledger-init.report.html")" "$rd_before" "--init refused with exit 6 leaves <stem>/, the report and the ledger untouched"

# --init --force clears too.
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_I" --target "branch:rd2")
if [[ ! -e "$RD_I_STEM" && ! -e "$RD_G/ledger-init.report.html" && "$(jq -r '.target' "$RD_I")" == "branch:rd2" ]]; then
	pass "--init --force clears a stale <stem>/ and report and rewrites the ledger"
else
	fail "--init --force left the stale <stem>/ or report, or did not rewrite the ledger"
fi
assert_eq "$(rd_tree_hash "$RD_G/ledger-other")$(shasum -a 256 <"$RD_G/ledger-other.json")$(shasum -a 256 <"$RD_G/ledger-other.report.html")" "$rd_sibling" \
	"--init --force leaves other .gauntlet files untouched"

# A caller-supplied ledger basename must not make unrelated cache artifacts
# look like this ledger's owned run directory. Only the reserved `ledger-`
# namespace may authorize stale run-artifact cleanup.
RD_CACHE_LEDGER="$RD_G/cache.json"
mkdir -p "$RD_G/cache/round-1"
printf 'CACHE\n' >"$RD_G/cache/round-1/payload"
printf 'CACHE-REPORT\n' >"$RD_G/cache.report.html"
rd_cache_before="$(rd_tree_hash "$RD_G/cache")$(shasum -a 256 <"$RD_G/cache.report.html")"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_CACHE_LEDGER" --target "branch:cache")
assert_eq "$(rd_tree_hash "$RD_G/cache")$(shasum -a 256 <"$RD_G/cache.report.html")" "$rd_cache_before" \
	"--init with a non-owned cache basename leaves its round directory and report intact"

# Finding 1: outside a .gauntlet parent, --init deletes NOTHING beside the
# ledger (`--ledger docs/plan.json` must never delete docs/plan/).
RD_DOCS="$RD_BASE/docs"
mkdir -p "$RD_DOCS/plan/round-1"
printf 'user doc\n' >"$RD_DOCS/plan/round-1/notes.md"
printf 'user html\n' >"$RD_DOCS/plan.report.html"
rd_before="$(rd_tree_hash "$RD_DOCS")"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_DOCS/plan.json" --target t) >"$TMP_SINK" 2>&1
rm -f "$RD_DOCS/plan.json"
assert_eq "$(rd_tree_hash "$RD_DOCS")" "$rd_before" "--init outside a .gauntlet dir deletes nothing (docs/plan/ and docs/plan.report.html survive)"

# Finding 1: inside .gauntlet, a <stem>/ holding anything but round-* entries
# is left in place with a warning (and the fresh ledger is still written).
RD_M_STEM="$RD_G/ledger-mixed"
seed_stale "$RD_M_STEM"
printf 'not a round\n' >"$RD_M_STEM/notes.txt"
printf 'hidden\n' >"$RD_M_STEM/.hidden"
rd_before="$(rd_tree_hash "$RD_M_STEM")"
set +e
rd_err="$(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_G/ledger-mixed.json" --target t 2>&1 >/dev/null)"
rc=$?
set -e
assert_eq "$rc" "0" "--init with a non-round-shaped <stem>/ still succeeds"
# Unknown entries survive byte-for-byte; the recognized writer-owned run state (round-*) is cleared.
assert_eq "$(cat "$RD_M_STEM/notes.txt")$(cat "$RD_M_STEM/.hidden")" "not a roundhidden" "--init leaves non-round-* entries in a <stem>/ untouched"
assert_eq "$(find "$RD_M_STEM" -maxdepth 1 -name 'round-*' | wc -l | tr -d ' ')" "0" "--init clears the writer-owned round-* entries even when unknown entries stay"
if [[ "$rd_err" == *preserving* ]]; then
	pass "--init warns when it leaves a non-round-shaped <stem>/ in place"
else
	fail "--init gave no warning for a non-round-shaped <stem>/ (stderr: $rd_err)"
fi
RD_NESTED_STEM="$RD_G/ledger-nested"
mkdir -p "$RD_NESTED_STEM/round-1/nested"
printf 'user data\n' >"$RD_NESTED_STEM/round-1/nested/precious.txt"
set +e
rd_nested_err="$(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_G/ledger-nested.json" --target t 2>&1 >/dev/null)"
rc=$?
set -e
assert_eq "$rc" "0" "--init --force succeeds when nested user data blocks stale cleanup"
assert_eq "$(cat "$RD_NESTED_STEM/round-1/nested/precious.txt")" "user data" "--init --force preserves nested user content in stale round directories"
if [[ "$rd_nested_err" == *preserving* || "$rd_nested_err" == *leaving* ]]; then
	pass "--init --force warns when nested user data blocks stale cleanup"
else
	fail "--init --force did not warn when nested user data blocked stale cleanup"
fi
RD_DS_STEM="$RD_G/ledger-ds-store"
seed_stale "$RD_DS_STEM"
printf 'finder metadata\n' >"$RD_DS_STEM/.DS_Store"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_G/ledger-ds-store.json" --target t) >"$TMP_SINK" 2>&1
if [[ -f "$RD_DS_STEM/.DS_Store" ]]; then
	pass "--init --force preserves the existing top-level .DS_Store cleanup exception"
else
	fail "--init --force removed a top-level .DS_Store"
fi
RD_H_STEM="$RD_G/ledger-dot"
seed_stale "$RD_H_STEM"
printf 'hidden\n' >"$RD_H_STEM/.keep"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_G/ledger-dot.json" --target t) >"$TMP_SINK" 2>&1
if [[ -f "$RD_H_STEM/.keep" ]]; then
	pass "--init treats a dotfile in <stem>/ as a non-round entry (left in place)"
else
	fail "--init deleted a <stem>/ holding a dotfile"
fi

# Finding 9: a symlinked or non-regular <stem>.report.html is left in place.
mkdir -p "$RD_G/ledger-repdir.report.html"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_G/ledger-repdir.json" --target t) >"$TMP_SINK" 2>&1
if [[ -d "$RD_G/ledger-repdir.report.html" ]]; then
	pass "--init leaves a directory at <stem>.report.html in place"
else
	fail "--init removed a non-regular <stem>.report.html"
fi
printf 'precious\n' >"$RD_OUT_DIR/report-keep.html"
ln -s "$RD_OUT_DIR/report-keep.html" "$RD_G/ledger-replink.report.html"
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --ledger "$RD_G/ledger-replink.json" --target t) >"$TMP_SINK" 2>&1 || true
if [[ -L "$RD_G/ledger-replink.report.html" && -f "$RD_OUT_DIR/report-keep.html" ]]; then
	pass "--init leaves a symlinked <stem>.report.html (and its target) in place"
else
	fail "--init removed a symlinked <stem>.report.html or its target"
fi

# --init over a symlinked <stem> is refused (exit 1) and removes nothing.
RD_S_L="$RD_G/ledger-symi.json"
ln -s "$RD_OUT_DIR" "$RD_G/ledger-symi"
rd_before="$(rd_tree_hash "$RD_OUT_DIR")"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_S_L" --target t) >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "1" "--init --force refuses a symlinked <stem> with exit 1"
assert_eq "$(rd_tree_hash "$RD_OUT_DIR")" "$rd_before" "--init --force deleted nothing behind a symlinked <stem>"
if [[ ! -e "$RD_S_L" ]]; then
	pass "--init --force wrote no ledger after the guard refusal"
else
	fail "--init --force wrote a ledger despite the guard refusal"
fi

# Finding 3: the ledger-path guards run BEFORE the stale-dir clear, so an init
# refused for a symlinked ledger leaf leaves the prior run's round files and
# report intact.
RD_SL_STEM="$RD_G/ledger-symleaf"
seed_stale "$RD_SL_STEM"
printf 'REPORT\n' >"$RD_G/ledger-symleaf.report.html"
ln -s "$RD_OUT_DIR/elsewhere.json" "$RD_G/ledger-symleaf.json"
rd_before="$(rd_tree_hash "$RD_SL_STEM")$(shasum -a 256 <"$RD_G/ledger-symleaf.report.html")"
set +e
(cd "$RD_BASE" && "$LEDGER_SCRIPT" --init --force --ledger "$RD_G/ledger-symleaf.json" --target t) >"$TMP_SINK" 2>&1
rc=$?
set -e
assert_eq "$rc" "1" "--init --force refuses a symlinked ledger leaf with exit 1"
assert_eq "$(rd_tree_hash "$RD_SL_STEM")$(shasum -a 256 <"$RD_G/ledger-symleaf.report.html")" "$rd_before" \
	"--init refused for a symlinked ledger leaf leaves round files and report intact"

# --- 16. gc_ledger_path: sourced directly from gauntlet-common.sh (both mirrors) ---
# This needs its own sourcing harness since the script is normally invoked as
# a subprocess by convergence-ledger.sh, not sourced by tests. CLAUDE_COMMON
# is already sourced at the top of this file (for gc_sha1); only the Codex
# copy needs declaring here.

CODEX_COMMON="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/gauntlet-common.sh"

assert_gc_ledger_path_for() {
	local common_file="$1" mirror_label="$2"
	if [[ ! -f "$common_file" ]]; then
		fail "$mirror_label: gauntlet-common.sh missing: $common_file"
		return
	fi
	(
		# shellcheck source=/dev/null
		. "$common_file"

		local slug_path
		slug_path="$(gc_ledger_path "feature/foo-bar" claude)"
		local slug_basename
		slug_basename="$(basename "$slug_path")"
		if [[ "$slug_basename" != *"/"* && "$slug_basename" == *"feature-foo-bar"* ]]; then
			pass "$mirror_label: gc_ledger_path slugifies a branch name containing '/' to a '/'-free, filesystem-safe basename"
		else
			fail "$mirror_label: gc_ledger_path slugifies a branch name containing '/' to a '/'-free, filesystem-safe basename (got '$slug_basename')"
		fi

		local p1 p2
		p1="$(gc_ledger_path "branch:determinism-check" claude)"
		p2="$(gc_ledger_path "branch:determinism-check" claude)"
		if [[ "$p1" == "$p2" ]]; then
			pass "$mirror_label: gc_ledger_path is deterministic (same target+author -> same path)"
		else
			fail "$mirror_label: gc_ledger_path is deterministic (same target+author -> same path) (got '$p1' vs '$p2')"
		fi

		local pa pb
		pa="$(gc_ledger_path "branch:target-a" claude)"
		pb="$(gc_ledger_path "branch:target-b" claude)"
		if [[ "$pa" != "$pb" ]]; then
			pass "$mirror_label: gc_ledger_path distinct targets produce distinct paths (collision-safety)"
		else
			fail "$mirror_label: gc_ledger_path distinct targets produce distinct paths (collision-safety) (got '$pa' == '$pb')"
		fi

		local expected_root anchored_path
		expected_root="$(git rev-parse --show-toplevel)/.gauntlet/"
		anchored_path="$(gc_ledger_path "branch:anchor-check" claude)"
		if [[ "$anchored_path" == "$expected_root"* ]]; then
			pass "$mirror_label: gc_ledger_path is rooted at \$(git rev-parse --show-toplevel)/.gauntlet/"
		else
			fail "$mirror_label: gc_ledger_path is rooted at \$(git rev-parse --show-toplevel)/.gauntlet/ (got '$anchored_path', expected prefix '$expected_root')"
		fi

		local bogus_path
		bogus_path="$(CLAUDE_PLUGIN_ROOT="/bogus/plugin/root/that/does/not/exist" SKILL_DIR="/bogus/skill/dir/that/does/not/exist" gc_ledger_path "branch:anchor-check" claude)"
		if [[ "$bogus_path" == "$anchored_path" ]]; then
			pass "$mirror_label: gc_ledger_path's emitted path is unaffected by a bogus CLAUDE_PLUGIN_ROOT/SKILL_DIR (anchored at repo root, not the plugin anchor)"
		else
			fail "$mirror_label: gc_ledger_path's emitted path is unaffected by a bogus CLAUDE_PLUGIN_ROOT/SKILL_DIR (got '$bogus_path', expected '$anchored_path')"
		fi
	)
}

assert_gc_ledger_path_for "$CLAUDE_COMMON" "gc_ledger_path (Claude mirror)"
assert_gc_ledger_path_for "$CODEX_COMMON" "gc_ledger_path (Codex mirror)"

# Cross-mirror: gc_ledger_path's function body (not the whole file) is identical.
extract_fn_body() {
	local file="$1"
	sed -n '/^gc_ledger_path()[[:space:]]*{/,/^}/p' "$file"
}
claude_fn_body="$(extract_fn_body "$CLAUDE_COMMON")"
codex_fn_body="$(extract_fn_body "$CODEX_COMMON")"
if [[ -n "$claude_fn_body" && "$claude_fn_body" == "$codex_fn_body" ]]; then
	pass "gc_ledger_path function body is byte-identical across both mirrors"
else
	fail "gc_ledger_path function body is byte-identical across both mirrors"
fi

# --- 17. Cross-mirror byte-identity: convergence-ledger.sh (whole file) ---
# gauntlet-common.sh is deliberately NOT held to whole-file identity (it
# legitimately diverges at the ${CLAUDE_PLUGIN_ROOT}/$SKILL_DIR anchor lines
# in gc_bundled_scripts_dir) — only gc_ledger_path's function body is checked
# above (section 16). convergence-ledger.sh itself has no such divergence and
# must stay byte-identical across mirrors per Requirements.

CODEX_LEDGER_SCRIPT="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh"
if [[ ! -f "$CODEX_LEDGER_SCRIPT" ]]; then
	fail "Codex mirror convergence-ledger.sh missing: $CODEX_LEDGER_SCRIPT"
elif diff -q "$LEDGER_SCRIPT" "$CODEX_LEDGER_SCRIPT" >/dev/null 2>&1; then
	pass "convergence-ledger.sh is byte-identical across the Claude and Codex mirrors"
else
	fail "convergence-ledger.sh is byte-identical across the Claude and Codex mirrors"
fi

# --- 18. Phase 3 golden/byte-parity: flag-absent key behaviour is unchanged -
# Plan: docs/dev_plans/20260823-feature-review-skills-resilience.md, Phase 3,
# Goal: "Existing ledger decisions are byte-for-byte unchanged when the key
# flags [--present-keys/--claimed-keys] are absent." This locks the exact
# on-disk ledger shape produced by an append call that never mentions the new
# flags: no present_keys/claimed_keys/fixed_keys pollution, decision tokens
# unchanged from the pre-Phase-3 golden values asserted in sections 1-17
# above. The run_id added later is injected from the fresh ledger because its
# opaque value is intentionally different per initialization. The rest of the
# golden JSON is constructed inline (via jq, not a checked-in fixture).
# A fresh ledger is stamped schema_version 2 (the stamp is the only intended
# difference from the pre-stamp golden shape).

golden_flag_absent_round() {
	local label="$1" count="$2" structural="$3" local_="$4" pass_type="$5" quarantine="$6" expected_json="$7"
	local ledger
	ledger="$(new_ledger)"
	"$LEDGER_SCRIPT" --ledger "$ledger" --target "branch:golden-$label" --count "$count" \
		--structural "$structural" --local "$local_" --pass-type "$pass_type" \
		--quarantine "$quarantine" >/dev/null
	local actual
	actual="$(jq -S . "$ledger")"
	local expected run_id
	run_id="$(jq -r '.run_id' "$ledger")"
	expected="$(jq -S --arg run_id "$run_id" '. + {run_id:$run_id}' <<<"$expected_json")"
	assert_eq "$actual" "$expected" "$label: flag-absent append produces byte-for-byte-identical ledger shape (no present_keys/claimed_keys/fixed_keys pollution)"
}

golden_flag_absent_round "clean-full-pass" 0 0 0 full 0 \
	'{"schema_version":2,"target":"branch:golden-clean-full-pass","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":0,"structural_tally":0,"local_tally":0,"pass_type":"full","quarantine_size":0,"unresolved_gates":0}]}'

golden_flag_absent_round "quarantine-success" 0 0 0 full 3 \
	'{"schema_version":2,"target":"branch:golden-quarantine-success","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":0,"structural_tally":0,"local_tally":0,"pass_type":"full","quarantine_size":3,"unresolved_gates":0}]}'

golden_flag_absent_round "confirm-with-findings" 4 0 4 confirm 0 \
	'{"schema_version":2,"target":"branch:golden-confirm-with-findings","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":4,"structural_tally":0,"local_tally":4,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0}]}'

# Decision tokens for the same three vectors must also be unchanged.
L_golden_tok="$(new_ledger)"
tok_golden="$(round "$L_golden_tok" 0 0 0 full 0)"
assert_eq "$tok_golden" "success" "flag-absent decision token unchanged: clean full pass -> success"

# --- 18b. Ledger schema_version: stamp on creation, reader rule ------------
# Plan: docs/dev_plans/20261212-feature-ledger-state-schema.md, Resolved
# decision 13. Every creation path writes 2; an absent field reads as 1 and is
# never rewritten by a read or an append; a non-integer is an error; a future
# value warns once per call and still reads known fields.

SV_BASE="$(mktemp -d)"
SV_BASE="$(cd "$SV_BASE" && pwd -P)"
git init -q "$SV_BASE"
TMP_DIRS+=("$SV_BASE")
mkdir -p "$SV_BASE/.gauntlet"

SV_INIT="$SV_BASE/.gauntlet/sv-init.json"
"$LEDGER_SCRIPT" --init --ledger "$SV_INIT" --target "branch:sv" >/dev/null
assert_eq "$(jq -r '.schema_version' "$SV_INIT")" "2" "schema_version: --init stamps 2"
assert_eq "$(jq -c 'has("fixed_keys") or has("pending_claims")' "$SV_INIT")" "false" "schema_version: --init stays free of fixed_keys/pending_claims"
"$LEDGER_SCRIPT" --init --force --ledger "$SV_INIT" --target "branch:sv" >/dev/null
assert_eq "$(jq -r '.schema_version' "$SV_INIT")" "2" "schema_version: --init --force re-stamps 2"

SV_FIRST="$SV_BASE/.gauntlet/sv-first.json"
"$LEDGER_SCRIPT" --ledger "$SV_FIRST" --target "branch:sv" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 >/dev/null
assert_eq "$(jq -r '.schema_version' "$SV_FIRST")" "2" "schema_version: the first append (no --init) stamps 2"

SV_OLD="$SV_BASE/.gauntlet/sv-old.json"
printf '{"target":"branch:sv","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":3,"structural_tally":0,"local_tally":3,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0}]}\n' >"$SV_OLD"
sv_before="$(cat "$SV_OLD")"
sv_err="$("$LEDGER_SCRIPT" --last-decision --ledger "$SV_OLD" --target "branch:sv" 2>&1 >/dev/null || true)"
assert_eq "$sv_err" "" "schema_version: an absent value reads as 1 with no warning"
assert_eq "$(cat "$SV_OLD")" "$sv_before" "schema_version: a read never rewrites an unstamped ledger"
"$LEDGER_SCRIPT" --ledger "$SV_OLD" --target "branch:sv" --count 2 --structural 0 --local 2 --pass-type confirm --quarantine 0 >/dev/null
assert_eq "$(jq 'has("schema_version")' "$SV_OLD")" "false" "schema_version: an append onto an unstamped ledger leaves it unstamped"

for sv_bad in '"two"' '1.5' 'null'; do
	jq --argjson v "$sv_bad" '.schema_version = $v' "$SV_OLD" >"$SV_OLD.tmp" && mv "$SV_OLD.tmp" "$SV_OLD"
	sv_snap="$(cat "$SV_OLD")"
	assert_nonzero_exit "schema_version: $sv_bad is an error on append" \
		"$LEDGER_SCRIPT" --ledger "$SV_OLD" --target "branch:sv" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0
	assert_nonzero_exit "schema_version: $sv_bad is an error on --last-decision" \
		"$LEDGER_SCRIPT" --last-decision --ledger "$SV_OLD" --target "branch:sv"
	assert_eq "$(cat "$SV_OLD")" "$sv_snap" "schema_version: $sv_bad error leaves the ledger untouched"
done

jq '.schema_version = 99' "$SV_OLD" >"$SV_OLD.tmp" && mv "$SV_OLD.tmp" "$SV_OLD"
sv_err="$("$LEDGER_SCRIPT" --ledger "$SV_OLD" --target "branch:sv" --count 1 --structural 0 --local 1 --pass-type confirm --quarantine 0 2>&1 >/dev/null)"
assert_eq "$(printf '%s\n' "$sv_err" | grep -c 'warning')" "1" "schema_version: a future value warns once per call"
assert_eq "$(jq -r '.schema_version' "$SV_OLD")" "99" "schema_version: a future value is never rewritten"

# Every numeric ledger field the reader takes as an integer, across literal
# forms jq parses: only canonical decimal of at most 15 digits is one, since
# jq prints the literal back and bash compares that text. Each field is tried
# on a zero-round ledger (version and root fields, read before the no-rounds
# short-circuit) and on a one-round ledger (last-round fields).
sv_cell_ledger() {
	local field="$1" token="$2" rounds='[]'
	local version=2 loop=1 count=3
	case "$field" in
	schema_version) version="$token" ;;
	loop_counter) loop="$token" ;;
	count)
		count="$token"
		rounds='[{"count":COUNT,"structural_tally":0,"local_tally":3,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0}]'
		;;
	esac
	rounds="${rounds/COUNT/$count}"
	printf '{"schema_version":%s,"target":"branch:sv","cap":10,"k":2,"loop_counter":%s,"rounds":%s}\n' \
		"$version" "$loop" "$rounds" >"$SV_CELL"
}
SV_CELL="$SV_BASE/.gauntlet/sv-cell.json"
for sv_field in schema_version loop_counter count; do
	for sv_token in Infinity -Infinity NaN 1e400 1E+2 1.0 1000000000000000 100000000000000000000; do
		sv_cell_ledger "$sv_field" "$sv_token"
		set +e
		"$LEDGER_SCRIPT" --last-decision --ledger "$SV_CELL" --target "branch:sv" >/dev/null 2>&1
		sv_rc=$?
		set -e
		assert_eq "$sv_rc" "2" "ledger integer: $sv_field $sv_token is not an integer"
	done
	sv_cell_ledger "$sv_field" 2
	set +e
	"$LEDGER_SCRIPT" --last-decision --ledger "$SV_CELL" --target "branch:sv" >/dev/null 2>&1
	sv_rc=$?
	set -e
	assert_ne "$sv_rc" "2" "ledger integer: $sv_field 2 is an integer"
done
sv_cell_ledger schema_version 999999999999999
sv_err="$("$LEDGER_SCRIPT" --last-decision --ledger "$SV_CELL" --target "branch:sv" 2>&1 >/dev/null || true)"
assert_eq "$(printf '%s\n' "$sv_err" | grep -c 'exceeds supported version')" "1" "ledger integer: a 15-digit future schema_version still warns and reads"
for sv_arg in 1000000000000000 08 -1 1e2; do
	assert_nonzero_exit "ledger integer: --count $sv_arg is a usage error" \
		"$LEDGER_SCRIPT" --ledger "$SV_CELL.args" --target "branch:sv" --count "$sv_arg" --structural 0 --local 0 --pass-type confirm --quarantine 0
done

# --- 19. Backward compat: --resume (append + --last-decision) on a
#         pre-change ledger file lacking the new fields (no fixed_keys key
#         at all, matching a ledger written before Phase 3 shipped) --------

PRECHANGE_LEDGER="$(new_ledger)"
printf '{"target":"branch:precompat","cap":10,"k":2,"loop_counter":1,"rounds":[{"count":0,"structural_tally":0,"local_tally":0,"pass_type":"full","quarantine_size":0,"unresolved_gates":0}]}\n' >"$PRECHANGE_LEDGER"

set +e
precompat_peek="$("$LEDGER_SCRIPT" --last-decision --ledger "$PRECHANGE_LEDGER" --target "branch:precompat")"
precompat_peek_exit=$?
set -e
assert_eq "$precompat_peek" "success" "backward compat: --last-decision on a pre-Phase-3 ledger (no fixed_keys field) reads back its correct token"
assert_eq "$precompat_peek_exit" "5" "backward compat: --last-decision on the pre-Phase-3 ledger's terminal token still exits 5"

# A fresh --resume-style append onto that same pre-change ledger, with the
# new key flags actually supplied this time, must not crash on the missing
# fixed_keys field -- it should treat "field absent" as "empty fixed_keys".
PRECHANGE_LEDGER2="$(new_ledger)"
printf '{"target":"branch:precompat2","cap":10,"k":2,"loop_counter":2,"rounds":[{"count":3,"structural_tally":0,"local_tally":3,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0},{"count":3,"structural_tally":0,"local_tally":3,"pass_type":"confirm","quarantine_size":0,"unresolved_gates":0}]}\n' >"$PRECHANGE_LEDGER2"

present_keys_file="$(mktemp)"
TMP_LEDGERS+=("$present_keys_file")
precompat_err="$(mktemp)"
TMP_LEDGERS+=("$precompat_err")
printf 'some-regression-key\n' >"$present_keys_file"

set +e
precompat_resume_tok="$("$LEDGER_SCRIPT" --ledger "$PRECHANGE_LEDGER2" --target "branch:precompat2" \
	--count 0 --structural 0 --local 0 --pass-type full --quarantine 0 \
	--present-keys "$present_keys_file" 2>"$precompat_err")"
precompat_resume_exit=$?
set -e
if [[ "$precompat_resume_exit" -eq 0 ]]; then
	pass "backward compat: --resume append onto a pre-Phase-3 ledger (missing fixed_keys field) with --present-keys supplied does not crash, resolves normally ('$precompat_resume_tok')"
else
	fail "backward compat: --resume append onto a pre-Phase-3 ledger with --present-keys supplied must not crash (got exit $precompat_resume_exit)"
fi
assert_ne "$precompat_resume_tok" "regression" "backward compat: a present key never previously claimed on the pre-Phase-3 ledger must not spuriously fire regression (absent fixed_keys treated as empty, not as 'everything is fixed')"

# =========================================================================
# I7 byte-parity guard: a ledger built with NEITHER --present-keys NOR
# --claimed-keys ever supplied, across every round, must carry NEITHER
# `fixed_keys` NOR `pending_claims` at all -- the whole regression-key
# machinery (F1's deferred-promotion state) is additive and must not
# pollute a flags-absent ledger's shape.
# =========================================================================

FLAGS_ABSENT_LEDGER="$(new_ledger)"
"$LEDGER_SCRIPT" --ledger "$FLAGS_ABSENT_LEDGER" --count 3 --structural 0 --local 3 --pass-type full --quarantine 0 >/dev/null
"$LEDGER_SCRIPT" --ledger "$FLAGS_ABSENT_LEDGER" --count 0 --structural 1 --local 0 --pass-type full --quarantine 0 >/dev/null
"$LEDGER_SCRIPT" --ledger "$FLAGS_ABSENT_LEDGER" --count 0 --structural 0 --local 0 --pass-type full --quarantine 0 >/dev/null

if jq -e 'has("fixed_keys")' "$FLAGS_ABSENT_LEDGER" >/dev/null 2>&1; then
	fail "I7: a flags-absent ledger (never saw --present-keys/--claimed-keys) must NOT have a fixed_keys field"
else
	pass "I7: a flags-absent ledger has no fixed_keys field"
fi

if jq -e 'has("pending_claims")' "$FLAGS_ABSENT_LEDGER" >/dev/null 2>&1; then
	fail "I7: a flags-absent ledger (never saw --present-keys/--claimed-keys) must NOT have a pending_claims field"
else
	pass "I7: a flags-absent ledger has no pending_claims field"
fi

if jq -e '.rounds | map(has("present_keys") or has("claimed_keys")) | any' "$FLAGS_ABSENT_LEDGER" >/dev/null 2>&1; then
	fail "I7: a flags-absent ledger must not carry present_keys/claimed_keys on ANY round"
else
	pass "I7: a flags-absent ledger carries no present_keys/claimed_keys on any round"
fi

# --- G7 (finding 10): @tsv + IFS=$'\t' collapses EMPTY fields -------------
# Tab is IFS-whitespace, so bash collapses runs of tabs and empty fields
# vanish, shifting every later field. On a ledger written before `cap`/`k`
# were persisted (or one carrying an explicit `"cap": null`), the decision
# chain read shifted values: `pass_type` became `0`, so a clean full pass
# could never fire `success`, and --last-decision silently degraded to
# `continue`.

handmade_ledger() {
	local f
	f="$(mktemp)"
	TMP_LEDGERS+=("$f")
	cat >"$f"
	printf '%s\n' "$f"
}

# (a) A pre-cap/k ledger: neither key present at all.
L_precap="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
precap_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_precap" 2>/dev/null || true)"
assert_eq "$precap_tok" "success" "G7(a): a pre-cap/k ledger's clean full pass still decodes to success (no field shift)"

# (b) An explicit "cap": null / "k": null must behave like absent, not like
# the literal string "null".
L_nullcap="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "cap": null,
  "k": null,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 2,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
nullcap_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_nullcap" 2>/dev/null || true)"
assert_eq "$nullcap_tok" "success_with_quarantine" "G7(b): an explicit \"cap\": null decodes as absent, not as the string \"null\""

# (c) A round whose pass_type is 'confirm' with findings must still decode
# positionally even with cap/k absent.
L_confirm="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 2,
  "rounds": [
    {
      "count": 4,
      "structural_tally": 2,
      "local_tally": 2,
      "pass_type": "confirm",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
confirm_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_confirm" 2>/dev/null || true)"
assert_eq "$confirm_tok" "restart" "G7(c): structural_tally decodes in the right position with cap/k absent (-> restart)"

# --- G7 (finding 14): unresolved_gates and non-integral numbers ------------
# validate_last_round_fields never checked unresolved_gates, and `number`
# admits 1.5. Both reached bash arithmetic and crashed outside the
# documented exit-code contract.

L_bad_unresolved="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": "oops"
    }
  ]
}
EOF
)"
bu_rc=0
bu_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_bad_unresolved" 2>/dev/null)" || bu_rc=$?
if [[ "$bu_rc" -eq 2 && -z "$bu_out" ]]; then
	pass "G7(d): a non-numeric unresolved_gates exits 2 (invalid ledger), not an arithmetic crash"
else
	fail "G7(d): non-numeric unresolved_gates should exit 2 with empty stdout (rc=$bu_rc, out='$bu_out')"
fi

L_frac="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 1.5
    }
  ]
}
EOF
)"
fr_rc=0
fr_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_frac" 2>/dev/null)" || fr_rc=$?
if [[ "$fr_rc" -eq 2 && -z "$fr_out" ]]; then
	pass "G7(e): a non-integral unresolved_gates (1.5) exits 2, not an arithmetic crash"
else
	fail "G7(e): non-integral unresolved_gates should exit 2 with empty stdout (rc=$fr_rc, out='$fr_out')"
fi

L_frac_count="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "rounds": [
    {
      "count": 1.5,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
fc_rc=0
fc_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_frac_count" 2>/dev/null)" || fc_rc=$?
if [[ "$fc_rc" -eq 2 && -z "$fc_out" ]]; then
	pass "G7(f): a non-integral count (1.5) exits 2, not an arithmetic crash"
else
	fail "G7(f): non-integral count should exit 2 with empty stdout (rc=$fc_rc, out='$fc_out')"
fi

# A missing unresolved_gates stays legal (it defaults to 0) — the tightened
# validator must not break the documented backward-compatible ledger shape.
L_no_unresolved="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0
    }
  ]
}
EOF
)"
nu_tok="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_no_unresolved" 2>/dev/null || true)"
assert_eq "$nu_tok" "success" "G7(g): a ledger with no unresolved_gates key still decodes (defaults to 0)"

# --- G8. The ledger write must be a same-filesystem rename ---------------
#
# r2 finding #18: both write paths (`write_fresh_ledger` and the round-append
# handler) used a bare `mktemp`, which lands in $TMPDIR, then `mv` to
# $LEDGER_PATH. The header asserts the write cannot leave a truncated file if
# killed mid-write — true only for a same-filesystem `rename(2)`. `mv` across
# filesystems is a copy-then-unlink, which has no such guarantee (macOS
# happens to put /tmp on the same device; Linux CI commonly puts it on tmpfs).
#
# Invariant, old -> new: "atomic replace" held only when $TMPDIR happened to
# share a device with the ledger's directory -> it holds unconditionally,
# because the temp file is created IN THE LEDGER'S OWN DIRECTORY (the
# in-directory template `persist_atomic_write` already uses).
#
# Two observable consequences are asserted, since the rename itself is not
# directly observable: (a) the temp file is a sibling of the ledger, so no
# `.ledger.*` residue may survive a successful write; (b) the write no longer
# depends on $TMPDIR at all, so an unusable $TMPDIR must not break it.

g8_dir="$(mktemp -d)"
g8_ledger="$g8_dir/sub/gauntlet-ledger.json"

# (a) fresh-ledger write (--init path) then an append round, both clean.
g8_tok_init="$(round "$g8_ledger" 1 0 1 full 0 --target "branch:g8" || true)"
g8_tok_append="$(round "$g8_ledger" 0 0 0 full 0 || true)"
if [[ ! -f "$g8_ledger" ]]; then
	fail "G8(a): no ledger written at $g8_ledger (tokens: '$g8_tok_init'/'$g8_tok_append')"
elif [[ -n "$(find "$g8_dir" -name '.ledger.*' -print -quit)" ]]; then
	fail "G8(a): temp-file residue left beside the ledger: $(find "$g8_dir" -name '.ledger.*')"
elif ! jq empty "$g8_ledger" >/dev/null 2>&1; then
	fail "G8(a): ledger is not valid JSON after two writes"
else
	pass "G8(a): both write paths leave a valid ledger and no .ledger.* residue"
fi

# (b) an unusable $TMPDIR must not break either write path. A bare `mktemp`
# fails outright here; an in-directory template never consults $TMPDIR.
g8_dir2="$(mktemp -d)"
g8_ledger2="$g8_dir2/sub/gauntlet-ledger.json"
g8_rc=0
TMPDIR=/nonexistent-skein-r2 "$LEDGER_SCRIPT" --ledger "$g8_ledger2" \
	--target "branch:g8b" --count 1 --structural 0 --local 1 \
	--pass-type full --quarantine 0 >"$g8_dir2/tok" 2>"$g8_dir2/err" || g8_rc=$?
if [[ $g8_rc -ne 0 ]]; then
	fail "G8(b): fresh-ledger write failed under an unusable \$TMPDIR (rc=$g8_rc; $(tr '\n' ' ' <"$g8_dir2/err"))"
elif [[ ! -f "$g8_ledger2" ]]; then
	fail "G8(b): no ledger written under an unusable \$TMPDIR"
else
	g8_rc2=0
	TMPDIR=/nonexistent-skein-r2 "$LEDGER_SCRIPT" --ledger "$g8_ledger2" \
		--count 0 --structural 0 --local 0 --pass-type full --quarantine 0 \
		>"$g8_dir2/tok2" 2>"$g8_dir2/err2" || g8_rc2=$?
	if [[ $g8_rc2 -ne 0 ]]; then
		fail "G8(b): append round failed under an unusable \$TMPDIR (rc=$g8_rc2; $(tr '\n' ' ' <"$g8_dir2/err2"))"
	elif [[ "$(jq -r '.loop_counter' "$g8_ledger2")" != "2" ]]; then
		fail "G8(b): append round under an unusable \$TMPDIR did not record the round (loop_counter=$(jq -r '.loop_counter' "$g8_ledger2"))"
	else
		pass "G8(b): both write paths are independent of \$TMPDIR"
	fi
fi

# (c) The rename's atomicity is NOT directly observable from a test: `mv`
# across filesystems still succeeds (it degrades to copy-then-unlink), and on
# macOS a bare `mktemp` ignores $TMPDIR entirely, so (b) above cannot go RED
# on this host even though it is the real Linux-CI regression. Assert the
# mechanism structurally as well: every `mktemp` in the ledger must be given
# an IN-DIRECTORY template derived from the ledger's own path, so the
# subsequent `mv` is always a same-filesystem rename(2). The Guardrail 8 copy
# temps use the round directory (the ledger path without .json, plus
# round-N) so a crash leaves a name round_dir_is_runtime_owned accepts.
g8_bare="$(awk '
	{ line = $0; sub(/^[[:space:]]+/, "", line) }
	line ~ /^#/ { next }
	/mktemp/ && !/dirname/ && !/mktemp "\$round_dir\// { printf "%d:%s\n", NR, line }
' "$LEDGER_SCRIPT")"
if [[ -n "$g8_bare" ]]; then
	fail "G8(c): convergence-ledger.sh has a mktemp with no in-directory template (mv would be cross-filesystem): $g8_bare"
else
	pass "G8(c): every mktemp in convergence-ledger.sh uses an in-directory template"
fi
rm -rf "$g8_dir" "$g8_dir2"

# ---------------------------------------------------------------------------
# (G12) The ledger write paths must refuse a symlinked target or parent.
#
# persist_atomic_write (scripts/lib/persist-common.sh) guards exactly this
# case for the state files and documents the threat: `.gauntlet/` is
# gitignored, but a *tracked* symlink at that path still materialises on
# checkout, and `mkdir -p` follows it. Impact is bounded (a ledger-shaped
# JSON file in an attacker-chosen user-writable directory) -- the asymmetry
# inside one change set is the point.
#
# The fixture is a scratch REPO on purpose: the guard's parent walk is
# deliberately bounded to the worktree (a checkout is the only way this
# symlink appears), so a bare directory in $TMPDIR would exercise the
# bounded, early-return path instead of the real one. It is not built in this
# checkout: test-just-push.sh, which `just ci-parallel` runs beside this
# suite, lists the checkout's untracked files and then copies them.
# ---------------------------------------------------------------------------
g12_base="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-g12.XXXXXX")"
TMP_DIRS+=("$g12_base")
git init -q "$g12_base"
mkdir -p "$g12_base/run" "$g12_base/outside"
ln -s "$g12_base/outside" "$g12_base/run/.gauntlet"
g12_ledger="$g12_base/run/.gauntlet/ledger.json"

set +e
g12_err="$(bash "$LEDGER_SCRIPT" --ledger "$g12_ledger" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g12_rc=$?
set -e

if [[ "$g12_rc" -ne 0 ]]; then
	pass "G12: a fresh-ledger write through a symlinked parent exits non-zero (rc=$g12_rc)"
else
	fail "G12: a fresh-ledger write through a symlinked parent must exit non-zero (got 0)"
fi
if [[ "$g12_err" == *"refusing to operate on symlink"* ]]; then
	pass "G12: the refusal names the symlink in its diagnostic"
else
	fail "G12: expected a 'refusing to operate on symlink' diagnostic, got: $g12_err"
fi
if [[ ! -e "$g12_base/outside/ledger.json" ]]; then
	pass "G12: nothing was written through the symlink into the outside directory"
else
	fail "G12: the write escaped through the symlink to $g12_base/outside/ledger.json"
fi

# A DIRECT symlink at the ledger path itself is refused too.
mkdir -p "$g12_base/run2/.gauntlet"
ln -s "$g12_base/outside/direct.json" "$g12_base/run2/.gauntlet/ledger.json"
set +e
g12_direct_err="$(bash "$LEDGER_SCRIPT" --ledger "$g12_base/run2/.gauntlet/ledger.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g12_direct_rc=$?
set -e
if [[ "$g12_direct_rc" -ne 0 && "$g12_direct_err" == *"refusing to operate on symlink"* && ! -e "$g12_base/outside/direct.json" ]]; then
	pass "G12: a symlink AT the ledger path is refused and nothing is written through it"
else
	fail "G12: direct-symlink case: rc=$g12_direct_rc err='$g12_direct_err'"
fi

# Control: the same write into a real directory still succeeds, so the guard
# is rejecting the symlink and not the write path.
mkdir -p "$g12_base/clean/.gauntlet"
set +e
bash "$LEDGER_SCRIPT" --ledger "$g12_base/clean/.gauntlet/ledger.json" --init --target "t" --cap 3 --k 2 >/dev/null 2>&1
g12_clean_rc=$?
set -e
if [[ "$g12_clean_rc" -eq 0 && -f "$g12_base/clean/.gauntlet/ledger.json" ]]; then
	pass "G12(control): an unsymlinked ledger path still writes normally"
else
	fail "G12(control): a clean ledger write broke (rc=$g12_clean_rc)"
fi

rm -rf "$g12_base"

# ---------------------------------------------------------------------------
# G13 (r4 F7 + Codex addendum) — the parent walk is bounded BY the worktree
# root, and it does not give up on an ancestor that does not exist yet.
#
# F7: the old loop advanced `parent` past the already-checked parent and then
# applied `-L` BEFORE the root-equality break, so when the checked parent WAS
# the root, the first iteration tested the ROOT'S PARENT. Under a repo whose
# own ancestor is a symlink (`/tmp` -> `/private/tmp` on macOS is the everyday
# case) that refused a perfectly legitimate `--init`.
#
# Codex addendum (convergence-ledger.sh:508): the containment probe returned
# SUCCESS when `cd "$parent"` failed. For `--ledger "$repo/link/sub/new/l.json"`
# with `link` a symlink pointing out of the repo, `$repo/link/sub/new` does not
# exist, the probe bailed out with 0, and `mkdir -p` then followed the symlink
# and wrote the ledger outside the worktree. Unresolved ancestors must be
# WALKED, not treated as proof of safety.
# ---------------------------------------------------------------------------

# Fixture geometry matches the reported repro exactly: the SYMLINK is the
# worktree root's PARENT (`symtest` -> `symreal`), and every component from
# the root downward is a real directory.
g13_base="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-g13.XXXXXX")"
g13_real="$g13_base/symreal"
g13_link="$g13_base/symtest"
mkdir -p "$g13_real/repo"
ln -s "$g13_real" "$g13_link"
g13_repo="$g13_link/repo"

(
	cd "$g13_repo"
	git init -q
	git config user.email "t@example.com"
	git config user.name "T"
	echo x >README.md
	git add README.md
	git commit -q -m init
) >/dev/null 2>&1

set +e
g13_sym_err="$(cd "$g13_repo" && bash "$LEDGER_SCRIPT" --ledger "$g13_repo/.gauntlet/ledger.json" \
	--init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g13_sym_rc=$?
set -e
if [[ "$g13_sym_rc" -eq 0 && -f "$g13_real/repo/.gauntlet/ledger.json" ]]; then
	pass "G13(F7): a repo under a symlinked ancestor still --inits (nothing above the worktree root is -L-tested)"
else
	fail "G13(F7): rc=$g13_sym_rc err='$g13_sym_err' (a symlinked ancestor ABOVE the worktree root must not be tested)"
fi

# Codex addendum: an UNRESOLVED chain, strictly inside the root, whose first
# EXISTING component is a symlink out of the repo. `$repo/link2/sub/new` does
# not exist, so the old containment probe could not `cd` into it and returned
# SUCCESS -- then `mkdir -p` followed `link2` and wrote the ledger outside the
# worktree. The walk must climb through the unresolved components, reach
# `link2`, and refuse before anything is created.
g13_out="$g13_base/outside"
mkdir -p "$g13_out"
ln -s "$g13_out" "$g13_real/repo/link2"
set +e
g13_unres_err="$(cd "$g13_repo" && bash "$LEDGER_SCRIPT" \
	--ledger "$g13_repo/link2/sub/new/ledger.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g13_unres_rc=$?
set -e
if [[ "$g13_unres_rc" -ne 0 && "$g13_unres_err" == *"refusing to operate on symlink"* &&
	! -e "$g13_out/sub" ]]; then
	pass "G13(addendum): an unresolved ancestor chain through a symlink is refused before mkdir"
else
	fail "G13(addendum): rc=$g13_unres_rc err='$g13_unres_err' escaped=$([[ -e "$g13_out/sub" ]] && echo yes || echo no)"
fi

# Control: a symlinked INTERMEDIATE directory strictly inside the root is
# still refused -- the F7 fix must not widen the hole it narrows.
ln -s "$g13_out" "$g13_real/repo/inner"
set +e
g13_inner_err="$(cd "$g13_repo" && bash "$LEDGER_SCRIPT" \
	--ledger "$g13_repo/inner/ledger.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g13_inner_rc=$?
set -e
if [[ "$g13_inner_rc" -ne 0 && "$g13_inner_err" == *"refusing to operate on symlink"* &&
	! -e "$g13_out/ledger.json" ]]; then
	pass "G13(control): a symlinked intermediate dir strictly inside the root is still refused"
else
	fail "G13(control): rc=$g13_inner_rc err='$g13_inner_err'"
fi

# G14 (C1, design step 1): a `..` component anywhere in the ledger path is
# REFUSED outright. This is not tidiness -- it is what makes every other check
# in this guard sound. The walk is lexical, and lexical normalisation is
# unsound under symlinks: `$repo/link/../.gauntlet` does NOT mean
# `$repo/.gauntlet` when `link` is a symlink, it means
# `<link-target-parent>/.gauntlet`. Any guard that reasons about components
# can be walked straight past by a `..` that re-enters somewhere else, so the
# fail-closed answer is to reject the shape rather than try to resolve it.
g14_base="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-g14.XXXXXX")"
g14_out="$g14_base/outside"
mkdir -p "$g14_base/repo" "$g14_out"
(
	cd "$g14_base/repo"
	git init -q
	git config user.email "t@example.com"
	git config user.name "T"
	echo x >README.md
	git add README.md
	git commit -q -m init
) >/dev/null 2>&1
ln -s "$g14_out" "$g14_base/repo/esc"

set +e
g14_err="$(cd "$g14_base/repo" && bash "$LEDGER_SCRIPT" \
	--ledger "$g14_base/repo/esc/../ledger.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g14_rc=$?
set -e
if [[ "$g14_rc" -ne 0 && "$g14_err" == *".."* && ! -e "$g14_base/ledger.json" ]]; then
	pass "G14: a '..' component in the ledger path is refused with a diagnostic naming it"
else
	fail "G14: rc=$g14_rc err='$g14_err' (a '..' component must be refused, not lexically resolved)"
fi

# A plain `..` with no symlink involved is refused too -- the rule is on the
# SHAPE of the path, not on whether this particular one happens to escape.
set +e
g14b_err="$(cd "$g14_base/repo" && bash "$LEDGER_SCRIPT" \
	--ledger "$g14_base/repo/sub/../ledger.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g14b_rc=$?
set -e
if [[ "$g14b_rc" -ne 0 && "$g14b_err" == *".."* ]]; then
	pass "G14: the '..' rejection is unconditional, not contingent on an escape"
else
	fail "G14: rc=$g14b_rc err='$g14b_err'"
fi

# Control: an ordinary filename that merely CONTAINS dots is not a `..`
# component and must still be accepted.
set +e
g14c_err="$(cd "$g14_base/repo" && bash "$LEDGER_SCRIPT" \
	--ledger "$g14_base/repo/.gauntlet/a..b.json" --init --target "t" --cap 3 --k 2 2>&1 >/dev/null)"
g14c_rc=$?
set -e
if [[ "$g14c_rc" -eq 0 && -f "$g14_base/repo/.gauntlet/a..b.json" ]]; then
	pass "G14(control): a filename containing '..' is not a '..' component and is accepted"
else
	fail "G14(control): rc=$g14c_rc err='$g14c_err'"
fi

rm -rf "$g14_base"

rm -rf "$g13_base"

# --- R11 F5: root-level arithmetic fields (cap / k / loop_counter) ---------
# validate_ledger_fields (renamed from validate_last_round_fields) gated only
# the LAST ROUND's five numbers. `cap`, `k` and `loop_counter` are top-level
# ledger fields that feed `((loop_counter >= cap))` and `((epoch_len >= k+1))`
# with no gate at all, so a malformed one either DEGRADED a terminal stop into
# a non-terminal token (fractional cap -> the `cap` comparison errors, the
# chain falls through to `continue`, exit 0) or crashed outside the documented
# 0/2/3/4/5/6 alphabet (non-numeric k -> unbound-variable exit 1). Both must
# now be exit 2 (invalid ledger), the code already reserved for this class.
#
# Each fixture is otherwise a ledger that WOULD reach the guarded comparison:
# loop_counter 3 against cap 1.5 is past any sane cap, and the k fixture's
# last round is a non-clean full pass that falls through to the epoch check.

L_frac_cap="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 3,
  "cap": 1.5,
  "k": 2,
  "rounds": [
    {
      "count": 2,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
fcap_rc=0
fcap_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_frac_cap" 2>/dev/null)" || fcap_rc=$?
if [[ "$fcap_rc" -eq 2 && -z "$fcap_out" ]]; then
	pass "R11-F5a: a fractional cap (1.5) exits 2, not a silent non-terminal continue"
else
	fail "R11-F5a: fractional cap should exit 2 with empty stdout (rc=$fcap_rc, out='$fcap_out')"
fi

L_bad_k="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 3,
  "cap": 10,
  "k": "abc",
  "rounds": [
    {
      "count": 2,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
bk_rc=0
bk_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_bad_k" 2>/dev/null)" || bk_rc=$?
if [[ "$bk_rc" -eq 2 && -z "$bk_out" ]]; then
	pass "R11-F5b: a non-numeric k exits 2, inside the documented exit-code alphabet"
else
	fail "R11-F5b: non-numeric k should exit 2 with empty stdout (rc=$bk_rc, out='$bk_out')"
fi

L_frac_lc="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1.5,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "confirm",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
flc_rc=0
flc_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_frac_lc" 2>/dev/null)" || flc_rc=$?
if [[ "$flc_rc" -eq 2 && -z "$flc_out" ]]; then
	pass "R11-F5c: a non-integral loop_counter exits 2 (validate_ledger_shape admits any number)"
else
	fail "R11-F5c: non-integral loop_counter should exit 2 with empty stdout (rc=$flc_rc, out='$flc_out')"
fi

# CONTROL: cap/k are OPTIONAL by construction — the decoder reads them as
# `(.cap // "")` and falls back to the CLI-supplied, already-validated
# --cap/--k. An absent OR EXPLICITLY NULL cap/k must stay legal, or the
# tightened root gate would break every legacy ledger written before cap/k
# were persisted.
L_null_capk="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 1,
  "cap": null,
  "k": null,
  "rounds": [
    {
      "count": 0,
      "structural_tally": 0,
      "local_tally": 0,
      "pass_type": "full",
      "quarantine_size": 0,
      "unresolved_gates": 0
    }
  ]
}
EOF
)"
nck_rc=0
nck_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_null_capk" 2>/dev/null)" || nck_rc=$?
assert_eq "$nck_out" "success" "R11-F5d/control: an explicit cap:null / k:null still falls back to the CLI values (-> success)"
assert_eq "$nck_rc" "5" "R11-F5d/control: ...and still exits 5 for a terminal token, not 2"

# --- R12 F-ledger-root: root fields are validated BEFORE the no-rounds ----
# short-circuit.
# decision_from_ledger returns `no-rounds` (exit 0) the moment
# `.rounds | length == 0`, BEFORE validate_ledger_fields runs. So the R11-F5
# root guard above — which lived only inside validate_ledger_fields — was
# unreachable on a round-less ledger: a fractional cap, a string k, or a
# negative loop_counter all reported `no-rounds` at exit 0 and the caller
# looped on against a cap that would crash on the first appended round.
# Root validation now runs at both entry points before the short-circuit.

# (a) --last-decision, round-less ledger, fractional cap -> exit 2.
L_rl_cap="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 0,
  "cap": 1.5,
  "k": 2,
  "rounds": []
}
EOF
)"
rlcap_rc=0
rlcap_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_cap" 2>/dev/null)" || rlcap_rc=$?
if [[ "$rlcap_rc" -eq 2 && -z "$rlcap_out" ]]; then
	pass "R12-root-a: a round-less ledger with a fractional cap exits 2, not no-rounds/exit 0"
else
	fail "R12-root-a: expected exit 2 with empty stdout (rc=$rlcap_rc, out='$rlcap_out')"
fi

# ...with the existing root-field diagnostic, not some new message.
rlcap_err="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_cap" 2>&1 >/dev/null || true)"
case "$rlcap_err" in
*"malformed root fields"*)
	pass "R12-root-a2: ...and emits the existing 'malformed root fields' diagnostic"
	;;
*)
	fail "R12-root-a2: expected the 'malformed root fields' diagnostic (got '$rlcap_err')"
	;;
esac

# (b) --last-decision, round-less ledger, non-numeric k -> exit 2.
L_rl_k="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 0,
  "cap": 10,
  "k": "abc",
  "rounds": []
}
EOF
)"
rlk_rc=0
rlk_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_k" 2>/dev/null)" || rlk_rc=$?
if [[ "$rlk_rc" -eq 2 && -z "$rlk_out" ]]; then
	pass "R12-root-b: a round-less ledger with a non-numeric k exits 2"
else
	fail "R12-root-b: expected exit 2 with empty stdout (rc=$rlk_rc, out='$rlk_out')"
fi

# (c) --last-decision, round-less ledger, negative loop_counter -> exit 2.
L_rl_lc="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": -1,
  "cap": 10,
  "k": 2,
  "rounds": []
}
EOF
)"
rllc_rc=0
rllc_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_lc" 2>/dev/null)" || rllc_rc=$?
if [[ "$rllc_rc" -eq 2 && -z "$rllc_out" ]]; then
	pass "R12-root-c: a round-less ledger with a negative loop_counter exits 2"
else
	fail "R12-root-c: expected exit 2 with empty stdout (rc=$rllc_rc, out='$rllc_out')"
fi

# (d) APPEND against the same malformed round-less ledger also exits 2 --
# and does so BEFORE the write, so loop_counter is untouched and the bad
# `cap` is not carried forward by the has("cap") backfill.
L_rl_app="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 0,
  "cap": 1.5,
  "k": 2,
  "rounds": []
}
EOF
)"
rlapp_rc=0
"$LEDGER_SCRIPT" --ledger "$L_rl_app" --count 0 --structural 0 --local 0 \
	--pass-type full --quarantine 0 >/dev/null 2>&1 || rlapp_rc=$?
assert_eq "$rlapp_rc" "2" "R12-root-d: append onto a round-less ledger with a fractional cap exits 2"
assert_eq "$(jq -r '.loop_counter' "$L_rl_app")" "0" "R12-root-d2: ...and the refused append left loop_counter at 0"
assert_eq "$(jq -r '.rounds | length' "$L_rl_app")" "0" "R12-root-d3: ...and appended no round"

# (e) CONTROL: a well-formed round-less ledger still prints no-rounds at
# exit 0, and an explicit cap:null / k:null is still legitimate there.
L_rl_ok="$(
	handmade_ledger <<'EOF'
{
  "loop_counter": 0,
  "cap": null,
  "k": null,
  "rounds": []
}
EOF
)"
rlok_rc=0
rlok_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_ok" 2>/dev/null)" || rlok_rc=$?
assert_eq "$rlok_out" "no-rounds" "R12-root-e/control: a round-less ledger with cap:null/k:null still prints no-rounds"
assert_eq "$rlok_rc" "0" "R12-root-e2/control: ...and still exits 0"

# (f) A present run_id is schema, not advisory metadata. An invalid value
# must fail before a sink can turn it into an unstable or unsafe section id.
L_rl_run_id="$(
	handmade_ledger <<'EOF'
{
  "run_id": "not-a-run-id",
  "loop_counter": 0,
  "cap": 10,
  "k": 2,
  "rounds": []
}
EOF
)"
rlrun_rc=0
rlrun_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_run_id" 2>/dev/null)" || rlrun_rc=$?
if [[ "$rlrun_rc" -eq 2 && -z "$rlrun_out" ]]; then
	pass "R12-root-f: a malformed run_id exits 2 before the no-rounds short-circuit"
else
	fail "R12-root-f: expected exit 2 with empty stdout (rc=$rlrun_rc, out='$rlrun_out')"
fi

L_rl_scope="$(
	handmade_ledger <<'EOF'
{
  "run_id": "aaaaaaaaaaaaaaaaaaaa",
  "review_scope": {"base_oid":"bad","head_oid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","branch":"feature/x"},
  "loop_counter": 0,
  "cap": 10,
  "k": 2,
  "rounds": []
}
EOF
)"
rlscope_rc=0
rlscope_out="$("$LEDGER_SCRIPT" --last-decision --ledger "$L_rl_scope" 2>/dev/null)" || rlscope_rc=$?
if [[ "$rlscope_rc" -eq 2 && -z "$rlscope_out" ]]; then
	pass "R12-root-g: a malformed persisted reviewed scope exits 2"
else
	fail "R12-root-g: expected exit 2 with empty stdout (rc=$rlscope_rc, out='$rlscope_out')"
fi

# --- R12/F9: the round-append filter is a jq FILE, run directly -----------
# The pending_claims/fixed_keys promotion state machine used to be an inline
# single-quoted jq program inside the append call, which forced every
# apostrophe in its prose through the shell and made the comments unreadable
# exactly where the logic decides what counts as PROVEN FIXED. It now lives
# in lib/ledger-promote.jq, loaded with `jq -f`.
#
# The tests above already cover it through the CLI. THIS section runs the
# .jq file directly, with no shell in between, so a regression in the filter
# is attributed to the filter rather than to the caller -- the seam the F9
# deferral said extraction would not create.

PROMOTE_JQ="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/ledger-promote.jq"

if [[ -f "$PROMOTE_JQ" ]]; then
	pass "R12-F9a: lib/ledger-promote.jq exists"
else
	fail "R12-F9a: lib/ledger-promote.jq is missing"
fi

# promote_direct <ledger-json> <pass_type> <unresolved> <present-json>
#                <claimed-json> <present_supplied> -> filtered ledger on stdout
promote_direct() {
	local ledger_json="$1" pass_type="$2" unresolved="$3"
	local present="$4" claimed="$5" present_supplied="$6"
	printf '%s' "$ledger_json" | jq \
		--argjson count 1 \
		--argjson structural 0 \
		--argjson local 0 \
		--arg pass_type "$pass_type" \
		--argjson quarantine 0 \
		--argjson unresolved "$unresolved" \
		--argjson cap 10 \
		--argjson k 2 \
		--slurpfile key_lists <(printf '%s\n' "$present" "$claimed") \
		--argjson keys_active true \
		--argjson present_supplied "$present_supplied" \
		-f "$PROMOTE_JQ"
}

R12_BASE='{"cap":10,"k":2,"loop_counter":1,"fixed_keys":["old:1"],"pending_claims":["a:1","b:2"],"rounds":[]}'

# (b) PROMOTE: a full pass with evidence promotes the pending claim that is
# absent from present_keys, drops the one still present, and records the new
# claim.
r12b="$(promote_direct "$R12_BASE" full 0 '["b:2"]' '["c:3"]' true)"
assert_eq "$(printf '%s' "$r12b" | jq -c '.fixed_keys')" '["a:1","old:1"]' \
	"R12-F9b: a full pass with evidence promotes the absent claim into fixed_keys"
assert_eq "$(printf '%s' "$r12b" | jq -c '.pending_claims')" '["c:3"]' \
	"R12-F9b2: ...drops the still-present claim and records this round's claim"

# (c) NO-PROMOTE on a confirm pass: pending_claims is left exactly as it was
# (plus this round's new claim), fixed_keys untouched.
r12c="$(promote_direct "$R12_BASE" confirm 0 '["z:9"]' '["q:4"]' true)"
assert_eq "$(printf '%s' "$r12c" | jq -c '.fixed_keys')" '["old:1"]' \
	"R12-F9c: a confirm pass promotes nothing"
assert_eq "$(printf '%s' "$r12c" | jq -c '.pending_claims')" '["a:1","b:2","q:4"]' \
	"R12-F9c2: ...and drops nothing either"

# (d) NO-PROMOTE on a DEGRADED full pass (unresolved > 0) -- the gate did not
# review, so absence from present_keys is not evidence.
r12d="$(promote_direct "$R12_BASE" full 2 '[]' '[]' true)"
assert_eq "$(printf '%s' "$r12d" | jq -c '.fixed_keys')" '["old:1"]' \
	"R12-F9d: a degraded full pass (unresolved > 0) promotes nothing"
assert_eq "$(printf '%s' "$r12d" | jq -c '.pending_claims')" '["a:1","b:2"]' \
	"R12-F9d2: ...and leaves pending_claims intact"

# (e) NO-PROMOTE when the round supplied no --present-keys at all: an absent
# flag is not vacuous "present_keys == []" evidence (F1/F2).
r12e="$(promote_direct "$R12_BASE" full 0 '[]' '[]' false)"
assert_eq "$(printf '%s' "$r12e" | jq -c '.fixed_keys')" '["old:1"]' \
	"R12-F9e: a full pass that omits --present-keys promotes nothing"

# (f) Step 3 runs strictly AFTER step 2: a claim made THIS round is never
# evaluated by the round that made it, and an already-fixed key is not
# re-added as pending.
r12f="$(promote_direct "$R12_BASE" full 0 '["a:1","b:2"]' '["old:1","new:9"]' true)"
assert_eq "$(printf '%s' "$r12f" | jq -c '.pending_claims')" '["new:9"]' \
	"R12-F9f: a key already in fixed_keys is not re-recorded as a pending claim"

# (g) keys_active false leaves the ledger in the pre-Phase-3 shape: no
# fixed_keys, no pending_claims, and a six-field round.
r12g="$(printf '%s' '{"cap":10,"k":2,"loop_counter":1,"rounds":[]}' | jq \
	--argjson count 1 --argjson structural 0 --argjson local 0 \
	--arg pass_type full --argjson quarantine 0 --argjson unresolved 0 \
	--argjson cap 10 --argjson k 2 \
	--slurpfile key_lists <(printf '[]\n[]\n') \
	--argjson keys_active false --argjson present_supplied false \
	-f "$PROMOTE_JQ")"
assert_eq "$(printf '%s' "$r12g" | jq -c 'has("fixed_keys") or has("pending_claims")')" "false" \
	"R12-F9g: keys_active false adds no key-tracking fields"
assert_eq "$(printf '%s' "$r12g" | jq -c '.rounds[-1] | keys_unsorted | length')" "6" \
	"R12-F9g2: ...and the round keeps the pre-Phase-3 six-field shape"

# (h) Every argument is REQUIRED -- jq errors on an undefined $variable, so a
# caller that drops one fails loudly instead of writing a different ledger.
r12h_rc=0
printf '%s' "$R12_BASE" | jq --argjson count 1 -f "$PROMOTE_JQ" >/dev/null 2>&1 || r12h_rc=$?
if [[ "$r12h_rc" -ne 0 ]]; then
	pass "R12-F9h: omitting arguments is a hard jq error, not a silently different ledger"
else
	fail "R12-F9h: the filter ran with 11 of 12 arguments missing"
fi

# (i) The mirrors carry the same filter byte-for-byte -- a drifted copy would
# change what the Codex-side ledger treats as proven-fixed with no shell diff.
if cmp -s "$PROMOTE_JQ" "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/ledger-promote.jq"; then
	pass "R12-F9i: ledger-promote.jq is byte-identical across the Claude and Codex mirrors"
else
	fail "R12-F9i: ledger-promote.jq differs between plugins/skein and plugins/skein-codex"
fi

# --- gauntlet_path_is_untracked: one trackedness predicate -------------------
# Invariant: every `.gauntlet/` writer and cleanup asks state-path-guard.sh's
# gauntlet_path_is_untracked, which classifies the PHYSICAL path, so a relative
# or symlinked-prefix spelling of a path gets the verdict of its physical twin.
# The table covers path kind x spelling x (no root | named root); the CLI cells
# below cover the convergence-ledger and findings-ledger callers.
UT_ROOT="$(mktemp -d)"
TMP_DIRS+=("$UT_ROOT")
UT_ROOT="$(cd "$UT_ROOT" && pwd -P)"
UT_REPO="$UT_ROOT/real/repo"
UT_ALIAS="$UT_ROOT/alias"
mkdir -p "$UT_REPO/sub" "$UT_REPO/trackeddir" "$UT_REPO/cleandir" "$UT_ROOT/outside" "$UT_ROOT/nogit"
ln -s "$UT_ROOT/real" "$UT_ALIAS"
ln -s "$UT_ROOT/missing" "$UT_REPO/dangle"
git init -q "$UT_REPO"
printf 't\n' >"$UT_REPO/T.txt"
printf 'u\n' >"$UT_REPO/U.txt"
printf 't\n' >"$UT_REPO/sub/tracked.json"
printf 'u\n' >"$UT_REPO/sub/untracked.json"
printf 'f\n' >"$UT_REPO/sub/file"
printf 'g\n' >"$UT_REPO/sub/gone.json"
printf 't\n' >"$UT_REPO/trackeddir/x.jsonl"
printf 'u\n' >"$UT_REPO/cleandir/x.jsonl"
printf 'i\n' >"$UT_REPO/sub/ita.json"
git -C "$UT_REPO" add -f -- T.txt sub/tracked.json sub/gone.json trackeddir/x.jsonl
git -C "$UT_REPO" add -N -- sub/ita.json
git -C "$UT_REPO" update-index --add --cacheinfo "160000,$(printf '%040d' 1),gitlink"
mkdir -p "$UT_REPO/gitlink" "$UT_REPO/nested"
git init -q "$UT_REPO/nested"
printf 't\n' >"$UT_REPO/nested/inner.json"
git -C "$UT_REPO/nested" add -- inner.json
rm -f "$UT_REPO/sub/gone.json"
ln -s "$(command -v env)" "$UT_ROOT/nogit/env"
# A case-insensitive volume (the macOS default) resolves a wrong-case
# spelling to the checkout itself; a case-sensitive one names nothing there.
if [[ -d "$UT_ROOT/REAL/REPO" ]]; then UT_CI=1; else UT_CI=0; fi
ut_ci() { if [[ "$UT_CI" == 1 ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

# ut_verdict SHELL LIB CWD PATH [ROOT] [ENV-ASSIGNMENT] — exit status of the
# predicate sourced into SHELL (bash or zsh).
ut_verdict() {
	local shell="$1" lib="$2" cwd="$3" target="$4" root="${5:-}" assign="${6:-}" rc=0
	# shellcheck disable=SC2016  # expanded by the inner shell
	(
		cd "$cwd" || exit 9
		[[ -z "$assign" ]] || export "${assign?}"
		"$shell" -c '. "$1/state-path-guard.sh"
			if [[ -n "$3" ]]; then gauntlet_path_is_untracked "$2" "$3"; else gauntlet_path_is_untracked "$2"; fi' \
			ut "$lib" "$target" "$root"
	) || rc=$?
	printf '%s' "$rc"
}

# name|cwd|path|root|env|expected (0 untracked, 1 tracked, 2 indeterminate, 3 outside root)
UT_CELLS=(
	"tracked file|/|$UT_REPO/sub/tracked.json|||1"
	"tracked file, root named|/|$UT_REPO/sub/tracked.json|$UT_REPO||1"
	"case-variant tracked file|/|$UT_REPO/sub/TRACKED.json|||1"
	"untracked file|/|$UT_REPO/sub/untracked.json|||0"
	"untracked file, root named|/|$UT_REPO/sub/untracked.json|$UT_REPO||0"
	"absent file in an existing dir|/|$UT_REPO/sub/new.json|||0"
	"absent file under absent dirs|/|$UT_REPO/new1/new2/x.json|||0"
	"absent file under absent dirs, root named|/|$UT_REPO/new1/new2/x.json|$UT_REPO||0"
	"tracked file deleted from the worktree|/|$UT_REPO/sub/gone.json|||1"
	"directory holding a tracked file|/|$UT_REPO/trackeddir|||1"
	"directory holding only untracked files|/|$UT_REPO/cleandir|||0"
	"relative tracked file|$UT_REPO|sub/tracked.json|||1"
	"relative untracked file|$UT_REPO|sub/untracked.json|||0"
	"relative untracked file with ./ components|$UT_REPO|./sub/./untracked.json|||0"
	"relative path from a subdirectory|$UT_REPO/sub|tracked.json|||1"
	"symlinked-prefix tracked file|/|$UT_ALIAS/repo/sub/tracked.json|||1"
	"symlinked-prefix untracked file|/|$UT_ALIAS/repo/sub/untracked.json|||0"
	"symlinked-prefix tracked file, physical root named|/|$UT_ALIAS/repo/sub/tracked.json|$UT_REPO||1"
	"symlinked-prefix untracked file, physical root named|/|$UT_ALIAS/repo/sub/untracked.json|$UT_REPO||0"
	"physical tracked file, symlinked-prefix root named|/|$UT_REPO/sub/tracked.json|$UT_ALIAS/repo||1"
	"repo-root tracked file|/|$UT_REPO/T.txt|||1"
	"repo-root case-variant tracked file|/|$UT_REPO/t.TXT|||1"
	"repo-root untracked file|/|$UT_REPO/U.txt|||0"
	"outside any checkout|/|$UT_ROOT/outside/x.json|||2"
	"outside the named root|/|$UT_ROOT/outside/x.json|$UT_REPO||3"
	"dot-dot component|/|$UT_REPO/sub/../sub/untracked.json|||2"
	"ancestor is a regular file|/|$UT_REPO/sub/file/x.json|||2"
	"ancestor is a dangling symlink|/|$UT_REPO/dangle/x.json|||2"
	"named root is not a top level|/|$UT_REPO/sub/untracked.json|$UT_REPO/sub||2"
	"empty path|/||||2"
	"hostile GIT_INDEX_FILE|/|$UT_REPO/sub/tracked.json||GIT_INDEX_FILE=/nonexistent|1"
	"hostile GIT_DIR|/|$UT_REPO/sub/tracked.json||GIT_DIR=/nonexistent|1"
	"hostile GIT_WORK_TREE|/|$UT_REPO/sub/tracked.json||GIT_WORK_TREE=$UT_ROOT|1"
	"git absent from PATH|/|$UT_REPO/sub/untracked.json||PATH=$UT_ROOT/nogit|2"
	"intent-to-add file|/|$UT_REPO/sub/ita.json|||1"
	"case-variant intent-to-add file|/|$UT_REPO/SUB/ITA.json|||1"
	"tracked gitlink|/|$UT_REPO/gitlink|||1"
	"path below a tracked gitlink|/|$UT_REPO/gitlink/x.json|||0"
	"inside the .git directory|/|$UT_REPO/.git/x.json|||2"
	"inside the .git directory, root named|/|$UT_REPO/.git/x.json|$UT_REPO||2"
	"nested checkout tracked file|/|$UT_REPO/nested/inner.json|||1"
	"nested checkout untracked file, outer root named|/|$UT_REPO/nested/other.json|$UT_REPO||0"
	"wrong-case checkout spelling, tracked file|/|$UT_ROOT/real/REPO/sub/tracked.json|||$(ut_ci 1 2)"
	"wrong-case checkout spelling, untracked file|/|$UT_ROOT/real/REPO/sub/untracked.json|||$(ut_ci 0 2)"
	"wrong-case path, correct-case root named|/|$UT_ROOT/real/REPO/sub/untracked.json|$UT_REPO||$(ut_ci 0 3)"
	"correct-case path, wrong-case root named|/|$UT_REPO/sub/untracked.json|$UT_ROOT/real/REPO||$(ut_ci 0 2)"
	"wrong-case cwd, relative tracked file|$(ut_ci "$UT_ROOT/REAL/REPO" "$UT_REPO")|sub/tracked.json|||1"
	"wrong-case cwd, relative absent file under absent dirs|$(ut_ci "$UT_ROOT/REAL/REPO" "$UT_REPO")|new1/x.json|||0"
)
# Every Git pathspec mode a caller can export must leave the verdict alone,
# on every path kind the table covers (GIT_LITERAL_PATHSPECS, for one, makes
# the `:(icase,literal)` prefix filename text, so tracked paths would read as
# untracked). The same holds for a config override that would redirect Git.
for ut_assign in GIT_LITERAL_PATHSPECS=1 GIT_GLOB_PATHSPECS=1 GIT_NOGLOB_PATHSPECS=1 GIT_ICASE_PATHSPECS=1 \
	GIT_CONFIG_PARAMETERS="'core.worktree'='$UT_ROOT'" GIT_CEILING_DIRECTORIES="$UT_REPO"; do
	for ut_cell in \
		"tracked file|/|$UT_REPO/sub/tracked.json||1" \
		"case-variant tracked file|/|$UT_REPO/sub/TRACKED.json||1" \
		"directory holding a tracked file|/|$UT_REPO/trackeddir||1" \
		"tracked file deleted from the worktree|/|$UT_REPO/sub/gone.json||1" \
		"intent-to-add file|/|$UT_REPO/sub/ita.json||1" \
		"tracked gitlink|/|$UT_REPO/gitlink||1" \
		"tracked file, root named|/|$UT_REPO/sub/tracked.json|$UT_REPO|1" \
		"directory holding a tracked file, root named|/|$UT_REPO/trackeddir/|$UT_REPO|1" \
		"untracked file|/|$UT_REPO/sub/untracked.json||0"; do
		IFS='|' read -r ut_name ut_cwd ut_path ut_root ut_want <<<"$ut_cell"
		UT_CELLS+=("$ut_name under $ut_assign|$ut_cwd|$ut_path|$ut_root|$ut_assign|$ut_want")
	done
done
# The SKILL.md fences and the lib scripts may run under the operator's zsh as
# well as bash, so the whole table runs under each shell present. CI hosts
# without zsh still run bash.
UT_SHELLS=("$BASH")
if command -v zsh >/dev/null 2>&1; then UT_SHELLS+=("$(command -v zsh)"); else echo "note: zsh not found; the predicate table runs under bash only" >&2; fi
for ut_lib in "$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib" "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib"; do
	ut_label="claude"
	[[ "$ut_lib" == */skein-codex/* ]] && ut_label="codex"
	for ut_shell in "${UT_SHELLS[@]}"; do
		ut_bad=0
		for ut_cell in "${UT_CELLS[@]}"; do
			IFS='|' read -r ut_name ut_cwd ut_path ut_root ut_env ut_want <<<"$ut_cell"
			ut_got="$(ut_verdict "$ut_shell" "$ut_lib" "$ut_cwd" "$ut_path" "$ut_root" "$ut_env")"
			if [[ "$ut_got" != "$ut_want" ]]; then
				ut_bad=$((ut_bad + 1))
				echo "  $ut_label $ut_shell untracked predicate: $ut_name expected $ut_want got $ut_got" >&2
			fi
		done
		assert_eq "$ut_bad" "0" "R2-UT-$ut_label: under ${ut_shell##*/}, gauntlet_path_is_untracked gives every path kind, spelling, root mode and Git environment its physical verdict (${#UT_CELLS[@]} cells)"
	done
done

# One copy: no lib script and no Claude SKILL.md fence carries its own query.
ut_copies="$(grep -l 'ls-files -- ":(icase,literal)' \
	"$ROOT_DIR"/plugins/skein/skills/review-gauntlet/lib/*.sh \
	"$ROOT_DIR"/plugins/skein-codex/skills/review-gauntlet/lib/*.sh \
	"$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md" \
	"$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md" 2>/dev/null | sed "s#^$ROOT_DIR/##" | sort | tr '\n' ' ')"
assert_eq "$ut_copies" "plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh " \
	"R2-UT-one-copy: the scrubbed-Git trackedness query lives only in state-path-guard.sh"

# --- gauntlet_state_path_writable: one safe-to-write predicate --------------
# Invariant: a gauntlet state write is allowed iff gauntlet_assert_no_symlink
# passes, an existing path has the expected type (a file with one hard link,
# since a redirection truncates every name of the inode), and the path is untracked
# (or outside a named root). The table crosses guard verdict x type x
# trackedness x root mode, under bash and zsh, for both mirrors.
UT_W="$UT_ROOT/w"
mkdir -p "$UT_W"
git init -q "$UT_W"
mkdir -p "$UT_W/.gauntlet/run" "$UT_W/.gauntlet/trackeddir" "$UT_W/real"
printf 't\n' >"$UT_W/.gauntlet/tracked.json"
printf 'u\n' >"$UT_W/.gauntlet/untracked.json"
printf 't\n' >"$UT_W/.gauntlet/trackeddir/x.json"
printf 't\n' >"$UT_W/.gauntlet/tracked-linked.json"
git -C "$UT_W" add -f -- .gauntlet/tracked.json .gauntlet/trackeddir/x.json .gauntlet/tracked-linked.json
ln -s "$UT_W/.gauntlet/untracked.json" "$UT_W/.gauntlet/leaf-link.json"
ln -s "$UT_W/real" "$UT_W/.gauntlet/dir-link"
ln "$UT_W/.gauntlet/tracked-linked.json" "$UT_W/.gauntlet/hardlink.json"
printf 'u\n' >"$UT_W/.gauntlet/untracked-twice.json"
ln "$UT_W/.gauntlet/untracked-twice.json" "$UT_W/.gauntlet/untracked-twice-b.json"
mkfifo "$UT_W/.gauntlet/fifo.json"
# name|path|kind|root|expected (0 writable, 1 guard refusal, 2 type, 3 tracked, 4 indeterminate)
UT_W_CELLS=(
	"absent file|$UT_W/.gauntlet/new.json|file||0"
	"untracked regular file|$UT_W/.gauntlet/untracked.json|file||0"
	"tracked file|$UT_W/.gauntlet/tracked.json|file||3"
	"case-variant tracked file|$UT_W/.gauntlet/TRACKED.json|file||3"
	"directory where a file is expected|$UT_W/.gauntlet/run|file||2"
	"untracked directory|$UT_W/.gauntlet/run|directory||0"
	"absent directory|$UT_W/.gauntlet/newdir|directory||0"
	"file where a directory is expected|$UT_W/.gauntlet/untracked.json|directory||2"
	"directory holding a tracked file|$UT_W/.gauntlet/trackeddir|directory||3"
	"unknown type word|$UT_W/.gauntlet/new.json|fifo||2"
	"untracked hard link to a tracked file|$UT_W/.gauntlet/hardlink.json|file||2"
	"untracked hard link to a tracked file, root named|$UT_W/.gauntlet/hardlink.json|file|$UT_W|2"
	"untracked file with a second link|$UT_W/.gauntlet/untracked-twice.json|file||2"
	"fifo where a file is expected|$UT_W/.gauntlet/fifo.json|file||2"
	"symlinked leaf|$UT_W/.gauntlet/leaf-link.json|file||1"
	"symlinked parent|$UT_W/.gauntlet/dir-link/x.json|file||1"
	"dot-dot component|$UT_W/.gauntlet/run/../new.json|file||1"
	"outside any checkout|$UT_ROOT/outside/w.json|file||4"
	"untracked file, root named|$UT_W/.gauntlet/untracked.json|file|$UT_W|0"
	"tracked file, root named|$UT_W/.gauntlet/tracked.json|file|$UT_W|3"
	"outside the named root|$UT_ROOT/outside/w.json|file|$UT_W|0"
	"named root is not a top level|$UT_W/.gauntlet/new.json|file|$UT_W/.gauntlet|4"
)
for ut_lib in "$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib" "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib"; do
	ut_label="claude"
	[[ "$ut_lib" == */skein-codex/* ]] && ut_label="codex"
	for ut_shell in "${UT_SHELLS[@]}"; do
		ut_bad=0
		for ut_cell in "${UT_W_CELLS[@]}"; do
			IFS='|' read -r ut_name ut_path ut_kind ut_root ut_want <<<"$ut_cell"
			ut_got=0
			# shellcheck disable=SC2016  # expanded by the inner shell
			"$ut_shell" -c '. "$1/state-path-guard.sh"
				gauntlet_state_path_writable "$2" probe "$3" "$4"' ut "$ut_lib" "$ut_path" "$ut_kind" "$ut_root" 2>/dev/null || ut_got=$?
			if [[ "$ut_got" != "$ut_want" ]]; then
				ut_bad=$((ut_bad + 1))
				echo "  $ut_label $ut_shell writable predicate: $ut_name expected $ut_want got $ut_got" >&2
			fi
		done
		assert_eq "$ut_bad" "0" "R3-W-$ut_label: under ${ut_shell##*/}, gauntlet_state_path_writable composes guard, type and trackedness (${#UT_W_CELLS[@]} cells)"
	done
done

# One composition: outside state-path-guard.sh only convergence-ledger.sh
# calls the trackedness query directly, to classify existing entries it is
# about to delete; every write site goes through gauntlet_state_path_writable.
ut_direct="$(grep -l 'gauntlet_path_is_untracked "' \
	"$ROOT_DIR"/plugins/skein/skills/review-gauntlet/lib/*.sh \
	"$ROOT_DIR"/plugins/skein-codex/skills/review-gauntlet/lib/*.sh \
	"$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md" \
	"$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md" 2>/dev/null |
	grep -v '/state-path-guard\.sh$' | sed "s#^$ROOT_DIR/##" | sort | tr '\n' ' ')"
assert_eq "$ut_direct" "plugins/skein-codex/skills/review-gauntlet/lib/convergence-ledger.sh plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh " \
	"R3-W-one-composition: no write site assembles the safe-to-write predicate itself"

# Every documented write of state read back after its round names the
# predicate in the same prose paragraph or fenced block. The grep above only
# sees a site that calls the trackedness query directly; a site that skips
# trackedness altogether (an oids.json write without it, say) passes it.
ut_skill_unit() {
	awk -v anchor="$2" '
		function flush() {
			if (hit) printf "%s", unit
			unit = ""
			hit = 0
		}
		/^[[:space:]]*```/ {
			if (!fenced) {
				flush()
				fenced = 1
				unit = $0 "\n"
				next
			}
			unit = unit $0 "\n"
			fenced = 0
			flush()
			next
		}
		fenced {
			unit = unit $0 "\n"
			if (index($0, anchor)) hit = 1
			next
		}
		/^[[:space:]]*$/ {
			flush()
			next
		}
		{
			unit = unit $0 "\n"
			if (index($0, anchor)) hit = 1
		}
		END { flush() }
	' "$1"
}
# shellcheck disable=SC2016  # literal SKILL.md text
UT_WRITE_ANCHORS=(
	'**Round OIDs.**'
	'gauntlet_state_path_writable "$gate_out_dir/fixer-report.json" fixer-report'
	'quarantine.tmp.tool-out.json'
	'Persist each such open finding'
	'present-findings.tmp.tool-out.json'
	'gauntlet_guarded_atomic_generate "$seam_tripwire_file" "$run_dir/.seam-tripwire.tmp" seam-tripwire replace'
	'> "$present_keys_file"'
	'> "$claimed_findings_file"'
	'> "$claimed_keys_file"'
	'`--prepare-round` also copies `open-guardrail8.jsonl`'
)
for ut_skill in "$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md" "$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md"; do
	ut_label="claude"
	[[ "$ut_skill" == */skein-codex/* ]] && ut_label="codex"
	ut_missing=""
	for ut_anchor in "${UT_WRITE_ANCHORS[@]}"; do
		ut_unit="$(ut_skill_unit "$ut_skill" "$ut_anchor")"
		if [[ -z "$ut_unit" ]]; then
			ut_missing+=" [no write step: $ut_anchor]"
		elif [[ "$ut_unit" != *gauntlet_state_path_writable* ]]; then
			ut_missing+=" [no predicate: $ut_anchor]"
		fi
	done
	assert_eq "$ut_missing" "" \
		"R4-W-every-write-$ut_label: each documented state write step names gauntlet_state_path_writable (${#UT_WRITE_ANCHORS[@]} steps)"
done

# ut_cli_repo — a fresh physical checkout under UT_ROOT.
ut_cli_repo() {
	local d
	d="$(mktemp -d "$UT_ROOT/cli.XXXXXX")"
	git init -q "$d"
	mkdir -p "$d/.gauntlet"
	printf '%s\n' "$d"
}

for ut_script in "$LEDGER_SCRIPT" "$CODEX_LEDGER_SCRIPT"; do
	ut_label="claude"
	[[ "$ut_script" == */skein-codex/* ]] && ut_label="codex"
	ut_findings="${ut_script%/*}/findings-ledger.sh"

	# A relative --ledger spelling clears the untracked siblings and keeps a tracked one.
	ut_repo="$(ut_cli_repo)"
	printf 'old\n' >"$ut_repo/.gauntlet/ledger-rel.findings.json"
	printf 'old\n' >"$ut_repo/.gauntlet/ledger-rel.report.html"
	printf '{"target":"old"}\n' >"$ut_repo/.gauntlet/ledger-rel.json"
	(cd "$ut_repo" && "$ut_script" --init --force --ledger .gauntlet/ledger-rel.json --target fresh) >"$TMP_SINK" 2>&1 || true
	if [[ ! -e "$ut_repo/.gauntlet/ledger-rel.findings.json" && ! -e "$ut_repo/.gauntlet/ledger-rel.report.html" ]]; then
		pass "R2-UT-$ut_label: a relative --ledger fresh run removes the untracked findings and report siblings"
	else
		fail "R2-UT-$ut_label: a relative --ledger fresh run left a stale untracked sibling in place"
	fi
	printf 'tracked\n' >"$ut_repo/.gauntlet/ledger-rel.findings.json"
	git -C "$ut_repo" add -f -- .gauntlet/ledger-rel.findings.json
	(cd "$ut_repo" && "$ut_script" --init --force --ledger .gauntlet/ledger-rel.json --target fresh) >"$TMP_SINK" 2>&1 || true
	assert_eq "$(cat "$ut_repo/.gauntlet/ledger-rel.findings.json")" "tracked" \
		"R2-UT-$ut_label: a relative --ledger fresh run keeps a tracked findings sibling"

	# Round directories need the same proof: tracked content survives --init
	# --force and stops --prepare-round; untracked content is still cleared.
	for ut_mode in init prepare; do
		ut_repo="$(ut_cli_repo)"
		ut_ledger="$ut_repo/.gauntlet/ledger-rd.json"
		(cd "$ut_repo" && "$ut_script" --init --ledger "$ut_ledger" --target "branch:rd") >/dev/null 2>&1
		mkdir -p "$ut_repo/.gauntlet/ledger-rd/round-1"
		printf 'tracked\n' >"$ut_repo/.gauntlet/ledger-rd/round-1/present-findings.jsonl"
		printf '{}\n' >"$ut_repo/.gauntlet/ledger-rd/round-1/reconciled.json"
		git -C "$ut_repo" add -f -- .gauntlet/ledger-rd/round-1/present-findings.jsonl
		ut_rc=0
		if [[ "$ut_mode" == init ]]; then
			(cd "$ut_repo" && "$ut_script" --init --force --ledger "$ut_ledger" --target "branch:rd") >"$TMP_SINK" 2>&1 || ut_rc=$?
		else
			(cd "$ut_repo" && "$ut_script" --ledger "$ut_ledger" --target "branch:rd" --prepare-round 1) >"$TMP_SINK" 2>&1 || ut_rc=$?
		fi
		if [[ "$(cat "$ut_repo/.gauntlet/ledger-rd/round-1/present-findings.jsonl" 2>/dev/null)" == tracked && -f "$ut_repo/.gauntlet/ledger-rd/round-1/reconciled.json" ]]; then
			pass "R2-UT-$ut_label: --$ut_mode keeps a round directory holding a tracked file"
		else
			fail "R2-UT-$ut_label: --$ut_mode deleted a round directory holding a tracked file"
		fi
		if [[ "$ut_mode" == init ]]; then
			assert_eq "$ut_rc" "0" "R2-UT-$ut_label: --init --force still succeeds and warns about the kept round directory"
		else
			assert_eq "$ut_rc" "1" "R2-UT-$ut_label: --prepare-round refuses a round directory holding a tracked file"
		fi
		git -C "$ut_repo" rm -q --cached -- .gauntlet/ledger-rd/round-1/present-findings.jsonl
		ut_rc=0
		if [[ "$ut_mode" == init ]]; then
			(cd "$ut_repo" && "$ut_script" --init --force --ledger "$ut_ledger" --target "branch:rd") >"$TMP_SINK" 2>&1 || ut_rc=$?
		else
			(cd "$ut_repo" && "$ut_script" --ledger "$ut_ledger" --target "branch:rd" --prepare-round 1) >"$TMP_SINK" 2>&1 || ut_rc=$?
		fi
		if [[ "$ut_rc" -eq 0 && ! -e "$ut_repo/.gauntlet/ledger-rd/round-1/present-findings.jsonl" ]]; then
			pass "R2-UT-$ut_label: --$ut_mode clears an untracked round directory"
		else
			fail "R2-UT-$ut_label: --$ut_mode did not clear an untracked round directory (rc=$ut_rc)"
		fi
	done

	# An index entry below round-N whose file is missing: every later write
	# into the round would recreate a tracked file, so --prepare-round refuses
	# whether the round directory is absent or empty.
	for ut_dir_state in absent empty; do
		ut_repo="$(ut_cli_repo)"
		ut_ledger="$ut_repo/.gauntlet/ledger-ix.json"
		(cd "$ut_repo" && "$ut_script" --init --ledger "$ut_ledger" --target "branch:ix") >/dev/null 2>&1
		mkdir -p "$ut_repo/.gauntlet/ledger-ix/round-1"
		printf '{"start_oid":"x"}\n' >"$ut_repo/.gauntlet/ledger-ix/round-1/oids.json"
		git -C "$ut_repo" add -f -- .gauntlet/ledger-ix/round-1/oids.json
		rm -f "$ut_repo/.gauntlet/ledger-ix/round-1/oids.json"
		[[ "$ut_dir_state" == empty ]] || rmdir "$ut_repo/.gauntlet/ledger-ix/round-1"
		ut_rc=0
		(cd "$ut_repo" && "$ut_script" --prepare-round 1 --ledger "$ut_ledger") >"$TMP_SINK" 2>&1 || ut_rc=$?
		assert_eq "$ut_rc" "1" "R4-UT-$ut_label: --prepare-round refuses an $ut_dir_state round directory with an index entry whose file is missing"
		if [[ -z "$(find "$ut_repo/.gauntlet/ledger-ix" -path '*/round-1/*' -print 2>/dev/null)" ]]; then
			pass "R4-UT-$ut_label: the refused $ut_dir_state round directory gains no file"
		else
			fail "R4-UT-$ut_label: the refused $ut_dir_state round directory gained a file"
		fi
	done

	# findings-ledger.sh: a relative and a symlinked-prefix ledger spelling
	# write the untracked output; a tracked output is refused under both.
	ut_repo="$(ut_cli_repo)"
	(cd "$ut_repo" && "$ut_script" --init --ledger "$ut_repo/.gauntlet/ledger.json" --target "branch:fl") >/dev/null 2>&1
	mkdir -p "$ut_repo/.gauntlet/ledger"
	ln -s "$ut_repo" "$UT_ROOT/alias-${ut_repo##*/}"
	for ut_spelling in relative alias; do
		if [[ "$ut_spelling" == relative ]]; then ut_arg=.gauntlet/ledger.json; else ut_arg="$UT_ROOT/alias-${ut_repo##*/}/.gauntlet/ledger.json"; fi
		rm -f "$ut_repo/.gauntlet/ledger.findings.json"
		ut_rc=0
		(cd "$ut_repo" && "$ut_findings" --ledger "$ut_arg") >"$TMP_SINK" 2>&1 || ut_rc=$?
		if [[ "$ut_rc" -eq 0 && -f "$ut_repo/.gauntlet/ledger.findings.json" ]]; then
			pass "R2-UT-$ut_label: findings-ledger writes an untracked output through a $ut_spelling ledger path"
		else
			fail "R2-UT-$ut_label: findings-ledger refused an untracked output through a $ut_spelling ledger path (rc=$ut_rc)"
		fi
		printf '{"tracked":true}\n' >"$ut_repo/.gauntlet/ledger.findings.json"
		git -C "$ut_repo" add -f -- .gauntlet/ledger.findings.json
		ut_rc=0
		(cd "$ut_repo" && "$ut_findings" --ledger "$ut_arg") >"$TMP_SINK" 2>&1 || ut_rc=$?
		if [[ "$ut_rc" -ne 0 && "$(cat "$ut_repo/.gauntlet/ledger.findings.json")" == '{"tracked":true}' ]]; then
			pass "R2-UT-$ut_label: findings-ledger refuses a tracked output through a $ut_spelling ledger path"
		else
			fail "R2-UT-$ut_label: findings-ledger replaced a tracked output through a $ut_spelling ledger path"
		fi
		git -C "$ut_repo" rm -q --cached -- .gauntlet/ledger.findings.json
	done
done

# Root-cause round files are runtime-owned, so a round dir holding them is
# cleared by --init and reused by --prepare-round instead of being refused.
run_root_cause_files_probe() {
	local script="$1" mode="$2" repo ledger stem
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	git init -q "$repo"
	repo="$(cd "$repo" && pwd -P)"
	ledger="$repo/.gauntlet/ledger-root-causes.json"
	stem="${ledger%.json}"
	if [[ "$mode" == prepare ]]; then
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1 || return 1
	fi
	mkdir -p "$stem/round-1"
	printf '{}\n' >"$stem/round-1/root-causes.jsonl"
	printf 'stale temp\n' >"$stem/round-1/.root-causes.tmp"
	if [[ "$mode" == prepare ]]; then
		(cd "$repo" && "$script" --prepare-round 1 --ledger "$ledger") >"$TMP_SINK" 2>&1 || return 1
		[[ -d "$stem/round-1" && ! -e "$stem/round-1/root-causes.jsonl" && ! -e "$stem/round-1/.root-causes.tmp" ]]
	else
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1 || return 1
		[[ -f "$ledger" && ! -e "$stem" ]]
	fi
}

for rc_mirror in "Claude:$LEDGER_SCRIPT" "Codex:$CODEX_LEDGER_SCRIPT"; do
	for rc_mode in init prepare; do
		if run_root_cause_files_probe "${rc_mirror#*:}" "$rc_mode"; then
			pass "${rc_mirror%%:*} --$rc_mode accepts a round dir holding root-causes.jsonl and .root-causes.tmp"
		else
			fail "${rc_mirror%%:*} --$rc_mode refused or kept root-cause round files: $(cat "$TMP_SINK")"
		fi
	done
done

probe_publisher_temp_cleanup() {
	local script="$1" mode="$2" name="$3" expected="${4:-owned}" repo ledger round rc=0
	repo="$(mktemp -d)"
	TMP_DIRS+=("$repo")
	repo="$(cd "$repo" && pwd -P)"
	git init -q "$repo"
	ledger="$repo/.gauntlet/ledger-publisher.json"
	round="${ledger%.json}/round-1"
	if [[ "$mode" == prepare ]]; then
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1 || return 1
	fi
	mkdir -p "$round"
	printf 'partial report\n' >"$round/$name"
	if [[ "$mode" == prepare ]]; then
		(cd "$repo" && "$script" --prepare-round 1 --ledger "$ledger") >"$TMP_SINK" 2>&1 || rc=$?
	else
		(cd "$repo" && "$script" --init --ledger "$ledger" --target fresh) >"$TMP_SINK" 2>&1 || rc=$?
	fi
	[[ "$name" != *.extra ]] || expected=unknown
	case "$expected:$mode" in
	unknown:prepare) [[ "$rc" == 1 && -f "$round/$name" && "$(cat "$round/$name")" == "partial report" ]] ;;
	unknown:init) [[ "$rc" == 0 && -f "$round/$name" && "$(cat "$round/$name")" == "partial report" ]] ;;
	*) [[ "$rc" == 0 && ! -e "$round/$name" ]] ;;
	esac
}

r6_ledger_mutant="$(mktemp -d)"
TMP_DIRS+=("$r6_ledger_mutant")
cp "$CODEX_LEDGER_LIB/"{gauntlet-common,state-path-guard}.sh "$r6_ledger_mutant/"
r6_mutant_script="$r6_ledger_mutant/convergence-ledger.sh"
for r6_mode in init prepare; do
	for r6_cell in owned unknown; do
		case "$r6_cell" in
		owned)
			r6_name=.gauntlet-write.241.331.145
			r6_mutation='s/|\\.gauntlet-write\\.\[0-9\]+\\.\[0-9\]+\\.\[0-9\]+//; /^[[:space:]]*\.gauntlet-write\.\*)$/a\
				return 1
			'
			;;
		unknown)
			r6_name=.gauntlet-write.241.331.145.extra
			r6_mutation='/triage-report-\[0-9a-f\]/s/|\\.gauntlet-write.*/|\\.gauntlet-write.*)$ ]] || return 1 ;; /; /^[[:space:]]*\.gauntlet-write\.\*)$/a\
				continue
			'
			;;
		esac
		if probe_publisher_temp_cleanup "$CODEX_LEDGER_SCRIPT" "$r6_mode" "$r6_name"; then
			pass "Codex $r6_mode handles $r6_cell publisher temp names"
		else
			fail "Codex $r6_mode mishandles $r6_cell publisher temp names: $(cat "$TMP_SINK")"
		fi
		sed "$r6_mutation" "$CODEX_LEDGER_SCRIPT" >"$r6_mutant_script"
		chmod +x "$r6_mutant_script"
		if cmp -s "$CODEX_LEDGER_SCRIPT" "$r6_mutant_script" || ! bash -n "$r6_mutant_script" ||
			probe_publisher_temp_cleanup "$r6_mutant_script" "$r6_mode" "$r6_name"; then
			fail "Codex $r6_mode $r6_cell publisher temp mutation survived"
		else
			pass "Codex $r6_mode catches the $r6_cell publisher temp mutation"
		fi
	done
done

claude_r6_ledger_mutant="$(mktemp -d)"
TMP_DIRS+=("$claude_r6_ledger_mutant")
cp "${LEDGER_SCRIPT%/*}/"{gauntlet-common,state-path-guard}.sh "$claude_r6_ledger_mutant/"
claude_r6_mutant_script="$claude_r6_ledger_mutant/convergence-ledger.sh"
for r6_mode in init prepare; do
	for r6_cell in owned unknown; do
		case "$r6_cell" in
		owned)
			r6_name=.gauntlet-write.241.331.145
			r6_mutation='s/|\\.gauntlet-write\\.\[0-9\]+\\.\[0-9\]+\\.\[0-9\]+//; /^[[:space:]]*\.gauntlet-write\.\*)$/a\
				return 1
			'
			;;
		unknown)
			r6_name=.gauntlet-write.241.331.145.extra
			r6_mutation='/triage-report-\[0-9a-f\]/s/|\\.gauntlet-write.*/|\\.gauntlet-write.*)$ ]] || return 1 ;; /; /^[[:space:]]*\.gauntlet-write\.\*)$/a\
				continue
			'
			;;
		esac
		if probe_publisher_temp_cleanup "$LEDGER_SCRIPT" "$r6_mode" "$r6_name"; then
			pass "Claude $r6_mode handles $r6_cell publisher temp names"
		else
			fail "Claude $r6_mode mishandles $r6_cell publisher temp names: $(cat "$TMP_SINK")"
		fi
		sed "$r6_mutation" "$LEDGER_SCRIPT" >"$claude_r6_mutant_script"
		chmod +x "$claude_r6_mutant_script"
		if cmp -s "$LEDGER_SCRIPT" "$claude_r6_mutant_script" || ! bash -n "$claude_r6_mutant_script" ||
			probe_publisher_temp_cleanup "$claude_r6_mutant_script" "$r6_mode" "$r6_name"; then
			fail "Claude $r6_mode $r6_cell publisher temp mutation survived"
		else
			pass "Claude $r6_mode catches the $r6_cell publisher temp mutation"
		fi
	done
done

r7_pid_mutant="$(mktemp -d)"
TMP_DIRS+=("$r7_pid_mutant")
cp "$CODEX_LEDGER_LIB/"{gauntlet-common,state-path-guard}.sh "$r7_pid_mutant/"
sed 's/BASH_REMATCH\[1\] <= 4194304/BASH_REMATCH[1] <= 2147483647/' \
	"$CODEX_LEDGER_SCRIPT" >"$r7_pid_mutant/convergence-ledger.sh"
chmod +x "$r7_pid_mutant/convergence-ledger.sh"
for r7_mode in init prepare; do
	for r7_name in .gauntlet-write.000.999999.999999 .gauntlet-write.0241.0.1 \
		.gauntlet-write.4194305.0.1 .gauntlet-write.2147483647.0.1 .gauntlet-write.2147483648.0.1 \
		.gauntlet-write.241.00.1 .gauntlet-write.241.0.32768; do
		if probe_publisher_temp_cleanup "$CODEX_LEDGER_SCRIPT" "$r7_mode" "$r7_name" unknown; then
			pass "Round 7 Codex $r7_mode preserves $r7_name"
		else
			fail "Round 7 Codex $r7_mode removed or mishandled $r7_name"
		fi
		case "$r7_name" in
		.gauntlet-write.4194305.* | .gauntlet-write.2147483647.*)
			if probe_publisher_temp_cleanup "$r7_pid_mutant/convergence-ledger.sh" "$r7_mode" "$r7_name" unknown; then
				fail "Round 7 Codex $r7_mode accepted the old PID limit for $r7_name"
			else
				pass "Round 7 Codex $r7_mode catches the old PID limit for $r7_name"
			fi
			;;
		esac
	done
	if probe_publisher_temp_cleanup "$CODEX_LEDGER_SCRIPT" "$r7_mode" .gauntlet-write.4194304.0.32767; then
		pass "Round 7 Codex $r7_mode clears publisher names at the PID and RANDOM limits"
	else
		fail "Round 7 Codex $r7_mode left a valid publisher temp"
	fi
done

probe_large_key_append() (
	local script="$1" repo ledger limit count
	repo="$(mktemp -d)"
	trap 'rm -rf -- "$repo"' EXIT
	cd "$repo" || return 1
	repo="$(pwd -P)"
	git init -q
	ledger="$repo/.gauntlet/ledger-large-keys.json"
	limit="$(getconf ARG_MAX)"
	count=$((limit / 40 + 1))
	jq -nr --argjson count "$count" 'range($count) | tostring | ("0000000000000000000000000000000000000000" + .)[-40:]' >keys ||
		return 1
	"$script" --ledger "$ledger" --target fresh --count 1 --structural 0 --local 1 --pass-type full --quarantine 0 \
		--present-keys keys --claimed-keys keys >/dev/null 2>"$TMP_SINK" || return 1
	jq -e --argjson count "$count" '.rounds[0] | (.present_keys | length) == $count and .claimed_keys == .present_keys' "$ledger" >/dev/null
)

if probe_large_key_append "$CODEX_LEDGER_SCRIPT"; then
	pass "Round 7 Codex append carries both large key lists"
else
	fail "Round 7 Codex append loses large key lists: $(cat "$TMP_SINK")"
fi

r7_claude_pid_mutant="$(mktemp -d)"
TMP_DIRS+=("$r7_claude_pid_mutant")
cp "${LEDGER_SCRIPT%/*}/"{gauntlet-common,state-path-guard}.sh "$r7_claude_pid_mutant/"
sed 's/BASH_REMATCH\[1\] <= 4194304/BASH_REMATCH[1] <= 2147483647/' \
	"$LEDGER_SCRIPT" >"$r7_claude_pid_mutant/convergence-ledger.sh"
chmod +x "$r7_claude_pid_mutant/convergence-ledger.sh"
if cmp -s "$LEDGER_SCRIPT" "$r7_claude_pid_mutant/convergence-ledger.sh"; then
	fail "Round 7 Claude PID-limit mutation did not apply"
fi
for r7_mode in init prepare; do
	for r7_name in .gauntlet-write.000.999999.999999 .gauntlet-write.0241.0.1 \
		.gauntlet-write.4194305.0.1 .gauntlet-write.2147483647.0.1 .gauntlet-write.2147483648.0.1 \
		.gauntlet-write.241.00.1 .gauntlet-write.241.0.32768; do
		if probe_publisher_temp_cleanup "$LEDGER_SCRIPT" "$r7_mode" "$r7_name" unknown; then
			pass "Round 7 Claude $r7_mode preserves $r7_name"
		else
			fail "Round 7 Claude $r7_mode removed or mishandled $r7_name"
		fi
		case "$r7_name" in
		.gauntlet-write.4194305.* | .gauntlet-write.2147483647.*)
			if probe_publisher_temp_cleanup "$r7_claude_pid_mutant/convergence-ledger.sh" "$r7_mode" "$r7_name" unknown; then
				fail "Round 7 Claude $r7_mode accepted the old PID limit for $r7_name"
			else
				pass "Round 7 Claude $r7_mode catches the old PID limit for $r7_name"
			fi
			;;
		esac
	done
	if probe_publisher_temp_cleanup "$LEDGER_SCRIPT" "$r7_mode" .gauntlet-write.4194304.0.32767; then
		pass "Round 7 Claude $r7_mode clears publisher names at the PID and RANDOM limits"
	else
		fail "Round 7 Claude $r7_mode left a valid publisher temp"
	fi
done

if probe_large_key_append "$LEDGER_SCRIPT"; then
	pass "Round 7 Claude append carries both large key lists"
else
	fail "Round 7 Claude append loses large key lists: $(cat "$TMP_SINK")"
fi

# --- epoch_floor and --mark-epoch (root-cause stop rule, Phase 3) -----------
# A post-triage fix lands outside any round, so only epoch_floor can keep the
# rounds before it from counting toward a stall.
EF_REPO="$(mktemp -d)"
TMP_DIRS+=("$EF_REPO")
git init -q "$EF_REPO"
EF_REPO="$(cd "$EF_REPO" && pwd -P)"

# ef_run SCRIPT ARGS... — sets EF_OUT and EF_RC, run inside the checkout.
ef_run() {
	local script="$1"
	shift
	EF_RC=0
	EF_OUT="$(cd "$EF_REPO" && "$script" "$@" 2>"$TMP_SINK")" || EF_RC=$?
}
ef_round() {
	ef_run "$1" --ledger "$2" --target t --count "$3" --structural "$4" --local 1 --pass-type full --quarantine 0
}
# ef_stalled SCRIPT LEDGER — two rounds at count 3: one more would be non-converge.
ef_stalled() {
	ef_run "$1" --init --force --ledger "$2" --target t
	ef_round "$1" "$2" 3 0
	ef_round "$1" "$2" 3 0
}

for ef_mirror in "Claude:$LEDGER_SCRIPT" "Codex:$CODEX_LEDGER_SCRIPT"; do
	ef_name="${ef_mirror%%:*}"
	ef_script="${ef_mirror#*:}"
	ef_ledger="$EF_REPO/.gauntlet/ledger-epoch-$ef_name.json"

	ef_stalled "$ef_script" "$ef_ledger"
	ef_round "$ef_script" "$ef_ledger" 3 0
	assert_eq "$EF_OUT" "non-converge" "$ef_name: a ledger without epoch_floor decides as before"
	assert_eq "$(jq 'has("epoch_floor")' "$ef_ledger")" "false" "$ef_name: an append never writes epoch_floor"

	ef_stalled "$ef_script" "$ef_ledger"
	ef_run "$ef_script" --mark-epoch --ledger "$ef_ledger"
	assert_eq "$EF_RC:$(jq -c '[.epoch_floor, .schema_version, (.rounds | length)]' "$ef_ledger")" "0:[3,2,2]" \
		"$ef_name: --mark-epoch sets epoch_floor to the next round and nothing else"
	ef_before="$(shasum <"$ef_ledger")"
	ef_run "$ef_script" --mark-epoch --ledger "$ef_ledger"
	assert_eq "$EF_RC:$(shasum <"$ef_ledger")" "0:$ef_before" "$ef_name: a repeated --mark-epoch is byte-identical"
	ef_run "$ef_script" --last-decision --ledger "$ef_ledger"
	assert_eq "$EF_RC:$EF_OUT" "0:confirm" "$ef_name: marking the epoch forces no restart"
	ef_round "$ef_script" "$ef_ledger" 3 0
	assert_eq "$EF_OUT" "confirm" "$ef_name: the new epoch resets the stall streak"
	ef_round "$ef_script" "$ef_ledger" 3 0
	ef_round "$ef_script" "$ef_ledger" 3 0
	assert_eq "$EF_OUT" "non-converge" "$ef_name: the new epoch can still stall on its own rounds"

	# the later of epoch_floor and the last structural round + 1 wins
	ef_stalled "$ef_script" "$ef_ledger"
	ef_run "$ef_script" --mark-epoch --ledger "$ef_ledger"
	ef_round "$ef_script" "$ef_ledger" 1 0
	ef_round "$ef_script" "$ef_ledger" 5 1
	ef_round "$ef_script" "$ef_ledger" 4 0
	ef_round "$ef_script" "$ef_ledger" 4 0
	assert_eq "$EF_OUT" "confirm" "$ef_name: a structural round after epoch_floor starts the epoch after itself"

	ef_stalled "$ef_script" "$ef_ledger"
	cp "$ef_ledger" "$ef_ledger.good"
	for ef_bad in '"2"' '1.0' '1e1' '-1' '0' '1234567890123456' '4'; do
		ef_json="$(jq -c . "$ef_ledger.good")"
		printf '{"epoch_floor":%s,%s\n' "$ef_bad" "${ef_json#\{}" >"$ef_ledger"
		ef_before="$(shasum <"$ef_ledger")"
		ef_run "$ef_script" --last-decision --ledger "$ef_ledger"
		ef_last="$EF_RC:$EF_OUT"
		ef_round "$ef_script" "$ef_ledger" 3 0
		assert_eq "$ef_last|$EF_RC:$(shasum <"$ef_ledger")" "2:|2:$ef_before" \
			"$ef_name: epoch_floor $ef_bad is rejected by --last-decision and --append"
	done
	jq '.epoch_floor = (.rounds | length) + 1' "$ef_ledger.good" >"$ef_ledger"
	ef_run "$ef_script" --last-decision --ledger "$ef_ledger"
	assert_eq "$EF_RC" "0" "$ef_name: epoch_floor equal to the round count + 1 is accepted"

	# --- stop files and the triage report are runtime-owned ------------------
	for ef_mode in init prepare; do
		ef_stem="${ef_ledger%.json}"
		ef_run "$ef_script" --init --force --ledger "$ef_ledger" --target t
		mkdir -p "$ef_stem/round-1"
		printf '{}\n' >"$ef_stem/root-cause-stop.json"
		printf 'stale\n' >"$ef_stem/.root-cause-stop.tmp"
		printf '{}\n' >"$ef_stem/round-1/triage-report.json"
		printf 'stale\n' >"$ef_stem/round-1/.triage-report.tmp"
		if [[ "$ef_mode" == init ]]; then
			ef_run "$ef_script" --init --force --ledger "$ef_ledger" --target t
			assert_eq "$EF_RC:$(find "$ef_stem" -type f 2>/dev/null | wc -l | tr -d ' ')" "0:0" \
				"$ef_name: --init clears the stop record, its temp and a triage-report round"
		else
			ef_run "$ef_script" --prepare-round 1 --ledger "$ef_ledger"
			assert_eq "$EF_RC:$(find "$ef_stem/round-1" -name '*triage*' | wc -l | tr -d ' '):$([[ -f "$ef_stem/root-cause-stop.json" ]] && echo kept)" "0:0:kept" \
				"$ef_name: --prepare-round accepts a round dir holding triage-report files and keeps the stop record"
		fi
	done
done

echo ""
echo "Results: $pass_count passed, $fail_count failed"

if [[ "$fail_count" -gt 0 ]]; then
	exit 1
fi

exit 0
