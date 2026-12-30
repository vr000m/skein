<!-- reference: finding schema and reconciliation, read when the lenses are done -->

### 3. Deduplicate Findings

<!-- BEGIN GENERIC FINDING SCHEMA AND MERGE -->
- **Finding schema (per-lens emit)**: every finding has the fields `{lens, severity, category, file, line, summary, evidence, suggestion}` and is emitted as one JSON object per line (JSON-Lines). The `lens` field is mandatory — it carries provenance into reconciliation. Findings MAY additionally carry an optional `auto_fix: {kind, before, after, scope}` block proposing a structural, semantics-preserving edit.
- **Severity values**: `severity ∈ {Critical, Important, Minor}` — no other values.
- **Reconciliation signature**: structural matching uses `(file, line, category)` only. There is no free-text `summary` component in the signature, because lenses run in fresh context with no shared vocabulary and would never byte-match summaries for the same defect.
- **Merge rule**: findings sharing a `(file, line, category)` signature merge into one. The merged finding's `Lenses:` field is the sorted-unique union of source lenses; its severity is the highest of the group (Critical > Important > Minor). Findings that share `(file, line)` but differ in `category` do NOT merge — they emit a "Related findings" cross-reference instead, listed under both findings.
- **Unanchored findings (no location)**: a finding with BOTH an empty `file` AND an absent `line` has no location anchor, so its `(file, line, category)` signature carries no structural identity. The reconciler gives each such finding a unique signature — unanchored findings never merge into one another and never emit a "Related findings" cross-reference. Anchoring a finding to a concrete `(file, line)` whenever one exists is therefore what lets two lenses reporting the same defect reconcile into one; findings left unanchored are always reported individually — including exact duplicates from a single lens, which are surfaced separately rather than collapsed (without a location the reconciler cannot tell a repeated report from two distinct unanchored defects, and surfacing both is safer than silently dropping one).
- **Mixed-severity text preservation**: on merge, the highest-severity contributing lens's `summary`, `evidence`, `suggestion`, and optional `auto_fix` block are preserved verbatim (ties broken by alphabetical lens name). Lower-severity contributing lenses are cited only via the `Lenses:` field; their text is not concatenated.
- **Provenance (`Lenses:` field)**: the reconciliation step injects a `Lenses:` field on every finding, always populated, sorted alphabetically and deduplicated. Single-source findings show `Lenses: [<one>]`; merged findings show every source lens.
- **Canonical sort order**: severity (Critical → Important → Minor) → category → file → line → sorted lenses. Identical input under shuffled lens-arrival order MUST produce byte-identical output.
- **Summary semantics**: `merged` counts signatures corroborated by ≥2 distinct lenses; `unique` counts signatures reported by exactly one lens (single-source). Invariant: `merged + unique == len(findings)`. `related` counts cross-category cross-references at the same `(file, line)`; cross-file related pairs are NOT representable in this schema (the renderer asserts this invariant).
- **Empty input**: reconciliation still emits the structured report with `schema_version: 2, summary: {raw: 0, merged: 0, unique: 0, related: 0, dropped: 0}`, an empty `findings` array, and an empty `related` array. The report's top-line `Reconciliation:` summary still renders with all zeros.
- **Schema versioning**: every envelope carries `"schema_version": 2` at the root. The renderer asserts this matches its expected version and exits non-zero on mismatch (or when the field is absent). Bump in lockstep on both producer (`scripts/reconcile-findings.sh`) and consumer (`scripts/render-reconciled-report.sh`) when changing the envelope shape. v2 added the optional `auto_fix` block; v1 envelopes/JSONL findings without it are upgraded in-flight (treated as advisory, never applied).
- **jq fallback boundary**: v1-style JSONL findings without `auto_fix` keep the existing awk fallback. Findings with `auto_fix` require jq for structural validation and fail clearly if jq is unavailable.
- **Auto-fix proposal block (optional, v2+)**: `auto_fix` carries `{kind: string, before: string, after: string, scope: string}`. `kind` MUST be drawn from the per-skill allowlist in `scripts/auto-fix-allowlist.json`. `scope` typing is per skill — `/deep-review` uses `scope ∈ {"file", "function", "block"}` (informational), and `/review-plan` uses `scope = "<path>:<start-line>[-<end-line>]"` (single-line spans only in v1). The lens *proposes*; the audit step (`scripts/audit-auto-fix-eligibility.sh`) and applier scripts *gate* via the allowlist and (for `/review-plan`) the scope-forbid list. Unknown `kind` → dropped to surfaced.
- **Malformed `auto_fix` → reject envelope**: present-but-malformed blocks (missing `kind`/`before`/`after`/`scope`, non-string values, malformed per-skill scope) are lens-emission bugs. The reconciler exits non-zero with `auto_fix block malformed: <reason>` rather than silently demoting the finding.
- **Allowlist source of truth**: `scripts/auto-fix-allowlist.json` is the single source for trivial-tier kinds. Cited verbatim here so `scripts/check-prompt-parity.sh` can assert byte-identity across `.claude` and `.codex` mirrors:
  - `/deep-review`: `["docstring_typo","unused_import","unused_var","mechanical_replace","import_sort"]`
  - `/review-plan`: `["symbol_rename","path_rename","line_anchor_refresh","marker_refresh","prose_typo","prose_clarify"]`
