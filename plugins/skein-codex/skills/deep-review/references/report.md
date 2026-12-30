<!-- reference: report format, read before presenting findings -->

## Output

Read `references/reconcile.md` if its envelope and reconciliation counts are no longer visible.

The consolidated report should include:

```markdown
## Deep Review: [target]

**Overall**: [one-line summary]

**Reconciliation**: raw=N merged=M unique=U related=R[ dropped=D]

### Critical
- **[Category]**: [Finding]
  - Lenses: [logic, security]
  - Evidence: [what was found]
  - Suggestion: [what to change]
  - Related findings: **[Other Category]** [Severity] at same file:line

### Important
- ...

### Minor
- **[Category]**: [one-line summary] (file:line)

---
**Full findings JSON**: .deep-review/latest-codex.json
**Next steps**: Review these findings and decide which ones to apply. Update the plan or code with
the accepted changes, then rerun `/deep-review` if the snapshot changed.
```

The `Reconciliation:` summary line is always rendered (zeros for empty input). The `dropped=D` term is appended only when the reconciler's `summary.dropped` is greater than zero, surfacing JSON-Lines parse failures into the rendered header so the user notices without reading stderr. The `Lenses:` field is always populated (single-source findings show `Lenses: [<one>]`; merged findings show every source lens, sorted alphabetically and deduped). The `Related findings:` subsection is emitted only when the GENERIC block's same-`(file, line)`-different-category cross-reference rule in `reconcile.md` applies; it cites the other category and its severity tier.

**Default rendering (no `--verbose`): Minor findings are compact.** Critical and Important findings render exactly as shown above — full `Lenses:`/`Evidence:`/`Suggestion:`/optional `Related findings:` sub-bullets. Minor findings instead render as a single line: `- **[Category]**: [one-line summary] (file:line)` — the finding's existing `summary` field rendered unabridged (no hard truncation), with a parenthesized `(file:line)` instead of the Critical/Important convention, and no `Evidence:`/`Suggestion:`/`Lenses:` sub-bullets. When the Minor finding has a "Related findings" cross-reference, append a terse inline suffix instead of the full sub-bullet: `- **[Category]**: [summary] (file:line) — see also [Other Category] at same location`. When the Minor finding has no usable location (either `file` is empty or `line` is absent — a narrower, rendering-only test than the GENERIC block's fully-unanchored merge-signature definition; a partially-anchored finding, e.g. `file` set but `line` missing, still counts as unanchored *here*, even though it is NOT unanchored for merge/relate purposes), omit the location segment and the "see also" suffix entirely: `- **[Category]**: [one-line summary]`. The `[AUTO-FIXABLE]` marker is unaffected by this and still appears on the title line whenever `auto_fix_status` is `would_apply` — compact mode only omits `Evidence:`/`Suggestion:` prose, never the marker. This is a display-only switch: it does not drop any underlying data — every finding still carries all five fields (Severity, Category, Location, Evidence, Suggestion) in the reconciled JSON; only the *rendered* Minor tier omits Evidence/Suggestion prose from display. The compact line is always a single physical line even when the underlying `summary` field contains embedded newlines — embedded newlines are collapsed to spaces when rendering the compact form.

**`--verbose` (passed): every severity renders in full detail.** When `--verbose` is passed, Minor findings render identically to Critical/Important — full `Lenses:`/`Evidence:`/`Suggestion:`/`Related findings:` sub-bullets, i.e. today's unconditional behavior, restored for every severity.

**JSON pointer footer (always present, both compact and verbose modes).** Every rendered report ends with a `**Full findings JSON**: .deep-review/latest-codex.json` line naming the per-harness state file path, immediately **before** the `**Next steps**:` line — a fixed position, not a per-mirror choice — so the user can inspect the full per-lens findings directly (for example, `jq '.lenses' .deep-review/latest-codex.json`) instead of asking for a re-summary. See the persistence recipe immediately before [Output in the core](../SKILL.md#output) for the exit-code branching that determines whether the write succeeded and whether this run renders in forced full-verbose mode.

`scripts/render-reconciled-report.sh` is a shared reference renderer for both `deep-review` and `review-plan` that encodes these rendering rules and is exercised by `tests/reconciliation/test-renderer.sh`. It is a repo-only reference implementation — deliberately **not** bundled into the installed skill (see `scripts/lib/bundle-map.sh`); the running review renders by hand from the `## Output` template, so its absence under `"$SKILL_DIR"/scripts/` is expected, not a broken install.

If the review is clean, say so concisely and note any residual risks or lenses that were skipped.

<!-- BEGIN PROSE RULE BLOCK B -->
Write the summary prose in plain language (ASD-STE100 is the inspiration, not a conformance target): sentences of 20 words or fewer, active voice, one term per concept, no filler.

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK B -->

Continuation report format, incremental re-review mode only:

When `--continue` ran in incremental mode because `HEAD` advanced past stored `head_commit`, the
report header must make the scope explicit and partition new findings from prior findings:

```markdown
## Deep Review: [target] (continuation)

**Range reviewed this run**: `<short_prev_head>..HEAD` (`<N>` new commits, `<M>` files)
**Prior run**: `<run_id>` against `<short_prev_head>` - findings listed below for reference, NOT re-checked

### New findings (from this run)

#### Critical
- **[Category]**: [Finding]
  - Evidence: [what was found]
  - Suggestion: [what to change]

#### Important
- ...

#### Minor
- ... (same compact-by-default / `--verbose`-restores-full-detail rule as the main `## Output` template)

### Prior findings (from run `<run_id>`) - verify these are addressed
- **[Category] [Severity]**: [Finding] at [file:line]
  - From the prior report; this run did not re-evaluate.

---
**Full findings JSON**: .deep-review/latest-codex.json
**Next steps**: Review these findings and decide which ones to apply. Update the plan or code with
the accepted changes, then rerun `/deep-review` if the snapshot changed.
```

The "New findings" `#### Minor` subsection **MUST** follow the same compact-by-default rule as the main `## Output` template — render each Minor finding as a single `- **[Category]**: [one-line summary] (file:line)` line by default, with `--verbose` restoring full `Lenses:`/`Evidence:`/`Suggestion:` detail. This is a firm requirement, not a "confirm if applicable" item. The "Prior findings" list (already one-line per finding) is unaffected and needs no change. **The JSON pointer footer applies to every rendered report, including this continuation template** — the "every rendered report" rule stated earlier for the main `## Output` template is not restated per-template; this continuation template ends with the same `**Full findings JSON**:`/`**Next steps**:` pair, in the same fixed order, before the `--verbose`/footer/JSON-pointer rules recur below.

Do not silently re-list prior findings as if they were freshly surfaced.
