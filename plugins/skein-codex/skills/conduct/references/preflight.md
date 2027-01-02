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
- Recompute the plan's content hash with the bundled `marker.py` (`compute_plan_hash`). Take the bytes above the marker line, remove the value of the first unfenced `**Status**:` line and the first unfenced `**Completed**:` line in the header block (the lifecycle mask), and pipe the result to `git hash-object --stdin`. The marker is valid when its SHA equals this masked hash or the unmasked hash of the same bytes: an old-signed plan stays valid until it is re-signed, and a lifecycle edit on a plan signed under the masked rule does not stale it. The strip is **byte-faithful**: the hash preserves every remaining byte above the marker, including blank lines and original line endings. Do **not** trim trailing blanks or normalize line endings before hashing: a plan with a blank line before its marker (the common markdown style) would then hash differently from what `/review-plan` wrote and report a false staleness.
- If marker absent → hard-stop with: `Run: /review-plan <plan-path>` and exit.
- Under the state lock, validate the marker and derive the hash, phases and App Check field from one snapshot. Stop with `plan changed during preflight` if those bytes change during validation or the health check. To resume a paused run, first check that the saved state belongs to this plan. Restore the stash and save `paused_stash_rev = ""` immediately after dropping it. Keep the saved status `paused` until preflight passes. Then run the normal preflight, including the health check, on the restored tree. If preflight rejects an unsigned edit, review the restored plan and resume.
- If hash mismatches (stale marker):
  - **Initial run** (no `--resume`): hard-stop with the same message. A stale marker before the first phase means the plan drifted between `/review-plan` and `/conduct`; re-review.
  - **`--resume`**, including with `--skip-ci-parity`: rewrite the stale marker and log `conduct: review marker auto-refreshed on resume (was <iso> @ <old12>, now @ <new12>)` to stderr. A saved `app_check` record requires a fresh review if the edited header no longer says `required`. State's `plan_content_hash` is resynced to the new value on the same load. A stored `plan_content_hash` that equals the masked or the unmasked hash of the current plan counts as matching.

If `--resume` preflight logs a refresh, include this in any handback from that invocation, including phase, blocked and final handbacks. “The plan changed after its review and was re-signed without one.” This also covers each later `--resume` that you run in the same session to finish that run, such as the one that reads the CI result.

### 3. Optional pre-commit health check

Preflight does **not** automatically execute repo-defined lint entrypoints. If the caller explicitly supplies a lint/preflight check, run it and hard-stop on failure with: `Tree has pre-existing lint/hook failures; fix them before running this skill`. If the `make lint` probe times out, stop lint detection before trying `npm run lint` or `ruff check .`, skip the lint check, and print `  Warning: make probe timed out after Ns` to stderr.

### 4. State file load

Read `references/state-file.md` if the state schema, migration or lock and persistence rules are no longer visible.

`<repo-root>/.conduct/state-codex-<plan-stem>-<digest>.json`, where repo-root comes from `git rev-parse --show-toplevel` and `digest` is `sha1(repo-relative plan path)[:12]`. The matching lock is `<state-file>.lock`.

Older shared names (`state-<plan-stem>-<digest>.json` and `state-<plan-stem>.json`) are bootstrap-only/read-only. Codex may copy static plan metadata from them when creating its own runtime-specific state, but it must not write them and must not treat their completed phases as Codex-completed mirror work.

- If the stored status is `awaiting_ci_parity`, follow the CI Parity Gate in `SKILL.md` before applying the existing-state handback below. `--skip-ci-parity` without `--resume` can finish the outstanding gate when every phase is done.
- If present and `--resume`: load only when `state.plan_path` still matches the current reviewed plan. Migrate and validate the stored state shape first. Check the plan path and restore any paused stash before running the review-marker preflight. Parse the phase list and verify that the stored `completed_phases[*].label/title` still match, in order, the parsed phases, with only phases `## Progress` marks complete between or before them. Only after this check may a refreshed marker resync `state.plan_content_hash`. The completed-phase prefix check runs on every invocation. `--skip-ci-parity` does not bypass it: a run ends `complete` (a consumed passing result, a skipped gate or a gate never requested) only when the prefix fits and every phase is recorded or ticked. A mismatch returns `blocked`; it saves state as `blocked` unless the status is `awaiting_ci_parity` or `ci_failed`, which it leaves unsaved so a restored prefix resumes that gate. Headings that share a label and a title without their trailing parenthetical (`Verify (API)`, `Verify (CLI)`) are told apart by the entry's `index`: an entry binds the same-named phase at its `index` when it can reach that phase past only Progress-complete phases, else the first it reaches. On match, continue from `phase_index` and refresh `state.resume_base_sha = git rev-parse HEAD` so the rogue-commit check (Step 8) treats any user commits made during handback as the new phase baseline rather than as subagent commits.
- If present and the stored plan path/hash do not match the current reviewed plan after resume preflight resync: hard-stop and tell the user to `--abort-run` before starting over.
- If present without `--resume`: warn, print state summary, suggest `--resume` or `--abort-run` using Suggested Conduct Commands in `SKILL.md`, then exit without entering the phase loop.
- If absent: initialise with `plan_content_hash = compute_plan_hash(plan)`, `base_sha = git rev-parse HEAD`, `phase_index = 0`, `current_phase_title = ""`, `last_summary = ""`, `iteration_count = 0`, `stall_signatures = []`, `stall_count = 0`, `autonomous = false`, `plan_id = sha1(abs(plan_path))[:12]`, `state_author = "codex"`, `schema_version = 3`, `status = "running"`.

Acquire an advisory lock on the runtime-specific state lock before any write (see `lock.py` shipped with this skill). `run_preflight` takes this lock itself. If the lock is held, it returns `preflight_fail` with the lock error as its diagnostic. Save through `_persist_state` to stamp the version and timestamp on every write.

### 5. Phase parsing

Parse phases from the `## Implementation Checklist` section with regex:

```
^###\s+Phase\s+(\S+?)\s*[:—–]\s*(\S.*?)\s*(\([^)]*\))?\s*$
```

Captures the phase label (e.g. `3` or `3a`) and title; strips trailing parenthesised annotations. The title must start with a non-space character, so a heading whose title is only spaces or NBSP is not a phase (it still ends the phase above it, so its body never joins that phase), and a Progress entry with such a title ticks nothing. The label/title separator may be a colon (`:`), em-dash (`—`), or en-dash (`–`) — LLM-authored plans often default to em-dash, so the parser tolerates all three rather than forcing a manual rewrite. Record each phase's 0-based document position (used as `phase_position` in reports) and verbatim label (used as `phase_label`).

Phase completion is sourced from the `## Progress` section below the marker. Each entry has the form `- [ ] Phase <label>: <title>` (or `- [x] ...` when done). The conductor reads this section to skip phases that have already finished. An entry ticks the phase with its label; when two phase headings share a label, the entry also needs the heading's title: the full title, trailing parenthetical included, or else the title without its parenthetical when exactly one heading with that label has it. A title that is only a parenthetical keeps it. One tick never completes a different phase. A phase is done when it is recorded in `completed_phases` or ticked here; the next phase is the first one in plan order that is neither. Old-format plans without a Progress section fall back to in-body checkbox state for backward compatibility.

At entry, if `--no-tests` is unset and any unfinished phase lacks a `**Test command:**` slot, read Step 2b in `references/phase-loop.md` before using its resolution without a phase slot. If it yields no command, print an advisory listing those phases. Include the advisory in the no-command handback so a later phase with no test command is visible before an autonomous run spawns any workers.
