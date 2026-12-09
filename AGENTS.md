# Skein

Skein provides namespaced skills for Claude Code, Codex and Pi. Use the [contributor reference](docs/contributor-reference.md) for detailed CI, architecture, release and skill workflow contracts.

## Contributing Hygiene

These rules apply to every contributor and agent working in this repo, independent of any personal `~/.claude/CLAUDE.md`.

- **Work on feature branches.** Never commit directly to `main`: branch, implement, update docs, then open a PR.
- **Never `git add -A`, `git add --all`, or `git add .`.** They sweep untracked scratch and dev-plan files into commits. Stage explicit paths. A PreToolUse hook blocks these for Claude Code, but the rule holds regardless of harness.
- **Never squash-merge PRs.** Use `gh pr merge --merge --delete-branch` so individual commit history survives.
- **Check staged files for secrets before committing** — PII, private keys, credentials, tokens. Never commit them.
- **Run `ruff format` AND `ruff check` before pushing Python changes**, not just `check`.
- **Run `just ci` before opening or updating a PR**, and background it (a full run exceeds a 2-minute foreground timeout).

### Commit & push cadence

Commit at verified checkpoints (a finished logical unit with lint and targeted tests green) on a feature branch; push only at a gate: the full local suite is green and the work is converged, or the user asks for CI. Skills never push on their own, so a skill prompt must not tell an agent or the conductor to `git push`. The allowlisted exceptions are the `release` skills (tag push, after explicit confirmation), the two pushes in each mirror's `fan-out.sh publish` (the base branch, then the approved task tip OID, run from the base branch's checkout root after the user picks option 2; the fan-out SKILL.md files hold no push), and existing "Do NOT run `git push`" prohibitions. `tests/parity/test-no-ungated-push.sh` pins the per-file push counts under `plugins/`; `fan-out.sh` is the only non-Markdown file exempt from zero tolerance, at a pinned count of two. A new push needs a deliberate allowlist edit. `just push` runs `ci-fast` before `git push` and does not satisfy the push-cadence gate.

### Comment policy

Comment only a non-obvious why. Never add a comment that restates the code, and never add a comment that excuses a hack: fix the hack, or report it.

- Exempt: docstrings, linter and type pragmas, license headers, and TODOs that link an issue (a full issue URL or `#N`).
- When you touch code, delete a touched comment only if it is a tautology or stale and lies inside a hunk or function the change already touches. No sweeping cleanup; minimal impact still applies.
- The Documentation Lens reports an added excuse comment (hack, workaround, temporary, "for now", or a TODO without an issue link) as an Important finding whose summary begins with exactly `Excuse:`. It reports a tautology or a stale comment as Minor.
- A comment that records a cross-file or long-lived decision stays in place. Report it as `Decision candidate: <file:line> <why>` so a person can promote it. Where a comment would explain a design choice a record covers, point at the record instead: `see docs/decisions/<file>` (the form is defined in `docs/decisions/README.md`).

## Commands

