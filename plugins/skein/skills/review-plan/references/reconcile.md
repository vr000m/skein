<!-- reference: reconciliation and the contradiction pass, read when the lenses are done -->

### Step 3: Reconcile Findings

After every lens agent has returned (Step 2) and before the report is presented to the user (Step 5), run the reconciliation pass. This step is structural — **no LLM call is made inside Step 3**, except Step 3 sub-step 2.5 (the Contradiction Pass). Matching is performed entirely on the `(file, line, category)` signature defined by the GENERIC block below; the orchestrator never asks a model to decide whether two lens findings describe the same plan-level issue.

The merge logic — schema, signature, severity policy, canonical sort, and related-findings cross-reference — is documented authoritatively in the GENERIC block. Read it as the binding contract; the prose around it walks through how the orchestrator applies it.

**Resolving the bundled pipeline.** The auto-fix pipeline ships *inside this skill* under `scripts/` (placed there by `bundle-appliers.sh`, byte-identical to the repo canonical) so it resolves wherever the skill is installed — never from the current working directory.

All operative invocations below use `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/…`. If `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/` is absent, **abort with a clear error** — never fall back to applying fixes by hand or running an unbundled script. The gated applier's safety contract (the marker-hash check at Step 7, plus the per-fix blob restore) holds only when the bundled applier runs.

