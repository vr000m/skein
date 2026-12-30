#!/usr/bin/env bash
# test-report-shape-claude.sh — Phase 2 acceptance: static shape assertions on
# the Claude review-gauntlet and deep-review SKILL.md files for the opt-in
# `--report` flag.
#
# Plan: docs/dev_plans/20261008-feature-review-output-formats.md, Phase 2.
# A pure documentation/shape check, like test-gauntlet-skill-shape.sh: no
# runtime behaviour is exercised (test-render-report.sh does that).
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted literal grep patterns throughout, not shell expansions
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
GAUNTLET="$SKILL_VIEW/plugins/skein/skills/review-gauntlet/SKILL.md"
DEEP="$SKILL_VIEW/plugins/skein/skills/deep-review/SKILL.md"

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

assert_eq() {
	if [[ "$1" == "$2" ]]; then
		pass "$3"
	else
		fail "$3 (expected '$2', got '$1')"
	fi
}

# count_fixed FILE NEEDLE — number of lines containing the fixed string.
count_fixed() {
	{ grep -cF -- "$2" "$1" || true; }
}

# count_re FILE ERE — number of lines matching the regex.
count_re() {
	{ grep -cE -- "$2" "$1" || true; }
}

# has FILE NEEDLE LABEL
has() {
	if grep -qF -- "$2" "$1"; then
		pass "$3"
	else
		fail "$3 (missing: $2)"
	fi
}

# lacks_re FILE ERE LABEL
lacks_re() {
	if grep -qE -- "$2" "$1"; then
		fail "$3 (matched /$2/)"
	else
		pass "$3"
	fi
}

# line_of FILE NEEDLE — first line number containing the fixed string, or 0.
line_of() {
	local n
	n="$(grep -nF -- "$2" "$1" | head -1 | cut -d: -f1 || true)"
	printf '%s' "${n:-0}"
}

# region FILE BEGIN_NEEDLE END_NEEDLE — the lines between two marker lines.
region() {
	awk -v b="$2" -v e="$3" 'index($0, e) { on = 0 } on { print } index($0, b) { on = 1 }' "$1"
}

for f in "$GAUNTLET" "$DEEP"; do
	if [[ ! -f "$f" ]]; then
		echo "FAIL: missing $f"
		exit 1
	fi
done

echo "== review-gauntlet: flag and gating =="
assert_eq "$(sed -n '1,8p' "$GAUNTLET" | grep -c 'argument-hint:.*--report' || true)" "1" "argument-hint lists --report"
has "$GAUNTLET" '`--report` is a rendering-mode modifier' "--report is documented as a rendering-mode modifier"
has "$GAUNTLET" 'Runs only when `--report` was passed.' "terminal report step is gated on --report"
has "$GAUNTLET" 'Without the flag this step does not exist: do nothing here and do not call the hook.' "no flag means no hook call"
has "$GAUNTLET" "does not forward \`--report\`" "conduct auto-chain does not forward --report"

echo "== review-gauntlet: REPORT STEP anchors enclose one Block B =="
assert_eq "$(count_fixed "$GAUNTLET" '<!-- BEGIN REPORT STEP -->')" "1" "exactly one BEGIN REPORT STEP anchor"
assert_eq "$(count_fixed "$GAUNTLET" '<!-- END REPORT STEP -->')" "1" "exactly one END REPORT STEP anchor"
b="$(line_of "$GAUNTLET" '<!-- BEGIN REPORT STEP -->')"
e="$(line_of "$GAUNTLET" '<!-- END REPORT STEP -->')"
if [[ "$b" -gt 0 && "$e" -gt "$b" ]]; then
	pass "REPORT STEP anchors are ordered BEGIN before END"
else
	fail "REPORT STEP anchors out of order (begin=$b end=$e)"
fi
assert_eq "$(count_fixed "$GAUNTLET" '<!-- BEGIN PROSE RULE BLOCK B -->')" "1" "exactly one Block B in the gauntlet (no duplicate)"
assert_eq "$(count_fixed "$GAUNTLET" '<!-- END PROSE RULE BLOCK B -->')" "1" "exactly one Block B end anchor"
inside="$(region "$GAUNTLET" '<!-- BEGIN REPORT STEP -->' '<!-- END REPORT STEP -->')"
assert_eq "$(printf '%s\n' "$inside" | grep -cF '<!-- BEGIN PROSE RULE BLOCK B -->' || true)" "1" "Block B sits inside the REPORT STEP anchors"
assert_eq "$(printf '%s\n' "$inside" | grep -cF '<!-- END PROSE RULE BLOCK B -->' || true)" "1" "Block B end anchor sits inside the REPORT STEP anchors"
has "$GAUNTLET" 'Report the terminal status, the gates passed' "terminal-status report text is the wrapped step"
assert_eq "$(printf '%s\n' "$inside" | grep -cF '### Terminal report step' || true)" "1" "the --report terminal step is inside the anchors"
assert_eq "$(printf '%s\n' "$inside" | grep -cF '### Terminal design delta sink' || true)" "0" "the design delta sink (runs without --report) sits outside the REPORT STEP anchors"
assert_eq "$(count_fixed "$GAUNTLET" '### Terminal design delta sink')" "1" "exactly one design delta sink section"

