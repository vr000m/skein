#!/usr/bin/env bash
# test-gauntlet-skill-shape.sh — Phase 1 acceptance: the Claude review-gauntlet
# SKILL.md documents the conductor contract: frontmatter/trigger phrases, the
# three gate slots, Option A split delegation, the convergence algorithm
# surface, the guardrails, the three invocation modes, <untrusted-content>
# wrapping, and reuse of the bundled scripts (never a relative-path fork of
# deep-review's).
#
# Plan: docs/dev_plans/20260707-feature-review-gauntlet-skill.md, Phase 1
# "Core orchestrator SKILL.md (Claude)". This is a pure documentation/shape
# check over plugins/skein/skills/review-gauntlet/SKILL.md, matching the
# goal-field trio's approach (tests/gauntlet/test-goal-field-schema.sh,
# tests/gauntlet/test-goal-injection.sh, tests/gauntlet/test-goal-docs.sh) —
# no runtime behaviour is exercised here (that is Phase 2's
# convergence-ledger.sh unit suite).
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal grep/regex pattern text throughout, not shell expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
SKILL_MD="$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md"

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

require_file() {
	local file="$1"
	if [[ ! -f "$file" ]]; then
		fail "file missing: $file"
		return 1
	fi
	return 0
}

# assert_grep FILE PATTERN LABEL
# PATTERN is passed to `grep -Eq` (extended regex) against the whole file.
assert_grep() {
	local file="$1" pattern="$2" label="$3"
	if grep -Eq -- "$pattern" "$file"; then
		pass "$label"
	else
		fail "$label (pattern not found: $pattern in $file)"
	fi
}

# assert_grep_i FILE PATTERN LABEL — case-insensitive variant.
assert_grep_i() {
	local file="$1" pattern="$2" label="$3"
	if grep -Eqi -- "$pattern" "$file"; then
		pass "$label"
	else
		fail "$label (pattern not found, case-insensitive: $pattern in $file)"
	fi
}

# assert_grep_fixed FILE STRING LABEL — literal (non-regex) substring match.
assert_grep_fixed() {
	local file="$1" needle="$2" label="$3"
	if grep -Fq -- "$needle" "$file"; then
		pass "$label"
	else
		fail "$label (literal string not found: $needle in $file)"
	fi
}

# assert_block_fixed FILE NEEDLE LABEL — a literal needle that spans lines
# (grep -F reads a newline in its pattern as "or").
assert_block_fixed() {
	local file="$1" needle="$2" label="$3"
	if [[ "$(<"$file")" == *"$needle"* ]]; then
		pass "$label"
	else
		fail "$label (literal block not found: $needle in $file)"
	fi
}

# assert_not_grep FILE PATTERN LABEL — asserts PATTERN is absent.
assert_not_grep() {
	local file="$1" pattern="$2" label="$3"
	if grep -Eq -- "$pattern" "$file"; then
		fail "$label (forbidden pattern found: $pattern in $file)"
	else
		pass "$label"
	fi
}

require_file "$SKILL_MD" || exit 1

# --- Frontmatter -------------------------------------------------------

assert_grep "$SKILL_MD" '^name:[[:space:]]*review-gauntlet[[:space:]]*$' \
	"frontmatter has \`name: review-gauntlet\`"

assert_grep "$SKILL_MD" '^description:' \
	"frontmatter has a \`description\` field"

assert_grep_i "$SKILL_MD" 'review gauntlet' \
	"description includes trigger phrase \"review gauntlet\""

assert_grep_i "$SKILL_MD" 'run the review gates' \
	"description includes trigger phrase \"run the review gates\""

assert_grep_i "$SKILL_MD" 'run all reviews' \
	"description includes trigger phrase \"run all reviews\""

assert_grep_i "$SKILL_MD" 'review loop until clean' \
	"description includes trigger phrase \"review loop until clean\""

assert_grep "$SKILL_MD" '^argument-hint:' \
	"frontmatter has an \`argument-hint\` field"

# --- Three gate slots -----------------------------------------------------

assert_grep "$SKILL_MD" 'codex exec --ephemeral --sandbox read-only' \
	"documents gate 1 (adversarial Codex-review, plain \`codex exec\` with read-only sandbox)"

assert_grep "$SKILL_MD" 'deep-review' \
	"documents gate 2 (\`deep-review\`)"

assert_grep "$SKILL_MD" '/security-review' \
	"documents gate 3 (security-review, \`/security-review\`)"

assert_grep "$SKILL_MD" '/code-review.*is not a gate|not a gate here' \
	"documents that \`/code-review\` is not a gate here"

# --- Option A / split delegation ----------------------------------------

assert_grep_i "$SKILL_MD" 'option a' \
	"references \"Option A\" split-delegation pattern"

assert_grep_i "$SKILL_MD" '(top level|top-level)' \
	"documents multi-spawn gates running at the conductor's top level"

assert_grep_i "$SKILL_MD" 'clean.context (subagent|sub-agent)' \
	"documents the fixer as the clean-context subagent"

# --- Convergence algorithm surface ---------------------------------------

assert_grep_i "$SKILL_MD" 'structural' \
	"documents \`structural\` blast-radius classification"

assert_grep_i "$SKILL_MD" 'restart' \
	"documents restarting from gate 1 on a structural fix"

assert_grep_i "$SKILL_MD" '\blocal\b' \
	"documents \`local\` blast-radius classification"

assert_grep_i "$SKILL_MD" 'confirm' \
	"documents the single confirming pass for local-only fixes"

assert_grep_i "$SKILL_MD" '(clean|zero actionable).*full|full.*(clean|zero actionable)' \
	"documents a clean \`full\` pass as the success stop condition"

assert_grep "$SKILL_MD" '10.loop|10-loop|cap of 10' \
	"documents the hard cap of 10 loops"

assert_grep_i "$SKILL_MD" 'K=2|two consecutive' \
	"documents non-convergence bail at K=2 consecutive rounds"

assert_grep "$SKILL_MD" 'success_with_quarantine' \
	"documents the \`success_with_quarantine\` terminal status"

# --- Guardrails 1-4 (Claude mirror; 5-7 are pinned on both mirrors below) ---

assert_grep_i "$SKILL_MD" 'guardrail 1' \
	"documents Guardrail 1 heading/label"

assert_grep_i "$SKILL_MD" 'design.conflict' \
	"documents design-conflict findings as never auto-fixed"

assert_grep "$SKILL_MD" '\*\*Goal:\*\*' \
	"documents the dev-plan \`**Goal:**\` field as the design-intent source"

assert_grep_i "$SKILL_MD" 'quarantine' \
	"documents quarantine-vs-halt handling by blast radius"

assert_grep_i "$SKILL_MD" 'guardrail 2' \
	"documents Guardrail 2 heading/label"

assert_grep_i "$SKILL_MD" 'regardless of confidence' \
	"documents fix-all-regardless-of-confidence"

assert_grep_i "$SKILL_MD" 'only.*(quarantine trigger|trigger.*quarantine)|quarantine trigger.*only' \
	"documents design conflict as the only quarantine trigger"

assert_grep_i "$SKILL_MD" 'guardrail 3' \
	"documents Guardrail 3 heading/label"

assert_grep_i "$SKILL_MD" 'regression test' \
	"documents the regression-test requirement for substantive fixes"

assert_grep_i "$SKILL_MD" 'guardrail 4' \
	"documents Guardrail 4 heading/label"

assert_grep "$SKILL_MD" 'gauntlet_clean_git -C "\$checkout_root" status --short' \
	"documents verifying the fixer's claims against live repo state"

# --- Invocation modes ------------------------------------------------------

assert_grep_i "$SKILL_MD" 'standalone' \
	"documents the standalone invocation mode"

assert_not_grep "$SKILL_MD" 'quick.*(single.pass|no.loop|no convergence loop)|(single.pass|no.loop|no convergence loop).*quick' \
	"does not document a Claude-side \`quick\` single-pass mode (removed with the code-review gate)"

assert_grep "$SKILL_MD" '\bfull\b' \
	"documents the \`full\` invocation mode"

assert_grep_i "$SKILL_MD" 'no single-pass mode' \
	"documents that there is no single-pass mode anymore"

# --- <untrusted-content> wrapping ------------------------------------------

assert_grep "$SKILL_MD" '<untrusted-content>' \
	"references \`<untrusted-content>\` wrapping for plan/diff content passed to subagents"

# --- Reuse: bundled scripts, no relative-path fork -------------------------

# Round 9, F10: this used to assert the mirror NAMES `reconcile-findings.sh`.
# It no longer may — cross-gate dedup goes through `run-gate.sh reconcile`,
# which IS the bundled reconciler invoked with no `--skill` plus the positional
# symlink guard, so a direct call would bypass round 8's `read_input`
# hardening. R9-G6a below is the positive form (all four subcommands present as
# runnable invocations in BOTH mirrors) and also forbids the direct call; what
# survives here is the no-`--skill` rule, restated against the dispatcher.
assert_not_grep "$SKILL_MD" 'run-gate\.sh reconcile[^\n]*--skill' \
	"does not pass \`--skill\` to \`run-gate.sh reconcile\`"

assert_grep "$SKILL_MD" 'apply-auto-fix-code\.sh' \
	"references the bundled \`apply-auto-fix-code.sh\`"

assert_grep "$SKILL_MD" '\$\{CLAUDE_PLUGIN_ROOT\}' \
	"uses \${CLAUDE_PLUGIN_ROOT} anchors"

assert_not_grep "$SKILL_MD" '\.\./\.\./deep-review/scripts/' \
	"does not reference \`../../deep-review/scripts/\` (relative-path fork)"

# --- Gate order: the three gates must appear in the fixed sequence --------
# Membership alone (each gate mentioned somewhere) does not prove the SKILL.md
# documents the fixed run order (adversarial -> deep-review -> security-review).
# Pin the order by asserting each gate's line number is strictly increasing.

adversarial_line="$(grep -n -m1 -E '\*\*Adversarial Codex-review gate\.\*\*' "$SKILL_MD" | cut -d: -f1 || true)"
deep_review_line="$(grep -n -m1 -E '\*\*.skein:deep-review.* \(5 lenses\)\.\*\*' "$SKILL_MD" | cut -d: -f1 || true)"
security_review_line="$(grep -n -m1 -E '\*\*Security-review gate\.\*\*' "$SKILL_MD" | cut -d: -f1 || true)"

if [[ -n "$adversarial_line" && -n "$deep_review_line" && -n "$security_review_line" ]] &&
	((adversarial_line < deep_review_line && deep_review_line < security_review_line)); then
	pass "gate order is fixed: adversarial ($adversarial_line) < deep-review ($deep_review_line) < security-review ($security_review_line)"
else
	fail "gate order is not the fixed adversarial -> deep-review -> security-review sequence (lines: $adversarial_line, $deep_review_line, $security_review_line)"
fi

# --- Fixer-dispatch co-location: <untrusted-content> and Goal/design-intent
# must appear together, not just independently somewhere in the file. Assert
# they co-occur within the same paragraph as the "must include both" sentence.

fixer_dispatch_para="$(awk '/Every fixer dispatch in this skill must include/{print; found=1; next} found && NF==0{exit} found{print}' "$SKILL_MD")"
if [[ -n "$fixer_dispatch_para" ]] &&
	grep -q '<untrusted-content>' <<<"$fixer_dispatch_para" &&
	grep -qE '\*\*Goal:\*\*|design-intent' <<<"$fixer_dispatch_para"; then
	pass "fixer-dispatch paragraph co-locates <untrusted-content> wrap with the Goal/design-intent reference"
else
	fail "fixer-dispatch paragraph does not co-locate <untrusted-content> wrap with the Goal/design-intent reference"
fi

# --- Sanity: non-empty / non-truncation guard ------------------------------

if [[ -s "$SKILL_MD" ]]; then
	pass "$(basename "$SKILL_MD") is non-empty"
else
	fail "$(basename "$SKILL_MD") is empty"
fi

# A gross truncation could otherwise vacuously satisfy sparse greps above;
# require a minimum line count consistent with a real conductor SKILL.md.
line_count="$(wc -l <"$SKILL_MD" | tr -d '[:space:]')"
if [[ "$line_count" -ge 80 ]]; then
	pass "SKILL.md has a substantive line count ($line_count >= 80)"
else
	fail "SKILL.md looks truncated (only $line_count lines, expected >= 80)"
fi

# --- Resume shape (Phase 3): both mirrors, not just Claude ----------------
# Plan: docs/dev_plans/20260710-feature-review-gauntlet-resume.md, Phase 3.
# Loops over both mirror SKILL.md files (the pre-existing checks above are
# Claude-specific gate/label phrasing; this section is scoped to the
# resume-specific contract, which both mirrors document identically).

CODEX_SKILL_MD="$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md"

assert_grep_i "$CODEX_SKILL_MD" 'conductor, not the fixer.s self-declaration, decides whether Guardrail 8 applies' \
	"Codex mirror: Guardrail 4 makes the conductor decide contract scope"
assert_grep_i "$CODEX_SKILL_MD" 'stays in the tree but is not counted as applied' \
	"Codex mirror: Guardrail 4 leaves incomplete contract edits in the tree"
assert_grep_i "$CODEX_SKILL_MD" 'conductor does not revert the edit' \
	"Codex mirror: Guardrail 4 forbids conductor reversion of an incomplete contract edit"

assert_resume_shape_for() {
	local file="$1" label="$2" anchor_pattern="$3" ledger_invoke_prefix="$4"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	assert_grep "$file" '\-\-resume' \
		"$label: documents \`--resume\`"

	assert_grep "$file" '\-\-fresh' \
		"$label: documents \`--fresh\`"

	assert_grep "$file" 'pr:<N>' \
		"$label: documents the canonical target scheme's \`pr:<N>\` form"

	assert_grep "$file" 'branch:<' \
		"$label: documents the canonical target scheme's \`branch:<...>\` form"

	assert_grep_i "$file" 'does not unify|deliberately.*not.*unify|distinct scope' \
		"$label: states the cross-surface (PR vs. branch) scoping limitation"

	assert_grep_i "$file" 'resume decision table' \
		"$label: has a Resume Decision Table section"

	assert_grep "$file" 'exit 0.*continue|continue.*exit 0' \
		"$label: decision table documents exit 0 -> continue (non-terminal)"

	assert_grep "$file" 'exit 4' \
		"$label: decision table documents exit 4 (missing ledger)"

	assert_grep "$file" 'exit 5' \
		"$label: decision table documents exit 5 (terminal)"

	assert_grep "$file" 'success_with_quarantine.*cap.*non-converge|success.*success_with_quarantine.*cap.*non-converge' \
		"$label: exit-5 terminal row names all four terminal tokens (success/success_with_quarantine/cap/non-converge), not just success"

	assert_grep_i "$file" 'what resume cannot restore' \
		"$label: has a \"What Resume Cannot Restore\" section"

	assert_grep_i "$file" 'mid-round' \
		"$label: \"What Resume Cannot Restore\" documents the mid-round-loss gap"

	assert_grep_i "$file" 'worktree teardown|worktree.*not resumable|not resumable.*worktree' \
		"$label: \"What Resume Cannot Restore\" documents the worktree-teardown gap"

	assert_grep "$file" 'gc_ledger_path' \
		"$label: references \`gc_ledger_path\`"

	assert_grep_i "$file" 'source.*gauntlet-common\.sh|gauntlet-common\.sh.*source|^\. ".*gauntlet-common\.sh"|\. "\$' \
		"$label: documents sourcing \`gauntlet-common.sh\` before calling \`gc_ledger_path\` (it is a shell function, not an executable)"

	assert_grep "$file" "$anchor_pattern" \
		"$label: uses its harness-specific plugin-root anchor ($anchor_pattern) for the sourcing prelude"

	# Write-side wiring: the loop-entry --init call and the per-round append
	# call must both bind gc_ledger_path's output via --ledger and pass
	# --target — without this, --resume has nothing to read.
	assert_grep_fixed "$file" "${ledger_invoke_prefix}/lib/convergence-ledger.sh --init --ledger \"\$ledger_path\" --target \"\$canonical_target\"" \
		"$label: write-side wiring documents \`--init --ledger \$ledger_path --target \$canonical_target\` at loop entry"

	assert_grep_fixed "$file" "${ledger_invoke_prefix}/lib/convergence-ledger.sh --init --force --ledger \"\$ledger_path\" --target \"\$canonical_target\"" \
		"$label: write-side wiring documents \`--fresh\` mapping to \`--init --force\`"

	assert_grep_fixed "$file" 'review_scope_args=(--review-base "$resolved_base_oid" --review-head "$resolved_head_oid" --review-branch "$review_branch")' \
		"$label: loop entry binds the immutable reviewed scope for ledger initialization"

	assert_grep_fixed "$file" '--target "$canonical_target" "${review_scope_args[@]}"' \
		"$label: fresh ledger initialization persists the reviewed scope atomically"

	# The per-round append call binds --ledger/--target either as a direct
	# literal invocation (Claude mirror) or, since the Phase 3 C1/C2 wiring
	# needs to conditionally append --claimed-keys, via a `ledger_args=(...)`
	# array built up before a single `convergence-ledger.sh "${ledger_args[@]}"`
	# call (Codex mirror) -- accept either form, not just the literal one.
	if grep -Fq "${ledger_invoke_prefix}/lib/convergence-ledger.sh --ledger \"\$ledger_path\" --target \"\$canonical_target\" --count" "$file" ||
		grep -Fq "ledger_args=(--ledger \"\$ledger_path\" --target \"\$canonical_target\" --count" "$file"; then
		pass "$label: write-side wiring documents the per-round append call binding \`--ledger \$ledger_path --target \$canonical_target\` (direct call or ledger_args array)"
	else
		fail "$label: write-side wiring documents the per-round append call binding \`--ledger \$ledger_path --target \$canonical_target\` (direct call or ledger_args array) (neither form found)"
	fi
}

assert_resume_shape_for "$SKILL_MD" "Claude mirror" '\$\{CLAUDE_PLUGIN_ROOT\}' '"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet'
assert_resume_shape_for "$CODEX_SKILL_MD" "Codex mirror" '\$SKILL_DIR' '"$SKILL_DIR"'

# --- Phase 1: bounded Codex gate + size-scaled budgets ---------------------
# Plan: docs/dev_plans/20260823-feature-review-skills-resilience.md, Phase 1
# R1/R2. Gate 1's invocation must go through the shell-enforced budget
# wrapper (never a Claude-side-only mechanism), sized via lens-budget.sh
# --kind codex, on BOTH mirrors (R10: every skill change is mirrored in the
# same phase). Monitor is documented as advisory/non-load-bearing and
# Claude-only, so it is asserted only on the Claude mirror.

assert_phase1_gate_bound_shape_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	assert_grep_i "$file" 'gate_run_bounded|gate-bounded\.sh' \
		"$label: gate 1 invocation goes through the gate_run_bounded helper (lib/gate-bounded.sh), not a bare \`codex exec\` call"

	assert_grep_fixed "$file" 'lens-budget.sh' \
		"$label: gate 1's budget is sourced from lens-budget.sh, not a hardcoded number"

	assert_grep_fixed "$file" '--kind codex' \
		"$label: gate 1 requests the codex kind from lens-budget.sh (20m floor / 45m cap)"

	assert_grep_i "$file" 'skipped|DEGRADED' \
		"$label: documents the on-expiry outcome as skipped/DEGRADED, never silently clean"
}

assert_phase1_gate_bound_shape_for "$SKILL_MD" "Claude mirror"
assert_phase1_gate_bound_shape_for "$CODEX_SKILL_MD" "Codex mirror"

assert_grep_i "$SKILL_MD" 'monitor' \
	"Claude mirror: documents Monitor as the (advisory) Claude-side UX layer over the shell-enforced budget"

assert_grep_i "$SKILL_MD" 'monitor.*(non-load-bearing|not load-bearing|advisory|optional)|(non-load-bearing|not load-bearing|advisory|optional).*monitor' \
	"Claude mirror: states Monitor is non-load-bearing/advisory — the shell timeout is what actually bounds the gate"

# R2: the flag combination behind the 90+ minute Codex hang is either named
# outright ("Forbidden flags:") or explicitly marked UNVERIFIED with the
# budget documented as the sole defence — never shipped as an unconfirmed
# fact with no marker at all, and never claimed as fact without verification.
# Acceptance: "test-gauntlet-skill-shape.sh accepts exactly one of the two
# forms" — so this must be an XOR, not an OR.

assert_r2_forbidden_flags_xor_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	local has_forbidden=0 has_unverified=0
	grep -Fq 'Forbidden flags:' "$file" && has_forbidden=1
	if grep -Eqi 'UNVERIFIED' "$file" && grep -Eqi 'budget' "$file" &&
		grep -Eqi '(sole|only) (defen[cs]e)' "$file"; then
		has_unverified=1
	fi

	if [[ $((has_forbidden + has_unverified)) -eq 1 ]]; then
		pass "$label: R2 carries exactly one of {'Forbidden flags:' line, UNVERIFIED-marker-with-budget-as-sole-defence} (forbidden=$has_forbidden, unverified=$has_unverified)"
	else
		fail "$label: R2 must carry EXACTLY ONE of {'Forbidden flags:' line, UNVERIFIED-marker-with-budget-as-sole-defence}, found forbidden=$has_forbidden unverified=$has_unverified (never both, never neither — an unconfirmed fact must not ship unmarked)"
	fi
}

assert_r2_forbidden_flags_xor_for "$SKILL_MD" "Claude mirror"
assert_r2_forbidden_flags_xor_for "$CODEX_SKILL_MD" "Codex mirror"

# --- Phase 3: regression-loop stop + gate-status rows (both mirrors) -------
# Plan: docs/dev_plans/20260823-feature-review-skills-resilience.md, Phase 3,
# R5/R6/R7. Fixer output schema is now `{claimed:[key...]}` (the ledger owns
# claimed->fixed promotion; the orchestrator/fixer only ever reports what it
# observes/claims). Stop condition 5 (regression) must be documented
# alongside the pre-existing four terminal conditions. R6 (a confirm-subset
# lens-selection flag for deep-review) was grilled and dropped — its
# rationale must not resurface as a shipped requirement. status-row's column
# names must be documented so a reader can map SKILL.md prose to the script's
# actual output shape.

assert_phase3_regression_status_shape_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	assert_grep_fixed "$file" '{claimed:' \
		"$label: documents the fixer output schema \`{claimed:[key...]}\`"

	assert_grep_i "$file" 'ledger.*(owns|is responsible for).*(claimed|promot)|(claimed|promot).*ledger.*(owns|is responsible for)' \
		"$label: documents that the ledger itself (not the orchestrator) owns claimed->fixed promotion"

	assert_grep_i "$file" 'stop condition 5|5\. ?regression|regression.*stop condition' \
		"$label: documents stop condition 5 (regression)"

	assert_grep_i "$file" 'regression' \
		"$label: documents the \`regression\` terminal decision token"

	assert_not_grep "$file" 'confirm-subset' \
		"$label: does not resurface the dropped R6 confirm-subset lens-selection mechanism"

	assert_grep_i "$file" 'status-row' \
		"$label: references \`status-row\` (the script-emitted gate-status row command)"

	# Column names: gate, status, duration_s, findings, degraded_reason.
	assert_grep_i "$file" '\bgate\b' \
		"$label: status-row documentation names the \`gate\` column"

	assert_grep_i "$file" '\bstatus\b' \
		"$label: status-row documentation names the \`status\` column"

	assert_grep_fixed "$file" 'duration_s' \
		"$label: status-row documentation names the \`duration_s\` column"

	assert_grep_i "$file" '\bfindings\b' \
		"$label: status-row documentation names the \`findings\` column"

	assert_grep_fixed "$file" 'degraded_reason' \
		"$label: status-row documentation names the \`degraded_reason\` column"

	assert_grep_fixed "$file" 'run-gate.sh status-row' \
		"$label: documents rows as \`run-gate.sh status-row\`-emitted (script-emitted, not authored in SKILL.md prose)"
}

assert_phase3_regression_status_shape_for "$SKILL_MD" "Claude mirror"
assert_phase3_regression_status_shape_for "$CODEX_SKILL_MD" "Codex mirror"

# Status rows must be documented as printed BEFORE the ledger decision each
# round -- membership alone (both phrases appear somewhere) does not prove
# the ordering, so pin it the same way the gate-order check above does.

# G11: this assertion used to compute `decision_line` and never read it, so
# it passed for ANY file containing both phrases in any order -- including
# the exact reordering it claims to forbid. It now compares both numbers.
#
# DEVIATION FROM THE r1 FIX DESIGN (deliberate, recorded): the design said
# to compare the FIRST `status-row` mention against the FIRST
# `convergence-ledger.sh` mention. That rule is wrong against the real
# files and would fail BOTH mirrors. Their first `convergence-ledger.sh`
# references are the `--init`/`--last-decision` setup calls (Claude :54,
# Codex :52), which legitimately precede the whole per-round runbook. The
# ordering this test is actually about is "print the gate-status rows
# BEFORE recording the round and taking its decision", so the anchors are:
#   - status row = the FIRST `/run-gate.sh status-row` INVOCATION line
#     (path-prefixed, so a prose mention never anchors it);
#   - decision   = the LAST path-prefixed `convergence-ledger.sh`
#     invocation line -- the round-recording call (Claude's `--count ...`
#     at :252, Codex's `"${ledger_args[@]}"` at :325).
# Both anchors must exist, and the row must come strictly first.
status_row_before_decision_lines() {
	# Echoes "<status_row_line> <decision_line>"; either may be empty.
	local file="$1"
	local srl dl
	srl="$(grep -n '/run-gate\.sh status-row' "$file" | head -1 | cut -d: -f1 || true)"
	dl="$(grep -n '/convergence-ledger\.sh' "$file" | tail -1 | cut -d: -f1 || true)"
	# Trailing newline matters: `read` returns non-zero on EOF-without-
	# delimiter, which `set -e` would turn into an abort.
	printf '%s %s\n' "$srl" "$dl"
}

assert_status_row_before_decision_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	local status_row_line decision_line
	read -r status_row_line decision_line < <(status_row_before_decision_lines "$file") || true

	if [[ -z "$status_row_line" ]]; then
		fail "$label: no \`run-gate.sh status-row\` invocation line found, cannot verify print-before-decision ordering"
		return
	fi
	if [[ -z "$decision_line" ]]; then
		fail "$label: no \`convergence-ledger.sh\` invocation line found, cannot verify print-before-decision ordering"
		return
	fi
	if ((status_row_line < decision_line)); then
		pass "$label: status-row invocation (line $status_row_line) precedes the ledger decision call (line $decision_line)"
	else
		fail "$label: status-row invocation (line $status_row_line) must PRECEDE the ledger decision call (line $decision_line)"
	fi
}

assert_status_row_before_decision_for "$SKILL_MD" "Claude mirror"
assert_status_row_before_decision_for "$CODEX_SKILL_MD" "Codex mirror"

# NEGATIVE CONTROL -- the assertion must BITE on the ordering it forbids.
# Truncating the Claude mirror just after its first status-row invocation
# drops the round-recording ledger call, leaving the setup-section ledger
# invocations as the LAST ones: decision_line then precedes status_row_line,
# which is exactly the reordering this test claims to forbid. Without this
# control a future refactor could silently neuter the assertion again the
# way G11 found it.
negative_control_ordering() {
	local srl tmp rsrl rdl
	srl="$(grep -n '/run-gate\.sh status-row' "$SKILL_MD" | head -1 | cut -d: -f1 || true)"
	if [[ -z "$srl" ]]; then
		fail "negative control: no status-row invocation line to build a reordered fixture from"
		return
	fi
	tmp="$(mktemp)"
	head -n "$srl" "$SKILL_MD" >"$tmp"
	read -r rsrl rdl < <(status_row_before_decision_lines "$tmp") || true
	if [[ -n "$rsrl" && -n "$rdl" ]] && ((rsrl >= rdl)); then
		pass "negative control: the ordering assertion reports a violation when the ledger decision precedes the status row (row=$rsrl decision=$rdl)"
	else
		fail "negative control: the ordering assertion did NOT bite on a reordered fixture (row='$rsrl' decision='$rdl')"
	fi
	rm -f "$tmp"
}
negative_control_ordering

