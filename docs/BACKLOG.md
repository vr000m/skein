# Backlog

Non-blocking follow-up work deferred from merged dev plans. Items here are not promises; they are candidates for a future branch when priorities line up.

Convention: group by originating feature. When an item lands, move it to the relevant changelog or dev plan and delete the entry here.

## /conduct (from `docs/dev_plans/20260422-feature-conduct-skill.md`, merged via PR #11)

### Product / scope

- **Skill namespacing** (`workflow:dev-plan`, `workflow:conduct`, …) — evaluate after conduct proves the workflow in practice.
- **Codex delegation-unavailable policy** — if some Codex environments cannot delegate, decide whether `/conduct` should degrade to main-session execution or hard-stop with a clear diagnostic.
- **Shared helper extraction** — if Claude/Codex helper modules drift enough to become a maintenance burden, extract a shared conduct helper library in a later refactor rather than during the initial Codex port.
- **LLM-based fix-loop classifier** — current design leans on the implementer's self-reported flag. If misrouting is common in practice, consider a tiny classifier call.

### Deferred architecture refactors (from `/deep-review` 2026-04-23)

- Extract a shared `_fix_iteration(opts, state, phase, respawn_role, hook_output)` helper so `_run_phase` and `_retry_after_hook_failure` stop duplicating the spawn→parse→test→cap→reset body.
- Replace the private `_CommitHookFailure` exception-as-control-flow with a `CommitOutcome` dataclass carrying `hook_failed` + `hook_output`, so `_commit_phase`'s documented return shape matches reality.
- Add a sweep in `scripts/check-sync.sh` (or a comment in all four sync scripts) warning when a global skill dir exists for a skill no longer listed in `MANAGED_SKILLS`. **Needs re-scoping (2026-09-03): `MANAGED_SKILLS` doesn't live in `check-sync.sh` — it's in `scripts/check-prompt-parity.sh` / `tests/parity/test-managed-skills-parity.sh`. `CLAUDE_ONLY_SKILLS` no longer exists anywhere in `scripts/`/`tests/` — it was retired after the original 2026-04/05 dev plans that mention it; drop it from any future implementation of this item.**

### Deferred follow-up from final branch `deep-review` (2026-04-23)

- Wire or remove the documented Step 7 reviewer path in Codex `/conduct`; the current conductor never spawns `role="reviewer"` even though the skill contract still describes that mid-phase review step.
- Make the Codex "sequential" strategy a real two-step flow instead of spawning implementer and test-writer in the same iteration-0 pass with only a different summary label.
- Unify the main success path and hook-retry completion path so handback strategy reporting cannot drift or lie after post-hook retries.
- Route all outward-facing diagnostics through the same redaction helper; validation, lint, stalled-test, and hook-failure handbacks still bypass the scrubber.

## Review output formats (from `docs/dev_plans/20261008-feature-review-output-formats.md`)

- **Pi follow-up** — `plugins/skein-pi` was out of scope for the plain-prose rule, the shared HTML `--report` flow, and the show-me review triggers. Pi has Pi-native rewrites with their own state (`.deep-review/latest-pi.json`, `lib/review_gauntlet.py`); port the three changes there in a separate branch.

## AI-writing signs (from `docs/dev_plans/20261104-feature-ai-writing-signs-refresh.md`)

- **Deterministic scanner** — a `scripts/ai-signs-scan.sh` plus a JSON lexicon that prints per-paragraph hit counts as input to `content-review`. Deferred so the taxonomy settles first and to avoid a second surface to keep in mirror parity.
- **Wire `tests/pi` into `just ci`** — done: `pi-tests` is in `ci:` and runs in the `gauntlet-a` CI group.
- **Refresh the dated vocabulary** — the reference lists approximate period buckets with a last-reviewed date; revisit when the source page's vocabulary section changes.

## in-your-own-words (from `docs/dev_plans/20261114-feature-in-your-own-words.md`)

- **Pi port** — `in-your-own-words` is not ported to `plugins/skein-pi` (listed as skipped in `tests/pi/test_skill_inventory.py`, like `plan-view`/`rfc-finder`/`spec-compliance`/`fan-out`). Port it in a separate branch with a Pi-native tool-name token set.
- **Stale "Codex has no suppression" for `plan-view` and `release`** — their Codex `SKILL.md` comments, the README `release` row and `docs/dev_plans/CODEX_MIRROR_BACKLOG.md` say Codex cannot suppress implicit invocation. Codex 0.169.0 supports `agents/openai.yaml` `policy.allow_implicit_invocation: false`; add sidecars for both (Codex half first via `codex:rescue`, per the mirror convention), then update those statements and the invocation-mode record.
- **`AGENTS.md` exceeds Codex's project-doc budget** — Codex loads only the first 32,768 bytes (`project_doc_max_bytes`); `AGENTS.md` is 46,327 bytes (45,883 on `main` before this branch), so everything past that, including the "Optional steering step" line, is invisible to Codex agents. Trim or split `AGENTS.md` (or raise `project_doc_max_bytes` in the repo's Codex config) in a separate change.
- **Consolidate `in-your-own-words` test duplication** — the neutral gate sentences are pinned in both contract tests and the mirror-parity test, so one wording change touches two `SKILL.md` files and two tests; limit the Codex test to Codex-only lines. The Axis-1 chaining guard is a cross-mirror check but lives in the Claude-only contract test and has no explicit allowlist; move it to its own test. The "3 of 16" count is pinned in both `test-in-your-own-words-docs.sh` and `test_release_skill_contract.py`; keep only the latter. (Round 1 of `review-gauntlet`, deferred as Minor.)

