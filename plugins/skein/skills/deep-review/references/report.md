<!-- reference: persist command and report format, read before the first checkpoint and before presenting findings -->

### 5. Present Findings

Read `references/reconcile.md` if its envelope and reconciliation counts are no longer visible. Read `references/dispatch.md` if its collector flags are no longer visible.

**Persist the per-lens findings before rendering.** This is the FINAL incremental checkpoint (see [Step 2](dispatch.md#2-spawn-fresh-context-subagents), which invokes this same script after each lens resolves) — immediately before presenting findings, invoke the collector → persist pipe one last time, over the complete final per-lens data, to ensure the persisted state reflects any post-lens-dispatch changes (e.g. reconciliation or auto-fix outcomes feeding back into lens findings, if applicable) before rendering. This is not the Step 3.5 reconciled envelope — deep-review's Review State persists raw per-lens data; see [Review State](../SKILL.md#review-state):

```
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
REPO_ROOT="$(git rev-parse --show-toplevel)"
RUN_ID="<run_id>"   # the run id resolved before dispatch; a --continue reuses the prior one
BASE_COMMIT="<base-commit>"              # resolved in Step 0 (Resolve Identity and Check Scope)
HEAD_COMMIT="<head-commit>"              # resolved in Step 0 (Resolve Identity and Check Scope)
DIFF_HASH="<sha256:…>"                   # resolved in Step 0 (Resolve Identity and Check Scope)
REVIEW_FOCUS_HASH="<sha256:… or empty>"  # resolved in Step 1a (Pre-dispatch Banner)
"${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/collect-lens-results.sh --root "$REPO_ROOT" --skill deep-review --run-id "$RUN_ID" --expected-file "$REPO_ROOT/.deep-review/lenses/$RUN_ID/expected.json" [--attempts "<lens>:<n>" ...] [--running "<lens>:<n>" ...] [--from-attempt "architecture:<N>"] \
  | "${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/persist-deep-review-state.sh --harness claude --run-id "$RUN_ID" --base-commit "$BASE_COMMIT" --head-commit "$HEAD_COMMIT" --diff-hash "$DIFF_HASH" --review-focus-hash "$REVIEW_FOCUS_HASH" --from-collector
```

`persist-deep-review-state.sh`'s positional `<lenses.json>` input is **test-only** (documented as such in the script's own header) and must never be used by the skill — the collector's stdout piped through `--from-collector` is the only supported source for this write.

Branch on the script's exit code:
- **`0` (success)** — proceed to render normally (compact or `--verbose`, per the flag).
- **non-zero exit `1` (best-effort write failure)** — the script printed `Could not persist findings JSON: <reason>` to stderr. Surface that exact warning line in the rendered report (immediately above the `**Full findings JSON**:` footer line below) and render **this run in full-verbose mode** — every severity gets full detail — regardless of whether `--verbose` was passed. This is a best-effort write; a failed persistence write should not also silently degrade the rendered detail.
- **non-zero exit `2` (usage/schema error)** — a contract violation (e.g. a bad invocation, or per-lens input that isn't a valid JSON object), not a write failure; this should not happen in normal operation and points at a bundling or argument-passing bug rather than a disk/permissions problem. The script's diagnostic here is different — do not assume it says `Could not persist findings JSON:`. Handle it the same way as exit `1` (surface the diagnostic, render full-verbose), but treat it as a cue to double-check the invocation itself rather than a transient environment failure.

If `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/persist-deep-review-state.sh` is absent, **abort with a clear error** — never fall back to writing the file by hand or skipping persistence silently.

Return findings in a structured report:

```markdown
## Deep Review: [target]

**Overall**: [one-line summary]

**Reconciliation**: raw=N merged=M unique=U related=R[ dropped=D]

### Critical
- **[Category]**: [Finding]
  - Lenses: [logic, security]
  - Evidence: [what was verified in the codebase]
  - Suggestion: [specific plan or code change]
  - Related findings: **[Other Category]** [Severity] at same file:line — [one-line cross-reference]

### Important
- ...

### Minor
- **[Category]**: [one-line summary] (file:line)

---
**Full findings JSON**: .deep-review/latest-claude.json
**Next steps**: Review the findings, decide which ones to keep, and update the plan or code accordingly.
```

The `Reconciliation:` summary line is always rendered (zeros for empty input). The `dropped=D` term is appended only when the reconciler's `summary.dropped` is greater than zero, surfacing JSON-Lines parse failures into the rendered header so the user notices without reading stderr. The `Lenses:` field is always populated (single-source findings show `Lenses: [<one>]`; merged findings show every source lens, sorted alphabetically and deduped). The `Related findings:` subsection is emitted only when the GENERIC block's same-`(file, line)`-different-category cross-reference rule in `reconcile.md` applies; it cites the other category and its severity tier.

**Default rendering (no `--verbose`): Minor findings are compact.** Critical and Important findings render exactly as shown above — full `Lenses:`/`Evidence:`/`Suggestion:`/optional `Related findings:` sub-bullets. Minor findings instead render as a single line: `- **[Category]**: [one-line summary] (file:line)` — the finding's existing `summary` field rendered unabridged (no hard truncation), with a parenthesized `(file:line)` instead of the Critical/Important convention, and no `Evidence:`/`Suggestion:`/`Lenses:` sub-bullets. When the Minor finding has a "Related findings" cross-reference, append a terse inline suffix instead of the full sub-bullet: `- **[Category]**: [summary] (file:line) — see also [Other Category] at same location`. When the Minor finding has no usable location (either `file` is empty or `line` is absent — a narrower, rendering-only test than the GENERIC block's fully-unanchored merge-signature definition; a partially-anchored finding, e.g. `file` set but `line` missing, still counts as unanchored *here*, even though it is NOT unanchored for merge/relate purposes), omit the location segment and the "see also" suffix entirely: `- **[Category]**: [one-line summary]`. The `[AUTO-FIXABLE]` marker is unaffected by this and still appears on the title line whenever `auto_fix_status` is `would_apply` — compact mode only omits `Evidence:`/`Suggestion:` prose, never the marker. This is a display-only switch: it does not drop any underlying data — every finding still carries all five fields (Severity, Category, Location, Evidence, Suggestion) in the reconciled JSON; only the *rendered* Minor tier omits Evidence/Suggestion prose from display. The compact line is always a single physical line even when the underlying `summary` field contains embedded newlines — embedded newlines are collapsed to spaces when rendering the compact form.

**`--verbose` (passed): every severity renders in full detail.** When `--verbose` is passed, Minor findings render identically to Critical/Important — full `Lenses:`/`Evidence:`/`Suggestion:`/`Related findings:` sub-bullets, i.e. today's unconditional behavior, restored for every severity.

**JSON pointer footer (always present, both compact and verbose modes).** Every rendered report ends with a `**Full findings JSON**: .deep-review/latest-claude.json` line naming the per-harness state file path, immediately **before** the `**Next steps**:` line — a fixed position, not a per-mirror choice — so the user can inspect the full per-lens findings directly (e.g. `jq '.lenses' .deep-review/latest-claude.json`) instead of asking for a re-summary. See the persistence paragraph above for the exit-code branching that determines whether the write succeeded and whether this run renders in forced full-verbose mode.

`scripts/render-reconciled-report.sh` is a shared reference renderer for both `deep-review` and `review-plan` that encodes these rendering rules and is exercised by `tests/reconciliation/test-renderer.sh`. It is a repo-only reference implementation — deliberately **not** bundled into the installed skill (see `scripts/lib/bundle-map.sh`); the running review renders by hand from the Step 5 template, so its absence under `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/` is expected, not a broken install.

If the review is clean, say so concisely and call out any residual risks or skipped lenses.

<!-- BEGIN PROSE RULE BLOCK B -->
Write the summary prose in plain language (ASD-STE100 is the inspiration, not a conformance target): sentences of 20 words or fewer, active voice, one term per concept, no filler.

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK B -->

**Continuation report format (incremental re-review mode only).** When `--continue` ran in incremental re-review mode (HEAD advanced past stored `head_commit`), the report header MUST make the scope explicit and partition findings:

```markdown
## Deep Review: [target] (continuation)

**Range reviewed this run**: `<short_prev_head>..HEAD` (`<N>` new commits, `<M>` files)
**Prior run**: `<run_id>` against `<short_prev_head>` — findings listed below for reference, NOT re-checked

### New findings (from this run)

#### Critical
- ... (same finding format as above)

#### Minor
- ... (same compact-by-default / `--verbose`-restores-full-detail rule as the main Step 5 template)

### Prior findings (from run `<run_id>`) — verify these are addressed
- **[Category]** [Severity]: [Finding] at [file:line]
  - From the prior report; this run did not re-evaluate.

---
**Full findings JSON**: .deep-review/latest-claude.json
**Next steps**: Review the findings, decide which ones to keep, and update the plan or code accordingly.
```

The "New findings" `#### Minor` subsection **MUST** follow the same compact-by-default rule as the main Step 5 template — render each Minor finding as a single `- **[Category]**: [one-line summary] (file:line)` line by default, with `--verbose` restoring full `Lenses:`/`Evidence:`/`Suggestion:` detail. This is a firm requirement, not a "confirm if applicable" item. The "Prior findings" list (already one-line per finding) is unaffected and needs no change. **The JSON pointer footer applies to every rendered report, including this continuation template** — the "every rendered report" rule stated earlier for the main Step 5 template is not restated per-template; this continuation template ends with the same `**Full findings JSON**:`/`**Next steps**:` pair, in the same fixed order, before the `--verbose`/footer/JSON-pointer rules recur below.

Do not silently re-list prior findings as if they were freshly surfaced. The `(continuation)` suffix on the header and the explicit "Range reviewed this run" line are required so the user can distinguish a fresh review from an incremental one at a glance.
