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

Drafted overnight on 2026-12-04 for review after the 0.14.0 release. `/skein:grill` resolved the three open decisions the same day. `/review-plan` (run `20261204T084553`) then found 47 issues, and a second grill resolved nine more decisions. A second `/review-plan` (run `20261204T195834`) found 50 more, and a third grill resolved eight decisions. A third `/review-plan` (run `20261205T003753`) found 42 more after reconciliation, and a fourth grill resolved six decisions. All of them are recorded under Technical Specifications. The Phase 0 retrospective (a read of the existing plans for recurring friction) was run before sign-off, not as a conduct phase, so its output lands in Phases 2 and 3.

The trigger: after PR #72 merged, five shipped plans still said `In Review` or `In Progress` and `ci-restructure` said `Not Started`. Fixing them meant editing line 3 of each plan, which is above the review marker, so each marker went stale. On 2026-12-04 the maintainer waived the marker for finished plans and the statuses were updated by hand (commit 65badd0f on PR #75). That commit edited five shipped plans plus `ci-restructure`, six plan files in all.

Facts checked in the repo on 2026-12-04:

- The marker hash is `git hash-object` of the exact bytes above the marker line, with no normalisation. `strip_marker_for_hashing` in `scripts/marker.py` is one of several hashing paths: `write_marker` hashes through `_split_around_marker` and `_hash_stripped`, `compute_plan_hash` and `marker_is_stale` compare against it, and `signed_prefix_sha256` (`scripts/marker.py:286-300`) hashes raw bytes from line 1 through the marker. `**Status**` is in the header, so any status edit changes the hash.
- `marker.py` is bundled in 8 copies across the Claude, Codex and Pi mirrors. `tests/parity/test-marker-parity.sh` lists 7 of them; `plugins/skein-pi/skills/review-plan/scripts/marker.py` is not guarded. Pi conduct bundles no copy and verifies the contract hash in prose (`plugins/skein-pi/skills/conduct/SKILL.md:16-18`).
- Callers differ. Conduct preflight calls `marker_is_stale` (`plugins/skein/skills/conduct/conductor.py:482`), never `classify_marker`. The Claude conductor calls `compute_plan_hash` at `:815`, `:841` and `:2046` (the `--resume` refresh); the Codex conductor calls it at `:1928`, `:1949` and `:1961`, and `_state_matches_plan` (`:661`) compares the stored hash exactly. update-docs calls `classify_marker` (`SKILL.md:325`) and compares `signed_prefix_sha256` in its Step 7. `plugins/skein/skills/review-gauntlet/lib/write-design-deltas.sh:433` (Codex mirror: `plugins/skein-codex/skills/review-gauntlet/lib/`) calls `compute_plan_hash`. `/dev-plan complete` also writes Status and Completed, in all three harnesses. plan-view reads Status through `generate.py`; `parser.md` is the catalogue it uses.
- The corpus is 50 plans, plus `docs/dev_plans/CODEX_MIRROR_BACKLOG.md` (not a plan) and this plan, so 52 files are committed. Counts below are over the 50 plans, taken with `grep -lE` on the stated pattern. 37 contain a `<!-- reviewed:` line (`'<!-- reviewed:'`); 32 of those match the strict `MARKER_RE` shape. 24 carry a bold-line Review Gates (22 `^\*\*Review Gates\*\*:` and 2 `^\*\*Review Gates:\*\*`). 26 carry `**Completed**`. All 50 carry Component (43 as `^\*\*Component\*\*:`, 1 as `**Component:**`, the rest in a table row).
- Status is written in three forms: a bold line `**Status**:` (43 plans), `**Status:**` (3 plans) or a table row `| **Status** | ... |` (7 plans); a few plans carry more than one form. The leading word is `Complete` in 28 plans, `Shipped` in 18, and `Done`, `Completed`, `Paused` or free text in the rest. One value (`20260917-refactor-release-skill-structure.md`, 315 characters) runs past 300 characters and carries scope notes. The `dev-plan` template lists `Not Started | In Progress | Blocked | Complete`, so `Shipped` is in use but not in the template.
- These shapes and counts come from this repo's plans only. Consumer repos are unknown: plan-view's `parser.md` documents `**Status:**` and koda-style tables, so its lexicon stays permissive.
- Some plans marked `Complete` or `Shipped` still have unchecked `- [ ]` boxes (for example `20260615-bug-review-plan-marker-hash.md` 13, `20260704-chore-model-effort-explicit-spawns.md` 12, `20260710-feature-review-gauntlet-resume.md` 18). Whether they are real leftovers or an old checklist convention is not yet known. `.conduct/`, `.gauntlet/` and `.review-plan/` are gitignored, so run history may be gone for some plans; the classification records "unknown" rather than guessing.
- The plans index (`docs/dev_plans/README.md`) is hand-maintained. It had seven rows in "In Progress" for work that had already merged; commit 65badd0f moved them, so that section now has zero rows. Three plan files have no index row: `20260802-feature-review-plan-contradiction-step.md`, `20260805-refactor-review-gauntlet-drop-code-review-gate.md`, and this plan. `CODEX_MIRROR_BACKLOG.md` is not a plan and needs none.

## Requirements

- For a plan signed under the masked rule that uses the bold-line header, the lifecycle values (`**Status**` and `**Completed**`) can be updated after sign-off without making `/review-plan`, `conduct` or `update-docs` report the marker as stale. An old-signed plan stays valid without a re-sign, and gains this freedom only after one (item 2).
- Edits to the contract itself (everything else above the marker) still stale the marker. The Status and Completed values are explicitly outside the contract.
- Old plans keep working with no mass migration. Where a rule changes, old and new plans are both classified correctly, on every harness that has the new version.
- For new plans (`**Plan format**: 2`), one status vocabulary, written one way, defined in the template and enforced by a check. Old plans pass a legacy lexicon. The checks are repo-local scripts run by skein's own CI; in consumer repos the format-2 rules are advisory, and no shipped skill enforces them (`write-review-marker.py` only warns).
- The Claude, Codex and Pi copies of every touched skill and script stay byte- or parity-checked as they are today, and every `marker.py` copy is guarded.

## Technical Specifications

Decided in `/skein:grill` on 2026-12-04 (three decisions), again after `/review-plan` run `20261204T084553` (nine decisions), again after run `20261204T195834` (eight decisions) and again after run `20261205T003753` (six decisions).

