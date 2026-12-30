<!-- reference: acceptance prompt and marker write, read before asking for acceptance -->

### Step 7: Write the Review Marker

Read `references/triage.md` if its write-then-hash ordering rule is no longer visible.

This is the **single** point where the real marker is written. Per the write-then-hash ordering invariant (Step 6.4), any `/dev-plan update` edits from the Step 6.4 loop and any Step 6.5 auto-fixes MUST have completed and been flushed before the marker entrypoint reads and hashes the above-marker bytes. Otherwise the marker hashes stale content and `/conduct` rejects it as drift.

After findings have been presented and discussed, ask the user one question:

> Are findings addressed? (`yes` / `waive` / `no`)

- `yes` — the user incorporated the findings they intend to address.
- `waive` — the user reviewed the findings and chose not to act on them.
- `no` — exit without writing. The user can rerun `/review-plan` later.

On `yes` or `waive`, if Step 6.5 is enabled, read `references/auto-fix.md` and complete it first. Then write the marker.

The review marker is a single HTML-comment line written into the plan file. It acts as a **divider** between the immutable contract above and the editable workspace below (`## Progress`, `## Findings`, etc.):

```html
<!-- reviewed: YYYY-MM-DD @ <hash> -->
```

- `YYYY-MM-DD` is today's date.
- `<hash>` is the 40-character SHA-1 from `git hash-object` of the plan content **above** the marker line, with the value of the first unfenced `**Status**:` and `**Completed**:` header lines removed (the lifecycle mask). Anything on the marker line or below it is excluded from hashing. This means the user (or `/conduct`) can tick `## Progress` checkboxes or append `## Findings` after review without invalidating the marker. The hash preserves the remaining bytes above the marker verbatim, including any blank line immediately above the marker and the original line endings (LF/CRLF). `/conduct` validates with the same byte-faithful slice and mask.

Procedure:

1. Resolve the bundled marker writer at `"$SKILL_DIR"/scripts/write-review-marker.py`. It ships *inside this skill* under `scripts/` so it resolves wherever the skill is installed. If `"$SKILL_DIR"/scripts/write-review-marker.py` is absent, **abort with a clear error** — never fall back to hand-computing the hash.
2. Run:

   ```
   "$SKILL_DIR"/scripts/write-review-marker.py "<reviewed-plan>"
   ```

   This entrypoint performs the byte-faithful slice + write in one shot: it finds the last unfenced, column-zero real marker or template placeholder divider, computes `git hash-object --stdin` from the bytes above that divider with the lifecycle mask applied, writes the dated marker, and keeps workspace content below the marker outside the hashed contract. Edge blank lines bounding the below-marker region may be normalized; that is harmless because below-marker content is never hashed. The entrypoint warns on stderr (exit 0, marker still written) when the plan has no `**Completed**:` line above the marker, because adding one later would stale the marker.
3. Capture the entrypoint's stdout (the 40-hex SHA-1) as the marker hash.

Do not hand-roll the split. A `splitlines` / `b'\n'.join` implementation silently drops the newline immediately above the marker, producing a hash `/conduct` rejects as false drift.

If the plan has no real marker line and no template placeholder divider, `write-review-marker.py` ABORTS with a clear error. The marker is NOT appended at EOF: burying it below the workspace would fold the workspace into the hashed contract. The dev-plan template always emits the placeholder, so the first-review flow is unaffected.

The marker is idempotent: replacing an existing marker on otherwise unchanged content produces the same hash. Workspace content below the marker is never rehashed, so workspace edits during a `/conduct` run do not require re-review.

**Interaction with auto-fix.** When Step 6.5 applied one or more prose edits, manifest entries carry `status: applied` plus a separate `marker_pending: true` flag, and the plan's previous review marker is intentionally unchanged. Step 7 is the single point where the real marker is written: it hashes the post-edit contract section so the marker reflects the current plan content. Lens-emitted `marker_refresh` blocks are NEVER honoured pre-acceptance — they record `marker_pending` in the manifest and only Step 7's bundled hash-and-write path publishes a real marker. If the plan has no marker line but does have the template placeholder, Step 7 writes a new marker at the template position (after the final immutable-contract heading). If the marker hash computation fails because the plan is not valid UTF-8, the applier exits `marker_failed` during Step 6.5 and rolls back the batch before Step 7 runs.
