# Task: Dev-plan Status without marker churn, a plan format version, and retrospective improvements

**Status**: Not Started
**Component**: planning-skills
**Assigned to**: Claude
**Priority**: Medium
**Branch**: feature/devplan-status-and-format-version
**Created**: 2026-12-04
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: full

## Objective

Let a dev plan's `**Status**` and `**Completed**` values change after sign-off without staling the `/review-plan` marker, give plans a format version so the template and readers can evolve without guessing, and fold in the other dev-plan improvements that a retrospective over the existing plans supports.

## Context

Drafted overnight on 2026-12-04 for review after the 0.14.0 release. `/skein:grill` resolved the three open decisions the same day. `/review-plan` (run `20261204T084553`) then found 47 issues, and a second grill resolved nine more decisions. All of them are recorded under Technical Specifications. The Phase 0 retrospective (a read of the existing plans for recurring friction) was run before sign-off, not as a conduct phase, so its output lands in Phases 2 and 3.

The trigger: after PR #72 merged, six shipped plans still said `In Review` or `In Progress` and `ci-restructure` said `Not Started`. Fixing them meant editing line 3 of each plan, which is above the review marker, so each marker went stale. On 2026-12-04 the maintainer waived the marker for finished plans and the statuses were updated by hand (commit 65badd0f on PR #75).

Facts checked in the repo on 2026-12-04:

- The marker hash is `git hash-object` of the exact bytes above the marker line, with no normalisation. `strip_marker_for_hashing` in `scripts/marker.py` is one of several hashing paths: `write_marker` hashes through `_split_around_marker` and `_hash_stripped`, `compute_plan_hash` and `marker_is_stale` compare against it, and `signed_prefix_sha256` (`scripts/marker.py:286-300`) hashes raw bytes from line 1 through the marker. `**Status**` is in the header, so any status edit changes the hash.
- `marker.py` is bundled in 8 copies across the Claude, Codex and Pi mirrors. `tests/parity/test-marker-parity.sh` lists 7 of them; `plugins/skein-pi/skills/review-plan/scripts/marker.py` is not guarded. Pi conduct bundles no copy and verifies the contract hash in prose (`plugins/skein-pi/skills/conduct/SKILL.md:16-18`).
- Callers differ. Conduct preflight calls `marker_is_stale` (`plugins/skein/skills/conduct/conductor.py:482`), never `classify_marker`. update-docs calls `classify_marker` (`SKILL.md:325`) and compares `signed_prefix_sha256` in its Step 7. `lib/write-design-deltas.sh:433` calls `compute_plan_hash`. plan-view reads Status through `generate.py`; `parser.md` is the catalogue it uses.
- 51 committed plans are in `docs/dev_plans/` (52 on disk with this draft). 37 contain a `<!-- reviewed:` line; 32 of those match the strict `MARKER_RE` shape. 23 carry a bold-line `**Review Gates**` (24 in any form). 25 carry `**Completed**`. All have `**Component**`.
- Status is written two ways: a bold line (44 plans) or a table row `| **Status** | ... |` (7 plans). The leading word is `Complete` in 28 plans, `Shipped` in 18, and `Done`, `Completed`, `Paused` or free text in the rest. Some values run past 300 characters and carry scope notes. The `dev-plan` template lists `Not Started | In Progress | Blocked | Complete`, so `Shipped` is in use but not in the template.
- These shapes and counts come from this repo's plans only. Consumer repos are unknown: plan-view's `parser.md` documents `**Status:**` and koda-style tables, so its lexicon stays permissive.
- Some plans marked `Complete` or `Shipped` still have unchecked `- [ ]` boxes (for example `20260615-bug-review-plan-marker-hash.md` 13, `20260704-chore-model-effort-explicit-spawns.md` 12, `20260710-feature-review-gauntlet-resume.md` 18). Whether they are real leftovers or an old checklist convention is not yet known. `.conduct/`, `.gauntlet/` and `.review-plan/` are gitignored, so run history may be gone for some plans; the classification records "unknown" rather than guessing.
- The plans index (`docs/dev_plans/README.md`) is hand-maintained. It had seven rows in "In Progress" for work that had already merged; commit 65badd0f moved them, so that section now has zero rows. Three plan files have no index row: `20260802-feature-review-plan-contradiction-step.md`, `20260805-refactor-review-gauntlet-drop-code-review-gate.md`, and this plan.

## Requirements

