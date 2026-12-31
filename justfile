set dotenv-load := true

# Default interpreter for every uv-launched Python. The env() form lets an
# inherited UV_PYTHON win in nested `just` calls (a plain literal would
# override it, so the `py313` CI-only group could never reach 3.13). The
# literal is the SKEIN_CI_PY pin in ci-tools.env; tests/ci compares them.
export UV_PYTHON := env("UV_PYTHON", "3.12")

# Skein ships as two Claude Code marketplace plugins (skein/, skein-codex/)
# under plugins/. Installation is via `/plugin install skein` (Claude Code)
# and `codex plugin add skein@<marketplace>` (Codex), not through repo
# scripts. The recipes below cover parity, drift, and bundle regeneration
# only — there are no sync/promote/bootstrap workflows.

check-sync:
    ./scripts/check-sync.sh

# Verify rubric.md and *-prompt.md parity plus normalized release workflows
# between the skein (Claude) and skein-codex mirrors.
check-prompt-parity:
    ./scripts/check-prompt-parity.sh

# Verify each form of the trunk-resolution snippet is byte-identical across its copies
check-trunk-snippet-parity:
    ./scripts/check-trunk-snippet-parity.sh

# Regenerate the bundled auto-fix pipeline inside each skill's scripts/ subtree
bundle-appliers:
    ./scripts/bundle-appliers.sh

# Run every parity guard: bundle/allowlist byte-identity, prompt/release contracts,
# auto-fix orchestration, marker parity, and managed-skill/cleanup regressions.
# `release-baseline-check` is deliberately NOT invoked here: it is a coverage
# gate, not a parity guard, and it is already a direct dependency of `ci:` —
# registering it on both paths ran the (slow) pytest collection twice per run.
parity-tests: parity-tests-scripts parity-tests-release parity-tests-pytest parity-tests-release-preflight

# Parity shards. Each is a plain linewise command list: `check-prompt-parity.sh`
# stays the first command of the first shard (test-prompt-parity-extended.sh
# copies the justfile into a fake root and expects its failure text first).
# Shard contents are balanced on the Ubuntu timings in
# tests/ci/fixtures/timings.txt: tests/release/test-scripts.sh alone is about
# ten minutes, so it is the only slow member of the release shard. The release
# preflight test is its own recipe so the `pytest` group (the lightest) runs it.
parity-tests-scripts:
    ./scripts/check-prompt-parity.sh
    bash tests/parity/test-applier-bundle-parity.sh
    bash tests/parity/test-allowlist-byte-identity.sh
    bash tests/parity/test-auto-fix-orchestration-contract.sh
    bash tests/parity/test-handoff-ignores-auto-fix.sh
    bash tests/parity/test-plan-status-parity.sh
    bash tests/parity/test-no-manual-apply-fallback.sh
    bash tests/parity/test-anchor-path-with-spaces.sh
    bash tests/parity/test-conduct-marker-parity.sh
    bash tests/parity/test-conduct-repo-probes-parity.sh
    bash tests/parity/test-prose-rule-claude.sh
    bash tests/parity/test-prose-rule-codex.sh
    bash tests/parity/test-show-me-triggers-claude.sh
    bash tests/parity/test-show-me-triggers-codex.sh
    bash tests/parity/test-in-your-own-words-docs.sh
    bash tests/parity/test-in-your-own-words-contract-claude.sh
    bash tests/parity/test-in-your-own-words-contract-codex.sh
    bash tests/parity/test-in-your-own-words-mirror-parity.sh
    bash tests/parity/test-ai-writing-signs-contract.sh
    bash tests/parity/test-marker-parity.sh
    bash tests/parity/test-spawn-tiers.sh
    bash tests/parity/test-fanout-no-push.sh
    bash tests/parity/test-fanout-branch-guard.sh
    bash tests/parity/test-fanout-record-parity.sh
    bash tests/parity/test-conduct-skip-prose.sh
    bash tests/parity/test-no-ungated-push.sh
    bash tests/parity/test-managed-skills-parity.sh
    bash tests/parity/test-prompt-parity-extended.sh
    bash tests/parity/test-state-dir-registration.sh
    bash tests/parity/test-release-lagging-mirror.sh

