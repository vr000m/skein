<!-- reference: checks and state load before the first phase -->

### 1. Plan path resolution

- If an argument is provided, use it.
- Else scan `docs/dev_plans/` for the most recently modified `.md` and use that.
- If no plan is found, tell the user and exit.

### 2. Review marker check

The plan MUST contain a marker line written by `/review-plan` after user acceptance:

```
<!-- reviewed: YYYY-MM-DD @ <sha1> -->
```

The marker acts as a **contract / workspace divider**. Everything above the marker is the immutable contract (objective, requirements, phase blocks, technical specs). Everything below is workspace — `## Progress` (per-phase completion), `## Findings` (durable notes), and similar. The hash covers the contract only, so editing the workspace during a run does NOT invalidate the marker.

- Match against regex `^<!-- reviewed: \d{4}-\d{2}-\d{2} @ [0-9a-f]{40} -->\s*$`. The last unfenced, column-zero match wins; marker-shaped text inside fenced code blocks or indented prose is ignored.
- The template-placeholder line `<!-- reviewed: YYYY-MM-DD @ <hash> -->` does **not** count as a real marker — a plan that still carries the placeholder is treated as unmarked and rejected. (`/review-plan` consumes the placeholder as the divider on first review and replaces it with the dated marker.)
- Recompute the plan's content hash with the bundled `marker.py` (`compute_plan_hash`). Take the bytes above the marker line, remove the value of the first unfenced `**Status**:` line and the first unfenced `**Completed**:` line in the header block (the lifecycle mask), and pipe the result to `git hash-object --stdin`. The marker is valid when its SHA equals this masked hash or the unmasked hash of the same bytes: an old-signed plan stays valid until it is re-signed, and a lifecycle edit on a plan signed under the masked rule does not stale it. The strip is **byte-faithful** — the hash preserves every remaining byte above the marker, including blank lines and original line endings. Do **not** trim trailing blanks or normalize line endings before hashing: a plan with a blank line before its marker (the common markdown style) would then hash differently from what `/review-plan` wrote and report a false staleness.
- If marker absent → hard-stop with: `Run: /review-plan <plan-path>` and exit.
- The marker, the hash, the phases and the App Check field all describe one read of the plan. If the file no longer holds that text after the marker refresh or the health check, stop with `plan changed during preflight`. Nothing reads the header again after preflight.
- If hash mismatches (stale marker):
  - **Initial run** (no `--resume`): hard-stop with the same message. A stale marker before the first phase means the plan drifted between `/review-plan` and `/conduct`; re-review.
  - **`--resume`**: rewrite the marker in place with today's date and the new hash, log `conduct: review marker auto-refreshed on resume (was <iso> @ <old12>, now @ <new12>)` to stderr, and proceed. By construction workspace edits below the marker do not affect the hash, so a stale marker on resume always means a phase legitimately amended the contract section above the marker — refreshing preserves the divider invariant without forcing a re-review mid-run. State's `plan_content_hash` is resynced to the new value on the same load. One edit is refused: when the saved run has an `app_check` record and the edited header no longer says `required`, conduct does not refresh the marker and hard-stops with the same message as an initial run, also with `--skip-ci-parity`. Only a reviewed edit turns the check off. A stored `plan_content_hash` that equals the masked or the unmasked hash of the current plan counts as matching.

If `--resume` preflight logs a refresh, include this in any handback from that invocation, including phase, blocked and final handbacks. “The plan changed after its review and was re-signed without one.” This also covers each later `--resume` that you run in the same session to finish that run, such as the one that reads the CI result.

### 3. Pre-commit health check

Run the repo's pre-commit / lint in non-fix mode on the current tree, in this order: `pre-commit run --all-files`, then `make lint`, then `npm run lint`, then `ruff check .`. If none exist, skip. If the check fails → hard-stop with: `Tree has pre-existing lint/hook failures; fix them before running this skill`. If the `make lint` probe times out, lint detection stops before trying `npm run lint` or `ruff check .`, the lint check is skipped, and `  Warning: make probe timed out after Ns` is printed to stderr.

This prevents subagent fix-loops from chasing issues they didn't introduce.

**Custom `--lint-check` overrides MUST NOT invoke `just check-sync` or `just check-prompt-parity`.** Those checks compare repo state against the global authority and are expected to drift mid-implementation (one runtime lands its side before the other); invoking them at preflight would block legitimate phase-boundary commits.

### 4. State file load

Read `references/state-file.md` if the state schema, migration or lock and persistence rules are no longer visible.

