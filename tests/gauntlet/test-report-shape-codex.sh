#!/usr/bin/env bash
# Static acceptance checks for Codex's opt-in HTML report integration.
# Runtime renderer and hook behaviour is covered by test-render-report.sh.
# shellcheck disable=SC2016  # literal grep/regex pattern text, not shell expansion
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
GAUNTLET="$SKILL_VIEW/plugins/skein-codex/skills/review-gauntlet/SKILL.md"
DEEP="$SKILL_VIEW/plugins/skein-codex/skills/deep-review/SKILL.md"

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
	if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (expected '$2', got '$1')"; fi
}
count_fixed() { { grep -cF -- "$2" "$1" || true; }; }
count_re() { { grep -cE -- "$2" "$1" || true; }; }
has() {
	if grep -qF -- "$2" "$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi
}
lacks_re() {
	if grep -qE -- "$2" "$1"; then fail "$3 (matched /$2/)"; else pass "$3"; fi
}
line_of() {
	local n
	n="$(grep -nF -- "$2" "$1" | head -1 | cut -d: -f1 || true)"
	printf '%s' "${n:-0}"
}

for f in "$GAUNTLET" "$DEEP"; do
	if [[ ! -f "$f" ]]; then
		echo "FAIL: missing $f"
		exit 1
	fi
done

echo '== review-gauntlet: flag gating and default output =='
assert_eq "$(sed -n '1,8p' "$GAUNTLET" | grep -c 'argument-hint:.*--report' || true)" 1 'argument-hint lists --report'
# shellcheck disable=SC2016
has "$GAUNTLET" '`--report` is a rendering-mode modifier' '--report is a rendering-mode modifier'
# shellcheck disable=SC2016
# shellcheck disable=SC2016
has "$GAUNTLET" 'Without `--report`, do nothing and preserve the existing text output.' 'default gauntlet output is unchanged and no hook runs'

echo '== review-gauntlet: terminal, resume and error paths =='
# shellcheck disable=SC2016
has "$GAUNTLET" '### Terminal report step (`--report` only)' 'report step exists only for opted-in terminal outcomes'
has "$GAUNTLET" 'after any terminal ledger decision' 'terminal ledger outcomes route through report step'
# shellcheck disable=SC2016
has "$GAUNTLET" 'a `--resume`/auto-chain peek that returns exit 5' 'terminal resume paths route through report step'
has "$GAUNTLET" 'Other non-terminal rounds skip the report' 'non-terminal rounds skip report step'
has "$GAUNTLET" 'The hook always exits 0' 'hook failure cannot change gauntlet outcome'
has "$GAUNTLET" 'renderer failure cannot change the terminal token, ledger, normal output, or exit status' 'report failures preserve terminal token and exit status'
has "$GAUNTLET" 'any other non-zero exit' 'non-terminal resume errors stop before gates'
# shellcheck disable=SC2016
has "$GAUNTLET" 'success_with_quarantine`, `regression`, `cap`, or `non-converge' 'terminal token classes include convergence outcomes'

echo '== review-gauntlet: run_dir lifecycle =='
# shellcheck disable=SC2016
assert_eq "$(count_re "$GAUNTLET" '^[[:space:]]*run_dir=')" 2 'run_dir is assigned at full-loop entry and quick startup only'
# shellcheck disable=SC2016
assert_eq "$(count_re "$GAUNTLET" '^[[:space:]]*run_dir="\$\("\$SKILL_DIR"/lib/convergence-ledger\.sh --run-dir --ledger "\$ledger_path"\)"')" 2 'every run_dir assignment uses guarded --run-dir --ledger derivation'
# shellcheck disable=SC2016
has "$GAUNTLET" 'gate_out_dir="$run_dir/round-$round_n"' 'round gate output derives from run_dir'
# shellcheck disable=SC2016
has "$GAUNTLET" 'round_n="$(( $(jq -r '\''.rounds | length'\'' "$ledger_path") + 1 ))"' 'resume derives round number from ledger'
has "$GAUNTLET" '--init --force' 'fresh run clears prior run directory through guarded init'
has "$GAUNTLET" 'reuse the selected ledger without initializing it' 'resume preserves existing run directory'
has "$GAUNTLET" '--prepare-round' 'unfinished round is prepared before writing'
has "$GAUNTLET" 'clears only that unfinished round' 'round preparation preserves completed rounds'
# shellcheck disable=SC2016
lacks_re "$GAUNTLET" 'rm -rf[^`]*run_dir|rm -rf[^`]*ledger-stem' 'skill prose does not directly remove run_dir'

