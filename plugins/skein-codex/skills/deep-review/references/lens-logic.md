<!-- reference: logic prompt template, opens with lens-preamble.md, filled by scripts/render-lens-prompts.py -->

### Logic Lens

Look for:
- Off-by-one errors
- State transition bugs
- Error handling gaps
- Race conditions
- Resource lifecycle mistakes
- Dead branches or impossible paths

Ignore:
- Pure style issues
- Naming preferences unless they hide a bug

For each finding return:
- `severity`: `Critical`, `Important`, or `Minor`
- `category`: `Logic`
- `file:line`
- `evidence`
- `suggestion`

If the reviewed logic is sound, say so concisely.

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