- A plan's lifecycle values (`**Status**` and `**Completed**`) can be updated after sign-off without making `/review-plan`, `conduct`, `update-docs` or `plan-view` report the marker as stale.
- Edits to the contract itself (everything else above the marker) still stale the marker. The Status and Completed values are explicitly outside the contract.
- Old plans keep working with no mass migration. Where a rule changes, old and new plans are both classified correctly, on every harness that has the new version.
- For new plans (`**Plan format**: 2`), one status vocabulary, written one way, defined in the template and enforced by a check. Old plans pass a legacy lexicon.
- The Claude, Codex and Pi copies of every touched skill and script stay byte- or parity-checked as they are today, and every `marker.py` copy is guarded.

## Technical Specifications

Decided in `/skein:grill` on 2026-12-04 (three decisions) and again after `/review-plan` run `20261204T084553` (nine decisions).

1. **Mask by position (Option A, narrowed).** `**Status**` and `**Completed**` stay in the header. The hash masks the value of the first unfenced `**Status**:` line and the first unfenced `**Completed**:` line in the header block, which ends at the first `## ` heading. The whole value is masked, with no vocabulary check. Fence tracking reuses `_scan_marker_lines`. A `**Status**:` line in the body or inside a fence stays hashed: `docs/dev_plans/20261122-feature-decision-records.md:261` holds one in a fenced block of its signed contract. The Status and Completed values are unsigned lifecycle metadata, not contract, so text placed on those lines is not protected. That is intended. A `**Completed**:` line must exist at sign time. The template already emits a placeholder, so the date swaps in later under the mask. Rejected: moving the fields below the marker (every reader needs a second location), deriving status from Progress and PR state (no reliable PR link), vocabulary masking (a value like `Shipped (PR #69)` or the template placeholder would stale the marker).
2. **Two-hash acceptance is the only selector.** One shared hashing path serves `write_marker`, `compute_plan_hash` and `marker_is_stale`. The writer emits the masked hash. `marker_is_stale` accepts the masked or the unmasked hash, so conduct and `classify_marker` both inherit the fallback. An explicit unmasked hash function sits beside the masked one. A plan is not re-signed to adopt the rule. `**Plan format**: N` never selects the hash rule. The masking, the fallback and `write_marker` land in one atomic Phase 1 change.
3. **Format version is informational.** `**Plan format**: N` is a header field above the marker, so it is signed. Absent means `1`. The template emits `2` for new plans. `MARKER_RE` (bundled in 8 copies, 9 after item 9) is unchanged. plan-view displays the value and falls back to `1`. The vocabulary lint keys its strictness on it (item 5). An unknown N fails closed in the lint, not in the marker check.
4. **Rollout is one release, upgrade-together.** Phase 1 ships the masked writer and the two-hash readers in one commit. `CHANGELOG.md` and `AGENTS.md` state that all three harness plugins must be at the new version before any plan is re-signed, and the release notes name the minimum version. A harness still at 0.14.0 or earlier reads a masked-rule marker as stale and fails closed. That is accepted. There is no staged reader-first rollout.
5. **Vocabulary is keyed on the format field.** Format 1 (field absent) accepts a legacy lexicon: `Complete`, `Completed`, `Done`, free-text suffixes, and both the bold-line and table forms. No old Status line is edited, and no old marker goes stale. Format 2 enforces the bold-line form and `Not Started | In Progress | In Review | Blocked | Paused | Shipped`, with `Completed` as a date field. plan-view's `STATUS_LEXICON` stays permissive for consumer repos.
6. **The plans index stays hand-maintained, with a narrow lint.** `docs/dev_plans/README.md` holds hand-entered data (`—` PR cells, multi-PR cells, rows without a plan file), so it is not generated. The lint cannot detect a merge, because plan headers hold no merge fact: at `65badd0f^` Status and index agreed on the stale state, so it would have passed the triggering incident. It checks two things only: each plan's Status maps to the index section its row sits in, and every plan has an index row. The mapping:

   | Status | Index section |
   |--------|---------------|
   | Not Started | Planned |
   | In Progress, In Review, Blocked | In Progress / Partially Shipped |
   | Shipped, Complete, Completed, Done | Shipped |
   | Paused | Paused / Abandoned |

   The lint is a repo-local script, `scripts/lint-plan-index.sh`, in the style of `scripts/lint-temp-paths.sh`, and ships to no consumer repo. It reuses plan-view's `STATUS_LEXICON` (`plugins/skein/skills/plan-view/generate.py:41`) as the one vocabulary source, and a parity test pins template, lexicon and lint. It is registered in `scripts/lib/ci-groups.sh` in the same commit, or `check-ci-coverage` fails. The same commit adds the three missing index rows.
