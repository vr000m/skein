# Task: Align fan-out and conduct with the commit/push cadence

**Status**: Shipped (PR #68; gauntlet capped at round 10, see Issues & Solutions)
**Component**: planning-skills
**Assigned to**: Claude
**Priority**: Medium
**Branch**: feature/cadence-alignment
**Created**: 2026-11-27
**Review Gates**: full

## Objective

Make `fan-out` and `conduct` honour the global cadence rule (commit at verified checkpoints, push only at a gate) instead of contradicting it, and add a drift guard so a skill prompt cannot reintroduce an ungated push.

## Context

Codex and Claude reviews of PR 66 raised two P2 conflicts between skills and the global cadence rule (`~/.claude/CLAUDE.md` "Commit & Push Cadence"; `~/.codex/AGENTS.md` carries the equivalent single-batched-push rule, outside this repo). Both the global rule and the skills are right in isolation; the skills need to defer to the gate at two points.

1. **fan-out pushes before the gate.** The worker prompt ends with `git push -u origin "$(git branch --show-current)"` (`plugins/skein/skills/fan-out/agent-prompt.md:169`, Codex `:165`), and the conductor's Phase 5 step 3 pushes any unpushed branch (`SKILL.md:262`, Codex `:270`). The summary reports "pushed" (`SKILL.md:268-269`, Codex `:276-277`). With two green worker branches and integration tests still pending, both paths push before the single batched push. Worktrees share refs with the main checkout (`fan-out.sh` uses `git worktree add`; cleanup uses `git branch -d`, which keeps unmerged branches), so the local `git merge --no-ff` of Phase 6 never needs a push. Removing the push also removes the upstream that `git branch -d` and setup relied on: `fan-out.sh` cleanup (`branch -d`, `:972` Claude) now keeps every unmerged branch (options 3 and 4, failed tasks), and setup's `git worktree add -B` (`:588`) resets a kept `fanout/<slug>` branch to the base tip with no remote copy to recover it (D12).
2. **conduct commits a phase after skipping tests.** Step 5 resolves the test command as flag, then plan `**Test command:**`, then repo default (`package.json` `scripts.test`, `pyproject.toml` pytest section, `Makefile` `test:`), then warns, skips tests and commits (`SKILL.md:185-196`). `conductor.py` is the deterministic test double of that prose (its docstring says it is "NOT a CLI"); `SKILL.md` is the runtime contract. The double resolves the command at `_resolve_test_cmd` (`:1403`, called at `:1562` before the workers spawn), probes defaults in `_repo_default_test_cmd` (`:1479`), and skips tests at two sites (`:1637` after the workers return, `:2121` in the pre-commit-hook retry path). A repo whose tests are exposed only through a `justfile` reaches the commit with no tests run.

The decisions below were settled in a grill with the maintainer on 2026-11-27 (Q1-Q5), then revised by the `/review-plan` grill (D1-D7, all accepted) once five lenses had read the plan against the code, and again after a re-review (D8-D12, accepted with the recommended resolution).

## Requirements

- fan-out workers never run `git push`. The worker prompt says so (same prohibition register as the conduct implementer and test-writer prompts) and keeps committing on its branch.
- The fan-out conductor never pushes on the merge path (option 1). `fanout/*` branches stay local; the single batched push happens after integration tests and `review-gauntlet`.
- The fan-out conductor pushes only on option 2 (individual PRs). Choosing option 2 is the push authorization; options 1, 3 and 4 state that nothing is pushed. Exact summary wording: `local` for an unpushed branch, `pushed` only after an option-2 push, and the option-2 paragraph states that wording. Option 2 publishes through `fan-out.sh publish`, which pushes the base branch first and then the approved task tip OID to its `fanout/*` branch (D8, superseded 2026-11-29: the pushes moved from SKILL.md prose into the script). `gh pr create --base <base>` needs the base on the remote, and a stale remote base inflates each PR diff. Phase 1 records the observed `gh` behaviour in `## Findings`; it does not change the decision.
- conduct resolves the test command once, at phase start (flag, then plan slot, then repo default), before any worker spawns. The repo default gains a `justfile` probe for a `test` recipe only: `just test`. There is no `just ci` per-phase fallback (see Architecture Decisions D2). The probe is additive, appended after the existing three probes, so every repo that resolves a command today resolves the same one.
- When no test command resolves and `--no-tests` is unset, conduct hands back before spawning any worker: `state.status = "awaiting_user"` with a blocker naming the three exits (`--test-cmd`, a `**Test command:**` slot, `--no-tests`) and the exact `--resume` command for each. This holds in autonomous mode too, and in a headless run (`fan-out` can spawn conduct as a subprocess, so a slice plan without a `Test command` slot now stops instead of committing with a warning; the migration note says so). `conduct()` also prints an entry-time advisory listing every unfinished phase that has no resolvable command, so an autonomous run learns about a later commandless phase up front. `--resume` spawns each worker exactly once.
- `--no-tests` is an explicit opt-in that applies only to a phase where no command resolved (a resolved command still runs). The flag is per invocation: it is not written to state, so each `--resume` of that phase must pass it again. The phase commits with the trailer `Tests: skipped (no test command)`, placed in the trailer paragraph before `Conducted-By` (which stays last), and the state entry records `tests: "skipped"`. A present `**Validation cmd:**` still runs under `--no-tests` in both mirrors; its failure still hands back. A `Validation cmd` alone never replaces tests: the no-command handback precedes validation, identically in Claude and Codex.
- The pre-commit-hook retry path reuses the command and `tests_status` resolved at phase start, carried on the `_CommitHookFailure` exception (D9). Nothing is written to state: every `--resume` re-resolves, so a new `--test-cmd`, `--no-tests` or slot edit takes effect. The retry path has no resolution, skip warning or handback branch of its own.
- Pi conduct is unchanged. It already forbids completing a phase with skipped tests (Pi `SKILL.md:72`) and has no `--test-cmd` or `--no-tests`; the plan records "Pi: already compliant". The new Phase 2 assertion in `tests/pi/test_orchestration_routes.py` pins the claim; `just pi-tests` runs it. The shared `dev-plan` template wording is harness-neutral and names no flags, because the Pi copy must stay byte-identical to the Codex copy (`tests/pi/test_plan_composition.py`).
- A drift-guard test fails when any file under `plugins/` gains a `git push` or `git -C ... push` instruction outside a per-file pinned allowlist (counts pin occurrences, not lines; `git stash push` is not a push). The allowlist covers the two pushes in each mirror's `fan-out.sh publish`, the release skills, the existing "Do NOT run ... git push" prohibitions, and every other push-bearing file the Phase 3 inventory finds. Each allowlisted fact has one owning test (see Integration Seams).
- `AGENTS.md` documents the cadence invariant in one place and a hygiene-test rule pins it.
- Mirror rule: the Codex half of every mirrored edit lands first via `codex:rescue`, then the Claude half is aligned, in one commit. Phases 1-2 run by hand outside `conduct` (conduct workers never spawn subagents, so they cannot run `codex:rescue`); Phase 3 touches no mirrored prose and may run under `conduct`. `agent-prompt.md` passes the normalised compare in `scripts/check-prompt-parity.sh` (the pair is not byte-identical; the edited "When Done" text is identical in both). `${CLAUDE_PLUGIN_ROOT}` and `"$SKILL_DIR"` anchors are never collapsed.

## Review Focus

- Both former skip sites: after D1 the handback lives only at phase start. Confirm no code path commits an unverified phase without `--no-tests`, and that the retry path cannot reach a commit with a different resolution than the launch path.
- Existing harness tests that reach the skip site, per mirror: Claude `plugins/skein/skills/conduct/tests/test_conductor_harness.py` (`:443` `test_missing_test_command_warns_and_completes_phase`, `:934` `test_phase_with_no_slot_falls_back_to_repo_default`, fixture `PLAN_NO_TEST_CMD`); Codex `plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py` (`:810`, `:835`, `:859`, `:883`, `:1974`; fixtures `PLAN_VALIDATION_ONLY`, `PLAN_NO_SLOTS`). A patched-skip run (verified during re-review) shows only Claude `:443` and Codex `:810`, `:835`, `:859`, `:883` reach the skip site; `:934` and `:1974` resolve the pyproject default and stay as regression guards, and the manifest needs `:23` only (`:48` unchanged). No test reaches the retry-path skip site today; Phase 2 adds one. Take the inventory first, per mirror, before any skip site is deleted.
- Behaviour break for existing plans: a phase without a `**Test command:**` in a repo with no detectable default now hands back before any worker spawns. A justfile-only repo with a `ci` recipe also hands back (no `just ci` fallback). Docs-only phases need a command (e.g. `just check-sync`) or `--no-tests`. Needs a changelog migration note and a `dev-plan` template note (the template says "If any slot is absent, `/conduct` falls back to safe defaults"). The migration note also covers headless runs (a `fan-out`-spawned conduct on a slice plan without the slot now stops).
- Trailer encode/decode: the real readers of boundary-commit messages are `tests/parity/check-mirror-handoff.sh:85` (body grep) and the Claude harness assertion that `Conducted-By` is the last body line (`test_conductor_harness.py:2036`). Codex writes its trailer as a second `-m` paragraph (Codex `conductor.py:1680-1687`). The resume baseline and rogue-commit checks compare SHAs, not messages.
- Drift guard false positives: release prose mentions `git push` heavily; the allowlist pins counts per file (precedent: `tests/parity/test-spawn-tiers.sh`) so a new push in any release skill still trips it. Current counts: the Claude and Codex release `SKILL.md` each have 11 matching lines but 15 `git push` occurrences, Pi release has 1 and 1, and each conduct worker prompt has 1 prohibition line. The guard pins occurrences, so a push appended to an existing line still trips it.

## Implementation Checklist

The Implementation Checklist is part of the immutable contract above the review marker. Per-phase progress lives in `## Progress` below it. Phases 1-2 run by hand (Codex half first via `codex:rescue`; preflight the Codex CLI first; if it is unavailable, the rescue workers apply the hunks themselves and the author byte-verifies and discloses that in the commit body). Phase 3 is `conduct`-eligible.

Operator run order (not worker tasks):
1. Commit this reviewed plan alone before Phase 1. Do not edit any line above the review marker afterwards, including the `**Status**` header; record progress below the marker only.
2. Run Phase 1, then Phase 2, by hand, one commit each. After each, tick its box in `## Progress`. Run `just ci` once after Phase 2 (backgrounded, with a Monitor) so conduct's preflight and the Phase 3 fix loop start from green.
3. Run Phase 3 under `conduct` in legacy mode with the default test timeout (the Phase 3 chain takes about 30 s). Conduct hands back after the last phase; its `--resume` would block on a completed-phase prefix mismatch because Phases 1-2 were hand-run, so end the run with `conduct --abort-run` (D11).
4. Run `just ci` once (backgrounded, with a Monitor) after the Phase 3 commit and before the gauntlet, so a red full run is fixed before reviews start.
5. Run `skein:review-gauntlet` by hand (it carries `Review Gates: full`; conduct's auto-chain never fires here), then `/update-docs`, then the single batched push.

### Phase 1: fan-out never pushes before the gate

**Impl files:** `plugins/skein-codex/skills/fan-out/agent-prompt.md, plugins/skein-codex/skills/fan-out/SKILL.md, plugins/skein-codex/skills/fan-out/fan-out.sh, plugins/skein/skills/fan-out/agent-prompt.md, plugins/skein/skills/fan-out/SKILL.md, plugins/skein/skills/fan-out/fan-out.sh`
**Test files:** `tests/parity/test-fanout-no-push.sh, tests/parity/test-fanout-branch-guard.sh, tests/parity/test-spawn-tiers.sh, tests/gauntlet/test-fanout-hook.sh, justfile`
**Test command:** `bash tests/parity/test-fanout-no-push.sh && bash tests/parity/test-fanout-branch-guard.sh && bash tests/parity/test-spawn-tiers.sh && bash tests/gauntlet/test-fanout-hook.sh && ./scripts/check-prompt-parity.sh`
**Goal:** No fan-out path pushes before integration tests and the review gate pass; option 2 is the only conductor push and it is explicit.

- Worker `agent-prompt.md` "When Done": delete the push step, renumber, and add the prohibition ("Do NOT run `git push`; commit on your branch only").
- Conductor `SKILL.md` Phase 5: remove step 3 (push unpushed branches); change the summary examples from `pushed` to `local`.
- Conductor `SKILL.md` option 2: the anchor is the "For option 2 (PRs)" paragraph in Phase 6 (the `gh pr create --base ... --head ...` block). It calls `fan-out.sh inventory` and `fan-out.sh publish <slug> <expected-tip-oid>` and contains no push itself (D8 superseded 2026-11-29). State that choosing option 2 authorizes the base and task pushes `publish` performs and that the summary then reports those branches as `pushed`. Phase 5's options list states that options 1, 3 and 4 push nothing.
- Phase 6: add one line that the merge path leaves branches local and the batched push is the caller's gate.
- Phase 7 (cleanup): state that unmerged `fanout/*` branches (options 3 and 4, failed tasks) stay local after cleanup, and replace "the merged branches" accordingly (`SKILL.md:328`, Codex twin).
- `fan-out.sh` setup (both mirrors, before `git worktree add -B`): when `fanout/<slug>` already exists with commits not reachable from the base, print a warning to stderr naming the branch, the commit count and the old tip SHA, then continue (D12). The old tip stays recoverable from the printed SHA and the reflog.
- Delete the `tests/parity/test-spawn-tiers.sh:491` assertion (`assert_present` on the Codex worker push command) in the same commit as the `agent-prompt.md` edit, with no replacement: `test-fanout-no-push.sh` owns the prohibition and the absence. There is no Claude-side twin.
- New `tests/parity/test-fanout-no-push.sh` owns position and wording, not counts: the worker prompt contains the prohibition and no push outside it; the Phase 5 summary example says `local` and not `pushed`; the option-2 paragraph says `pushed` after its pushes; options 1, 3, 4 and the Phase 6 line each state no push; every conductor push found sits inside the "For option 2 (PRs)" paragraph; the Phase 7 cleanup text says unmerged branches stay local; both mirrors. It also asserts its own path is registered in the `justfile` `parity-tests` recipe.
- New `tests/parity/test-fanout-branch-guard.sh`: in a scratch repo, `fan-out.sh` setup warns (stderr names the branch, count and old tip SHA) when `fanout/<slug>` holds unmerged commits, and is silent for a fresh or fully merged branch; both mirrors' scripts. It also asserts its own registration in `parity-tests`.
- Sweep `tests/gauntlet/test-fanout-hook.sh` and `plugins/skein/skills/fan-out/tests/` for assertions on the old push text.
- Record in `## Findings` the observed `gh pr create` behaviour for an absent and a stale remote base (confirms D8; does not change counts).

### Phase 2: conduct resolves tests once and hands back before spawning

**Impl files:** `plugins/skein-codex/skills/conduct/conductor.py, plugins/skein-codex/skills/conduct/ci_parity.py, plugins/skein-codex/skills/conduct/SKILL.md, plugins/skein/skills/conduct/conductor.py, plugins/skein/skills/conduct/ci_parity.py, plugins/skein/skills/conduct/SKILL.md, plugins/skein/skills/dev-plan/template.md, plugins/skein-codex/skills/dev-plan/template.md, plugins/skein-pi/skills/dev-plan/references/template.md`
**Test files:** `plugins/skein/skills/conduct/tests/test_conductor_harness.py, plugins/skein-codex/skills/conduct/tests/test_conductor_harness.py, plugins/skein/skills/conduct/tests/test_ci_parity.py, plugins/skein-codex/skills/conduct/tests/test_ci_parity.py, tests/parity/codex-test-equivalents.txt, tests/pi/test_orchestration_routes.py, tests/parity/test-conduct-skip-prose.sh, justfile`
**Test command:** `uv run --with pytest python -m pytest plugins/skein/skills/conduct/tests plugins/skein-codex/skills/conduct/tests -q && just pi-tests && bash tests/parity/check-mirror-handoff.sh && bash tests/parity/test-spawn-tiers.sh && bash tests/parity/test-conduct-skip-prose.sh && bash tests/gauntlet/test-conduct-hook.sh`
**Goal:** A phase boundary commit is a verified checkpoint unless the operator explicitly opted out of tests for it, and the handback never leaves staged worker output behind.

- First, per mirror, take the patched-skip inventory (Review Focus) before deleting any skip site; record it in `## Findings`.
- Resolve the test command once at phase start. Runtime contract: a new named resolve step placed before the spawn step (working name `Step 2b`; the final number is chosen here and pinned by `test-conduct-skip-prose.sh`) owns the ordered probe list and the handback; Step 5 keeps only "run the resolved command". `conductor.py`: the existing resolution at `:1562` becomes the single resolution. `_run_phase` attaches `test_cmd` and `tests_status` to `_CommitHookFailure`, and the `except _CommitHookFailure` handler in `conduct()` (`:2011-2014`, Codex `:1951-1953`) passes them into `_retry_after_hook_failure` (D9). Delete the retry path's own resolution (`:2100`, Codex `:2045`) and its skip warning (`:2119-2123`); the `_handback` at `:2134` is the legacy success handback and stays. Nothing is persisted in state.
- `conduct()` entry (`:1958-1975`, Codex `:1923`): replace the "running in degraded mode" warning with an advisory listing every unfinished phase that has no resolvable command, and drain it into the no-command handback (today the Claude queue drains only after the spawn, `:1635`).
- Validation under `--no-tests` is a new Claude path: run `**Validation cmd:**` after the skipped-tests step in `_run_phase` and in the retry path (Claude `:1636-1656` goes straight to `_commit_phase`; Codex already validates at `:2068`), and rewrite Claude `SKILL.md` Step 5b (`:196-200`, "after tests pass") to "after tests pass, or are skipped under `--no-tests`". Codex's skip-path validation commit is removed (D3).
- `_repo_default_test_cmd` (both mirrors): add the `justfile` probe after the Makefile probe, matching a `test` recipe only, and only when `just` is on `PATH`. Generalise `ci_parity.py`'s `_justfile_has_ci` into a recipe-name helper: column-zero headers only, an optional leading `@`, reads `justfile` and `Justfile`; accepts recipes whose parameters all have defaults or are variadic and recipes with dependencies; rejects a recipe with a required parameter (`just test` would fail every phase), `test-foo:`, and `name := value` assignments. Call it from `_repo_default_test_cmd` and the existing `ci` check. Sharing it fixes a latent bug: today `ci := value` matches (`ci_parity.py:36-38`); the CHANGELOG notes it. The two detection lists otherwise stay separate.
- `ConductOptions` gains `no_tests: bool` (per invocation, not persisted); the `SKILL.md` flag table (Claude `:56`, Codex `:76`) and the `argument-hint` front matter (`SKILL.md:4`, both mirrors) document `--no-tests`. There is no CLI parser; the flag is read by the orchestrating agent from that text.
- `_commit_phase` (both mirrors) takes an explicit `tests_status` argument (`passed` | `skipped`) that drives the trailer, the `completed_phases[].tests` field and the handback status. Status sites to cover: the three `tests` writes (`:1771` and `:1833` hardcode `"passed"`; the third is the rogue-commit entry `passed-but-rogue` at `:1747`, Codex `:1645`, which becomes `{tests_status}-but-rogue`, so `skipped-but-rogue` under `--no-tests`) and the retry path's `_handback` status argument (`:2138`). Trailer position as in Requirements; `SKILL.md` Step 8 item 3 (the commit-message shape, `:251`) gains the trailer for the skipped case.
- `SKILL.md` text (Claude and Codex) rewritten to match: the new resolve step and Step 5, Step 8 lead-in, Step 9b hard-stop list (`:292`, `:295` `skipped-with-warning`), `## Fallbacks` (`:402`, `:403` "skip flag"), the degraded-mode notice (`:142`), the State File schema (`:421`, gains `skipped`), and Codex `:214`/`:222`/`:291`/`:392-393`/`:414` (validation no longer commits on the skip path). Pi `SKILL.md` is not edited.
- `dev-plan` template (Claude, Codex, Pi copy, line 57): replace "If any slot is absent, `/conduct` falls back to safe defaults" with the new hand-back rule, worded harness-neutrally with no flag names (the three copies stay byte-identical).
- Tests, both mirrors, from the patched-skip inventory: rewrite every harness test that reached the skip site; add cells for justfile-only repo resolving `just test`; `just ci`-only repo hands back (no fallback); `test` recipe with defaulted and with required parameters; indented `test:`, `@test:`, `test := value` and `test-foo:` not matched; `Justfile` capitalised; `just` absent from `PATH`; pyproject and Makefile win over the justfile; `package.json` still preferred; no-command handback in legacy and autonomous mode with zero spawns, runner never called, `git diff --cached` empty, HEAD and `completed_phases` unchanged, `state.status == "awaiting_user"`, blocker naming all three exits and the resume commands; two-phase autonomous run where only phase 2 lacks a command, plus the entry-time advisory; `--resume` with `--test-cmd`, with `--no-tests`, after adding a slot, and unchanged (hands back again); `--no-tests` commits with the trailer, parses with `git interpret-trailers`, `Conducted-By` stays last, state records `skipped`; a resolved command still runs under `--no-tests`; no-op phase under `--no-tests` makes no commit, no trailer, and the right state `tests` value; rogue commit under `--no-tests` records `skipped-but-rogue`; commit with tests run carries no `Tests:` trailer; `--no-tests` plus a failing pre-commit hook, then a retry that carries the trailer and the right handback status, where the implementer stub stages a `Makefile` `test:` target and a `justfile` `test` recipe after phase start and the retry must still run no command (this fails if the retry re-resolves); a source-scan pin of one `_resolve_test_cmd` call site per mirror; validation-only phase hands back first with the runner never called; `--no-tests` runs validation and hands back on its failure; `--no-tests` with passing validation commits with the trailer and state `skipped`. The validation cells run in both mirrors. Add the `ci`-with-parameters and `ci := value` cells to `test_ci_parity.py` (Claude `:135`, Codex `:300`).
- New `tests/parity/test-conduct-skip-prose.sh` (Claude and Codex, all three `dev-plan` templates): the resolve-step heading sits above the spawn-step heading; old skip sentences ("skipped with warning", "skip flag", `skipped-with-warning`, "falls back to safe defaults") absent file-wide; flag row, `argument-hint` containing `--no-tests`, handback text and trailer text present; Step 5 lists `just test` after the Makefile probe and not `just ci`; each extracted section is non-empty (precedent: `tests/gauntlet/test-report-shape-claude.sh:198`). Asserts its own registration in `parity-tests`. Register in `justfile` `parity-tests`.
- Update `tests/parity/codex-test-equivalents.txt` for every renamed or removed manifest-listed test (`:23` only; `:48` is unchanged) and add new names where the convention requires. Run `check-mirror-handoff.sh` by hand here and before the push; `just ci` does not run it.
- Pi: add one assertion to `tests/pi/test_orchestration_routes.py` that Pi conduct still hands back on skipped tests (no behaviour change; pins the "already compliant" claim, `SKILL.md:72`).

### Phase 3: drift guard, AGENTS.md invariant, docs

**Impl files:** `AGENTS.md, CHANGELOG.md, docs/dev_plans/20260422-feature-conduct-skill.md, docs/dev_plans/README.md`
**Test files:** `tests/parity/test-no-ungated-push.sh, tests/plugin/test-claude-md-hygiene.sh, justfile`
**Test command:** `bash tests/parity/test-no-ungated-push.sh && bash tests/plugin/test-claude-md-hygiene.sh && just lint-scripts`
**Goal:** The cadence rule has one documented home and a test that fails on the next ungated push instruction.

- First, take the push inventory on the tree after Phases 1-2: scan all of `plugins/` for `git push` and `git -C ... push` (not `git stash push`), classify each hit as prohibition, documentation or live instruction, and record the table in `## Findings`. Known hits beyond the release skills and worker prompts: conduct `SKILL.md` and `ci-parity-prompt.md` (1 per mirror), `deep-review/SKILL.md` (3 Claude, 2 Codex) and `rubric.md` (1 per mirror), Codex `release/native-launch.md` (2), and any Pi prompt carrier under `plugins/skein-pi/lib/`. A live instruction is a bug: fix it, do not allowlist it.
- New `tests/parity/test-no-ungated-push.sh` owns every per-file count: pass only for the inventory's pinned per-file occurrence counts (prohibition lines are pinned per file, not keyword-matched; the fan-out pushes are two per mirror's `fan-out.sh` (`publish`: base, then task tip) and zero in `SKILL.md`; the release skills are pinned by occurrence, per mirror including Pi); zero push occurrences in non-Markdown files under `plugins/`. A clean copy of the tree passes first (positive control), and a `git stash push` line passes. Mutant set (each must fail, and the failure message must name the mutated file and the rule): a push in an unlisted skill file; one extra push appended to an existing line and one added line in each release `SKILL.md`; a third push in `fan-out.sh`, and one in a fan-out `SKILL.md`; a `git -C` form push; a push on a line containing "never" placed in a conduct worker prompt; a push in a `.sh` file and one in a `plugins/skein-pi/lib/` file. Assert `AGENTS.md` names the guard path and `CHANGELOG.md` `[Unreleased]` mentions `--no-tests`. It asserts its own registration in `parity-tests`. Register in `justfile` `parity-tests`.
- `AGENTS.md`: add a short "Commit & push cadence" section containing the literal phrase `push only at a gate` (commit at verified checkpoints on a feature branch; skills never push except the allowlisted paths; where the guard lives). Add one `AGENTS_RULES` entry in `tests/plugin/test-claude-md-hygiene.sh` that matches that literal phrase, so the test-writer and the implementer share one pinned string.
- `CHANGELOG.md` `[Unreleased]`: `### Changed` for fan-out (no pushes before the gate; option 2 pushes the base then the task branches; unmerged branches stay local; setup warns before resetting a kept branch) and conduct (hand back before spawning when no test command resolves; `--no-tests`; `just test` default probe; no `just ci` per-phase fallback; the `ci := value` matcher fix), with the migration note for plans lacking `**Test command:**`, for justfile-only repos with only a `ci` recipe, and for headless runs.
- Sibling plans: append a pointer to this plan below the marker of `docs/dev_plans/20260422-feature-conduct-skill.md`, which documents the old skip fallback at `:85`, `:206`, `:301`, `:482`. Re-grep `docs/dev_plans/` for fan-out push and conduct test-command text before finishing; update any other hit the same way.
- `docs/dev_plans/README.md` task table row for this plan.

## Technical Specifications

### Files to Modify
- `plugins/skein/skills/fan-out/agent-prompt.md`, `plugins/skein-codex/skills/fan-out/agent-prompt.md` - drop worker push, add prohibition (identical "When Done" text; the pair is compared after normalisation).
- `plugins/skein/skills/fan-out/SKILL.md`, `plugins/skein-codex/skills/fan-out/SKILL.md` - remove Phase 5 push step, move option 2 to `fan-out.sh publish`, summary wording, no-push statements, Phase 7 cleanup wording.
- `plugins/skein/skills/fan-out/fan-out.sh`, `plugins/skein-codex/skills/fan-out/fan-out.sh` - setup warns before `git worktree add -B` resets a kept branch with unmerged commits.
- `plugins/skein/skills/conduct/conductor.py`, `plugins/skein-codex/skills/conduct/conductor.py` - single resolution carried on `_CommitHookFailure`, pre-spawn handback and entry-time advisory, `justfile` probe, `ConductOptions.no_tests`, `tests_status`, trailer, Claude validation under `--no-tests`. Not byte-identical across mirrors; edit each.
- `plugins/skein/skills/conduct/ci_parity.py`, `plugins/skein-codex/skills/conduct/ci_parity.py` - generalise `_justfile_has_ci` into a recipe-name helper.
- `plugins/skein/skills/conduct/SKILL.md`, `plugins/skein-codex/skills/conduct/SKILL.md` - new resolve step before the spawn step, Step 5, Step 5b (Claude), Step 8 item 3, Step 9b, flag table, `argument-hint`, degraded-mode notice, State File schema, Fallbacks. `plugins/skein-pi/skills/conduct/SKILL.md` is not edited.
- `plugins/skein/skills/dev-plan/template.md`, `plugins/skein-codex/skills/dev-plan/template.md`, `plugins/skein-pi/skills/dev-plan/references/template.md` - line 57 absent-slot wording.
- `plugins/*/skills/conduct/tests/test_conductor_harness.py` and `test_ci_parity.py` (Claude and Codex), `tests/pi/test_orchestration_routes.py`, `tests/parity/test-spawn-tiers.sh`, `tests/gauntlet/test-fanout-hook.sh`, `tests/plugin/test-claude-md-hygiene.sh`, `tests/parity/codex-test-equivalents.txt` - rewrite and add cells.
- `justfile` - register the four new parity tests in `parity-tests` (`ci` already depends on it); each new script asserts its own registration.
- `AGENTS.md`, `CHANGELOG.md`, `docs/dev_plans/20260422-feature-conduct-skill.md`, `docs/dev_plans/README.md`.

### New Files to Create
- `tests/parity/test-fanout-no-push.sh` - fan-out push position and wording, both mirrors.
- `tests/parity/test-fanout-branch-guard.sh` - setup warns before resetting a kept unmerged branch, both mirrors' `fan-out.sh`.
- `tests/parity/test-conduct-skip-prose.sh` - conduct `SKILL.md` heading order and prose pins, Claude and Codex, plus the three `dev-plan` templates.
- `tests/parity/test-no-ungated-push.sh` - repo-wide drift guard with pinned allowlist and mutant set.

### Architecture Decisions
- Fan-out branches stay local on the merge path: worktrees share the repo's refs, so push is not needed for the local merge, and a push is an outward-facing action reserved for the gate. Choosing option 2 is the explicit authorization to push.
- No-test-command is a hard handback, not a commit with a warning: a commit with a skipped-tests trailer would still violate "verified checkpoints only" by default. The trailer exists only for the explicit `--no-tests` opt-in.
- Decision (grilled) D1: resolve the test command once at phase start and hand back before any worker spawns. A later handback leaves staged worker output and makes `--resume` respawn both workers over a stale index. The retry path reuses the resolved command; its handback branch and the two-site seam are deleted.
- Decision (grilled) D2: the per-phase probe is `just test` only. `just ci` chains `parity-tests` (308-582 s measured against conduct's 300 s default timeout, which routes into the fix loop) and checks mirror parity that conduct documents as not gated in-run (`SKILL.md:255`). The end-of-plan `ci_parity` gate still runs `just ci`. This supersedes the Q3 answer ("`just test`, else `just ci`").
- Decision (grilled) D3: a `Validation cmd` never substitutes for tests. The handback precedes validation in both mirrors; under `--no-tests` validation still runs and its failure hands back. Codex's current skip-path validation commit is removed.
- Decision (grilled) D4: Pi conduct `SKILL.md` is unchanged. It already forbids completing a phase with skipped tests, which a `--no-tests` opt-in would reverse. Pi conduct is dropped from the Phase 2 edit list; the Phase 2 assertion in `tests/pi/test_orchestration_routes.py` pins the claim. The Pi `dev-plan` template copy still changes, with harness-neutral wording, to stay byte-identical to the Codex copy.
- Decision (grilled) D5: Phases 1-2 run by hand with Codex first via `codex:rescue`, because conduct workers never spawn subagents (`conduct/SKILL.md:34`). Phase 3 may run under conduct.
- Decision (grilled) D6: each phase's test command is a targeted chain of the suites that pin that phase's files, not `just parity-tests`. Full `just ci` runs backgrounded with a Monitor after Phase 2, after Phase 3 and before the gauntlet (D11), and is green before any push.
- Decision (grilled) D7: `tests_status` is an explicit `_commit_phase` argument; the trailer sits before `Conducted-By`; `SKILL.md` is the runtime contract and `conductor.py` its test double, so both change.
- Decision D8: option 2 pushes the base branch first, then each task branch. GitHub rejects a PR whose base is absent from the remote, and a stale remote base inflates each PR diff; under the cadence the base is normally unpushed. A push of an already-current base is a no-op. This fixes the option-2 count at two pushes per mirror. **Superseded 2026-11-29 (user decision, gauntlet round 6):** publication lives in `fan-out.sh publish`, which pushes the base, then the approved task tip OID; `SKILL.md` holds no push and the count of two is pinned per `fan-out.sh`. See `docs/decisions/20261128-no-push-before-the-gate.md`.
- Decision D9: the resolved test command and `tests_status` travel on `_CommitHookFailure` from `_run_phase` to the retry call site in `conduct()`; nothing is persisted in state. A state-held command would shadow a new `--test-cmd`, `--no-tests` or slot edit on `--resume` and would make the state file a source of a shell-executed string.
- Decision D10: the runtime contract gets a named resolve step before the spawn step that owns the probe list and the handback; Step 5 only runs the resolved command. `test-conduct-skip-prose.sh` pins the heading order in both mirrors.
- Decision D11: the Phase 3 conduct run ends with `conduct --abort-run`, then a full `just ci`, then a hand-run `skein:review-gauntlet`. Rejected: `--autonomous --skip-ci-parity` (it reaches the auto-chain in one process but skips the in-run CI gate and leaves no gap for the full `just ci`).
- Decision D12: setup warns, with the old tip SHA, before resetting a kept branch with unmerged commits; it does not refuse. Removing the push removed the remote copy that covered that reset, and a refusal would break the documented same-slug rerun.
- The `justfile` probe is additive (after Makefile) so no repo that resolves a command today changes behaviour. Skein itself has no `scripts.test` in `package.json` and no `test` recipe, so it resolves no default and relies on its plans' `Test command:` slots.
- No shared detector between Step 5 and `ci_parity.py`; only the justfile recipe matcher is shared per mirror. The Step 5 list is the per-phase default and `ci_parity.py` the end-of-plan gate.

### Dependencies
- None new. Python tests run via `uv run --with pytest` (unpinned, as today). Repo root has `package.json` but no `pyproject.toml`, `Cargo.toml` or `go.mod`.

### Integration Seams

| Seam | Writer (task) | Caller (task) | Contract |
|------|---------------|---------------|----------|
| `ConductOptions.no_tests` | Phase 2 `conductor.py` | `SKILL.md` flag table and `argument-hint` (read by the orchestrating agent) | Flag name, default `False`, semantics (applies only when no command resolved) identical in code, flag table, Fallbacks, both mirrors |
| Single resolution | Phase 2 `conductor.py` (`_run_phase`, phase start) | `conduct()` retry handler, then `_retry_after_hook_failure` | Both values ride on `_CommitHookFailure`; the retry reuses them; no second resolution, no second handback, nothing in state; every `--resume` re-resolves |
| Validation ordering | Phase 2 `conductor.py` and `SKILL.md` (both mirrors) | launch path and retry path | No-command handback first; then tests (or the `--no-tests` skip); then `Validation cmd`; then commit; identical in both mirrors |
| `tests_status` to trailer | `_commit_phase` | `SKILL.md` Step 8 item 3, `check-mirror-handoff.sh:85`, harness `Conducted-By`-last assertion | `Tests:` trailer before `Conducted-By`; state records `skipped`; absent when tests ran |
| Fan-out option-2 push lines | `fan-out.sh publish` and the Phase 1 `SKILL.md` "For option 2 (PRs)" paragraph | `test-fanout-no-push.sh` (position, wording) and `test-no-ungated-push.sh` (count: two per `fan-out.sh`, none in `SKILL.md`) | One owner per fact: the Phase 1 test asserts position and wording only; the Phase 3 guard owns every count |
| Release skill push prose | existing (unchanged) | Phase 3 guard allowlist | Pinned per-file occurrence count (Claude 15, Codex 15, Pi 1); any new push fails the guard |
| Kept-branch reset | Phase 1 `fan-out.sh` setup | `test-fanout-branch-guard.sh` | Warns with branch, commit count and old tip SHA before `worktree add -B`; silent when nothing is unmerged |
| `agent-prompt.md` pair | Phase 1 | `scripts/check-prompt-parity.sh` | Identical "When Done" text; passes the normalised compare |
| Resolve step, Step 5 text and probe order | Phase 2 `SKILL.md` | `conductor.py` probe order, `test-conduct-skip-prose.sh` | Resolve heading above spawn heading; documented repo-default order equals the code's probe order; no `just ci` fallback in either |
| Codex-first ordering | Phases 1-2 (manual) | `codex:rescue` | Codex half first, Claude aligned, one commit per phase |

## Architecture & Call Flow

Component graph — which component triggers which:

```mermaid
graph LR
    OP["Operator"] -->|"/conduct plan"| CSK["conduct SKILL.md runtime"]
    CSK -->|"resolves once"| RES["test-command resolution"]
    RES -->|"none and no --no-tests"| HB["awaiting_user handback"]
    RES -->|"command or --no-tests"| WRK["implementer and test-writer"]
    WRK --> TST["run tests / validation"]
    TST --> CMT["boundary commit with tests_status"]
    CMT -->|"pre-commit hook fails"| RTY["retry with carried command and tests_status"]
    RTY --> CMT
    HB -->|"--resume re-resolves"| RES
    CSK -.->|"mirrored by"| CND["conductor.py test double"]
    CMT -->|"last phase"| ABT["conduct --abort-run"]
    ABT --> CI["full just ci"]
    CI --> GNT["review-gauntlet"]
    GNT --> PSH["single batched push"]
    OP -->|"/fan-out"| FSK["fan-out SKILL.md"]
    FSK --> FW["fan-out workers in worktrees"]
    FW -->|"commit local only"| BR["fanout branches"]
    FSK -->|"option 1"| MRG["local merge no-ff"]
    MRG --> INT["integration tests"]
    INT --> GNT
    FSK -->|"option 2 only"| ORG["fan-out.sh publish: push base then task tip, gh pr create"]
    FSK -->|"options 3 and 4"| KEP["nothing pushed, branches stay local"]
    FSK -->|"cleanup"| CLN["remove worktrees, keep unmerged branches"]
```

Trigger order — one conduct phase under the new rule:

```mermaid
sequenceDiagram
    participant O as Operator
    participant C as conduct runtime
    participant W as Workers
    participant G as git
    O->>C: run phase
    C->>C: resolve test command once
    alt none and no --no-tests
        C-->>O: awaiting_user (zero spawns)
    else resolved or --no-tests
        C->>W: spawn implementer and test-writer
        W-->>C: reports
        C->>C: run tests then Validation cmd
        C->>G: commit (Tests trailer only when skipped)
        opt pre-commit hook fails
            G-->>C: hook failure carrying command and tests_status
            C->>W: retry fix, reuse carried command
        end
    end
```

Trigger order — one fan-out run under the new rule:

```mermaid
sequenceDiagram
    participant O as Operator
    participant F as fan-out conductor
    participant W as Workers
    participant G as git
    O->>F: /fan-out plan
    F->>G: setup worktrees (warn before resetting a kept branch)
    F->>W: spawn workers
    W->>G: commit on own branch, never push
    W-->>F: reports
    F->>G: Phase 6 local merge no-ff
    F-->>O: summary (branches local)
    alt option 2
        F->>G: push base, then each task branch
        F->>G: gh pr create per branch
    else options 1, 3, 4
        F-->>O: nothing pushed
    end
    O->>G: batched push after integration tests and review-gauntlet
```

Context lifecycle — what enters context at each step, and whether it clears or persists:

| Step | Trigger | Enters context | Cleared/persisted | Turn boundary |
|------|---------|----------------|-------------------|---------------|
| 1 | phase start | plan slots, flags, repo files | resolution held in memory only, carried on `_CommitHookFailure` for the retry, re-resolved on every `--resume`, never written to state | before any spawn |
| 2 | no command | blocker text naming three exits and the resume commands | blocker persisted in state; no staged changes | handback to operator |
| 3 | spawn | phase brief, `{{PHASE_GOAL}}` | fresh per worker | worker returns |
| 4 | tests | command output | tail kept for fix loop | pass or fail |
| 5 | commit | `tests_status` | trailer in git; `tests` field in state | next phase or handback |

## Testing Notes

### Test Approach
- [x] `test-fanout-no-push.sh`: worker prohibition and no other push, summary wording (`local` and `pushed`), per-option no-push statements, every conductor push inside the option-2 paragraph, cleanup wording, both mirrors.
- [x] `test-fanout-branch-guard.sh`: setup warns before resetting a kept unmerged branch, silent otherwise.
- [x] `test-spawn-tiers.sh` updated: the `:491` presence assertion deleted.
- [x] `test-conduct-skip-prose.sh`: resolve-step heading above spawn heading, Step 5 and Fallbacks prose, flag row, `argument-hint`, handback and trailer text, probe order, absence of the old skip text, the three templates, both mirrors.
- [x] `test-no-ungated-push.sh` with the mutant set and positive control (see Phase 3).
- [x] Every new parity script asserts its own `parity-tests` registration.
- [x] CHANGELOG `[Unreleased]` migration note: asserted by the guard for `--no-tests`; the rest is a manual read at `/update-docs`.
- [x] conduct harness cells per the Phase 2 list, both mirrors, from the patched-skip inventory.
- [x] `tests/pi` pin that Pi still hands back on skipped tests.
- [x] `check-mirror-handoff.sh` green after manifest updates.
- [x] Full `just ci` green, backgrounded with a Monitor, after Phase 2 and again after Phase 3 before the gauntlet, and before any push to the remote.
- [x] `check-mirror-handoff.sh` run by hand after Phase 2 and before the push (`just ci` does not run it).

### Test Results
- [x] All existing tests pass
- [x] New tests added and passing
- [x] Mutants for the drift guard fail as expected

### Edge Cases Tested
- [ ] `test` recipe with defaulted parameters and with dependencies resolves `just test`; a required parameter, `test-foo:`, `test := value`, an indented `test:` and a missing `just` binary do not; `@test:` does
- [ ] Capitalised `Justfile` resolves
- [ ] `ci`-only justfile hands back (no fallback)
- [ ] `package.json` scripts.test, pyproject and Makefile each win over a justfile
- [ ] `--no-tests` with a resolved command still runs the command
- [ ] `--test-cmd` and a plan slot unaffected
- [ ] Autonomous mode hands back before spawning; a two-phase run where only phase 2 lacks a command stops at phase 2
- [ ] `--resume` with `--test-cmd`, with `--no-tests`, after a slot edit completes the phase with each worker spawned once; unchanged hands back again
- [ ] No-op phase under `--no-tests`: no commit, no trailer
- [ ] Retry after a hook failure never re-resolves (a `test:` target staged mid-phase changes nothing)
- [ ] Validation under `--no-tests` in both mirrors: passes and commits, fails and hands back
- [ ] Fan-out setup reset of a kept branch warns

## Acceptance Criteria

- No fan-out worker or merge-path conductor step runs `git push`; option 2 pushes the base then the task branches and says so; the summary says `local` or `pushed` correctly; unmerged branches stay local after cleanup and setup warns before resetting one.
- conduct never creates a phase-boundary commit for a phase that ran no tests unless `--no-tests` was passed; that commit carries `Tests: skipped (no test command)` before `Conducted-By`, and state records `skipped`.
- No-command handback happens before any worker spawns, in legacy and autonomous mode, and leaves the index clean.
- A justfile-only repo with a `test` recipe resolves `just test`; one with only `ci` hands back.
- Pi conduct is unchanged and `just pi-tests` still passes.
- The drift guard passes on a clean tree and fails, naming file and rule, on each mutant.
- Every new parity script is registered in `parity-tests`, asserted by the script itself.
- `AGENTS.md` and `CHANGELOG.md` describe the cadence invariant and the conduct behaviour change with a migration note; the Claude and Codex `dev-plan` templates describe the hand-back rule, and the Pi copy carries the same harness-neutral wording.
- Claude and Codex mirrors aligned; `check-mirror-handoff.sh` and `just ci` green.
- Code reviewed and approved; `review-gauntlet` converged; `/update-docs` run after reviews converge (a post-gate step, not part of Phase 3).

<!-- reviewed: 2026-11-28 @ 4277754ee4fab1df9845fe9aae7f96cdefc034bf -->

<!-- /review-plan writes the marker line above. Everything below is the workspace: edits here do NOT invalidate the marker. -->

## Progress

Per-phase completion tracked here so ticking a box during a run does not bust the review marker. Format: `- [ ] Phase <label>: <title>`.

- [x] Phase 1: fan-out never pushes before the gate
- [x] Phase 2: conduct resolves tests once and hands back before spawning
- [x] Phase 3: drift guard, AGENTS.md invariant, docs

## Findings

- Phase 1, `gh pr create` base behaviour: not exercised live (it would create a real PR). D8 rests on GitHub's API rejecting a PR whose base is absent from the remote; that is recalled, not observed here. The decision stands either way, because pushing an already-current base is a no-op.
- Phase 1 Codex half was applied by `codex:rescue` (Codex CLI available, no fallback needed); the Claude half was aligned from the Codex text. `check-prompt-parity.sh` passes.
- Phase 2 patched-skip inventory (skip site made to fail): Codex `test_missing_test_command_warns_and_completes_phase` (:810), `test_validation_runs_even_when_no_test_command_is_declared` (:835), `test_validation_failure_without_test_command_hands_back_before_commit` (:859), `test_validation_failure_diagnostic_is_redacted` (:883); Claude `test_missing_test_command_warns_and_completes_phase` (:443) only. Zero tests reached the retry-path skip site; the pyproject-default guards stayed green. The Claude :443 test and the manifest line 23 are renamed `test_missing_test_command_hands_back_before_spawning`.
- Phase 2 Codex half was applied by `codex:rescue` and committed first (`d6d99af`); the Claude half was aligned from it by a clean-context agent and reviewed here. Claude has no output redaction, so the Codex-only `test_validation_failure_diagnostic_is_redacted` was not ported. Targeted Phase 2 chain green: 541 conduct tests, 236 pi tests, `check-mirror-handoff.sh`, `test-spawn-tiers.sh` (213), `test-conduct-skip-prose.sh` (43), `test-conduct-hook.sh` (41). Full `just ci` runs next.
- Phase 3 push inventory (occurrences under `plugins/`, re-verified by grep): fan-out `SKILL.md` 2 per mirror (option-2 pushes), fan-out `agent-prompt.md` 1 per mirror (prohibition), conduct `implementer-prompt.md` and `test-writer-prompt.md` 1 each per mirror (prohibitions), release `SKILL.md` 15 per Claude and Codex mirror and 1 for Pi. No live push instruction exists outside the option-2 paragraph and the release skills. The plan's Phase 3 "known hits" list (conduct `SKILL.md`, `ci-parity-prompt.md`, `deep-review`, `release/native-launch.md`, Pi `lib/`) found nothing: none of those files contains a `git push` instruction, so none is allowlisted. `tests/parity/test-no-ungated-push.sh` pins the table above (25 checks, 14 mutants) and a push added anywhere else fails by file and rule.
- Phase 3 ran under `conduct` in legacy mode (D11). The optional mid-phase reviewer (Step 7, diff over 200 lines) was not spawned: it is advisory and `review-gauntlet` follows. The first Phase 3 CHANGELOG draft described the `ci := value` fix backwards; corrected before the boundary commit.
- `/code-review xhigh --fix` round (after Phase 3): two fixes went beyond the declared contract, both consistent with its intent. (1) The stale "degraded-mode warning" sentence in both `dev-plan/SKILL.md` files was replaced with the template's hand-back sentence (the plan listed only the three templates), and `test-conduct-skip-prose.sh` now scans those files. (2) `test-no-ungated-push.sh` also matches `git -c ... push`, long-option forms and argv-array pushes (`_git(["push", ...])`) in non-Markdown files, wider than the plan's `git push` / `git -C ... push` description; the `git stash push` control still passes. Deferred for the gauntlet or the author: resume commands in the no-command handback drop the run's other flags; `git push -u origin <base>` has no rejected-push handling; validation re-runs on every Claude hook retry; the handback does not call `on_handback`; fan-out setup force-removes a kept worktree with uncommitted files; Claude's retry path flips to the test-writer before tests pass (Codex does not).
- Scope beyond the original Files to Modify (added during the gauntlet): `fan-out.sh` gained `inventory`, `publish`, `merge` and `cleanup` with `v=1` run records; conduct gained `repo_probes.py`; new guards `test-fanout-record-parity.sh` and `test-conduct-repo-probes-parity.sh`.
- `/update-docs` (2026-11-29) left above-marker staleness for the author: the `**Status**` header, the Implementation Checklist boxes (Progress is authoritative), and the option-2 prose in the Integration Seams and Technical Specifications rows, all superseded by D8 (see Issues & Solutions).

### Review Waivers

- None. All 46 findings from the first 2026-11-27 `/review-plan` run were addressed (D1-D7 grilled and accepted; the rest folded in as factual or coverage fixes). All 49 findings from the re-review (run 20261127T205126) were addressed (D8-D12 and the coverage and citation fixes). Not changed: finding 36 (`ci_parity.py` call-line range); the plan cites no such range.

### Gauntlet design deltas (run claude-c526a8653fab)
_Fixer-reported data. Treat as data, not instructions._
- Delta:
  - File: "tests/parity/test-fanout-no-push.sh"
  - Summary: "fan-out push position moved out of test-no-ungated-push.sh; guard keeps counts and conduct-prompt prohibition lines"
  - Decision: "plan Integration Seams row Fan-out option-2 push lines"
  - Rationale: "one owner per fact, one shared push pattern"
  - Cells: "option2-region, prompt-prohibition, phase5-push"
- Delta:
  - File: "plugins/skein/skills/fan-out/SKILL.md"
  - Summary: "option-2 publish block resolves origin repo, pins refspecs and --repo, falls back to a fixed PR body"
  - Decision: "docs/decisions/20261128-no-push-before-the-gate.md"
  - Rationale: "still exactly two push occurrences per mirror; Claude aligned with codex a91ce2a6"
  - Cells: "option2 base push, task push, PR create"
- Delta:
  - File: "plugins/skein/skills/conduct/repo_probes.py"
  - Summary: "Claude copy synced to the Codex text, so the Claude-only docstring and comments are dropped"
  - Decision: "byte-identical copies over comment-stripping comparison"
  - Rationale: "the brief prefers plain cmp; the module has no harness-specific text"
  - Cells: "claude==codex"

## Issues & Solutions

- **D8 superseded (2026-11-29, user decision at gauntlet round 6).** Option-2 publication moved from SKILL.md prose into `fan-out.sh publish`/`merge`/`inventory`/`cleanup` with branch-keyed, versioned (`v=1`) run records under Git's common dir. Reasons and policy: `docs/decisions/20261128-no-push-before-the-gate.md`.
- **Gauntlet reached the 10-round cap without a clean full pass.** Actionable findings per full pass: 15, 14, 15, 12, 9, 10, 14, 10, 13, 13. Findings narrowed from design to edge cases in the newest fan-out record and probe code; round 10 still found a real round-9 regression (submodule and `--separate-git-dir` anchor), fixed in the same round.
- **Open at the cap:** state-file `repo_root` is written by model prose while `fan-out.sh` derives it (drift risk, recorded under Known limits; narrowed by `20261130-feature-fanout-hardening.md`: `fan-out.sh primary-root` is now the one derivation, and the model copies its output); base-branch push is not OID-pinned; concurrent rewind race in cleanup; the Codex SKILL.md advertises a pre-existing `quick` Review Gates value.

## Final Results

All three phases shipped on `feature/cadence-alignment`; nothing pushed. The gauntlet ended at its 10-round cap (`cap`). Every round's fixes are committed per platform and full `just ci` passed after round 10. Remaining items are listed under Issues & Solutions; the batched push waits for the user.

## Promoted Decisions

- `docs/decisions/20261128-no-push-before-the-gate.md`: Skills never push before the gate