`<repo-root>/.conduct/state-<plan-id>.json`, where repo-root comes from `git rev-parse --show-toplevel` and `plan-id` is the plan basename plus a short SHA-1 digest of its repo-relative path (e.g., `state-foo-3a1f9b8c4d2e.json`). The digest disambiguates plans that share a basename across different directories. A pre-digest state file (`state-<basename>.json`) is automatically migrated to the digest-suffixed name on the next load when its recorded `plan_path` matches the active plan. The migrated copy is saved like any state, so it carries `schema_version` 3 (or the newer integer version it already holds), and it is bound to this plan: an absent, null or empty `plan_path` is set to the active plan path so `--resume` accepts it. A legacy file is skipped only when it parses as a JSON object proven to belong elsewhere: its `state_author` is `codex`, the other known runtime, or its `plan_path` resolves to another plan or names a path that does not exist. An absent, null or empty `plan_path` or `state_author` carries no owner. Any other legacy entry is either migrated or returns `blocked` with `legacy conduct state cannot be migrated` rather than starting over: it blocks when it is unreadable, a symlink or non-regular file, not a JSON object, has a non-string `plan_path` or `state_author`, an unknown `state_author` or a `plan_path` whose strict resolution fails for any reason other than a missing component (for example one holding a NUL, an over-long name or a symlink loop), is over the 1 MiB read cap, or cannot be saved as strict JSON within the cap. Move it aside to start fresh. Renaming a plan changes both the stem and the digest, so a rename must re-bind the state file: move it to the new plan path's name and update its `plan_path` field before resuming.

- If the stored status is `awaiting_ci_parity`, follow the CI Parity Gate in `SKILL.md` before applying the existing-state handback below. `--skip-ci-parity` without `--resume` can finish the outstanding gate when every phase is done.
- If present and `--resume`: load and continue only after `state.plan_path` matches the current plan and the stored `completed_phases[*].label/title` still match, in order, the parsed phases, with only phases `## Progress` marks complete between or before them. This prefix check runs before any refreshed marker resyncs `state.plan_content_hash`, so a reviewed structural edit cannot silently skip or repeat completed work. It runs on every invocation, before any branch on the stored status, and `--skip-ci-parity` does not bypass it: a run ends `complete` (a consumed passing result, a skipped gate or a gate never requested) only when the prefix fits and every phase is recorded or ticked. A mismatch returns `blocked`; it saves state as `blocked` unless the status is `awaiting_ci_parity` or `ci_failed`, which it leaves unsaved so a restored prefix resumes that gate. Headings that share a label and a title without their trailing parenthetical (`Verify (API)`, `Verify (CLI)`) are told apart by the entry's `index`: an entry binds the same-named phase at its `index` when it can reach that phase past only Progress-complete phases, else the first it reaches. Refresh `state.resume_base_sha = git rev-parse HEAD` so the rogue-commit check (Step 8) treats any user commits made during handback as the new phase baseline rather than as subagent commits.
- If present without `--resume`: warn, print state summary, suggest `--resume` or `--abort-run` using Suggested Conduct Commands in `SKILL.md`, then exit without entering the phase loop.
- If absent: initialise with `base_sha = git rev-parse HEAD`, `phase_index = 0`, `iteration_count = 0`, `status = "running"`.

Acquire an advisory lock on `.conduct/state-<plan-id>.json.lock` before any write (see `lock.py` shipped with this skill). Take it before check 2, because that check reads the saved state and can rewrite the marker. `conduct()` and `run_preflight()` take the lock themselves: do not hold it when you call them. `run_preflight()` returns `preflight_fail` when another process holds it.

### 5. Phase parsing

Parse phases from the `## Implementation Checklist` section with regex:

```
^###\s+Phase\s+(\S+?)\s*[:—–]\s*(\S.*?)\s*(\([^)]*\))?\s*$
```

Captures the phase label (e.g. `3` or `3a`) and title; strips trailing parenthesised annotations. The title must start with a non-space character, so a heading whose title is only spaces or NBSP is not a phase (it still ends the phase above it, so its body never joins that phase), and a Progress entry with such a title ticks nothing. The label/title separator may be a colon (`:`), em-dash (`—`), or en-dash (`–`) — LLM-authored plans often default to em-dash, so the parser tolerates all three rather than forcing a manual rewrite. Record each phase's 0-based document position (used as `phase_position` in reports) and verbatim label (used as `phase_label`).

Phase completion is sourced from the `## Progress` section below the marker. Each entry has the form `- [ ] Phase <label>: <title>` (or `- [x] ...` when done). The conductor reads this section to skip phases that have already finished. An entry ticks the phase with its label; when two phase headings share a label, the entry also needs the heading's title: the full title, trailing parenthetical included, or else the title without its parenthetical when exactly one heading with that label has it. A title that is only a parenthetical keeps it. One tick never completes a different phase. A phase is done when it is recorded in `completed_phases` or ticked here; the next phase is the first one in plan order that is neither. Old-format plans without a Progress section fall back to in-body checkbox state for backward compatibility.