echo "== review-gauntlet: gate 2 never receives --report =="
has "$GAUNTLET" 'This slot **never receives `--report`**' "gate 2 states it never receives --report"
lacks_re "$GAUNTLET" 'skein:deep-review( --verbose)? --report|skein:deep-review --report' "no deep-review invocation carries --report"
lacks_re "$GAUNTLET" 'skein:deep-review[^`]*`--report`[^.]*(pass|forward|append)' "no instruction forwards --report to deep-review"

echo "== review-gauntlet: error exits skip reporting =="
has "$GAUNTLET" '**Error exits skip it**' "error exits skip the report"
has "$GAUNTLET" 'a script error, an ambiguous ledger, a missing ledger on `--resume`, a guard refusal' "error-exit classes enumerated"
has "$GAUNTLET" 'success_with_quarantine`, `regression`, `cap`, `non-converge`' "all terminal tokens route through the step"
has "$GAUNTLET" 'resume/auto-chain exit-5 paths' "exit-5 terminal paths route through the step"

echo "== review-gauntlet: \$run_dir via one --run-dir call =="
assert_eq "$(count_re "$GAUNTLET" '^run_dir="\$\(.*convergence-ledger\.sh --run-dir --ledger "\$ledger_path"\)"$')" "1" "exactly one run_dir=\$(... --run-dir ...) definition"
assert_eq "$(count_re "$GAUNTLET" '^[[:space:]]*run_dir=')" "1" "run_dir is assigned exactly once"
has "$GAUNTLET" 'gate_out_dir="$run_dir/round-$round_n"' "gate dirs derive from \$run_dir"
has "$GAUNTLET" '`.gauntlet/<ledger-stem>/`' "run dir is documented as .gauntlet/<ledger-stem>/"
has "$GAUNTLET" '--prepare-round' "unfinished round is prepared before writing"
has "$GAUNTLET" 'clears only that unfinished round' "round preparation preserves completed rounds"
has "$GAUNTLET" '<ledger-stem>.report.html' "sibling report path is guarded"
has "$GAUNTLET" '`round_n = <length of .rounds> + 1`' "resume derives round_n from the ledger rounds array"
lacks_re "$GAUNTLET" 'rm -rf[^`]*run_dir|rm -rf[^`]*ledger-stem' "no rm -rf of the run dir in skill prose"

