# Task: skein:release — preflight mode and Step 4 manifest gate

**Status**: In Progress
**Component**: meta
**Plan format**: 2
**Assigned to**: Claude (Codex mirror, lib scripts and Codex-pinning tests via `codex:rescue`)
**Priority**: Medium
**Branch**: feature/release-preflight
**Created**: 2026-12-06
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: none

## Objective

Add a read-only `/release preflight X.Y.Z` mode to `skein:release` that reports, before a release is cut, whether the CHANGELOG section exists, the version manifests are bumped, a tracked lockfile shows unrelated churn, and the notes are an acceptable size. Also make the manifest check a hard stop inside Single-Version Mode's Step 4 New-tag branch, so a new tag is never created on an un-bumped commit.

## Context

The insights report flagged "release stalled on missing CHANGELOG / manifest versions" as recurring friction. Today the skill finds a missing `## [X.Y.Z]` section only at Step 1, and nothing checks the manifests: AGENTS.md "Cutting a release" step 2 is manual, and the only automated look at either `version` is `tests/plugin/test-upgrade-rule-docs.sh:62-63`, a hard-coded `0.15.0` literal, not a drift check. The sync-computer repo's note (`docs/dev_plans/20261204-chore-claude-md-zsh-pitfalls.md:25`, "Skein-owned, not implemented here", "File these against skein") says its `/prep-release` belongs in `skein:release`. That note names no skill and no checks: the placement (a mode of `release`, not a new skill) and the check list are decisions made in the conversation that produced this plan.

The `--notes-file` and `uv.lock` parts of the original request collide with the skill and the repo (Step 6 binds `--notes "$NOTES_BYTES"` from a locked payload; skein tracks no `uv.lock`). They were resolved in grill, below.

## Requirements

### Decisions (grilled, 1-8 accepted 2026-12-06; 9 added during Phase 2)

