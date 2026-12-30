<!-- reference: design delta sink, final summary and HTML report, read when the loop ends -->

### Terminal design delta sink

Run this step after every terminal ledger decision, and after a seam-tripwire escalation, which has no ledger token. A root-cause stop escalation also triggers this sink outside the ledger's terminal decisions. It does not depend on `--report` or `--plan`. Shell state does not span Bash tool calls, and the exit-5 resume path never ran the gate block. So run the block below in one Bash call that first sets four inputs. Source `lib/gauntlet-common.sh`. Set `canonical_target`. Re-derive `ledger_path` with `gc_ledger_path` and `run_dir` with the single `--run-dir` call, exactly as in [Target and Resume Ledger](target-and-resume.md#target-and-resume-ledger). Set `PLAN_PATH` to the parsed `--plan` value, or to an empty string when that flag is absent. If any input is missing, the sink warns and skips. A fresh ledger carries an opaque `run_id` and immutable reviewed base/head/branch scope; both remain unchanged as rounds are appended. Legacy ledgers derive an append-stable identity and persist the available scope beside the ledger on their first sink call. The sink reloads ledger-owned scope before resolving a plan instead of following a moved target. Its three working files and scope publication sit beside the ledger in `.gauntlet/`, not in `$run_dir`, because they are sink evidence, not writer-owned run state: `convergence-ledger.sh --init` clears only `round-*`, `open-guardrail8.jsonl`, `seam-tripwire.json`, `.seam-tripwire.tmp`, `root-cause-stop.json` and `.root-cause-stop.tmp` from `$run_dir`. Each working file is an unpredictable, exclusively created private temporary file; it must remain an untracked regular non-symlink with link count one before every write and publication, and every durable publication is an atomic rename after the same recheck. Every sink-evidence filename uses the full SHA-1 of the ledger stem, never the unbounded stem itself. Guard the ledger, run directory, scope, working files, and every selected report before access. Require the ledger to be a readable regular file and the run state to be an existing readable, searchable directory before the first structured read. Collect the `design_deltas` of each completed round's `fixer-report.json` and the per-stop triage reports selected by the guarded stop record into one run-level file. Select only `triaged` stops with `triage_path: fixer` and `stop_round` equal to that round. Read `triage-report-<first 12 hex of root_cause_key>.json` for each such stop. When exactly one stop qualifies and its per-stop report is absent, accept the legacy `triage-report.json` for that stop. If neither eligible report exists, mark collection incomplete. Parse one JSON object per selected report and extract deltas from that object. Validate every selected report as raw UTF-8 JSON with `iconv` and `lib/strict-report.jq` before extracting data. The same validator governs triage report publication and collection. It rejects duplicate keys, unpaired Unicode surrogates and numbers outside the supported range anywhere in the report. It requires an array when `design_deltas` is present. An absent field means an empty array for collection. Enumerate the rounds from the ledger, never by globbing, so a stale `round-N/` directory cannot leak deltas. Legacy Claude ledgers without stored scope may resolve it from `canonical_target` once. A `pr:<N>` target uses `gh pr view` only when `<N>` is all digits; a `branch:` target uses `git rev-parse` and `git merge-base` on its own ref or range, with `--end-of-options` before every revision. Split a range target into its base and head before plan resolution, and map a literal `HEAD` to the current branch name. An explicit two-dot range `a..b` uses its left endpoint `a` as the review base, because Git's `a..b` set is relative to `a` itself; a three-dot range `a...b` and a bare ref use `git merge-base`. All three private working files must pass the single-link predicate before collection and again before publication or the sink warns and stops, so neither a stale path nor a hardlink alias is consumed. Then resolve the plan and write the deltas. The resolver never guesses. An unsafe, missing, or ambiguous result goes to a sidecar. `design_delta_sidecar_reason` carries the escalation reason for a seam-tripwire or root-cause stop and passes it to the writer as `--sidecar-only <reason>`, so the writer neither requires nor reads a resolution file and no tracked plan is edited; set it in the same Bash call as the four inputs. The round count must come from an array-valued `.rounds`; a malformed or non-array value fails closed with a warning and never claims `Design deltas: none`.