parity-tests-release:
    bash tests/release/test-lib.sh
    bash tests/release/test-golden-schema.sh
    bash tests/release/test-scripts.sh
    bash tests/release/test-a2-a25-contract.sh
    bash tests/release/test-presence-differential.sh
    bash tests/release/test-editorial-preflight.sh

# Split out of parity-tests-release so the CI `pytest` group runs it instead of
# the already-slow parity-release shard.
parity-tests-release-preflight:
    bash tests/release/test-release-preflight.sh

parity-tests-pytest:
    uv run --with pytest python -m pytest tests/parity/test_skill_md_presence.py -q
    uv run --with pytest python -m pytest tests/parity/test_split_skills.py -q
    uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py -q
    uv run --with pytest python -m pytest plugins/skein-codex/skills/release/tests/test_executable_policy.py -q
    uv run --with pytest python -m pytest tests/parity/test_delete_skills.py -q
    bash tests/auto-fix/test-review-plan-marker-write.sh

# Run the review-gauntlet test suite (schema + injection coverage, plus the
# skill-shape, convergence, reuse-wiring, marker, and hook tests).
gauntlet-tests: gauntlet-tests-a gauntlet-tests-b gauntlet-tests-c

# Gauntlet shards (balanced on tests/ci/fixtures/timings.txt: test-design-deltas.sh
# is the slow member of the first shard, test-gate-timeout.sh of the second).
# test-root-cause-stop-rule.sh is one long script whose sections read each other,
# so it cannot be split and is the third shard on its own.
gauntlet-tests-a:
    uv run --with pytest python -m pytest tests/gauntlet/test_codex_agent_api.py -q
    uv run --with pytest python -m pytest tests/gauntlet/test_native_gates.py -q
    uv run --with pytest python -m pytest tests/gauntlet/test_auto_chain_entry.py -q
    bash tests/gauntlet/test-goal-field-schema.sh
    bash tests/gauntlet/test-goal-injection.sh
    bash tests/gauntlet/test-comment-policy-briefs.sh
    bash tests/gauntlet/test-goal-docs.sh
    bash tests/gauntlet/test-gauntlet-skill-shape.sh
    bash tests/gauntlet/test-design-deltas.sh

gauntlet-tests-b:
    bash tests/gauntlet/test-design-delta-sink-codex.sh
    bash tests/gauntlet/test-design-delta-sink-claude.sh
    bash tests/gauntlet/test-design-delta-sink-state-contract.sh
    bash tests/gauntlet/test-pr-base-merge-base.sh
    bash tests/gauntlet/test-convergence-ledger.sh
    bash tests/gauntlet/test-run-gate.sh
    bash tests/gauntlet/test-reuse-wiring.sh
    bash tests/gauntlet/test-review-gates-marker.sh
    bash tests/gauntlet/test-conduct-hook.sh
    bash tests/gauntlet/test-fanout-hook.sh
    bash tests/gauntlet/test-codex-capability-gap-unresolved.sh
    bash tests/gauntlet/test-gate-timeout.sh
    bash tests/gauntlet/test-lens-budget.sh
    bash tests/gauntlet/test-regression-stop.sh
    bash tests/gauntlet/test-finding-key.sh
    bash tests/gauntlet/test-claimed-findings.sh
    bash tests/gauntlet/test-findings-ledger.sh
    bash tests/gauntlet/test-root-cause-key.sh
    bash tests/gauntlet/test-write-root-causes.sh
    bash tests/gauntlet/test-status-row.sh
    bash tests/gauntlet/test-render-report.sh
    bash tests/gauntlet/test-report-shape-claude.sh
    bash tests/gauntlet/test-report-shape-codex.sh

gauntlet-tests-c:
    bash tests/gauntlet/test-root-cause-stop-rule.sh