echo '== review-gauntlet: Codex dispatch and deferred gate =='
report_hook_count="$(sed -n '/^```bash$/,/^```$/p' "$GAUNTLET" | grep -oF '/report-hook.sh' | grep -cF '/report-hook.sh' || true)"
assert_eq "$report_hook_count" 1 'exactly one report hook call'
# shellcheck disable=SC2016
assert_eq "$(count_re "$GAUNTLET" '^[[:space:]]*gauntlet_clean_command[[:space:]]+"\$SKILL_DIR"/scripts/report-hook\.sh([[:space:]]|$)')" 1 'report hook uses gauntlet_clean_command and the Codex SKILL_DIR anchor'
has <(sed -n '/^### Terminal report step/,/^```$/p' "$GAUNTLET") 'REPO_ROOT="${ledger_path%/.gauntlet/*}"' 'the report fence derives REPO_ROOT from the validated ledger path'
# shellcheck disable=SC2016
has "$GAUNTLET" '--root "$REPO_ROOT" --out "$report_out"' 'hook receives report output'
# shellcheck disable=SC2016
has "$GAUNTLET" 'report_args=(--ledger "$ledger_path")' 'hook receives ledger through argument array'
# shellcheck disable=SC2016
has "$GAUNTLET" 'report_args+=(--round "$n=$envelope")' 'hook receives existing round envelopes'
# shellcheck disable=SC2016
has "$GAUNTLET" 'jq -r '\''.rounds | length'\'' "$ledger_path"' 'round enumeration comes from ledger'
has "$GAUNTLET" 'The hook always exits 0' 'hook failure cannot change terminal result'
# shellcheck disable=SC2016
has "$GAUNTLET" 'Never pass `--report`' 'deferred deep-review slot excludes report flag'
lacks_re "$GAUNTLET" 'skein:deep-review( --verbose)? --report|skein:deep-review --report' 'deep-review gate invocation never carries --report'
# shellcheck disable=SC2016
lacks_re "$GAUNTLET" 'skein:deep-review[^`]*`--report`[^.]*(pass|forward|append)' 'orchestrator never forwards report flag to deep-review slot'
lacks_re "$GAUNTLET" '\$\{CLAUDE_PLUGIN_ROOT\}' 'Codex gauntlet uses no Claude path anchor'

echo '== deep-review: flag gating and default output =='
# shellcheck disable=SC2016
has "$DEEP" 'modifiers (`--verbose`, `--report`) precede the path' 'plan resolution accepts modifiers before path in either order'
assert_eq "$(sed -n '1,8p' "$DEEP" | grep -c 'argument-hint:.*--report' || true)" 1 'argument-hint lists --report'
# shellcheck disable=SC2016
has "$DEEP" '`--report` is also a rendering-mode modifier' '--report does not change review input'
has "$DEEP" 'Without the flag, output and scratch-file behavior stay unchanged.' 'default deep-review output and scratch behavior are unchanged'
# shellcheck disable=SC2016
has "$DEEP" '**With `--report` only:**' 'envelope capture is flag-gated'
# shellcheck disable=SC2016
has "$DEEP" 'report_envelope="$(mktemp "${TMPDIR:-/tmp}/skein-report-envelope.XXXXXX")"' 'audited envelope is captured in scratch file'
# shellcheck disable=SC2016
has "$DEEP" 'audit-auto-fix-eligibility.sh --skill deep-review <envelope> > "$report_envelope"' 'audit envelope stdout is redirected to scratch file'