1. **Mask by position (Option A, narrowed).** `**Status**` and `**Completed**` stay in the header. The hash masks the value of the first unfenced `**Status**:` line and the first unfenced `**Completed**:` line in the header block, which ends at the first `## ` heading (or at the marker line if there is none). The line pattern is `^\*\*Status\*\*:` and `^\*\*Completed\*\*:`, anchored at column 0, with any spacing (or none) after the colon. An indented or list-item line, the `**Status:**` form and a table row do not match and stay hashed. The mask keeps the `**Status**:` prefix and the line terminator (`\n` or `\r\n`) and removes the value bytes between them, so changing a line ending is a contract edit and stales the marker. The whole value is masked, with no vocabulary check. Fence tracking reuses `_scan_marker_lines`. A `**Status**:` line in the body or inside a fence stays hashed: `docs/dev_plans/20261122-feature-decision-records.md:261` holds one in a fenced block of its signed contract. The Status and Completed values are unsigned lifecycle metadata, not contract, so text placed on those lines is not protected. That is intended. Deleting either line, or editing a second `**Status**:` line, stales the marker. `marker.py` is the only locator for the masked lines: it exposes a public function that returns the masked line numbers for Status and Completed (or `None` for each), plus a predicate for whether a marker holds the masked hash. update-docs, `/dev-plan complete` and the lints call it. The predicate is false for a missing, placeholder or stale marker, and true when the masked and unmasked hashes are equal. `plan-header.sh` also reads the forms the locator does not match (`**Status:**`, table row) for the lints, with the precedence bold-line `**Status**:` in the header block, then `**Status:**`, then a table row; it reports no line number for those forms. plan-view's `generate.py` stays permissive (it serves consumer repos, has no fence tracking and is not edited). It is pinned against the locator by one fixture test, only where both readers must agree (a header with one unfenced `**Status**:` line and nothing Status-shaped before it). The known divergences are listed as expected-different rows: a fenced line before the real one, a table Status plus a body bold line, the `**Status:**` form, and an empty value.

   **Sign-time `**Completed**:`.** A `**Completed**:` line should exist at sign time. The template already emits a placeholder, so the date swaps in later under the mask. `write_marker` stays permissive, so conduct `--resume` and an old-plan re-sign keep working. `scripts/write-review-marker.py` (the CLI `/review-plan` runs) is format-blind: for any plan with no `**Completed**:` line it prints a warning on stderr, exits 0 and writes the marker. It never reads `**Plan format**` and refuses nothing, so no shipped skill enforces a format-2 rule. The format-2 lint (item 10) fails a missing line in skein's own CI. The script and its three bundled review-plan copies are in Phase 1.

   Rejected: moving the fields below the marker (every reader needs a second location), deriving status from Progress and PR state (no reliable PR link), vocabulary masking (a value like `Shipped (PR #69)` or the template placeholder would stale the marker).
2. **Two-hash acceptance is the only selector.** One shared hashing path serves `write_marker`, `compute_plan_hash` and `marker_is_stale`. The writer emits the masked hash. `marker_is_stale` accepts the masked or the unmasked hash, so conduct and `classify_marker` both inherit the fallback. An explicit unmasked hash function sits beside the masked one. A `.conduct/` state written by 0.14.0 holds the unmasked `plan_content_hash`, so both conductors compare a stored hash through the same two-hash rule: the Claude `--resume` refresh (`conductor.py:2046`) and the Codex `_state_matches_plan` (`:661`) accept a stored hash that equals the masked or the unmasked hash of the current plan, and an in-flight run survives the upgrade. An old-signed plan stays `valid` without a re-sign, but it gains the Status and Completed freedom only after one: a lifecycle edit on an old-signed plan stales it until it is re-signed. The maintainer re-signs a plan through `/review-plan` when it first needs a lifecycle edit; shipped old plans are left alone. A re-sign is a full `/review-plan` run against a codebase that has moved on, so it can raise new findings. `**Plan format**: N` never selects the hash rule. The masking, the fallback and `write_marker` land in one atomic Phase 1 change.
3. **Format version is informational.** `**Plan format**: N` is a header field above the marker, so it is signed. Absent means `1`. The template emits `2` for new plans. `MARKER_RE` (bundled in 8 copies, 12 after item 9) is unchanged. plan-view displays the value and falls back to `1`. The vocabulary lint keys its strictness on it (item 5). An unknown N fails closed in the lint, not in the marker check.
4. **Rollout is one release, upgrade-together.** Phase 1 ships the masked writer and the two-hash readers in one commit. The release is 0.15.0 (both manifests, from 0.14.0). `CHANGELOG.md`, `AGENTS.md` and `README.md` state that all three harness plugins must be at 0.15.0 or later before any plan is re-signed. Claude and Codex carry that version. The Pi package has no version field and is installed from a path or a commit SHA, so its minimum is the release tag `v0.15.0` or its commit SHA, and no plan is signed from a Pi local checkout of this branch before the release (the Claude and Codex caches stay at 0.14.0 until then). Verified: 0.13.0 and 0.14.0 `marker.py` (the same blob, vendored as the golden) read a masked-rule marker as stale, `classify_marker` reports it stale, and conduct `--resume` refreshes the marker with the old hash instead of stopping. Assumed, not tested: older `marker.py` (v0.7.0 to v0.12.0, blob `503bbade`, no `classify_marker`) and Pi conduct at v0.9 to v0.14 (a prose check that stops on a stale marker and never refreshes) also read it as stale. That is accepted. A Pi install pinned at an older tag is re-pinned to `@v0.15.0` at post-merge step 3. There is no staged reader-first rollout.
5. **Vocabulary is keyed on the format field.** Format 1 (field absent) accepts a legacy lexicon by leading word: `Not Started`, `In Progress`, `In Review`, `Blocked`, `Paused`, `Shipped`, `Complete`, `Completed`, `Done`, with any free-text suffix, in the `**Status**:`, `**Status:**` or table-row form. A format-1 Status whose leading word matches none of them (for example `Phases 1–8 landed`) is reported on stderr and does not fail. No old Status line is edited, and no old marker goes stale. Format 2 enforces the `**Status**:` bold-line form and exactly `Not Started | In Progress | In Review | Blocked | Paused | Shipped`, with `Completed` as a date field; a missing Status line fails. plan-view's `STATUS_LEXICON` stays permissive for consumer repos. The shell lints share one header reader, `scripts/lib/plan-header.sh`, which reads the Status value (including the format-1 table form) and `**Plan format**`; it takes the bold-line Status and Completed line numbers from the `marker.py` locator (item 1) and adds no second locator.
6. **The plans index stays hand-maintained, with a narrow lint.** `docs/dev_plans/README.md` holds hand-entered data (`—` PR cells, multi-PR cells, rows without a plan file), so it is not generated. The lint cannot detect a merge, because plan headers hold no merge fact: at `65badd0f^` five of the seven stale rows agreed with their Status (both stale), so it would have passed those; only two disagreed (`ci-restructure` said `Not Started` under In Progress, and `in-your-own-words` said `Completed` under In Progress), and it would have caught only those. It checks two things only: each plan's Status maps to the index section its row sits in, and every plan has an index row. It reads every plan file, in both formats. A plan file is `docs/dev_plans/[0-9]{8}-*.md`, so `CODEX_MIRROR_BACKLOG.md` needs no row. The mapping, keyed on the Status leading word:

   | Status | Index section |
   |--------|---------------|
   | Not Started | Planned |
   | In Progress, In Review, Blocked | In Progress / Partially Shipped |
   | Shipped, Complete, Completed, Done | Shipped |
   | Paused | Paused / Abandoned |

   The lint is a repo-local script, `scripts/lint-plan-index.sh`, in the style of `scripts/lint-temp-paths.sh`, and ships to no consumer repo. It carries its own exact leading-word table (the mapping above), not plan-view's `STATUS_LEXICON` (`plugins/skein/skills/plan-view/generate.py:41`): that lexicon matches by substring, has no `Completed` or `Done` entry and has a `partial` bucket, so on today's tree it classifies `20261114-feature-in-your-own-words.md` as unknown and `20260422-feature-conduct-skill.md` as partial. A format-1 Status whose leading word matches no row (such as `Phases 1–8 landed`) is skipped and reported, with no exemption list and no Status edit. The parity test asserts three relations: every format-2 template word is a row of the lint table; the lint table is the template words plus the format-1-only words `Complete`, `Completed` and `Done`; and `STATUS_LEXICON` classifies every template word as something other than unknown. `STATUS_LEXICON` keeps its own buckets and classifies `Completed` and `Done` as unknown, so the test carries those two as a named exception list and fails if the list changes. The lint is wired into an existing `justfile` recipe in the same commit (item 11). The same commit adds the three missing index rows.