# The lens prompt renderer, and Phase 2 disk-first streamed lens results: persist-lens-result.sh (writer),
# collect-lens-results.sh (reader/merge), persist-deep-review-state.sh's
# --from-collector derivation, and the deep-review/review-plan SKILL.md
# shape assertions (both mirrors).
lens-tests:
    bash tests/lenses/test-persist-lens-result.sh
    bash tests/lenses/test-lens-collect.sh
    bash tests/lenses/test-derived-lenses-state.sh
    bash tests/lenses/test-lens-skill-shape.sh
    uv run --with pytest python -m pytest tests/lenses/test_render_lens_prompts.py -q
    uv run --with pytest python -m pytest tests/lenses/test_dispatch_recipes.py -q

reconciliation-tests:
    ./scripts/check-prompt-parity.sh
    ./scripts/check-trunk-snippet-parity.sh
    bash tests/reconciliation/test-renderer.sh
    bash tests/reconciliation/run-fixtures.sh
    bash tests/reconciliation/test-determinism.sh
    bash tests/reconciliation/test-reconciler-unit.sh
    bash tests/reconciliation/test-review-plan-state.sh
    bash tests/reconciliation/test-deep-review-state.sh
    ./scripts/check-report-templates.sh
    bash tests/reconciliation/test-check-report-templates.sh

# Plus a grep lint for PREDICTABLE temp paths (`/tmp/foo.$$`, `/tmp/foo.$RANDOM`)
# anywhere under scripts/, tests/ and plugins/. R5/R11: a lone
# `2>/tmp/gauntlet-ledger-test-precompat.$$` in a suite where 18 sibling temp
# files went through `mktemp` is followed by bash's `>` redirect if a symlink
# is pre-planted there. A behavioural test asserting a test's own temp-path
# construction would be circular, so the guard is a lint.
#
# shellcheck + shfmt over the canonical scripts/ tree AND review-gauntlet's
# hand-authored lib/. The lib/ files have no canonical counterpart under
# scripts/ (they are not bundled by bundle-appliers.sh), so without this line
# ~1400 lines of signal handling, pgid kills and `# shellcheck disable`
# directives would be linted by nothing. Only the Claude copy is listed: the
# Codex copy is held byte-identical to it by
# tests/parity/test-applier-bundle-parity.sh.
#
# The whole tests/ tree is linted: `tests/*/*.sh` sits under both shellcheck
# and shfmt alongside the canonical scripts, so a new `tests/<suite>/*.sh`
# file is covered automatically without touching this recipe. The pre-commit
# hooks' `files:` patterns (.pre-commit-config.yaml) mirror these globs
# exactly -- two levels under scripts/ and tests/, not recursive -- so a file
# the hooks check is a file this recipe checks, and vice versa.
#
# plugins/skein*/skills/fan-out/fan-out.sh carry the task-binding and
# base-branch guards, so they sit under both shellcheck and shfmt like every
# other bundled script.
lint-scripts:
    #!/usr/bin/env bash
    set -euo pipefail
    . scripts/lib/ci-tools.sh
    files=(scripts/*.sh scripts/lib/*.sh plugins/skein/skills/review-gauntlet/lib/*.sh plugins/skein/skills/release/lib/*.sh plugins/skein/skills/review-gauntlet/steps/*.sh plugins/skein-codex/skills/review-gauntlet/steps/*.sh plugins/skein/skills/fan-out/fan-out.sh plugins/skein-codex/skills/fan-out/fan-out.sh tests/*/*.sh)
    ci_shellcheck "${files[@]}"
    ci_shfmt -d "${files[@]}"
    ./scripts/lint-temp-paths.sh

