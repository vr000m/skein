<!-- reference: acceptance prompt and marker write, read before asking for acceptance -->

### Step 7: Write the Review Marker

Read `references/triage.md` if its write-then-hash ordering rule is no longer visible.

This is the **single** point where the real marker is written. Per the write-then-hash ordering invariant (Step 6.4), any `/dev-plan update` edits from the Step 6.4 loop and any Step 6.5 auto-fixes MUST have completed and been flushed to disk before `write-review-marker.py` reads and hashes the above-marker bytes — otherwise the marker would hash stale content and `/conduct` would reject it as drift.

After findings have been presented and discussed, ask the user one question:

> Are findings addressed? (`yes` / `waive` / `no`)

- **`yes`** — user has incorporated all findings they plan to address.
- **`waive`** — user has read the findings and chosen not to act on them.
- **`no`** — exit without writing. User will re-run `/review-plan` later.

On `yes` or `waive`, if Step 6.5 is enabled, Read `references/auto-fix.md` and complete it first. Then write the marker.

The **review marker** is a single HTML-comment line written into the plan file. It acts as a **divider** between the immutable contract above and the editable workspace below (`## Progress`, `## Findings`, etc.):

```
<!-- reviewed: YYYY-MM-DD @ <hash> -->
```

- `YYYY-MM-DD` — today's date.
- `<hash>` — 40-character SHA-1 from `git hash-object` of the plan content **above** the marker line, with the value of the first unfenced `**Status**:` and `**Completed**:` header lines removed (the lifecycle mask). Anything on the marker line or below it is excluded from hashing. This means the user (or `/conduct`) can tick `## Progress` checkboxes or append `## Findings` after review without invalidating the marker. The hash preserves every remaining byte, including any blank line immediately above the marker and the original line endings. `/conduct` uses the same slice and lifecycle mask.

Procedure:

The marker is written by the bundled deterministic entrypoint — **never** by hand-computing the hash in prose-following Python. Hand-rolling the split (`splitlines`/`b'\n'.join`) silently drops the newline immediately above the marker, producing a hash `/conduct` will reject as false drift. The entrypoint performs the byte-faithful slice and the write in one shot:

```
[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-plan/scripts/write-review-marker.py "<reviewed-plan>"
```

Capture its stdout — the 40-character SHA-1 it recorded. The entrypoint locates the marker divider (the last unfenced, column-zero real marker or template placeholder), applies the lifecycle mask to the bytes above it, and writes today's date and the resulting hash into the marker. It preserves the existing contract bytes and line endings. `/conduct` validates with the same slice and mask. The entrypoint warns on stderr (exit 0, marker still written) when the plan has no `**Completed**:` line above the marker, because adding one later would stale the marker.

If `${CLAUDE_PLUGIN_ROOT}/skills/review-plan/scripts/write-review-marker.py` is absent, **abort with a clear error** — NEVER fall back to hand-computing the hash or running an unbundled script. The byte-faithfulness guarantee holds only when the bundled entrypoint runs (this mirrors the auto-fix applier's abort-if-absent contract in `references/auto-fix.md`).

After the write, validate that no placeholder string remains anywhere in the file. If one does, the divider was missed and the workspace is now inside the contract — abort and surface the error.

The marker is idempotent: replacing an existing marker on otherwise unchanged content produces the same hash. Workspace content below the marker is never rehashed, so workspace edits during a `/conduct` run do not require re-review. The entrypoint preserves the workspace below the marker, though edge blank lines bounding it may be normalized — harmless, since the below-marker region is never hashed.

**Interaction with auto-fix.** When Step 6.5 applied one or more prose edits, manifest entries carry `status: applied` plus a separate `marker_pending: true` flag, and the plan's previous review marker is intentionally unchanged. Step 7 is the single point where the real marker is written: it hashes the post-edit contract section so the marker reflects the current plan content. Lens-emitted `marker_refresh` blocks are NEVER honoured pre-acceptance — they record `marker_pending` in the manifest and only Step 7's entrypoint-write path publishes a real marker. If the plan has no marker line **and** no template placeholder divider, `write-review-marker.py` **aborts with a clear error** — the marker is NOT appended at EOF, because burying it below the workspace would fold the workspace into the hashed contract. (The `dev-plan` template always emits the placeholder divider, so normal first-review flow is unaffected: the placeholder is treated as the divider and replaced in place.) If the marker hash computation fails because the plan is not valid UTF-8, the applier exits `marker_failed` during Step 6.5 and rolls back the batch before Step 7 runs.