7. **Test commands are widened, one pytest invocation per directory.** Every phase's `**Test command:**` is a backticked command that conduct can parse. It runs every suite the phase touches that fits conduct's 300 s cap (measure at implementation and trim if over). Same-named test files in the Claude and Codex mirrors (`test_parser.py`, `test_marker.py`) cannot share one pytest run, because collection fails with exit 4, so each directory gets its own `pytest <dir> -q`, joined with `&&`. Slow suites that do not fit stay out of the command and are named in the phase's Test files as covered by `just ci` (`tests/gauntlet/test-design-deltas.sh`, about 214 s). The commit gate is that widened command: conduct commits right after it for the phases it runs (3 and 4), and the main session commits after it for the hand-run phases (1 and 2, see the mirror rule). Full `just ci` runs backgrounded at the Phase 4 final-phase CI-parity gate and at the push gate. The roughly 1690 s serial figure is one uncited local macOS run from before the CI restructure.
8. **update-docs follows the same mask, and only on a masked-signed plan.** `signed_prefix_sha256` applies the same positional mask, so one rule covers every hashing path. update-docs and `/dev-plan complete` get one narrow above-marker carve-out, for the first Status line and first Completed line value. It applies only when the `marker.py` predicate is true and the locator returns a line for every value being edited. The carve-out is all-or-nothing: if the predicate is false (an old-signed or stale marker), or the locator returns `None` for either line (a table-row or `**Status:**` Status, or no `**Completed**:` line, which adding would itself be a contract edit), the whole edit is deferred and the user is told why: re-sign in the first case, edit by hand and re-sign in the second. update-docs defers every above-marker edit today. The edit runs in update-docs' Phase 4 step 3 (`update-docs/SKILL.md:281`), and the digest-and-restore bracket moves to enclose it: take `signed_prefix_sha256` and save the bytes before the edit; after it, re-take the digest and re-run `classify_marker`, and restore the saved bytes unless the digest equals the saved one and `classify_marker` prints `valid`. Today the bracket exists only at Decision Promotion steps 5–7 (`:319`, `:331`). The carve-out edits the Phase 4 step and the Step 7 digest rule identically in the Claude, Codex and Pi mirrors and in `plugins/skein-pi/extension.ts:233`, and the three `/dev-plan` `SKILL.md` copies get the same gate and bracket. This behaviour is model-executed prose, so no fixture runs it. The tests cover the predicate, the locator and a per-mirror grep for the masked-rule, defer and restore sentences; the first real exercise is post-merge step 5.
9. **Copies: Pi conduct and dev-plan.** A ninth `marker.py` copy is hand-copied into `plugins/skein-pi/skills/conduct/`, as the Claude and Codex conduct copies are, replacing the prose verification at `plugins/skein-pi/skills/conduct/SKILL.md:16-18`. It is not added to `scripts/lib/bundle-map.sh`: a Pi-only group does not exist, and adding conduct to a shared group would also write inoperative copies into the Claude and Codex mirrors. Pi conduct's preflight then needs Python 3.11 or newer, because `marker.py` imports `datetime.UTC`, and its `SKILL.md` says so. `/dev-plan complete` runs the predicate, the locator and the bracket (item 8), and a skill ships what it runs, so `dev-plan` joins `BUNDLE_DOCS_SKILLS` in `scripts/lib/bundle-map.sh` with a `bundle_docs_extra_for` case that names `marker.py` only. `just bundle-appliers` then writes `scripts/marker.py` into `plugins/skein/skills/dev-plan/scripts/`, `plugins/skein-codex/skills/dev-plan/scripts/` and `plugins/skein-pi/skills/dev-plan/scripts/`. That makes 12 copies: the 8 existing (the 7 in `COPIES` plus the unguarded Pi `review-plan` copy), the Pi conduct copy and the 3 dev-plan copies. All 12 are in `COPIES` in `tests/parity/test-marker-parity.sh`. The test enumerates every `marker.py` under `plugins/` with `find` and fails if one is missing from `COPIES`; a negative test points it at a scratch tree with one unlisted copy and expects failure. After editing `scripts/marker.py`, run `just bundle-appliers`.