7. **Test commands are targeted.** Every phase's `**Test command:**` is a backticked command that conduct can parse and that runs under conduct's 300 s cap. Full `just ci` (about 1690 s serial) runs backgrounded before each commit and at the push gate, not as a phase test command.
8. **update-docs follows the same mask.** `signed_prefix_sha256` applies the same positional mask, so one rule covers every hashing path. update-docs gets one narrow above-marker carve-out, for the first Status line and first Completed line value. The carve-out edits `update-docs/SKILL.md:281` and the Step 7 digest rule identically in the Claude, Codex and Pi mirrors, and in `plugins/skein-pi/extension.ts:233`. A contract test per mirror greps for the masked-rule sentence.
9. **Pi conduct runs the real script.** A ninth `marker.py` copy is bundled into `plugins/skein-pi/skills/conduct/` through `scripts/lib/bundle-map.sh`, replacing the prose verification at `plugins/skein-pi/skills/conduct/SKILL.md:16-18`. The new copy and the currently unguarded `plugins/skein-pi/skills/review-plan/scripts/marker.py` are added to `COPIES` in `tests/parity/test-marker-parity.sh`.

10. **Format-2 plan lint, from the retrospective.** The Phase 0 retrospective (50 plans; each item below is backed by at least two) supports four format-2 rules, all keyed on `**Plan format**: 2` so no old plan is edited (item 5):
   - `## Progress` is the only done-source. The template drops the `- [ ]` checkbox form from `## Testing Notes` and `## Acceptance Criteria`, which become plain bullets. 22 of 48 finished plans carry 301 unchecked boxes, 221 under Testing Notes and 46 under Acceptance Criteria, while their Progress boxes are all checked (for example `20261201-feature-ci-restructure.md`, `20260710-feature-review-gauntlet-resume.md`, `20261114-feature-in-your-own-words.md`). A format-2 plan whose Status is final (Shipped) and that still has `- [ ]` under those sections fails the lint.
   - `**Completed**:` is required when Status is final (23 finished plans lack it: `20261122-feature-comment-hygiene.md`, `20261127-feature-cadence-alignment.md`, `20260912-feature-show-me-skill.md`). An empty `**Completed**:` value fails, and a Completed date on a non-final Status fails (`20260422-feature-conduct-skill.md`, `20261114-feature-in-your-own-words.md`).
   - Status is a controlled word (item 5). PR and release detail moves out of the Status line.
   - The header layout is the bold-line form, and `**Plan format**` is how a parser picks the layout (`20260217-chore-sync-global-claude-md.md`, `20260307-chore-content-guidelines-standardize.md`).

   Recorded, not built (one plan each, or not a format problem): `**Review Gates**` going stale after shipping (`20261110-feature-release-editorial-preflight.md`, `20260704-chore-model-effort-explicit-spawns.md`; it sits above the marker and is a contract field); recurring waivers from Codex-first mirror ordering and stale plugin caches (`20261122-feature-comment-hygiene.md`, `20260823-feature-review-skills-resilience.md`).

Mirror rule (cross-phase): every phase lands its Codex, Claude and Pi halves in one commit, Codex half first through `codex:rescue`. The parity tests would otherwise fail `just ci` between phases.

## Architecture & Call Flow

One shared hash contract, one writer and several readers across three harnesses. Each harness runs its own bundled copy of `marker.py`, so a plan signed in one harness is read by another harness's copy. That is why item 4 requires upgrading all three together.

```mermaid
graph LR
  RP["/review-plan"] -->|"write_marker (masked hash)"| M["scripts/marker.py (9 bundled copies)"]
  CD["/conduct preflight"] -->|"marker_is_stale (masked or unmasked)"| M
  UD["/update-docs"] -->|"classify_marker, signed_prefix_sha256 (masked)"| M
  RG["review-gauntlet write-design-deltas.sh"] -->|"compute_plan_hash"| M
  PV["plan-view generate.py"] -->|"reads Status and Plan format, no hash"| P[("plan file")]
  M --> P
  LINT["plan lints (CI)"] -->|"reads headers via STATUS_LEXICON"| P
  LINT --> IDX[("docs/dev_plans/README.md")]
```

