<!-- reference: state write and report format, read before presenting findings -->

### Step 5: Present Findings

Read `references/reconcile.md` if the annotated envelope, snapshot hash or reconciliation counts are no longer visible.

**Persist the post-audit annotated envelope before rendering.** Immediately before presenting findings, invoke the bundled persistence script on Step 3's post-audit annotated envelope (the output of sub-step 3's `audit-auto-fix-eligibility.sh`, carrying `auto_fix_status` — not the raw pre-audit `reconcile-findings.sh` output):

```
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/persist-review-state.sh --harness claude --plan-path "<reviewed-plan>" --plan-hash <output of git hash-object on the plan snapshot, computed immediately before Step 3 sub-step 2, reconciliation pass A> --run-id <timestamp> <path to the Step 3 post-audit annotated envelope, or pipe it on stdin>
```

Branch on the script's exit code:
- **`0` (success)** — proceed to render normally (compact or `--verbose`, per the flag).
- **non-zero exit `1` (best-effort write failure)** — the script printed `Could not persist findings JSON: <reason>` to stderr. Surface that exact warning line in the rendered report (immediately above the `**Full findings JSON**:` footer line below) and render **this run in full-verbose mode** — every severity gets full detail — regardless of whether `--verbose` was passed. This is a best-effort write; a failed persistence write should not also silently degrade the rendered detail.
- **non-zero exit `2` (usage/schema error)** — a contract violation (e.g. a bad invocation, or an envelope that isn't valid JSON), not a write failure; this should not happen in normal operation and points at a bundling or argument-passing bug rather than a disk/permissions problem. The script's diagnostic here is different — do not assume it says `Could not persist findings JSON:`. Handle it the same way as exit `1` (surface the diagnostic, render full-verbose), but treat it as a cue to double-check the invocation itself rather than a transient environment failure.

If `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/persist-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand or skipping persistence silently.

When writing the report, compare the live plan byte for byte with the run's snapshot. If the live plan differs, include `Plan changed during the review: findings apply to the revision read at dispatch.` below the overall summary.

Present the merged findings to the user. Format:

```markdown
## Plan Review: [plan-file-name]

**Overall**: [one-line summary covering five parallel lenses plus one sequential contradiction pass]

**Reconciliation**: raw=N merged=M unique=U related=R[ dropped=D]
**Contradictions**: N

### Critical
- **[Category]**: [Finding]
  - Lenses: [architecture, sequencing]
  - Evidence: [what was found in codebase or plan]
  - Suggestion: [what to add/change in the plan]
  - Related findings: **[Other Category]** [Severity] at same file:line — [one-line cross-reference]

### Important
- ...

### Minor
- **[Category]**: [one-line finding] (file:line)

---
**Full findings JSON**: .review-plan/latest-claude.json
**Next steps**: Review these findings and decide which ones to incorporate into the plan.
Update the plan with `/dev-plan update` for any accepted changes.
```

The `Reconciliation:` summary line is always rendered (zeros for empty input). The `dropped=D` term is appended only when the reconciler's `summary.dropped` is greater than zero, surfacing JSON-Lines parse failures into the rendered header so the user notices without reading stderr. **`**Contradictions**: N` is orchestrator-computed prose, not renderer output** — the orchestrator derives N with `jq '[.findings[] | select(.category == "Contradiction")] | length'` over pass B's post-audit envelope (or pass A's under the fallback) and renders it immediately after `**Reconciliation**:`. It is **always rendered, including `N=0`**, so `--batch`/CI runs — which skip Step 6.4 entirely and never grill anything — still surface that contradictions were detected. The `Lenses:` field replaces the prior `[Lens] / [Category]` prefix and uniformly handles ≥1 source lens — single-source findings show `Lenses: [<one>]`; merged findings show every source lens, sorted alphabetically and deduped. The `Related findings:` subsection is emitted only when the GENERIC block's same-`(file, line)`-different-category cross-reference rule applies; it cites the other category and its severity tier.

<!-- BEGIN PROSE RULE BLOCK B -->
Write the summary prose in plain language (ASD-STE100 is the inspiration, not a conformance target): sentences of 20 words or fewer, active voice, one term per concept, no filler.

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK B -->

**Default rendering (no `--verbose`): Minor findings are compact.** Critical and Important findings render exactly as shown above — full `Lenses:`/`Evidence:`/`Suggestion:`/optional `Related findings:` sub-bullets. Minor findings instead render as a single line: `- **[Category]**: [one-line finding] (file:line)` — the reconciled envelope's `summary` field (the GENERIC block's serialized field name; review-plan's lens *prompts* call this field `finding` pre-serialization, but Step 3 writes it into the envelope's `summary` key) rendered unabridged (no hard truncation, even at its up-to-two-sentence length), with a parenthesized `(file:line)` instead of the Critical/Important convention, and no `Evidence:`/`Suggestion:`/`Lenses:` sub-bullets. When the Minor finding has a "Related findings" cross-reference, append a terse inline suffix instead of the full sub-bullet: `- **[Category]**: [finding] (file:line) — see also [Other Category] at same location`. When the Minor finding has no usable location (either `file` is empty or `line` is absent — a narrower, rendering-only test than the GENERIC block's fully-unanchored merge-signature definition; a partially-anchored finding, e.g. `file` set but `line` missing, still counts as unanchored *here*, even though it is NOT unanchored for merge/relate purposes), omit the location segment and the "see also" suffix entirely: `- **[Category]**: [one-line finding]`. The `[AUTO-FIXABLE]` marker is unaffected by this and still appears on the title line whenever `auto_fix_status` is `would_apply` — compact mode only omits `Evidence:`/`Suggestion:` prose, never the marker. This is a display-only switch: it does not drop any underlying data — every finding still carries all five fields (Severity, Category, Location, Evidence, Suggestion) in the reconciled envelope; only the *rendered* Minor tier omits Evidence/Suggestion prose from display. The compact line is always a single physical line even when the underlying `summary` field contains embedded newlines — embedded newlines are collapsed to spaces when rendering the compact form. The Codex-only `**Dispatch**:` line (when present) is unaffected by this rule — it is not part of per-finding rendering.

**`--verbose` (passed): every severity renders in full detail.** When `--verbose` is passed, Minor findings render identically to Critical/Important — full `Lenses:`/`Evidence:`/`Suggestion:`/`Related findings:` sub-bullets, i.e. today's unconditional behavior, restored for every severity.

**JSON pointer footer (always present, both compact and verbose modes).** Every rendered report ends with a `**Full findings JSON**: .review-plan/latest-claude.json` line naming the per-harness state file path, immediately **before** the `**Next steps**:` line — a fixed position, matching deep-review's Requirement 3 footer, not a per-mirror choice — so the user can inspect the full reconciled findings directly (e.g. `jq '.findings' .review-plan/latest-claude.json`) instead of asking for a re-summary. (Use `.findings`/`.summary`/`.related` keys here, not deep-review's `.lenses` — the two `latest-*.json` files share a naming pattern but deliberately different schemas.)

`scripts/render-reconciled-report.sh` is a shared reference renderer for both `deep-review` and `review-plan` that encodes these rendering rules and is exercised by `tests/reconciliation/test-renderer.sh`. It is a repo-only reference implementation — deliberately **not** bundled into the installed skill; the running review renders by hand from this Step 5 template.

If the merged review is clean (no Critical or Important findings), say so concisely and proceed.
