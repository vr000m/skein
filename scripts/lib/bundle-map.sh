#!/usr/bin/env bash
# Single source of truth for the auto-fix bundle map. Sourced by
# scripts/bundle-appliers.sh, scripts/check-sync.sh, and
# tests/parity/test-applier-bundle-parity.sh so the bundled set cannot drift
# between the bundler, the drift-guard test, and the sync gate. Defines
# variables/functions only; the sourcing script owns `set -euo pipefail`.

# Shared pipeline bundled into every auto-fix skill (paths relative to scripts/).
# Only scripts the installed SKILL.md invokes by anchored path, or that an
# authored lib/ script the SKILL.md invokes calls through ../scripts/, belong
# here, so "bundled" stays synonymous with "operative". render-reconciled-report.sh is
# deliberately excluded: it is the reference renderer (cited in prose, exercised
# by tests/reconciliation/test-renderer.sh from the repo) and is never invoked
# by an anchored "$SKILL_DIR"/scripts/... call, so it does not ship in the bundle.
#
# lens-budget.sh: canonical in scripts/, and BUNDLE_SHARED since Phase 2 (was
# review-gauntlet-only via bundle_extra_for in Phase 1; promoted here once
# deep-review and review-plan also invoke it for their per-lens budgets —
# "bundled == operative" holds for all three skills again).
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_SHARED=(
	reconcile-findings.sh
	audit-auto-fix-eligibility.sh
	plan-scope-detect.sh
	auto-fix-allowlist.json
	lib/auto-fix-common.sh
	lens-budget.sh
)

# The Phase 2 disk-first lens set, bundled into exactly the two skills that
# spawn lens subagents. Deliberately NOT in BUNDLE_SHARED: review-gauntlet
# spawns no lenses, so adding it there would ship three inoperative files into
# its mirrors and break this file's `bundled == operative` rule (see the
# BUNDLE_SHARED comment above and bundle_extra_for's review-gauntlet note
# below). It is a named group rather than the same literals repeated in two
# `bundle_extra_for` arms so that a new lens file is added ONCE, not twice
# -- the two-arm duplication is exactly how a lens file would come to ship
# into one skill and not the other. lib/lens-common.sh (R11/F3) is the first
# file to arrive through that single edit; lib/persist-common.sh stays in the
# group because lens-common.sh sources it. decisions-active.sh is the selector
# whose output both architecture lenses receive; lib/decisions-common.sh is
# the header parser and validator it sources. They are the named group
# BUNDLE_DECISIONS, which review-gauntlet also receives for post-stop triage;
# only the parser also ships to update-docs.
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_DECISIONS=(decisions-active.sh lib/decisions-common.sh)
# render-lens-prompts.py fills the skills' references/lens-*.md templates, so an
# orchestrator never re-types a diff or plan into five prompts.
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_LENS=(render-lens-prompts.py lib/persist-common.sh lib/lens-common.sh persist-lens-result.sh collect-lens-results.sh "${BUNDLE_DECISIONS[@]}")

# The opt-in HTML report pair, bundled into exactly the two skills whose
# SKILL.md invokes the report hook (review-gauntlet and deep-review). It is a
# named group, expanded from both `bundle_extra_for` arms, so the pair is added
# ONCE. review-plan has no report step and never receives it. Pi gets none of
# it: see BUNDLE_PI_EXCLUDE.
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_REPORT=(render-report.py report-hook.sh)

# Files that exist in the canonical bundle but must NOT reach plugins/skein-pi.
# Pi is out of scope for the report (Pi-native rewrites with their own state),
# so shipping it a copy would break "bundled == operative" there. Read by BOTH
# scripts/bundle-appliers.sh (filters the staged tree before the Pi rsync) and
# tests/parity/test-applier-bundle-parity.sh (asserts Pi holds none of these
# and equals canonical minus this list), so membership has one source of truth.
# render-lens-prompts.py is excluded too: Pi's skills are not split and have no
# lens templates.
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_PI_EXCLUDE=("${BUNDLE_REPORT[@]}" render-lens-prompts.py)

# Skills that receive a bundled pipeline.
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_SKILLS=(deep-review review-plan review-gauntlet)

# Skills that bundle scripts but NOT the auto-fix pipeline. BUNDLE_SKILLS is the
# pipeline group: every entry receives BUNDLE_SHARED plus an applier, so a skill
# with neither (update-docs) cannot be listed there without shipping files it
# never invokes. Each skill here gets only what bundle_docs_extra_for names, in
# all three mirrors (Pi included).
# shellcheck disable=SC2034  # consumed by sourcing scripts
BUNDLE_DOCS_SKILLS=(update-docs dev-plan)

# Extras for a BUNDLE_DOCS_SKILLS skill (one path per line, relative to
# scripts/). update-docs validates the decision graph after a promotion writes,
# and classifies the source plan's review marker with its own marker.py copy
# (a skill ships what it runs; it never imports review-plan's scripts/).
# dev-plan's `/dev-plan complete` runs the same marker predicate, locator and
# digest bracket for its lifecycle edit, so it ships marker.py alone.
bundle_docs_extra_for() {
	case "$1" in
	dev-plan)
		printf 'marker.py\n'
		;;
	update-docs)
		printf 'check-decisions.sh\n'
		printf 'lib/decisions-common.sh\n'
		printf 'marker.py\n'
		;;
	*)
		printf 'bundle-map: unknown docs skill %s\n' "$1" >&2
		return 1
		;;
	esac
}