# --- Phase 3 fix spec (F1-F6, C1-C3): row-count-per-mirror, envelope-
# variable-assigned, deferred-promotion prose, and --gate stamping ---------
# Plan: .conduct/phase3-fix-spec.md. These are the assertions that would
# have caught F5/C1 (undeclared envelope_* variables) and C3 (only 2 of 4
# Codex slots emitted a row) directly, rather than by grepping for
# membership of individual phrases.

# assert_status_row_line_count FILE EXPECTED_COUNT LABEL — exactly N lines
# invoking `run-gate.sh status-row` (the per-gate-slot table row call, not
# any other mention of the string "status-row" in prose).
assert_status_row_line_count() {
	local file="$1" expected="$2" label="$3"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	# Match only actual invocation lines (a leading path segment before
	# run-gate.sh, e.g. "${CLAUDE_PLUGIN_ROOT}/.../lib/run-gate.sh
	# status-row" or "\"$SKILL_DIR\"/lib/run-gate.sh status-row"), never a
	# backtick-quoted bare mention in prose ("run `run-gate.sh status-row`
	# and print the row it emits").
	local actual
	actual="$(grep -c '/run-gate\.sh status-row' "$file" 2>/dev/null || echo 0)"
	if [[ "$actual" -eq "$expected" ]]; then
		pass "$label: exactly $expected \`run-gate.sh status-row\` invocation line(s) (one per gate slot)"
	else
		fail "$label: expected exactly $expected \`run-gate.sh status-row\` invocation line(s), found $actual"
	fi
}

assert_status_row_line_count "$SKILL_MD" 3 "Claude mirror"
assert_status_row_line_count "$CODEX_SKILL_MD" 4 "Codex mirror"

# assert_envelope_vars_assigned_for FILE LABEL — every envelope_* variable
# dereferenced on a `status-row` invocation line is also assigned (via a
# bare `envelope_x=...` or `> "$envelope_x"` construction-target) somewhere
# earlier in the same file. This is the assertion that would have caught
# F5/C1 directly: SKILL.md referencing $envelope_deep_review/
# $envelope_security_review in the status-row block when nothing upstream
# ever assigned them.
assert_envelope_vars_assigned_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	local status_row_lines var_names var missing=0 checked=0
	status_row_lines="$(grep 'run-gate\.sh status-row' "$file" 2>/dev/null || true)"
	if [[ -z "$status_row_lines" ]]; then
		fail "$label: no \`run-gate.sh status-row\` invocation lines found, cannot verify envelope-variable assignment"
		return
	fi

	var_names="$(printf '%s\n' "$status_row_lines" | grep -oE '\$envelope_[A-Za-z0-9_]+' | tr -d '$' | sort -u)"
	if [[ -z "$var_names" ]]; then
		fail "$label: no \$envelope_* variables referenced on any status-row line -- cannot verify"
		return
	fi

	while IFS= read -r var; do
		[[ -n "$var" ]] || continue
		checked=$((checked + 1))
		# An "assignment" is either a bare shell assignment (envelope_x=...)
		# or the variable appearing as a redirection target
		# (> "$envelope_x" / >"$envelope_x") -- both patterns used in these
		# SKILL.md files' fenced code blocks.
		if grep -qE "^${var}=" "$file" || grep -qE ">\\s*\"?\\\$${var}\"?" "$file"; then
			:
		else
			missing=$((missing + 1))
			fail "$label: \$${var} is referenced on a status-row line but never assigned anywhere earlier in the file"
		fi
	done <<<"$var_names"

	if [[ "$missing" -eq 0 && "$checked" -gt 0 ]]; then
		pass "$label: every \$envelope_* variable referenced on a status-row line ($checked checked) is assigned earlier in the file"
	fi
}

assert_envelope_vars_assigned_for "$SKILL_MD" "Claude mirror"
assert_envelope_vars_assigned_for "$CODEX_SKILL_MD" "Codex mirror"

# assert_phase3_deferred_and_gate_stamp_for FILE LABEL — F1 deferred-
# promotion prose (pending/next-full-pass language, never same-round) and
# F5 --gate stamping prose (gate_run_bounded's --gate flag documented as
# overriding/authoritative on gate identity across all exit paths).
assert_phase3_deferred_and_gate_stamp_for() {
	local file="$1" label="$2"

	if [[ ! -f "$file" ]]; then
		fail "$label: file missing: $file"
		return
	fi

	assert_grep_i "$file" 'pending' \
		"$label: documents pending claims (deferred promotion state)"

	assert_grep_i "$file" 'next|later|subsequent' \
		"$label: documents promotion as deferred to a NEXT/LATER round, not the same round"

	assert_grep_fixed "$file" '--gate' \
		"$label: documents the \`--gate <name>\` flag"

	assert_grep_i "$file" 'gate_run_bounded' \
		"$label: documents \`gate_run_bounded\` (the shell helper that stamps gate identity)"

	assert_grep_i "$file" '(all three|every).*(exit path|path)|(exit path|path).*(all three|every)' \
		"$label: documents --gate stamping identity across ALL exit paths (clean, timeout, error) -- not just the clean path"
}

assert_phase3_deferred_and_gate_stamp_for "$SKILL_MD" "Claude mirror"
assert_phase3_deferred_and_gate_stamp_for "$CODEX_SKILL_MD" "Codex mirror"

# ---------------------------------------------------------------------------
# Guardrail 5: every fixer brief requires `just ci`, and the conductor re-runs
# it after each fixer/applier commit. Pinned on BOTH mirrors so a section
# dropped from one twin cannot leave the suite green.
# ---------------------------------------------------------------------------

assert_guardrail5_for() {
	local file="$1" label="$2"
	assert_grep_i "$file" 'guardrail 5' \
		"$label: documents Guardrail 5 heading/label"
	assert_grep "$file" 'just ci' \
		"$label: documents the full-CI requirement on every fixer brief and after every fixer commit"
}

assert_guardrail5_for "$SKILL_MD" "Claude mirror"
assert_guardrail5_for "$CODEX_SKILL_MD" "Codex mirror"

# ---------------------------------------------------------------------------
# Guardrail 6: every fixer brief makes the fixer state a root cause distinct
# from the reported symptom, and the fix must address it. Pinned on BOTH
# mirrors so a section dropped from one twin cannot leave the suite green.
# ---------------------------------------------------------------------------

assert_guardrail6_for() {
	local file="$1" label="$2"
	assert_grep_i "$file" 'guardrail 6' \
		"$label: documents Guardrail 6 heading/label"
	assert_grep_i "$file" 'root cause' \
		"$label: requires a stated root cause on every substantive fix"
	assert_grep_i "$file" 'symptom' \
		"$label: distinguishes the root cause from the reported symptom"
}

assert_guardrail6_for "$SKILL_MD" "Claude mirror"
assert_guardrail6_for "$CODEX_SKILL_MD" "Codex mirror"

# ---------------------------------------------------------------------------
# Guardrail 7: a fix that changes a mode/flag on a mechanism used elsewhere in
# the touched files must sweep the other call sites and state the old and new
# invariants. Pinned on BOTH mirrors so a section dropped from one twin cannot
# leave the suite green.
# ---------------------------------------------------------------------------

# Extract one `### <heading>` section from a SKILL.md into a temp file: from the
# first heading line matching AWK_PATTERN through the line before the next
# heading of the same or higher level. Prints the temp path; caller removes it.
extract_section() {
	local file="$1" pattern="$2" out
	out="$(mktemp)"
	awk -v pat="$pattern" '
		/^#{2,6} / {
			if (inside) { exit }
			if (tolower($0) ~ tolower(pat)) { inside = 1 }
		}
		inside { print }
	' "$file" >"$out"
	printf '%s\n' "$out"
}

assert_guardrail7_for() {
	local file="$1" label="$2" section
	assert_grep_i "$file" 'guardrail 7' \
		"$label: documents Guardrail 7 heading/label"

	# Scope every phrase assertion below to the Guardrail 7 SECTION, not the
	# whole file. A whole-file grep is not the check this block advertises: the
	# `unconditional` assertion, for one, matched the Codex mirror purely on an
	# unrelated shell comment 60 lines away, so it pinned nothing at all.
	section="$(extract_section "$file" 'guardrail 7')"
	if [[ ! -s "$section" ]]; then
		fail "$label: could not extract a Guardrail 7 section from $file"
		rm -f "$section"
		return
	fi

	file="$section"
	assert_grep_i "$file" 'sweep the blast radius' \
		"$label: names the blast-radius sweep (not the fixer's blast-radius self-classification)"
	assert_grep_i "$file" 'old invariant' \
		"$label: requires the old and new invariants to be stated side by side"

	# All three paired operations, asserted separately: a single alternation
	# stayed green with two of the three dropped, and the reverse-side case is
	# the whole point of naming them.
	assert_grep_i "$file" 'encode/decode' \
		"$label: names encode/decode as a paired operation to sweep"
	assert_grep_i "$file" 'escape/unescape' \
		"$label: names escape/unescape as a paired operation to sweep"
	assert_grep_i "$file" 'serialize/deserialize' \
		"$label: names serialize/deserialize as a paired operation to sweep"

	# The enforcement half. Without this, the guardrail could be softened to a
	# suggestion (sweep, then report it applied anyway) with the suite green.
	assert_grep_i "$file" 'must not report the finding as applied' \
		"$label: a sweep that finds another call site on the old invariant blocks the applied-claim"

	# The trigger contract. The conductor writes the fixer brief BEFORE the
	# fixer has chosen a fix, so it cannot evaluate "does this change a mode or
	# flag?" at brief-construction time. The constraint must ride in every brief
	# unconditionally, with the fixer evaluating the trigger at fix time --
	# otherwise a conductor reading a conditional literally omits it and the
	# guardrail never fires at all.
	assert_grep_i "$file" 'unconditional' \
		"$label: the constraint rides in every fixer brief unconditionally"
	assert_grep_i "$file" 'fix.authoring time|fixer evaluates the trigger' \
		"$label: the FIXER evaluates the trigger at fix-authoring time, not the conductor at brief time"

	# The trigger covers an added precondition/check, not flags alone: one of the
	# two motivating regressions was a HEAD-equality precondition added to a
	# shared commit-resolution step, which a flags-only trigger would miss.
	assert_grep_i "$file" 'precondition' \
		"$label: the trigger covers an added precondition/check, not only flags"

	rm -f "$section"
}

assert_guardrail7_for "$SKILL_MD" "Claude mirror"
assert_guardrail7_for "$CODEX_SKILL_MD" "Codex mirror"

# ---------------------------------------------------------------------------
# Guardrail 8: a contract fix states the invariant, both sides, and full state
# space before editing, then proves the whole space and mutation-checks the
# test. Pinned on BOTH mirrors so a section dropped from one twin cannot leave
# the suite green.
# ---------------------------------------------------------------------------

assert_guardrail8_for() {
	local file="$1" label="$2" section
	assert_grep_i "$file" 'guardrail 8' \
		"$label: documents Guardrail 8 heading/label"

	section="$(extract_section "$file" 'guardrail 8')"
	if [[ ! -s "$section" ]]; then
		fail "$label: could not extract a Guardrail 8 section from $file"
		rm -f "$section"
		return
	fi

	file="$section"
	assert_grep_i "$file" 'invariant' \
		"$label: requires a one-sentence contract invariant"
	assert_grep_i "$file" 'both sides' \
		"$label: requires both sides and their call sites"
	assert_grep_i "$file" 'state space' \
		"$label: requires the contract state space"
	assert_grep_i "$file" 'mutation' \
		"$label: requires a mutation check"
	assert_grep_i "$file" 'table-driven|round-trip' \
		"$label: requires a whole-space table-driven or round-trip test"
	assert_grep_i "$file" 'one side only|one-sided' \
		"$label: requires an explicit justification for a one-sided fix"
	assert_grep_i "$file" 'unconditional' \
		"$label: the constraint rides in every fixer brief unconditionally"
	assert_grep_i "$file" 'fix.authoring time|fixer evaluates the trigger' \
		"$label: the fixer evaluates the trigger at fix-authoring time"
	assert_grep_i "$file" 'must not report the finding as applied' \
		"$label: missing contract evidence blocks the applied claim"
	assert_grep_i "$file" 'scratch copy' \
		"$label: real-data or failure-injection checks use a scratch copy"
	assert_grep_i "$file" 'design delta' \
		"$label: Guardrail 8 records in-contract design deltas"

	rm -f "$section"
}

assert_guardrail8_for "$SKILL_MD" "Claude mirror"
assert_guardrail8_for "$CODEX_SKILL_MD" "Codex mirror"

# ---------------------------------------------------------------------------
# Guardrail 9: every fixer brief carries the why-only comment rule and the
# excuse route.
# ---------------------------------------------------------------------------

assert_guardrail9_for() {
	local file="$1" label="$2" section phrase
	assert_grep_i "$file" 'guardrail 9' \
		"$label: documents Guardrail 9 heading/label"

	section="$(extract_section "$file" 'guardrail 9')"
	if [[ ! -s "$section" ]]; then
		fail "$label: could not extract a Guardrail 9 section from $file"
		rm -f "$section"
		return
	fi

	file="$section"
	for phrase in \
		'non-obvious why' \
		'restates the code' \
		'excuses a hack' \
		'docstrings' \
		'linter and type pragmas' \
		'license headers' \
		'TODOs that link an issue' \
		'inside a hunk or function the change already touches'; do
		assert_grep_i "$file" "$phrase" \
			"$label: Guardrail 9 carries the shared phrase '$phrase'"
	done
	assert_grep_i "$file" 'unconditionally' \
		"$label: the comment rule rides in every fixer brief unconditionally"
	assert_grep_i "$file" 'repairs the underlying hack' \
		"$label: excuse route branch (a) repairs the hack and claims the finding"
	assert_grep_i "$file" 'design conflict' \
		"$label: excuse route branch (b) reports a design conflict"
	assert_grep_i "$file" 'quarantine path' \
		"$label: excuse route reuses the existing quarantine path"
	assert_grep_i "$file" 'never deletes an excuse comment silently' \
		"$label: an excuse comment is never deleted silently"
	assert_grep_i "$file" 'Decision candidate:' \
		"$label: decision candidates are listed in the report summary"
	assert_grep_i "$file" 'does not appear in .claimed.' \
		"$label: a candidate is never claimed as a fix"

	rm -f "$section"
}

assert_guardrail9_for "$SKILL_MD" "Claude mirror"
assert_guardrail9_for "$CODEX_SKILL_MD" "Codex mirror"
assert_grep_fixed "$CODEX_SKILL_MD" 'Every fixer dispatch, including quick-mode fixes, resumed batches and retries, uses [worker-dispatch.md](worker-dispatch.md): call `spawn_agent` with the filled fixer prompt as the full message' \
	"Codex mirror: full, quick, resumed and retry dispatches use the filled fixer brief"

# ---------------------------------------------------------------------------
# The advice split runs before the reconciler. Only an exact-prefix Minor
# Documentation finding is advice; any other summary is actionable.
# ---------------------------------------------------------------------------

assert_advice_seam_for() {
	local file="$1" label="$2" phrase
	for phrase in \
		'Advice split' \
		'exact `Decision candidate:` summary prefix AND severity Minor' \
		'BEFORE `run-gate.sh reconcile`' \
		'never merged with an excuse finding' \
		'advice never reaches `convergence-ledger.sh`' \
		'a misspelled or recased prefix included, is an ordinary actionable finding' \
		'a slot whose status copy reads `error` also counts toward `--unresolved`' \
		'whose summary begins with exactly `Excuse:`' \
		'does not change `render-report.py` or `convergence-ledger.sh`' \
		'The quick route is unchanged'; do
		if grep -q -F -- "$phrase" "$file"; then
			pass "$label: advice seam carries '$phrase'"
		else
			fail "$label: advice seam missing '$phrase'"
		fi
	done

	local filter sample actionable advice
	filter="$(sed -n "s/^  advice_filter='\(.*\)'\$/\1/p" "$file" | head -1)"
	if [[ -z "$filter" ]]; then
		fail "$label: could not extract the documented advice_filter"
		return
	fi
	sample="$(printf '%s\n' \
		'{"file":"example.py","line":7,"category":"Documentation","severity":"Minor","summary":"Decision candidate: keep"}' \
		'{"file":"example.py","line":7,"category":"Documentation","severity":"Important","summary":"excuse comment"}' \
		'{"category":"Documentation","severity":"Important","summary":"Decision candidate: wrong severity"}' \
		'{"category":"Documentation","severity":"Minor","summary":"decision candidate: wrong case"}' \
		'{"category":"Logic","severity":"Minor","summary":"Decision candidate: wrong category"}' \
		'{"category":"Documentation","severity":"Minor","summary":5}')"
	advice="$(jq -r "select($filter) | .summary" <<<"$sample")"
	actionable="$(jq -r "select($filter | not) | .summary" <<<"$sample")"
	if [[ "$advice" == "Decision candidate: keep" &&
		"$actionable" == $'excuse comment\nDecision candidate: wrong severity\ndecision candidate: wrong case\nDecision candidate: wrong category\n5' ]]; then
		pass "$label: documented advice filter splits exact-prefix Minor from the malformed, same-line excuse, wrong-category and non-string-summary cases"
	else
		fail "$label: documented advice filter put the wrong summaries in advice or actionable findings"
	fi
}

assert_advice_seam_for "$SKILL_MD" "Claude mirror"
assert_advice_seam_for "$CODEX_SKILL_MD" "Codex mirror"
assert_grep_fixed "$CODEX_SKILL_MD" 'cat "$gate_out_dir"/*.normalized.jsonl > "$gate_out_dir/findings-pooled.tool-out.json"' \
	"Codex mirror: full rounds pool the normalized gates before the split"
assert_grep_fixed "$CODEX_SKILL_MD" 'jq -c "select($advice_filter | not)" "$gate_out_dir/findings-pooled.tool-out.json" > "$gate_out_dir/findings.jsonl"' \
	"Codex mirror: only actionable findings feed the reconciler input"

# ---------------------------------------------------------------------------
# The advice split must see a same-line excuse and decision candidate as two
# findings. Every earlier merge step is exercised for real: the collector's
# dedup, deep-review's own reconcile (its documented set-aside commands build
# the gate-2 findings) and the gauntlet's reconcile. Advice proposals must not
# reach `route`, and gate-status rows must count only actionable findings.
# Each check runs the bytes each mirror documents, and shared bytes must match.
# ---------------------------------------------------------------------------

ADV_WORK="$(mktemp -d)"
DEEP_REVIEW_MD="$SKILL_VIEW/plugins/skein/skills/deep-review/SKILL.md"
CODEX_DEEP_REVIEW_MD="$SKILL_VIEW/plugins/skein-codex/skills/deep-review/SKILL.md"
adv_extract_filter() {
	sed -n "s/^ *$2='\(.*\)'\$/\1/p" "$1" | head -1
}
adv_extract_status_copy() {
	awk '/^  gauntlet_status_copy\(\) \{$/{f=1} f{sub(/^  /, ""); print} f && /^}$/{exit}' "$1"
}
# adv_extract_block <file> <anchor>: the first fenced block after the line
# containing <anchor>, as the conductor would run it.
adv_extract_block() {
	awk -v anchor="$2" '
		!seen && index($0, anchor) { seen = 1; next }
		seen && !open && /^ *```/ { open = 1; next }
		open && /^ *```$/ { exit }
		open { print }
	' "$1"
}
ADV_DEEP_REVIEW_ANCHOR='2. **Set decision candidates aside, then pipe the rest'
ADV_SPLIT_ANCHOR='- **Cross-gate dedup**'
for adv_shared in advice_filter repair_site_filter; do
	if [[ -n "$(adv_extract_filter "$SKILL_MD" "$adv_shared")" &&
	"$(adv_extract_filter "$SKILL_MD" "$adv_shared")" == "$(adv_extract_filter "$CODEX_SKILL_MD" "$adv_shared")" ]]; then
		pass "both mirrors document the same $adv_shared"
	else
		fail "$adv_shared is missing or differs between the Claude and Codex mirrors"
	fi
done
for adv_dr_md in "$DEEP_REVIEW_MD" "$CODEX_DEEP_REVIEW_MD"; do
	if [[ "$(adv_extract_filter "$adv_dr_md" advice_filter)" == "$(adv_extract_filter "$SKILL_MD" advice_filter)" ]]; then
		pass "${adv_dr_md#"$ROOT_DIR"/}: the gauntlet reuses deep-review's advice_filter"
	else
		fail "${adv_dr_md#"$ROOT_DIR"/}: the gauntlet's advice_filter is missing or differs from deep-review's"
	fi
done
if [[ -n "$(adv_extract_status_copy "$SKILL_MD")" &&
"$(adv_extract_status_copy "$SKILL_MD")" == "$(adv_extract_status_copy "$CODEX_SKILL_MD")" ]]; then
	pass "both mirrors document the same gauntlet_status_copy"
else
	fail "gauntlet_status_copy is missing or differs between the Claude and Codex mirrors"
fi
for adv_gone in deep_review_envelope_filter deep_review_raw_stream deep_review_suppressed deep_review_incomplete_lenses; do
	if grep -q -F -- "$adv_gone" "$SKILL_MD" "$CODEX_SKILL_MD"; then
		fail "the reverted gate-2 raw-stream machinery is back: $adv_gone"
	else
		pass "gate 2 consumes deep-review's own findings, without $adv_gone"
	fi
done

# Near-miss reporting was removed: only an exact `Decision candidate:` summary
# is advice, and every other summary is an ordinary finding in every mirror.
if grep -q -i -E 'near[_ -]?miss' "$SKILL_MD" "$CODEX_SKILL_MD" "$DEEP_REVIEW_MD" "$CODEX_DEEP_REVIEW_MD" \
	"$ROOT_DIR/plugins/skein-pi/lib/review_gauntlet.py" "$SKILL_VIEW/plugins/skein-pi/skills/review-gauntlet/SKILL.md" \
	"$SKILL_VIEW/plugins/skein-pi/skills/deep-review/SKILL.md" "$ROOT_DIR/plugins/skein-pi/skills/deep-review/rubric.md" \
	"$ROOT_DIR/scripts/collect-lens-results.sh"; then
	fail "near-miss machinery is back in a gauntlet, deep-review or collector file"
else
	pass "no mirror keeps a near-miss class: a misspelled prefix is an ordinary finding"
fi

# The excuse class is one definition in all three mirrors: Documentation,
# above Minor, summary beginning with exactly `Excuse:`. Every lens tells the
# model to use that prefix, and the Claude and Codex repair_site_filter and
# Pi's excuse_exclusions give the same verdict on every row of this table.
for adv_lens in "$DEEP_REVIEW_MD" "$CODEX_DEEP_REVIEW_MD" "$ROOT_DIR/plugins/skein-pi/skills/deep-review/rubric.md"; do
	if grep -q -F 'Begin its `summary` with exactly `Excuse:`' "$adv_lens"; then
		pass "${adv_lens#"$ROOT_DIR"/}: the excuse class carries the exact Excuse: summary prefix"
	else
		fail "${adv_lens#"$ROOT_DIR"/}: the excuse class lacks the exact Excuse: summary prefix"
	fi
done
adv_excuse_table=(
	'{"category":"Documentation","severity":"Important","summary":"Excuse: temporary hack"}|true'
	'{"category":"Documentation","severity":"Critical","summary":"Excuse: unlinked TODO"}|true'
	'{"category":"Documentation","severity":"Important","summary":"dev-plan drift"}|false'
	'{"category":"Documentation","severity":"Important","summary":"excuse: lower case"}|false'
	'{"category":"Documentation","severity":"Minor","summary":"Excuse: minor"}|false'
	'{"category":"Logic","severity":"Important","summary":"Excuse: wrong category"}|false'
)
# adv_excuse_verdict <repair_site_filter> <row>: true when the filter drops a
# cached proposal at the row's own site, the gauntlet's excuse verdict.
adv_excuse_verdict() {
	jq -n -r --argjson row "$2" --argjson proposal '{"file":"x.py","line":3,"category":"Documentation"}' \
		"[\$row + {file: \"x.py\", line: 3}] as \$actionable | \$proposal | ($1) | not" 2>/dev/null || echo error
}
for adv_ex_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	adv_ex_filter="$(adv_extract_filter "$adv_ex_md" repair_site_filter)"
	for adv_ex_row in "${adv_excuse_table[@]}"; do
		adv_ex_json="${adv_ex_row%|*}"
		adv_ex_want="${adv_ex_row##*|}"
		adv_ex_jq="$(adv_excuse_verdict "$adv_ex_filter" "$adv_ex_json")"
		adv_ex_py="$(python3 -I -c 'import json, sys; sys.path.insert(0, sys.argv[1]); import review_gauntlet; row = dict(json.loads(sys.argv[2]), file="x.py", line=3); print(str(bool(review_gauntlet.excuse_exclusions("Excuse: x.py:3 cannot repair.", [row]))).lower())' \
			"$ROOT_DIR/plugins/skein-pi/lib" "$adv_ex_json" 2>/dev/null || echo error)"
		if [[ "$adv_ex_jq" == "$adv_ex_want" && "$adv_ex_py" == "$adv_ex_want" ]]; then
			pass "${adv_ex_md#"$ROOT_DIR"/}: excuse class agrees with Pi on $adv_ex_json ($adv_ex_want)"
		else
			fail "${adv_ex_md#"$ROOT_DIR"/}: excuse verdicts differ on $adv_ex_json (jq $adv_ex_jq, Pi $adv_ex_py, want $adv_ex_want)"
		fi
	done
done
# Mutation check: without the prefix clause, repair_site_filter calls the
# dev-plan drift row an excuse, so the table above can fail.
adv_ex_mutant="$(adv_extract_filter "$SKILL_MD" repair_site_filter | sed 's/ and ((.summary | type) == "string") and (.summary | startswith("Excuse:"))//')"
if [[ "$(adv_excuse_verdict "$adv_ex_mutant" '{"category":"Documentation","severity":"Important","summary":"dev-plan drift"}')" == true ]]; then
	pass "control: repair_site_filter without the Excuse: clause treats dev-plan drift as an excuse"
else
	fail "control: the excuse table no longer distinguishes the Excuse: clause"
fi

# adv_deep_review_gate <deep-review SKILL.md> <dir> [mutate]: run that
# mirror's documented set-aside and reconcile commands over <dir>/findings.jsonl
# into <dir>/reconciled.json, deep-review's documented output. `mutate` drops
# the set-aside, as a control.
adv_deep_review_gate() {
	local dr_md="$1" dir="$2" mutate="${3:-}" block keep_pat aside_pat
	keep_pat='select($advice_filter | not)'
	aside_pat="select('\"\$advice_filter\"')"
	block="$(adv_extract_block "$dr_md" "$ADV_DEEP_REVIEW_ANCHOR")"
	if [[ "$block" != *'advice_filter='* || "$block" != *"$keep_pat"* || "$block" != *"$aside_pat"* ]]; then
		fail "${dr_md#"$ROOT_DIR"/}: could not extract deep-review's set-aside commands"
		return 1
	fi
	if [[ -n "$mutate" ]]; then
		block="${block//"$keep_pat"/select(true)}"
		block="${block//"$aside_pat"/select(false)}"
	fi
	block="${block//\"\$SKILL_DIR\"/\"${dr_md%/SKILL.md}\"}"
	(cd "$dir" && eval "$block") >"$dir/reconciled.json"
}
# adv_gate2_envelope <reconciled.json> <slot> <out>: the gate-2 envelope each
# mirror's conductor stamps from deep-review's returned findings.
adv_gate2_envelope() {
	jq --arg gate "$2" '{gate: $gate, status: (if (.findings | length) == 0 then "approve" else "needs-attention" end), findings: .findings}' \
		"$1" >"$3"
}