- **`[AUTO-FIXABLE]` annotation rule**: the renderer is pure envelope-to-markdown. `[AUTO-FIXABLE]` is shown only for findings whose `auto_fix_status` has been precomputed as `"would_apply"` by `scripts/audit-auto-fix-eligibility.sh`. Findings carrying an `auto_fix` block that fail allowlist (`rejected_kind`) or scope-forbid (`rejected_scope`) are NOT annotated.
- **Errored or timed-out lenses**: surfaced as `errored` / `timed_out` adjacent to the reconciled findings, not silently omitted and not fed into reconciliation.
- **Single point of contact with the script**: the orchestrator collects per-lens findings as JSON-Lines and pipes them through the standalone reconciler. The literal command is:

  ```
  # documentation only — the operative invocation is base-dir-anchored elsewhere; do not anchor this example (it would break GENERIC-block byte-parity)
  cat findings.jsonl | scripts/reconcile-findings.sh --skill <deep-review|review-plan>
  ```

  All merge logic lives in `scripts/reconcile-findings.sh`; the SKILL.md prose does not duplicate it. `--skill` is required whenever any finding carries an `auto_fix` block so the per-skill scope typing can be validated.
<!-- END GENERIC FINDING SCHEMA AND MERGE -->

### 3.5. Reconcile Findings

After every lens subagent has returned (Step 2) and before the report is emitted to the user (Step 5), run the reconciliation pass. This step is structural — **no LLM call is made inside Step 3.5**. Matching is performed entirely on the `(file, line, category)` signature defined by the GENERIC block above; the orchestrator never asks a model to decide whether two findings are the same defect.

**Resolving the bundled pipeline.** The auto-fix pipeline ships *inside this skill* under `scripts/` (placed there by `bundle-appliers.sh`, byte-identical to the repo canonical) so it resolves wherever the skill is installed — never from the current working directory.

All operative invocations below use `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/…`. If `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/` is absent, **abort with a clear error** — never fall back to applying fixes by hand or running an unbundled script. The gated applier's safety contract (mandatory `--test-cmd`, one test run per fix, blob restore on failure without touching `HEAD`) holds only when the bundled applier runs.

