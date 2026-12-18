# Task: review-plan — dispatch judgment lenses at opus, drop the fable tier

**Status**: In Progress
**Component**: review-plan
**Plan format**: 2
**Assigned to**: Claude (Claude mirror only; the Codex mirror needs no change)
**Priority**: Low
**Branch**: chore/drop-fable-tier
**Created**: 2026-12-18
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: none

## Objective

`skein:review-plan` on Claude dispatches its four judgment lenses and the Contradiction Pass at `model: opus`, effort `high`. The `fable` tier, its usage-limit retry and the report's `**Fallback**:` line are removed.

## Context

Only `review-plan` used `fable`, with an automatic single-lens retry at `opus` when a dispatch hit a usage-limit error. That bought one exception to the two-tier policy and a fallback path (error-text matching, a tracked list, a report line) for a model that other skills never used. The Codex mirror names no model (harness-selected, `reasoning_effort` only), so it never carried the tier.

The commit `d93dd6e7` landed the edits before this plan existed. This plan and `docs/decisions/20261218-pinned-opus-for-judgment-lenses.md` record the decision so `review-plan` can check it.

## Requirements

### Decisions

1. **Pin the tier in the skill, not at the invoker.** Judgment lenses stay pinned at `opus`/`high`, implementation at `sonnet`, lookups at `haiku`. The invoking model does not choose a model per run: a run-time choice cannot be tested by `tests/parity/test-spawn-tiers.sh`, gives the same plan different review depth between runs, and tends to under-spec exactly the judgment calls where a weak model misses findings. Global CLAUDE.md already says skill-engineered tiers win.
2. **No retry path.** A usage-limit error on a lens is an errored lens, handled by the existing errored-or-timed-out lens rule. There is no model switch mid-run.
3. **Claude only.** The Codex mirror is unchanged. It names no model, so it already lets the harness choose between the Codex models.
4. **Deferred.** A user-supplied `--model` / `--effort` override on the skills, and invoker-chosen effort within a tier, are not part of this change.

### Constraints

- Claude mirror and harness-neutral files only; no Codex or Pi edits.
- Never push, never touch `main`.

## Review Focus

- No remaining `fable` or `**Fallback**:` reference in `plugins/skein/skills/review-plan/SKILL.md` or `docs/contributor-reference.md`, and no dangling "per the Step 2 Fable fallback bullet" cross-reference.
- `tests/parity/test-spawn-tiers.sh` counts (11 `opus/high:` why-comments, 4 judgment-lens headers at `model: opus`) match the skills.
- The errored-lens handling still covers a usage-limit error now that nothing special-cases it.

## Implementation Checklist

### Phase 1: Replace the fable tier with opus (done in `d93dd6e7`)

**Impl files:** `plugins/skein/skills/review-plan/SKILL.md, docs/contributor-reference.md, CHANGELOG.md`
**Test files:** `tests/parity/test-spawn-tiers.sh`
**Test command:** `bash tests/parity/test-spawn-tiers.sh`
**Validation cmd:** `just ci`
**Goal:** `review-plan` carries no fable tier or fallback line, and the spawn-tier census passes with the new counts.

- [x] Table, Cost section, lens and Contradiction Pass headers and why-comments moved to `opus`/`high`.
- [x] Fable fallback bullet and the `**Fallback**:` report line removed, with their cross-references.
- [x] Tier census and contributor reference updated; CHANGELOG entry added.

### Phase 2: Record and index

**Impl files:** `docs/decisions/20261218-pinned-opus-for-judgment-lenses.md, docs/dev_plans/README.md`
**Test files:** `scripts/check-decisions.sh`
**Test command:** `bash scripts/check-decisions.sh`
**Validation cmd:** `just ci`
**Goal:** The decision record validates and the plan has its index row.

- [x] Decision record and index row written.
- [ ] `just ci` green before any push.

## Technical Specifications

### Files to Modify

- `plugins/skein/skills/review-plan/SKILL.md`
- `docs/contributor-reference.md`
- `tests/parity/test-spawn-tiers.sh`
- `CHANGELOG.md`
- `docs/dev_plans/README.md`

### New Files to Create

- `docs/decisions/20261218-pinned-opus-for-judgment-lenses.md`

### Architecture Decisions

- Judgment work runs on one pinned strong model (`opus`, high effort) with no per-lens model fallback; the invoker does not pick the model per run.

## Testing Notes

### Test Approach

`tests/parity/test-spawn-tiers.sh` pins the tiers: 5 `opus/high:` why-comments in `review-plan` (11 across all skills), 4 judgment-lens headers at `model: opus`, the Contradiction Pass header, and the absence of any `fable` text in the skill.

### Edge Cases Tested

- A header left at the old `fable` tier, or a stray `fable` word, fails the census.

## Acceptance Criteria

- `rg -i fable plugins docs/contributor-reference.md` finds nothing.
- `bash tests/parity/test-spawn-tiers.sh` passes (213 of 213 at `d93dd6e7`).
- `just ci` passes before any push.

<!-- reviewed: YYYY-MM-DD @ <hash> -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- 2026-12-18: Phase 1 committed as `d93dd6e7`; spawn-tier census 213/213.

## Findings

## Promoted Decisions

- `docs/decisions/20261218-pinned-opus-for-judgment-lenses.md`: Judgment lenses are pinned at opus, not chosen by the invoker

## Issues & Solutions

## Final Results

### Summary

### Outcomes

### Learnings

### Follow-up Work

- Optional `--model` / `--effort` user override on skills that spawn subagents.