assert_split_pipeline_for() {
	local file="$1" label="$2" dr_md="$3" dir rc split_block mut slot slot_var
	dir="$ADV_WORK/$label"
	dir="${dir// /-}"
	mkdir -p "$dir/repo/.deep-review/lenses/adv" "$dir/dr"
	# Gate 2's slot is the envelope file this mirror's paths block declares and
	# its status table reads, so Codex runs as deep-review-gated.
	read -r slot_var slot < <(sed -n 's/^\(envelope_deep_review[a-z_]*\)="\$gate_out_dir\/\(.*\)\.envelope\.json"$/\1 \2/p' "$file" | head -1) || true
	if [[ -n "$slot" ]] && grep -q -F -- "status-row \"\$(gauntlet_status_copy \"\$$slot_var\")\"" "$file"; then
		pass "$label: gate 2's slot is $slot, and the status table reads it"
	else
		fail "$label: could not resolve gate 2's documented slot (var '$slot_var', slot '$slot')"
		return
	fi
	git -C "$dir/repo" init -q
	{
		printf '%s\n' '{"type":"start","units":["x.py"]}' '{"type":"progress","unit":"x.py"}'
		printf '%s\n' '{"type":"finding","file":"x.py","line":3,"category":"Documentation","severity":"Minor","summary":"Decision candidate: chose a dict"}'
		printf '%s\n' '{"type":"finding","file":"x.py","line":3,"category":"Documentation","severity":"Important","summary":"Excuse: temporary hack"}'
		printf '%s\n' '{"type":"finding","file":"y.py","line":5,"category":"Documentation","severity":"Minor","summary":"stale name in comment"}'
		printf '%s\n' '{"type":"done","status":"completed"}'
	} >"$dir/repo/.deep-review/lenses/adv/documentation.1.jsonl"
	bash "$ROOT_DIR/scripts/collect-lens-results.sh" --root "$dir/repo" --skill deep-review \
		--run-id adv --expected "documentation:x.py" --findings-jsonl >"$dir/dr/findings.jsonl"

	# Mutation control: without deep-review's set-aside its own reconcile
	# merges the candidate into the excuse, so the checks below would fail.
	adv_deep_review_gate "$dr_md" "$dir/dr" mutate
	if [[ "$(jq -r '[.findings[] | select(.file == "x.py") | .summary] | join("|")' "$dir/dr/reconciled.json")" == "Excuse: temporary hack" ]]; then
		pass "$label: control: deep-review without the set-aside merges the same-line candidate into the excuse"
	else
		fail "$label: control: the fixture no longer makes deep-review's reconcile merge the pair"
	fi

	# Gate 2 consumes deep-review's own reconciled findings.
	adv_deep_review_gate "$dr_md" "$dir/dr" || fail "$label: deep-review's documented set-aside commands failed"
	if [[ "$(jq -r '[.findings[] | select(.file == "x.py") | .summary] | sort | join("|")' "$dir/dr/reconciled.json")" == "Decision candidate: chose a dict|Excuse: temporary hack" &&
	"$(jq '.summary.merged + .summary.unique == (.findings | length) and .summary.raw == 3' "$dir/dr/reconciled.json")" == "true" ]]; then
		pass "$label: deep-review keeps a same-line excuse and candidate as two findings, with consistent counts"
	else
		fail "$label: deep-review's reconcile merged the pair or miscounted: $(jq -c '[.summary, [.findings[].summary]]' "$dir/dr/reconciled.json")"
	fi
	# A failing reconciler fails the documented pipeline; the control without
	# pipefail shows the trailing jq would otherwise exit 0.
	local stub="$dir/failing-reconciler.sh" fail_block rc_with rc_without
	printf '#!/bin/sh\ncat >/dev/null\nexit 2\n' >"$stub"
	chmod +x "$stub"
	fail_block="$(adv_extract_block "$dr_md" "$ADV_DEEP_REVIEW_ANCHOR" | sed -E "s#\"\\\$(SKILL_DIR|\\{CLAUDE_PLUGIN_ROOT\\})\"[^ ]*/reconcile-findings\.sh#$stub#")"
	rc_with=0 rc_without=0
	# This script runs with pipefail; clear it so only the documented block sets it.
	(cd "$dir/dr" && set +o pipefail && eval "$fail_block") >/dev/null 2>&1 || rc_with=$?
	(cd "$dir/dr" && set +o pipefail && eval "$(sed '/^ *set -o pipefail$/d' <<<"$fail_block")") >/dev/null 2>&1 || rc_without=$?
	if [[ "$fail_block" == *"$stub"* && "$rc_with" == 2 && "$rc_without" == 0 ]]; then
		pass "$label: deep-review's documented pipeline exits 2 when the reconciler fails (0 without pipefail)"
	else
		fail "$label: a reconciler failure did not fail deep-review's pipeline (rc $rc_with, without pipefail $rc_without)"
	fi
	if [[ "$(adv_extract_block "$dr_md" "$ADV_DEEP_REVIEW_ANCHOR" | grep -c -E '> *[^ &|]+\.jsonl')" == 0 ]]; then
		pass "$label: deep-review's set-aside writes no split file into the checkout"
	else
		fail "$label: deep-review's set-aside redirects into a split file"
	fi

	adv_gate2_envelope "$dir/dr/reconciled.json" "$slot" "$dir/$slot.envelope.json"
	jq -n '{gate: "codex-adversarial", status: "approve", findings: []}' >"$dir/codex-adversarial.envelope.json"
	jq -n '{gate: "security-review", status: "skipped", findings: [{file: "s.py", line: 1, category: "Documentation", severity: "Minor", summary: "Decision candidate: only advice"}]}' \
		>"$dir/security-review.envelope.json"
	# Cached auto_fix proposals. At x.py:3, the advice one and an actionable
	# Minor one that route would otherwise attach to the same-line Important
	# excuse. At y.py:5, only an advice one, beside an actionable Minor finding
	# that repair_site_filter leaves alone, so only the advice filter keeps it
	# off that finding.
	jq -n '{gate: "deep-review", status: "needs-attention", findings: [
		{file: "x.py", line: 3, category: "Documentation", severity: "Minor", summary: "Decision candidate: chose a dict", auto_fix: {kind: "docstring_typo", before: "# chose a dict", after: "", scope: "line"}},
		{file: "x.py", line: 3, category: "Documentation", severity: "Minor", summary: "typo in comment", auto_fix: {kind: "docstring_typo", before: "# temporary hack", after: "", scope: "line"}},
		{file: "y.py", line: 5, category: "Documentation", severity: "Minor", summary: "Decision candidate: chose y", auto_fix: {kind: "docstring_typo", before: "# chose y", after: "", scope: "line"}}]}' \
		>"$dir/proposal.envelope.json"
	for gate_name in "$slot" codex-adversarial security-review proposal; do
		rc=0
		"$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" normalize --gate "$gate_name" \
			--autofix-cache "$dir/autofix-cache.jsonl" "$dir/$gate_name.envelope.json" \
			>"$dir/$gate_name.normalized.jsonl" 2>/dev/null || rc=$?
		[[ "$rc" -eq 0 || "$rc" -eq 4 ]] || fail "$label: normalize $gate_name exited $rc"
	done
	rm -f "$dir/proposal.normalized.jsonl"

	# The split and reconcile run as documented.
	split_block="$(adv_extract_block "$file" "$ADV_SPLIT_ANCHOR")"
	if ! (gate_out_dir="$dir" && eval "$split_block") >"$dir/split-stdout.txt"; then
		fail "$label: the documented split block failed"
	fi

	if [[ "$(jq -r '[.findings[] | .summary] | join("|")' "$dir/reconciled.json")" == "Excuse: temporary hack|stale name in comment" &&
	"$(jq -r '.summary' "$dir/advice.tool-out.json" | sort | tr '\n' '|')" == "Decision candidate: chose a dict|Decision candidate: only advice|" ]]; then
		pass "$label: a same-line excuse stays actionable through collector dedup and both reconciles, and the candidate is advice"
	else
		fail "$label: same-line excuse/candidate pair did not survive every merge step"
	fi
	if [[ "$(jq -r '.lens' "$dir/findings.jsonl" | sort -u | tr '\n' '|')" == "$slot|" ]]; then
		pass "$label: gate 2's envelope feeds the split under its slot name"
	else
		fail "$label: gate 2's findings did not reach findings.jsonl"
	fi

	if grep -q -F -- '--autofix-cache "$gate_out_dir/autofix-cache-actionable.tool-out.json"' "$file"; then
		pass "$label: route reads the advice-free auto_fix cache"
	else
		fail "$label: route does not read autofix-cache-actionable.tool-out.json"
	fi
	"$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" route \
		--autofix-cache "$dir/autofix-cache-actionable.tool-out.json" "$dir/reconciled.json" >"$dir/route.json" 2>/dev/null
	if [[ "$(jq '[.substantive_findings[], .trivial_envelope.findings[] | select(has("auto_fix"))] | length' "$dir/route.json")" == "0" &&
	"$(jq '.substantive_findings | length' "$dir/route.json")" == "2" ]]; then
		pass "$label: no cached advice or excuse-site proposal attaches to a routed finding"
	else
		fail "$label: a cached auto_fix proposal reached a routed finding"
	fi
	# Mutation check: a cache that keeps only repair_site_filter lets the y.py:5
	# advice proposal reach route, which the check above must then catch.
	mut="$dir-cache-mutant"
	mkdir -p "$mut"
	cp "$dir"/*.normalized.jsonl "$dir/autofix-cache.jsonl" "$mut/"
	(gate_out_dir="$mut" && eval "${split_block//select((\$advice_filter | not) and (\$repair_site_filter))/select(\$repair_site_filter)}") >/dev/null
	"$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" route \
		--autofix-cache "$mut/autofix-cache-actionable.tool-out.json" "$mut/reconciled.json" >"$mut/route.json" 2>/dev/null
	if [[ "$(jq '[.substantive_findings[], .trivial_envelope.findings[] | select(has("auto_fix"))] | length' "$mut/route.json")" != "0" ]]; then
		pass "$label: control: a cache without the advice filter attaches the advice proposal, so the check above can fail"
	else
		fail "$label: control: the cache fixture no longer distinguishes the advice filter from repair_site_filter"
	fi

	# shellcheck disable=SC2034  # read by the eval'd gauntlet_status_copy
	local gate_out_dir="$dir" copy row drop link
	# shellcheck source=/dev/null
	. "$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh"
	eval "$(adv_extract_status_copy "$file")"
	for gate_name in "$slot" codex-adversarial security-review; do
		copy="$(gauntlet_status_copy "$dir/$gate_name.envelope.json")"
		row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$copy" | cut -f2,4)"
		case "$gate_name:$row" in
		"$slot":"needs-attention"$'\t'2 | codex-adversarial:approve$'\t'0 | security-review:skipped$'\t'0)
			pass "$label: $gate_name status row counts only actionable findings ($row)"
			;;
		*) fail "$label: $gate_name status row is '$row'" ;;
		esac
	done
	# Control: a handoff that stops forwarding deep-review's findings into
	# gate 2's slot, rerun through normalize and the split, leaves that slot's
	# row without them, so the row check above can fail.
	drop="$dir-dropped"
	mkdir -p "$drop"
	cp "$dir"/*.normalized.jsonl "$dir/autofix-cache.jsonl" "$drop/"
	jq '.findings = []' "$dir/$slot.envelope.json" >"$drop/$slot.envelope.json"
	"$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" normalize --gate "$slot" \
		--autofix-cache "$drop/autofix-cache.jsonl" "$drop/$slot.envelope.json" >"$drop/$slot.normalized.jsonl" 2>/dev/null || true
	(gate_out_dir="$drop" && eval "$split_block") >/dev/null
	gate_out_dir="$drop"
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$drop/$slot.envelope.json")" | cut -f2,4)"
	gate_out_dir="$dir"
	if [[ "$row" != "needs-attention"$'\t'2 ]]; then
		pass "$label: control: gate 2's slot without deep-review's findings fails the row check ($row)"
	else
		fail "$label: control: the gate-2 row check passes without deep-review's findings"
	fi
	# A symlinked auto_fix cache is refused before the split reads it.
	link="$dir-cache-link"
	mkdir -p "$link"
	cp "$dir"/*.normalized.jsonl "$link/"
	ln -s "$dir/autofix-cache.jsonl" "$link/autofix-cache.jsonl"
	# shellcheck disable=SC2034  # read by the eval'd split block
	if ! (gate_out_dir="$link" && eval "$split_block") >/dev/null 2>&1 && [[ ! -e "$link/autofix-cache-actionable.tool-out.json" ]]; then
		pass "$label: the split refuses a symlinked autofix-cache.jsonl before reading it"
	else
		fail "$label: the split read a symlinked autofix-cache.jsonl"
	fi
	jq -n '{gate: "advice-only", status: "needs-attention", findings: [{category: "Documentation", severity: "Minor", summary: "Decision candidate: x"}]}' \
		>"$dir/advice-only.envelope.json"
	"$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" normalize --gate advice-only \
		--autofix-cache "$dir/advice-only-cache.jsonl" "$dir/advice-only.envelope.json" >"$dir/advice-only.normalized.jsonl"
	if [[ -s "$dir/advice-only.normalized.jsonl" ]] && ! grep -q -F '"advice-only"' "$dir/findings.jsonl"; then
		pass "$label: the advice-only slot has normalized rows and none reached findings.jsonl"
	else
		fail "$label: the advice-only fixture does not show the advice split removing its rows"
	fi
	copy="$(gauntlet_status_copy "$dir/advice-only.envelope.json")"
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$copy" | cut -f2,4)"
	if [[ "$row" == "approve"$'\t'0 ]]; then
		pass "$label: an advice-only gate shows approve with zero findings"
	else
		fail "$label: advice-only gate row is '$row'"
	fi
	# Advice beside an incomplete deep-review lens is not a clean review.
	jq '.degraded_reason = "incomplete lens: logic"' "$dir/advice-only.envelope.json" >"$dir/advice-degraded.envelope.json"
	cp "$dir/advice-only.normalized.jsonl" "$dir/advice-degraded.normalized.jsonl"
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$dir/advice-degraded.envelope.json")" | cut -f2,4,5)"
	if [[ "$row" == "error"$'\t'0$'\t'"incomplete lens: logic" ]]; then
		pass "$label: an advice-only gate with an incomplete lens shows an error row"
	else
		fail "$label: an advice-only gate with an incomplete lens shows '$row'"
	fi
	# An incomplete lens fails the row whatever the gate returned: no findings,
	# or actionable findings that did reach findings.jsonl.
	jq -n '{gate: "zero-degraded", status: "approve", findings: [], degraded_reason: "incomplete lens: logic"}' \
		>"$dir/zero-degraded.envelope.json"
	jq -n '{gate: "zero-clean", status: "approve", findings: [], degraded_reason: null}' >"$dir/zero-clean.envelope.json"
	local degraded="$dir-actionable-degraded"
	mkdir -p "$degraded"
	cp "$dir/findings.jsonl" "$degraded/"
	jq '.degraded_reason = "incomplete lens: logic"' "$dir/$slot.envelope.json" >"$degraded/$slot.envelope.json"
	local rows_ok=1
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$dir/zero-degraded.envelope.json")" | cut -f2,4)"
	[[ "$row" == "error"$'\t'0 ]] || rows_ok=0
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$dir/zero-clean.envelope.json")" | cut -f2,4)"
	[[ "$row" == "approve"$'\t'0 ]] || rows_ok=0
	# shellcheck disable=SC2034  # read by the eval'd gauntlet_status_copy
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gate_out_dir="$degraded" && gauntlet_status_copy "$degraded/$slot.envelope.json")" | cut -f2,4)"
	[[ "$row" == "error"$'\t'2 ]] || rows_ok=0
	if ((rows_ok)); then
		pass "$label: an incomplete lens shows an error row with zero or actionable findings; a clean zero-finding gate shows approve"
	else
		fail "$label: an incomplete lens did not fail its row, or a clean zero-finding gate did not approve (last row '$row')"
	fi
	eval "$(adv_extract_status_copy "$file" | sed 's/\.degraded_reason != null and/false and/')"
	local mutant_rows=""
	for copy in "$dir/advice-degraded.envelope.json" "$dir/zero-degraded.envelope.json"; do
		mutant_rows+="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$copy")" | cut -f2) "
	done
	if [[ "$mutant_rows" == "approve approve " ]]; then
		pass "$label: control: without the degraded_reason check the incomplete-lens envelopes show approve"
	else
		fail "$label: control: the incomplete-lens fixtures no longer distinguish the check ($mutant_rows)"
	fi
	eval "$(adv_extract_status_copy "$file")"
	# A findings envelope whose slot was never normalized fails closed.
	jq -n '{gate: "unnormalized", status: "needs-attention", findings: [{file: "u.py", line: 1, category: "Logic", severity: "Important", summary: "real bug"}]}' \
		>"$dir/unnormalized.envelope.json"
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$dir/unnormalized.envelope.json")" | cut -f2,4,5)"
	if [[ "$row" == "error"$'\t'0$'\t'"normalized findings missing" ]]; then
		pass "$label: a findings envelope without normalized rows shows an error row"
	else
		fail "$label: a findings envelope without normalized rows shows '$row'"
	fi
	eval "$(adv_extract_status_copy "$file" | sed 's/(\$normalized | length) == 0/false/')"
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$(gauntlet_status_copy "$dir/unnormalized.envelope.json")" | cut -f2)"
	if [[ "$row" == "approve" ]]; then
		pass "$label: control: without the normalized-rows check the same envelope shows approve"
	else
		fail "$label: control: the unnormalized fixture no longer distinguishes the check ($row)"
	fi
	eval "$(adv_extract_status_copy "$file")"
	printf 'not json' >"$dir/broken.envelope.json"
	if [[ "$(gauntlet_status_copy "$dir/broken.envelope.json")" == "$dir/broken.envelope.json" ]]; then
		pass "$label: an unreadable envelope falls back to its original path"
	else
		fail "$label: an unreadable envelope did not fall back to its original path"
	fi
	printf 'outside\n' >"$dir/outside.txt"
	ln -s "$dir/outside.txt" "$dir/linked.status.tool-out.json"
	jq -n '{gate: "linked", status: "approve", findings: []}' >"$dir/linked.envelope.json"
	copy="$(gauntlet_status_copy "$dir/linked.envelope.json" 2>/dev/null)" || true
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$copy" 2>/dev/null </dev/null | cut -f2)"
	if [[ "$(cat "$dir/outside.txt")" == "outside" && "$row" == "error" ]]; then
		pass "$label: a symlinked status copy is refused unwritten and shows an error row"
	else
		fail "$label: a symlinked status copy was written through or not shown as error (row '$row')"
	fi
	jq -n '{gate: "source", status: "approve", findings: []}' >"$dir/source-target.json"
	ln -s "$dir/source-target.json" "$dir/source.envelope.json"
	copy="$(gauntlet_status_copy "$dir/source.envelope.json" 2>/dev/null)" || true
	row="$("$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/run-gate.sh" status-row "$copy" 2>/dev/null </dev/null | cut -f2)"
	if [[ "$copy" == "$dir/source.envelope.json" && ! -e "$dir/source.status.tool-out.json" && "$row" == "error" ]]; then
		pass "$label: a symlinked original envelope is never read into a copy and shows an error row"
	else
		fail "$label: a symlinked original envelope was read into a status copy (copy '$copy', row '$row')"
	fi
	unset -f gauntlet_status_copy
}
# Every round file the split and status-copy blocks write must be a name the
# ledger already treats as runtime-owned, or --prepare-round refuses to clear
# a round that ran the split. The names come from each mirror's own blocks.
assert_split_files_ledger_owned_for() {
	local file="$1" label="$2" base stem names name
	base="$(mktemp -d)"
	base="$(cd "$base" && pwd -P)"
	git init -q "$base"
	mkdir -p "$base/.gauntlet"
	stem="$base/.gauntlet/ledger-claude-x"
	mkdir -p "$stem/round-1"
	printf '%s\n' '{"loop_counter":0,"cap":10,"k":2,"rounds":[]}' >"$stem.json"
	names="$({
		adv_extract_block "$file" "$ADV_SPLIT_ANCHOR"
		adv_extract_status_copy "$file"
	} | grep -o '"\$gate_out_dir/[^"]*"' | sed 's/^"\$gate_out_dir\///; s/"$//; s/\$name/deep-review/' |
		grep -v -e '^\*' -e '\$' | sort -u)"
	if [[ "$names" != *findings-pooled* || "$names" != *advice* || "$names" != *status* ]]; then
		fail "$label: could not extract the split and status-copy round file names"
		rm -rf "$base"
		return
	fi
	while IFS= read -r name; do
		printf '{}\n' >"$stem/round-1/$name"
	done <<<"$names"
	if (cd "$base" && "$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/convergence-ledger.sh" \
		--prepare-round 1 --ledger "$stem.json") >/dev/null 2>&1 &&
		[[ -z "$(find "$stem/round-1" -mindepth 1 ! -name open-guardrail8.base.jsonl -print -quit)" ]]; then
		pass "$label: --prepare-round clears every round file the split and status copy write"
	else
		fail "$label: --prepare-round refused a round holding the split's files: $(tr '\n' ' ' <<<"$names")"
	fi
	rm -rf "$base"
}
assert_split_files_ledger_owned_for "$SKILL_MD" "Claude mirror"
assert_split_files_ledger_owned_for "$CODEX_SKILL_MD" "Codex mirror"

export CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein"
export SKILL_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet"
assert_split_pipeline_for "$SKILL_MD" "Claude mirror" "$DEEP_REVIEW_MD"
assert_split_pipeline_for "$CODEX_SKILL_MD" "Codex mirror" "$CODEX_DEEP_REVIEW_MD"
rm -rf "$ADV_WORK"

assert_grep_i "$SKILL_MD" 'seam still moving' \
	"Claude mirror: documents the conductor-side seam tripwire"
assert_grep_i "$CODEX_SKILL_MD" 'seam still moving' \
	"Codex mirror: documents the conductor-side seam tripwire"

for design_delta_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	if [[ "$design_delta_md" == "$SKILL_MD" ]]; then
		design_delta_label="Claude mirror"
	else
		design_delta_label="Codex mirror"
	fi
	assert_grep_fixed "$design_delta_md" 'design_deltas' \
		"$design_delta_label: fixer schema includes design_deltas"
	assert_grep_fixed "$design_delta_md" 'lib/resolve-plan.sh' \
		"$design_delta_label: terminal sink references resolve-plan.sh"
	assert_grep_fixed "$design_delta_md" 'lib/write-design-deltas.sh' \
		"$design_delta_label: terminal sink references write-design-deltas.sh"
done

assert_grep_fixed "$CODEX_SKILL_MD" 'PLAN_PATH="${PLAN_PATH:-}"' \
	"Codex mirror: terminal sink carries the parsed --plan value"
assert_grep_fixed "$CODEX_SKILL_MD" 'HEAD_OID="${round_head:-${resolved_head_oid:-}}"' \
	"Codex mirror: terminal sink carries the reviewed head"
assert_grep_fixed "$CODEX_SKILL_MD" 'branch_name="${canonical_target#branch:}"' \
	"Codex mirror: terminal sink derives an explicit branch from the review target"
assert_block_fixed "$CODEX_SKILL_MD" $'range_base="${branch_name%%..*}"\n\t\t\trange_head="${branch_name##*..}"' \
	"Codex mirror: terminal sink splits two-dot branch ranges"
assert_block_fixed "$CODEX_SKILL_MD" $'range_base="${branch_name%%...*}"\n\t\t\trange_head="${branch_name##*...}"' \
	"Codex mirror: terminal sink splits three-dot branch ranges"
assert_grep_fixed "$CODEX_SKILL_MD" 'gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_head}^{commit}"' \
	"Codex mirror: range head resolution guards revision options"
assert_grep_fixed "$CODEX_SKILL_MD" 'BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_base}^{commit}"' \
	"Codex mirror: two-dot ranges use the resolved left endpoint"
assert_grep_fixed "$CODEX_SKILL_MD" 'gauntlet_clean_git -C "$REPO_ROOT" merge-base --end-of-options "$range_base" "$range_head"' \
	"Codex mirror: merge-base guards revision options"
assert_grep_fixed "$CODEX_SKILL_MD" '[[ "$branch_name" == HEAD ]] && branch_name="$(gauntlet_clean_git -C "$REPO_ROOT" symbolic-ref --quiet --short HEAD' \
	"Codex mirror: literal HEAD maps to the current branch for slug narrowing"
assert_grep_fixed "$CODEX_SKILL_MD" 'pr_json="$(gh pr view "$pr_number" --json baseRefOid,headRefOid,headRefName' \
	"Codex mirror: terminal sink resolves the PR endpoints"
assert_grep_fixed "$CODEX_SKILL_MD" 'BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" merge-base --end-of-options "$pr_base_oid" "$HEAD_OID"' \
	"Codex mirror: terminal sink converts the PR base tip to a merge base"
assert_grep_fixed "$CODEX_SKILL_MD" '**Reviewed-base contract.**' \
	"Codex mirror: contract states the single base-OID invariant before implementation"
assert_grep_fixed "$CODEX_SKILL_MD" 'resolved_base_oid="$(gauntlet_clean_git -C "$repo_root" merge-base --end-of-options "$pr_base_oid" "$resolved_head_oid"' \
	"Codex mirror: initial PR scope persists the merge base"
assert_grep_fixed "$CODEX_SKILL_MD" '--head "$resolver_head"' \
	"Codex mirror: plan resolution diffs the reviewed head"
assert_grep_fixed "$CODEX_SKILL_MD" 'if [[ "$collection_complete" != true ]]; then' \
	"Codex mirror: incomplete selected-report collection cannot become a known empty array"
assert_grep_fixed "$CODEX_SKILL_MD" 'quick_scoped_target="${canonical_target}:quick-scope:${quick_scope_digest}"' \
	"Codex mirror: quick startup keys generations by immutable reviewed scope"
assert_grep_fixed "$CODEX_SKILL_MD" '--bind-review-scope --ledger "$legacy_ledger_path"' \
	"Codex mirror: quick startup binds a pre-scope legacy ledger once"
assert_grep_fixed "$CODEX_SKILL_MD" 'quick-mode ledger generation has an invalid review scope; stopping before gates' \
	"Codex mirror: quick startup validates the selected generation scope"
assert_grep_fixed "$CODEX_SKILL_MD" 'non-regular fixer report skipped' \
	"Codex mirror: an existing wrong-type fixer report makes collection incomplete"
assert_grep_fixed "$SKILL_MD" 'non-regular fixer report skipped' \
	"Claude mirror: an existing wrong-type fixer report makes collection incomplete"
assert_grep_fixed "$CODEX_SKILL_MD" 'using sidecar' \
	"Codex mirror: plan resolution failures degrade to the sidecar"
assert_grep_fixed "$CODEX_SKILL_MD" 'run_design_delta_sink || true' \
	"Codex mirror: terminal sink cannot replace the terminal status"
assert_grep_fixed "$CODEX_SKILL_MD" 'design delta sink needs canonical_target, ledger_path and run_dir; skipping' \
	"Codex mirror: sink skips instead of writing to the filesystem root when its inputs are unset"
assert_grep_fixed "$CODEX_SKILL_MD" 'round_count="$(jq -er '\''.rounds | select(type == "array") | length'\'' "$ledger_path" 2>/dev/null || true)"' \
	"Codex mirror: sink derives its round count from the ledger"
assert_grep_fixed "$CODEX_SKILL_MD" 'ledger round count is not an integer; continuing terminal handoff' \
	"Codex mirror: malformed round counts fail closed"
assert_grep_fixed "$CODEX_SKILL_MD" 'first_report_n="$design_delta_quick_round"' \
	"Codex mirror: quick mode consumes only its prepared report"
assert_grep_fixed "$CODEX_SKILL_MD" 'quick_report_digest="$(gc_sha1 <"$report")"' \
	"Codex mirror: quick identity hashes the exact persisted fixer-report bytes"
assert_grep_fixed "$CODEX_SKILL_MD" 'section_run_id="${run_id}-quick-${quick_report_digest:0:12}"' \
	"Codex mirror: each distinct quick report owns a content-addressed section identity"
assert_grep_fixed "$CODEX_SKILL_MD" 'report="$run_dir/round-$round_i/fixer-report.json"' \
	"Codex mirror: sink enumerates rounds from the ledger"
assert_not_grep "$CODEX_SKILL_MD" 'for report in "\$run_dir"/round-\*' \
	"Codex mirror: sink never globs round directories (stale rounds would leak deltas)"
assert_grep_fixed "$CODEX_SKILL_MD" 'state_dir="$(dirname "$ledger_path")"' \
	"Codex mirror: sink keeps working files beside the ledger"
assert_grep_fixed "$CODEX_SKILL_MD" 'run_deltas_file="$(design_delta_private_temp "$state_dir/.design-delta-array.XXXXXX")"' \
	"Codex mirror: sink creates a private delta-array inode"
assert_grep_fixed "$CODEX_SKILL_MD" 'delta_items_file="$(design_delta_private_temp "$state_dir/.design-delta-items.XXXXXX")"' \
	"Codex mirror: sink creates a private delta-items inode"
assert_grep_fixed "$CODEX_SKILL_MD" 'resolution_file="$(design_delta_private_temp "$state_dir/.design-delta-resolution.XXXXXX")"' \
	"Codex mirror: sink creates a private resolution inode"
assert_grep_fixed "$CODEX_SKILL_MD" '. "$SKILL_DIR"/lib/state-path-guard.sh' \
	"Codex mirror: sink loads the single state-path policy"
assert_grep_fixed "$CODEX_SKILL_MD" 'for guarded in "$state_dir" "$ledger_path" "$run_dir"; do' \
	"Codex mirror: sink guards its ledger and run directory before input validation"
assert_grep_fixed "$CODEX_SKILL_MD" 'design_delta_single_link_file "$resolution_file"' \
	"Codex mirror: sink enforces single-link ownership at working-file write sites"
assert_grep_fixed "$CODEX_SKILL_MD" 'target_key="$(printf '\''%s'\'' "$(basename "${ledger_path%.json}")" | gc_sha1)"' \
	"Codex mirror: sink evidence names use a bounded digest of the ledger stem"
assert_grep_fixed "$CODEX_SKILL_MD" '[[ ! -f "$ledger_path" || ! -r "$ledger_path" ]]' \
	"Codex mirror: sink requires a readable regular ledger before jq reads"
assert_grep_fixed "$CODEX_SKILL_MD" '[[ ! -d "$run_dir" || ! -r "$run_dir" || ! -x "$run_dir" ]]' \
	"Codex mirror: sink requires readable searchable directory run state"
assert_grep_fixed "$CODEX_SKILL_MD" 'design delta state path refused; continuing terminal handoff' \
	"Codex mirror: state-path warning uses the canonical sink wording"
assert_grep_fixed "$CODEX_SKILL_MD" 'design delta scope path refused; continuing terminal handoff' \
	"Codex mirror: scope-path warning uses the canonical sink wording"
assert_grep_fixed "$CODEX_SKILL_MD" 'gauntlet_assert_no_symlink "$report" design-delta-sink' \
	"Codex mirror: sink guards each fixer report before reading it"
assert_grep_fixed "$CODEX_SKILL_MD" 'ledger_run_id="$(jq -r '\''.run_id // empty'\'' "$ledger_path"' \
	"Codex mirror: sink reads the stable run id stored by ledger initialization"
assert_grep_fixed "$CODEX_SKILL_MD" 'run_id="codex-${ledger_run_id:0:12}"' \
	"Codex mirror: sink derives its section identity from the stable ledger run id"
assert_grep_fixed "$CODEX_SKILL_MD" 'cannot derive a design delta run id; skipping' \
	"Codex mirror: run-id warning uses the canonical sink wording"
assert_grep_fixed "$CODEX_SKILL_MD" 'HEAD_OID="$(jq -r '\''.review_scope.head_oid'\'' "$ledger_path")"' \
	"Codex mirror: terminal resume restores the reviewed head directly from the ledger"
assert_grep_fixed "$CODEX_SKILL_MD" 'first_round:(.rounds[0] // null)' \
	"Codex mirror: legacy ledgers use an append-stable first-round projection"
assert_grep_fixed "$CODEX_SKILL_MD" 'scope_file="$state_dir/design-deltas-$target_key-$run_id.scope.json"' \
	"Codex mirror: reviewed scope is persisted per ledger run"
assert_grep_fixed "$CODEX_SKILL_MD" 'BASE_OID="$(jq -r '\''.base_oid'\'' "$scope_file")"' \
	"Codex mirror: resume reloads the immutable reviewed base from persisted scope"
assert_not_grep "$CODEX_SKILL_MD" 'run_id=.*\. "\$SKILL_DIR"/lib/gauntlet-common\.sh;' \
	"Codex mirror: run-id derivation does not re-source gauntlet-common.sh"
assert_grep_fixed "$CODEX_SKILL_MD" 'Run this step after every terminal ledger decision, after the prepared quick-mode round, and after a seam-tripwire escalation, which has no ledger token.' \
	"Codex mirror: terminal sink intro includes the seam-tripwire trigger"
assert_grep_fixed "$CODEX_SKILL_MD" 'set `design_delta_sidecar_reason="seam-tripwire escalation is sidecar-only"`. Then run the terminal design delta sink so recorded deltas reach only the sidecar, run the terminal report step when `--report` was passed, and then stop and escalate to the operator the way Guardrail 1' \
	"Codex mirror: seam-tripwire handback is sidecar-only, renders requested reports, and follows the structural halt"
assert_grep_fixed "$CODEX_SKILL_MD" '[[ -n "${design_delta_sidecar_reason:-}" ]]' \
	"Codex mirror: seam-tripwire mode forces the sink away from tracked plans"
assert_grep_fixed "$CODEX_SKILL_MD" 'writer_args+=(--sidecar-only "$design_delta_sidecar_reason")' \
	"Codex mirror: seam-tripwire mode delegates sidecar policy to the writer"
assert_not_grep "$CODEX_SKILL_MD" '{status:"none",plan:"",reason:"seam-tripwire escalation is sidecar-only"}' \
	"Codex mirror: sink does not forge a resolver result for sidecar-only mode"
assert_grep_fixed "$CODEX_SKILL_MD" 'design_delta_write_path_is_untracked() {' \
	"Codex mirror: sink defines one trackedness helper inside the executable fence"
assert_grep_fixed "$CODEX_SKILL_MD" 'gauntlet_state_path_writable "$target" design-delta-sink file "$REPO_ROOT" || rc=$?' \
	"Codex mirror: the sink write helper delegates to state-path-guard.sh's one writable predicate"
assert_grep_fixed "$CODEX_SKILL_MD" '[[ -f "$1" && ! -L "$1" ]] && design_delta_write_path_is_untracked "$1"' \
	"Codex mirror: the sink write predicate refuses non-regular targets"
assert_grep_fixed "$CODEX_SKILL_MD" 'gauntlet_state_path_writable "$target" design-delta-sink file "$REPO_ROOT"' \
	"Codex mirror: trackedness checks scrub caller Git repository and index overrides"
assert_grep_fixed "$CODEX_SKILL_MD" '! : >"$delta_items_file" || ! : >"$run_deltas_file" || ! : >"$resolution_file"; then' \
	"Codex mirror: sink resets every proven-untracked ledger-adjacent working file as one precondition"
assert_grep_fixed "$CODEX_SKILL_MD" 'cannot initialize design delta collection; continuing terminal handoff' \
	"Codex mirror: reset failure warns before returning"
assert_grep_fixed "$CODEX_SKILL_MD" '(.path | type == "string") and (.reason | type == "string")' \
	"Codex mirror: sink consumer validates the stable result envelope"
assert_grep_fixed "$CODEX_SKILL_MD" '(.sink | IN("none", "plan", "sidecar", "dropped"))' \
	"Codex mirror: sink consumer accepts the distinct dropped result"
assert_grep_fixed "$CODEX_SKILL_MD" 'Design deltas: $delta_count dropped — $sink_reason' \
	"Codex mirror: dropped deltas report their count and reason"
assert_grep_fixed "$CODEX_SKILL_MD" 'Print `Design deltas: none` only for an empty array whose count was established successfully.' \
	"Codex mirror: none is reserved for zero deltas"
assert_grep_fixed "$CODEX_SKILL_MD" 'Every `design_deltas` field value must be a string' \
	"Codex mirror: fixer schema requires string-valued design deltas"
assert_grep_fixed "$CODEX_SKILL_MD" 'Before Guardrail 4 verification, publish the reports for both quick and full rounds through this helper' \
	"Codex mirror: conductor persists the fixer report before verification"
assert_grep_fixed "$CODEX_SKILL_MD" 'concatenates the `claimed`, `quarantined` and `design_deltas` arrays in dispatch order' \
	"Codex mirror: one merged fixer report feeds each round"
assert_grep_fixed "$CODEX_SKILL_MD" 'dispatch one follow-up fixer in the same round whose brief names the missing piece' \
	"Codex mirror: Guardrail 8 has one defined follow-up dispatch"
assert_grep_fixed "$CODEX_SKILL_MD" 'Proceed to the ledger call with only the durable tally the repository confirms' \
	"Codex mirror: incomplete Guardrail 8 work has defined ledger accounting"
assert_grep_fixed "$CODEX_SKILL_MD" 'Set `design_delta_quick_round="$round_n"` and run the terminal design delta sink before returning' \
	"Codex mirror: quick-mode fixer deltas reach the terminal sink"
assert_grep_fixed "$CODEX_SKILL_MD" 'prepare_quick_design_delta_state() {' \
	"Codex mirror: quick mode has executable ledger startup wiring"
assert_grep_fixed "$CODEX_SKILL_MD" 'reuses only an exact-scope generation, and uses plain `--init` only when that generation is absent' \
	"Codex mirror: quick startup documents the auto-chain reuse contract"
assert_grep_fixed "$CODEX_SKILL_MD" '"$SKILL_DIR"/lib/convergence-ledger.sh --init --ledger "$ledger_path" --target "$selected_target"' \
	"Codex mirror: quick startup initializes an empty ledger without force"
assert_grep_fixed "$CODEX_SKILL_MD" 'A prepared quick report is never appended to the ledger, so full mode never enumerates or re-logs it.' \
	"Codex mirror: quick reports are outside the full-mode ledger enumeration"
assert_grep_fixed "$CODEX_SKILL_MD" 'Before every create, replace, append, truncate, or delete, use one predicate that applies the state-path guard' \
	"Codex mirror: incomplete Guardrail 8 findings persist under the guarded run directory"
assert_grep_fixed "$CODEX_SKILL_MD" '`--resume` reads this file. Remove an entry only when a later fixer report supplies its contract statement, whole-space test, and mutation result and the conductor'"'"'s Guardrail 4 check passes.' \
	"Codex mirror: Guardrail 8 quarantine survives resume until verified"
assert_grep_fixed "$CODEX_SKILL_MD" 'Every subsequent round sets `--quarantine <N>` to the design-conflict queue size plus the line count still present in this file, and the terminal report names those entries' \
	"Codex mirror: every later round includes durable Guardrail 8 quarantine"
assert_grep_fixed "$CODEX_SKILL_MD" 'Set `--quarantine` on every round to the design-conflict queue size plus the number of lines still present in `$run_dir/open-guardrail8.jsonl`; `--resume` uses the same guarded file.' \
	"Codex mirror: convergence call derives quarantine from durable state"
assert_grep_fixed "$CODEX_SKILL_MD" 'Plain `--init` and `--init --force` remove the writer-owned run state inside `$run_dir` (`round-*`, `open-guardrail8.jsonl`, `seam-tripwire.json`, and the conductor'"'"'s exact `.seam-tripwire.tmp` atomic-write name) one recognized entry at a time.' \
	"Codex mirror: fresh init discards all and only recognized run-owned entries"
assert_grep_fixed "$CODEX_SKILL_MD" 'Unknown entries are preserved with a warning; symlinks and wrong file types fail non-zero.' \
	"Codex mirror: fresh init preserves user data but never retains recognized owned state"
assert_grep_fixed "$CODEX_SKILL_MD" 'Target/run-keyed `design-deltas-*.scope.json` files live beside the ledger, not inside `$run_dir`, and are intentionally retained as immutable sink evidence' \
	"Codex mirror: scope evidence retention is explicit"
assert_grep_fixed "$CODEX_SKILL_MD" 'Each rendered delta is `- Delta:` plus File, Summary, Decision, Rationale, and Cells sub-bullets whose values are JSON-quoted tokens.' \
	"Codex mirror: documents the rendered design-delta structure"
assert_grep_fixed "$CODEX_SKILL_MD" 'Values are pre-cut to a fixed budget, folded and stripped by Unicode category, cut to 500 source characters, then entity-escaped; bare URLs stay linkable.' \
	"Codex mirror: documents sanitizer order and the bare-URL residual"

codex_guardrail_quarantine_contract_present() {
	local file="$1"
	grep -Fq 'open-guardrail8.jsonl' "$file" &&
		grep -Fq 'Remove an entry only when a later fixer report supplies its contract statement, whole-space test, and mutation result' "$file" &&
		grep -Fq 'Set `--quarantine` on every round to the design-conflict queue size plus the number of lines still present' "$file"
}

guardrail_quarantine_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-quarantine-mutant.XXXXXX")"
sed 's/open-guardrail8\.jsonl/open-guardrail8-removed.jsonl/g; /Remove an entry only when/d' "$CODEX_SKILL_MD" >"$guardrail_quarantine_mutant"
if codex_guardrail_quarantine_contract_present "$guardrail_quarantine_mutant"; then
	fail "Codex mirror: mutation removing durable Guardrail 8 quarantine survived the contract pins"
else
	pass "Codex mirror: mutation removing durable Guardrail 8 quarantine is caught"
fi
rm -f "$guardrail_quarantine_mutant"

run_guardrail8_quarantine_derivation_probe() {
	local skill_md="$1" skill_dir function_file repo run_dir open_file without_state with_state
	skill_dir="${2:-${skill_md%/*}}"
	function_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-guardrail8-function.XXXXXX")"
	{
		# Substitute either harness anchor with the concrete mirror under test.
		printf '. "%s/lib/state-path-guard.sh"\n' "$skill_dir"
		sed -n '/^  derive_quarantine_count() {$/,/^  }$/p' "$skill_md" | sed 's/^  //'
	} >"$function_file"
	if [[ ! -s "$function_file" ]] || ! grep -Fq 'design_conflict_count + open_count' "$function_file"; then
		rm -f "$function_file"
		return 1
	fi
	repo="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-guardrail8-repo.XXXXXX")"
	git init -q "$repo"
	run_dir="$repo/.gauntlet/ledger-test"
	mkdir -p "$run_dir"
	open_file="$run_dir/open-guardrail8.jsonl"
	without_state="$({
		# shellcheck source=/dev/null
		# shellcheck source=/dev/null
		. "$function_file"
		# shellcheck disable=SC2034  # consumed by the extracted function
		design_conflict_count=3
		derive_quarantine_count
	})" || {
		rm -rf "$repo"
		rm -f "$function_file"
		return 1
	}
	printf '%s\n%s\n' '{"key":"a"}' '{"key":"b"}' >"$open_file"
	with_state="$({
		# shellcheck source=/dev/null
		# shellcheck source=/dev/null
		. "$function_file"
		# shellcheck disable=SC2034  # consumed by the extracted function
		design_conflict_count=3
		derive_quarantine_count
	})" || {
		rm -rf "$repo"
		rm -f "$function_file"
		return 1
	}
	rm -rf "$repo"
	rm -f "$function_file"
	[[ "$without_state" -eq 3 && "$with_state" -eq 5 ]]
}

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if run_guardrail8_quarantine_derivation_probe "$probe_skill"; then
		pass "$probe_label: executable durable Guardrail 8 derivation contributes open lines to quarantine"
	else
		fail "$probe_label: executable durable Guardrail 8 quarantine derivation"
	fi
	guardrail8_derivation_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-quarantine-derivation-mutant.XXXXXX")"
	sed 's/design_conflict_count + open_count/design_conflict_count + 0/' "$probe_skill" >"$guardrail8_derivation_mutant"
	if run_guardrail8_quarantine_derivation_probe "$guardrail8_derivation_mutant" "${probe_skill%/*}"; then
		fail "$probe_label: mutation dropping durable Guardrail 8 lines survived the executable derivation probe"
	else
		pass "$probe_label: mutation dropping durable Guardrail 8 lines is caught"
	fi
	rm -f "$guardrail8_derivation_mutant"
done

tripwire_line="$(grep -nF 'Before dispatching this round'"'"'s fixer, after reconciling' "$CODEX_SKILL_MD" | head -1 | cut -d: -f1)"
fixer_dispatch_line="$(grep -nF 'run the trivial-fix applier before dispatching the fixer subagent for the same round' "$CODEX_SKILL_MD" | head -1 | cut -d: -f1)"
if [[ -n "$tripwire_line" && -n "$fixer_dispatch_line" && "$tripwire_line" -lt "$fixer_dispatch_line" ]]; then
	pass "Codex mirror: seam tripwire runs before this round's fixer dispatch"
else
	fail "Codex mirror: seam tripwire ordering does not prevent the point-fix dispatch"
fi

seam_tripwire_contract_present() {
	local file="$1" read_line dispatch_line write_line
	grep -Fq '$run_dir/seam-tripwire.json' "$file" || return 1
	grep -Fq 'integer `round`, and `seams` as an array of objects with string `file` and `function_or_contract` fields plus boolean `redesign_dispatched`' "$file" || return 1
	grep -Fq 'There is no round-level redesign flag.' "$file" || return 1
	grep -Fq 'Only when that matching seam'"'"'s own stored `redesign_dispatched` is true' "$file" || return 1
	grep -Fq '`--resume` performs this same guarded read before dispatch' "$file" || return 1
	grep -Fq 'gauntlet_assert_no_symlink "$seam_tripwire_file" seam-tripwire || exit 1' "$file" || return 1
	read_line="$(grep -nF 'read and validate it; `--resume` performs this same guarded read before dispatch' "$file" | head -1 | cut -d: -f1)"
	dispatch_line="$(grep -nE 'trivial-fix applier.*before.*dispatching the fixer subagent' "$file" | head -1 | cut -d: -f1)"
	write_line="$(grep -nF 'After each accepted fixer round' "$file" | head -1 | cut -d: -f1)"
	[[ -n "$read_line" && -n "$dispatch_line" && -n "$write_line" && "$read_line" -lt "$dispatch_line" && "$write_line" -lt "$dispatch_line" ]]
}

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if seam_tripwire_contract_present "$probe_skill"; then
		pass "$probe_label: durable seam-tripwire state is read before dispatch and written after accepted fixer rounds"
	else
		fail "$probe_label: durable seam-tripwire state ordering or schema is incomplete"
	fi
	seam_tripwire_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-tripwire-mutant.XXXXXX")"
	sed 's/seam-tripwire\.json/seam-tripwire-removed.json/g; /After each accepted fixer round/d' "$probe_skill" >"$seam_tripwire_mutant"
	if seam_tripwire_contract_present "$seam_tripwire_mutant"; then
		fail "$probe_label: mutation removing durable seam-tripwire state survived contract pins"
	else
		pass "$probe_label: mutation removing durable seam-tripwire state is caught"
	fi
	rm -f "$seam_tripwire_mutant"
done

run_seam_tripwire_schema_probe() {
	local skill_md="$1" filter_file valid invalid
	filter_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-schema.XXXXXX")"
	awk '
	  /^  jq -e '\''$/ { capture = 1; next }
	  capture && /^  '\'' "\$seam_tripwire_file"/ { exit }
	  capture { print }
	' "$skill_md" >"$filter_file"
	if [[ ! -s "$filter_file" ]]; then
		rm -f "$filter_file"
		return 1
	fi
	valid='{"round":2,"seams":[{"file":"a.sh","function_or_contract":"writer/reader","redesign_dispatched":true}]}'
	invalid='{"round":2,"seams":[{"file":"a.sh","function_or_contract":"writer/reader","redesign_dispatched":"true"}]}'
	jq -e -f "$filter_file" >/dev/null <<<"$valid" &&
		! jq -e -f "$filter_file" >/dev/null 2>&1 <<<"$invalid" &&
		! jq -e -f "$filter_file" >/dev/null 2>&1 <<<'{"round":2,"seams":[{"function_or_contract":"writer/reader","redesign_dispatched":true}]}' &&
		! jq -e -f "$filter_file" >/dev/null 2>&1 <<<'{"round":2,"seams":[{"file":"a.sh","redesign_dispatched":true}]}'
	rc=$?
	rm -f "$filter_file"
	return "$rc"
}

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if run_seam_tripwire_schema_probe "$probe_skill"; then
		pass "$probe_label: extracted seam-tripwire schema accepts the contract and rejects a non-boolean redesign flag"
	else
		fail "$probe_label: extracted seam-tripwire schema contract"
	fi
	seam_schema_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-schema-mutant.XXXXXX")"
	sed 's/(\.redesign_dispatched | type == "boolean")/(.redesign_dispatched | type == "string")/' "$probe_skill" >"$seam_schema_mutant"
	if run_seam_tripwire_schema_probe "$seam_schema_mutant"; then
		fail "$probe_label: mutation weakening the seam-tripwire schema survived the executable probe"
	else
		pass "$probe_label: mutation weakening the seam-tripwire schema is caught"
	fi
	rm -f "$seam_schema_mutant"
done

run_seam_tripwire_action_probe() {
	local skill_md="$1" function_file state_file same_both same_file_other_key other_file_same_key empty_match empty_nonmatch second_match
	function_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-action.XXXXXX")"
	state_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-state.XXXXXX")"
	sed -n '/^seam_tripwire_action_for_finding() {$/,/^}$/p' "$skill_md" >"$function_file"
	cat >"$state_file" <<'JSON'
{"round":2,"seams":[{"file":"a.sh","function_or_contract":"parse","redesign_dispatched":true},{"file":"first.sh","function_or_contract":"first","redesign_dispatched":false},{"file":"second.sh","function_or_contract":"second","redesign_dispatched":false},{"file":"","function_or_contract":"contract-only","redesign_dispatched":true}]}
JSON
	if [[ ! -s "$function_file" ]]; then
		rm -f "$function_file" "$state_file"
		return 1
	fi
	# shellcheck source=/dev/null
	. "$function_file"
	# shellcheck disable=SC2034  # consumed by the extracted function.
	seam_tripwire_file="$state_file"
	same_both="$(seam_tripwire_action_for_finding a.sh parse)"
	same_file_other_key="$(seam_tripwire_action_for_finding a.sh other)"
	other_file_same_key="$(seam_tripwire_action_for_finding b.sh parse)"
	empty_match="$(seam_tripwire_action_for_finding '' contract-only)"
	empty_nonmatch="$(seam_tripwire_action_for_finding named.sh contract-only)"
	second_match="$(seam_tripwire_action_for_finding second.sh second)"
	rm -f "$function_file" "$state_file"
	[[ "$same_both" == escalate && "$same_file_other_key" == point-fix &&
		"$other_file_same_key" == point-fix && "$empty_match" == escalate &&
		"$empty_nonmatch" == point-fix && "$second_match" == redesign ]]
}

run_seam_tripwire_read_probe() {
	local skill_md="$1" function_file filter_file fixture_root guard_file round_value state state_file action expected rc
	function_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-read-action.XXXXXX")"
	filter_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-read-schema.XXXXXX")"
	fixture_root="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-seam-read-state.XXXXXX")"
	guard_file="${2:-${skill_md%/SKILL.md}/lib/state-path-guard.sh}"
	sed -n '/^seam_tripwire_action_for_finding() {$/,/^}$/p' "$skill_md" >"$function_file"
	awk '
	  /^  jq -e '\''$/ { capture = 1; next }
	  capture && /^  '\'' "\$seam_tripwire_file"/ { exit }
	  capture { print }
	' "$skill_md" >"$filter_file"
	if [[ ! -s "$function_file" || ! -s "$filter_file" || ! -f "$guard_file" ]]; then
		rm -rf "$fixture_root"
		rm -f "$function_file" "$filter_file"
		return 1
	fi
	# shellcheck source=/dev/null
	. "$guard_file"
	# shellcheck source=/dev/null
	. "$function_file"
	round_value=7
	for state in absent empty valid-match valid-no-match malformed wrong-schema symlink directory; do
		state_file="$fixture_root/$state.json"
		case "$state" in
		absent) ;;
		empty) : >"$state_file" ;;
		valid-match)
			printf '{"round":%s,"seams":[{"file":"a.sh","function_or_contract":"parse","redesign_dispatched":false}]}\n' "$round_value" >"$state_file"
			;;
		valid-no-match)
			printf '{"round":%s,"seams":[{"file":"b.sh","function_or_contract":"other","redesign_dispatched":true}]}\n' "$round_value" >"$state_file"
			;;
		malformed) printf '{bad json\n' >"$state_file" ;;
		wrong-schema) printf '{"round":"%s","seams":[]}\n' "$round_value" >"$state_file" ;;
		symlink)
			printf '{"round":%s,"seams":[]}\n' "$round_value" >"$fixture_root/symlink-target.json"
			ln -s "$fixture_root/symlink-target.json" "$state_file"
			;;
		directory) mkdir "$state_file" ;;
		esac
		# shellcheck disable=SC2034  # consumed by the extracted function.
		seam_tripwire_file="$state_file"
		action=""
		rc=0
		if gauntlet_assert_no_symlink "$seam_tripwire_file" seam-tripwire &&
			{ [[ ! -e "$seam_tripwire_file" ]] || jq -e -f "$filter_file" "$seam_tripwire_file" >/dev/null 2>&1; }; then
			action="$(seam_tripwire_action_for_finding a.sh parse)" || rc=$?
		else
			rc=1
		fi
		case "$state" in
		absent | valid-no-match) expected=point-fix ;;
		valid-match) expected=redesign ;;
		*) expected=fail ;;
		esac
		if [[ "$expected" == fail ]]; then
			[[ "$rc" -ne 0 ]] || {
				rm -rf "$fixture_root"
				rm -f "$function_file" "$filter_file"
				return 1
			}
		elif [[ "$rc" -ne 0 || "$action" != "$expected" ]]; then
			rm -rf "$fixture_root"
			rm -f "$function_file" "$filter_file"
			return 1
		fi
	done
	rm -rf "$fixture_root"
	rm -f "$function_file" "$filter_file"
}

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if run_seam_tripwire_action_probe "$probe_skill"; then
		pass "$probe_label: redesign state is evaluated per matching seam"
	else
		fail "$probe_label: per-seam redesign decision matrix"
	fi
	seam_action_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-action-mutant.XXXXXX")"
	sed 's/any($matching\[\]; \.redesign_dispatched)/any($matching[]; true)/' "$probe_skill" >"$seam_action_mutant"
	if run_seam_tripwire_action_probe "$seam_action_mutant"; then
		fail "$probe_label: mutation escalating a point-fixed seam survived the two-seam cell"
	else
		pass "$probe_label: two-seam cell catches cross-seam escalation"
	fi
	rm -f "$seam_action_mutant"
done

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if run_seam_tripwire_read_probe "$probe_skill"; then
		pass "$probe_label: absent/present tripwire read covers eight file states"
	else
		fail "$probe_label: absent/present tripwire read state space"
	fi
	seam_read_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-read-mutant.XXXXXX")"
	sed 's/if \[\[ ! -e "$seam_tripwire_file" \]\]; then/if false; then/' "$probe_skill" >"$seam_read_mutant"
	if run_seam_tripwire_read_probe "$seam_read_mutant" "${probe_skill%/SKILL.md}/lib/state-path-guard.sh"; then
		fail "$probe_label: mutation calling jq for absent tripwire state survived the executable probe"
	else
		pass "$probe_label: absent-state cell catches unconditional jq"
	fi
	rm -f "$seam_read_mutant"
done

seam_key_only_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-seam-key-only-mutant.XXXXXX")"
sed 's/(\.file == \$file) and (\.function_or_contract == \$function_or_contract)/(.function_or_contract == $function_or_contract)/' \
	"$CODEX_SKILL_MD" >"$seam_key_only_mutant"
if run_seam_tripwire_action_probe "$seam_key_only_mutant"; then
	fail "Codex mirror: key-only seam matcher mutation survived the different-file cell"
else
	pass "Codex mirror: different-file/same-key cell catches key-only seam matching"
fi
rm -f "$seam_key_only_mutant"

run_review_scope_branch_probe() {
	local skill_md="$1" filter_file valid escaped invalid oid
	filter_file="$(mktemp "${TMPDIR:-/tmp}/gauntlet-review-scope.XXXXXX")"
	awk '
	  /^[ \t]+if ! jq -e '\''$/ { capture = 1; next }
	  capture && /^[ \t]+'\'' "\$ledger_path"/ { exit }
	  capture { print }
	' "$skill_md" >"$filter_file"
	if [[ ! -s "$filter_file" ]]; then
		rm -f "$filter_file"
		return 1
	fi
	oid=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
	valid="$(jq -cn --arg oid "$oid" '{review_scope:{base_oid:$oid,head_oid:$oid,branch:"feature/x-name"}}')"
	jq -e -f "$filter_file" >/dev/null <<<"$valid" || {
		rm -f "$filter_file"
		return 1
	}
	for escaped in '\u0000' '\u0001' '\u001f' '\u007f' '\r' '\n'; do
		invalid="$(jq -cn --arg oid "$oid" --argjson branch "\"feature/x${escaped}bad\"" '{review_scope:{base_oid:$oid,head_oid:$oid,branch:$branch}}')"
		if jq -e -f "$filter_file" >/dev/null 2>&1 <<<"$invalid"; then
			rm -f "$filter_file"
			return 1
		fi
	done
	rm -f "$filter_file"
	return 0
}

for probe_entry in "Claude mirror|$SKILL_MD" "Codex mirror|$CODEX_SKILL_MD"; do
	probe_label="${probe_entry%%|*}"
	probe_skill="${probe_entry#*|}"
	if run_review_scope_branch_probe "$probe_skill"; then
		pass "$probe_label: extracted review_scope check rejects NUL, C0, DEL, CR, and LF branch values"
	else
		fail "$probe_label: review_scope branch control check"
	fi
	review_scope_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-review-scope-mutant.XXXXXX")"
	sed -e 's/and (\.branch | control_free)/and (.branch | type == "string")/g' \
		-e 's/ and (test("\[\\\\r\\\\n\]") | not)//g' "$probe_skill" >"$review_scope_mutant"
	if run_review_scope_branch_probe "$review_scope_mutant"; then
		fail "$probe_label: mutation removing scope control rejection survived the executable probe"
	else
		pass "$probe_label: mutation removing scope control rejection is caught"
	fi
	rm -f "$review_scope_mutant"
done

assert_grep_fixed "$SKILL_MD" 'Guardrail 4 separately quarantines an unverified Guardrail 8 edit so it cannot converge as plain success.' \
	"Claude mirror: Guardrail 2 names the Guardrail 8 quarantine trigger"
assert_grep_fixed "$SKILL_MD" 'Each rendered delta is `- Delta:` plus File, Summary, Decision, Rationale, and Cells sub-bullets whose values are JSON-quoted tokens.' \
	"Claude mirror: documents the rendered design-delta structure"
assert_grep_fixed "$SKILL_MD" 'Values are pre-cut to a fixed budget, folded and stripped by Unicode category, cut to 500 source characters, then entity-escaped; bare URLs stay linkable.' \
	"Claude mirror: documents sanitizer order and the bare-URL residual"
assert_grep_fixed "$SKILL_MD" 'Before every create, replace, append, truncate, or delete, use one predicate that applies the state-path guard' \
	"Claude mirror: incomplete Guardrail 8 findings persist under the guarded run directory"
assert_grep_fixed "$SKILL_MD" '`--resume` reads this file. Remove an entry only when a later fixer report supplies its contract statement, whole-space test, and mutation result and the conductor'"'"'s Guardrail 4 check passes.' \
	"Claude mirror: Guardrail 8 quarantine survives resume until verified"
assert_grep_fixed "$SKILL_MD" 'Every subsequent round sets `--quarantine <N>` to the design-conflict queue size plus the line count still present in this file, and the terminal report names those entries' \
	"Claude mirror: every later round includes durable Guardrail 8 quarantine"
assert_grep_fixed "$SKILL_MD" 'Set `--quarantine` on every round to the design-conflict queue size plus the number of lines still present in `$run_dir/open-guardrail8.jsonl`; `--resume` uses the same guarded file.' \
	"Claude mirror: convergence call derives quarantine from durable state"

claude_guardrail_quarantine_contract_present() {
	local file="$1"
	grep -Fq 'open-guardrail8.jsonl' "$file" &&
		grep -Fq 'Remove an entry only when a later fixer report supplies its contract statement, whole-space test, and mutation result' "$file" &&
		grep -Fq 'Set `--quarantine` on every round to the design-conflict queue size plus the number of lines still present' "$file"
}

claude_guardrail_quarantine_mutant="$(mktemp "${TMPDIR:-/tmp}/gauntlet-quarantine-mutant.XXXXXX")"
sed 's/open-guardrail8\.jsonl/open-guardrail8-removed.jsonl/g; /Remove an entry only when/d' "$SKILL_MD" >"$claude_guardrail_quarantine_mutant"
if claude_guardrail_quarantine_contract_present "$claude_guardrail_quarantine_mutant"; then
	fail "Claude mirror: mutation removing durable Guardrail 8 quarantine survived the contract pins"
else
	pass "Claude mirror: mutation removing durable Guardrail 8 quarantine is caught"
fi
rm -f "$claude_guardrail_quarantine_mutant"

claude_tripwire_line="$(grep -nF 'Before dispatching this round'"'"'s fixer, after reconciling' "$SKILL_MD" | head -1 | cut -d: -f1)"
claude_fixer_dispatch_line="$(grep -nF 'Ordering is not optional: run the trivial-fix applier *before* dispatching' "$SKILL_MD" | head -1 | cut -d: -f1)"
if [[ -n "$claude_tripwire_line" && -n "$claude_fixer_dispatch_line" && "$claude_tripwire_line" -lt "$claude_fixer_dispatch_line" ]]; then
	pass "Claude mirror: seam tripwire runs before this round's fixer dispatch"
else
	fail "Claude mirror: seam tripwire ordering does not prevent the point-fix dispatch"
fi

# The Claude sink is a different implementation (it resolves the reviewed
# target itself with `gh`/`git` instead of reading round variables), so it gets
# its own pins; the Codex pins above say nothing about it.
assert_grep_fixed "$SKILL_MD" 'PLAN_PATH="${PLAN_PATH:-}"' \
	"Claude mirror: terminal sink carries the parsed --plan value"
assert_grep_fixed "$SKILL_MD" 'gh pr view "$pr_number"' \
	"Claude mirror: terminal sink resolves a PR target from the PR itself"
assert_grep_fixed "$SKILL_MD" 'if [[ ! "$pr_number" =~ ^[0-9]+$ ]]; then' \
	"Claude mirror: terminal sink validates the PR number before calling gh"
assert_grep_fixed "$SKILL_MD" 'gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_head}^{commit}"' \
	"Claude mirror: range head resolution guards revision options"
assert_grep_fixed "$SKILL_MD" 'gauntlet_clean_git -C "$REPO_ROOT" merge-base --end-of-options "$range_base" "$range_head"' \
	"Claude mirror: merge-base guards revision options"
assert_grep_fixed "$SKILL_MD" 'if [[ ! "$round_count" =~ ^[0-9]+$ ]]; then' \
	"Claude mirror: sink requires an integer ledger round count"
assert_grep_fixed "$SKILL_MD" 'branch_name="${canonical_target#branch:}"' \
	"Claude mirror: terminal sink derives an explicit branch from the review target"
assert_grep_fixed "$SKILL_MD" '--head "$resolver_head"' \
	"Claude mirror: plan resolution diffs the reviewed head"
assert_grep_fixed "$SKILL_MD" 'if [[ "$collection_complete" != true ]]; then' \
	"Claude mirror: incomplete selected-report collection cannot become a known empty array"
assert_grep_fixed "$SKILL_MD" 'using sidecar' \
	"Claude mirror: plan resolution failures degrade to the sidecar"
assert_grep_i "$SKILL_MD" 'conductor, not the fixer.s self-declaration, decides whether Guardrail 8 applies' \
	"Claude mirror: Guardrail 4 makes the conductor decide contract scope"
assert_grep_i "$SKILL_MD" 'stays in the tree but is not counted as applied' \
	"Claude mirror: Guardrail 4 leaves incomplete contract edits in the tree"
assert_grep_i "$SKILL_MD" 'conductor does not revert the edit' \
	"Claude mirror: Guardrail 4 forbids conductor reversion of an incomplete contract edit"
assert_grep_fixed "$SKILL_MD" 'run_design_delta_sink || true' \
	"Claude mirror: terminal sink cannot replace the terminal status"
assert_grep_fixed "$SKILL_MD" 'design delta sink needs canonical_target, ledger_path and run_dir; skipping' \
	"Claude mirror: sink skips instead of writing to the filesystem root when its inputs are unset"
assert_grep_fixed "$SKILL_MD" 'report="$run_dir/round-$round_i/fixer-report.json"' \
	"Claude mirror: sink enumerates rounds from the ledger"
assert_not_grep "$SKILL_MD" 'for report in "\$run_dir"/round-\*' \
	"Claude mirror: sink never globs round directories (stale rounds would leak deltas)"
assert_grep_fixed "$SKILL_MD" 'Run this step after every terminal ledger decision, and after a seam-tripwire escalation, which has no ledger token.' \
	"Claude mirror: terminal sink intro includes the seam-tripwire trigger"
assert_grep_fixed "$SKILL_MD" 'Only when that matching seam'"'"'s own stored `redesign_dispatched` is true and the seam moves again, Read `references/terminal.md` and set `design_delta_sidecar_reason="seam-tripwire escalation is sidecar-only"`. Then run the terminal design delta sink so recorded deltas reach only the sidecar, run the terminal report step when `--report` was passed, and then stop and escalate to the operator the way Guardrail 1'"'"'s structural halt does; this adds no ledger token and changes neither the ledger'"'"'s counts nor the convergence decision.' \
	"Claude mirror: seam-tripwire handback is keyed to the matching seam"
assert_grep_fixed "$SKILL_MD" '[[ -n "${design_delta_sidecar_reason:-}" ]]' \
	"Claude mirror: seam-tripwire mode forces the sink away from tracked plans"
assert_grep_fixed "$SKILL_MD" 'writer_args+=(--sidecar-only "$design_delta_sidecar_reason")' \
	"Claude mirror: seam-tripwire mode delegates sidecar policy to the writer"
assert_not_grep "$SKILL_MD" '{status:"none",plan:"",reason:"seam-tripwire escalation is sidecar-only"}' \
	"Claude mirror: sink does not forge a resolver result for sidecar-only mode"
assert_grep_fixed "$SKILL_MD" 'passes it to the writer as `--sidecar-only <reason>`, so the writer neither requires nor reads a resolution file and no tracked plan is edited' \
	"Claude mirror: sidecar-only intro sentence matches the Codex wording"
assert_grep_fixed "$SKILL_MD" 'Sidecar-only mode bypasses resolution and lets the writer report its own reason.' \
	"Claude mirror: post-sink prose says sidecar-only bypasses resolution"
assert_grep_fixed "$SKILL_MD" 'BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_base}^{commit}"' \
	"Claude mirror: two-dot ranges use the guarded, resolved left endpoint"
assert_block_fixed "$SKILL_MD" $'*..*)\n\t\t\trange_base="${branch_name%%..*}"\n\t\t\trange_head="${branch_name##*..}"\n\t\t\trange_kind=two-dot' \
	"Claude mirror: terminal sink tags two-dot branch ranges"
assert_grep_fixed "$SKILL_MD" 'An explicit two-dot range `a..b` uses its left endpoint `a` as the review base' \
	"Claude mirror: prose states the two-dot left-endpoint rule"
assert_grep_fixed "$SKILL_MD" ".rounds | select(type == \"array\") | length" \
	"Claude mirror: sink requires an array-valued ledger rounds field"
assert_grep_fixed "$SKILL_MD" 'gauntlet_state_path_writable "$gate_out_dir/fixer-report.json" fixer-report' \
	"Claude mirror: conductor guards the round report publication"
assert_grep_fixed "$SKILL_MD" 'concatenates the `claimed`, `quarantined` and `design_deltas` arrays in dispatch order' \
	"Claude mirror: the round report merges quarantine entries"
assert_grep_fixed "$SKILL_MD" 'Before Guardrail 4 verification, publish the reports for both quick and full rounds through this helper' \
	"Claude mirror: conductor persists the fixer report before verification"
assert_grep_fixed "$SKILL_MD" 'dispatch one follow-up fixer in the same round whose brief names the missing piece' \
	"Claude mirror: Guardrail 8 has one defined follow-up dispatch"
assert_grep_fixed "$SKILL_MD" 'Proceed to the ledger call with only the durable tally the repository confirms' \
	"Claude mirror: incomplete Guardrail 8 work has defined ledger accounting"
assert_not_grep "$SKILL_MD" 'design_delta_quick_round' \
	"Claude mirror: no quick-mode sink round (Claude has no quick mode)"
assert_grep_fixed "$SKILL_MD" 'design_delta_write_path_is_untracked() {' \
	"Claude mirror: sink defines one trackedness helper inside the executable fence"
assert_grep_fixed "$SKILL_MD" 'gauntlet_state_path_writable "$target" design-delta-sink file "$REPO_ROOT" || rc=$?' \
	"Claude mirror: the sink write helper delegates to state-path-guard.sh's one writable predicate"
assert_grep_fixed "$SKILL_MD" '! : >"$delta_items_file" || ! : >"$run_deltas_file" || ! : >"$resolution_file"; then' \
	"Claude mirror: sink resets every proven-untracked ledger-adjacent working file as one precondition"
assert_grep_fixed "$SKILL_MD" '(.path | type == "string") and (.reason | type == "string")' \
	"Claude mirror: sink consumer validates the stable result envelope"
assert_grep_fixed "$SKILL_MD" '(.sink | IN("none", "plan", "sidecar", "dropped"))' \
	"Claude mirror: sink consumer accepts the distinct dropped result"
assert_grep_fixed "$SKILL_MD" 'Design deltas: $delta_count dropped — $sink_reason' \
	"Claude mirror: dropped deltas report their count and reason"
assert_grep_fixed "$SKILL_MD" 'Print `Design deltas: none` only for an empty array whose count was established successfully.' \
	"Claude mirror: none is reserved for zero deltas"
assert_grep_fixed "$SKILL_MD" 'state_dir="$(dirname "$ledger_path")"' \
	"Claude mirror: sink keeps working files beside the ledger, not in the run dir"
assert_grep_fixed "$SKILL_MD" 'delta_items_file="$(design_delta_private_temp "$state_dir/.design-delta-items.XXXXXX")"' \
	"Claude mirror: sink creates a private delta-items inode"
assert_grep_fixed "$SKILL_MD" '. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh' \
	"Claude mirror: sink loads the single state-path policy"
assert_grep_fixed "$SKILL_MD" 'gauntlet_assert_no_symlink "$guarded" design-delta-sink' \
	"Claude mirror: sink guards its ledger, run directory, and working files"
assert_grep_fixed "$SKILL_MD" 'target_key="$(printf '\''%s'\'' "$(basename "${ledger_path%.json}")" | gc_sha1)"' \
	"Claude mirror: sink evidence names use a bounded digest of the ledger stem"
assert_grep_fixed "$SKILL_MD" '[[ ! -f "$ledger_path" || ! -r "$ledger_path" ]]' \
	"Claude mirror: sink requires a readable regular ledger before jq reads"
assert_grep_fixed "$SKILL_MD" '[[ ! -d "$run_dir" || ! -r "$run_dir" || ! -x "$run_dir" ]]' \
	"Claude mirror: sink requires readable searchable directory run state"
assert_grep_fixed "$SKILL_MD" 'gauntlet_assert_no_symlink "$report" design-delta-sink' \
	"Claude mirror: sink guards each fixer report before reading it"
assert_grep_fixed "$SKILL_MD" 'ledger_run_id="$(jq -r '\''.run_id // empty'\'' "$ledger_path"' \
	"Claude mirror: sink reads the stable run id stored by ledger initialization"
assert_grep_fixed "$SKILL_MD" 'run_id="claude-${ledger_run_id:0:12}"' \
	"Claude mirror: sink derives its section identity from the stable ledger run id"
assert_grep_fixed "$SKILL_MD" 'HEAD_OID="$(jq -r '\''.review_scope.head_oid'\'' "$ledger_path")"' \
	"Claude mirror: terminal resume restores the reviewed head directly from the ledger"
assert_grep_fixed "$SKILL_MD" 'scope_file="$state_dir/design-deltas-$target_key-$run_id.scope.json"' \
	"Claude mirror: reviewed scope is persisted per ledger run"
assert_not_grep "$SKILL_MD" 'run_id=.*gauntlet-common\.sh;' \
	"Claude mirror: run-id derivation does not re-source gauntlet-common.sh"
assert_not_grep "$SKILL_MD" 'shasum -a 256 "\$ledger_path"' \
	"Claude mirror: run id uses gc_sha1, not a bare shasum"
# Scope the check to the sink function: derive_quarantine_count and the seam-tripwire
# state are the only $run_dir files outside it, and they are recognized writer-owned
# entries the ledger clears.
claude_sink_fn="$(mktemp "${TMPDIR:-/tmp}/gauntlet-claude-sink-fn.XXXXXX")"
sed -n '/^run_design_delta_sink() {$/,/^}$/p' "$SKILL_MD" >"$claude_sink_fn"
if [[ -s "$claude_sink_fn" ]]; then
	assert_not_grep "$claude_sink_fn" '_file="\$run_dir/' \
		"Claude mirror: sink writes no working file into the run dir (it would block stale-run cleanup)"
else
	fail "Claude mirror: could not extract run_design_delta_sink to check run-dir writes"
fi
rm -f "$claude_sink_fn"

# ---------------------------------------------------------------------------
# (G11) The convergence key-extraction block must be TOTAL under `set -u` and
# `pipefail`.
#
# Two ways it aborted the very round it was written to protect:
#   * `$auto_fix_manifest` is assigned only by capturing the applier's stderr
#     line, which does not happen when the applier never ran -- so
#     `[[ -s "$auto_fix_manifest" ]]` is an unbound-variable abort under
#     `set -u`, reintroducing the abort the surrounding guard prevents.
#   * step 1 used `.findings[]` while 2a used `.findings[]?`; a null or absent
#     `.findings` makes the unconditional form exit non-zero and, under
#     `pipefail`, aborts the round before any key file is written.
# Asserted on the extracted block so a future edit cannot silently regress it.
# ---------------------------------------------------------------------------

g11_check_block() {
	local file="$1" label="$2"

	# Asserted over the whole SKILL.md rather than an extracted range: the two
	# mirrors lay the convergence section out differently, and the patterns are
	# specific enough (they name the variable and the exact artifact) that a
	# file-wide check has no false-positive surface.
	# Comment lines are stripped first: the surrounding prose deliberately
	# NAMES the broken form when explaining why the guard exists, and that
	# must not read as the broken form still being present.
	local g11_code
	g11_code="$(grep -v '^[[:space:]]*#' "$file")"

	if grep -q '\[\[ -s "\$auto_fix_manifest" \]\]' <<<"$g11_code"; then
		fail "G11(a) ($label): an UNGUARDED \$auto_fix_manifest test remains (unbound-variable abort under set -u)"
	elif grep -q '\[\[ -s "\${auto_fix_manifest:-}" \]\]' <<<"$g11_code"; then
		pass "G11(a) ($label): the \$auto_fix_manifest test carries a :- default"
	else
		fail "G11(a) ($label): no recognisable \$auto_fix_manifest guard found"
	fi

	if grep -q 'auto_fix_manifest=""' <<<"$g11_code"; then
		pass "G11(b) ($label): \$auto_fix_manifest is initialised in the keys setup block (it has an owner)"
	else
		fail "G11(b) ($label): \$auto_fix_manifest is never initialised -- only defensively read"
	fi

	if grep -qF "jq -c '.findings[]' reconciled-envelope.json" <<<"$g11_code"; then
		fail "G11(c) ($label): an UNGUARDED .findings[] expansion remains (exits non-zero on a null/absent .findings, aborting the round under pipefail)"
	else
		pass "G11(c) ($label): the present-keys extraction is optional (.findings[]?), matching 2a"
	fi
}

g11_check_block "$SKILL_MD" "skein/review-gauntlet"
g11_check_block "$CODEX_SKILL_MD" "skein-codex/review-gauntlet"

# ---------------------------------------------------------------------------
# G12 (r4 F6) — the ledger's symlink guard is documented where the ledger is
# initialised.
#
# `ledger_assert_no_symlink` refuses (never redirects) a ledger path any of
# whose components inside the worktree is a symlink. The threat is a TRACKED
# symlink that materialises on checkout: a malicious clone points
# `.gauntlet/` outside the repo and every ledger write lands on an arbitrary
# user-writable file. An operator who does not know the guard exists reads its
# refusal as a bug and works around it -- which is exactly the wrong response,
# so the behaviour has to be stated, not inferred from a diagnostic.
# ---------------------------------------------------------------------------

g12_check_ledger_guard() {
	local file="$1" label="$2"
	if grep -qF 'ledger_assert_no_symlink' "$file"; then
		pass "G12(a) ($label): the ledger symlink guard is named"
	else
		fail "G12(a) ($label): the ledger-init prose never names ledger_assert_no_symlink"
	fi
	if grep -Eq 'tracked symlink' "$file"; then
		pass "G12(b) ($label): the tracked-symlink-on-checkout threat is stated"
	else
		fail "G12(b) ($label): the tracked-symlink-on-checkout threat is not stated"
	fi
	if grep -Eq 'refuses[^.]*never redirect' "$file"; then
		pass "G12(c) ($label): the refuse-never-redirect behaviour is stated"
	else
		fail "G12(c) ($label): the refuse-never-redirect behaviour is not stated"
	fi
}

g12_check_ledger_guard "$SKILL_MD" "skein/review-gauntlet"
g12_check_ledger_guard "$CODEX_SKILL_MD" "skein-codex/review-gauntlet"

# ---------------------------------------------------------------------------
# R7-G7a — every AUTHORED lib file is documented in BOTH SKILL.md mirrors.
#
# `lib/state-path-guard.sh` shipped in round 6 registered in
# GAUNTLET_LIB_PARITY_FILES and sourced by three siblings, but named nowhere
# in the skill's own prose. Generalised so the NEXT lib file cannot ship
# undocumented either: the parity list is the source of truth for what is
# authored here, so drive the assertion off it.
#
# The mention must be a BARE `lib/<name>` — no ${CLAUDE_PLUGIN_ROOT} /
# $SKILL_DIR anchor — because these files are never invoked as entrypoints;
# that also keeps the sentence identical in both mirrors for
# `just check-prompt-parity`.
r7g7_codex_md="$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md"
r7g7_missing=""
# shellcheck disable=SC2013  # splitting one bash-array-literal line into words, not iterating lines
for r7g7_f in $(sed -n 's/^GAUNTLET_LIB_PARITY_FILES=(\(.*\))$/\1/p' \
	"$ROOT_DIR/tests/parity/test-applier-bundle-parity.sh"); do
	grep -Fq "lib/$r7g7_f" "$SKILL_MD" || r7g7_missing="$r7g7_missing [claude:$r7g7_f]"
	grep -Fq "lib/$r7g7_f" "$r7g7_codex_md" || r7g7_missing="$r7g7_missing [codex:$r7g7_f]"
done
if [[ -z "$r7g7_missing" ]]; then
	pass "R7-G7a: every file in GAUNTLET_LIB_PARITY_FILES is named in BOTH SKILL.md mirrors"
else
	fail "R7-G7a: undocumented authored lib file(s):$r7g7_missing (Codex-mirror SKILL.md prose is applied by the codex-mirror agent — see .gauntlet/r7/codex-mirror-edits.md for the exact sentence)"
fi

# ---------------------------------------------------------------------------
# R9-G6a (round 9, F10) — BOTH mirrors must invoke the three run-gate.sh
# subcommands they promise, as RUNNABLE invocations rather than prose.
#
# The Claude mirror's own sentence claimed "the invocations below are its
# normalize/reconcile/route subcommands, in that order", but what followed was
# a DIRECT bundled-reconciler call, a `route` code block whose first line
# consumed `route_output.json` without ever showing the `route` call that
# produced it, and `status-row` — which is not one of the three. The Codex
# mirror carried all three, so the divergence was one-sided and invisible to
# `just check-prompt-parity` (which covers rubric.md/*-prompt.md, not this
# section). The consequence was concrete: round 8's `read_input` symlink guard
# justifies itself in-code with "SKILL.md composes it from the same
# $gate_out_dir" — true of the Codex prescriptions only, so on the Claude path
# the hardening guarded a call the harness was never told to make.
#
# "Runnable" is distinguished from prose by requiring the anchor prefix on the
# same line (`${CLAUDE_PLUGIN_ROOT}/…/lib/` or `"$SKILL_DIR"/lib/`), which
# prose references lack. The two anchors are harness-divergent BY DESIGN and
# are never collapsed.
# ---------------------------------------------------------------------------
r9g6_mirrors=(
	"$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md"
	"$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md"
)
r9g6_bad=""
for r9g6_md in "${r9g6_mirrors[@]}"; do
	if [[ ! -f "$r9g6_md" ]]; then
		r9g6_bad="$r9g6_bad [missing $r9g6_md]"
		continue
	fi
	for r9g6_sub in normalize reconcile route status-row; do
		if ! grep -qE '("\$\{CLAUDE_PLUGIN_ROOT\}"/skills/review-gauntlet/lib/|"\$SKILL_DIR"/lib/)run-gate\.sh '"$r9g6_sub"'([[:space:]]|$)' "$r9g6_md"; then
			r9g6_bad="$r9g6_bad [$(basename "$(dirname "$(dirname "$(dirname "$r9g6_md")")")"): no runnable 'run-gate.sh $r9g6_sub' invocation]"
		fi
	done
	# The dispatcher is the SOLE route to gate output: no mirror may invoke a
	# bundled pipeline script that a run-gate.sh subcommand already wraps.
	if grep -qE 'scripts/reconcile-findings\.sh' "$r9g6_md"; then
		r9g6_bad="$r9g6_bad [$(basename "$(dirname "$(dirname "$(dirname "$r9g6_md")")")"): invokes scripts/reconcile-findings.sh directly instead of 'run-gate.sh reconcile']"
	fi
done
if [[ -z "$r9g6_bad" ]]; then
	pass "R9-G6a: both mirrors invoke run-gate.sh normalize/reconcile/route/status-row as runnable, anchored commands and neither calls the bundled reconciler directly"
else
	fail "R9-G6a:$r9g6_bad"
fi

# ---------------------------------------------------------------------------
# R10-A1a (round 10, F1/F2/F5) — the run-gate recipe must COMPOSE, not merely
# contain the four subcommands.
#
# R9-G6a asserts MEMBERSHIP: each subcommand appears as a runnable, anchored
# invocation. It says nothing about whether the blocks join, and three defects
# landed in that gap. `normalize` was handed `$gate_out_dir/<gate>-raw.json`,
# a name `gate_run_bounded` never writes (it writes `<name>.envelope.json` and
# `<name>.tool-out.json`, both declared 100 lines earlier in the paths block);
# `normalize` and `reconcile` emit to STDOUT and neither block redirected, so
# `findings.jsonl` and `reconciled.json` had no producer anywhere in the file;
# and the Codex mirror's `route` block lacked `> route_output.json` while the
# line after it read `route_output.json`.
#
# The invariant this asserts: within the recipe section, every file path a
# shown command CONSUMES is either a declared gate envelope or a path an
# earlier shown command PRODUCES. Comparing basenames across the produce/
# consume boundary is what makes this a composition test rather than a second
# membership test.
# ---------------------------------------------------------------------------

# Join backslash line-continuations so a multi-line invocation is one logical
# line — the recipe wraps `normalize` across three source lines.
r10a1_logical() {
	sed -e ':a' -e '/\\$/{N; s/\\\n[[:space:]]*/ /; ta' -e '}' "$1"
}
# The redirect target of a logical line, unquoted.
r10a1_target() {
	printf '%s\n' "$1" | sed -E 's/.*>[[:space:]]*//; s/[[:space:]]*$//; s/^"//; s/"$//'
}
# The last token BEFORE the redirect (the positional), unquoted.
r10a1_positional() {
	printf '%s\n' "$1" | sed -E 's/[[:space:]]*>.*$//' | awk '{print $NF}' | sed -E 's/^"//; s/"$//'
}