echo '== deep-review: suppression and applied-fix keys =='
# shellcheck disable=SC2016
has "$DEEP" 'report_keys="$(mktemp "${TMPDIR:-/tmp}/skein-report-keys.XXXXXX")"' 'suppression keys use scratch file'
has "$DEEP" 'file<TAB>line<TAB>category<TAB>summary' 'unanchored findings use summary-specific suppress keys'
has "$DEEP" 'status == "applied"' 'applied auto-fix entries are selected'
# shellcheck disable=SC2016
has "$DEEP" '.file == $m.file' 'applied entries join to envelope findings by file'
# shellcheck disable=SC2016
has "$DEEP" '(.line | tostring) == ($m.line | tostring)' 'applied entries join to envelope findings by line'
has "$DEEP" 'has("auto_fix")' 'applied entries join only auto-fix candidates'
# shellcheck disable=SC2016
has "$DEEP" '.auto_fix.kind == $m.kind' 'applied entries join by proposed fix kind'
# shellcheck disable=SC2016
has "$DEEP" 'select($matches | length == 1)' 'ambiguous category matches remain visible'
has "$DEEP" 'join("\t")' 'applied and suppressed keys serialize as tab-separated tuples'
has "$DEEP" 'report_envelope' 'applied keys are joined against captured envelope'
has "$DEEP" 'If any command after the envelope capture fails before the hook runs' 'pre-hook failures trigger immediate scratch cleanup'
# shellcheck disable=SC2016
has "$DEEP" 'retain every finding suppressed here with its `summary`' 'suppressed findings retain their summary for shared or unanchored keys'
# shellcheck disable=SC2016
has "$DEEP" 'Use an empty line field for null,' 'suppression tuples normalize absent line values'
has "$DEEP" 'Step 5.5 writes their keys alongside applied auto-fix keys to the' 'suppressed keys are written beside applied keys'
has "$DEEP" 'if .line == null or .line == -1 then ""' 'applied key tuples normalize null and sentinel lines'
has "$DEEP" 'gsub("[\t\r\n]"; " ")' 'summary keys flatten tabs and line breaks'
# shellcheck disable=SC2016
has "$DEEP" 'A 3-field key suppresses only an anchored finding.' 'legacy keys cannot suppress every unanchored finding'
# shellcheck disable=SC2016
has "$DEEP" 'anchored finding that shares its `(file, line, category)` with another audited finding (Step 3.5' 'a finding sharing its signature gets a summary-qualified key'
has "$DEEP" 'This report omits suppressed and applied-auto-fixed findings after review.' 'report documents suppressed and applied findings'
# shellcheck disable=SC2016
has "$DEEP" '--envelope "$report_envelope" --suppress-keys "$report_keys"' 'hook receives envelope and suppress keys'
# shellcheck disable=SC2016 # intentionally checks the literal prompt text
has "$DEEP" 'report_args+=(--base "$BASE_COMMIT" --head "$HEAD_COMMIT")' 'known report range is passed to hook'
has "$DEEP" 'report_args+=(--cleanup)' 'safe cleanup is passed to hook'
has "$DEEP" 'BASE_COMMIT="<literal base commit from Step 0, or empty>"' 'base commit is rebound in the report call'
has "$DEEP" 'HEAD_COMMIT="<literal head commit from Step 0, or empty>"' 'head commit is rebound in the report call'
has "$DEEP" "report_envelope='<exact captured envelope path from Step 3.5>'" 'envelope path is rebound in the report call'
has "$DEEP" "report_keys='<exact path printed by mktemp in the preceding step>'" 'keys path is rebound in the report call'
# shellcheck disable=SC2016
assert_eq "$(count_re "$DEEP" '^[[:space:]]*"\$SKILL_DIR"/scripts/report-hook\.sh')" 1 'one deep-review hook invocation uses Codex anchor'
# shellcheck disable=SC2016
assert_eq "$(count_fixed "$DEEP" 'rm -f "$report_envelope" "$report_keys"')" 1 'manual cleanup remains only for a missing hook'
# shellcheck disable=SC2016 # intentionally checks the literal prompt text
has "$DEEP" 'when `--cleanup` is passed' 'hook cleanup is opt-in'
has "$DEEP" 'If the hook is absent, print a' 'warning path also cleans scratch files'
# shellcheck disable=SC2016
has "$DEEP" '--out "$REPO_ROOT/.deep-review/report-codex.html"' 'Codex report has its own latest-run path'
lacks_re "$DEEP" '\$\{CLAUDE_PLUGIN_ROOT\}' 'Codex deep-review uses no Claude path anchor'