# Plugin-level guards and skill-script guard suites: the sweeping-`git add` hook
# guard, the manifest checks, and the regression suites for guards that live in a
# skill's own scripts (the temp-path lint, fan-out's slug/base-branch guards).
# (tests/plugin/test_history_and_assets.sh is deliberately NOT listed: it is
# a one-off migration-commit assertion that only holds against the specific
# commit it was written for, not a suite member that can run against
# arbitrary HEAD. tests/plugin/noqa-probe.sh is not listed either -- see the
# `noqa-probe` recipe below.)
plugin-tests:
    bash tests/plugin/test-block-add-all.sh
    bash tests/plugin/test_manifests.sh
    bash tests/plugin/test-lint-temp-paths.sh
    bash tests/plugin/test-fanout-slug-guard.sh
    bash tests/plugin/test-fanout-permission-mode.sh
    bash tests/plugin/test-fanout-slug-guard-codex.sh
    bash tests/plugin/test-count-added-comments.sh
    bash tests/plugin/test-check-decisions.sh
    bash tests/plugin/test-decisions-active.sh
    bash tests/plugin/test-promotion-marker.sh
    bash tests/plugin/test-marker-mask.sh
    bash tests/plugin/test-masked-rule-prose.sh
    bash tests/plugin/test-upgrade-rule-docs.sh
    bash tests/plugin/test-release-manifests.sh
    bash tests/plugin/test-plan-view-locator-pin.sh
    bash scripts/lint-plan-index.sh
    bash scripts/lint-plan-checklist.sh
    bash tests/plugin/test-lint-plan-index.sh
    bash tests/plugin/test-lint-plan-checklist.sh
    bash tests/plugin/test-state-schema-doc.sh
    bash tests/plugin/test-scripts-cdpath.sh

# Diagnostic, NOT a suite member. noqa-probe.sh asserts that
# ~/.claude/hooks/format-on-edit.sh does not strip `# noqa` comments -- but
# that hook is owned by sync-computer, not by this repo, so skein has no code
# path that can turn a red probe green. Its SKIP arms cover "hook absent" and
# "ruff absent", not "hook present and still stripping", which is exactly the
# state the ownership boundary makes possible. Wiring it into plugin-tests
# would therefore fail the suite for a defect in another repo. Run it by hand
# when investigating a stripped `# noqa`; override the target with
# HOOK_PATH=/path/to/format-on-edit.sh.
# Python lint: ruff format --check + ruff check over the whole repo (docs/ is
# excluded in ruff.toml so the formatter never touches a dev plan).
lint-python:
    #!/usr/bin/env bash
    set -euo pipefail
    . scripts/lib/ci-tools.sh
    ci_ruff format --check .
    ci_ruff check .

# Added comment lines on the current branch against main (heuristic; see
# scripts/count-added-comments.sh). Compare by hand with the recorded baseline
# median; nothing re-measures automatically.
comment-count:
    scripts/count-added-comments.sh main

# Validate docs/decisions records (headers, status, supersession links, globs).
# Passes when the folder is absent. See docs/decisions/README.md.
check-decisions:
    scripts/check-decisions.sh

# Plan Status/Completed vocabulary lint and its fixture suite, including the
# real docs/dev_plans corpus. Lives in core so `just ci-fast` catches a bad
# plan header before a push instead of in the slower gauntlet-b leg.
# scripts/lib/plan-header.sh calls bare `python3` to import marker.py, which
# needs 3.11+; `uv run` puts the UV_PYTHON interpreter first on PATH so a
# system python3 (macOS ships 3.9) cannot break `just push`.
check-plan-vocabulary:
    uv run --no-project bash tests/plugin/test-plan-vocabulary-lint.sh
    uv run --no-project bash scripts/lint-plan-vocabulary.sh

# Every linter: Python (ruff) and shell (shellcheck + shfmt + temp-path guard).
lint: lint-python lint-scripts

# conduct + plan-view + fan-out pytest suites, one invocation per skill per
# mirror: every tests/ dir ships its own conftest.py or test module under the
# same module name, so a combined run collides (ImportPathMismatchError).
pytest-tests:
    uv run --with pytest pytest plugins/skein/skills/conduct -q
    uv run --with pytest pytest plugins/skein/skills/plan-view -q
    uv run --with pytest pytest plugins/skein/skills/fan-out -q
    uv run --with pytest pytest plugins/skein-codex/skills/conduct -q
    uv run --with pytest pytest plugins/skein-codex/skills/plan-view -q
    uv run --with pytest pytest plugins/skein-codex/skills/fan-out -q