Before collecting, Read `references/dispatch.md` if its collector flags or worker message are no longer visible. Before rendering, Read [Step 5](report.md#step-5-present-findings) for the report template.

Procedure:

1. **Collect lens output as JSON-Lines.** Produce the stream from disk: `"${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/collect-lens-results.sh --root "<repo-root>" --skill review-plan --run-id "<run_id>" --expected-file "<repo-root>/.review-plan/lenses/<run_id>/expected.json" [--attempts "<lens>:<n>" ...] [--from-attempt "architecture:<N>"] --findings-jsonl > findings-lenses.jsonl` — the collector emits exactly the GENERIC block's `{lens, severity, category, file, line, summary, evidence, suggestion}` shape, restoring the `lens` key and splitting `location` into `file`/`line`. Never hand-assemble this file from lens replies. Errored or timed-out lenses are tracked separately for the report header (per the GENERIC block); on-disk findings from a `partial`/`timed_out` lens are still included in this stream (recovering them is the point of the disk-first design) — only their non-terminal lens *status* is excluded from feeding the report header as if the lens fully completed. The stream is written to the **immutable** `findings-lenses.jsonl`, except Step 3 sub-step 2.5 (the Contradiction Pass): sub-step 2 (pass A) reads `findings-lenses.jsonl` directly and redirects its envelope to `reconciled-pass-a.json`; sub-step 2.5 writes its own output to `findings-contradiction.jsonl` and then rebuilds `findings.jsonl` — rebuilt by concatenation, never appended in place (`cat findings-lenses.jsonl findings-contradiction.jsonl > findings.jsonl`) — which is what makes a Step 3.5 retry idempotent by construction. When a finding cites a specific plan line (most assumptions, architecture, and sequencing findings quote one in their evidence), set `file` to the live plan's path, never the snapshot's, and `line` to that line so corroborating lenses reconcile into one finding; leave `file`/`line` empty only when the finding genuinely has no plan-location anchor (the reconciler then keeps each such finding distinct rather than collapsing them — see the GENERIC block).
2. **Pipe through `scripts/reconcile-findings.sh` (reconciliation pass A).** This script is the single source of truth for the merge rule, the canonical sort order, and the related-findings cross-reference logic. Pass A serves two jobs: fail-fast validation of the five-lens JSON-Lines before Step 3.5's Contradiction Pass call is dispatched, and producing the designated fallback envelope if Step 3.5 errors, times out, or degrades the stream (see Architecture Decisions, "Decision (grilled): pass A is fail-fast validation and the Step 3.5 fallback envelope"). Invoke it with the literal command, reading the immutable `findings-lenses.jsonl` and redirecting the envelope to `reconciled-pass-a.json`:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   cat findings-lenses.jsonl | "${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/reconcile-findings.sh --skill review-plan > reconciled-pass-a.json
   ```

   The script emits canonical reconciled JSON on stdout: `{schema_version: 2, summary: {raw, merged, unique, related, dropped}, findings: [...], related: [...]}`. Identical input under shuffled lens-arrival order MUST produce byte-identical output (the canonical sort order is the GENERIC block's invariant).

#### Contradiction Pass (model: opus, effort: high)

<!-- opus/high: comparing plan sections and per-lens finding text for logical conflict is judgment work, not lookup. -->

2.5. **Detect Contradictions.** A single fresh-context `Agent` call, dispatched **sequential, not parallel** — not a sixth roster lens, and never dispatched alongside the Step 2 five. It runs after all five lenses have returned and pass A has validated their stream, and before sub-step 3's auto-fix audit. Same isolation contract as the Step 2 lenses: no parent conversation history, only the plan snapshot and the raw pre-merge findings stream.

   Render the prompt with the bundled script, as for the lenses, and send the worker only the instruction to read the printed file (use the worker message in [dispatch.md](dispatch.md)):

   ```bash
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   REPO_ROOT="$(git rev-parse --show-toplevel)"
   RUN_ID="<run_id>"
   PLAN_SNAPSHOT="$REPO_ROOT/.review-plan/lenses/$RUN_ID/plan.snapshot.md"
   "${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/render-lens-prompts.py --root "$REPO_ROOT" --skill review-plan --run-id "$RUN_ID" --attempt 1 \
     --lens contradiction --input PLAN_CONTENT="$PLAN_SNAPSHOT" --text PLAN_FILE="$PLAN_SNAPSHOT" \
     --input RAW_FINDINGS_JSONL=findings-lenses.jsonl
   ```

   Supply the same snapshot as Step 2 and the raw findings file. The renderer escapes `{{PLAN_CONTENT}}`, `{{PLAN_FILE}}`, and `{{RAW_FINDINGS_JSONL}}` in the template's `<untrusted-content>` blocks. This pass is fed the **pre-merge stream, not the reconciled envelope**, precisely *because* the GENERIC block's Mixed-severity text preservation rule is lossy — pass A has already applied it, discarding all but the highest-severity contributor's text wherever two findings share the full `(file, line, category)` signature. Feeding it the reconciled envelope would delete the very conflicting-suggestion pairs this pass exists to detect.

```
{{> references/lens-contradiction.md}}
```

   Before writing the Step 3.5 agent's JSON-Lines, apply Step 1's anchor rule to each contradiction record's `file` field. If it names the snapshot, set it to the live plan's path. Wire the re-reconciliation (**never by hand**): write the result to `findings-contradiction.jsonl` (`>`, never `>>` — overwritten fresh every run, empty on a clean pass), rebuild `findings.jsonl` by concatenation (`cat findings-lenses.jsonl findings-contradiction.jsonl > findings.jsonl`), then re-run the literal pass-B command:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   cat findings.jsonl | "${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/reconcile-findings.sh --skill review-plan
   ```

   Reconciliation therefore runs twice per invocation. `plan_hash` and `run_id` are untouched by either pass. The orchestrator computes `plan_hash` from the snapshot once, immediately before pass A, and passes it and the run's `run_id` to `persist-review-state.sh` unchanged at Step 5.

   **Fallback (falls back to pass A's envelope):** under any of the following four conditions, leave `findings.jsonl` at its pass-A content, proceed with `reconciled-pass-a.json` in place of pass B's envelope, and surface `contradiction` in the report's `errored`/`timed_out` list:
   1. Step 3.5 errors, including a failed contradiction prompt render.
   2. Step 3.5 times out.
   3. Pass B exits non-zero.
   4. Pass B's `summary.dropped` exceeds pass A's, or pass B's `summary.raw` is less than pass A's (either means Step 3.5's output degraded the stream rather than adding to it).

3. **Audit auto-fix eligibility before rendering.** Run the dry-run audit even when `--auto-fix=trivial` was not passed, on pass B's envelope (or pass A's, under the fallback above), using the literal command:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   "${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/audit-auto-fix-eligibility.sh --skill review-plan --plan "<reviewed-plan>" <envelope>
   ```

   The audit emits the same v2 envelope with `auto_fix_status` annotations. The renderer reads only this annotated envelope so `[AUTO-FIXABLE]` reflects the exact allowlist, path binding, drift, and scope-forbid gates the applier will use.
4. **Render the annotated JSON into the report template.** Use the report template in [Step 5](report.md#step-5-present-findings): the `Reconciliation:` summary line is populated from the script's `summary` block; each finding renders the `Lenses:` field (always populated, sorted alphabetically and deduped — this replaces the prior one-sentence `[Lens] / [Category]` collapse rule and uniformly handles ≥1 source lens); merged findings whose same-`(file, line)`-different-category counterparts appear in the script's `related` block render the `Related findings:` subsection.
5. **Hand off to Step 4 and Step 5.** The annotated reconciled JSON is the ground truth for both the rubric self-check and the rendered output — do not re-merge findings downstream, except Step 3 sub-step 2.5 (the Contradiction Pass), whose own output re-enters reconciliation as pass B before this hand-off, never as a hand-merge into the already-reconciled envelope.

Forbidden inside Step 3:
- LLM calls of any kind, except Step 3 sub-step 2.5 (the Contradiction Pass). The merge rule itself is structural; sub-step 2.5 makes exactly one `Agent` call, whose output re-enters the same structural reconciler as the five lenses rather than being hand-merged.
- Free-text similarity matching across lens summaries **as a merge signal**, except Step 3 sub-step 2.5 (the Contradiction Pass), which is permitted to compare lens text semantically **only to emit a new `Contradiction` finding** — never to merge or collapse existing findings. Lenses run in fresh context with no shared vocabulary; their summaries paraphrase the same defect differently and would never match, so the structural `(file, line, category)` signature must never be perturbed by semantic similarity — `reconcile-findings.sh` remains purely structural in both reconciliation passes.
- Mutating the canonical sort order in the rendered report. The script's output order is the report's order.

The merge contract is:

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

**Extending "errored or timed-out lenses" to the Contradiction Pass (review-plan-specific; the GENERIC block above stays byte-identical with `deep-review` and is not the place for this).** The GENERIC block's "Errored or timed-out lenses" convention applies to Step 3.5 as well: the Contradiction Pass appears in that same `errored`/`timed_out` reporting as `contradiction` when it errors, times out, or triggers the pass-A fallback (see sub-step 2.5 above).
