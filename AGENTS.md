# Skein

Skein provides namespaced skills for Claude Code, Codex and Pi. Use the [contributor reference](docs/contributor-reference.md) for detailed CI, architecture, release and skill workflow contracts.

## Contributor rules

Claude (project hook `.claude/hooks/block-add-all.sh`) blocks literal sweeping `git add` in agent Bash calls. Pi has the same guard, off by default: export `SKEIN_PI_BLOCK_GIT_ADD_ALL=1` when contributing from Pi. This checkout ships no Codex guard, so Codex relies on this prose.

- Work on a feature branch. Stage explicit paths; never `git add -A`, `--all` or `.`.
- Check staged files for secrets, PII and keys before committing. The optional pre-commit gitleaks hook catches keys and tokens, not PII.
- Commit at verified checkpoints. Push only at a gate: the full local suite is green and the work has converged, or the user asks for CI. Skills may push only through the exceptions `tests/parity/test-no-ungated-push.sh` pins.
- Run `just ci` before opening or updating a PR.
- Comment only a non-obvious why; never a comment that restates the code or excuses a hack.

## Commands

```bash
just check-sync                  # canonical scripts/ <-> bundled skill scripts byte-identity
just check-prompt-parity         # Claude vs Codex SKILL.md prompt parity (bundle skills)
just check-trunk-snippet-parity  # trunk-resolution snippet parity
just bundle-appliers             # Regenerate the bundled auto-fix pipeline inside each skill
just parity-tests                # Bundle, mirror, release and workflow contracts, and the split-skill structure (includes parity-tests-release-preflight)
just gauntlet-tests              # Review gates, ledger, reports, design deltas, gate-timeout (expiry), lens-budget (scaling), regression-stop (terminal gate), finding-key (stable hash), status-row (rendering), root-cause key and per-round capture, root-cause stop rule and triage record, auto-chain ledger selection
just lens-tests                  # disk-first lens results: persist-lens-result + collect-lens-results + --from-collector state + lens prompt renderer + render recipes + deep-review/review-plan SKILL.md shape (both mirrors)
just release-script-tests         # Release library, schema, template and read-only release preflight checks
just reconciliation-tests        # Reconciliation parity + fixture + renderer + determinism suite + review-plan state persistence + report-template lint
just lint-scripts                # shellcheck + shfmt on scripts/ and review-gauntlet's lib/ and steps/
just plugin-tests                # Plugin-level guards + skill-script guard suites: the `git add -A` hook guard + manifest checks (incl. AGENTS.md recipe registration and the skein both-manifests-equal-version check, `test-release-manifests.sh`) + temp-path lint + fan-out slug/base-branch guards, fan-out worker permission mode + the state-schema page's field and status lists against the code (`test-state-schema-doc.sh`) + an inherited CDPATH changing no canonical script or sourced lib (`test-scripts-cdpath.sh`)
just noqa-probe                  # Diagnostic (not a suite member): does ~/.claude/hooks/format-on-edit.sh strip `# noqa`? Hook is sync-computer-owned
just lint-python                 # ruff format --check + ruff check (rule set = ruff defaults at the `SKEIN_CI_RUFF` pin in `ci-tools.env`; docs/ excluded, see ruff.toml)
just lint                        # lint-python + lint-scripts
just pytest-tests                # conduct + plan-view + fan-out pytest suites, one invocation per skill per mirror
just docs-tests                  # Every other test that reads the README, AGENTS.md, the changelog or docs/: what a docs-only change runs besides plugin-tests, site-tests and core
just pi-tests                    # Pi mirror suites (tests/pi): extension/package guards and the Pi release skill's prose pins
just site-tests                  # skein.sh site guards: every skill on the site once, graph refs resolve, install commands match README, CSP-clean pages
just site-build                  # site-tests + `wrangler deploy --dry-run` (validates the bundle, uploads nothing)
just site-preview [port]         # Local preview of site/ via `wrangler dev` (default port 8787)
just site-deploy                 # Test and deploy the site from a clean main by default
just comment-count               # Count added comment lines against main
just check-decisions             # Validate docs/decisions records (headers, status, reciprocal supersession links, `Applies to` globs; scripts/check-decisions.sh, the canonical copy of the validator update-docs bundles). Passes when the folder is absent. Part of `just ci`
just check-plan-vocabulary       # Plan Status/Completed vocabulary lint over docs/dev_plans plus its fixture suite (tests/plugin/test-plan-vocabulary-lint.sh). Part of `just ci-fast` and `just ci`
just check-ci-coverage           # Compare the CI group map with the full just ci recipe
just ci-group NAME               # Run the recipes for one named CI group
just pytest-py313-tests          # CI-only Python 3.13 gauntlet and pytest checks
just ci-tests                    # CI selection, coverage, pins, workflow, push guard and parallel runner tests
just ci-fast                     # The `core` group only (lint, sync, decision and plan-vocabulary checks, coverage proof): the fast tier, `just ci-group core`
just ci-normal                   # Run the CI groups the diff selects, side by side, minus the CI-only ones
just ci-parallel [GROUP...]      # The full local gate with every CI group running at once, or only the named groups; same recipes as `just ci`
just ci-select [ARGS]            # Print the groups a change set selects (`scripts/ci-select.sh`), e.g. `just ci-select --base origin/main`
just push [REMOTE] [REFSPEC]     # Run ci-fast and perform a guarded push
just ci                          # Run the full local lint, sync and test gate
```

Requires `brew install just jq uv`. The lint recipes use `uv tool run` with the versions in `ci-tools.env`. Action refs float on major tags. See [CI and command contracts](docs/contributor-reference.md#ci-and-command-contracts) for tool pins, suite coverage and the push guard.

- `just ci-fast` runs the core group. `just ci-normal` runs the groups the diff selects: a docs-only change runs `core` and `docs`, a change outside `release` skips `parity-release`, and one outside `review-gauntlet`, `conduct` and `tests/gauntlet/` skips `gauntlet-c`; shared `scripts/`, the `justfile` and unmapped paths select every group. `just ci` is the full local gate, and `just ci-parallel` runs the same recipes with the groups side by side. The `py313` group runs only in CI.
- A green `ci-complete` proves tests ran only when the `group (<name>)` legs are present. Draft or skipped runs can be green without tests.
- `scripts/ci-last-full-run.sh <sha> [--max-age-days N]` checks for a successful full CI run on the exact release SHA. Exit codes are 0/1/2/3 for found, absent, invalid invocation or checkout, and lookup or group-map failure. On success stdout contains the run id alone. Its test seams are `SKEIN_TEST_NOW`, `SKEIN_TEST_HEAD` and `SKEIN_TEST_LEGS_FILE`.
- GitHub can disable the weekly workflow after 60 days without activity. The developer cutting the release checks for a green full run.

## Architecture

- Edit Claude skills in `plugins/skein/skills/`, Codex skills in `plugins/skein-codex/skills/`, and Pi skills in `plugins/skein-pi/skills/`. The plugin trees are authoritative. Reinstall through the harness after changes to update a live installation.
- Six skills (`conduct`, `deep-review`, `release`, `review-gauntlet`, `review-plan`, `update-docs`) keep a short `SKILL.md` and move step detail into `references/*.md` and `steps/*.sh` (Claude and Codex). Contract tests read the text that `scripts/assemble-skill.py` puts back together. See [split skills](docs/contributor-reference.md#split-skills-a-short-core-plus-step-files).
- Edit canonical shared scripts under `scripts/`, register new bundles in `scripts/lib/bundle-map.sh`, and regenerate with `just bundle-appliers`. Check byte identity with `just check-sync`. Review-gauntlet's hand-authored `lib/` has a separate mirror parity contract.
- State files (gauntlet ledger, `findings.json`, conduct state, Pi ledger and findings) are documented in [`docs/state-schema.md`](docs/state-schema.md). Change a writer's fields or statuses and that page together.
- Keep the harness-specific path and dispatch conventions. Claude uses `${CLAUDE_PLUGIN_ROOT}/skills/<name>/scripts/` and `Agent`. Codex uses `"$SKILL_DIR"/scripts/` and `spawn_agent`. See [path-resolution details](docs/contributor-reference.md#path-resolution-idiom-harness-divergent).
- Global Claude instructions and hooks belong to sync-computer. Global Codex instructions belong to the `skills.md` repo. See the [authority model](docs/contributor-reference.md#authority-model).

### Model/Effort Policy

Use the strongest model at high effort for judgment, a cheaper tier for implementation and testing, and the cheapest tier for factual lookups. On Claude, set `model` and `effort` explicitly. On Codex, use the harness-selected model and request the appropriate `reasoning_effort` when supported. See the [full policy and census](docs/contributor-reference.md#modeleffort-policy).

### Auto-fix tier (opt-in)

Review is advisory by default. `--auto-fix=trivial` applies only the kinds in `scripts/auto-fix-allowlist.json`. See the [bundling and state contracts](docs/contributor-reference.md#auto-fix-tier-opt-in).

## Plugin install

Use the harness plugin CLI. See the [install and refresh commands](docs/contributor-reference.md#plugin-install).

### Cutting a release

Promote the changelog and bump both plugin manifests in the release-bearing PR. Use `/release preflight X.Y.Z` for a report-only changelog and manifest check and an advisory notes-size estimate. Once it is merged and local `main` is at the release SHA, check the workflow with `gh workflow list --all --json path,state` and re-enable it with `gh workflow enable ci.yml` if disabled. Confirm a full run with `scripts/ci-last-full-run.sh <sha>` before invoking `skein:release X.Y.Z`. The skill handles tag and release mutations after confirmation. See the [full release procedure](docs/contributor-reference.md#cutting-a-release).

## Skill Workflow

1. `skein:dev-plan create feature xyz` captures repo facts and the implementation contract. `skein:review-plan` checks that contract before implementation.
2. `skein:conduct` walks a reviewed plan. Use `**Impl files:**`, `**Test files:**`, `**Test command:**`, optional `**Validation cmd:**` and optional `**Goal:**` (injected as `{{PHASE_GOAL}}`). On Claude and Codex, the header field `**App Check:** required` makes conduct run the changed app before it finishes, and conduct hands back before spawning when the test command does not resolve. `--no-tests` is the explicit opt-in.
3. `skein:fan-out` can run independent tasks on local task branches. Its worktree discovery requires Git 2.36 or newer. Use the approved base and task tip OID for any merge or publish operation.
4. `skein:deep-review` reviews implementation. `skein:review-gauntlet` chains supported gates and can be selected via the plan's `**Review Gates:**` field. Use `skein:update-docs` before opening or updating a PR.

Optional steering step (unnumbered, before `skein:grill` / `skein:review-plan`): `skein:in-your-own-words` — user-invoked only (`/skein:in-your-own-words` on Claude, `$in-your-own-words` on Codex). Restates your steering input as Sources read / Goal / Problem / Ask / Guesses / Gaps and hard-stops until you explicitly confirm, so a misread is caught before it becomes a plan edit or an interview. Persists nothing; no skill chains into it.

Review a plan that touches both harness mirrors once in Claude and once in Codex, in separate sessions, and reconcile the findings before implementation. Keep delegation to one level per orchestrator tree. See [skill workflow details](docs/contributor-reference.md#skill-workflow).

## Review Checklist

Use this section for project-specific won't-fix and analysis-error patterns that deep review should suppress on future runs. Keep entries stable, specific, and dated.
Format: `- **[Category] disposition**: description (YYYY-MM-DD)`

- **[Architecture] won't-fix**: two skill copies per harness (`plugins/skein/skills/` and `plugins/skein-codex/skills/`) retained for dispatch-idiom divergence (2026-03-17, scope updated 2026-05-26 for plugin layout)
- **[Architecture] won't-fix**: harness-divergent path-resolution idiom (Claude `${CLAUDE_PLUGIN_ROOT}` substitution vs Codex `$SKILL_DIR` env-export) is the working contract — do not collapse to a single anchor form (2026-05-25)
- **[Security] won't-fix**: `scripts/audit-auto-fix-eligibility.sh`'s `resolve_path` accepts absolute paths from the untrusted finding envelope (used only for a read-only line-content drift check, never a write); tightening it to the applier's stricter `resolve_repo_path` containment guard breaks `tests/reconciliation/test-renderer.sh`'s `audit-then-render-end-to-end` test, which intentionally audits fixture files living outside the repo tree via absolute path. Residual risk is a low-value file-read oracle — the applier independently re-verifies with its own strict guard before any write, so no write-path exposure exists (2026-07-10)
- **[Architecture] won't-fix**: no automated test enumerates `SKILL.md` files carrying `disable-model-invocation: true` and asserts no other skill's prose references them by `/name`/`skein:name` (would harden the Axis-1 chaining invariant from `docs/dev_plans/20260711-chore-skill-invocation-mode-audit.md`). A naive grep-based version was deliberately not built: the plan's own Phase 0 raw-grep pass found ~30 hits per mirror, most of them descriptive cross-references rather than real chaining edges (e.g. `dev-plan/SKILL.md`'s prose mentions of `/plan-view`), so a hard-fail grep test would false-positive on exactly the kind of reference the audit already triaged as safe. A correct version needs an allowlist of known-descriptive references, which is out of scope until a second skill is proposed for `disable-model-invocation` (2026-07-12). Update 2026-11-14: `in-your-own-words` is that skill, and it got a single-skill guard (`tests/parity/test-in-your-own-words-contract-claude.sh` asserts no other skill file names it); the general enumerator is still unbuilt, and `plan-view`/`release` remain unguarded
- **[Logic] analysis-error**: the BACKLOG SIM102 entry was removed because commit 5397b175 (an ancestor of this branch) fixed it; ruff passes (2026-12-03)
- **[Logic] won't-fix**: review-gauntlet's `root-cause-stop.sh` `--commit-triage` and `--resume-triage` do not defend against concurrent operator actions on the same checkout while they run (a branch switch, a manual commit, a manual commit that reproduces the triage tree after a hook rejected the original), the operator's own hooks acting adversarially (a hook that sets assume-unchanged and edits a file), or two steps of one gauntlet run executing at once (such as `--prepare-round` while the fixer-report publisher runs). The stop lock and the final HEAD check are the only guarantees; a commit with the recorded tree on `start_oid` on the stop branch is the triage commit by definition, so no commit OID is persisted before the close (the closed stop then records `triage_commit`) (grilled decision D12, 2026-12-25)

## Gotchas

- Use canonical `scripts/marker.py` for hash rules and the bundled `write-review-marker.py` to sign plans. The lifecycle mask covers the values of the first unfenced `**Status**:` and `**Completed**:` lines. Both lines must exist for a lifecycle edit. Keep all 12 copies byte-identical. All three harness plugins must be at 0.15.0 or later before any plan is re-signed. Pi has no version field: install the release tag `v0.15.0` or its commit SHA, and do not sign a plan from a Pi local checkout of this branch before the release.

- Keep lens state one writer per attempt file and aggregate only through `collect-lens-results.sh`. See the [full workflow invariants](docs/contributor-reference.md#gotchas).
