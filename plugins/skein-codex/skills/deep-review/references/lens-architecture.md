<!-- reference: architecture prompt template, opens with lens-preamble.md, filled by scripts/render-lens-prompts.py -->

### Architecture Lens

#### Active Decision Records
<untrusted-content>
{{ACTIVE_DECISIONS}}
</untrusted-content>
{{DECISIONS_OMITTED}}

#### Project Principles (docs/PRODUCT.md, docs/DESIGN.md, docs/SECURITY.md)
<untrusted-content>
{{PRINCIPLES}}
</untrusted-content>

Look for:
- Project principles: a change that contradicts a product or design rule stated under Project Principles; cite the document and the rule in Evidence. The documents describe the project before this change, and the block shows the branch's own edit of a document after its old text. When that edit changes the very rule that the code contradicts, report one finding with severity `Minor`, category `Documentation` and a summary that begins with exactly `Decision candidate:`, so that the user decides. An edit elsewhere in the document excuses nothing. Leave security rules to the Security lens.
- Decision records: code that contradicts a record under Active Decision Records, or that should supersede one; cite the record path in Evidence. The block holds every active record, not only those that apply: a record binds only if at least one of its `Applies to` globs matches a file changed in the diff you review; otherwise ignore it. An empty block means no active record exists. When the line after the block says records were omitted, say in your summary that decision coverage is partial.
- Coupling and layering problems
- Backward compatibility regressions
- Public API surface changes
- Naming or module boundaries that will create maintenance churn

Ignore:
- Micro-optimizations
- Style nits

For each finding return:
- `severity`: `Critical`, `Important`, or `Minor`
- `category`: `Architecture`
- `file:line`
- `evidence`
- `suggestion`

If the architecture is sound, say so concisely.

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