# Every test outside plugin-tests, site-tests and the core group that reads a
# file ci-select.sh treats as docs-only. A docs-only change runs only `core` and
# the `docs` group, so a new test that reads such a file must be listed here.
# The commands also stay in their own suites; together they take about a minute.
docs-tests:
    bash tests/gauntlet/test-goal-docs.sh
    bash tests/parity/test-conduct-skip-prose.sh
    bash tests/parity/test-in-your-own-words-docs.sh
    bash tests/parity/test-show-me-triggers-claude.sh
    uv run --with pytest python -m pytest tests/parity/test_split_skills.py -q
    uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py -q
    uv run --with pytest python -m pytest tests/pi/test_update_docs.py tests/pi/test_plan_composition.py tests/pi/test_skill_inventory.py -q
    uv run --with pytest pytest plugins/skein/skills/fan-out/tests/test_cadence.py::test_documented_git_floor_matches_script -q
    uv run --with pytest pytest plugins/skein-codex/skills/fan-out/tests/test_cadence.py::test_documented_git_floor_matches_script -q
    /bin/bash tests/ci/test-ci-groups.sh
    /bin/bash tests/ci/test-tool-pins.sh

# Pi mirror suites (tests/pi): extension/package guards and the Pi release
# skill's prose pins, which carry the valid-body predicate inline.
pi-tests:
    uv run --with pytest python -m pytest tests/pi -q

# skein.sh static site (site/, served by wrangler.jsonc as a Workers assets-only
# Worker). There is no bundler: "build" validates the site and dry-runs the
# deploy bundle without uploading anything.
site-tests:
    uv run --with pytest python -m pytest tests/site -q

site-build: site-tests
    npx --yes wrangler@4.159.0 deploy --dry-run

# Local preview at http://localhost:8787 (override with `just site-preview 8799`).
site-preview port="8787":
    npx --yes wrangler@4.159.0 dev --port {{port}}

# Publishes to Cloudflare (needs `npx wrangler login` once). Tests run first.
# Refuses to ship uncommitted site files, or a non-main branch unless
# SITE_DEPLOY_ANY_BRANCH=1 (e.g. for the first deploy from a feature branch).
site-deploy: site-tests
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "$(git status --porcelain -- site wrangler.jsonc)" ]; then
        echo "site-deploy: uncommitted changes in site/ or wrangler.jsonc; commit first" >&2
        exit 1
    fi
    branch="$(git branch --show-current)"
    if [ "$branch" != main ] && [ "${SITE_DEPLOY_ANY_BRANCH:-}" != 1 ]; then
        echo "site-deploy: on '$branch', not main; merge first or set SITE_DEPLOY_ANY_BRANCH=1" >&2
        exit 1
    fi
    npx --yes wrangler@4.159.0 deploy

# Prove the CI group map and the hand-written `ci:` list cover the same leaf
# recipes in both directions (scripts/check-ci-coverage.sh).
check-ci-coverage:
    ./scripts/check-ci-coverage.sh

# Tests of the CI tooling itself (tests/ci). One explicit line per suite so the
# registration helper sees each path as a token; a suite missing from this
# recipe fails tests/ci/test-ci-groups.sh. Each runs under /bin/bash: bash 3.2
# on a macOS host, so a local run there exercises the bash 3.2 floor; CI's
# ubuntu-24.04 /bin/bash is bash 5, where only test-ci-groups.sh's denylist
# scan guards the floor.
ci-tests:
    /bin/bash tests/ci/test-ci-groups.sh
    /bin/bash tests/ci/test-tool-pins.sh
    /bin/bash tests/ci/test-ci-select.sh
    /bin/bash tests/ci/test-workflow-shape.sh
    /bin/bash tests/ci/test-ci-plan.sh
    /bin/bash tests/ci/test-last-full-run.sh
    /bin/bash tests/ci/test-just-push.sh
    /bin/bash tests/ci/test-ci-parallel.sh