## CI restructure (from `docs/dev_plans/20261201-feature-ci-restructure.md`)

- **Pin workflow action refs to commit SHAs** — `.github/workflows/ci.yml` uses `actions/checkout@v4`, `astral-sh/setup-uv@v6`, `extractions/setup-just@v3` and `actions/setup-node@v4`, which float on major tags; a retagged release changes what CI runs with no repo change. The plan and the AGENTS.md **Pins** paragraph keep action refs outside the pin policy, so pinning them is a policy change, not a fix. SHAs resolved on 2026-12-03 for the current tags: `actions/checkout` v4 `11d5960a326750d5838078e36cf38b85af677262`, `astral-sh/setup-uv` v6 `d0cc045d04ccac9d8b7881df0226f9e82c39688e`, `extractions/setup-just` v3 `f8a3cce218d9f83db3a2ecd90e41ac3de6cdfd9b`, `actions/setup-node` v4 `49933ea5288caeca8642d1e84afbd3f7d6820020`. Pinning also needs `tests/ci/test-tool-pins.sh`'s `FLOATING_ACTIONS` list and the AGENTS.md wording changed. (Round 3 of `review-gauntlet`, quarantined.)

## Root-cause stop rule (from `docs/dev_plans/20261220-feature-root-cause-stop-rule.md`)

Deferred from review-gauntlet round 1 as quarantined Guardrail 1 conflicts with the plan; each needs a plan decision first.

- **Direct resume gaps** — `--resume --ledger --target` admits only an open stop, so a run interrupted after `--check` but before `--record`, or after a waived stop, has no documented recovery once HEAD has advanced into a new auto-scope generation.
- **Duplicate plan parser** — `root-cause-stop.sh --scope-check` reimplements `scripts/plan-scope-detect.sh`'s fence and column-zero heading logic; share one scanner (it needs a fence-membership result) or pin equivalence with a fixture test.
- **Two ledger-direct entries** — `--resume --repair-triage` sits beside the stop-answer entry and the user must know the stop state to pick one; fold both into one entry that reads the stop record and dispatches.
- **Other firing keys at `--record`** — only the lowest firing key is recorded; a resumed run reruns `--check` before any gate and records the next key one round earlier than an uninterrupted run would. Pick one rule and test two keys firing across a triage.

Deferred from review-gauntlet round 3 (grilled decisions D5 and D6, plus two quarantined findings):

- **Two checkout-root lookups** — `root-cause-stop.sh` derives the checkout from the ledger path, while `state-path-guard.sh`'s `gauntlet_checkout_root` resolves it through Git (and `convergence-ledger.sh` has `ledger_in_current_checkout`). The stop-answer branch check is already in the script; unify the root lookups into one helper shared with the convergence ledger.
- **Resume routing as a script mode** — after a stop, the SKILL.md resume table (seven rows) re-derives checks `root-cause-stop.sh` already makes. Add a `--resume-action` mode that prints the next step from the stop record, in both mirrors, and reduce the prose to calling it.
- **`gh pr view` repository selection** — scope resolution and the design-delta sink call `gh pr view` with ambient repository selection, so `GH_REPO` can name another repository. Environment variables are trusted input; passing `--repo` derived from the bound checkout's remote would close it.
- **Legacy `triage-report.json` fallback** — the sink still reads a round's single `triage-report.json` when exactly one stop qualifies, though no release wrote that name. Kept per grilled decision D2; drop it once no ledger written before per-stop reports remains.

Deferred from review-gauntlet round 5 (grilled decision D11):

- **Split `state-path-guard.sh`** — the containment-policy module now also holds the clean-Git helpers, the checkout-root lookup, the shared state lock and two atomic-write helpers. Move those into a separate byte-mirrored lib file so the module returns to path policy.
- **`write-root-causes.sh` takes `--run-dir`** — its readers (`root-cause-stop.sh`, `findings-ledger.sh`) take `--ledger` and derive the run directory themselves; switch the writer to `--ledger` so both sides share one derivation.

Deferred from review-gauntlet round 7 (quarantined; the final round under grilled decision D14):

- **Rename the stop lock to a ledger lock** — `gauntlet_with_stop_lock`, `.root-cause-stop.lock` and `GAUNTLET_STOP_LOCK_TOKEN` now serialize every ledger write, not just stop mutations, so a plain append contends with triage under a stop-specific name. Rename them (for example `gauntlet_with_ledger_lock` and `.ledger.lock`) together with the `state-path-guard.sh` split above.
- **Unicode-normalized triage path matching** — on macOS with `core.precomposeUnicode=true`, `root-cause-stop.sh`'s streamed path matcher compares bytes, so a decomposed cluster path such as `café.txt` misses its composed skip-worktree or ignored Git entry. The earlier literal pathspec lookup normalized it. Normalize to the form Git reports before comparing, and test both forms. (Residual from the round-7 second review.)
- **Whitespace-only phase titles** — `### Phase 9:` followed only by spaces or NBSP counts as a phase in both `conduct/parser.py` and the scope check. A strict rule needs both parsers changed together. (Residual from the round-7 second review.)
- **Triage-input fallback permission check** — when `TMPDIR` is unusable, the private triage-input directory falls back to the guarded round directory without the world-writable, non-sticky parent check that the `TMPDIR` path applies. Apply the same check, or refuse. (Residual from the round-7 second review.)