r10a1_bad=""
for r10a1_md in "${r9g6_mirrors[@]}"; do
	[[ -f "$r10a1_md" ]] || continue
	r10a1_name="$(basename "$(dirname "$(dirname "$(dirname "$r10a1_md")")")")"

	# The negative control for F1: `gate_run_bounded` writes no *raw.json*, so
	# the token must not appear anywhere in either mirror -- not in a command
	# and not in prose that would teach it back.
	if grep -q 'raw\.json' "$r10a1_md"; then
		r10a1_bad="$r10a1_bad [$r10a1_name: the token 'raw.json' appears, but gate_run_bounded writes only <name>.envelope.json / <name>.tool-out.json]"
	fi

	r10a1_section="$(r10a1_logical "$r10a1_md" |
		awk '/is the gate-output dispatcher/{f=1} f && !done{print} f && /run-gate\.sh status-row/{done=1}')"
	if [[ -z "$r10a1_section" ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: no run-gate recipe section found]"
		continue
	fi

	r10a1_norm="$(printf '%s\n' "$r10a1_section" | grep -E 'run-gate\.sh normalize ' | head -1 || true)"
	r10a1_rec="$(printf '%s\n' "$r10a1_section" | grep -E 'run-gate\.sh reconcile ' | head -1 || true)"
	r10a1_route="$(printf '%s\n' "$r10a1_section" | grep -E 'run-gate\.sh route ' | head -1 || true)"
	r10a1_jq="$(printf '%s\n' "$r10a1_section" | grep -F "jq -c '.trivial_envelope'" | head -1 || true)"

	# normalize: reads a declared ENVELOPE, writes its own file.
	if [[ "$r10a1_norm" != *".envelope.json"* ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: normalize's positional is not a *.envelope.json: '$r10a1_norm']"
	fi
	if [[ "$r10a1_norm" != *">"* ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: normalize emits to stdout but its invocation has no '>' redirect -- nothing produces the pooled findings]"
	fi

	# reconcile's OUTPUT must be route's INPUT.
	if [[ "$r10a1_rec" != *">"* ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: reconcile emits to stdout but its invocation has no '>' redirect -- reconciled.json has no producer]"
	else
		r10a1_rec_out="$(r10a1_target "$r10a1_rec")"
		r10a1_route_in="$(r10a1_positional "$r10a1_route")"
		if [[ "${r10a1_rec_out##*/}" != "${r10a1_route_in##*/}" ]]; then
			r10a1_bad="$r10a1_bad [$r10a1_name: reconcile writes '${r10a1_rec_out##*/}' but route reads '${r10a1_route_in##*/}']"
		fi
	fi

	# route's OUTPUT must be what the trivial-envelope extraction reads.
	if [[ "$r10a1_route" != *">"* ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: route emits to stdout but its invocation has no '>' redirect -- route_output.json has no producer]"
	elif [[ -z "$r10a1_jq" ]]; then
		r10a1_bad="$r10a1_bad [$r10a1_name: no \"jq -c '.trivial_envelope'\" extraction in the recipe section]"
	else
		r10a1_route_out="$(r10a1_target "$r10a1_route")"
		r10a1_jq_in="$(printf '%s\n' "$r10a1_jq" | sed -E "s/.*jq -c '\.trivial_envelope'[[:space:]]*//" | awk '{print $1}' | sed -E 's/^"//; s/"$//')"
		if [[ "${r10a1_route_out##*/}" != "${r10a1_jq_in##*/}" ]]; then
			r10a1_bad="$r10a1_bad [$r10a1_name: route writes '${r10a1_route_out##*/}' but the trivial-envelope extraction reads '${r10a1_jq_in##*/}']"
		fi
	fi
done

if [[ -z "$r10a1_bad" ]]; then
	pass "R10-A1a: in both mirrors the run-gate recipe composes -- normalize reads a declared envelope and redirects, reconcile's output is route's input, and route's output is what the trivial-envelope extraction reads"
else
	fail "R10-A1a:$r10a1_bad"
fi

# ---------------------------------------------------------------------------
# R10-A1b (round 10, F3/F4) — the bullets must be in OPERATIVE order and both
# mirrors must carry the sole-route normative sentence.
#
# R9-G6a enforces "never through a bundled pipeline script a subcommand
# already wraps" against BOTH mirrors, but the sentence that STATES the rule
# landed only in the Claude one — a rule enforced against a mirror that does
# not state it. The Codex mirror also presented `reconcile` before `normalize`
# with a parenthetical conceding that the operative order was the other way
# round, so the reading order contradicted the running order.
# ---------------------------------------------------------------------------
r10a1b_bad=""
for r10a1b_md in "${r9g6_mirrors[@]}"; do
	[[ -f "$r10a1b_md" ]] || continue
	r10a1b_name="$(basename "$(dirname "$(dirname "$(dirname "$r10a1b_md")")")")"

	if ! grep -qE 'Every gate-output step goes through .run-gate\.sh.' "$r10a1b_md"; then
		r10a1b_bad="$r10a1b_bad [$r10a1b_name: missing the sole-route normative sentence R9-G6a enforces against it]"
	fi

	r10a1b_lines=()
	for r10a1b_sub in normalize reconcile route; do
		r10a1b_n="$(grep -nE '("\$\{CLAUDE_PLUGIN_ROOT\}"/skills/review-gauntlet/lib/|"\$SKILL_DIR"/lib/)run-gate\.sh '"$r10a1b_sub"'([[:space:]]|$)' "$r10a1b_md" | head -1 | cut -d: -f1 || true)"
		r10a1b_lines+=("$r10a1b_n")
	done
	if [[ -z "${r10a1b_lines[0]}" || -z "${r10a1b_lines[1]}" || -z "${r10a1b_lines[2]}" ]]; then
		r10a1b_bad="$r10a1b_bad [$r10a1b_name: could not locate all three runnable invocations (got '${r10a1b_lines[*]}')]"
	elif ! ((r10a1b_lines[0] < r10a1b_lines[1] && r10a1b_lines[1] < r10a1b_lines[2])); then
		r10a1b_bad="$r10a1b_bad [$r10a1b_name: bullets are not in operative order normalize(${r10a1b_lines[0]}) < reconcile(${r10a1b_lines[1]}) < route(${r10a1b_lines[2]})]"
	fi
done

if [[ -z "$r10a1b_bad" ]]; then
	pass "R10-A1b: both mirrors present normalize -> reconcile -> route in operative order and carry the sole-route normative sentence"
else
	fail "R10-A1b:$r10a1b_bad"
fi

# ---------------------------------------------------------------------------
# R11-F2 — neither mirror hand-codes the claim join.
#
# The unique-(file,line) claim rule decides what enters the ledger's
# cumulative `fixed_keys`, and an over-claim there fires the TERMINAL
# `regression` stop on a healthy loop. It was ~45 lines of jq authored TWICE
# in prose (once per mirror) and covered by no test. It now lives in
# scripts/claimed-findings.sh with the same ownership contract as
# finding-key.sh. These assertions are what stop it being pasted back in.
r11f2_bad=""
for r11f2_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	r11f2_label="$(basename "$(dirname "$(dirname "$(dirname "$r11f2_md")")")")"
	grep -Fq -- '--slurpfile m' "$r11f2_md" &&
		r11f2_bad="$r11f2_bad [$r11f2_label still hand-codes the manifest join (--slurpfile m)]"
	grep -Fq 'group_by((.file|tostring)' "$r11f2_md" &&
		r11f2_bad="$r11f2_bad [$r11f2_label still hand-codes the unique-(file,line) group_by]"
	r11f2_calls="$(grep -c 'claimed-findings\.sh' "$r11f2_md" || true)"
	[[ "$r11f2_calls" == "1" ]] ||
		r11f2_bad="$r11f2_bad [$r11f2_label invokes claimed-findings.sh $r11f2_calls times, expected exactly 1]"
done
if [[ -z "$r11f2_bad" ]]; then
	pass "R11-F2: neither review-gauntlet mirror hand-codes the claim join; both call the bundled claimed-findings.sh exactly once"
else
	fail "R11-F2:$r11f2_bad"
fi

# The bundled script must actually be there to call, in both mirrors.
r11f2_bundle_bad=""
for r11f2_dir in skein skein-codex; do
	[[ -f "$ROOT_DIR/plugins/$r11f2_dir/skills/review-gauntlet/scripts/claimed-findings.sh" ]] ||
		r11f2_bundle_bad="$r11f2_bundle_bad [$r11f2_dir]"
done
if [[ -z "$r11f2_bundle_bad" ]]; then
	pass "R11-F2: claimed-findings.sh is bundled into both review-gauntlet mirrors"
else
	fail "R11-F2: claimed-findings.sh missing from bundle:$r11f2_bundle_bad (is it registered in scripts/lib/bundle-map.sh's bundle_extra_for?)"
fi

# ---------------------------------------------------------------------------
# R11-F8 — the two mirrors differ only by their harness anchor.
#
# Codex declared keys_dir/present_keys_file/claimed_findings_file/
# claimed_keys_file/auto_fix_manifest in the up-front gate-paths block;
# Claude declared them inline at the convergence step. That is a STRUCTURAL
# divergence, and the mirrors' stated invariant is that they diverge only in
# ${CLAUDE_PLUGIN_ROOT} vs $SKILL_DIR. Codex's placement was adopted.
#
# "In the gate-paths block" is checked positionally: each declaration must
# appear before the first status-row invocation, which is the block's
# downstream consumer and sits well after the gate-path declarations.
r11f8_bad=""
for r11f8_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	r11f8_label="$(basename "$(dirname "$(dirname "$(dirname "$r11f8_md")")")")"
	r11f8_anchor="$(grep -n 'run-gate\.sh status-row' "$r11f8_md" | head -1 | cut -d: -f1)"
	if [[ -z "$r11f8_anchor" ]]; then
		r11f8_bad="$r11f8_bad [$r11f8_label has no status-row invocation to anchor on]"
		continue
	fi
	for r11f8_var in keys_dir present_keys_file claimed_findings_file claimed_keys_file auto_fix_manifest; do
		r11f8_line="$(grep -n "^${r11f8_var}=" "$r11f8_md" | head -1 | cut -d: -f1)"
		if [[ -z "$r11f8_line" ]]; then
			r11f8_bad="$r11f8_bad [$r11f8_label never declares $r11f8_var]"
		elif [[ "$r11f8_line" -gt "$r11f8_anchor" ]]; then
			r11f8_bad="$r11f8_bad [$r11f8_label declares $r11f8_var at :$r11f8_line, after the gate-paths block]"
		fi
	done
done
if [[ -z "$r11f8_bad" ]]; then
	pass "R11-F8: both gauntlet mirrors declare the key-file variables in the up-front gate-paths block"
else
	fail "R11-F8:$r11f8_bad"
fi

# ---------------------------------------------------------------------------
# R11-F21 — the injection-mitigation section names DERIVED content.
#
# Old invariant: untrusted <=> plan/diff content. But gate-produced finding
# text is derived from reviewed code and reaches the EDIT-CAPABLE fixer, so a
# crafted comment can steer a gate into emitting a `suggestion` that reads as
# an instruction. New invariant: untrusted <=> anything derived from reviewed
# content, gate findings and fixer-report text included.
r11f21_bad=""
for r11f21_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	r11f21_label="$(basename "$(dirname "$(dirname "$(dirname "$r11f21_md")")")")"
	grep -Fq 'fixer-report.json' "$r11f21_md" ||
		r11f21_bad="$r11f21_bad [$r11f21_label never mentions fixer-report.json]"
	grep -Eq 'gate-produced finding' "$r11f21_md" ||
		r11f21_bad="$r11f21_bad [$r11f21_label does not name gate-produced finding fields as untrusted]"
	grep -Eq '`suggestion`' "$r11f21_md" ||
		r11f21_bad="$r11f21_bad [$r11f21_label does not name the suggestion field]"
done
if [[ -z "$r11f21_bad" ]]; then
	pass "R11-F21: both mirrors' injection-mitigation section names gate findings and fixer-report content as untrusted"
else
	fail "R11-F21:$r11f21_bad"
fi

# ---------------------------------------------------------------------------
# Root-cause capture (plan 20261220, Phase 1): a root cause is reported by the
# fixer, keyed by the conductor, persisted after verification and handed back.
for rc_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	rc_label="$(basename "$(dirname "$(dirname "$(dirname "$rc_md")")")")"
	while IFS='|' read -r rc_name rc_needle; do
		assert_grep_fixed "$rc_md" "$rc_needle" "root-cause ($rc_label): $rc_name"
	done <<'PINS'
fixer report carries root_cause|`root_cause: {label, mechanism, text}`
label vocabulary|`validation-gap`, `contract-mismatch`, `state-machine`, `encoding`, `ordering`, `path-safety`, `parity-drift`, `error-handling`, `spec-prose`, `test-gap`, `other`
malformed rule|A `root_cause` is malformed if
malformed byte limit|exceeds 120 bytes before normalization
conductor derives the key|The conductor ignores any fixer-supplied `root_cause_key`.
Guardrail 6 points at the field|state a one-line root cause in `root_cause.text`
earlier causes come from --prior|lib/root-cause-stop.sh --prior --ledger "$ledger_path"
earlier causes never hand-built|never assemble the list by hand
earlier causes wrapped as untrusted|inside `<untrusted-content>` tags in the fixer brief
reuse rule|verbatim only when both fit
writer runs after Guardrail 4|after Guardrail 4 verification and after generating `claimed-keys.txt`
writer is named|lib/write-root-causes.sh
shared reader is named|lib/root-causes-common.sh
unreported count in the status line|Include `Unreported root causes: <N>` in the round's status line
PINS
done

# ---------------------------------------------------------------------------
# Root-cause stop rule and post-stop triage (plan 20261220, Phase 3). Triage is
# model behaviour, so its contract is pinned as prose.
for rs_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	rs_label="$(basename "$(dirname "$(dirname "$(dirname "$rs_md")")")")"
	while IFS='|' read -r rs_name rs_needle; do
		if [[ "$rs_md" == "$CODEX_SKILL_MD" ]]; then
			case "$rs_name" in
			"step 3 sidecar-only sink" | "mark-triaged call" | "seam reset" | "sidecar-only for the stop") continue ;;
			esac
		fi
		if [[ "$rs_md" == "$SKILL_MD" ]]; then
			case "$rs_name" in
			"step 3 sidecar-only sink" | "mark-triaged call" | "seam reset" | "sidecar-only for the stop") continue ;;
			esac
		fi
		assert_grep_fixed "$rs_md" "$rs_needle" "root-cause stop ($rs_label): $rs_name"
	done <<'PINS'
tripwire escalation precedes the stop|It leaves no ledger row, so that round's root causes never count.
terminal decision precedes the stop|a terminal ledger decision takes precedence.
clusters mode named|root-cause-stop.sh --clusters --ledger "$ledger_path"
decision to pending_triage|| `--record --head-oid <HEAD> --ledger "$ledger_path"` | `pending_triage`
begin-triage transition|| `--begin-triage --start-oid O --ledger "$ledger_path"` | `pending_triage` with `triage_start_oid` |
escalate transition|| `--escalate --reason R --ledger "$ledger_path"` | `escalated` with `escalation_reason` |
reopen transition|| `--reopen --ledger "$ledger_path"` | `pending_triage` with `triage_start_oid` cleared and `reopened: true` |
waive transition|| `--resolve --as waived --ledger "$ledger_path"` | `waived` |
other pairs refused|Every other mutator/status pair exits non-zero
escalation reasons|`needs_input`, `stop_round_uncommitted`, `dirty_tree`, `retired_key`, `interrupted_triage`, `missing_evidence` and `redesign_ci_unverified`
triage section|### Post-stop triage
cluster wrapped as untrusted|Wrap the cluster in `<untrusted-content>`
plan source|lib/resolve-plan.sh --repo-root "$checkout_root"
plan statuses|only on exit 0 with `status` of `explicit` or `unique`
scope grammar first token|take only the first backticked token per bullet
scope grammar impl files|strip backticks, split on commas and trim each item
scope grammar boundaries|Follow `scripts/plan-scope-detect.sh` for section and fence boundaries.
scope grammar prefixes and globs|Match tokens ending in `/` as directory prefixes. Match all others exactly. Any token containing `*`, `?` or `[` yields `needs_input`.
needs-input triggers|contradicts an Architecture Decision or an active decision record, the findings do not share one cause, or no executable test can fail before the fix
decision records wrapped as untrusted|wrap it in its own `<untrusted-content>` block
step 3 sidecar-only sink|with `design_delta_sidecar_only=true` and run the [terminal report step]
unattended terminal handback|escalation is a terminal `awaiting_user` handback
entry precondition|require a clean working tree and, unless `reopened`, a non-null `end_oid`
reopened starts from HEAD|A reopened stop starts from current HEAD.
redesign as the fix|use the stop round's redesign as the structural fix
redesign CI rule|call `--escalate --reason redesign_ci_unverified
redesign marked with end_oid|--mark-triaged --commit <end_oid> --path redesign
no-commit fixer|an explicit no-commit rule
mutation-check evidence|Require the Guardrail 8 mutation check as fails-before evidence.
missing evidence escalates|--escalate --reason missing_evidence
order of test, CI, commit|The fixed order is test, fix, `just ci`, then commit.
mark-triaged call|Call `--mark-triaged --commit C --path fixer
seam reset|Reset `seam-tripwire.json` to `seams: []`
interruption rule|`--escalate --reason interrupted_triage
no epoch mark after waived|After `waived`, skip the epoch mark
full pass after triage|Run the next round as a full pass
no structural override|with no `--structural` override
never gates, never pushes|Triage never runs gates and never pushes.
stop read before scope comparison|root-cause-stop.json` before comparing the ledger's `review_scope` and before any gate
stop-answer entry|review-gauntlet --resume --ledger <path> --target <target>
row pending at stop head|`pending_triage` without `triage_start_oid`, HEAD equals `stop_head_oid`
row pending with HEAD moved|`pending_triage` without `triage_start_oid`, HEAD moved since `stop_head_oid`
row pending with start oid|| `pending_triage` with `triage_start_oid` |
row escalated|| `escalated` | Read the cluster
row triaged at last round|| `triaged` at the last ledger round |
row older triaged|| Older `triaged` |
row waived|| `waived` |
row no-stop rerun|| No open stop, non-terminal last decision
sink trigger names the stop|A root-cause stop escalation also triggers this sink
sink collects the triage report|"$run_dir/round-$round_i/triage-report.json"
sidecar-only for the stop|`design_delta_sidecar_only=true` is set for a seam-tripwire escalation or a root-cause stop escalation
PINS
done

while IFS='|' read -r rs_name rs_needle; do
	assert_grep_fixed "$SKILL_MD" "$rs_needle" "root-cause stop (skein): $rs_name"
done <<'PINS'
check runs after the append|Immediately after a successful `convergence-ledger.sh --append`, run
record with current HEAD|root-cause-stop.sh --record --head-oid <HEAD> --ledger "$ledger_path"
step 1 reads --show|root-cause-stop.sh --show --key K --ledger "$ledger_path"
step 2 scope check|root-cause-stop.sh --scope-check --key K --plan <path> --ledger "$ledger_path"
active decision records selected|review-gauntlet/scripts/decisions-active.sh
triage fixer dispatch|On success, dispatch one clean-context fixer as an `Agent` subagent
triage report persisted|root-cause-stop.sh --write-triage-report --round N --ledger "$ledger_path"
report trigger names the stop|A seam-tripwire escalation or a root-cause stop escalation also triggers this step.
commit helper takes message, path list and approved tree|"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/root-cause-stop.sh --commit-triage --ledger "$ledger_path" --paths-file "$verified_paths_file" --expected-tree "$expected_tree" < "$commit_message_file"
stop transition names the approved tree|--commit-triage --paths-file P --expected-tree T --ledger "$ledger_path"
approval sources the Claude guard|. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh
approval starts from recorded HEAD|approval_git read-tree "$triage_start_oid"
approval uses a private index|env "GIT_INDEX_FILE=$approval_dir/index" git -C "$checkout_root" "$@"
approval stages the NUL-delimited paths|approval_git --literal-pathspecs add --pathspec-from-file="$verified_paths_file" --pathspec-file-nul
approval captures the tree|expected_tree="$(approval_git write-tree)"
approval compares the captured tree diff|diff-tree --no-commit-id --no-ext-diff --no-renames --binary -r -p "$triage_start_oid" "$expected_tree"
commit helper verifies exact paths|the staged tree to match the approved tree and the exact NUL-delimited paths.
commit helper recognizes interruption|If the helper points to `--resume-triage`, use the started pending-stop resume row.
mismatched commit stays pending|and the pending stop for operator inspection.
waiver continuation checks branch|For the open stop or the last-round `triaged` or `waived` entry selected for continuation, use the stop branch check.
triage sidecar reason|with `design_delta_sidecar_reason="root-cause stop escalation is sidecar-only"`
seam sidecar reason|set `design_delta_sidecar_reason="seam-tripwire escalation is sidecar-only"`
escalation sidecar names its reason|For an escalation sidecar, include the writer's reason.
scope plan resolves from the checkout|Resolve relative plan paths from the ledger checkout root.
verified claim input|Its only claim input is the conductor's `claimed-findings.jsonl`.
shared-key causes kept|Claims sharing a finding key and line each contribute their own root cause.
applier uses bound checkout|cd -- "$checkout_root" || exit 1
applier uses same Git environment|gauntlet_clean_git_environment "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/scripts/apply-auto-fix-code.sh
epoch set by the close|The close helpers set `epoch_floor` to the next round under the stop lock.
post-triage repair reads prepared state|It repairs a missing next epoch and, for a fixer, resets stale seam state.
commit helper enforces branch and start|Immediately before running `git commit` with hooks enabled, it rechecks the symbolic HEAD and `triage_start_oid`.
commit helper preserves the index on failure|The helper leaves HEAD and the index as they stand after a failed attempt.
mismatched commit leaves the commit pending|Exit 4 leaves the commit and the pending stop for operator inspection.
mismatched commit prints verification evidence|A commit header or ref mismatch reports the observed commit OID and the expected and actual tree, parent and branch-ref OIDs.
fixer resets before publishing|Under the same lock, it resets the seam tripwire, marks the next ledger epoch, then rechecks symbolic HEAD and publishes `triaged` with path `fixer`, clearing the intent.
temporary lock recovery|Stop mutators and ledger writers share a per-ledger lock at `.root-cause-stop.lock/<ledger-basename>` beside the ledger.
redesign is the only public mark path|`--mark-triaged` accepts only `--path redesign`.
report validator shared by writers and sink|Validate every selected report as raw UTF-8 JSON with `iconv` and `lib/strict-report.jq` before extracting data.
branch record stores exact branch name|`stop_branch` is the branch name from `git symbolic-ref HEAD` in that checkout, with the `refs/heads/` prefix removed.
tracked and untracked coverage|It refuses tracked or non-ignored untracked changes outside the approved paths
begin-triage checks cluster paths|which checks the known cluster paths for ignored untracked files and skip-worktree or assume-unchanged entries.
commit helper validates the triage report|It requires the guarded triage report for the stop round to pass strict validation.
commit helper reports hook edits|It verifies the tracked worktree and index against that commit and reports any changed paths left by hooks.
PINS

while IFS='|' read -r rs_name rs_needle; do
	assert_grep_fixed "$CODEX_SKILL_MD" "$rs_needle" "root-cause stop (skein-codex): $rs_name"
done <<'PINS'
check runs after the append|Immediately after a successful `convergence-ledger.sh --append`, run `"$SKILL_DIR"/lib/root-cause-stop.sh --check --ledger "$ledger_path"`
record with current HEAD|"$SKILL_DIR"/lib/root-cause-stop.sh --record --head-oid <HEAD> --ledger "$ledger_path"
step 1 reads --show|"$SKILL_DIR"/lib/root-cause-stop.sh --show --key K --ledger "$ledger_path"
step 2 scope check|"$SKILL_DIR"/lib/root-cause-stop.sh --scope-check --key K --plan <path> --ledger "$ledger_path"
active decision records selected|"$SKILL_DIR"/scripts/decisions-active.sh
triage fixer dispatch|On success, read [the normal worker dispatch contract](worker-dispatch.md) and dispatch one clean-context fixer with `spawn_agent`
triage report persisted|"$SKILL_DIR"/lib/root-cause-stop.sh --write-triage-report --round N --ledger "$ledger_path"
epoch set by the close|The close helpers set `epoch_floor` to the next round under the stop lock.
post-triage repair reads prepared state|It repairs a missing next epoch and, for a fixer, resets stale seam state.
report trigger names the stop|or a root-cause stop escalation also triggers this step.
last-round repair entry|**Last-round repair entry.** Use `review-gauntlet --resume --repair-triage --ledger <path> --target <target>`
every mode takes the ledger|Every `root-cause-stop.sh` mode takes `--ledger "$ledger_path"`, and the transition mutators act on the one open stop without `--key`. Invalid arguments exit 2 and refused transitions exit 1.
commit helper takes message, path list and approved tree|--commit-triage --ledger "$ledger_path" --paths-file "$verified_paths_file" --expected-tree "$expected_tree" < "$commit_message_file"
stop transition names the approved tree|--commit-triage --paths-file P --expected-tree T --ledger "$ledger_path"
approval starts from recorded HEAD|approval_git read-tree "$triage_start_oid"
approval uses a private index|env "GIT_INDEX_FILE=$approval_dir/index" git -C "$checkout_root" "$@"
approval stages the NUL-delimited paths|approval_git --literal-pathspecs add --pathspec-from-file="$verified_paths_file" --pathspec-file-nul
approval compares the captured tree diff|diff-tree --no-commit-id --no-ext-diff --no-renames --binary -r -p "$triage_start_oid" "$expected_tree"
commit helper enforces branch and start|Immediately before running `git commit` with hooks enabled, it rechecks the symbolic HEAD and `triage_start_oid`.
commit helper verifies exact paths|the staged tree to match the approved tree and the exact NUL-delimited paths.
commit helper preserves the index on failure|The helper leaves HEAD and the index as they stand after a failed attempt.
commit helper recognizes interruption|If the helper points to `--resume-triage`, use the started pending-stop resume row.
mismatched commit stays pending|Exit 4 leaves the commit and the pending stop for operator inspection.
mismatched commit prints verification evidence|A commit header or ref mismatch reports the observed commit OID and the expected and actual tree, parent and branch-ref OIDs.
fixer resets before publishing|Under the same lock, it resets the seam tripwire, marks the next ledger epoch, then rechecks symbolic HEAD and publishes `triaged` with path `fixer`, clearing the intent.
waiver continuation checks branch|For the open stop or the last-round `triaged` or `waived` entry selected for continuation, use the stop branch check.
triage sidecar reason|with `design_delta_sidecar_reason="root-cause stop escalation is sidecar-only"`
temporary lock recovery|Stop mutators and ledger writers share a per-ledger lock at `.root-cause-stop.lock/<ledger-basename>` beside the ledger.
verified claim input|Its only claim input is the conductor's `claimed-findings.jsonl`.
applier uses bound checkout|cd -- "$checkout_root" || exit 1
applier uses same Git environment|gauntlet_clean_git_environment "$SKILL_DIR"/scripts/apply-auto-fix-code.sh
redesign is the only public mark path|`--mark-triaged` accepts only `--path redesign`.
report validator shared by writers and sink|Validate every selected report as raw UTF-8 JSON with `iconv` and `lib/strict-report.jq` before extracting data.
branch record stores exact branch name|`stop_branch` is the branch name from `git symbolic-ref HEAD` in that checkout, with the `refs/heads/` prefix removed.
tracked and untracked coverage|It refuses tracked or non-ignored untracked changes outside the approved paths
PINS

codex_triage_private_inputs() {
	local skill="$1"
	[[ "$skill" == *'[[ "${TMPDIR:-}" == /* && -d "$TMPDIR" ]]'* &&
		"$skill" == *'approval_parent="$(CDPATH='\'''\'' cd -- "$TMPDIR" && pwd -P)"'* &&
		"$skill" == *'(( (8#$approval_mode & 0002) == 0 )) || [[ -k "$approval_parent" ]]'* &&
		"$skill" == *'approval_round_dir="$run_dir/round-$round_n"'* &&
		"$skill" == *'gauntlet_state_path_writable "$approval_round_dir" root-cause-stop directory "$checkout_root" || exit 1'* &&
		"$skill" == *'approval_dir="$(umask 077 && mktemp -d "$approval_parent/skein-triage.XXXXXX")"'* &&
		"$skill" == *'verified_paths_file="$approval_dir/verified-paths"'* &&
		"$skill" == *'commit_message_file="$approval_dir/commit-message"'* &&
		"$skill" == *'Create both input files exclusively with `umask 077` and Bash noclobber (`set -C`)'* &&
		"$skill" == *'Keep the private directory and both input files through `--commit-triage` and any required `--resume-triage` call. Remove the directory after the helper returns.'* ]]
}

rs_private_inputs="$(<"$CODEX_SKILL_MD")"
if codex_triage_private_inputs "$rs_private_inputs"; then
	pass "Round 7 Codex triage inputs share a private exclusive lifetime"
else
	fail "Round 7 Codex triage inputs lack a private exclusive lifetime"
fi
for rs_private_pin in '== /* && -d "$TMPDIR"' 'cd -- "$TMPDIR" && pwd -P' '|| [[ -k "$approval_parent" ]]' \
	'approval_round_dir="$run_dir/round-$round_n"' 'gauntlet_state_path_writable "$approval_round_dir"' \
	'approval_dir="$(umask 077 && mktemp -d ' 'verified_paths_file="$approval_dir/' \
	'commit_message_file="$approval_dir/' 'Create both input files exclusively' 'Keep the private directory'; do
	if codex_triage_private_inputs "${rs_private_inputs/"$rs_private_pin"/missing}"; then
		fail "Round 7 Codex triage input pin mutation survived: $rs_private_pin"
	else
		pass "Round 7 Codex triage input pin rejects mutation: $rs_private_pin"
	fi
done

probe_codex_approval_parent() (
	local recipe="$1" kind="$2" repo physical got expected input rc=0
	repo="$(mktemp -d "${TMPDIR:-/tmp}/gauntlet-triage-approval.XXXXXX")"
	repo="$(cd "$repo" && pwd -P)"
	trap 'rm -rf -- "$repo"' EXIT
	git init -q "$repo" || return 1
	cd "$repo" || return 1
	mkdir -p .gauntlet/ledger/round-2 temp nonsticky sticky || return 1
	chmod 0777 nonsticky && chmod 1777 sticky || return 1
	ln -s temp alias || return 1
	: >regular
	physical="$repo/temp"
	expected="$repo/.gauntlet/ledger/round-2"
	case "$kind" in
	unset) unset TMPDIR ;;
	absent) input="$repo/missing" ;;
	regular | nonsticky) input="$repo/$kind" ;;
	relative) input=temp ;;
	alias)
		input="$repo/alias"
		expected="$physical"
		;;
	sticky)
		input="$repo/sticky"
		expected="$input"
		;;
	unsafe-fallback)
		input="$repo/nonsticky"
		rmdir -- "$expected" && ln -s "$physical" "$expected" || return 1
		;;
	writable-fallback)
		input="$repo/nonsticky"
		chmod 0777 "$expected" || return 1
		;;
	esac
	if [[ "$kind" != unset ]]; then export TMPDIR="$input"; fi
	got="$(SKILL_DIR="${CODEX_SKILL_MD%/*}" checkout_root="$repo" run_dir="$repo/.gauntlet/ledger" round_n=2 \
		bash -euc "$recipe"$'\nprintf \'%s\\n\' "$approval_dir"')" || rc=$?
	if [[ "$kind" == unsafe-fallback ]]; then
		[[ "$rc" == 1 && ! -d "$physical/skein-triage" && -z "$(ls -A "$physical")" ]]
	elif [[ "$kind" == writable-fallback ]]; then
		[[ "$rc" == 1 && -z "$(ls -A "$expected")" ]]
	else
		[[ "$rc" == 0 && "${got%/*}" == "$expected" && "${got##*/}" == skein-triage.* && -d "$got" &&
			"$(stat -c '%a' "$got" 2>/dev/null || stat -f '%Lp' "$got")" == 700 ]]
	fi
)

rs_approval_recipe="$(sed -n '/^     approval_parent=""$/,/^     commit_message_file=/{s/^     //;p;}' "$CODEX_SKILL_MD")"
rs_raw_tmpdir='approval_dir="$(mktemp -d "${TMPDIR:-/tmp}/skein-triage.XXXXXX")" || exit 1'
for rs_parent_case in unset absent regular relative alias nonsticky sticky unsafe-fallback writable-fallback; do
	if probe_codex_approval_parent "$rs_approval_recipe" "$rs_parent_case"; then
		pass "Round 7 Codex approval parent handles $rs_parent_case"
	else
		fail "Round 7 Codex approval parent mishandles $rs_parent_case"
	fi
	case "$rs_parent_case" in
	unset) rs_parent_mutant='approval_dir="$(mktemp -d "$checkout_root/temp/skein-triage.XXXXXX")"' ;;
	sticky) rs_parent_mutant="${rs_approval_recipe/' || [[ -k "$approval_parent" ]]'/}" ;;
	unsafe-fallback) rs_parent_mutant="$(sed '/gauntlet_state_path_writable/d' <<<"$rs_approval_recipe")" ;;
	writable-fallback) rs_parent_mutant="$(sed '/^  approval_parent_safe || exit 1$/d' <<<"$rs_approval_recipe")" ;;
	*) rs_parent_mutant="$rs_raw_tmpdir" ;;
	esac
	if probe_codex_approval_parent "$rs_parent_mutant" "$rs_parent_case" 2>/dev/null; then
		fail "Round 7 Codex approval parent $rs_parent_case mutation survived"
	else
		pass "Round 7 Codex approval parent $rs_parent_case catches its mutation"
	fi
done

# Claude mirror: the same pins and recipe probe. The pins are harness-neutral;
# the recipe sources the guard through CLAUDE_PLUGIN_ROOT, set per probe.
rs_claude_private_inputs="$(<"$SKILL_MD")"
if codex_triage_private_inputs "$rs_claude_private_inputs" &&
	[[ "$rs_claude_private_inputs" == *'. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh
       approval_round_dir='* ]]; then
	pass "Round 7 Claude triage inputs share a private exclusive lifetime"
else
	fail "Round 7 Claude triage inputs lack a private exclusive lifetime"
fi
for rs_private_pin in '== /* && -d "$TMPDIR"' 'cd -- "$TMPDIR" && pwd -P' '|| [[ -k "$approval_parent" ]]' \
	'approval_round_dir="$run_dir/round-$round_n"' 'gauntlet_state_path_writable "$approval_round_dir"' \
	'approval_dir="$(umask 077 && mktemp -d ' 'verified_paths_file="$approval_dir/' \
	'commit_message_file="$approval_dir/' 'Create both input files exclusively' 'Keep the private directory'; do
	if codex_triage_private_inputs "${rs_claude_private_inputs/"$rs_private_pin"/missing}"; then
		fail "Round 7 Claude triage input pin mutation survived: $rs_private_pin"
	else
		pass "Round 7 Claude triage input pin rejects mutation: $rs_private_pin"
	fi
done
if grep -qF 'approval_dir="$(mktemp -d "${TMPDIR:-/tmp}/skein-triage.XXXXXX")"' "$SKILL_MD"; then
	fail "Round 7 Claude triage still uses the raw TMPDIR approval directory"
else
	pass "Round 7 Claude triage drops the raw TMPDIR approval directory"
fi

rs_claude_approval_recipe="$(sed -n '/^     approval_parent=""$/,/^     commit_message_file=/{s/^     //;p;}' "$SKILL_MD")"
if [[ "$rs_claude_approval_recipe" == *CLAUDE_PLUGIN_ROOT* && "$rs_claude_approval_recipe" != *SKILL_DIR* ]]; then
	pass "Round 7 Claude approval recipe uses the Claude anchor"
else
	fail "Round 7 Claude approval recipe uses the wrong anchor"
fi
for rs_parent_case in unset absent regular relative alias nonsticky sticky unsafe-fallback writable-fallback; do
	if CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" probe_codex_approval_parent "$rs_claude_approval_recipe" "$rs_parent_case"; then
		pass "Round 7 Claude approval parent handles $rs_parent_case"
	else
		fail "Round 7 Claude approval parent mishandles $rs_parent_case"
	fi
	case "$rs_parent_case" in
	unset) rs_parent_mutant='approval_dir="$(mktemp -d "$checkout_root/temp/skein-triage.XXXXXX")"' ;;
	sticky) rs_parent_mutant="${rs_claude_approval_recipe/' || [[ -k "$approval_parent" ]]'/}" ;;
	unsafe-fallback) rs_parent_mutant="$(sed '/gauntlet_state_path_writable/d' <<<"$rs_claude_approval_recipe")" ;;
	writable-fallback) rs_parent_mutant="$(sed '/^  approval_parent_safe || exit 1$/d' <<<"$rs_claude_approval_recipe")" ;;
	*) rs_parent_mutant="$rs_raw_tmpdir" ;;
	esac
	if CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" probe_codex_approval_parent "$rs_parent_mutant" "$rs_parent_case" 2>/dev/null; then
		fail "Round 7 Claude approval parent $rs_parent_case mutation survived"
	else
		pass "Round 7 Claude approval parent $rs_parent_case catches its mutation"
	fi
done

# ---------------------------------------------------------------------------
# Round 1 of the root-cause stop gauntlet: stop_branch, per-stop triage
# reports, manual temp recovery and the inline decision selector.
for rs_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	rs_label="$(basename "$(dirname "$(dirname "$(dirname "$rs_md")")")")"
	while IFS='|' read -r rs_name rs_needle; do
		if [[ "$rs_md" == "$CODEX_SKILL_MD" ]]; then
			case "$rs_name" in
			"helpers enforce the branch" | "pre-commit branch check" | "manual temp recovery") continue ;;
			esac
		fi
		if [[ "$rs_md" == "$SKILL_MD" ]]; then
			case "$rs_name" in
			"helpers enforce the branch" | "pre-commit branch check" | "manual temp recovery") continue ;;
			esac
		fi
		assert_grep_fixed "$rs_md" "$rs_needle" "stop round 1 ($rs_label): $rs_name"
	done <<'PINS'
no review_scope on stop answers|The stop-answer path never compares `review_scope`.
helpers enforce the branch|The helpers independently enforce the stop branch for `--begin-triage`, `--reopen`, `--write-triage-report` and both paths of `--mark-triaged`.
pre-commit branch check|Immediately before committing, reread the guarded stop record and apply the stop branch check to its single open stop.
clean tree covers tracked .gauntlet|The clean-tree check covers tracked changes under `.gauntlet` and `.deep-review` and exempts their untracked runtime state.
keyed report write|then writes `round-N/triage-report-<12hex>.json` atomically using `.triage-report-<12hex>.tmp` in that round.
strict report input|requires exactly one strict JSON object on stdin
sink collects after triage|The sink collects this report's `design_deltas` only after the owning stop is `triaged` with `triage_path: fixer` in that round.
sink selection rule|Select only `triaged` stops with `triage_path: fixer` and `stop_round` equal to that round.
sink legacy fallback|When exactly one stop qualifies and its per-stop report is absent, accept the legacy `triage-report.json` for that stop. If neither eligible report exists, mark collection incomplete.
missing required report is unknown|A missing required triage report, an unsafe, non-regular, malformed or unreadable selected report, or a non-array `design_deltas` value makes the whole collection unknown
sink selects triaged fixer stops|| [.stops[] | select(.status == "triaged" and .triage_path == "fixer") | {key, stop_round}]
sink reads the keyed report|triage_report="$run_dir/round-$round_i/triage-report-$triage_key.json"
sink fallback only for a lone stop|if [[ "$triage_keys" == "$triage_key" && ! -e "$triage_report" && ! -L "$triage_report" ]]; then
sink missing triage report|echo "warning: missing triage report: $report" >&2
runtime-owned keyed names|`round_dir_is_runtime_owned` recognizes `triage-report-<12hex>.json` and `.triage-report-<12hex>.tmp` alongside the root-cause round files. It also recognizes the legacy `triage-report.json` and `.triage-report.tmp`.
manual temp recovery|If a stop mutator refuses because `.root-cause-stop.tmp` or `round-N/.triage-report-<12hex>.tmp` exists, the operator confirms that no gauntlet or helper process is running and that the exact file is untracked in the ledger checkout, then removes that file and resumes.
selector path input|Otherwise run from the verified ledger checkout root with one verbatim `p <path>` line per path in the quoted here-document.
selector call|scripts/decisions-active.sh --temp-output --paths-stdin <<'SKEIN_PATHS'
selector output bound literally|selector_output='<literal path from selector-output=>'
selector read then cleanup|cat -- "$selector_output" || selector_read_exit=$?
selector cleanup after read|rm -f -- "$selector_output" || true
selector read status returned|exit "$selector_read_exit"
selector exit meanings|Exit 0 with a successful output read and empty output means no applicable records. Exit 3 means partial coverage and can supply usable records for the user's decision. Exit 2 means no paths or an invalid invocation. Exit 4 rejects the path input. Exits 5 and 6 mean temp creation or escaping failed.
degraded coverage report|report `Decision records: degraded (<reason>)` using the status and stderr
prompt transport|It escapes angle brackets and non-ASCII characters in the serialized JSON, so even a partial closing tag stays escaped and decoding recovers the original field values.
stop history warns|If stop history cannot be read, print a warning and keep the per-finding table.
PINS
	assert_not_grep "$rs_md" 'review-plan/SKILL\.md' "stop round 1 ($rs_label): triage no longer defers to review-plan's SKILL.md"
	assert_not_grep "$rs_md" 'rm [^|]*(\.root-cause-stop\.tmp|\.triage-report-[^ ]*\.tmp)' \
		"stop round 1 ($rs_label): no automatic writer-temp cleanup"
	if [[ "$(grep -c 'gets stop history from `root-cause-stop.sh --clusters' "$rs_md")" -eq 1 ]]; then
		pass "stop round 1 ($rs_label): the --clusters paragraph appears once"
	else
		fail "stop round 1 ($rs_label): the --clusters paragraph does not appear exactly once"
	fi

	# Execute the selector read-and-cleanup fence with a hostile literal path
	# under errexit and nounset: the file goes away whether the read works.
	rs_fence="$(awk '/^ *selector_output=.<literal path from selector-output=>.$/{on=1} on{sub(/^   /, ""); print} on && /^exit "\$selector_read_exit"$/{exit}' "$rs_md")"
	rs_dir="$(mktemp -d)"
	for rs_read in ok fail; do
		rs_path="$rs_dir/sel out 'q' \$x.txt"
		printf 'records\n' >"$rs_path"
		rs_literal="'${rs_path//\'/\'\\\'\'}'"
		rs_script="${rs_fence/\'<literal path from selector-output=>\'/$rs_literal}"
		[[ "$rs_read" == ok ]] || rs_script="${rs_script/cat -- /false -- }"
		rs_rc=0
		rs_out="$(bash -euo pipefail -c "$rs_script" 2>/dev/null)" || rs_rc=$?
		if [[ -n "$rs_fence" && ! -e "$rs_path" && ("$rs_read:$rs_rc:$rs_out" == "ok:0:records" || ("$rs_read" == fail && "$rs_rc" -ne 0)) ]]; then
			pass "stop round 1 ($rs_label): selector fence cleans up after a $rs_read read"
		else
			fail "stop round 1 ($rs_label): selector fence after a $rs_read read (rc=$rs_rc out=$rs_out left=$([[ -e "$rs_path" ]] && echo yes))"
		fi
	done
	rm -rf -- "$rs_dir"
done

# ---------------------------------------------------------------------------
# Round 2 of the root-cause stop gauntlet: checkout binding, the record
# validator before routing, live-HEAD records, reopened stops, complete
# decision coverage, the clean selector and the shared report parser.
for rs_md in "$SKILL_MD" "$CODEX_SKILL_MD"; do
	rs_label="$(basename "$(dirname "$(dirname "$(dirname "$rs_md")")")")"
	while IFS='|' read -r rs_name rs_needle; do
		assert_grep_fixed "$rs_md" "$rs_needle" "stop round 2 ($rs_label): $rs_name"
	done <<'PINS'
checkout guard call|ledger_path="$(gauntlet_checkout_ledger_path "$ledger_path")" || exit 1
checkout root from the guard|checkout_root="${ledger_path%/.gauntlet/*}"
every resume route is guarded|For ordinary resume and implicit auto-chain resume, run the same guard on the selected existing ledger before routing any stop.
canonical path retained|Retain the returned canonical ledger path for every subsequent helper, including `--prepare-round`.
target ledger refuses on failure|ledger_path="$(gc_ledger_path "$canonical_target"
validator before routing|root-cause-stop.sh --clusters --ledger "$ledger_path"` to enforce the helper's record validator before routing from the guarded record.
sink runs the validator|/lib/root-cause-stop.sh --clusters --ledger "$ledger_path" >/dev/null ||
round field rule|Round fields must be positive integers of at most 15 digits within the ledger round count, and every closed stop must have `triage_round` equal to `stop_round`.
record takes the live HEAD|`--record` requires its supplied `--head-oid` to equal `git rev-parse --verify HEAD` in the ledger checkout.
record HEAD from the bound checkout|using HEAD from `gauntlet_clean_git -C "$checkout_root" rev-parse --verify HEAD`.
reopened stop closes by fixer only|A reopened stop may close only through the fixer path or a subsequent escalation and waiver.
triage guards the checkout|the checkout guard in `references/target-and-resume.md` if it is no longer visible. Apply it before entering triage and before any later stop-state mutation, including escalation and pre-commit.
concrete cluster paths selected|include every concrete file from the `--show` cluster, even if covered by a directory scope token.
selector runs in the checkout|CDPATH='' cd -- "$checkout_root" || exit 1
selector runs scrubbed|gauntlet_clean_command
selector subshell status|) || selector_exit=$?
complete coverage required|Automatic triage, including automatic redesign acceptance, requires exit 0 and a successful read of the complete selection.
incomplete coverage escalates|report `Decision records: degraded (<reason>)` using the status and stderr, classify as `needs_input` and go to step 3.
deep-review exempt too|The clean-tree check covers tracked changes under `.gauntlet` and `.deep-review` and exempts their untracked runtime state.
triage report array deltas|requires exactly one strict JSON object on stdin with an array-valued `design_deltas` field when present.
publication required|Require a successful publication before proceeding.
repair needs a reachable triage commit|commit object reachable from current HEAD in the bound checkout
gate checkout through the clean helper|repo_root="$(gauntlet_clean_git rev-parse --show-toplevel)" || exit 1
PINS
	assert_not_grep "$rs_md" '^ *"[^"]*"/(skills/review-gauntlet/)?scripts/decisions-active\.sh --temp-output' \
		"stop round 2 ($rs_label): the triage selector never runs with the inherited environment"

	# Execute the selector fence from a checkout whose environment points Git at
	# another repository: the records still come from the bound ledger checkout.
	rs_sel_fence="$(awk '/^   \. .*lib\/state-path-guard\.sh$/{on=1; body=""} on{sub(/^   /, ""); body=body $0 "\n"} on && /^printf .selector-exit=/{printf "%s", body; exit}' "$rs_md")"
	rs_dir="$(mktemp -d)"
	rs_dir="$(cd "$rs_dir" && pwd -P)"
	for rs_repo in own foreign; do
		git -C "$rs_dir" init -q "$rs_repo"
		git -C "$rs_dir/$rs_repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m base
	done
	mkdir -p "$rs_dir/own/docs/decisions" "$rs_dir/own/docs/dev_plans" "$rs_dir/own/.gauntlet"
	printf '# Plan\n' >"$rs_dir/own/docs/dev_plans/plan.md"
	printf '# Bound\n\n**Status**: active\n**Date**: 2026-11-24\n**Applies to**: lib/foo.sh\n**Supersedes**: none\n**Superseded by**: none\n**Source plan**: docs/dev_plans/plan.md\n\n## Decision\nKeep it.\n## Why\nBecause.\n' \
		>"$rs_dir/own/docs/decisions/20260101-bound.md"
	printf '{"rounds":[]}\n' >"$rs_dir/own/.gauntlet/ledger-claude-t-000000000000.json"
	if [[ "$rs_label" == skein ]]; then
		rs_anchor=(CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein")
	else
		rs_anchor=(SKILL_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet")
	fi
	rs_script="ledger_path=.gauntlet/ledger-claude-t-000000000000.json
${rs_sel_fence/p <path>/p lib/foo.sh}"
	rs_rc=0
	rs_out="$(cd "$rs_dir/own" && env "${rs_anchor[@]}" GIT_DIR="$rs_dir/foreign/.git" GIT_WORK_TREE="$rs_dir/foreign" \
		bash -c "$rs_script" 2>/dev/null)" || rs_rc=$?
	rs_file="$(sed -n 's/^selector-output=//p' <<<"$rs_out")"
	if [[ -n "$rs_sel_fence" && "$rs_rc" -eq 0 ]] && grep -Fxq 'selector-exit=0' <<<"$rs_out" &&
		[[ -n "$rs_file" ]] && grep -Fq '20260101-bound.md' "$rs_file"; then
		pass "stop round 2 ($rs_label): the selector fence reads the bound checkout's decisions under a redirected Git env"
	else
		fail "stop round 2 ($rs_label): selector fence under a redirected Git env (rc=$rs_rc out=$rs_out)"
	fi
	[[ -z "$rs_file" ]] || rm -f -- "$rs_file"
	rm -rf -- "$rs_dir"
done
assert_grep_fixed "$CODEX_SKILL_MD" 'echo "warning: missing quick-mode fixer report: $report" >&2' \
	"stop round 2 (skein-codex): an absent prepared quick-mode report is incomplete collection"
while IFS='|' read -r rs_name rs_needle; do
	assert_grep_fixed "$CODEX_SKILL_MD" "$rs_needle" "stop round 3 (skein-codex): $rs_name"
done <<'PINS'
scope resolution uses bound checkout|local repo_root="${checkout_root:-}"
sink uses the bound checkout|REPO_ROOT="${checkout_root:-}"
report root uses the ledger spelling|REPO_ROOT="${ledger_path%/.gauntlet/*}"
report hook uses the clean environment|gauntlet_clean_command "$SKILL_DIR"/scripts/report-hook.sh --root "$REPO_ROOT" --out "$report_out"
round OIDs use the clean checkout|gauntlet_clean_git -C "$checkout_root" rev-parse --verify HEAD
verification uses the clean checkout|gauntlet_clean_git -C "$checkout_root" diff --stat <pre-dispatch-oid>
automatic paths require stop HEAD|For automatic triage, both `--begin-triage` and the redesign path require HEAD to equal `stop_head_oid`.
round seam write uses shared publisher|gauntlet_guarded_atomic_generate "$seam_tripwire_file" "$run_dir/.seam-tripwire.tmp"
PINS

rs_dir="$(mktemp -d)"
rs_claim_fence="$(sed -n '/^  claimed_args=(/,/^  # One key list from both sources\./p' "$CODEX_SKILL_MD")"
printf '{}\n' >"$rs_dir/annotated-envelope.json"
rs_extract_claims() {
	printf '%s\n' "$1" >"$rs_dir/fixer-report.json"
	SKILL_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet" gate_out_dir="$rs_dir" \
		claimed_findings_file="$rs_dir/claimed-findings.jsonl" verified_fixer_claim_indexes_json="$2" \
		bash -euo pipefail -c '. "$SKILL_DIR/lib/state-path-guard.sh"; eval "$1"' _ "$rs_claim_fence"
}
if rs_extract_claims '{"claimed":[{"summary":"rejected"},{"summary":"verified"}]}' '[1]' &&
	[[ "$(jq -rs 'map(.summary) | join(",")' "$rs_dir/claimed-findings.jsonl")" == verified ]]; then
	pass "stop round 3 (skein-codex): claim extraction excludes a rejected fixer claim"
else
	fail "stop round 3 (skein-codex): claim extraction excludes a rejected fixer claim"
fi
for rs_claim_report in '{}' '{"claimed":null}' '{"claimed":[]}'; do
	if rs_extract_claims "$rs_claim_report" '[]' && [[ ! -s "$rs_dir/claimed-findings.jsonl" ]] &&
		! rs_extract_claims "$rs_claim_report" '[0]' 2>/dev/null; then
		pass "Codex verified claims normalize $rs_claim_report and still reject an out-of-range index"
	else
		fail "Codex verified claims normalize $rs_claim_report and still reject an out-of-range index"
	fi
done
if ! rs_extract_claims '{"claimed":false}' '[]' 2>/dev/null &&
	! rs_extract_claims '{"claimed":[{"summary":"invalid","line":NaN}]}' '[0]' 2>/dev/null; then
	pass "Codex verified claims refuse malformed claims and non-finite numbers"
else
	fail "Codex verified claims refuse malformed claims and non-finite numbers"
fi
rs_full_claim_fence="$(sed -n '/^  claimed_args=(/,/^    | sort -u > "$claimed_keys_file"/p' "$CODEX_SKILL_MD")"
rs_writer_fence="$(sed -n '/^  root_cause_args=(/,/^  unreported_root_causes=/p' "$CODEX_SKILL_MD")"
rs_claim_run="$rs_dir/.gauntlet/ledger"
git init -q "$rs_dir"
mkdir -p "$rs_claim_run/round-1"
printf '%s\n' '{"findings":[{"file":"a.sh","line":1,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"applier","text":"t"}}]}' \
	>"$rs_claim_run/round-1/annotated-envelope.json"
printf '%s\n' '[{"file":"a.sh","line":1,"status":"applied"}]' >"$rs_claim_run/round-1/manifest.json"
cat >"$rs_claim_run/round-1/fixer-report.json" <<'JSON'
{"claimed":[{"file":"a.sh","line":1,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"first","text":"t"}},{"file":"a.sh","line":2,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"rejected","text":"t"}},{"file":"a.sh","line":1,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"second","text":"t"}}]}
JSON
rs_capture_claims() {
	local fence="$1" round_dir="$rs_claim_run/round-1" result
	result="$(SKILL_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet" gate_out_dir="$round_dir" \
		run_dir="$rs_claim_run" round_n=1 auto_fix_manifest="$round_dir/manifest.json" verified_fixer_claim_indexes_json='[0,2]' \
		claimed_findings_file="$round_dir/claimed-findings.jsonl" claimed_keys_file="$round_dir/claimed-keys.txt" \
		bash -euo pipefail -c '. "$SKILL_DIR/lib/state-path-guard.sh"; eval "$1"; eval "$2"; printf "%s\n" "$unreported_root_causes"' \
		_ "$fence" "$rs_writer_fence")" || return 1
	[[ "$result" == 0 && "$(wc -l <"$round_dir/claimed-keys.txt" | tr -d ' ')" == 1 ]] &&
		jq -es 'map(.mechanism) == ["first", "second"]' "$round_dir/root-causes.jsonl" >/dev/null
}
if rs_capture_claims "$rs_full_claim_fence"; then
	pass "Codex root-cause production wiring preserves two verified causes at the same key and line as an applier claim"
else
	fail "Codex root-cause production wiring dropped or substituted a cause"
fi
if [[ -f "$rs_claim_run/round-1/root-causes.jsonl" ]]; then
	mv "$rs_claim_run/round-1/root-causes.jsonl" "$rs_dir/baseline-root-causes.jsonl"
fi
rs_claim_mutant="$(sed '/if \[\[ -n "$verified_claims" \]\]; then printf/d' <<<"$rs_full_claim_fence")"
if rs_capture_claims "$rs_claim_mutant"; then
	fail "Codex root-cause production wiring survived removal of the verified input"
else
	pass "Codex root-cause production wiring detects missing verified input"
fi
rm -rf -- "${rs_dir:?}"

rs_dir="$(mktemp -d)"
mkdir -p "$rs_dir/shim/lib" "$rs_dir/shim/scripts" "$rs_dir/own" "$rs_dir/foreign"
git -C "$rs_dir/own" init -q
git -C "$rs_dir/foreign" init -q
ln -s "$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh" "$rs_dir/shim/lib/"
printf '%s\n' '{"trivial_envelope":{"findings":[]}}' >"$rs_dir/foreign/route_output.json"
cat >"$rs_dir/shim/scripts/apply-auto-fix-code.sh" <<'SH'
#!/bin/bash
set -euo pipefail
[[ -z "${GIT_WORK_TREE+x}${GIT_INDEX_FILE+x}${GIT_DIR+x}" ]] || exit 1
[[ "$(git rev-parse --show-toplevel)" -ef "${3%/*}" ]] || exit 1
jq -e '.findings == []' "$3" >/dev/null
SH
chmod +x "$rs_dir/shim/scripts/apply-auto-fix-code.sh"
rs_applier="$(sed -n '/^  jq -c .*trivial_envelope.* route_output.json/,/^  )$/p' "$CODEX_SKILL_MD")"
rs_run_applier() (
	cd "$rs_dir/foreign" || exit 1
	SKILL_DIR="$rs_dir/shim" checkout_root="$rs_dir/own" gate_out_dir="$rs_dir/own" \
		GIT_WORK_TREE="$rs_dir/foreign" GIT_INDEX_FILE="$rs_dir/foreign/index" GIT_DIR="$rs_dir/foreign/.git" \
		bash -euo pipefail -c "$1"
)
if [[ -n "$rs_applier" ]] && rs_run_applier "$rs_applier"; then
	pass "Codex applier fence uses the checked checkout and scrubbed Git environment"
else
	fail "Codex applier fence escaped its checked checkout or index"
fi
for rs_mutation in '/cd -- "$checkout_root"/d' 's/gauntlet_clean_git_environment //'; do
	if rs_run_applier "$(sed "$rs_mutation" <<<"$rs_applier")"; then
		fail "Codex applier fence mutant survived: $rs_mutation"
	else
		pass "Codex applier fence rejected mutant: $rs_mutation"
	fi
done
rm -rf -- "${rs_dir:?}"

while IFS='|' read -r rs_name rs_needle; do
	assert_grep_fixed "$SKILL_MD" "$rs_needle" "stop round 3 (skein): $rs_name"
done <<'PINS'
ordinary reports validate strictly|as raw UTF-8 JSON with `iconv` and `lib/strict-report.jq` before extracting data.
scope resolution uses bound checkout|local repo_root="${checkout_root:-}"
sink uses the bound checkout|REPO_ROOT="${checkout_root:-}"
report root uses the ledger spelling|repo_root="${ledger_path%/.gauntlet/*}"
report hook uses the clean environment|gauntlet_clean_command "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/scripts/report-hook.sh \
round OIDs use the clean checkout|gauntlet_clean_git -C "$checkout_root" rev-parse --verify HEAD
verification uses the clean checkout|gauntlet_clean_git -C "$checkout_root" diff --stat <pre-dispatch-oid>
automatic paths require stop HEAD|For automatic triage, both `--begin-triage` and the redesign path require HEAD to equal `stop_head_oid`.
round seam write uses shared publisher|gauntlet_guarded_atomic_generate "$seam_tripwire_file" "$run_dir/.seam-tripwire.tmp"
PINS

rs_dir="$(mktemp -d)"
rs_claim_fence="$(sed -n '/^  claimed_args=(/,/^  # One key list from both sources\./p' "$SKILL_MD")"
printf '{}\n' >"$rs_dir/annotated-envelope.json"
rs_extract_claims() {
	printf '%s\n' "$1" >"$rs_dir/fixer-report.json"
	CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" gate_out_dir="$rs_dir" \
		claimed_findings_file="$rs_dir/claimed-findings.jsonl" verified_fixer_claim_indexes_json="$2" \
		bash -euo pipefail -c '. "$CLAUDE_PLUGIN_ROOT/skills/review-gauntlet/lib/state-path-guard.sh"; eval "$1"' _ "$rs_claim_fence"
}
if rs_extract_claims '{"claimed":[{"summary":"rejected"},{"summary":"verified"}]}' '[1]' &&
	[[ "$(jq -rs 'map(.summary) | join(",")' "$rs_dir/claimed-findings.jsonl")" == verified ]]; then
	pass "stop round 3 (skein): claim extraction excludes a rejected fixer claim"
else
	fail "stop round 3 (skein): claim extraction excludes a rejected fixer claim"
fi
for rs_claim_report in '{}' '{"claimed":null}' '{"claimed":[]}'; do
	if rs_extract_claims "$rs_claim_report" '[]' && [[ ! -s "$rs_dir/claimed-findings.jsonl" ]] &&
		! rs_extract_claims "$rs_claim_report" '[0]' 2>/dev/null; then
		pass "Claude verified claims normalize $rs_claim_report and still reject an out-of-range index"
	else
		fail "Claude verified claims normalize $rs_claim_report and still reject an out-of-range index"
	fi
done
if ! rs_extract_claims '{"claimed":false}' '[]' 2>/dev/null &&
	! rs_extract_claims '{"claimed":[{"summary":"invalid","line":NaN}]}' '[0]' 2>/dev/null; then
	pass "Claude verified claims refuse malformed claims and non-finite numbers"
else
	fail "Claude verified claims refuse malformed claims and non-finite numbers"
fi
rs_full_claim_fence="$(sed -n '/^  claimed_args=(/,/^    | sort -u > "$claimed_keys_file"/p' "$SKILL_MD")"
rs_writer_fence="$(sed -n '/^  root_cause_args=(/,/^  unreported_root_causes=/p' "$SKILL_MD")"
rs_claim_run="$rs_dir/.gauntlet/ledger"
git init -q "$rs_dir"
mkdir -p "$rs_claim_run/round-1"
mv "$rs_dir/annotated-envelope.json" "$rs_claim_run/round-1/"
cat >"$rs_claim_run/round-1/fixer-report.json" <<'JSON'
{"claimed":[{"file":"a.sh","line":1,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"first","text":"t"}},{"file":"a.sh","line":2,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"rejected","text":"t"}},{"file":"a.sh","line":3,"category":"Logic","summary":"shared","root_cause":{"label":"other","mechanism":"second","text":"t"}}]}
JSON
rs_capture_claims() {
	local fence="$1" round_dir="$rs_claim_run/round-1" result
	result="$(CLAUDE_PLUGIN_ROOT="$ROOT_DIR/plugins/skein" gate_out_dir="$round_dir" \
		run_dir="$rs_claim_run" round_n=1 verified_fixer_claim_indexes_json='[0,2]' \
		claimed_findings_file="$round_dir/claimed-findings.jsonl" claimed_keys_file="$round_dir/claimed-keys.txt" \
		bash -euo pipefail -c '. "$CLAUDE_PLUGIN_ROOT/skills/review-gauntlet/lib/state-path-guard.sh"; eval "$1"; eval "$2"; printf "%s\n" "$unreported_root_causes"' \
		_ "$fence" "$rs_writer_fence")" || return 1
	[[ "$result" == 0 && "$(wc -l <"$round_dir/claimed-keys.txt" | tr -d ' ')" == 1 ]] &&
		jq -es 'map(.mechanism) == ["first", "second"]' "$round_dir/root-causes.jsonl" >/dev/null
}
if rs_capture_claims "$rs_full_claim_fence"; then
	pass "Claude root-cause production wiring preserves two verified causes sharing one key"
else
	fail "Claude root-cause production wiring dropped or substituted a cause"
fi
if [[ -f "$rs_claim_run/round-1/root-causes.jsonl" ]]; then
	mv "$rs_claim_run/round-1/root-causes.jsonl" "$rs_dir/baseline-root-causes.jsonl"
fi
rs_claim_mutant="$(sed '/if \[\[ -n "$verified_claims" \]\]; then printf/d' <<<"$rs_full_claim_fence")"
if rs_capture_claims "$rs_claim_mutant"; then
	fail "Claude root-cause production wiring survived removal of the verified input"
else
	pass "Claude root-cause production wiring detects missing verified input"
fi
rm -rf -- "${rs_dir:?}"

rs_dir="$(mktemp -d)"
mkdir -p "$rs_dir/shim/skills/review-gauntlet/lib" "$rs_dir/shim/skills/review-gauntlet/scripts" "$rs_dir/own" "$rs_dir/foreign"
git -C "$rs_dir/own" init -q
git -C "$rs_dir/foreign" init -q
ln -s "$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh" "$rs_dir/shim/skills/review-gauntlet/lib/"
printf '%s\n' '{"trivial_envelope":{"findings":[]}}' >"$rs_dir/foreign/route_output.json"
cat >"$rs_dir/shim/skills/review-gauntlet/scripts/apply-auto-fix-code.sh" <<'SH'
#!/bin/bash
set -euo pipefail
[[ -z "${GIT_WORK_TREE+x}${GIT_INDEX_FILE+x}${GIT_DIR+x}" ]] || exit 1
[[ "$(git rev-parse --show-toplevel)" -ef "${3%/*}" ]] || exit 1
jq -e '.findings == []' "$3" >/dev/null
SH
chmod +x "$rs_dir/shim/skills/review-gauntlet/scripts/apply-auto-fix-code.sh"
rs_applier="$(sed -n '/^  jq -c .*trivial_envelope.* route_output.json/,/^  )$/p' "$SKILL_MD")"
rs_run_applier() (
	cd "$rs_dir/foreign" || exit 1
	CLAUDE_PLUGIN_ROOT="$rs_dir/shim" checkout_root="$rs_dir/own" gate_out_dir="$rs_dir/own" \
		GIT_WORK_TREE="$rs_dir/foreign" GIT_INDEX_FILE="$rs_dir/foreign/index" GIT_DIR="$rs_dir/foreign/.git" \
		bash -euo pipefail -c "$1"
)
if [[ -n "$rs_applier" ]] && rs_run_applier "$rs_applier"; then
	pass "Claude applier fence uses the checked checkout and scrubbed Git environment"
else
	fail "Claude applier fence escaped its checked checkout or index"
fi
for rs_mutation in '/cd -- "$checkout_root"/d' 's/gauntlet_clean_git_environment //'; do
	if rs_run_applier "$(sed "$rs_mutation" <<<"$rs_applier")"; then
		fail "Claude applier fence mutant survived: $rs_mutation"
	else
		pass "Claude applier fence rejected mutant: $rs_mutation"
	fi
done
rm -rf -- "${rs_dir:?}"

echo ""
probe_reopened_resume() {
	awk '
		/^\| Reopened `pending_triage` without `triage_start_oid`/ &&
			/fixer path at step 4/ && /current HEAD/ && /skip the `stop_head_oid` comparison/ { reopened = NR }
		/^\| Automatic `pending_triage` without `triage_start_oid`/ {
			if (!reopened || reopened >= NR) exit 1
			automatic++
		}
		END { if (!reopened || automatic != 2) exit 1 }
	' "$1"
}

rs_dir="$(mktemp -d)"
if probe_reopened_resume "$CODEX_SKILL_MD"; then
	pass "Codex resume routes a reopened stop directly to the fixer path"
else
	fail "Codex resume lacks the reopened stop route"
fi
sed '/^| Reopened `pending_triage` without `triage_start_oid`/d' "$CODEX_SKILL_MD" >"$rs_dir/no-reopened-resume.md"
if probe_reopened_resume "$rs_dir/no-reopened-resume.md"; then
	fail "Codex resume accepted the missing reopened row"
else
	pass "Codex resume catches the missing reopened row"
fi

probe_closed_resume() {
	local step repair
	step="$(grep '^5\. The close helpers' "$1")" || return 1
	repair="$(grep -E '^\| `triaged` at the last ledger round' "$1")" || return 1
	[[ "$step" != *--mark-epoch* && "$repair" != *--mark-epoch* && "$repair" != *gauntlet_guarded_atomic_generate* ]]
}
if probe_closed_resume "$CODEX_SKILL_MD"; then
	pass "Codex continuation leaves epoch and seam writes to the close helper"
else
	fail "Codex repeats a completed close write"
fi
sed '/^| `triaged` at the last ledger round/s/$/ Run --mark-epoch again./' "$CODEX_SKILL_MD" >"$rs_dir/repeated-close.md"
if probe_closed_resume "$rs_dir/repeated-close.md"; then
	fail "Codex continuation accepted the repeated epoch write"
else
	pass "Codex continuation catches the repeated epoch write"
fi

assert_grep_fixed "$CODEX_SKILL_MD" 'Before any gate, call `"$SKILL_DIR"/lib/root-cause-stop.sh --repair-triage --ledger "$ledger_path"`' \
	"Codex closed-stop continuation repairs the ledger before gates"
assert_grep_fixed "$CODEX_SKILL_MD" 'Call `"$SKILL_DIR"/lib/root-cause-stop.sh --resume-triage --ledger "$ledger_path"`. Exit 0 closes the stop and selects a full pass at the next round.' \
	"Codex pending-stop continuation attempts commit recovery before escalation"

probe_resume_round_boundary() {
	local repair waived fallback
	repair="$(grep -F '| `triaged` at the last ledger round |' "$1")" || return 1
	waived="$(grep -F '| `waived` | Use the normal next-round decision' "$1")" || return 1
	fallback="$(grep -E '^\| No open stop, non-terminal last decision' "$1")" || return 1
	[[ "$repair" == *'After repair, skip the `--check` rerun when `stop_round` for the repaired stop equals the ledger round count.'* &&
		"$waived" == *'If `stop_round` for the waived stop equals the ledger round count, skip the `--check` rerun'* &&
		"$fallback" == *'no closed stop at the last round | Rerun '* ]]
}
if probe_resume_round_boundary "$CODEX_SKILL_MD"; then
	pass "Codex resumes a repaired or waived stop at the next round before checking a second key"
else
	fail "Codex resume can record a second key at the same stop round"
fi
for r6_clause in repair waived fallback; do
	case "$r6_clause" in
	repair) r6_mutation='s/After repair, skip the `--check` rerun when `stop_round` for the repaired stop equals the ledger round count. //' ;;
	waived) r6_mutation='s/skip the `--check` rerun and continue/continue/' ;;
	fallback) r6_mutation='s/, and no closed stop at the last round//' ;;
	esac
	sed "$r6_mutation" "$CODEX_SKILL_MD" >"$rs_dir/check-too-early.md"
	if probe_resume_round_boundary "$rs_dir/check-too-early.md"; then
		fail "Codex resume accepts a premature check in the $r6_clause row"
	else
		pass "Codex resume catches the premature-check $r6_clause mutation"
	fi
done

rs_codex_skill="$(dirname "$CODEX_SKILL_MD")"
rs_publish_fence="$(sed -n '/^"\$SKILL_DIR"\/lib\/publish-fixer-report.sh /p' "$CODEX_SKILL_MD")"
mkdir -p "$rs_dir/shim" "$rs_dir/skill/lib"
git init -q "$rs_dir"
cp "$rs_codex_skill/lib/"{state-path-guard.sh,strict-report.jq} "$rs_dir/skill/lib/"
command -v jq >"$rs_dir/shim/real-jq"
cat >"$rs_dir/shim/jq" <<'SHIM'
#!/bin/bash
real_jq="$(cat "${0%/*}/real-jq")"
"$real_jq" "$@" || exit $?
if [[ "$1" == -ejRs && -n "${replace_report:-}" ]]; then
	# This runs after validation read the bytes and before the caller publishes.
	printf '%s\n' '{"claimed":[9],"quarantined":[9],"design_deltas":[9]}' >"$replace_report"
fi
SHIM
chmod +x "$rs_dir/shim/jq"
probe_fixer_publication() (
	local helper="$1" cell="$2" rc=0
	local -a reports=("$rs_dir/one.json")
	[[ -n "$rs_publish_fence" ]] || return 1
	cp "$helper" "$rs_dir/skill/lib/publish-fixer-report.sh"
	printf '  {"claimed":[1], "quarantined":[2], "design_deltas":[3]}\r\n\n' >"$rs_dir/one.json"
	cp "$rs_dir/one.json" "$rs_dir/expected.json"
	printf '%s\n' '{"claimed":[4],"quarantined":[5],"design_deltas":[6]}' >"$rs_dir/two.json"
	if [[ "$cell" != single ]]; then reports+=("$rs_dir/two.json"); fi
	if [[ "$cell" == duplicate ]]; then
		printf '%s\n' '{"claimed":[],"quarantined":[],"design_deltas":[],"meta":{"n":1,"n":2}}' >"$rs_dir/two.json"
	fi
	if [[ "$cell" == nul ]]; then printf '\0' >>"$rs_dir/two.json"; fi
	rm -f -- "$rs_dir/fixer-report.json"
	PATH="$rs_dir/shim:$PATH" replace_report="$rs_dir/one.json" SKILL_DIR="$rs_dir/skill" gate_out_dir="$rs_dir" \
		bash -euo pipefail -c 'fence="$1"; shift; raw_fixer_reports=("$@"); eval "$fence"' \
		_ "$rs_publish_fence" "${reports[@]}" || rc=$?
	case "$cell" in
	single) [[ "$rc" == 0 ]] && cmp -s "$rs_dir/expected.json" "$rs_dir/fixer-report.json" ;;
	multi)
		[[ "$rc" == 0 ]] &&
			jq -e '. == {claimed:[1,4], quarantined:[2,5], design_deltas:[3,6]}' "$rs_dir/fixer-report.json" >/dev/null
		;;
	duplicate | nul) [[ "$rc" != 0 && ! -e "$rs_dir/fixer-report.json" ]] ;;
	esac
)
rs_publisher="$rs_codex_skill/lib/publish-fixer-report.sh"
for rs_cell in single multi duplicate nul; do
	if probe_fixer_publication "$rs_publisher" "$rs_cell" 2>/dev/null; then
		pass "Codex fixer publication: $rs_cell"
	else
		fail "Codex fixer publication: $rs_cell"
	fi
done
for rs_cell in single multi duplicate; do
	case "$rs_cell" in
	single) rs_mutation='s@gauntlet_guarded_atomic_write "\$target" "" fixer-report replace .*@gauntlet_guarded_atomic_generate "$target" "" fixer-report replace cat -- "$1" ||@' ;;
	multi)
		rs_mutation='s#printf .* |#cat -- "$@" |#'
		;;
	duplicate) rs_mutation='s/\$raw | strict_report/\$raw | fromjson/' ;;
	esac
	sed "$rs_mutation" "$rs_publisher" >"$rs_dir/publisher-mutant.sh"
	chmod +x "$rs_dir/publisher-mutant.sh"
	if cmp -s "$rs_publisher" "$rs_dir/publisher-mutant.sh" || ! bash -n "$rs_dir/publisher-mutant.sh" ||
		probe_fixer_publication "$rs_dir/publisher-mutant.sh" "$rs_cell" 2>/dev/null; then
		fail "Codex fixer publication: $rs_cell mutation survived"
	else
		pass "Codex fixer publication: $rs_cell catches its mutation"
	fi
done
probe_publisher_cli() (
	local tool="$1" rc=0
	[[ -x "$tool" ]] || return 1
	"$tool" --help >"$rs_dir/stdout" 2>"$rs_dir/stderr" &&
		grep -Fq 'usage: publish-fixer-report.sh' "$rs_dir/stdout" || return 1
	"$tool" >"$rs_dir/stdout" 2>"$rs_dir/stderr" || rc=$?
	[[ "$rc" == 2 ]] && grep -Fq 'usage: publish-fixer-report.sh' "$rs_dir/stderr" || return 1
	rc=0
	"$tool" "$rs_dir/out" "$rs_dir/missing" >"$rs_dir/stdout" 2>"$rs_dir/stderr" || rc=$?
	[[ "$rc" == 1 ]] && grep -Fq "expected a readable regular report at $rs_dir/missing" "$rs_dir/stderr"
)
if probe_publisher_cli "$rs_publisher"; then
	pass "Codex publisher runs directly, supports help and explains input failures"
else
	fail "Codex publisher CLI contract"
fi
sed 's/--help | -h)/--unused-help)/' "$rs_publisher" >"$rs_dir/skill/lib/publish-fixer-report.sh"
chmod +x "$rs_dir/skill/lib/publish-fixer-report.sh"
if probe_publisher_cli "$rs_dir/skill/lib/publish-fixer-report.sh"; then
	fail "Codex publisher help mutation survived"
else
	pass "Codex publisher CLI catches removal of help"
fi
rm -rf -- "${rs_dir:?}"

rs_dir="$(mktemp -d)"
if probe_reopened_resume "$SKILL_MD"; then
	pass "Claude resume routes a reopened stop directly to the fixer path"
else
	fail "Claude resume lacks the reopened stop route"
fi
sed '/^| Reopened `pending_triage` without `triage_start_oid`/d' "$SKILL_MD" >"$rs_dir/no-reopened-resume.md"
if probe_reopened_resume "$rs_dir/no-reopened-resume.md"; then
	fail "Claude resume accepted the missing reopened row"
else
	pass "Claude resume catches the missing reopened row"
fi
if probe_closed_resume "$SKILL_MD"; then
	pass "Claude continuation leaves epoch and seam writes to the close helper"
else
	fail "Claude repeats a completed close write"
fi
sed '/^| `triaged` at the last ledger round/s/$/ Run --mark-epoch again./' "$SKILL_MD" >"$rs_dir/repeated-close.md"
if probe_closed_resume "$rs_dir/repeated-close.md"; then
	fail "Claude continuation accepted the repeated epoch write"
else
	pass "Claude continuation catches the repeated epoch write"
fi

assert_grep_fixed "$SKILL_MD" 'Before any gate, call `"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/root-cause-stop.sh --repair-triage --ledger "$ledger_path"`' \
	"Claude closed-stop continuation repairs the ledger before gates"
assert_grep_fixed "$SKILL_MD" 'Call `"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/root-cause-stop.sh --resume-triage --ledger "$ledger_path"`. Exit 0 closes the stop and selects a full pass at the next round.' \
	"Claude pending-stop continuation attempts commit recovery before escalation"

if probe_resume_round_boundary "$SKILL_MD"; then
	pass "Claude resumes a repaired or waived stop at the next round before checking a second key"
else
	fail "Claude resume can record a second key at the same stop round"
fi
for r6_clause in repair waived fallback; do
	case "$r6_clause" in
	repair) r6_mutation='s/After repair, skip the `--check` rerun when `stop_round` for the repaired stop equals the ledger round count. //' ;;
	waived) r6_mutation='s/skip the `--check` rerun and continue/continue/' ;;
	fallback) r6_mutation='s/, and no closed stop at the last round//' ;;
	esac
	sed "$r6_mutation" "$SKILL_MD" >"$rs_dir/claude-check-too-early.md"
	if probe_resume_round_boundary "$rs_dir/claude-check-too-early.md"; then
		fail "Claude resume accepts a premature check in the $r6_clause row"
	else
		pass "Claude resume catches the premature-check $r6_clause mutation"
	fi
done

# The Claude fence names the helper through ${CLAUDE_PLUGIN_ROOT}; it runs
# against a fixture plugin root so each mutant replaces only the helper.
rs_claude_publish_fence="$(sed -En '/^(bash )?"\$\{CLAUDE_PLUGIN_ROOT\}"\/skills\/review-gauntlet\/lib\/publish-fixer-report.sh /p' "$SKILL_MD")"
rs_claude_lib="$(dirname "$SKILL_MD")/lib"
rs_claude_fixture_lib="$rs_dir/plugin/skills/review-gauntlet/lib"
mkdir -p "$rs_dir/shim" "$rs_claude_fixture_lib"
git init -q "$rs_dir"
cp "$rs_claude_lib/"{state-path-guard.sh,strict-report.jq} "$rs_claude_fixture_lib/"
command -v jq >"$rs_dir/shim/real-jq"
cat >"$rs_dir/shim/jq" <<'SHIM'
#!/bin/bash
real_jq="$(cat "${0%/*}/real-jq")"
"$real_jq" "$@" || exit $?
if [[ "$1" == -ejRs && -n "${replace_report:-}" ]]; then
	# This runs after validation read the bytes and before the caller publishes.
	printf '%s\n' '{"claimed":[9],"quarantined":[9],"design_deltas":[9]}' >"$replace_report"
fi
SHIM
chmod +x "$rs_dir/shim/jq"
probe_claude_fixer_publication() (
	local helper="$1" cell="$2" rc=0
	local -a reports=("$rs_dir/one.json")
	[[ -n "$rs_claude_publish_fence" ]] || return 1
	cp "$helper" "$rs_claude_fixture_lib/publish-fixer-report.sh"
	printf '  {"claimed":[1], "quarantined":[2], "design_deltas":[3]}\r\n\n' >"$rs_dir/one.json"
	cp "$rs_dir/one.json" "$rs_dir/expected.json"
	printf '%s\n' '{"claimed":[4],"quarantined":[5],"design_deltas":[6]}' >"$rs_dir/two.json"
	if [[ "$cell" != single ]]; then reports+=("$rs_dir/two.json"); fi
	if [[ "$cell" == duplicate ]]; then
		printf '%s\n' '{"claimed":[],"quarantined":[],"design_deltas":[],"meta":{"n":1,"n":2}}' >"$rs_dir/two.json"
	fi
	if [[ "$cell" == nul ]]; then printf '\0' >>"$rs_dir/two.json"; fi
	rm -f -- "$rs_dir/fixer-report.json"
	PATH="$rs_dir/shim:$PATH" replace_report="$rs_dir/one.json" CLAUDE_PLUGIN_ROOT="$rs_dir/plugin" gate_out_dir="$rs_dir" \
		bash -euo pipefail -c 'fence="$1"; shift; raw_fixer_reports=("$@"); eval "$fence"' \
		_ "$rs_claude_publish_fence" "${reports[@]}" || rc=$?
	case "$cell" in
	single) [[ "$rc" == 0 ]] && cmp -s "$rs_dir/expected.json" "$rs_dir/fixer-report.json" ;;
	multi)
		[[ "$rc" == 0 ]] &&
			jq -e '. == {claimed:[1,4], quarantined:[2,5], design_deltas:[3,6]}' "$rs_dir/fixer-report.json" >/dev/null
		;;
	duplicate | nul) [[ "$rc" != 0 && ! -e "$rs_dir/fixer-report.json" ]] ;;
	esac
)
rs_claude_publisher="$rs_claude_lib/publish-fixer-report.sh"
for rs_cell in single multi duplicate nul; do
	if probe_claude_fixer_publication "$rs_claude_publisher" "$rs_cell" 2>/dev/null; then
		pass "Claude fixer publication: $rs_cell"
	else
		fail "Claude fixer publication: $rs_cell"
	fi
done
for rs_cell in single multi duplicate; do
	case "$rs_cell" in
	single) rs_mutation='s@gauntlet_guarded_atomic_write "\$target" "" fixer-report replace .*@gauntlet_guarded_atomic_generate "$target" "" fixer-report replace cat -- "$1" ||@' ;;
	multi) rs_mutation='s#printf .* |#cat -- "$@" |#' ;;
	duplicate) rs_mutation='s/\$raw | strict_report/\$raw | fromjson/' ;;
	esac
	sed "$rs_mutation" "$rs_claude_publisher" >"$rs_dir/claude-publisher-mutant.sh"
	chmod +x "$rs_dir/claude-publisher-mutant.sh"
	if cmp -s "$rs_claude_publisher" "$rs_dir/claude-publisher-mutant.sh" || ! bash -n "$rs_dir/claude-publisher-mutant.sh" ||
		probe_claude_fixer_publication "$rs_dir/claude-publisher-mutant.sh" "$rs_cell" 2>/dev/null; then
		fail "Claude fixer publication: $rs_cell mutation survived"
	else
		pass "Claude fixer publication: $rs_cell catches its mutation"
	fi
done
if [[ "$rs_claude_publish_fence" == '"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/publish-fixer-report.sh '* ]]; then
	pass "Claude invokes the fixer publisher directly"
else
	fail "Claude fixer publisher fence is not a direct invocation"
fi
if probe_publisher_cli "$rs_claude_publisher"; then
	pass "Claude publisher runs directly, supports help and explains input failures"
else
	fail "Claude publisher CLI contract"
fi
sed 's/--help | -h)/--unused-help)/' "$rs_claude_publisher" >"$rs_claude_fixture_lib/publish-fixer-report.sh"
chmod +x "$rs_claude_fixture_lib/publish-fixer-report.sh"
if probe_publisher_cli "$rs_claude_fixture_lib/publish-fixer-report.sh"; then
	fail "Claude publisher help mutation survived"
else
	pass "Claude publisher CLI catches removal of help"
fi
rm -rf -- "${rs_dir:?}"

echo "Results: $pass_count passed, $fail_count failed"

if [[ "$fail_count" -gt 0 ]]; then
	exit 1
fi

exit 0
