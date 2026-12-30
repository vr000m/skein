<!-- reference: the bundled commands of a round in order, read before the first gate output is processed -->

## Reuse: bundled scripts only, never relative-path into deep-review

Read `references/target-and-resume.md` if the checkout, run directory or round OID rules are no longer visible. Before applying fixes, dispatching a fixer or writing quarantine state, read `references/guardrails.md` if those rules are no longer visible.

This skill carries its own bundled shared pipeline under `"$SKILL_DIR"/scripts/`, placed by `scripts/bundle-appliers.sh` and byte-identical to the repo canonical. The authored operative helpers live under `"$SKILL_DIR"/lib/`. If `"$SKILL_DIR"/scripts/` is absent, abort with a clear error; never fall back to hand-applying fixes or to `../../deep-review/scripts`.

`run-gate.sh` (this skill's own authored `lib/` script, not a bundled copy) is the gate-output dispatcher: `normalize --gate <name> --autofix-cache <path>` converts one gate's raw JSON into the common finding schema, stripping any `auto_fix` block aside into the cache; `reconcile` pipes pooled findings through the bundled reconciler; `route --autofix-cache <path>` re-attaches cached `auto_fix` proposals by `(file, line, category)` and emits `{trivial_envelope, substantive_findings}`. The first three bullets below are its `normalize`/`reconcile`/`route` subcommands, in operative order; the fourth uses `status-row`. Every gate-output step goes through `run-gate.sh` — never through a bundled pipeline script a subcommand already wraps, so the positional path's symlink guard (`read_input`) is on the path the harness actually takes. Each subcommand emits to stdout and each block below redirects into the file the next block consumes; run them in the order listed and the pipeline composes — there is no hidden step and no file that appears only as an input.

`normalize` exits **4** when a gate's envelope reports `error`/`skipped`/`deferred` — its findings are still emitted, but the round is not a clean pass and must not be counted as one. Under `set -e` that exit aborts the round, so capture it (`|| rc=$?`) rather than letting it kill the pipeline, and carry it into the convergence decision.

- **Gate normalization** (once per gate, before dedup): the positional argument is the gate's **envelope**, the file `gate_run_bounded` writes on every exit path — never the tool-out, and there is no separate raw-JSON file. Normalized findings go to stdout, so redirect each invocation into its own per-gate `.normalized.jsonl`.
  ```
  "$SKILL_DIR"/lib/run-gate.sh normalize \
    --gate <name> --autofix-cache "$gate_out_dir/autofix-cache.jsonl" \
    "$gate_out_dir/<name>.envelope.json" > "$gate_out_dir/<name>.normalized.jsonl"
  ```
- **Cross-gate dedup**: in a full round, pool every gate's normalized findings, split advice, and reconcile the actionable stream. In quick mode, keep pooling the single native gate stream directly into `findings.jsonl` for reconciliation.
  ```
  . "$SKILL_DIR"/lib/state-path-guard.sh
  for split_out in findings-pooled.tool-out.json findings.jsonl advice.tool-out.json autofix-cache-actionable.tool-out.json autofix-cache.jsonl; do
    gauntlet_assert_no_symlink "$gate_out_dir/$split_out" advice-split || exit 1
  done
  cat "$gate_out_dir"/*.normalized.jsonl > "$gate_out_dir/findings-pooled.tool-out.json"
  advice_filter='(.category == "Documentation") and (.severity == "Minor") and ((.summary | type) == "string") and (.summary | startswith("Decision candidate:"))'
  repair_site_filter='[.file, (.line | tostring), .category] as $s | any($actionable[] | select(.category == "Documentation" and .severity != "Minor" and ((.summary | type) == "string") and (.summary | startswith("Excuse:"))); [.file, (.line | tostring), .category] == $s) | not'
  jq -c "select($advice_filter | not)" "$gate_out_dir/findings-pooled.tool-out.json" > "$gate_out_dir/findings.jsonl"
  jq -c "select($advice_filter)" "$gate_out_dir/findings-pooled.tool-out.json" > "$gate_out_dir/advice.tool-out.json"
  jq -c --slurpfile actionable "$gate_out_dir/findings.jsonl" "select(($advice_filter | not) and ($repair_site_filter))" \
    "$gate_out_dir/autofix-cache.jsonl" > "$gate_out_dir/autofix-cache-actionable.tool-out.json"
  "$SKILL_DIR"/lib/run-gate.sh reconcile \
    "$gate_out_dir/findings.jsonl" > "$gate_out_dir/reconciled.json"
  ```
  **Advice split (decision candidates).** A finding is advice only when it carries the exact `Decision candidate:` summary prefix AND severity Minor under category `Documentation`. The split runs BEFORE `run-gate.sh reconcile`, so a decision candidate is never merged with an excuse finding that shares its `(file, line, category)`. Deep-review's own reconcile sets the same rows aside and appends them unmerged, so gate 2's returned findings already keep that pair apart. `findings.jsonl` holds only actionable findings, and everything downstream reads only it: `reconciled.json`, `run-gate.sh route`, the gate status, `--count`, `--present-keys`, the annotated envelope and the fixer batch. The same filter drops advice from the `auto_fix` cache into `autofix-cache-actionable.tool-out.json`, the only cache `route` reads: `route` re-attaches proposals by `(file, line, category)` alone, so an advice proposal left in the cache would attach to a same-line excuse and could remove its comment without repairing the hack. `repair_site_filter` also drops every proposal at the `(file, line, category)` of an excuse-class finding, so that finding reaches the fixer and Guardrail 9's excuse route instead of the trivial applier. The excuse class is one definition in all three mirrors: an actionable `Documentation` finding above Minor whose summary begins with exactly `Excuse:`, the prefix the Documentation Lens gives every excuse; any other `Documentation` finding above Minor, such as dev-plan drift, keeps its proposals. A gate whose findings are all advice counts as having no findings for convergence, and advice never reaches `convergence-ledger.sh`. Any other summary, a misspelled or recased prefix included, is an ordinary actionable finding. The split's outputs, and the `autofix-cache.jsonl` it reads, pass the same `gauntlet_assert_no_symlink` guard as every other state path first, and their `.tool-out.json` names are ones `convergence-ledger.sh` already treats as runtime-owned when it clears a round. Print the advice once, in the round's terminal message, with its `file:line` and summary; this skill adds no report section and does not change `render-report.py` or `convergence-ledger.sh`. The quick route is unchanged.
  Pool every gate's `.normalized.jsonl` into `findings-pooled.tool-out.json` first — the split `findings.jsonl` that `reconcile` reads is the concatenation across **all** gates minus advice, which is what makes cross-gate corroboration possible at all. Pass it as a **positional path**, not on stdin: the positional path is carried through `read_input`'s `.gauntlet/` symlink guard, and stdin is not.
- **Route trivial vs substantive findings**:
  ```
  "$SKILL_DIR"/lib/run-gate.sh route \
    --autofix-cache "$gate_out_dir/autofix-cache-actionable.tool-out.json" \
    "$gate_out_dir/reconciled.json" > route_output.json
  ```
  In quick mode, which splits no advice, pass `"$gate_out_dir/autofix-cache.jsonl"` instead.
  `route` already delegates eligibility to the bundled `audit-auto-fix-eligibility.sh` internally and emits `{"trivial_envelope": {...annotated v2 envelope, findings limited to auto_fix_status=="would_apply"}, "substantive_findings": [...]}` on stdout — do not run a separate eligibility audit before applying. Extract `.trivial_envelope` and feed it to the applier; **never pipe `route`'s raw stdout directly into `apply-auto-fix-code.sh`** — the applier reads a top-level `.findings[]`, which does not exist on route's raw output (it's nested under `.trivial_envelope.findings`), so doing so silently applies zero fixes every round:
  ```
  jq -c '.trivial_envelope' route_output.json > "$gate_out_dir/annotated-envelope.json"
  . "$SKILL_DIR"/lib/state-path-guard.sh
  (
    cd -- "$checkout_root" || exit 1
    gauntlet_clean_git_environment "$SKILL_DIR"/scripts/apply-auto-fix-code.sh \
      --test-cmd "<cmd>" "$gate_out_dir/annotated-envelope.json"
  )
  ```
  Run the applier with the same scrubbed Git environment and checkout root as Guardrail 4. The applier prints its manifest path to stderr; capture the reported path in
  `$auto_fix_manifest` for the claims join below. The manifest records only
  `(kind, file, line, status, ...)`, so it must be joined back to
  `annotated-envelope.json` to recover each finding's `category` and `summary`.
- **Gate-status rows (print BEFORE the convergence decision)**: for each of this round's gate envelopes, run `run-gate.sh status-row` and print the row it emits — the ONLY gate-status table this skill shows, script-emitted, never hand-authored:
  Each row reads a status-only copy of its envelope, never the original, so the row counts only actionable findings. `gauntlet_status_copy` sets the copy's `.findings` to the slot's records in `findings.jsonl`, matched by `lens`, which `normalize` sets to the `<name>` in `<name>.envelope.json`. An `approve` or `needs-attention` envelope whose `degraded_reason` is non-null (an incomplete deep-review lens) becomes `error` whatever its findings, because a lens that never completed is not a clean review. Otherwise, when the original envelope has findings and none of them reached `findings.jsonl`, the slot's `<name>.normalized.jsonl` decides: if it holds rows, the advice split removed them all and a `needs-attention` status becomes `approve`; if it holds none or is missing, normalization never ran for the slot, so the copy's status becomes `error` with `degraded_reason` `normalized findings missing`, and a missing normalization never reads as approval. Every other status is kept. An unreadable envelope falls back to its original path, so `status-row` still emits its `error` row. The copy path passes `gauntlet_assert_no_symlink` before anything is written to it, and the original envelope passes it before it is read; a refusal leaves the copy unwritten and prints the refused path, so `status-row`'s own read guard refuses it too and emits an `error` row. The original envelopes stay unchanged, and their gate outcomes classify unresolved slots; a slot whose status copy reads `error` also counts toward `--unresolved`, so neither a missing normalization nor an incomplete lens lets the round converge.
  ```
  . "$SKILL_DIR"/lib/state-path-guard.sh
  . "$SKILL_DIR"/steps/status-copy.sh # inlined: status-copy.sh
  "$SKILL_DIR"/lib/run-gate.sh status-row "$(gauntlet_status_copy "$envelope_codex_review")"
  "$SKILL_DIR"/lib/run-gate.sh status-row "$(gauntlet_status_copy "$envelope_codex_adversarial")"
  "$SKILL_DIR"/lib/run-gate.sh status-row "$(gauntlet_status_copy "$envelope_deep_review_gated")"
  "$SKILL_DIR"/lib/run-gate.sh status-row "$(gauntlet_status_copy "$envelope_security_review")"
  ```
  Emit one row per gate slot, every round, including slots that are skipped,
  deferred, or errored; the table's row count always equals the four-slot count.
  Columns (in emission order): `gate`, `status`, `duration_s`, `findings`, `degraded_reason`. Bounded gates 1 and 2 carry `duration_s` from `gate_run_bounded`; the conductor stamps every non-bounded slot's `duration_s` and `degraded_reason` before calling `status-row`. A missing `duration_s`/`degraded_reason` renders `-`, never the raw `null` token.
- **Regression key wiring**: the variables above are round-scoped. After the
  reconciled envelope exists, persist `$gate_out_dir/present-findings.jsonl`
  as a display sidecar for `findings-ledger.sh`, never as a ledger input.
  For each compact finding object, invoke `"$SKILL_DIR"/scripts/finding-key.sh -`
  on that object individually. Omit any row that yields no key.
  Store `key`, `file`, `line`, `category` and `summary`. Apply the same
  `gauntlet_state_path_writable` predicate (label present-findings) used for
  `open-guardrail8.jsonl` to `present-findings.jsonl` and its exclusive
  `present-findings.tmp.tool-out.json` in the same directory, even when no fixer
  ran. Define the predicate before either JSONL write, and recheck both paths
  before the atomic rename. Stop before ledger append if a guard or write fails.
  Then merge applier-owned trivial claims and fixer-owned substantive claims
  into the claimed findings file. Include only claims Guardrail 4 verified
  against the live diff when generating that file and deriving `claimed-keys.txt`.
  Record the zero-based indexes of verified claims in the persisted report's
  `claimed` array as `verified_fixer_claim_indexes_json`. Use `[]` if none passed.
  Treat an absent or null `claimed` field as an empty array.
  Keep each accepted claim object intact for root-cause capture. A finding key
  alone cannot distinguish two claims with different evidence.
  ```bash
  . "$SKILL_DIR"/lib/state-path-guard.sh
  for key_out in "$present_keys_file" "$claimed_findings_file" "$claimed_keys_file"; do
    gauntlet_state_path_writable "$key_out" round-keys || exit 1
  done

  # Present keys are the ledger's promotion evidence from reconciled.json,
  # never the display sidecar. .findings[]? keeps extraction total under
  # pipefail when .findings is missing or null.
  jq -c '.findings[]?' "$gate_out_dir/reconciled.json" \
    | "$SKILL_DIR"/scripts/finding-key.sh - > "$present_keys_file"

  claimed_args=(--envelope "$gate_out_dir/annotated-envelope.json")
  [[ -s "${auto_fix_manifest:-}" ]] && claimed_args+=(--manifest "$auto_fix_manifest")
  verified_claims=""
  if [[ -e "$gate_out_dir/fixer-report.json" || -L "$gate_out_dir/fixer-report.json" ]]; then
    gauntlet_assert_no_symlink "$gate_out_dir/fixer-report.json" verified-claims || exit 1
    [[ -f "$gate_out_dir/fixer-report.json" ]] || exit 1
    verified_claims="$(set -o pipefail
      iconv -f UTF-8 -t UTF-8 < "$gate_out_dir/fixer-report.json" |
        jq -cRs -L "$SKILL_DIR/lib" --argjson verified "$verified_fixer_claim_indexes_json" '
          include "strict-report";
          strict_report | (.claimed | if . == null then [] else . end) as $claims
          | if ($claims | type == "array") and ($verified | type == "array")
              and all($verified[]; type == "number" and floor == . and . >= 0 and . < ($claims | length))
            then ($verified | unique[]) as $i | $claims[$i]
            else error("invalid verified claim indexes or fixer claims")
            end
        ')" || exit 1
  fi
  {
    "$SKILL_DIR"/scripts/claimed-findings.sh "${claimed_args[@]}" || exit 1
    if [[ -n "$verified_claims" ]]; then printf '%s\n' "$verified_claims"; fi
  } > "$claimed_findings_file" || exit 1

  # One key list from both sources.
  "$SKILL_DIR"/scripts/finding-key.sh "$claimed_findings_file" \
    | sort -u > "$claimed_keys_file"
  ```
- **Capture root causes**: after Guardrail 4 verification and after generating `claimed-keys.txt`, run `lib/write-root-causes.sh` before the convergence decision. Its only claim input is the conductor's `claimed-findings.jsonl`. Claims sharing a finding key and line each contribute their own root cause. The writer removes one occurrence of each full applier-owned claim object from the combined stream. It also reads `claimed-keys.txt`, the applier manifest when present, `quarantine.jsonl`, and the run's `open-guardrail8.jsonl`. An absent quarantine file counts as empty. Both claim files are required, including on a clean round. The writer writes `round-N/root-causes.jsonl` for verified substantive claims with a well-formed `root_cause`. It checks membership in `claimed-keys.txt` and excludes quarantined, open Guardrail 8, and applier-applied entries. Capture its stdout count of verified substantive claims without a usable `root_cause` and relay its warning when the count is nonzero. Include `Unreported root causes: <N>` in the round's status line, including when the count is zero. In a clean round with no `fixer-report.json`, still run the writer. It prints `0`, so the status line shows `Unreported root causes: 0`. Keep the count out of persisted state and `--table`.
  ```
  root_cause_args=(--run-dir "$run_dir" --round "$round_n")
  [[ -s "${auto_fix_manifest:-}" ]] && root_cause_args+=(--manifest "$auto_fix_manifest")
  unreported_root_causes="$("$SKILL_DIR"/lib/write-root-causes.sh "${root_cause_args[@]}")" || exit 1
  ```
- **Record the round end OID.** Skip this step in quick mode. After the applier and fixer finish and the conductor verifies the accepted edits, update `oids.json` before appending the round. Use the verified live HEAD if both the source tree is clean and the claim batch is committed. Use `end_oid: null` if the source tree is dirty or any claimed fix is uncommitted. The fixer brief requires verification and full CI, and leaves committing implicit. A round with no fixer still records its end state. An unchanged HEAD yields a null `fix_oid`, even when there is a claim.

  Source the guard and use the same checkout-bound Git invocation for both the clean-tree check and the end OID. Bind `claim_batch_committed` to `true` if all claimed fixes are committed (including a round with no claims), or `false` otherwise. Then run this block with the selected checkout and round variables. Untracked files under `.gauntlet/` and `.deep-review/` are the run's own state and do not make the tree dirty; every other change does.

  ```bash
  . "$SKILL_DIR"/lib/state-path-guard.sh
  round_dir="$run_dir/round-$round_n"
  oid_file="$round_dir/oids.json"
  oid_tmp="$round_dir/oids.tmp.tool-out.json"
  gauntlet_state_path_writable "$oid_file" round-oids || exit 1
  gauntlet_state_path_writable "$oid_tmp" round-oids || exit 1
  source_status="$(gauntlet_clean_git -C "$checkout_root" status --porcelain --untracked-files=no --ignore-submodules=none)" || exit 1
  if [[ -z "$source_status" ]]; then
    source_status="$(gauntlet_clean_git -C "$checkout_root" status --porcelain --untracked-files=normal -- . ':(top,exclude).gauntlet' ':(top,exclude).deep-review')" || exit 1
  fi
  end_oid=""
  if [[ -z "$source_status" && "$claim_batch_committed" == true ]]; then
    end_oid="$(gauntlet_clean_git -C "$checkout_root" rev-parse --verify HEAD)" || exit 1
  fi
  oid_payload="$(jq -ec --arg end_oid "$end_oid" '
    if (.start_oid | type == "string" and length > 0) then
      .end_oid = (if $end_oid == "" then null else $end_oid end)
    else error("round OIDs have no start_oid") end
  ' "$oid_file")" || exit 1
  gauntlet_guarded_atomic_write "$oid_file" "$oid_tmp" round-oids replace "$oid_payload"$'\n' || exit 1
  ```

- **Convergence decision** (after the status rows are printed for the round). Read [Root-cause stop](root-cause-stop.md#root-cause-stop) before running this block:
  ```
  . "$SKILL_DIR"/lib/gauntlet-common.sh
  . "$SKILL_DIR"/lib/state-path-guard.sh
  derive_quarantine_count() {
    local open_file="$run_dir/open-guardrail8.jsonl" open_count=0
    if [[ -e "$open_file" || -L "$open_file" ]]; then
      gauntlet_assert_no_symlink "$open_file" guardrail8-quarantine || return 1
      if [[ ! -f "$open_file" ]]; then
        echo "review-gauntlet: open Guardrail 8 state is not a regular file" >&2
        return 1
      fi
      open_count="$(awk 'END { print NR + 0 }' "$open_file")" || return 1
    fi
    printf '%s\n' "$((design_conflict_count + open_count))"
  }
  quarantine_count="$(derive_quarantine_count)" || exit 1
  ledger_args=(--ledger "$ledger_path" --target "$canonical_target" --count <N> --structural <N> --local <N> --pass-type <full|confirm> --quarantine "$quarantine_count" --unresolved <N> --present-keys "$present_keys_file")
  if [[ -s "$claimed_keys_file" ]]; then
    ledger_args+=(--claimed-keys "$claimed_keys_file")
  fi
  ledger_decision="$("$SKILL_DIR"/lib/convergence-ledger.sh "${ledger_args[@]}")" || exit 1
  stop_cluster="$("$SKILL_DIR"/lib/root-cause-stop.sh --check --ledger "$ledger_path")" || exit 1
  ```
  Set `--quarantine` on every round to the design-conflict queue size plus the number of lines still present in `$run_dir/open-guardrail8.jsonl`; `--resume` uses the same guarded file.
  `--present-keys <file>` is a newline-separated list of every reconciled finding's regression key this round (via `scripts/finding-key.sh`) and is passed on every round, including a clean full pass where the file is legitimately empty. `--claimed-keys <file>` is the keyed list formed from the applied trivial and substantive finding objects above; pass it only when `$claimed_keys_file` is non-empty. Using `--claimed-keys` without `--present-keys` is an error, so never do that. Claims are evaluated for deferred promotion only on the next complete full pass with `--unresolved 0` and supplied present-key evidence.
  Use those rules to route `stop_cluster` and `ledger_decision` before preparing another round.

`run-gate.sh reconcile` invokes this skill's bundled `reconcile-findings.sh` without `--skill`. Gate findings passed into reconcile must not carry `auto_fix` blocks.