```mermaid
sequenceDiagram
  participant U as Maintainer
  participant RP as "/review-plan"
  participant M as marker.py
  participant UD as "/update-docs"
  participant CD as "/conduct"
  U->>RP: review plan
  RP->>M: write_marker (masks Status and Completed value)
  M-->>RP: masked hash into the marker line
  U->>UD: ship plan, set Status and Completed
  UD->>M: signed_prefix_sha256 before and after (masked)
  M-->>UD: unchanged, so no rollback
  U->>CD: conduct plan
  CD->>M: marker_is_stale (masked or unmasked)
  M-->>CD: valid, so phases run
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| review-plan signs | user accepts findings | plan bytes above the marker | marker line written to the plan file | end of the review-plan run |
| update-docs edits Status | `/update-docs` on a shipped plan | plan, README index | Status and Completed value edited; digest compared before and after | each promotion |
| conduct preflight | `/conduct <plan>` | plan, recorded marker | `plan_content_hash` in `.conduct/` state, refreshed on `--resume` mismatch | per conduct invocation |
| gauntlet design deltas | review-gauntlet run | plan, marker boundary | `compute_plan_hash` result in gauntlet state | per gauntlet round |
| CI lints | `just ci` | plan headers, README index | nothing persisted | per CI run |

## Review Focus

- Any change to the hash rule: old plans must classify the same as before. Freeze byte copies of real plans (valid, stale and placeholder-only) with a golden of today's states, and assert identical states before and after.
- Mirror parity: all 9 `marker.py` copies and every skill prose that describes the rule (conduct, review-plan, update-docs, dev-plan template in all three harnesses).
- Mask scope: only the first unfenced `**Status**:` and `**Completed**:` line in the header block is masked. A body or fenced Status line, the `**Status:**` form and a table-row Status stay hashed. Text on a masked line is unsigned by design, so the smuggled-text fixture expects `valid`.
- Callers: every caller of `compute_plan_hash`, `marker_is_stale`, `write_marker` and `signed_prefix_sha256` resolves old-signed and new-signed plans correctly.
- Readers that look for "the first Status near the top" in `update-docs` and `plan-view`.

## Implementation Checklist

Phase 0, the retrospective over the existing plans, is not a conduct phase. It runs before sign-off, and its output is folded into Phases 2 and 3.

### Phase 1: Status that survives the marker

**Impl files:** `scripts/marker.py` and its 8 bundled copies (Claude, Codex and Pi `review-plan`, Claude and Codex `conduct`, Claude and Codex `update-docs`) plus the new Pi conduct copy, `scripts/lib/bundle-map.sh`, `plugins/skein/skills/conduct/conductor.py` and its Codex mirror, `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md`, `plugins/skein-pi/skills/conduct/SKILL.md`, `plugins/skein/skills/update-docs/SKILL.md`, `plugins/skein-codex/skills/update-docs/SKILL.md`, `plugins/skein-pi/skills/update-docs/SKILL.md`, `plugins/skein-pi/extension.ts`, `plugins/skein/skills/review-plan/SKILL.md`, `plugins/skein-codex/skills/review-plan/SKILL.md`, `plugins/skein-pi/skills/review-plan/SKILL.md`, `plugins/skein/skills/dev-plan/template.md`, `plugins/skein-codex/skills/dev-plan/template.md`, `plugins/skein-pi/skills/dev-plan/references/template.md`
**Test files:** `tests/parity/test-marker-parity.sh`, `tests/plugin/test-promotion-marker.sh`, `plugins/skein/skills/conduct/tests/test_marker.py`, `plugins/skein-codex/skills/conduct/tests/test_marker.py`, `tests/auto-fix/test-review-plan-marker-write.sh`, `tests/auto-fix/test-review-plan-conduct-preflight.sh`, `tests/auto-fix/test-marker-refresh-post-phase5.sh`, `tests/pi/test_update_docs.py`, `tests/gauntlet/test-design-deltas.sh`, a new marker fixture suite (path and `ci:` recipe set when it is written)
**Test command:** `bash tests/parity/test-marker-parity.sh && uv run --with pytest pytest plugins/skein/skills/conduct/tests/test_marker.py plugins/skein-codex/skills/conduct/tests/test_marker.py -q && bash tests/plugin/test-promotion-marker.sh`
**Goal:** One masking rule across every hashing path and every harness; old-signed plans classify exactly as before.

- Implement the positional mask from Technical Specifications item 1 in the shared hashing path used by `write_marker`, `compute_plan_hash` and `marker_is_stale`, with an explicit unmasked function beside it. `compute_plan_hash` and `write_marker` return the masked hash; `marker_is_stale` accepts either (item 2).
- Apply the same mask to `signed_prefix_sha256` and add the update-docs carve-out in all three mirrors and `extension.ts` (item 8).
- Bundle the ninth `marker.py` copy into Pi conduct and guard all copies in the parity test (item 9).
- Update every skill prose that states the hash rule (conduct `SKILL.md:92`, Codex `:112`, Pi `:16-18`, review-plan, dev-plan template line 16), and add a contract test per mirror that greps for the masked-rule sentence.
- Add the `**Completed**:` placeholder requirement at sign time (the template already emits it).
- Fixtures: one per row of the Acceptance Criteria table, plus frozen byte copies of several real plans with a golden of today's states.

### Phase 2: Plan format version and one status vocabulary

**Impl files:** `plugins/skein/skills/dev-plan/SKILL.md`, `plugins/skein-codex/skills/dev-plan/SKILL.md`, `plugins/skein-pi/skills/dev-plan/SKILL.md`, the three dev-plan templates (as in Phase 1), `plugins/skein/skills/plan-view/generate.py` and its Codex mirror, `plugins/skein/skills/plan-view/parser.md` and its Codex mirror, a new vocabulary lint script `scripts/lint-plan-vocabulary.sh`, registered in `scripts/lib/ci-groups.sh`
**Test files:** `plugins/skein/skills/plan-view/tests/test_parser.py`, `plugins/skein-codex/skills/plan-view/tests/test_parser.py`, new `tests/plugin/test-plan-vocabulary-lint.sh` (vocabulary lint fixtures; created in this phase)
**Test command:** `uv run --with pytest pytest plugins/skein/skills/plan-view/tests/test_parser.py plugins/skein-codex/skills/plan-view/tests/test_parser.py -q && bash tests/plugin/test-plan-vocabulary-lint.sh`
**Goal:** New plans carry `**Plan format**: 2` and one status vocabulary; old plans pass a legacy lexicon unchanged.

- Add `**Plan format**: N` per item 3. plan-view displays it and falls back to `1`. The lint keys its strictness on it.
- Format-field cases: absent, `2`, non-integer, unknown higher number, duplicate, below the marker.
- Vocabulary lint per item 5. Fixtures per format: valid word, unknown word, table form, trailing free text.
- Update the dev-plan skill's Status Values section to the format-2 vocabulary, keeping the legacy words documented as format 1.
- Add the format-2 header rules from Technical Specifications item 10 to the same lint: `**Completed**:` required when Status is final, an empty value fails, a Completed date on a non-final Status fails, and the bold-line layout only. Fixtures per rule, for both formats (format 1 passes unchanged).
- Template: `## Testing Notes` and `## Acceptance Criteria` use plain bullets instead of `- [ ]`; `## Progress` is documented as the only done-source.

