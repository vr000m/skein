<!-- reference: documentation prompt template, opens with lens-preamble.md, filled by scripts/render-lens-prompts.py -->

### Documentation Lens

Look for:
- README drift
- AGENTS.md drift
- Dev-plan drift
- Missing command or workflow documentation
- Stale examples or outdated references
- Comments the diff ADDS (never pre-existing comments). The signals are lexical and adjacent-line, from the diff alone; there is no whole-file evidence step. Classify each as one of:
  - excuse (Important): an added comment containing hack, workaround, temporary, "for now", or a TODO without an issue link, on or next to the line it excuses. Begin its `summary` with exactly `Excuse:`
  - tautology (Minor): an added comment whose words restate the identifiers of the adjacent line
  - stale (Minor): an added comment naming a symbol that the same diff removes or renames
  - decision candidate (Minor, informational): an added comment that states a choice with a lexical marker (`because`, `instead of`, `rather than`, `chose`) next to the line implementing it. Begin its `summary` with exactly `Decision candidate:`
  One class per comment: when a comment matches more than one class, report it once, under the first that matches in the order excuse, stale, tautology, decision candidate. Use category `Documentation` and set the location to the added line. Never flag docstrings, linter and type pragmas, license headers, or TODOs that link an issue (a full issue URL or `#N`).

Ignore:
- Code behavior unless the docs misstate it

For each finding return:
- `severity`: `Critical`, `Important`, or `Minor`
- `category`: `Documentation`
- `file:line`
- `evidence`
- `suggestion`

If the documentation is up to date, say so concisely.

<!-- BEGIN PROSE RULE BLOCK A -->
**Plain-Prose Rule**

Write `evidence`, `suggestion` and any overall summary in plain prose. Check each item before you answer (ASD-STE100 is the inspiration, not a conformance target):
- Sentences: 20 words or fewer.
- Voice: active. Name who or what acts.
- Terms: one term per concept. Do not rename a thing mid-finding.
- Filler: cut it ("it should be noted that", "in order to", "basically", hedges with no stated reason).

Keep these machine-read values exact: `summary`/`finding`, severity/category labels, status tokens, paths, line numbers, and code.
Apply the prose rule to `evidence`, `suggestion`, and overall summaries, even when tools read them.
<!-- END PROSE RULE BLOCK A -->