# Run the recipes of one CI group from scripts/lib/ci-groups.sh, in map order.
# A regular group inherits the justfile UV_PYTHON default; an `extra` group
# (CI-only, e.g. py313) runs under SKEIN_CI_PY_EXTRA instead. Prints the
# interpreter first so a leg's Python is visible in its log.
ci-group $NAME:
    #!/usr/bin/env bash
    set -euo pipefail
    . scripts/lib/ci-tools.sh
    . scripts/lib/ci-groups.sh
    ci_refuse_just_env ci-group || exit 2
    if [ -z "$NAME" ]; then
        echo "ci-group: a group name is required" >&2
        exit 2
    fi
    if ! ci_group_exists "$NAME"; then
        echo "ci-group: unknown group '$NAME'" >&2
        exit 2
    fi
    # A known leg with no recipe entry would otherwise loop zero times and pass.
    recipes="$(ci_group_recipes "$NAME")" || recipes=""
    if [ -z "$(printf '%s' "$recipes" | tr -d '[:space:]')" ]; then
        echo "ci-group: group '$NAME' has no recipes in scripts/lib/ci-groups.sh" >&2
        exit 2
    fi
    if ci_group_extra "$NAME"; then
        export UV_PYTHON="$SKEIN_CI_PY_EXTRA"
    fi
    uv run python --version
    for recipe in $recipes; do
        just "$recipe"
    done

# The `core` group only (lint, sync, decision and plan-vocabulary checks, coverage proof).
ci-fast: (ci-group "core")

# Print the groups a change set selects (scripts/ci-select.sh), e.g.
# `just ci-select --base origin/main`.
[positional-arguments]
ci-select *ARGS:
    ./scripts/ci-select.sh "$@"

# Developer convenience: run the groups ci-select.sh picks for the working
# tree against origin/main (fallback main), minus CI-only `extra` groups, side
# by side through ci-parallel.sh. An
# unresolvable base makes ci-select.sh select every group. Conduct runs `just
# ci`, not this; a release checks for a green full CI run on the release SHA.
ci-normal:
    #!/usr/bin/env bash
    set -euo pipefail
    . scripts/lib/ci-tools.sh
    . scripts/lib/ci-groups.sh
    ci_refuse_just_env ci-normal || exit 2
    base=origin/main
    if ! git rev-parse --verify -q "$base^{commit}" >/dev/null 2>&1; then
        base=main
    fi
    echo "ci-normal: base $base" >&2
    status=0
    selected="$(./scripts/ci-select.sh --base "$base")" || status=$?
    if [ "$status" -ne 0 ]; then
        echo "ci-normal: ci-select.sh failed (exit $status)" >&2
        exit 1
    fi
    if [ -z "$selected" ]; then
        echo "ci-normal: ci-select.sh printed no groups" >&2
        exit 1
    fi
    names=()
    for name in $selected; do
        if ci_group_extra "$name"; then
            echo "ci-normal: skipping CI-only group $name" >&2
            continue
        fi
        names+=("$name")
    done
    # ci-parallel.sh with no names would run every group.
    if [ "${#names[@]}" -eq 0 ]; then
        echo "ci-normal: only CI-only groups were selected" >&2
        exit 1
    fi
    # exec: just passes a TERM to this shell only, and ci-parallel.sh must get it
    # to stop the groups.
    exec ./scripts/ci-parallel.sh "${names[@]}"

# The full local gate, run like the CI matrix: every regular group at once, one
# log each, so it takes about as long as the slowest group. Name groups to run
# only those. Same recipes as `just ci`, which stays serial.
[positional-arguments]
ci-parallel *GROUPS:
    @./scripts/ci-parallel.sh "$@"

# Pre-push check, not a hook and not the push-cadence gate: runs ci-fast, then
# `git push` with the same arguments only if it passed. scripts/just-push.sh
# holds the argument allowlist and the effect, config and environment checks;
# positional-arguments keeps each argument intact for them. bash reads BASH_ENV
# (and ENV, SHELLOPTS, BASHOPTS) before the script's first line, so they are
# removed here, where this sh line does not read them; /usr/bin/env by path, as
# an exported function named env would shadow a bare `env`.
[positional-arguments]
push *ARGS:
    @/usr/bin/env -u BASH_ENV -u ENV -u SHELLOPTS -u BASHOPTS bash scripts/just-push.sh "$@"