Before collecting, Read [dispatch.md](dispatch.md) if its collector flags are no longer visible. Before rendering, Read [Step 5](report.md#5-present-findings) for the report template.

Procedure:

1. **Collect lens output as JSON-Lines.** Produce the stream from disk: `"${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/collect-lens-results.sh --root "<repo-root>" --skill deep-review --run-id "<run_id>" --expected-file "<repo-root>/.deep-review/lenses/<run_id>/expected.json" [--attempts "<lens>:<n>" ...] [--from-attempt "architecture:<N>"] --findings-jsonl > findings.jsonl` — the collector emits exactly the GENERIC block's `{lens, severity, category, file, line, summary, evidence, suggestion}` shape, restoring the `lens` key and splitting `location` into `file`/`line`. Never hand-assemble this file from lens replies. Errored or timed-out lenses are tracked separately for the report header (per the GENERIC block); on-disk findings from a `partial`/`timed_out` lens are still included in this stream (recovering them is the point of the disk-first design) — only their non-terminal lens *status* is excluded from feeding the report header as if the lens fully completed.
2. **Set decision candidates aside, then pipe the rest through `scripts/reconcile-findings.sh`.** This script is the single source of truth for the merge rule, the canonical sort order, and the related-findings cross-reference logic of every row it receives. It merges by `(file, line, category)` and keeps one summary, so a same-line excuse would absorb a decision candidate. First set aside every row `advice_filter` matches. This skill owns that predicate, because its Documentation Lens emits the `Decision candidate:` prefix, and `skein:review-gauntlet` reuses it to split advice: category `Documentation`, severity `Minor` and a string summary that begins with exactly `Decision candidate:`. Any other summary, a misspelled or recased prefix included, is reconciled like every other finding. Reconcile the rest, then append the advice rows back unmerged, one finding each, so a same-line excuse and candidate stay separate findings. The commands read `findings.jsonl` twice and write no other file. **Output uniqueness:** every reconciled finding has a unique `(file, line, category)`; an appended advice row may share that signature with one reconciled finding and differs from it by summary, so any consumer keyed by the signature adds the summary when two findings share one, as Step 5.5's suppress keys do. The appended rows are the one exception to the reconciler's contract: the last `jq` builds their row fields (a non-numeric line becomes `-1`), they follow the reconciled findings in `(file, line, summary)` order, and they take no part in `related`. They carry no `auto_fix` proposal: a candidate is information, not an edit. `pipefail` makes a reconciler failure (exit 2) the pipeline's status; without it the last `jq` exits 0 on empty input and hides the failure. Invoke it with the literal commands:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   set -o pipefail
   advice_filter='(.category == "Documentation") and (.severity == "Minor") and ((.summary | type) == "string") and (.summary | startswith("Decision candidate:"))'
   jq -c "select($advice_filter | not)" findings.jsonl | "${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/reconcile-findings.sh --skill deep-review \
     | jq --slurpfile all findings.jsonl '($all | map(select('"$advice_filter"') | {severity, category, file, line: ((.line // "") | if . == "" then -1 else (tonumber? // -1) end), lenses: [.lens], summary, evidence, suggestion}) | sort_by(.file, .line, .summary)) as $rows | .findings += $rows | .summary.raw += ($rows | length) | .summary.unique += ($rows | length)'
   ```

   The pipeline emits canonical reconciled JSON on stdout: `{schema_version: 2, summary: {raw, merged, unique, related, dropped}, findings: [...], related: [...]}`, with the set-aside rows after the reconciled findings. Identical input under shuffled lens-arrival order MUST produce byte-identical output (the canonical sort order is the GENERIC block's invariant).
3. **Audit auto-fix eligibility before rendering.** Run the dry-run audit even when `--auto-fix=trivial` was not passed, using the literal command:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   "${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/audit-auto-fix-eligibility.sh --skill deep-review <envelope>
   ```

   The audit emits the same v2 envelope with `auto_fix_status` annotations. The renderer reads only this annotated envelope so `[AUTO-FIXABLE]` reflects the exact allowlist and drift gates the applier will use.

   **With `--report` only:** run this same audit command with its stdout redirected to a scratch file, so the audited envelope exists on disk for the report step. The audit script's own stdout is the file's content — never hand-assemble the JSON. Create the file with `mktemp` **outside** `.deep-review/` and note the path `mktemp` prints (shell variables do not survive between Bash tool calls):

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   report_envelope="$(mktemp "${TMPDIR:-/tmp}/skein-report-envelope.XXXXXX")"
   "${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/audit-auto-fix-eligibility.sh --skill deep-review <envelope> > "$report_envelope"
   ```

   Then use that file as the audited envelope for the rest of the run. Step 5.5 deletes it. The capture is the same in any order of Step 4 and Step 4.5, because the report step runs after both. If any command after the envelope capture fails before the hook runs, immediately remove the exact envelope path recorded from `mktemp`. If the suppress-keys file already exists, remove its exact recorded path too. Then stop the report workflow. On the normal path, leave cleanup to the hook.

   **Schema lockstep (outside the GENERIC block):** `scripts/render-report.py` is a third consumer of the v2 envelope, next to `scripts/reconcile-findings.sh` (producer) and `scripts/render-reconciled-report.sh` (consumer). It asserts `schema_version == 2` on envelopes. When the envelope shape changes, bump the version in lockstep in all three.
4. **Render the annotated JSON into the report template.** Use the report template in [Step 5](report.md#5-present-findings): the `Reconciliation:` summary line is populated from the script's `summary` block; each finding renders the `Lenses:` field (always populated, sorted alphabetically and deduped); merged findings whose same-`(file, line)`-different-category counterparts appear in the script's `related` block render the `Related findings:` subsection.
5. **Emit the rendered report.** Hand off to Step 4 (Apply Suppression) and Step 5 (Present Findings). The annotated reconciled JSON is the ground truth for both the suppression match keys and the rendered output — do not re-merge findings downstream.

Forbidden inside Step 3.5:
- LLM calls of any kind. The merge rule is structural.
- Free-text similarity matching across lens summaries. Lenses run in fresh context with no shared vocabulary; their summaries paraphrase the same defect differently and would never match.
- Mutating the canonical sort order in the rendered report. The script's output order is the report's order.
