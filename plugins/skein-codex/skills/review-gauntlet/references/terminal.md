<!-- reference: design delta sink, final summary and HTML report, read once when the loop ends -->

### Terminal design delta sink

Run this step after every terminal ledger decision, after the prepared quick-mode round, and after a seam-tripwire escalation, which has no ledger token. A root-cause stop escalation also triggers this sink outside the ledger's terminal decisions. It does not depend on `--report` or `--plan`. If `$canonical_target`, `$ledger_path`, or `$run_dir` is unset in this call, re-derive it first exactly as in [Target and Resume Ledger](target-and-resume.md#target-and-resume-ledger). The `gc_sha1` helper comes from `gauntlet-common.sh`, which the caller already sourced for `gc_ledger_path`. A fresh ledger carries an opaque `run_id` and immutable reviewed base/head/branch scope; both remain unchanged as rounds are appended. Legacy ledgers derive an append-stable identity and persist the available scope beside the ledger on their first sink call. The sink reloads ledger-owned scope before resolving a plan, so a resume cannot silently follow a moved branch or PR. Section identity is a function of ledger run id, mode, and collected reports: full mode keeps `codex-<ledger-run-id>`, while quick mode uses `codex-<ledger-run-id>-quick-<report-sha1-prefix>` from the exact persisted fixer-report bytes. Thus distinct quick reports accumulate, an identical-report rerun replaces only itself, and a later full-mode section coexists with them. A prepared quick report is never appended to the ledger, so full mode never enumerates or re-logs it. Collect each selected fixer's `design_deltas` into one sink file. For each full-mode ledger round, collect `fixer-report.json` and the per-stop triage reports selected by the guarded stop record. Select only `triaged` stops with `triage_path: fixer` and `stop_round` equal to that round. Read `triage-report-<first 12 hex of root_cause_key>.json` for each such stop. When exactly one stop qualifies and its per-stop report is absent, accept the legacy `triage-report.json` for that stop. If neither eligible report exists, mark collection incomplete. Parse one JSON object per selected report and extract deltas from that object. Validate every selected report as raw UTF-8 JSON with `iconv` and `lib/strict-report.jq` before extracting data. The same validator governs triage report publication and collection. It rejects duplicate keys, unpaired Unicode surrogates and numbers outside the supported range anywhere in the report. It requires an array when `design_deltas` is present. An absent field means an empty array for collection. An absent selected quick-mode fixer report makes collection incomplete, while ordinary full-mode fixer reports remain optional. Every sink-evidence filename uses the full SHA-1 of the ledger stem, never the unbounded stem itself. Keep the target resolver's immutable base and head OIDs available as `resolved_base_oid` and `resolved_head_oid`; keep the PR head ref as `pr_head_ref`. The latest accepted round may supply the same head as `round_head`. An explicit branch target comes from `canonical_target`; split a range target into its base and head before plan resolution, and map a literal `HEAD` to the current branch name. Guard the ledger, run directory, persisted scope, working files, and every selected report before access. Every scratch write uses an unpredictable, exclusively created private temporary file that must remain untracked, regular, non-symlink, and link-count one before every write and atomic publication; durable scope and writer targets are replaced only by atomic rename after the same recheck. Require the ledger to be a readable regular file and the run state to be an existing readable, searchable directory before the first structured read. Then resolve the plan and write the deltas. The resolver never guesses. An unsafe, missing, or ambiguous result goes to a sidecar. `PLAN_PATH` is the parsed value of `--plan`, or an empty string when that flag is absent. `design_delta_sidecar_reason` carries the escalation reason for a seam-tripwire or root-cause stop and passes it to the writer as `--sidecar-only <reason>`, so the writer neither requires nor reads a resolution file and no tracked plan is edited. `design_delta_quick_round` names the single prepared quick-mode round whose fixer report the sink must consume before that mode returns, even before the ledger appends that round.

Each rendered delta is `- Delta:` plus File, Summary, Decision, Rationale, and Cells sub-bullets whose values are JSON-quoted tokens. Values are pre-cut to a fixed budget, folded and stripped by Unicode category, cut to 500 source characters, then entity-escaped; bare URLs stay linkable.