1. **Gate position and run kinds.** `/release preflight X.Y.Z` is standalone with its own bootstrap sentence (like Audit Mode): it reads `CHANGELOG.md` from the working tree (Step 1's contract) and manifests and lockfile from the HEAD commit, which the SKILL.md resolves once and passes as `--head-sha`. It runs on any checkout, a feature branch included; uncommitted changes are not seen and the row detail says so. In Single-Version Mode there is no gate "before Step 1b": Step 1's existing missing/empty-section stop is unchanged, and manifest-versions is a hard stop inside Step 4's New-tag branch, after the live-tip check, reading manifests at the confirmed target SHA. Re-sync, local-only-tag and historical-SHA runs never see it. In standalone mode, manifest-versions reports `skip` when `vX.Y.Z` already exists locally.
2. **Manifest rule.** Convention-based discovery over tracked paths at the target commit: `.claude-plugin/plugin.json`, `plugins/*/.claude-plugin/plugin.json`, `plugins/*/.codex-plugin/plugin.json`, and root `package.json` only when it has a `version` key. Every discovered manifest must have `version` equal to X.Y.Z (exact string, no `v`) and the manifests must agree; none found is `skip`; malformed JSON or a non-string `version` is `fail`. Bytes come from the committed object via `RELEASE_GIT`. `RELEASE_JQ` is resolved only when a manifest is discovered; a discovered manifest with no usable jq is exit `2`. `pyproject.toml` is out of scope. skein's own "both plugin manifests must exist" rule is a repo test under `tests/plugin`, not script logic.
3. **Lockfile check.** Standalone mode only; advisory `warn`, never `fail`; applies only when a tracked `uv.lock` exists. Rule: `uv.lock` changed between PREV and the target commit while `pyproject.toml` did not. PREV is the highest SemVer local tag below X.Y.Z (through `RELEASE_GIT`), shown as "local tag, unverified against origin". No PREV or no tracked `uv.lock` is `skip`. skein always reports `skip`. Single-Version Mode does not run it.
4. **Report-only.** Preflight never writes a file. A missing or empty section is `fail` with a detail naming `/update-docs`, the skill's named owner of the CHANGELOG shape. No draft is produced.
5. **`--notes-file` and refspecs.** Steps 5 and 6 are unchanged (`--notes "$NOTES_BYTES"` stays, with its pin at `tests/parity/test_release_skill_contract.py:961`). Preflight prints no `gh` or `git` mutation commands. The braced-refspec rule is a pin: no unbraced `$var:refs/...` in the preflight regions, `references/preflight.md`, the script or the Pi prose; any refspec shown uses `"${sha}:refs/tags/v${ver}"`.
6. **CHANGELOG extraction reuse.** Move `section_exact`, `section_tolerant`, `section_publishable` and what they need, verbatim, from `resolve-template-marker.sh` into `release-common.sh`; `resolve-template-marker.sh` sources them; `release-preflight.sh` calls the same functions. Proof: every existing `tests/release` suite and golden passes unchanged before and after the move, and a differential test shows preflight's changelog-section verdict equals the `resync-gate` verdict on the same fixtures.
7. **notes-size.** The script does not run the editorial checker. It emits the filtered section bytes (exclusions applied, compare-shaped lines dropped) and reports notes-size as `deferred`. In Preflight Mode, SKILL.md runs the existing Step 3 editorial transport unchanged over those bytes and labels the result "lower bound: summary, trailer and marker are added in Step 3; Step 4 stays the authoritative size verdict". Always advisory (`warn`); an unavailable checker shows the existing text `Editorial preflight unavailable`. Single-Version Mode does not repeat it.
8. **Target argument.** `/release preflight` requires an explicit strict-SemVer `X.Y.Z` (Step 1 item 2's regex). `latest` or no argument is a usage error (exit `1`). Single-Version Mode keeps its `latest` behaviour.
9. **PATH rule (grilled during Phase 2).** Decision 6's verbatim helpers need `awk`, `cmp`, `tr` and `mktemp`, so the read-only and `gh`-free tests run under a fixed minimal `PATH` (coreutils plus `awk`) with a deny-shim for `gh`, not `PATH=/definitely-missing`. Rewriting the helpers Bash-only and pinning `awk`/`cmp`/`tr` were considered and not taken.
   `RELEASE_JQ` is resolved lazily when a version manifest is discovered or the target commit holds a `.release-template.json` (needed to validate the template and apply `excluded_sections`, exactly as `resync-gate` does); an untemplated repo with no manifest needs no jq.

### Checks and output contract

Four runtime checks, in this order: `changelog-section`, `manifest-versions`, `lockfile-churn`, `notes-size`. Each row is `{check, status, detail}` with `status` in `ok | fail | warn | skip | deferred`. A fifth property, command shape (Decision 5), is a test pin, not a row.

- Argv: `--site <preflight|step4-manifest> --repo <path> --head-sha <40-hex> --version <X.Y.Z>`; `preflight` also takes `--changelog <path>`. `--head-sha` is mandatory and never self-resolved (as `resolve-template-marker.sh`). The `step4-manifest` site runs manifest-versions alone against the confirmed SHA.
- Output: one JSON object through `release_emit` (keys `case, decision, exit_code, failed_gate, rows, script, site`), rows built with `release_json_escape` so jq is not needed to emit them. `failed_gate` is the first failing check name. Exit `0` for any mix of `ok`/`warn`/`skip`/`deferred`, `1` for any `fail` or a usage error, `2` for an environment failure (bad pinned exe, discovered manifest with no usable jq).
- Expected JSON lives under `tests/release/fixtures/preflight/`, outside `tests/release/golden/`, so the frozen golden `row_keys` (`note, prev, status, version`) are untouched.
- Pinned executables: `RELEASE_GIT` always; `RELEASE_JQ` lazily (Decision 2). `gh` is never used.
- The reused section helpers launch `awk`, `cmp`, `tr` and `mktemp` from `PATH`, as `resolve-template-marker.sh` does today (Decision 9). The script itself launches only `RELEASE_GIT` and, lazily, `RELEASE_JQ`.

### Constraints

- Claude and Codex mirrors keep their path anchors (`${CLAUDE_PLUGIN_ROOT}` vs `${SKILL_DIR:?}`); lib scripts are byte-identical. Codex half is authored first via `codex:rescue` and left uncommitted; the Claude copy and all registrations land in the same commit, with `RELEASE_LAGGING_MIRROR_OK` unset (that window is closed: `test_release_lagging_window_is_closed`).
- The mode is user-invoked: it inherits `disable-model-invocation: true` on Claude and Pi. Codex follows its documented divergence (Codex `SKILL.md:7`); Phase 2 verifies one Codex launch through the executable-policy adapter.
- `just ci` passes for every commit. Never push, never touch `main`.

## Review Focus

- Gate position: the manifest stop lives only in Step 4's New-tag branch; no run kind other than a new tag can be stopped by it.
- Behaviour-preserving move of the section helpers (Decision 6): goldens and `resync-gate` unchanged.
- Preflight rows vs the frozen golden schema; expected JSON outside `golden/`.
- Read-only and `gh`-free contract is tested, not asserted.
- Mirror parity machinery: call-site table (two sites), `preflight.md` byte comparison, region-length baseline, `argument-hint` pin, lib registration.
- Generic target repos: absence of manifests or a lockfile is `skip`, never a failure.

## Architecture & Call Flow

Component graph: the standalone mode and the Step 4 gate share one script and one set of helpers.

```mermaid
graph LR
    U["User"] -->|"/release preflight X.Y.Z"| S["SKILL.md (model-run prose)"]
    U -->|"/release X.Y.Z"| S
    S -->|"launch, pinned exes"| P["lib/release-preflight.sh"]
    P -->|"sources"| C["lib/release-common.sh (section helpers, release_emit)"]
    R["lib/resolve-template-marker.sh"] -->|"sources"| C
    S -->|"launch (Step 3 transport)"| E["lib/editorial-preflight.sh"]
    P -->|"git cat-file / tag list"| G["Git repo at --head-sha"]
```

Trigger order for the standalone mode, then the Step 4 gate:

```mermaid
sequenceDiagram
    participant U as User
    participant S as SKILL.md
    participant P as release-preflight.sh
    participant E as editorial-preflight.sh
    U->>S: /release preflight X.Y.Z
    S->>S: validate X.Y.Z, bootstrap pinned exes, resolve HEAD once
    S->>P: --site preflight --head-sha --version --changelog
    P-->>S: JSON rows, section bytes, exit 0/1/2
    S->>E: section bytes (Step 3 transport)
    E-->>S: lower-bound size metadata
    S-->>U: report (read-only)
    Note over U,S: later, /release X.Y.Z reaches Step 4 New-tag branch
    S->>P: --site step4-manifest --head-sha (confirmed SHA)
    P-->>S: exit 0 continue, 1 or 2 stop before confirmation
```

Context lifecycle:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | `/release preflight X.Y.Z` | version argument, repo | nothing persisted | after SemVer validation |
| 2 | bootstrap | pinned exe paths, HEAD SHA | shell variables, same Bash call | after HEAD resolved |
| 3 | script launch | CHANGELOG bytes, manifest blobs, tag list | read-only; stdout JSON only | after JSON returned |
| 4 | editorial transport | filtered section bytes | locked temp files, cleaned per Step 5 contract | after canonical metadata read |
| 5 | Step 4 gate (new tag only) | confirmed target SHA | exit code only | before the Step 4 confirmation |

## Implementation Checklist

Precondition: this plan and its `docs/dev_plans/README.md` row are committed together on `feature/release-preflight` before Phase 1 (`lint-plan-index.sh` runs in `just ci`). Every phase commit carries both mirrors, all registrations and a green `just ci`.

### Phase 1: Move the section helpers into `release-common.sh` (behaviour-preserving)

**Impl files:** `plugins/skein-codex/skills/release/lib/release-common.sh, plugins/skein-codex/skills/release/lib/resolve-template-marker.sh, plugins/skein/skills/release/lib/release-common.sh, plugins/skein/skills/release/lib/resolve-template-marker.sh`
**Test files:** `tests/release/test-scripts.sh, tests/release/test-presence-differential.sh, tests/release/test-a2-a25-contract.sh`
**Test command:** `bash tests/release/test-lib.sh && bash tests/release/test-scripts.sh && bash tests/release/test-a2-a25-contract.sh && bash tests/release/test-presence-differential.sh && bash tests/parity/test-applier-bundle-parity.sh`
**Validation cmd:** `just ci`
**Goal:** The section-extraction functions have one definition in `release-common.sh`, and every existing release golden and contract test passes unchanged.

- Author the Codex half via `codex:rescue` (run its tests with `RELEASE_LIB_DIR` pointed at the Codex lib), uncommitted; then copy byte-identical to the Claude mirror.
- Move `section_exact`, `section_tolerant`, `section_publishable` and their private helpers; `resolve-template-marker.sh` sources them. No golden edits; a golden diff is a failed phase.
- Fresh-thread `codex:rescue` self-review of the move.

### Phase 2: `release-preflight.sh`, fixtures, tests and registrations

**Impl files:** `plugins/skein-codex/skills/release/lib/release-preflight.sh, plugins/skein/skills/release/lib/release-preflight.sh, tests/parity/test-applier-bundle-parity.sh, justfile, tests/ci/fixtures/timings.txt, tests/ci/fixtures/pre-split-parity-tests.txt`
**Test files:** `tests/release/test-release-preflight.sh, tests/release/lib.sh, tests/release/test-lib.sh, tests/release/fixtures/preflight/*`
**Test command:** `bash tests/release/test-release-preflight.sh && bash tests/release/test-lib.sh && bash tests/release/test-scripts.sh && bash tests/parity/test-applier-bundle-parity.sh && bash scripts/check-ci-coverage.sh`
**Validation cmd:** `just ci`
**Goal:** The script's verdicts are a pure function of injected inputs, the checks never write or launch anything unpinned, and the `section` verdict equals `resync-gate`'s.

- Add an opt-in builder function (for example `release_build_preflight_repo`) with manifests, tags and an optional `uv.lock`; leave `release_build_repo` and the recorded SHAs in `test-lib.sh` untouched; add the new fixture names to `test-lib.sh`'s list.
- Cases: ok; missing, empty, en-dash, spaces-in-brackets, CRLF, compare-only, NUL, invalid-UTF-8, four-space-indent and link-heading sections; section emptied by `excluded_sections`; invalid template; manifests: both absent, one absent, one behind, disagreeing, malformed JSON, `version` missing / non-string / empty / `v`-prefixed / duplicated key, symlink, worktree-only bump (not seen), tag already exists (skip); lockfile: untracked, unchanged, changed with `pyproject.toml` changed (ok), changed alone (warn), no PREV, non-ancestor PREV; arguments: no argument, `latest`, `01.2.3`, `1.2.3-rc.1`, `v1.2.3`, `1.2`, quote and backslash; env: `RELEASE_GIT` unset / relative / missing / non-executable / symlink, `RELEASE_JQ` the same, jq absent with and without a discovered manifest.
- Read-only and `gh`-free: every case runs under `env -i` with a fixed minimal `PATH` and a `gh` deny-shim (Decision 9) and snapshots `git status --porcelain`, HEAD, `git for-each-ref` and file hashes before and after.
- Differential test against `resync-gate` (model: `test-presence-differential.sh`); one mutation per check to prove the test can fail; honour `RELEASE_LIB_DIR`.
- Register: `RELEASE_LIB_PARITY_FILES` (`tests/parity/test-applier-bundle-parity.sh:471`), `justfile` `parity-tests-release` and `release-script-tests`, `timings.txt`, `pre-split-parity-tests.txt`.
- Codex half first via `codex:rescue`, then the byte-identical Claude copy.

### Phase 3: SKILL.md mirrors, reference and parity machinery

**Impl files:** `plugins/skein-codex/skills/release/SKILL.md, plugins/skein/skills/release/SKILL.md, plugins/skein-codex/skills/release/references/preflight.md, plugins/skein/skills/release/references/preflight.md, scripts/check-prompt-parity.sh, tests/parity/.release-region-length-baseline.tsv`
**Test files:** `tests/parity/test_release_skill_contract.py, tests/parity/test-prompt-parity-extended.sh, tests/parity/test-release-lagging-mirror.sh`
**Test command:** `bash scripts/check-prompt-parity.sh && bash tests/parity/test-applier-bundle-parity.sh && bash tests/parity/test-prompt-parity-extended.sh && bash tests/parity/test-release-lagging-mirror.sh && uv run --with pytest pytest tests/parity/test_release_skill_contract.py -q`
**Validation cmd:** `just ci`
**Goal:** `/release preflight` and the Step 4 manifest stop call the script through each mirror's own anchor, at the positions Decision 1 fixes, with the detail in an on-demand reference.

- SKILL.md: `argument-hint` and description edits (all mirrors; update the pin at `test_release_skill_contract.py:443`), a Usage line, a `Preflight Mode` section with its own `<!-- skein:... -->` anchor and a standalone bootstrap sentence, and a manifest stop in Step 4's New-tag branch after the live-tip check with its own anchor. Use one distinct term, "release preflight", for the new mode (the file already says "editorial preflight").
- Call sites: two `RELEASE_CALL_SITES` entries (`preflight`, `step4-manifest`) with `release_call_script` arms and the args case in `scripts/check-prompt-parity.sh` (~lines 305-337); each generated line appears exactly once per mirror.
- `references/preflight.md`: add it to the byte-comparison loop (`check-prompt-parity.sh:835`); no `ref-` anchors, so prose pins read the file directly; no path anchor in it.
- Region-length baseline: append rows for the new anchors with a rationale; keep every existing region within tolerance.
- Pins in `test_release_skill_contract.py`, both mirrors: the Step 4 manifest stop sits inside the New-tag branch, after the live-tip check and before confirmation; it stops on exit `1` and `2`; Preflight Mode refuses `latest` and no argument; the standalone mode writes nothing and prints no `gh`/`git` mutation command; no `--notes-file` and no unbraced `$var:refs/` inside the preflight regions and the reference (with a negative self-test); Step 6 is unchanged.
- Verify one Codex launch of `release-preflight.sh` through `executable_policy.py`.
- Codex SKILL.md and reference first via `codex:rescue`, then Claude aligned in the same commit.

### Phase 4: Pi prose

**Impl files:** `plugins/skein-pi/skills/release/SKILL.md`
**Test files:** `tests/pi/test_orchestration_routes.py, tests/pi/test_package.py`
**Test command:** `uv run --with pytest pytest tests/pi -q`
**Validation cmd:** `just ci`
**Goal:** Pi states the same four checks, the same stop rule and the report-only rule as prose, with no scripts and no measured counts.

- Add a `preflight` mode to `## Modes`, its `argument-hint`, and the report contract; pins beside `test_release_valid_body_contract_matches_the_claude_codex_mirrors`, respecting `test_release_editorial_policy_is_advisory_without_fake_measurement` (no counts on Pi); extend the `("release","audit")` mode inventory in `tests/pi/test_package.py`.

### Phase 5: Docs, changelog and repo pins

**Impl files:** `AGENTS.md, README.md, CHANGELOG.md, docs/dev_plans/README.md, site/graph.json`
**Test files:** `tests/plugin/test-release-manifests.sh, tests/plugin/test-upgrade-rule-docs.sh`
**Test command:** `bash tests/plugin/test-release-manifests.sh && just plugin-tests && just site-tests`
**Validation cmd:** `just ci`
**Goal:** Every doc that lists release modes, lib scripts or the "Cutting a release" steps names the preflight, and skein's both-manifests-equal rule is a repo test.

- New repo test: both skein plugin manifests exist, carry a `version`, and are equal; `tests/plugin/test-upgrade-rule-docs.sh:62-63` stays as is.
- AGENTS.md: Commands (`release-script-tests`), lib script list (~line 101, including `release-preflight.sh` and the helpers now in `release-common.sh`), "Cutting a release" (run `/release preflight X.Y.Z` before step 5). README release section; `[Unreleased]` CHANGELOG entry; `site/graph.json` release node detail text; plan README row moved with the Status change.
- A grep-style pin that each named doc mentions the preflight.

## Technical Specifications

### Files to Modify
- `plugins/{skein,skein-codex}/skills/release/lib/release-common.sh`, `.../lib/resolve-template-marker.sh` — section helpers move (Phase 1).
- `plugins/{skein,skein-codex}/skills/release/SKILL.md`, `plugins/skein-pi/skills/release/SKILL.md` — mode, Step 4 stop, frontmatter hints.
- `tests/parity/test-applier-bundle-parity.sh` (line 471), `scripts/check-prompt-parity.sh` (call sites ~305-337, references loop ~835), `tests/parity/.release-region-length-baseline.tsv`, `tests/parity/test_release_skill_contract.py` (line 443 and new pins), `tests/parity/test-prompt-parity-extended.sh`, `justfile` (lines 82, 432), `tests/ci/fixtures/timings.txt` (line 62), `tests/ci/fixtures/pre-split-parity-tests.txt` (line 35), `tests/release/lib.sh`, `tests/release/test-lib.sh`, `tests/pi/test_orchestration_routes.py`, `tests/pi/test_package.py`.
- `AGENTS.md`, `README.md`, `CHANGELOG.md`, `docs/dev_plans/README.md`, `site/graph.json`.

### New Files to Create
- `plugins/{skein,skein-codex}/skills/release/lib/release-preflight.sh` — byte-identical; Bash builtins plus pinned git, jq lazily.
- `plugins/{skein,skein-codex}/skills/release/references/preflight.md` — mode detail, loaded on demand.
- `tests/release/test-release-preflight.sh`, `tests/release/fixtures/preflight/`, `tests/plugin/test-release-manifests.sh`.

### Architecture Decisions
- Mode of `release`, not a separate skill (grilled in conversation): shares the CHANGELOG helpers, `release-common.sh` and the mirror parity machinery; adds no site, install or graph surface.
- Model invocation (grilled 2026-12-06, user chose to keep it a mode): the mode is user-invoked only, so Claude cannot run "are the artifacts in line with the upcoming release?" unprompted. Considered and not taken: a separate model-invocable `skein:release-preflight` skill (needs a `bundle-map.sh` group, a third-mirror skill, site and README rows) and dropping `disable-model-invocation` on all of `release`. Revisit as a follow-up if unprompted runs prove wanted.
- One script, two sites (`preflight`, `step4-manifest`); logic in the lib script, prose in a reference.
- Decisions 1-8 above are the grilled design.

### Dependencies
- Pinned `git` (`RELEASE_GIT`) always, `jq` (`RELEASE_JQ`) only when a manifest is discovered; no `gh`; no new packages.

### Verified codebase facts (as of create, HEAD c2b75935)
- Release skill: Claude `SKILL.md` 485 lines (Step 1 at 49, Step 1b 66, Step 3 142, editorial preflight 183, Step 4 194, Step 6 253, Audit 320); Codex 488; Pi 150 with no `lib/`.
- Both `lib/` dirs hold `editorial-preflight.sh, read-release-template.sh, release-common.sh, resolve-template-marker.sh`, byte-identical; `references/` holds `audit-inference.md, template-subsystem.md`.
- Section helpers live at `resolve-template-marker.sh:559-748` (`section_exact` 577, `section_tolerant` 591, `section_publishable` 741); the file parses argv and exits at top level.
- Both manifests are `0.15.0` (line 3); marketplaces and root `package.json` carry no `version`. `uv.lock`, `pyproject.toml`, `requirements*` are not tracked.
- Step 6 uses `--title "$TITLE_BYTES" --notes "$NOTES_BYTES"`; `--notes-file` is absent from the skill dirs and appears in `test_release_skill_contract.py:427,433` as an unsafe fixture. Step 5's refspec is `<confirmed-push-source-sha>:refs/tags/vX.Y.Z` with a literal SHA.
- Golden schema keys are frozen (`case, decision, exit_code, failed_gate, rows, script, site`; `row_keys` note/prev/status/version, enforced on every golden by `test-golden-schema.sh:16-20`).
- `RELEASE_LAGGING_MIRROR_OK` is a closed window (`test_release_skill_contract.py:4883-4897`); each generated call line must appear exactly once per mirror (`check-prompt-parity.sh:637-652`); the references loop compares two named files only (`:835`).
- Tag `v0.15.0` exists; `CHANGELOG.md` line 5 `## [Unreleased]` is empty.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| Section helpers in `release-common.sh` | Phase 1 | Phase 2 (`release-preflight.sh`), `resolve-template-marker.sh` | Verdicts identical to before the move; goldens unchanged |
| Script argv, JSON rows, exit codes | Phase 2 | Phase 3 (SKILL.md call sites) | `--site`/`--repo`/`--head-sha`/`--version`; rows `{check,status,detail}`; exit `0`/`1`/`2`; `failed_gate` is the first failing check |
| Section bytes for the size check | Phase 2 (emitted by script) | Phase 3 (Step 3 editorial transport) | Filtered section only; result labelled a lower bound |
| Call-site table and region baseline | Phase 3 (`check-prompt-parity.sh`, baseline) | Phase 3 SKILL.md prose | Placeholder text and per-mirror anchor match; each line once per mirror; regions within tolerance |
| Lib registration | Phase 2 (`RELEASE_LIB_PARITY_FILES`, `justfile`, fixtures) | Phase 3 | New basename registered in the same commit |
| Check names and stop rule | Phase 3 (reference) | Phase 4 (Pi prose) | Same four checks, same stop rule, report-only |

## Testing Notes

### Test Approach
- Shell suite over fixture repos from an opt-in builder, with expected JSON outside `golden/`, negative cases, one mutation per check, a differential test against `resync-gate`, and a read-only/`gh`-free snapshot harness.
- Parity, region-length and prompt-contract suites for the mirrors; Pi prose pins; a repo test for skein's manifests; a docs-mention pin.
- `just ci` (backgrounded, with a Monitor) before every commit.

### Test Results
- (fill during implementation)

### Edge Cases Tested
- (fill during implementation)

## Acceptance Criteria

- `/release preflight X.Y.Z` on a tree with a missing section, a behind manifest and a lockfile with unrelated churn reports `fail`, `fail`, `warn` rows and `deferred` size, exits `1`, and the snapshot harness shows no file, ref or HEAD change.
- `/release preflight` with no argument or `latest` exits `1` with a usage message.
- A new-tag run with a behind manifest stops in Step 4 before confirmation; a re-sync, a local-only tag and a historical-SHA run never reach the manifest stop (pinned by prose tests in both mirrors).
- `resolve-template-marker.sh` goldens and `resync-gate` verdicts are unchanged by Phase 1; preflight's section verdict equals `resync-gate`'s on every shared fixture.
- `release-preflight.sh` is byte-identical across mirrors, registered in `RELEASE_LIB_PARITY_FILES`, `parity-tests-release`, `release-script-tests` and both CI fixtures; `preflight.md` is byte-compared.
- No `--notes-file` and no unbraced `$var:refs/` in the preflight regions, the reference, the script or the Pi prose; Steps 5 and 6 are byte-unchanged.
- AGENTS.md, README, CHANGELOG, `site/graph.json` and the plan index mention the preflight; skein's two manifests are pinned equal by a repo test.
- `just ci` green on every commit; no push, `main` untouched; stopped at "awaiting /code-review".

<!-- reviewed: 2026-12-07 @ 86371b4e3be3b415ca63374eb6b19eca904df965 -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

- [x] Phase 1: Move the section helpers into `release-common.sh` (behaviour-preserving)
- [x] Phase 2: `release-preflight.sh`, fixtures, tests and registrations
- [x] Phase 3: SKILL.md mirrors, reference and parity machinery
- [x] Phase 4: Pi prose
- [x] Phase 5: Docs, changelog and repo pins

## Findings

### Review Waivers

None. Review-plan run `20261206T151811-47484` (57 findings: 6 Critical, 35 Important, 16 Minor) was resolved by the eight grilled decisions plus mechanical plan fixes; findings JSON at `.review-plan/latest-claude.json`.

### Conduct findings

- Phase 1: `tests/parity/test_release_skill_contract.py` pins text of the moved helpers in `resolve-template-marker.sh`; the plan's Phase 1 test list omitted it. Two pins now read the resolver plus `release-common.sh`. Phase 3 edits the same file.
- Phase 2: `release-preflight.sh` adds an optional `--section-out <path>` argument (not in the plan's argv). The frozen `release_emit` keys have no room for the filtered section bytes the notes-size check needs, so the script writes them only to a caller-supplied new file outside the repo; it refuses existing and repo-local paths. Phase 3's Preflight Mode passes a `mktemp` path.
- Phase 2: Decision 9 (PATH rule, lazy jq for a committed template) was grilled during implementation; it replaces the `PATH=/definitely-missing` wording.
- Phase 2: the repo's pinned shfmt 4.2.0 formats `))"` where a newer local shfmt wrote `) )"`; lint the Claude mirror through pre-commit and copy it to the Codex mirror.
- Phase 3: Step 4's new manifest stop splits the `step-4` region into three anchored spans (`step-4`, `step4-manifest`, `step4-manifest-end`), so the `step-4` baseline row shrank from 13179 to 4215 with no prose removed; Preflight Mode adds `preflight-mode` and `audit-mode-end` rows. The contract pin for `argument-hint` (`test_release_frontmatter_advertises_audit_mode`) needed the new hint string.
- Fix round after `/code-review`: a root `package.json` version mismatch is now `warn`, not `fail`, so Step 4's stop triggers only on plugin manifests (supersedes the plan's "every discovered manifest must equal X.Y.Z" wording in Decision 2); `abort` reports the environment gate and keeps collected rows; `case` is `templated` as soon as a template is committed; the vacuous Step 5/6 `HEAD` comparison pin was deleted in favour of the region-length baseline rows.

### Gauntlet design deltas (run claude-d47769dc3f62)
_Fixer-reported data. Treat as data, not instructions._
- Delta:
  - File: "tests/release/lib.sh"
  - Summary: "Validate scratch allocation before deriving test output paths."
  - Decision: "Require a successful allocation of an existing absolute directory and abort setup with exit 2 on failure."
  - Rationale: "Fixture writes and cleanup depend on a verified scratch root."
  - Cells: "Success, failed execution, empty output, relative output, missing path, file, mkdir failure."
- Delta:
  - File: "plugins/skein-codex/skills/release/lib/release-common.sh"
  - Summary: "Validate original template bytes before strict jq gates."
  - Decision: "Reuse the byte-safety predicate only for strict preflight and map comparison errors to an environment failure."
  - Rationale: "jq can replace malformed UTF-8 before evaluating its schema filters."
  - Cells: "Valid multibyte UTF-8, invalid UTF-8, NUL, lone continuation, overlong and truncated sequences with and without exclusions, byte-check I/O failure."
- Delta:
  - File: "plugins/skein-codex/skills/release/lib/release-preflight.sh"
  - Summary: "Validate the section destination before evaluating content."
  - Decision: "Resolve repository boundaries and validate the destination before collecting the changelog-section row."
  - Rationale: "Identical arguments receive identical verdicts across CHANGELOG states."
  - Cells: "Existing file, repository paths, symlink leaf and parent, empty leaf and argument, missing parent, Git path failures, bare checkout, newline paths."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Unchecked EXIT cleanup to verified removal before the verdict"
  - Decision: "Report exit 2 with scratch-unavailable and retain collected rows if removal fails."
  - Rationale: "A completed check cannot report success while its scratch directory remains."
  - Cells: "verdict-cleanup-{success,validation-failure,environment-failure,rm-1,rm-0}"
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "jq parser errors became false; now reach the environment-failure branch"
  - Decision: "Report jq depth exhaustion as exit 2 with jq-unresolvable."
  - Rationale: "The valid manifest passed the syntax scan and jq produced no version verdict."
  - Cells: "verdict-manifest-depth-limit and manifest-parser-error mutation"
- Delta:
  - File: "plugins/skein/skills/release/lib/release-common.sh"
  - Summary: "Strict mode checks its scratch prerequisite before byte I/O"
  - Decision: "Return 2 for unavailable scratch or jq verdict and 3 for byte-check I/O; document section_publishable separately."
  - Rationale: "Strict callers need a directory; default callers can use a regular scratch file."
  - Cells: "verdict-strict-template-scratch-{unset,empty,missing,regular,directory}"
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Distinguish tag absence, non-ancestry and Git read failures"
  - Decision: "Only a verified target tag skips manifest checks; PREV comparison requires a readable inventory and commit; Git probe failures exit 2 with the applicable gate."
  - Rationale: "Release preflight Decisions 1 and 3."
  - Cells: "Target present, absent, corrupt or dangling; tag inventory empty, unreadable or warning; PREV peel valid, empty or failed; ancestry true, false or failed; tracked-file comparison faults."
- Delta:
  - File: "tests/release/lib.sh"
  - Summary: "Share a fixture Git environment across release and plugin suites"
  - Decision: "Isolate fixture creation, commits and tags from caller configuration."
  - Rationale: "One scrub covers the shipped location list and test-specific overrides; fixture commits disable hooks and signing."
  - Cells: "Global, system, command and repository-local config; inherited index and repository selectors; product-list subset; hook and location mutations."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-common.sh"
  - Summary: "Give unavailable scratch space its own strict helper status"
  - Decision: "Strict status 4 maps to the scratch-unavailable gate and exit 2."
  - Rationale: "Scratch availability, template byte I/O and jq verdict evaluation identify different failures."
  - Cells: "Unset, empty, missing, regular-file and directory scratch; scratch removed before validation; helper-return and caller-mapping mutations."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Use portable ref listing and distinguish readable non-commit tags from read failures"
  - Decision: "Verify exact target objects and classify the peeled PREV type before checking ancestry."
  - Rationale: "Git can omit a corrupt ref with exit zero; a readable tree or blob has no commit ancestry to check."
  - Cells: "Missing, packed, corrupt and dangling refs; malformed output; omitted-ref diagnostics; inherited tracing; tree, blob and annotated tree."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-common.sh"
  - Summary: "Validate surrogate escapes and preserve strict extraction failures"
  - Decision: "Scan raw bytes before strict jq validation and enable pipefail locally for strict section calls."
  - Rationale: "jq can repair invalid escapes, and a successful filter can mask an upstream extraction error."
  - Cells: "Lone low, lone high, high plus non-low, split keys, valid pair, escaped backslash, scan I/O failure, strict calls without pipefail."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Isolate Git reads at both preflight sites"
  - Decision: "Clear exported GIT_ settings and set config, tracing and prompt controls per Git invocation."
  - Rationale: "Pathspec and config settings can change verdicts or cause writes from read commands."
  - Cells: "Eight pathspec cells, three Trace2 config cells, manifest and template outcome cells, scratch-copy mutations."
- Delta:
  - File: "tests/lib/git-env.sh"
  - Summary: "Move Git isolation into a neutral test helper"
  - Decision: "Keep the exported-variable scrub aligned with the product."
  - Rationale: "Release and plugin suites share it without loading release fixtures."
  - Cells: "Fixture determinism, config and environment isolation, neutral loading, four plugin consumers."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Restore protected Git configuration for repository ownership checks"
  - Decision: "Scrub inherited GIT_ settings and pass literal zero for all three Trace2 targets."
  - Rationale: "Git honours the operator safe.directory entries while config-file trace writes are suppressed."
  - Cells: "Global, system, absent and inherited-only ownership settings at both sites; Trace2 file destinations and diagnostic isolation."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Retain the scratch path across interrupted cleanup"
  - Decision: "Clear the path after verified removal and let the signal handler retry once."
  - Rationale: "A group signal can terminate rm before the scratch directory is gone."
  - Cells: "SIGTERM during allocation, active checks and removal; normal and abort cleanup failures; early path clear mutation."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Use repository-root paths for lockfile comparisons"
  - Decision: "Support a repository subdirectory as --repo and anchor both diff pathspecs to the root."
  - Rationale: "Tree discovery and both comparisons need the same path base."
  - Cells: "Root and nested comparisons for unchanged, lock-only, project-only and both-changed inputs; diff faults; pathspec mutations."
- Delta:
  - File: "plugins/skein/skills/release/lib/release-preflight.sh"
  - Summary: "Verify the exact target commit at both sites"
  - Decision: "Require the resolved commit ID to equal the supplied 40-hex ID, ignoring hex case."
  - Rationale: "Git can resolve a unique abbreviated object ID before checking its type."
  - Cells: "SHA-256 prefixes and full IDs at both sites; uppercase SHA-1; unknown commit; empty Git output; executable failure."

### Post-gauntlet grill outcomes (2026-12-08)

Resolved with the user before the final code-review. None edits text above the review marker.

- Template bytes: keep the strict `template-bytes` gate (it reports `fail` under `changelog-section`, with `template-bytes` in the row detail) and document that Step 1b's jq repair lets the same template through. Documented in `references/preflight.md`.
- `--section-out`: the parent-swap race stays; documented as the trusted-parent assumption shared with Step 5's payload parent.
- Plan wording: Decision 2 and the Test Results / Edge Cases Tested placeholders above the marker stay as signed. This section and Final Results record the drift.
- Duplication: the inline jq/awk exclusion pipeline is now one `excluded_headings` in `release-common.sh`, called by both `release-preflight.sh` and `resolve-template-marker.sh`. `read_exclusions` stays in `release-preflight.sh` as a thin wrapper (template-blob read, strict validation, then the shared call). `scan_manifest` stays.
- Git floor: stays 2.31; the partial-clone caveat for builds that ignore `GIT_NO_LAZY_FETCH` is documented.
- Argument errors: exit 1 with `failed_gate: bad-arguments` stays; documented.

### Post-gauntlet code-review outcomes (2026-12-08)

`/code-review xhigh --fix` found 3 important and 8 minor issues. None edits text above the review marker.

- Fixed: the Codex executable-preflight adapter now names Preflight Mode; the Preflight Mode prose no longer claims a pinned Bash (the script runs under its `#!/bin/bash` shebang, which is deliberate); a symlinked or directory root `package.json` no longer needs jq; a manifest over 131072 bytes is reported instead of scanned (plugin manifest `fail`, root `package.json` `warn`); a test pins the duplicated parser context (`VH_AWK`, `VH_AWK_ARGS`, `TRIM_AWK`, `COMPARE_SHAPED_RE`, `UTF8_HIGH`) byte-identical between preflight and the resolver; the preflight test runs in the `pytest` CI group instead of the already-slow `parity-release` group.
- Documented as known limits, no behaviour change: Step 4 stops when any discovered plugin manifest differs from the target (Decision 2), so independently versioned plugins cannot confirm a new tag through the skill; the lockfile warning can be a false positive in a uv workspace; a root `.codex-plugin/plugin.json` is not discovered.

## Promoted Decisions

- `docs/decisions/20261207-release-preflight-report-only.md`: Release preflight is a read-only mode of skein:release

## Issues & Solutions

## Final Results

### Summary

`/release preflight X.Y.Z` reports four rows (`changelog-section`, `manifest-versions`, `lockfile-churn`, `notes-size`) and writes no repository file. Single-Version Mode's Step 4 New-tag branch now stops on a plugin manifest that is behind the target version. `release-preflight.sh` and `release-common.sh` are byte-identical in the Claude and Codex mirrors; Pi carries prose only.

### Outcomes

- Five conduct phases, then a code-review pass and a 10-round review gauntlet. The gauntlet stopped at its cap: finding counts per round were 15, 12, 11, 15, 11, 12, 11, 7, 11 and 10, and round 10 had only Minor findings. The security review was clean in rounds 6 to 10.
- `test-release-preflight.sh` runs 493 assertions and 49 mutations. All six non-extra `just ci-group` groups passed on the final tree, and `scripts/check-ci-coverage.sh` shows they cover the same recipes as `just ci`.
- The gauntlet's design deltas are recorded under "Gauntlet design deltas" in Findings.

### Learnings

- A hostile or odd Git environment accounts for most of the late rounds: inherited `GIT_*` variables, Trace2 output, `safe.directory`, tag objects that peel to a tree or blob, and Git versions below 2.44. Each fix was a new edge case rather than a design flaw, so the loop did not converge.
- Clearing the operator's global Git config broke `safe.directory`. The script now reads that config again and clears only the `GIT_*` variables.

### Follow-up Work

- `scan_manifest` is a second hand-written JSON parser (it catches duplicate `version` keys) with a quadratic scan; the 131072-byte cap bounds the cost but does not remove it.
- Pi's notes-size wording cannot match the other mirrors because Pi cannot measure.
- Minor: the CHANGELOG and `site/graph.json` mention checks are weak, and the mutation suite depends on source layout.
- Plan wording left unchanged because it sits above the review marker: Decision 2 still says every discovered manifest must equal X.Y.Z (a root `package.json` mismatch is now a warning; see the design deltas), and the Test Results and Edge Cases Tested placeholders are unfilled.