Each rendered delta is `- Delta:` plus File, Summary, Decision, Rationale, and Cells sub-bullets whose values are JSON-quoted tokens. Values are pre-cut to a fixed budget, folded and stripped by Unicode category, cut to 500 source characters, then entity-escaped; bare URLs stay linkable.

```bash
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
# Carry the parsed --plan value and reviewed target into the terminal sink.
. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/steps/design-delta-sink.sh # inlined: design-delta-sink.sh

run_design_delta_sink || true
```

Reports are read from the ledger's completed rounds, in round order. Every guarded fixer report is parsed independently. A missing ordinary `fixer-report.json` or an absent `design_deltas` field in a valid report is a known empty contribution. A missing required triage report, an unsafe, non-regular, malformed or unreadable selected report, or a non-array `design_deltas` value makes the whole collection unknown: warn `Design deltas: unknown — <reason>`, stop the sink, and never manufacture `[]` from the remaining reports. Only a complete collection can be counted as known zero or passed to the writer as known nonzero. Resolver failure or unusable output is replaced with a `status: none` resolution and still passed to `write-design-deltas.sh`, so known non-empty deltas reach the guarded sidecar. Sidecar-only mode bypasses resolution and lets the writer report its own reason. Sink failure never changes the terminal token or exit status. Print `Design deltas: none` only for an empty array whose count was established successfully. Here, "established" requires a complete collection. If collection fails or the count cannot be established, warn `Design deltas: unknown — <reason>` and never print `none`. A known non-empty array that cannot be written returns `sink: "dropped"` with a non-empty reason, and the sink warns `Design deltas: N dropped — <reason>`. Otherwise print the returned plan or sidecar path in the final report. For an escalation sidecar, include the writer's reason. Leave a plan edit uncommitted.