### Phase 3: Plans-index lint and retrospective improvements

**Impl files:** `scripts/lint-plan-index.sh`, `scripts/lint-plan-checklist.sh`, `scripts/lib/ci-groups.sh`, `docs/dev_plans/README.md`
**Test files:** new `tests/plugin/test-lint-plan-index.sh` and `tests/plugin/test-lint-plan-checklist.sh` (both created in this phase)
**Test command:** `bash tests/plugin/test-lint-plan-index.sh && bash tests/plugin/test-lint-plan-checklist.sh`
**Goal:** A plan's Status and its index row cannot disagree unnoticed, and every plan has a row.

- Build the plans-index lint from Technical Specifications item 6. Fixtures: match, mismatch, missing row, row with no plan file, multi-PR cell. Register it in `scripts/lib/ci-groups.sh` in the same commit and add the three missing index rows.
- Add a parity test pinning template, `STATUS_LEXICON` and lint.
- Build `scripts/lint-plan-checklist.sh` from Technical Specifications item 10: a format-2 plan with a final Status and a `- [ ]` under `## Testing Notes` or `## Acceptance Criteria` fails. Format 1 plans are skipped, so the 22 old plans with unchecked boxes stay untouched. Fixtures: format 1 skipped, format 2 clean, format 2 with an unchecked box, non-final Status skipped. Register it in `scripts/lib/ci-groups.sh` in the same commit.
- Single-plan retrospective items are recorded in `## Findings`, not built.

