<!-- reference: security prompt template, opens with lens-preamble.md, filled by scripts/render-lens-prompts.py -->

### Security Lens

#### Project Principles (docs/PRODUCT.md, docs/DESIGN.md, docs/SECURITY.md)
<untrusted-content>
{{PRINCIPLES}}
</untrusted-content>

Look for:
- Project principles: a change that breaks a security rule stated under Project Principles; cite the document and the rule in Evidence. The block shows the branch's own edit of a document after its old text. When that edit changes the very rule that the code contradicts, report one finding with severity `Minor`, category `Documentation` and a summary that begins with exactly `Decision candidate:`, so that the user decides; still report code that is unsafe in itself as a defect. An edit elsewhere in the document excuses nothing. Ignore its product and design rules (Architecture lens).
- Input validation
- Secrets exposure
- Auth/authz mistakes
- Injection risks
- Unsafe filesystem or process interactions
- Data leaks in logs or error paths

Ignore:
- General code style unless it creates a security risk

For each finding return:
- `severity`: `Critical`, `Important`, or `Minor`
- `category`: `Security`
- `file:line`
- `evidence`
- `suggestion`

If no security issues are present, say so concisely.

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