<!-- BEGIN REPORT STEP -->
Report the terminal status, the gates passed, and (for `success_with_quarantine`, `regression`, or `non-converge`) the full quarantine queue / regressed-key / non-convergence rationale. On every terminal ledger token, rebuild `<ledger-stem>.findings.json` and print its per-finding table in place of the findings-fixed-per-round prose. Run the same rebuild on `--resume` from completed rounds, including the exit-5 path that returns an existing terminal result. Invocation errors and gate errors that stop before a ledger decision skip the terminal summary. The table belongs to the text summary, independent of `--report`. Shell state does not span Bash tool calls, and the exit-5 resume path never ran the gate block. Run the block below in one Bash call with the same selected `ledger_path` and `canonical_target` from [Target and Resume Ledger](target-and-resume.md#target-and-resume-ledger). Preserve both values from a direct stop-answer or a scoped auto-chain selection across calls.

```bash
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
[[ -n "${ledger_path:-}" ]] ||
  printf '%s\n' 'findings-ledger: ledger_path is unset in this Bash call; re-derive it as in Target and Resume Ledger.' >&2
if "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/findings-ledger.sh --ledger "$ledger_path" &&
    findings_table="$("${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/findings-ledger.sh --table --ledger "$ledger_path")"; then
  printf '%s\n' "$findings_table"
else
  # Surface the command's stderr and give the existing findings-fixed-per-round prose.
  printf '%s\n' 'Per-finding table unavailable. See the findings-ledger error.' >&2
fi
```

On a rebuild failure, name the diagnostic and use the prose summary. Keep the status token and gate coverage visible in either path. A missing display sidecar can leave a finding unnamed. Claim and confirmation state comes from the convergence ledger. Deferral evidence comes from every completed round's quarantine rows and the run-level Guardrail 8 rows.

`findings-ledger.sh --table` gets stop history from `root-cause-stop.sh --clusters --ledger "$ledger_path"`. This read-only mode lists one line per stop entry in record order, with key, label, mechanism, rounds and status. It lists recorded stops even after a terminal ledger decision. A missing stop file yields no lines. If stop history cannot be read, print a warning and keep the per-finding table. The mode never recomputes recurrences, so a recurrence that lost to a terminal decision is absent. Pass label and mechanism through `jq` and render them as data.

<!-- BEGIN PROSE RULE BLOCK B -->
Write the summary prose in plain language (ASD-STE100 is the inspiration, not a conformance target): sentences of 20 words or fewer, active voice, one term per concept, no filler.

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK B -->

### Terminal report step (`--report` only)

Runs only when `--report` was passed. Without the flag this step does not exist: do nothing here and do not call the hook.

Every terminal-token exit routes through this one step, after the terminal summary above: `success`, `success_with_quarantine`, `regression`, `cap`, `non-converge`, and the resume/auto-chain exit-5 paths that report an already-terminal ledger. A seam-tripwire escalation or a root-cause stop escalation also triggers this step. **Error exits skip it** (a script error, an ambiguous ledger, a missing ledger on `--resume`, a guard refusal): no report is attempted and the exit is reported exactly as before.

1. Resolve the diff scope to two commit ids. For stop-answer and last-round repair reports, take these from the selected ledger's stored scope. Resolve them from the review target only on ordinary entry, including when ordinary resume reaches a terminal ledger. For `--pr <N>`: `gh pr view <N> --json baseRefOid,headRefOid` (the hook never calls `gh`); `baseRefOid` is only the base branch tip, so pass `git merge-base --end-of-options <baseRefOid> <headRefOid>` as the base, never the tip. For a branch or commit range: `git merge-base <base> HEAD` and `git rev-parse HEAD`, or `git rev-parse` of each end of an explicit range. If resolution fails, or either PR object is absent locally or merge-base fails, pass neither flag; the report then says the diff scope is unavailable. There is no uncommitted-changes mode.
2. Enumerate the rounds from the ledger, never by globbing: pass `--round N=<run_dir>/round-N/reconciled.json` for each N from 1 to the length of the ledger's `.rounds` (`jq -r '.rounds | length' "$ledger_path"`). A round whose file is missing (a ledger carried over from an older plugin version, or a round that errored before reconcile) is marked "envelope missing" in the report; it is not an error.
3. Call the bundled hook once. Use the validated ledger path for the report's checkout root and output path. `--out` is the report path beside the ledger, `<ledger-stem>.report.html`. Shell state does not span Bash tool calls, and the exit-5 resume path never ran the gate block that defines `$repo_root`, so the fence below defines it itself. If `$ledger_path` or `$run_dir` is unset in this call, first Read and re-derive it as in [Target and Resume Ledger](target-and-resume.md#target-and-resume-ledger) (`gc_ledger_path`, then the single `--run-dir` call):

```bash
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh
repo_root="${ledger_path%/.gauntlet/*}"
report_out="${ledger_path%.json}.report.html"
gauntlet_clean_command "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/scripts/report-hook.sh \
  --root "$repo_root" --out "$report_out" --ledger "$ledger_path" \
  --round 1="$run_dir/round-1/reconciled.json" [--round N=... for each further round] \
  [--base "<base-oid>" --head "<head-oid>"]
```

4. Relay the hook's `report written: <path>` line (and any `report-hook: warning:` lines) to the operator. The hook always exits 0 and never writes anything under `.gauntlet/` except the report. A guard refusal, a missing `python3`, a failing `git` or a failing renderer each produce a warning and no report; none of them changes the terminal token, the exit code, or the ledger. The renderer reads only the files it is handed; it never calls `git` or `gh`.

If `${CLAUDE_PLUGIN_ROOT}/skills/review-gauntlet/scripts/report-hook.sh` is absent, warn and skip the report (do not abort the run: the report is opt-in and never decides the outcome).
<!-- END REPORT STEP -->