### Phase 4: Docs and release prep

**Impl files:** `AGENTS.md`, `CHANGELOG.md`, `plugins/skein/.claude-plugin/plugin.json`, `plugins/skein-codex/.codex-plugin/plugin.json`
**Test files:** `tests/parity/`, `tests/plugin/test_manifests.sh`
**Test command:** `bash tests/parity/test-marker-parity.sh && bash tests/plugin/test_manifests.sh`

- State the upgrade-together rule and the minimum version in `AGENTS.md` and the `CHANGELOG.md` promotion (item 4).
- Bump both plugin manifests.
- The tag and GitHub release run after merge, on `main`, through `skein:release` (`AGENTS.md`, "Cutting a release"). They are not a checklist step.

## Acceptance Criteria

- The table below holds: each row has one fixture, and `classify_marker` returns the stated state under both signing rules.
- Frozen byte copies of several real plans (valid, stale, placeholder-only) classify identically before and after the change.
- Every caller of `compute_plan_hash`, `marker_is_stale`, `write_marker` and `signed_prefix_sha256` is listed with its expected result, and the conduct preflight accepts an old-signed plan.
- All 9 `marker.py` copies are byte-identical to `scripts/marker.py` and listed in `COPIES`.
- The plans-index lint passes on the current tree after the three missing rows are added, and a format 2 plan with an out-of-vocabulary Status fails the vocabulary lint.
- The plan lints from items 6 and 10 pass on the current tree: format 1 plans are skipped, and a format-2 plan with a final Status and an unchecked Testing Notes box, a missing or empty `**Completed**:`, or a Completed date on a non-final Status fails.
- `just ci` is green, run backgrounded before each commit and at the push gate.

| Edit after signing | Signed under the old rule | Signed under the masked rule |
|--------------------|---------------------------|------------------------------|
| None | valid | valid |
| Status value (first header line) | stale until re-signed; the masked reader accepts the old exact hash only while the bytes are unchanged | valid |
| Completed value, line present at sign time | stale until re-signed | valid |
| Completed line added after sign-off | stale | stale |
| Placeholder `YYYY-MM-DD (fill when done)` replaced by a date | stale until re-signed | valid |
| Text on the Status line (smuggled text) | stale until re-signed | valid (the value is unsigned by design) |
| Contract edit above the marker | stale | stale |
| `**Status**:` line in the body or inside a fence edited | stale | stale |
| `**Status:**` form or table-row Status edited | stale | stale |
| CRLF line endings on the Status line | stale until re-signed | valid |
| Placeholder-only plan (no real marker) | placeholder | placeholder |
| Re-sign of an old plan | writes the masked hash | writes the masked hash |
| Conduct `--resume` refresh | marker refreshed, state continues | marker refreshed, state continues |
| Write-then-classify round trip | valid | valid |

<!-- reviewed: YYYY-MM-DD @ <hash> -->
<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [ ] Phase 1: Status that survives the marker
- [ ] Phase 2: Plan format version and one status vocabulary
- [ ] Phase 3: Plans-index lint and retrospective improvements
- [ ] Phase 4: Docs and release prep

## Findings

- 2026-12-04: `/skein:grill` resolved the three open decisions (all accepted as recommended). `/review-plan` run `20261204T084553` reported 47 findings (2 Critical, 31 Important, 14 Minor, 7 of them Contradictions). Nine further decisions were resolved with the maintainer and woven above. The Architecture & Call Flow draft was confirmed and written, and the Phase 0 retrospective was run and folded into Technical Specifications item 10 and Phases 2-3. Still open: re-run `/review-plan` before sign-off.
- 2026-12-04: retrospective counts (50 plans scanned, 48 with a final Status): 22 finished plans carry 301 unchecked boxes (Testing Notes 221, Acceptance Criteria 46, Phases 32, Implementation Checklist 2, Progress 2); 23 finished plans have no `**Completed**` line; 26 plans have a `## Progress` section; 9 have a Review Waivers section. Unknown: whether any unchecked Testing Notes or Acceptance box is a real leftover (most plans give no evidence; `20261201-feature-ci-restructure.md` looks like old convention), which phases never ran, and plan-versus-code drift (the code was not checked).
- 2026-12-04: this plan's own Status line is left untouched until a released plugin re-signs the plan under the masked rule.