10. **Format-2 plan lint, from the retrospective.** The Phase 0 retrospective (50 plans; each item below is backed by at least two) supports four format-2 rules, all keyed on `**Plan format**: 2` so no old plan is edited (item 5):
   - `## Progress` is the only done-source. The template drops the `- [ ]` checkbox form from `## Testing Notes` and `## Acceptance Criteria`, which become plain bullets. 22 of 48 finished plans carry about 300 unchecked boxes, mostly under Testing Notes (the retrospective's per-section split did not sum consistently, so it is not kept; recount at implementation), while their Progress boxes are checked in 20 of the 22 plans (the two exceptions, `20261016-feature-gauntlet-contract-design-guardrail.md` and `20261122-feature-decision-records.md`, each have one unchecked Progress box; whether those are real leftovers is not known). Examples of the pattern: `20261201-feature-ci-restructure.md`, `20260710-feature-review-gauntlet-resume.md`, `20261114-feature-in-your-own-words.md`. A format-2 plan whose Status is final (Shipped) and that still has `- [ ]` under `## Testing Notes`, `## Acceptance Criteria` or `## Progress` fails the lint.
   - `**Completed**:` follows Status (23 finished plans lack it: `20261122-feature-comment-hygiene.md`, `20261127-feature-cadence-alignment.md`, `20260912-feature-show-me-skill.md`; a Completed date sits on a non-final Status in `20260422-feature-conduct-skill.md` and `20261114-feature-in-your-own-words.md`). The lint sorts the value into four classes: a date (`YYYY-MM-DD`), the template placeholder (`YYYY-MM-DD (fill when done)`), empty, or other. Results for format 2:

     | Status | Line absent | Empty | Placeholder | Date | Other |
     |--------|-------------|-------|-------------|------|-------|
     | final (`Shipped`) | fail | fail | fail | pass | fail |
     | non-final | pass | fail | pass | fail | fail |

     A non-final plan with no line passes the lint, and the writer warns at sign time.
   - Status is a controlled word (item 5). PR and release detail moves out of the Status line.
   - The header layout is the bold-line form (`20260217-chore-sync-global-claude-md.md`, `20260307-chore-content-guidelines-standardize.md` use other layouts). `**Plan format**` is a lint key and a display value only, as item 3 says; no shipped parser uses it to pick a layout.

11. **CI wiring goes through the `justfile`.** `scripts/lib/ci-groups.sh` lists recipe names only, so it is untouched unless a new recipe is added; `check-ci-coverage.sh` compares `ci:` recipes with that map. Each new lint script and test is added to an existing recipe in the commit that creates it, so `just ci` runs it. The lints run from `plugin-tests` (one `bash scripts/lint-plan-*.sh` line each) and the parity tests from `parity-tests-scripts`; none goes into the `lint-scripts` recipe body, because `tests/ci/test-tool-pins.sh` (`mk_lint_tree`) builds a scratch tree with the real `justfile` and copies only `lint-temp-paths.sh`, so an extra line there fails with exit 127. `lint-scripts` still shellchecks and shfmt-checks the new scripts through its `scripts/*.sh`, `scripts/lib/*.sh` and `tests/*/*.sh` globs, so each phase runs `just lint-scripts` before its commit. `justfile` is in the Impl files of Phases 1–3. Two existing tests, `tests/auto-fix/test-review-plan-conduct-preflight.sh` (expects an installed `.claude/skills/conduct`) and `tests/auto-fix/test-marker-refresh-post-phase5.sh` (hash mismatch), already fail on HEAD and run in no recipe. They are dropped from Phase 1's Test files, not fixed here, and recorded under Findings.

   Retrospective items recorded under item 10, not built (neither is a plan-format problem): `**Review Gates**` going stale after shipping (`20261110-feature-release-editorial-preflight.md`, `20260704-chore-model-effort-explicit-spawns.md`; it sits above the marker and is a contract field); recurring waivers from Codex-first mirror ordering and stale plugin caches (`20261122-feature-comment-hygiene.md`, `20260823-feature-review-skills-resilience.md`).

Mirror rule and execution (cross-phase): every phase lands its Codex, Claude and Pi halves in one commit, Codex half first through `codex:rescue`, because the parity tests would otherwise fail `just ci` between phases. `codex:rescue` cannot run inside a conduct worker (the implementer prompt forbids skills and subagents), so Phases 1 and 2, which edit Codex and Pi mirrors, are run by hand in the main session: the Codex half through `codex:rescue` first (if the Codex CLI is unavailable, the rescue worker applies the hunks, and the main session byte-verifies them and says so), then the Claude and Pi halves aligned by the main session, then the phase's Test command, then one commit. Phases 3 and 4 edit no skill mirror (Phase 4 bumps the two plugin manifests directly) and run under `/conduct`. The Phase 1 and 2 contract blocks keep their Test command slots as the commit gate.

## Architecture & Call Flow

One shared hash contract, two writers and several readers across three harnesses (12 `marker.py` copies). Each harness runs its own bundled copy of `marker.py`, so a plan signed in one harness is read by another harness's copy. That is why item 4 requires upgrading all three together. The writers are `write-review-marker.py` (sign and re-sign; it warns on a missing `**Completed**:` line) and conduct `--resume` (marker refresh, through a bare `write_marker`).

```mermaid
graph LR
  RP["/review-plan"] -->|"write-review-marker.py, write_marker (masked hash)"| M["scripts/marker.py (12 copies)"]
  CD["/conduct preflight and --resume"] -->|"marker_is_stale (masked or unmasked), write_marker on refresh"| M
  UD["/update-docs"] -->|"classify_marker, signed_prefix_sha256 (masked), locator, predicate"| M
  DC["/dev-plan complete"] -->|"locator, predicate, classify_marker, digest"| M
  RG["review-gauntlet write-design-deltas.sh"] -->|"compute_plan_hash"| M
  PV["plan-view generate.py"] -->|"reads Status and Plan format, no hash"| P[("plan file")]
  M --> P
  LINT["plan lints (CI)"] -->|"plan-header.sh, which calls the marker.py locator"| M
  LINT --> P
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
  UD->>M: predicate: marker holds the masked hash? locator: which lines?
  M-->>UD: yes, lines 3 and 9 (else defer and ask for a re-sign)
  UD->>M: signed_prefix_sha256 before the edit
  UD->>UD: edit the two value bytes
  UD->>M: classify_marker after the edit
  M-->>UD: valid, so keep (else restore the saved bytes)
  U->>CD: conduct plan
  CD->>M: marker_is_stale (masked or unmasked)
  M-->>CD: valid, so phases run
```

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| review-plan signs | user accepts findings | plan bytes above the marker | marker line written to the plan file | end of the review-plan run |
| update-docs edits Status | `/update-docs` on a shipped plan | plan, README index | Status and Completed value edited inside the Phase 4 step 3 bracket (digest and saved bytes before, `classify_marker` after, restore unless `valid`) | each lifecycle edit |
| dev-plan complete | `/dev-plan complete` | plan | Status and Completed value edited under the same predicate and bracket | per invocation |
| conduct preflight | `/conduct <plan>` | plan, recorded marker | `plan_content_hash` in `.conduct/` state; `--resume` refreshes the marker through `write_marker` on a mismatch | per conduct invocation |
| gauntlet design deltas | review-gauntlet run | plan, marker boundary | `compute_plan_hash` result in gauntlet state | per gauntlet round |
| CI lints | `just ci` | plan headers, README index | nothing persisted | per CI run |

## Review Focus

- Any change to the hash rule: old plans must classify the same as before. Freeze byte copies of real plans (valid, stale, placeholder and missing) with a golden of today's states, generated by a vendored read-only copy of the 0.14.0 `marker.py`, and assert identical states before and after.
- Mirror parity: all 12 `marker.py` copies and every skill prose that describes the rule (conduct, review-plan, update-docs, dev-plan template in all three harnesses).
- Mask scope: only the first unfenced `**Status**:` and `**Completed**:` line in the header block is masked. A body or fenced Status line, the `**Status:**` form and a table-row Status stay hashed. Text on a masked line is unsigned by design, so the smuggled-text fixture expects `valid`.
- Callers: every caller of `compute_plan_hash`, `marker_is_stale`, `write_marker` and `signed_prefix_sha256` resolves old-signed and new-signed plans correctly.
- Readers that look for "the first Status near the top" in `update-docs` and `plan-view`: update-docs and `/dev-plan complete` use the `marker.py` locator, and plan-view's permissive reader is pinned against it only where both must agree, and its known divergences are listed as expected-different rows.

## Implementation Checklist

Phase 0, the retrospective over the existing plans, is not a conduct phase. It runs before sign-off, and its output is folded into Phases 2 and 3.

### Phase 1: Status that survives the marker

**Impl files:** `scripts/marker.py` and its 8 bundled copies (Claude, Codex and Pi `review-plan`; Claude and Codex `conduct`; Claude, Codex and Pi `update-docs`) plus the new hand-copied Pi conduct copy, `scripts/write-review-marker.py` and its bundled copies in the three `review-plan` mirrors, `justfile`, `plugins/skein/skills/conduct/conductor.py` and its Codex mirror, `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md`, `plugins/skein-pi/skills/conduct/SKILL.md`, `plugins/skein/skills/update-docs/SKILL.md`, `plugins/skein-codex/skills/update-docs/SKILL.md`, `plugins/skein-pi/skills/update-docs/SKILL.md`, `plugins/skein-pi/extension.ts`, `plugins/skein/skills/dev-plan/SKILL.md`, `plugins/skein-codex/skills/dev-plan/SKILL.md`, `plugins/skein-pi/skills/dev-plan/SKILL.md` (the `/dev-plan complete` gate), `plugins/skein/skills/review-plan/SKILL.md`, `plugins/skein-codex/skills/review-plan/SKILL.md`, `plugins/skein-pi/skills/review-plan/SKILL.md`, `plugins/skein/skills/dev-plan/template.md`, `plugins/skein-codex/skills/dev-plan/template.md`, `plugins/skein-pi/skills/dev-plan/references/template.md`, `scripts/lib/bundle-map.sh`, `AGENTS.md`, and the three bundled `dev-plan/scripts/marker.py` copies
**Test files:** `tests/parity/test-marker-parity.sh`, `tests/parity/test-applier-bundle-parity.sh`, `tests/plugin/test-promotion-marker.sh`, `plugins/skein/skills/conduct/tests/`, `plugins/skein-codex/skills/conduct/tests/`, `tests/auto-fix/test-review-plan-marker-write.sh`, `tests/pi/test_update_docs.py`, `tests/pi/test_plan_composition.py`, `tests/gauntlet/test-review-gates-marker.sh`, `tests/parity/test-conduct-skip-prose.sh`, new `tests/plugin/test-plan-view-locator-pin.sh` (the plan-view pin of item 1), new `tests/plugin/test-marker-mask.sh` (the acceptance tables, the frozen-plan golden and the caller checks), new `tests/plugin/test-masked-rule-prose.sh` (the per-mirror contract test), vendored read-only `tests/fixtures/marker-0.14.0/marker.py`; `tests/gauntlet/test-design-deltas.sh` is covered by the `just ci` gate, not the Test command (about 214 s)
**Test command:** `bash tests/parity/test-marker-parity.sh && ./scripts/check-sync.sh && bash tests/parity/test-applier-bundle-parity.sh && bash tests/parity/test-conduct-skip-prose.sh && bash tests/plugin/test-marker-mask.sh && bash tests/plugin/test-masked-rule-prose.sh && bash tests/plugin/test-plan-view-locator-pin.sh && bash tests/plugin/test-promotion-marker.sh && bash tests/gauntlet/test-review-gates-marker.sh && bash tests/auto-fix/test-review-plan-marker-write.sh && uv run --with pytest pytest plugins/skein/skills/conduct/tests -q && uv run --with pytest pytest plugins/skein-codex/skills/conduct/tests -q && uv run --with pytest python -m pytest tests/pi -q`
**Goal:** One masking rule across every hashing path and every harness; old-signed plans classify exactly as before.

- First, before editing `scripts/marker.py`: vendor `git show v0.14.0:scripts/marker.py` as `tests/fixtures/marker-0.14.0/marker.py`, read-only. The test asserts its blob hash is `f8d1decdedc9d2d53fe0f62d08469017843a4af8` and pins its sha256, and the ruff `extend-exclude` covers it. Generate the frozen-plan golden with it, so the golden predates the change.
- Implement the positional mask from Technical Specifications item 1 in the shared hashing path used by `write_marker`, `compute_plan_hash` and `marker_is_stale`, with an explicit unmasked function beside it. `compute_plan_hash` and `write_marker` return the masked hash; `marker_is_stale` accepts either (item 2).
- Add the public locator (masked Status and Completed line numbers) and the predicate (does the marker hold the masked hash) to `marker.py` (items 1 and 8). Make both conductors accept a stored `plan_content_hash` equal to the masked or the unmasked hash (item 2): the Claude `--resume` refresh at `conductor.py:2046` and the Codex `_state_matches_plan`.
- Apply the same mask to `signed_prefix_sha256`. Add the update-docs and `/dev-plan complete` carve-out, gated on the predicate, with the Phase 4 step 3 digest-and-restore bracket, in all three mirrors and `extension.ts` (item 8). The carve-out is all-or-nothing.
- `scripts/write-review-marker.py` warns on stderr (exit 0, marker written) for any plan with no `**Completed**:` line. It is format-blind, and `write_marker` stays permissive (item 1).
- Hand-copy the ninth `marker.py` into Pi conduct, add `dev-plan` to `BUNDLE_DOCS_SKILLS` (three more copies), add all 12 copies to `COPIES`, make the parity test enumerate `marker.py` under `plugins/` by `find`, and add its negative test (item 9). Run `just bundle-appliers` after editing `scripts/marker.py`. Update the marker-hash paragraph in `AGENTS.md` (the byte-faithful rule and the copy list, near line 243) in this phase.
- Update every skill prose that states the hash rule (conduct `SKILL.md:92`, Codex `:112`, Pi `:16-18`, review-plan, dev-plan template line 16). The contract test per mirror greps for the masked-rule sentence and, negatively, for the old byte-faithful recipe sentence.
- Golden: byte copies of real plans in each of the four states, drawn from `docs/dev_plans/[0-9]{8}-*.md` (the README and `CODEX_MIRROR_BACKLOG.md` are not plans), including at least two `missing` plans. The fixture records each file's state; the counts per state are read from the golden when it is generated, not pinned in this plan. Assert old and new `classify_marker` agree on every one, and that the vendored 0.14.0 copy returns `stale` for a masked-signed plan with a Status line.
- Fixtures: one per row of Acceptance Criteria Tables A–E, including the old-signed plan whose update-docs Status edit is deferred and still `valid`. Every negative row of Table A runs for both `**Status**:` and `**Completed**:`. The plan-view pin test covers the agree case and the listed divergences (item 1).
- Wire `test-marker-mask.sh`, `test-masked-rule-prose.sh` and `test-plan-view-locator-pin.sh` into the `plugin-tests` recipe in `justfile` (item 11). Run `just lint-scripts` before the commit.

### Phase 2: Plan format version and one status vocabulary

**Impl files:** `plugins/skein/skills/dev-plan/SKILL.md`, `plugins/skein-codex/skills/dev-plan/SKILL.md`, `plugins/skein-pi/skills/dev-plan/SKILL.md`, the three dev-plan templates (as in Phase 1), `plugins/skein/skills/plan-view/generate.py` and its Codex mirror, `plugins/skein/skills/plan-view/parser.md` and its Codex mirror, new `scripts/lib/plan-header.sh`, a new vocabulary lint script `scripts/lint-plan-vocabulary.sh`, `justfile`
**Test files:** `plugins/skein/skills/plan-view/tests/`, `plugins/skein-codex/skills/plan-view/tests/`, new `tests/plugin/test-plan-vocabulary-lint.sh` (vocabulary lint fixtures; created in this phase); the template and dev-plan prose edits are pinned by `tests/plugin/test-promotion-marker.sh`, `tests/gauntlet/test-review-gates-marker.sh`, `tests/gauntlet/test-goal-field-schema.sh`, `tests/parity/test-conduct-skip-prose.sh` and `tests/pi/test_plan_composition.py` (the Pi template must byte-equal the Codex one)
**Test command:** `uv run --with pytest pytest plugins/skein/skills/plan-view/tests -q && uv run --with pytest pytest plugins/skein-codex/skills/plan-view/tests -q && bash tests/plugin/test-plan-vocabulary-lint.sh && bash scripts/lint-plan-vocabulary.sh && bash tests/plugin/test-promotion-marker.sh && bash tests/gauntlet/test-review-gates-marker.sh && bash tests/gauntlet/test-goal-field-schema.sh && bash tests/parity/test-conduct-skip-prose.sh && uv run --with pytest python -m pytest tests/pi -q`
**Goal:** New plans carry `**Plan format**: 2` and one status vocabulary; old plans pass a legacy lexicon unchanged.

- Add `**Plan format**: N` per item 3. plan-view displays it and falls back to `1`. The lint keys its strictness on it, and `write-review-marker.py` ignores it. Expected results:

  | Case | Lint | plan-view |
  |------|------|-----------|
  | field absent | format 1, passes | shows 1 |
  | `**Plan format**: 1` | format 1, passes | shows 1 |
  | `**Plan format**: 2` | format-2 rules apply | shows 2 |
  | non-integer (`two`) | exit 1, `invalid Plan format` | shows 1 |
  | unknown higher number (`3`) | exit 1, `unknown Plan format`, fails closed | shows 3 |
  | `0` | exit 1, `unknown Plan format`, fails closed | shows 0 |
  | duplicate field in the header | exit 1, `duplicate Plan format` | shows the first value |
  | field below the marker or in the body | ignored, format 1 | shows 1 |

- Vocabulary lint per item 5, with the format-1 rule exactly as stated there (leading-word list, three forms, unmatched word reported and not failed). Fixtures per format: valid word, unknown word, table form, trailing free text, missing Status line. Build `scripts/lib/plan-header.sh`, which reads Status and `**Plan format**` and takes the bold-line line numbers from the `marker.py` locator. Interfaces, named so tests can be written alongside: `scripts/lint-plan-vocabulary.sh [plans-dir]` (default `docs/dev_plans`) exits 0 when clean, or 1 with `FAIL: <file>: <reason>` lines, and reports skipped plans as `NOTE:` lines on stderr; `scripts/lib/plan-header.sh` exposes `plan_header_field <file> status|format|completed`.
- Update the dev-plan skill's Status Values section to the format-2 vocabulary, keeping the legacy words documented as format 1.
- Add the format-2 header rules from Technical Specifications item 10 to the same lint: the Status by Completed table (one fixture per cell) and the bold-line layout only. Fixtures per rule, for both formats (format 1 passes unchanged), plus one fixture that instantiates the shipped template with `**Plan format**: 2` and passes both format-2 lints.
- Template: `## Testing Notes` and `## Acceptance Criteria` use plain bullets instead of `- [ ]`; `## Progress` is documented as the only done-source.
- Add `test-plan-vocabulary-lint.sh` and a `bash scripts/lint-plan-vocabulary.sh` line to the `plugin-tests` recipe in `justfile`, not to `lint-scripts` (item 11). Run `just lint-scripts` before the commit.

### Phase 3: Plans-index lint and retrospective improvements

**Impl files:** `scripts/lint-plan-index.sh`, `scripts/lint-plan-checklist.sh`, `justfile`, `docs/dev_plans/README.md`
**Test files:** new `tests/plugin/test-lint-plan-index.sh`, `tests/plugin/test-lint-plan-checklist.sh` and `tests/parity/test-plan-status-parity.sh` (all created in this phase)
**Test command:** `bash tests/plugin/test-lint-plan-index.sh && bash tests/plugin/test-lint-plan-checklist.sh && bash tests/parity/test-plan-status-parity.sh && bash scripts/lint-plan-index.sh && bash scripts/lint-plan-checklist.sh`
**Goal:** A plan's Status and its index row cannot disagree unnoticed, and every plan has a row.

- Build the plans-index lint from Technical Specifications item 6. It reads every plan file, in both formats. Interface: `scripts/lint-plan-index.sh [plans-dir]` (default `docs/dev_plans`) reads `README.md` in that directory and exits 0 when clean, or 1 with `FAIL: <file>: <reason>` lines; skipped plans are `NOTE:` lines on stderr. Fixtures and expected results: match (0); mismatch (1, names the plan and section); plan with no index row (1); index row with no plan file link (skipped, 0); multi-PR cell (0, the PR cell is ignored); format-1 Status with an unmatched leading word (skipped and reported, 0); format-1 plan with no Status line (skipped and reported, 0); format-2 plan with no Status line (1); `CODEX_MIRROR_BACKLOG.md` (not a plan, 0). Add the three missing index rows in the same commit.
- Add the parity test `tests/parity/test-plan-status-parity.sh`, which asserts the three relations in Technical Specifications item 6, with the named exception list (`Completed`, `Done`).
- Build `scripts/lint-plan-checklist.sh` from Technical Specifications item 10: a format-2 plan with a final Status and a `- [ ]` under `## Testing Notes`, `## Acceptance Criteria` or `## Progress` fails. Interface: `scripts/lint-plan-checklist.sh [plans-dir]`, with the same exit and output contract as the index lint. Format 1 plans are skipped, so the 22 old plans with unchecked boxes stay untouched. Fixtures: format 1 skipped, format 2 clean, format 2 with an unchecked box in each of the three sections, non-final Status skipped.
- Wire both lints and the two lint tests into `plugin-tests`, and the parity test into `parity-tests-scripts`, in `justfile` in this commit (item 11). Run `just lint-scripts` before the commit.
- The two unbuilt retrospective items stay recorded in Technical Specifications item 10; nothing is added to `## Findings`.

### Phase 4: Docs and release prep

**Impl files:** `AGENTS.md`, `CHANGELOG.md`, `README.md`, `justfile`, `plugins/skein/.claude-plugin/plugin.json`, `plugins/skein-codex/.codex-plugin/plugin.json`
**Test files:** new `tests/plugin/test-upgrade-rule-docs.sh` (created in this phase), `tests/plugin/test_manifests.sh`
**Test command:** `bash tests/plugin/test-upgrade-rule-docs.sh && bash tests/plugin/test_manifests.sh`

- State the upgrade-together rule and the minimum version in `AGENTS.md`, `README.md` and the `CHANGELOG.md` promotion (item 4): 0.15.0 for Claude and Codex, the release tag `v0.15.0` or its commit SHA for Pi, and no plan signed from a Pi local checkout of this branch before the release.
- `test-upgrade-rule-docs.sh` greps `AGENTS.md`, `README.md` and `CHANGELOG.md` for the upgrade-together sentence and the minimum version, and greps `AGENTS.md` for the masked-rule sentence and, negatively, for the old byte-faithful-only recipe sentence and the old copy count. Add it to `plugin-tests` in `justfile`.
- Bump both plugin manifests to 0.15.0.
- The tag and GitHub release run after merge, on `main`, through `skein:release` (`AGENTS.md`, "Cutting a release"). They are not a checklist step.

### Post-merge steps for this plan's own Status (not a conduct phase)

Order matters: the index lint pins this plan's Status to its index section, and a session opened before the upgrade would sign with the 0.14.0 writer.

1. Merge the PR with a regular merge.
2. Run `/release 0.15.0` on `main`.
3. Upgrade all three harness plugins to 0.15.0 or later (Pi: re-pin to `@v0.15.0`), then restart each harness process, because only a restart makes a harness resolve the new plugin text.
4. Create the follow-up branch.
5. Re-sign this plan with `/review-plan`. Run the `marker.py` predicate on it and require "masked".
6. Change `**Status**`, `**Completed**` and this plan's index row (Planned to Shipped) in one commit. Run `classify_marker` and require `valid`, then run `just ci`.

## Acceptance Criteria

- Table A holds: each row has one fixture, and `classify_marker` returns the stated state under both signing rules. Every fixture contains a `**Status**:` line and a header `**Completed**:` line (rows whose Status form is not maskable keep the Completed line), and the test asserts the masked and unmasked hashes differ, otherwise the row proves nothing. Each negative row runs for both fields.
- Table B holds: each writer and refresh assertion has one fixture. Rows 8 and 9 assert the predicate, the locator and the per-mirror prose grep, not model behaviour.
- Table C holds: `signed_prefix_sha256` is equal or differs as stated.
- Table D holds: every caller of `compute_plan_hash`, `marker_is_stale`, `write_marker`, `classify_marker` and `signed_prefix_sha256` returns its stated result, and the conduct preflight accepts an old-signed plan. Both conductors' call sites are listed in Table D; at implementation a grep for the imported names (`compute_plan_hash`, `marker_is_stale`, `read_marker`, `write_marker`; not `marker\.`, which matches nothing) confirms none is missing.
- Table E holds: the locator and predicate return the stated results.
- Frozen byte copies of real plans in all four states (valid, stale, placeholder, missing) classify identically under the vendored 0.14.0 `marker.py` and the new one, and the golden records each file's state (counts are read from it, not pinned here).
- All 12 `marker.py` copies are byte-identical to `scripts/marker.py` and are listed in `COPIES`. The parity test fails if a `marker.py` under `plugins/` is missing from `COPIES`, and a negative test proves it.
- `scripts/lint-plan-vocabulary.sh` exits 0 on the current tree with no Status line edited. The plans-index lint passes on the current tree after the three missing rows are added: it reads every plan, a format-1 Status with an unmatched leading word (such as `20260422-feature-conduct-skill.md`) is skipped and reported, and `CODEX_MIRROR_BACKLOG.md` needs no row. A format-2 plan with an out-of-vocabulary Status fails the vocabulary lint. The parity test holds the three relations of item 6, with its named exception list.
- The item 10 checks (the format-2 rules in `lint-plan-vocabulary.sh`, and `lint-plan-checklist.sh`) skip format 1 plans; the index lint does not. A format-2 plan with a final Status and an unchecked box under Testing Notes, Acceptance Criteria or Progress, a missing or empty `**Completed**:`, or a Completed date on a non-final Status fails (the Status by Completed table of item 10 holds, one fixture per cell).
- Every new lint and test runs in a `justfile` recipe, so `just ci` fails if one fails. `just ci` is green, run backgrounded at the Phase 4 final-phase gate and at the push gate.

Table A: `classify_marker` after an edit. Every negative row (second header line, fenced line, body line, `**Status:**` or `**Completed:**` form, table row, indented line) runs for both fields.

| Edit after signing | Signed under the old rule | Signed under the masked rule |
|--------------------|---------------------------|------------------------------|
| None | valid | valid |
| No marker in the plan | missing | missing |
| Placeholder-only plan (no real marker) | placeholder | placeholder |
| Status value (first unfenced header `**Status**:` line) | stale until re-signed | valid |
| Completed value, line present at sign time | stale until re-signed | valid |
| Status and Completed values both edited in one edit | stale until re-signed | valid |
| Placeholder `YYYY-MM-DD (fill when done)` replaced by a date | stale until re-signed | valid |
| Text added on the Status line (smuggled text) | stale until re-signed | valid (the value is unsigned by design) |
| `**Status**:x`, no space, value edited | stale until re-signed | valid |
| Plan with no `## ` heading above the marker, Status value edited | stale until re-signed | valid |
| CRLF plan, Status value edited, terminator unchanged | stale until re-signed | valid |
| Status line terminator changed from LF to CRLF | stale | stale |
| Completed line added after sign-off | stale | stale |
| Completed line deleted | stale | stale |
| Status line deleted | stale | stale |
| Second header `**Status**:` line edited | stale | stale |
| Fenced `**Status**:` line inside the header, before the real one, edited | stale | stale |
| Same fenced line present, real `**Status**:` line edited | stale until re-signed | valid |
| `**Status**:` line in the body edited | stale | stale |
| Fenced `**Status**:` line in the body edited | stale | stale |
| `**Status:**` form edited | stale | stale |
| Table-row Status edited | stale | stale |
| Table-Status plan, `**Status**:` line in the body edited | stale | stale |
| Indented or list-item `- **Status**: x` line edited | stale | stale |
| Contract edit above the marker | stale | stale |

Table B: writer and refresh assertions.

| Case | Assertion |
|------|-----------|
| Re-sign of an old-signed plan that has a `**Status**:` line | recorded hash equals the masked hash and differs from the unmasked hash; `read_marker` changes; `classify_marker` is `valid` |
| Write-then-classify on a fresh plan | `valid` |
| Conduct `--resume` after a contract edit | marker refreshed, `state.plan_content_hash` equals `compute_plan_hash`, the run continues |
| Re-sign or `--resume` refresh of a plan with no `**Completed**:` line | succeeds (`write_marker` is permissive), `classify_marker` is `valid` |
| `write-review-marker.py`, no `**Completed**:` line, any format | warning on stderr, exit 0, marker written |
| Vendored 0.14.0 `marker.py` on a masked-signed plan with a Status line | `stale` (accepted by item 4) |
| update-docs or `/dev-plan complete` on an old-signed plan | predicate false, so the edit is deferred; `classify_marker` stays `valid`; each mirror's prose holds the defer sentence |
| update-docs or `/dev-plan complete` on a masked-signed plan | predicate true and the locator returns both lines; editing those values keeps `classify_marker` `valid` and the digest equal; each mirror's prose holds the restore sentence |
| Conduct with a stored 0.14.0 unmasked `plan_content_hash` (Claude `--resume` at `:2046`; Codex without `--resume`, `_state_matches_plan`) | state accepted, run continues, no `preflight_fail` |

Table C: `signed_prefix_sha256` before and after an edit.

| Edit | Digest |
|------|--------|
| Status value | equal |
| Completed value | equal |
| Both values edited in one edit | equal |
| Completed line added | differs |
| Contract edit | differs |
| Marker date rewritten, same hash | differs |
| `**Status:**` form or table-row Status edit | differs |

Table D: callers.

| Caller | Expected result |
|--------|-----------------|
| `conductor.py:482` `marker_is_stale` | old-signed valid; masked-signed valid; masked-signed after a Status edit valid; after a contract edit stale and handed back |
| `conductor.py:495` `write_marker` on `--resume` | refresh writes the masked hash, state continues |
| Claude `conductor.py:815`, `:841` `compute_plan_hash` (state init) | the masked hash is recorded in new state |
| Claude `conductor.py:2046` `--resume` state refresh | a stored 0.14.0 unmasked hash is accepted; state continues |
| Codex `conductor.py:358`, `:362` `marker_is_stale`, `write_marker` | same as the Claude `:482` and `:495` rows |
| Codex `conductor.py:1928`, `:1949`, `:1961` `compute_plan_hash`, and `_state_matches_plan` (`:661`) | a stored unmasked hash matches; no `preflight_fail` on an in-flight state |
| `plugins/skein/skills/review-gauntlet/lib/write-design-deltas.sh:433` `compute_plan_hash` | the masked hash for a masked-signed plan, identical across a Status edit (Codex mirror too) |
| `scripts/write-review-marker.py:56` `write_marker` | Table B |
| `update-docs/SKILL.md:325` `classify_marker` | Table A |
| update-docs Step 7 `signed_prefix_sha256` | Table C |

Table E: locator and predicate.

| Plan | Locator (Status, Completed) | Predicate |
|------|-----------------------------|-----------|
| masked-signed, both lines present | both line numbers | true |
| masked-signed, no `**Completed**:` line | (Status line, `None`) | true |
| old-signed, Status line present | line numbers | false |
| table-row Status, no `**Completed**:` line (masked and unmasked hashes equal) | (`None`, `None`) | true |
| stale marker | line numbers | false |
| placeholder-only plan | line numbers | false |
| no marker | line numbers | false |

<!-- reviewed: 2026-12-05 @ 44a7261e70c467f9db094fce1f61460e4d9d52ad -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [x] Phase 1: Status that survives the marker
- [x] Phase 2: Plan format version and one status vocabulary
- [x] Phase 3: Plans-index lint and retrospective improvements
- [x] Phase 4: Docs and release prep

## Findings

- 2026-12-04: `/skein:grill` resolved the three open decisions (all accepted as recommended). `/review-plan` run `20261204T084553` reported 47 findings (2 Critical, 31 Important, 14 Minor, 7 of them Contradictions). Nine further decisions were resolved with the maintainer and woven above. The Architecture & Call Flow draft was confirmed and written, and the Phase 0 retrospective was run and folded into Technical Specifications item 10 and Phases 2-3. A second `/review-plan` (run `20261204T195834`) reported 50 findings (2 Critical, 33 Important, 15 Minor, 11 Contradictions); eight further decisions were resolved with the maintainer and woven above, and the standard findings (counts, citations, tables, test commands, wiring) were fixed. A third `/review-plan` (run `20261205T003753`) reported 42 findings after reconciliation (1 Critical, 22 Important, 19 Minor, 7 Contradictions). Six decisions were grilled and woven above (dev-plan `marker.py` seam, format-blind writer, hand-run Phases 1–2 under the mirror rule, plan-view pin, rollout steps, lint wiring), and the standard findings were fixed. Still open: re-run `/review-plan` before sign-off.
- 2026-12-04: retrospective counts (50 plans scanned, 48 with a final Status): 22 finished plans carry about 300 unchecked boxes (mostly Testing Notes; the per-section counts did not sum consistently and are not kept); 23 finished plans have no `**Completed**` line; 36 plans have a `## Progress` section (a later `grep -lE '^## Progress'`; the earlier count of 26 was low); 9 have a Review Waivers section. Unknown: whether any unchecked Testing Notes or Acceptance box is a real leftover (most plans give no evidence; `20261201-feature-ci-restructure.md` looks like old convention), which phases never ran, and plan-versus-code drift (the code was not checked).
- 2026-12-04: this plan's own Status line is left untouched until a released plugin re-signs the plan under the masked rule.
- 2026-12-04: two existing tests fail on HEAD and run in no `justfile` recipe: `tests/auto-fix/test-review-plan-conduct-preflight.sh` (6 of 7 fail: it expects an installed `.claude/skills/conduct` and `.codex/skills/conduct`) and `tests/auto-fix/test-marker-refresh-post-phase5.sh` (1 of 3 fails on a hash mismatch). They are not fixed by this plan and are not in any phase's Test files; a separate chore should repair or delete them.
- 2026-12-05 branch review correction to items 1 and 8: the lifecycle mask uses the same logical lines as the marker and phase parsers, preserving every terminator. Both header fields are required for the ordinary lifecycle edit. Add or convert any missing or unmaskable field before re-signing. Decision Promotion passes `mask_lifecycle=False` to preserve the full-prefix guarantee from the [decision records plan](20261122-feature-decision-records.md#findings). See the [marker regression](../../tests/plugin/marker_mask_check.py) and [promotion checks](../../tests/plugin/test-promotion-marker.sh).