# Skill-specific applier basename. Returns non-zero for an unknown skill.
bundle_applier_for() {
	case "$1" in
	deep-review) printf 'apply-auto-fix-code.sh\n' ;;
	review-plan) printf 'apply-auto-fix-plan.sh\n' ;;
	review-gauntlet) printf 'apply-auto-fix-code.sh\n' ;;
	*)
		printf 'bundle-map: unknown skill %s\n' "$1" >&2
		return 1
		;;
	esac
}

# Skill-specific bundle extras (one basename per line; empty for skills with
# none). These are NOT in BUNDLE_SHARED on purpose: adding them there would copy
# them into every auto-fix skill, breaking the "bundled == operative" invariant
# documented above. review-plan's Step 7 invokes write-review-marker.py (which
# imports the byte-faithful marker.py hashing authority), so both files ship
# only into review-plan's mirrors. deep-review's Step 5 invokes
# persist-deep-review-state.sh, its own Review State persistence script (a
# different schema from review-plan's persist-review-state.sh — see each
# script's header), so it ships only into deep-review's mirrors.
# lib/persist-common.sh is sourced by both persist-*.sh scripts (root-anchor,
# CLI required-value check, guard+atomic-write helpers, and the shared JSON
# shape/duplicate-key validators), so it ships alongside each of them. Since
# R11/F3 it no longer carries the Phase 2 lens path/charset/append helpers:
# those live in lib/lens-common.sh, which sources it and ships with the two
# lens scripts — which is why persist-common.sh reaches deep-review and
# review-plan by BOTH routes. Neither file goes into review-gauntlet's
# mirrors, which bundle no persist script and no lens script. review-gauntlet's gate 1 (Codex) invocation is wrapped in
# `lens-budget.sh --kind codex` for its wall-clock budget (see
# lib/gate-bounded.sh, an authored — not bundled — harness-neutral helper);
# lens-budget.sh itself is canonical and now BUNDLE_SHARED (see above), so it
# is no longer listed as a review-gauntlet-only extra here.
#
# persist-lens-result.sh (writer) and collect-lens-results.sh (reader) are
# Phase 2's disk-first streamed lens results: canonical in scripts/, bundled
# only into deep-review's and review-plan's mirrors (the two skills that spawn
# lens subagents) — never review-gauntlet's, which spawns no lenses of its
# own.
#
# finding-key.sh (Phase 3) and claimed-findings.sh (R11/F2): canonical in
# scripts/, bundled only into review-gauntlet's mirrors via this function —
# NOT BUNDLE_SHARED, since deep-review/review-plan have neither a
# regression-key nor a CLAIM concept (they dedup on the reconciler's
# line-anchored key only, and nothing in them promotes a finding into a
# cumulative fixed set). finding-key.sh computes the ledger-owned regression
# key the orchestrator feeds to convergence-ledger.sh's --present-keys/
# --claimed-keys; see the script header for why it is deliberately distinct
# from the reconciler's (file, line, category) dedup key. claimed-findings.sh
# produces the finding objects that key list is derived FROM, merging the
# applier-owned and fixer-owned claim sources under the unique-(file, line)
# rule; it was ~45 lines of untested jq authored twice in SKILL.md prose
# before R11 extracted it here.
#
# root-cause-key.sh is gauntlet-only too. Its only caller is the authored
# lib/write-root-causes.sh, which derives each claim's root_cause_key through
# it; that indirect invocation counts as operative under the rule above.
#
# review-gauntlet DELIBERATELY does not receive lib/persist-common.sh (round
# 7, F4). That is a decision, not an oversight: the gauntlet's state-path
# containment policy is the AUTHORED lib/state-path-guard.sh in its own lib/
# dir (byte-mirrored, parity-enforced), and adding persist-common.sh here to
# reuse persist_path_is_inside_root would break this file's own
# `bundled == operative` rule — a file is bundled into a skill iff that
# skill's SKILL.md, or an authored lib/ script it invokes, calls it, and
# nothing in review-gauntlet invokes a persist script. The two containment implementations are related by an
# asserted boundary (see state-path-guard.sh's header and R7-G2a in
# tests/gauntlet/test-gate-timeout.sh), not by a shared source file.
bundle_extra_for() {
	case "$1" in
	review-plan)
		printf 'marker.py\n'
		printf 'write-review-marker.py\n'
		printf 'persist-review-state.sh\n'
		printf '%s\n' "${BUNDLE_LENS[@]}"
		;;
	deep-review)
		printf 'persist-deep-review-state.sh\n'
		printf '%s\n' "${BUNDLE_LENS[@]}"
		printf '%s\n' "${BUNDLE_REPORT[@]}"
		;;
	review-gauntlet)
		printf 'finding-key.sh\n'
		printf 'claimed-findings.sh\n'
		printf 'root-cause-key.sh\n'
		printf '%s\n' "${BUNDLE_DECISIONS[@]}"
		printf '%s\n' "${BUNDLE_REPORT[@]}"
		;;
	*)
		printf 'bundle-map: unknown skill %s\n' "$1" >&2
		return 1
		;;
	esac
}