echo '== review-gauntlet: per-finding table, round files and resume rebuild =='
# One round-file writer paragraph per file, each guarded by the state-path guard.
has "$GAUNTLET" 'Immediately after `--prepare-round` succeeds, capture `start_oid`' 'oids.json start_oid is written right after --prepare-round'
has "$GAUNTLET" '$run_dir/round-$round_n/oids.json' 'the start_oid write targets round-N/oids.json'
has "$GAUNTLET" 'update `oids.json` before appending the round' 'end_oid is added after the fixer and applier, before the ledger append'
# Quick mode prepares a round it never appends, and findings-ledger.sh reads
# oids.json only for appended rounds, so a quick oids.json has no reader.
has "$GAUNTLET" 'Quick mode writes no `oids.json`' 'quick mode writes no oids.json for its never-appended round'
lacks_re "$GAUNTLET" 'In quick mode do this immediately after|or before returning from `quick`' 'no quick-mode oids.json start or end write remains'
has "$GAUNTLET" 'oids.tmp.tool-out.json' 'oids.json is written through a same-directory temp and rename'
has "$GAUNTLET" 'gauntlet_state_path_writable "<path>" round-oids' 'oids.json and its temp pass the one safe-to-write predicate, trackedness included'
has "$GAUNTLET" 'gauntlet_state_path_writable "$gate_out_dir/fixer-report.json" fixer-report' 'fixer-report.json passes the one safe-to-write predicate'
has "$GAUNTLET" 'gauntlet_state_path_writable "$key_out" round-keys' 'the key files pass the one safe-to-write predicate'
has "$GAUNTLET" 'Use `end_oid: null` if the source tree is dirty' 'a dirty tree or uncommitted claim records a null end_oid'
has "$GAUNTLET" 'concatenates the `claimed`, `quarantined` and `design_deltas` arrays in dispatch order' 'the fixer report merges a quarantined list'
has "$GAUNTLET" '$gate_out_dir/quarantine.jsonl' 'quarantine.jsonl is written from the fixer quarantined list'
has "$GAUNTLET" 'quarantine.tmp.tool-out.json' 'quarantine.jsonl is written through a same-directory temp'
has "$GAUNTLET" '$gate_out_dir/present-findings.jsonl' 'present-findings.jsonl is persisted where present-keys.txt is built'
has "$GAUNTLET" 'present-findings.tmp.tool-out.json' 'present-findings.jsonl is written through a same-directory temp'
has "$GAUNTLET" "jq -c '.findings[]?' \"\$gate_out_dir/reconciled.json\" \\" 'present-keys.txt is derived from reconciled.json, the ledger promotion input'
has "$GAUNTLET" '| "$SKILL_DIR"/scripts/finding-key.sh - > "$present_keys_file"' 'present-keys.txt is the pinned finding-key.sh pipeline'
lacks_re "$GAUNTLET" 'present-findings\.jsonl"? *> *"?\$present_keys_file' 'present-keys.txt is never derived from the display sidecar'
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

echo
echo "Results: $pass_count passed, $fail_count failed"
if [[ "$fail_count" -gt 0 ]]; then exit 1; fi