echo "== review-gauntlet: hook call =="
report_hook_count="$(sed -n '/^```bash$/,/^```$/p' "$GAUNTLET" | grep -oF '/report-hook.sh' | grep -cF '/report-hook.sh' || true)"
assert_eq "$report_hook_count" "1" "exactly one report hook call"
assert_eq "$(count_re "$GAUNTLET" '^[[:space:]]*gauntlet_clean_command[[:space:]]+"\$\{CLAUDE_PLUGIN_ROOT\}"/skills/review-gauntlet/scripts/report-hook\.sh([[:space:]]|$)')" "1" "report hook uses gauntlet_clean_command and the Claude CLAUDE_PLUGIN_ROOT anchor"
has "$GAUNTLET" '--out "$report_out" --ledger "$ledger_path"' "hook gets --out and --ledger"
has "$GAUNTLET" 'report_out="${ledger_path%.json}.report.html"' "report path sits beside the ledger"
# The exit-5 resume path never ran the gate block that defines $repo_root, and shell state does not span Bash
# calls, so the report fence must define it itself or the hook is handed --root "" and skips the report.
assert_eq "$(printf '%s\n' "$inside" | grep -cF 'repo_root="${ledger_path%/.gauntlet/*}"' || true)" "1" "the report fence defines repo_root itself from the validated ledger path"
has "$GAUNTLET" '--round 1="$run_dir/round-1/reconciled.json"' "rounds passed as --round N=<run_dir>/round-N/reconciled.json"
has "$GAUNTLET" "jq -r '.rounds | length' \"\$ledger_path\"" "rounds enumerated from the ledger, not globbed"
has "$GAUNTLET" 'The hook always exits 0' "hook exit-0 contract documented"
has "$GAUNTLET" 'the hook never calls `gh`' "gh resolution stays with the orchestrator"
has "$GAUNTLET" 'gh pr view <N> --json baseRefOid,headRefOid' "--pr diff scope resolved by the orchestrator via gh"
has "$GAUNTLET" 'If `${CLAUDE_PLUGIN_ROOT}/skills/review-gauntlet/scripts/report-hook.sh` is absent, warn and skip' "absent hook warns and skips"
lacks_re "$GAUNTLET" '\$SKILL_DIR' "Claude mirror uses CLAUDE_PLUGIN_ROOT, never SKILL_DIR"

echo "== deep-review: flag and input rules =="
assert_eq "$(sed -n '1,8p' "$DEEP" | grep -c 'argument-hint:.*--report' || true)" "1" "argument-hint lists --report"
for n in 2 4 5; do
	assert_eq "$(count_re "$DEEP" "^${n}\\. .*--report")" "1" "input rule $n lists --report"
done
has "$DEEP" '`--report` is also a rendering-mode modifier' "--report documented as a rendering-mode modifier"
has "$DEEP" 'Without `--report` the output is unchanged, and nothing in that step runs.' "default output is unchanged without --report"

echo "== deep-review: Step 3.5 audit redirect =="
has "$DEEP" '**With `--report` only:**' "audit capture is gated on --report"
has "$DEEP" 'report_envelope="$(mktemp "${TMPDIR:-/tmp}/skein-report-envelope.XXXXXX")"' "envelope scratch file comes from mktemp"
has "$DEEP" 'audit-auto-fix-eligibility.sh --skill deep-review <envelope> > "$report_envelope"' "audit stdout redirected to the scratch file"
has "$DEEP" '**outside** `.deep-review/`' "scratch file is outside .deep-review/"
has "$DEEP" 'Step 5.5 deletes it' "Step 3.5 hands cleanup to Step 5.5"
assert_eq "$(count_fixed "$DEEP" 'report_envelope="$(mktemp')" "1" "envelope scratch created exactly once"

echo "== deep-review: Step 5.5 =="
has "$DEEP" '### 5.5. Render the HTML Report (`--report` only)' "Step 5.5 heading present"
has "$DEEP" 'Without the flag this step does not exist: do not create scratch files and do not call the hook.' "Step 5.5 is gated on --report"
has "$DEEP" 'report_keys="$(mktemp "${TMPDIR:-/tmp}/skein-report-keys.XXXXXX")"' "keys scratch file comes from mktemp"
has "$DEEP" 'If any command after the envelope capture fails before the hook runs' "pre-hook failure removes scratch files immediately"
has "$DEEP" 'On the normal path, the hook owns cleanup.' "normal cleanup remains hook-owned"
has "$DEEP" '"${report_args[@]}" --cleanup' "the hook call passes --cleanup so the hook deletes both scratch files"
has "$DEEP" 'report_args+=(--base "$BASE_COMMIT" --head "$HEAD_COMMIT")' "base/head are appended as separate array elements"
# zsh (the Bash tool's shell on macOS) passes a ${VAR:+--flag "$VAR"} word list as ONE argument; the hook then
# rejects it as an unknown argument and the report is silently skipped. Arrays work in both shells.
lacks_re "$DEEP" '\$\{[A-Za-z_]+:\+' "no :+ word-list expansion in a fence (zsh does not split it)"
has "$DEEP" 'substitute the literal paths for `$report_envelope` and `$report_keys`' "the jq call substitutes both scratch paths"
has "$DEEP" "report_keys='<literal keys path from step 1>'" "the hook fence binds its own variables (shell state does not span Bash calls)"
has "$DEEP" 'file<TAB>line<TAB>category<TAB>summary' "unanchored findings get a 4-field suppress key with the summary"
# shellcheck disable=SC2016
has "$DEEP" 'Append the summary the same way for an anchored finding that shares its `(file, line, category)` with another audited finding' "a finding sharing its signature gets a summary-qualified key"
# shellcheck disable=SC2016
has "$DEEP" '.auto_fix.kind == $m.kind' "applied entries join by proposed fix kind"
# shellcheck disable=SC2016
has "$DEEP" 'select($matches | length == 1)' "ambiguous category matches remain visible"
has "$DEEP" 'success or failure' "scratch removal covers failure too"
has "$DEEP" 'warn and skip the report, then still delete any scratch file created' "skip path still deletes scratch files"
assert_eq "$(count_re "$DEEP" '^[[:space:]]*"\$\{CLAUDE_PLUGIN_ROOT\}"/skills/deep-review/scripts/report-hook\.sh')" "1" "exactly one report-hook.sh invocation"
has "$DEEP" '--out "$REPO_ROOT/.deep-review/report-claude.html"' "report lands at .deep-review/report-claude.html"
has "$DEEP" '--envelope "$report_envelope" --suppress-keys "$report_keys"' "hook gets --envelope and --suppress-keys"
has "$DEEP" 'suppressed and auto-fixed findings omitted' "report label documented"
has "$DEEP" 'The hook always exits 0' "hook exit-0 contract documented"
lacks_re "$DEEP" '\$SKILL_DIR' "Claude mirror uses CLAUDE_PLUGIN_ROOT, never SKILL_DIR"
s55="$(line_of "$DEEP" '### 5.5. Render the HTML Report')"
s5="$(line_of "$DEEP" '### 5. Present Findings')"
if [[ "$s5" -gt 0 && "$s55" -gt "$s5" ]]; then
	pass "Step 5.5 follows Step 5"
else
	fail "Step 5.5 does not follow Step 5 (5=$s5 5.5=$s55)"
fi

echo "== deep-review: schema lockstep note outside the GENERIC block =="
lock="$(line_of "$DEEP" '**Schema lockstep (outside the GENERIC block):**')"
gend="$(line_of "$DEEP" '<!-- END GENERIC FINDING SCHEMA AND MERGE -->')"
if [[ "$lock" -gt 0 && "$gend" -gt 0 && "$lock" -gt "$gend" ]]; then
	pass "lockstep note sits after the GENERIC block end anchor"
else
	fail "lockstep note not outside the GENERIC block (note=$lock end=$gend)"
fi
lockline="$(sed -n "${lock}p" "$DEEP")"
case "$lockline" in
*scripts/render-report.py*) pass "lockstep note names scripts/render-report.py" ;;
*) fail "lockstep note does not name scripts/render-report.py" ;;
esac
inside_generic="$(region "$DEEP" '<!-- BEGIN GENERIC FINDING SCHEMA AND MERGE -->' '<!-- END GENERIC FINDING SCHEMA AND MERGE -->')"
if printf '%s\n' "$inside_generic" | grep -qF 'render-report.py'; then
	fail "render-report.py leaked into the GENERIC block (breaks cross-mirror byte parity)"
else
	pass "GENERIC block does not mention render-report.py"
fi

echo '== review-gauntlet: per-finding table, round files and resume rebuild =='
# One round-file writer paragraph per file, each guarded by the state-path guard.
has "$GAUNTLET" 'Immediately after `--prepare-round` succeeds, capture `start_oid`' 'oids.json start_oid is written right after --prepare-round'
has "$GAUNTLET" '$run_dir/round-$round_n/oids.json' 'the start_oid write targets round-N/oids.json'
has "$GAUNTLET" 'update `oids.json` before appending the round' 'end_oid is added after the fixer and applier, before the ledger append'
has "$GAUNTLET" 'oids.tmp.tool-out.json' 'oids.json is written through a same-directory temp and rename'
has "$GAUNTLET" 'gauntlet_state_path_writable "<path>" round-oids' 'oids.json and its temp pass the one safe-to-write predicate, trackedness included'
has "$GAUNTLET" 'gauntlet_state_path_writable "$gate_out_dir/fixer-report.json" fixer-report' 'fixer-report.json passes the one safe-to-write predicate'
has "$GAUNTLET" 'gauntlet_state_path_writable "$key_out" round-keys' 'the key files pass the one safe-to-write predicate'
has "$GAUNTLET" 'Use `end_oid: null` if the source tree is dirty' 'a dirty tree or uncommitted claim records a null end_oid'
has "$GAUNTLET" 'concatenates the `claimed`, `quarantined` and `design_deltas` arrays' 'the fixer report merges a quarantined list'
has "$GAUNTLET" '$gate_out_dir/quarantine.jsonl' 'quarantine.jsonl is written from the fixer quarantined list'
has "$GAUNTLET" 'quarantine.tmp.tool-out.json' 'quarantine.jsonl is written through a same-directory temp'
has "$GAUNTLET" '$gate_out_dir/present-findings.jsonl' 'present-findings.jsonl is persisted where present-keys.txt is built'
has "$GAUNTLET" 'present-findings.tmp.tool-out.json' 'present-findings.jsonl is written through a same-directory temp'
has "$GAUNTLET" "jq -c '.findings[]?' \"\$gate_out_dir/reconciled.json\" \\" 'present-keys.txt is derived from reconciled.json, the ledger promotion input'
has "$GAUNTLET" '| "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/scripts/finding-key.sh - > "$present_keys_file"' 'present-keys.txt is the pinned finding-key.sh pipeline'
lacks_re "$GAUNTLET" 'present-findings\.jsonl"? *> *"?\$present_keys_file' 'present-keys.txt is never derived from the display sidecar'
lacks_re "$GAUNTLET" 'prepare_quick_design_delta_state|returning from `quick`' 'the Claude mirror names no Codex-only quick-mode helper'
has "$GAUNTLET" 'open-guardrail8.jsonl` to `present-findings.jsonl`' 'the JSONL writes reuse the open-guardrail8.jsonl guard and trackedness predicate'
has "$GAUNTLET" '`--fresh` removes the writer-owned round files and the ledger'"'"'s sibling `<ledger-stem>.findings.json`' '--fresh removal of findings.json is documented'

pm_line="$(line_of "$GAUNTLET" 'Immediately after `--prepare-round` succeeds, capture `start_oid`')"
fr_line="$(line_of "$GAUNTLET" '--table --ledger "$ledger_path"')"
if [[ "$pm_line" -gt 0 && "$fr_line" -gt "$pm_line" ]]; then pass 'the OID writes precede the terminal findings-ledger call'; else fail "ordering: oids write ($pm_line) must precede the terminal call ($fr_line)"; fi

assert_eq "$(count_re "$GAUNTLET" '^if .*findings-ledger\.sh"? --ledger "\$ledger_path" &&$')" "1" 'exactly one terminal findings-ledger.sh write call'
assert_eq "$(count_re "$GAUNTLET" 'findings_table="\$\(.*findings-ledger\.sh"? --table --ledger "\$ledger_path"\)"')" "1" 'the table is read from the persisted file in the same guarded call'
has "$GAUNTLET" 'in place of the findings-fixed-per-round prose' 'the table replaces the findings-fixed-per-round prose'
has "$GAUNTLET" 'Run the block below in one Bash call with the same selected `ledger_path` and `canonical_target` from [Target and Resume Ledger](#target-and-resume-ledger)' 'the terminal findings block keeps the selected ledger_path in its own Bash call'
guard_line="$(line_of "$GAUNTLET" '[[ -n "${ledger_path:-}" ]] ||')"
call_line="$(line_of "$GAUNTLET" 'findings-ledger.sh --ledger "$ledger_path" &&')"
if [[ "$guard_line" -gt 0 && "$call_line" -eq $((guard_line + 2)) ]]; then pass 'an unset ledger_path is named right before the findings-ledger call'; else fail "ordering: ledger_path guard ($guard_line) must sit right before the findings-ledger call ($call_line)"; fi
has "$GAUNTLET" 'On every terminal ledger token, rebuild `<ledger-stem>.findings.json`' 'every terminal token rebuilds the findings file'
has "$GAUNTLET" 'independent of `--report`' 'the table is independent of --report'
has "$GAUNTLET" "Per-finding table unavailable. See the findings-ledger error." 'a failed rebuild falls back to the prose summary and names the error'
has "$GAUNTLET" 'On a rebuild failure, name the diagnostic and use the prose summary' 'the prose fallback never prints a partial table'
has "$GAUNTLET" 'Invocation errors and gate errors that stop before a ledger decision skip the terminal summary' 'error exits skip the terminal summary'
has "$GAUNTLET" 'On a non-terminal `--resume`, rebuild the findings file from completed rounds' 'a non-terminal resume rebuilds the findings file'
has "$GAUNTLET" 'including the exit-5 path that returns an existing terminal result' 'a terminal resume (exit 5) rebuilds the table'
has "$GAUNTLET" 'schema_version: 2' 'the SKILL.md documents the ledger schema_version'
has "$GAUNTLET" 'An absent version reads as 1 and stays absent on append' 'the reader rule for an absent schema_version is documented'
has "$GAUNTLET" 'carry `schema_version: 2`, whether `--init` or an append that finds no ledger file creates them' 'schema_version 2 is documented on both ledger-creating writes'
lacks_re "$GAUNTLET" 'schema_version: 2` on `--init` and first append' 'the ledger-creation sentence does not say a later append stamps'
has "$GAUNTLET" 'adds that copy'"'"'s rows to the file'"'"'s, so the copy can restore a row but never hide one' 'findings-ledger.sh unions the Guardrail 8 copy with the live file'
lacks_re "$GAUNTLET" 'render-report\.py[^.]*findings-ledger' 'findings-ledger is not wired into the --report hook'

echo ""
echo "Results: $pass_count passed, $fail_count failed"

if [[ "$fail_count" -gt 0 ]]; then
	exit 1
fi

exit 0