```bash
# Carry the parsed --plan value and reviewed target into the terminal sink.
. "$SKILL_DIR"/steps/design-delta-sink.sh # inlined: design-delta-sink.sh

run_design_delta_sink || true
```

Parse each guarded report independently. A missing ordinary `fixer-report.json` or an absent `design_deltas` field in a valid report is a known empty contribution. A missing required triage report, an unsafe, non-regular, malformed or unreadable selected report, or a non-array `design_deltas` value makes the whole collection unknown: warn `Design deltas: unknown — <reason>`, stop the sink, and never manufacture `[]` from the remaining reports. This total collection-result contract is identical in full and quick mode; only a complete collection can be counted as known zero or passed to the writer as known nonzero. Resolver failure or unusable output is replaced with a `status: none` resolution and still passed to `write-design-deltas.sh`, so known non-empty deltas reach the guarded sidecar. Sidecar-only mode bypasses resolution and lets the writer report its own reason. Quick mode reads only its prepared fixer-report round and gives the exact persisted report bytes a content-addressed section identity. Sink failure never changes the terminal token or exit status. Print `Design deltas: none` only for an empty array whose count was established successfully. Here, "established" requires a complete collection. If collection fails or the count cannot be established, warn `Design deltas: unknown — <reason>` and never print `none`. A known non-empty array that cannot be written returns `sink: "dropped"` with a non-empty reason, and the sink warns `Design deltas: N dropped — <reason>`. Otherwise print the returned plan or sidecar path in the final report. For an escalation sidecar, include the writer's reason. Leave a plan edit uncommitted.

### Terminal report step (`--report` only)

Run this step after any terminal ledger decision, including terminal success, regression, cap,
non-convergence, and a `--resume`/auto-chain peek that returns exit 5. A seam-tripwire escalation
or a root-cause stop escalation also triggers this step. Other non-terminal rounds skip the report. Without `--report`, do nothing and preserve the existing text output.

Use the validated ledger path for the report's checkout root and output path. Enumerate rounds from the ledger's `.rounds` array, in ascending order, and pass each existing
`$run_dir/round-N/reconciled.json` as `--round N=<path>`. Missing per-round files are omitted so the
renderer can mark partial rounds from the ledger. The report uses the counts-only fallback when no
round envelope exists. Pass the ledger's resolved immutable diff OIDs when available. For stop-answer
and last-round repair reports, take these from the selected ledger's stored scope. For a fresh
PR resolution, `BASE_OID` is `git merge-base --end-of-options <baseRefOid> <headRefOid>`, never the
`baseRefOid` tip. Omit both scope flags if either PR object is absent locally or merge-base fails:

```bash
. "$SKILL_DIR"/lib/state-path-guard.sh
REPO_ROOT="${ledger_path%/.gauntlet/*}"
BASE_OID="<resolved immutable base commit ID>"
HEAD_OID="<resolved immutable head commit ID>"
report_args=(--ledger "$ledger_path")
round_count="$(jq -r '.rounds | length' "$ledger_path")"
for ((n=1; n<=round_count; n++)); do
  envelope="$run_dir/round-$n/reconciled.json"
  [[ -f "$envelope" ]] && report_args+=(--round "$n=$envelope")
done
report_out="${ledger_path%.json}.report.html"
scope_args=()
if [[ -n "$BASE_OID" && -n "$HEAD_OID" ]]; then
  scope_args=(--base "$BASE_OID" --head "$HEAD_OID")
fi
gauntlet_clean_command "$SKILL_DIR"/scripts/report-hook.sh --root "$REPO_ROOT" --out "$report_out" \
  "${report_args[@]}" "${scope_args[@]}"
```

Resolve the OIDs from the review target under the reviewed-base contract only on ordinary entry,
including when ordinary resume reaches a terminal ledger. Omit both flags when either OID is unavailable. The hook always exits 0. Relay its
`report written: <path>` line and any warning; a guard refusal, missing Python, git failure, or
renderer failure cannot change the terminal token, ledger, normal output, or exit status. If the
bundled hook is absent, warn and skip the report.

<!-- BEGIN PROSE RULE BLOCK B -->
Write the summary prose in plain language (ASD-STE100 is the inspiration, not a conformance target): sentences of 20 words or fewer, active voice, one term per concept, no filler.

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK B -->