# CI-only `py313` group: the three gauntlet pytest files plus `pytest-tests` on
# the extra Python. Not reachable from `ci:`; run it through `just ci-group
# py313`, which exports UV_PYTHON=$SKEIN_CI_PY_EXTRA. Fails before pytest starts
# when the interpreter's major.minor is not SKEIN_CI_PY_EXTRA. The three pytest
# lines are copies of gauntlet-tests-a's; tests/ci/test-ci-groups.sh fails when
# they differ.
pytest-py313-tests:
    #!/usr/bin/env bash
    set -euo pipefail
    . scripts/lib/ci-tools.sh
    ci_refuse_just_env pytest-py313-tests || exit 2
    version="$(uv run python --version)"
    version="${version#Python }"
    if [ "$(printf '%s\n' "$version" | cut -d. -f1,2)" != "$SKEIN_CI_PY_EXTRA" ]; then
        echo "pytest-py313-tests: interpreter is $version, expected $SKEIN_CI_PY_EXTRA.x" >&2
        exit 1
    fi
    uv run --with pytest python -m pytest tests/gauntlet/test_codex_agent_api.py -q
    uv run --with pytest python -m pytest tests/gauntlet/test_native_gates.py -q
    uv run --with pytest python -m pytest tests/gauntlet/test_auto_chain_entry.py -q
    just pytest-tests

# Full gate. This is the recipe conduct's end-of-plan CI-parity gate discovers
# (`just ci` has priority in ci_parity.py). ci.yml does not run it: it runs the
# path-selected groups as matrix legs (every group on a dispatch or scheduled
# run). The list is hand-written; check-ci-coverage proves it equal to the CI
# group map in both directions.
ci: lint check-sync check-decisions check-plan-vocabulary check-trunk-snippet-parity release-baseline-check check-ci-coverage parity-tests gauntlet-tests lens-tests reconciliation-tests docs-tests plugin-tests pytest-tests pi-tests site-tests ci-tests

# Golden comparisons, negative cases and exit-code contract for the release
# skill's extracted lib/ scripts (Phase 2 of the release-skill restructure).
release-script-tests:
    uv run --with pytest python -m pytest plugins/skein-codex/skills/release/tests/test_executable_policy.py -q
    bash tests/release/test-scripts.sh
    bash tests/release/test-a2-a25-contract.sh
    bash tests/release/test-presence-differential.sh
    bash tests/release/test-editorial-preflight.sh
    bash tests/release/test-release-preflight.sh

noqa-probe:
    bash tests/plugin/noqa-probe.sh

# Capture the pre-Phase-1.5 release-contract pytest test-id baseline (sorted
# `::` ids, `# captured-at: <sha>` header). Create-only: refuses to overwrite,
# because a refresh is the silent rebaseline the pin exists to prevent.
release-baseline-refresh:
    #!/usr/bin/env bash
    set -euo pipefail
    out=tests/parity/.release-test-id-baseline.txt
    if [[ -e "$out" ]]; then echo "refusing to overwrite $out" >&2; exit 1; fi
    ids="$(uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py --collect-only -q | { grep '::' || true; } | LC_ALL=C sort)"
    { echo "# captured-at: $(git rev-parse HEAD)"; printf '%s\n' "$ids"; } > "$out"

# Coverage gate for the release-skill restructure: the currently collected
# release-contract pytest ids must be a superset of the committed baseline
# (`tests/parity/.release-test-id-baseline.txt`), so a retarget can never
# silently drop a test. Fails hard (never skips) on a missing baseline or a
# missing `tests/parity/.release-baseline-meta.json`. The ancestry pins live in
# `tests/parity/test_release_skill_contract.py` (Phase 4).
release-baseline-check:
    #!/usr/bin/env bash
    set -euo pipefail
    base=tests/parity/.release-test-id-baseline.txt
    meta=tests/parity/.release-baseline-meta.json
    [[ -f "$base" ]] || { echo "missing $base" >&2; exit 1; }
    [[ -f "$meta" ]] || { echo "missing $meta" >&2; exit 1; }
    now="$(uv run --with pytest python -m pytest tests/parity/test_release_skill_contract.py --collect-only -q | { grep '::' || true; } | LC_ALL=C sort)"
    missing="$(LC_ALL=C comm -23 <(grep -v '^#' "$base" | LC_ALL=C sort) <(printf '%s\n' "$now"))"
    if [[ -n "$missing" ]]; then
        echo "release test ids present in the baseline but no longer collected:" >&2
        printf '%s\n' "$missing" >&2
        exit 1
    fi
    echo "release-baseline-check passed"