```bash
just check-sync                  # canonical scripts/ <-> bundled skill scripts byte-identity
just check-prompt-parity         # Claude vs Codex SKILL.md prompt parity (bundle skills)
just check-trunk-snippet-parity  # trunk-resolution snippet parity
just bundle-appliers             # Regenerate the bundled auto-fix pipeline inside each skill
just parity-tests                # Bundle, mirror, release and workflow contracts (includes parity-tests-release-preflight)
just gauntlet-tests              # Review gates, ledger, reports, design deltas, gate-timeout (expiry), lens-budget (scaling), regression-stop (terminal gate), finding-key (stable hash), status-row (rendering)
just lens-tests                  # disk-first lens results: persist-lens-result + collect-lens-results + --from-collector state + deep-review/review-plan SKILL.md shape (both mirrors)
just release-script-tests         # Release library, schema, template and read-only release preflight checks
just reconciliation-tests        # Reconciliation parity + fixture + renderer + determinism suite + review-plan state persistence + report-template lint
just lint-scripts                # shellcheck + shfmt on scripts/ and review-gauntlet's lib/
just plugin-tests                # Plugin-level guards + skill-script guard suites: CLAUDE.md hygiene + manifest checks (incl. AGENTS.md recipe registration and the skein both-manifests-equal-version check, `test-release-manifests.sh`) + temp-path lint + fan-out slug/base-branch guards
just noqa-probe                  # Diagnostic (not a suite member): does ~/.claude/hooks/format-on-edit.sh strip `# noqa`? Hook is sync-computer-owned
just lint-python                 # ruff format --check + ruff check (rule set = ruff defaults at the `SKEIN_CI_RUFF` pin in `ci-tools.env`; docs/ excluded, see ruff.toml)
just lint                        # lint-python + lint-scripts
just pytest-tests                # conduct + plan-view + fan-out pytest suites, one invocation per skill per mirror
just pi-tests                    # Pi mirror suites (tests/pi): extension/package guards and the Pi release skill's prose pins
just site-tests                  # skein.sh site guards: every skill on the site once, graph refs resolve, install commands match README, CSP-clean pages
just site-build                  # site-tests + `wrangler deploy --dry-run` (validates the bundle, uploads nothing)
just site-preview [port]         # Local preview of site/ via `wrangler dev` (default port 8787)
just site-deploy                 # Test and deploy the site from a clean main by default
just comment-count               # Count added comment lines against main
just check-decisions             # Validate docs/decisions records (headers, status, reciprocal supersession links, `Applies to` globs; scripts/check-decisions.sh, the canonical copy of the validator update-docs bundles). Passes when the folder is absent. Part of `just ci`
just check-ci-coverage           # Compare the CI group map with the full just ci recipe
just ci-group NAME               # Run the recipes for one named CI group
just pytest-py313-tests          # CI-only Python 3.13 gauntlet and pytest checks
just ci-tests                    # CI selection, coverage, pins, workflow and push guard tests
just ci-fast                     # The `core` group only (lint, sync and decision checks, coverage proof): the fast tier, `just ci-group core`
just ci-normal                   # Run the locally applicable CI groups selected for the diff
just ci-select [ARGS]            # Print the groups a change set selects (`scripts/ci-select.sh`), e.g. `just ci-select --base origin/main`
just push [REMOTE] [REFSPEC]     # Run ci-fast and perform a guarded push
just ci                          # Run the full local lint, sync and test gate
```

Requires `brew install just jq uv`. The lint recipes use `uv tool run` with the versions in `ci-tools.env`. Action refs float on major tags. See [CI and command contracts](docs/contributor-reference.md#ci-and-command-contracts) for tool pins, suite coverage and the push guard.

- `just ci-fast` runs the core group. `just ci-normal` runs the locally selected groups. `just ci` is the full local gate. The `py313` group runs only in CI.
- A green `ci-complete` proves tests ran only when the `group (<name>)` legs are present. Draft or skipped runs can be green without tests.
- `scripts/ci-last-full-run.sh <sha> [--max-age-days N]` checks for a successful full CI run on the exact release SHA. Exit codes are 0/1/2/3 for found, absent, invalid invocation or checkout, and lookup or group-map failure. On success stdout contains the run id alone. Its test seams are `SKEIN_TEST_NOW`, `SKEIN_TEST_HEAD` and `SKEIN_TEST_LEGS_FILE`.
- GitHub can disable the weekly workflow after 60 days without activity. The developer cutting the release checks for a green full run.

## Architecture

- Edit Claude skills in `plugins/skein/skills/`, Codex skills in `plugins/skein-codex/skills/`, and Pi skills in `plugins/skein-pi/skills/`. The plugin trees are authoritative. Reinstall through the harness after changes to update a live installation.
- Edit canonical shared scripts under `scripts/`, register new bundles in `scripts/lib/bundle-map.sh`, and regenerate with `just bundle-appliers`. Check byte identity with `just check-sync`. Review-gauntlet's hand-authored `lib/` has a separate mirror parity contract.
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
2. `skein:conduct` walks a reviewed plan. Use `**Impl files:**`, `**Test files:**`, `**Test command:**`, optional `**Validation cmd:**` and optional `**Goal:**` (injected as `{{PHASE_GOAL}}`). On Claude and Codex, conduct hands back before spawning when the test command does not resolve. `--no-tests` is the explicit opt-in.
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

## Gotchas

- Use canonical `scripts/marker.py` for hash rules and the bundled `write-review-marker.py` to sign plans. The lifecycle mask covers the values of the first unfenced `**Status**:` and `**Completed**:` lines. Both lines must exist for a lifecycle edit. Keep all 12 copies byte-identical. All three harness plugins must be at 0.15.0 or later before any plan is re-signed. Pi has no version field: install the release tag `v0.15.0` or its commit SHA, and do not sign a plan from a Pi local checkout of this branch before the release.

- Keep lens state one writer per attempt file and aggregate only through `collect-lens-results.sh`. See the [full workflow invariants](docs/contributor-reference.md#gotchas).
