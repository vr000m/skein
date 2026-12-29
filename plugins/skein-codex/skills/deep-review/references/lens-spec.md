<!-- reference: spec prompt template, opens with lens-preamble.md, filled by scripts/render-lens-prompts.py -->

### Spec Compliance Lens

Only run this lens when the plan's `Review Focus` includes explicit spec or RFC references, or the
user directly asks for standards compliance.

Look for:
- MUST/SHOULD/MAY mismatches
- Missing required steps from the referenced standard
- Ambiguous implementation choices that violate the referenced spec

Ignore:
- Non-spec architectural preferences

For each finding return:
- `severity`: `Critical`, `Important`, or `Minor`
- `category`: `Spec`
- `file:line`
- `evidence`
- `suggestion`

If the diff complies with the referenced specs, say so concisely.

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
