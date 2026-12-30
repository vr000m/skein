<!-- reference: round input pinning, read before the first gate of a round -->

### Pin the round input before running gates

Read `references/target-and-resume.md` if the checkout and immutable reviewed scope rules are no longer visible.

Resolve the intended base to an immutable commit ID and require the pinned head to match the intended branch/PR head. At each new round, capture the source input once:

```bash
round_input="$(python3 -I -S "$SKILL_DIR"/native_gates.py fingerprint --repo "$repo_root")" || exit 2
round_head="$(printf '%s' "$round_input" | jq -er .head)"
round_fingerprint="$(printf '%s' "$round_input" | jq -er .fingerprint)"
round_base="<resolved immutable base commit ID>"
native_target_args=()
# Only when the selected target is explicitly uncommitted:
# native_target_args=(--uncommitted)
```

`native_gates.py` creates and removes an owned private clone for each native gate, with checkout hooks and ambient Git configuration disabled. Committed input requires a clean source checkout. Uncommitted input preserves staged, unstaged and untracked bytes, modes and symlink spellings. HEAD and the index/effective-input fingerprint are checked before and after native execution; the private snapshot is checked too. Unmerged, submodule, assume-unchanged and skip-worktree input is rejected explicitly, as are cyclic or escaping snapshot symlinks. Internal symlink spellings are preserved and resolve only within the frozen clone. Review targets stay pinned; fixes run only in the original checkout. Missing Python/adapter/schema stops the run. This is Codex-only authored runtime code; shared `lib/` files remain unchanged.

1. **Code-review gate (`native-codex-review`).** Use the same native `review/start` primitive as `codex exec review`, via a private stdio `codex app-server`. Codex 0.160.1 does not forward native `--output-schema`, and rendered review text omits the verdict. The adapter opts into `experimentalRawEvents`, retains the delegate's single raw `final_answer`, requires the matching review turn to complete successfully, and deterministically maps its validated native verdict/findings into the shipped gauntlet schema. Native review remains medium effort on the selected model, with read-only sandbox, approval policy `never` and ephemeral thread. Missing raw events, prose, incomplete/ambiguous output and unsupported runtimes are errors. No second model turn is used. Through the bounded helper:
   ```bash
   gate_run_bounded --gate codex-review "$budget_s" "$envelope_codex_review" "$toolout_codex_review" -- \
     python3 -I -S "$SKILL_DIR"/native_gates.py run --gate codex-review \
       --repo "$repo_root" --base "$round_base" --head "$round_head" \
       --expected "$round_fingerprint" "${native_target_args[@]}"
   ```
2. **Adversarial Codex-review gate (`native-codex-review`).** The same adapter uses ordinary `codex exec --ephemeral --sandbox read-only` with the shipped schema directly, at medium effort. Its prompt names the pinned diff (`git diff <base>...<head>`, or `git diff HEAD` plus untracked files) in the frozen clone. **Forbidden flags:** do not pass `--base`/`--uncommitted` to plain `codex exec`; they belong to native review. Through the bounded helper:
   ```bash
   gate_run_bounded --gate codex-adversarial "$budget_s" "$envelope_codex_adversarial" "$toolout_codex_adversarial" -- \
     python3 -I -S "$SKILL_DIR"/native_gates.py run --gate codex-adversarial \
       --repo "$repo_root" --base "$round_base" --head "$round_head" \
       --expected "$round_fingerprint" "${native_target_args[@]}"
   ```
   Only the adapter's locally validated final JSON reaches `gate_run_bounded`. Native app-server notifications stay inside the adapter; never send event streams or prose directly to the bounded helper. Do not add `-o` or `--json` to its public invocation.
3. **`skein:deep-review` gate (`skein-deep-review-gated`).** This slot exists on Codex, but running it from beneath another Codex worker is gated until nested `spawn_agent` topology and child tier evidence are confirmed. If this gauntlet is running at the top level and delegation availability/tier evidence is confirmed, run `skein:deep-review --verbose` at conductor top level. Never pass `--report`: this gauntlet owns its report and renders from the pooled round envelopes. `--verbose` is required, not optional: the normalization step below needs an `evidence` field for every finding, but deep-review's compact default omits Evidence/Suggestion for Minor findings unless `--verbose` is passed. When it runs, stamp `status` (`approve` if zero findings else `needs-attention`) and `degraded_reason` (`incomplete lens: <lens>, ...` when deep-review's report header names an errored, timed-out or partial lens, else `null`). Otherwise emit `status: "deferred"` with notes explaining that this is a permanent capability gap for the current topology evidence, not a transient unresolved gate.
4. **Security-review gate (`deferred`).** No Codex security-review primitive or `plugins/skein-codex` security-review skill exists in v1. Emit `status: "deferred"` with notes explaining that this is a permanent capability gap (or `skipped` when explicitly configured off); never pretend this gate ran.

Slots 3 and 4 do not use `gate_run_bounded`. The conductor constructs their
envelopes before normalization/status reporting, stamping identity and wall-clock
duration even when a slot is deferred or skipped:

```bash
deep_review_started_s="$(date +%s)"
# Run the gated slot when the topology check permits it; otherwise keep status deferred.
deep_review_duration_s="$(( $(date +%s) - deep_review_started_s ))"
jq -n \
  --arg gate "skein-deep-review-gated" \
  --arg status "deferred" \
  --arg degraded_reason "permanent capability gap: nested Codex delegation is not confirmed" \
  --argjson duration_s "$deep_review_duration_s" \
  '{gate: $gate, status: $status, findings: [], duration_s: $duration_s, degraded_reason: $degraded_reason}' \
  > "$envelope_deep_review_gated"

security_review_started_s="$(date +%s)"
security_review_duration_s="$(( $(date +%s) - security_review_started_s ))"
jq -n \
  --arg gate "security-review" \
  --arg status "deferred" \
  --arg degraded_reason "permanent capability gap: no Codex security-review primitive" \
  --argjson duration_s "$security_review_duration_s" \
  '{gate: $gate, status: $status, findings: [], duration_s: $duration_s, degraded_reason: $degraded_reason}' \
  > "$envelope_security_review"
```

The executable JSON Schema is shipped at `"$SKILL_DIR"/native-gate-schema.json`; every object is closed (`additionalProperties: false`) with all properties required. Nullable `auto_fix` objects require exactly `kind`, `before`, `after`, `scope`. The adapter rejects duplicate properties, non-finite numbers, multiple documents, wrong gate identities, contradictory status/findings and incomplete native events. The logical envelope shape is:

```json
{
  "gate": "string",
  "status": "approve | needs-attention | error",
  "findings": [
    {
      "file": "string",
      "line": "integer|null",
      "category": "string",
      "severity": "string",
      "confidence": "number|null",
      "summary": "string",
      "evidence": "string",
      "auto_fix": "object|null"
    }
  ],
  "notes": "string|null"
}
```

`approve` and `needs-attention` are review outcomes. `skipped` and `deferred` are explicit Codex capability outcomes and are never counted as clean gate passes. For convergence, classify each non-clean slot before computing `--unresolved`: `error` always counts as unresolved; `skipped` or `deferred` counts as unresolved only when it is unexpected or transient for that round; a known-in-advance permanent capability gap is excluded from `--unresolved` and reported separately.

Findings from supported gates are normalized to `(file, line, category, severity, confidence, summary, evidence)`. Any `auto_fix` proposal is held aside for Guardrail 2 route logic and stripped before dedup. The bundled reconciler receives only auto-fix-free findings.
