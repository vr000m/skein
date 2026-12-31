#!/usr/bin/env bash
# Verify the bundled auto-fix pipeline stays byte-identical to canonical
# scripts/ across every skill mirror, the bundle step is idempotent, and a
# bundled lib resolves its allowlist to the bundled copy (not a flattened
# path). The canonical source of the bundle map is scripts/bundle-appliers.sh;
# keep SHARED / applier_for in sync with it.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="$ROOT_DIR/scripts"

# shellcheck source=scripts/lib/bundle-map.sh disable=SC1091
. "$ROOT_DIR/scripts/lib/bundle-map.sh"

MIRRORS=(plugins/skein plugins/skein-codex)

pass_count=0
fail_count=0

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

# --- 1. Idempotency: re-running the bundler against an in-sync tree no-ops ---
# The bundler runs in a scratch root, never in this checkout: it replaces every
# bundled file and deletes strays, while the other groups of `just ci-parallel`
# read the same tree.
# Files only, never directories: the bundler leaves an empty lib/ for a skill
# with no lib file, and git does not check empty directories out.
tree_state() (
	cd "$1" || exit 1
	find . ! -type d -not -path '*/__pycache__/*' -exec cksum {} + | LC_ALL=C sort
	echo executable:
	find . -type f -perm -u+x -not -path '*/__pycache__/*' | LC_ALL=C sort
)
rebundle_root="$(mktemp -d)"
trap 'rm -rf "$rebundle_root"' EXIT
rsync -a --exclude __pycache__ "$SRC/" "$rebundle_root/scripts/"
bash "$rebundle_root/scripts/bundle-appliers.sh" >/dev/null
rebundled=0
rebundle_drift=""
for fresh in "$rebundle_root"/plugins/*/skills/*/scripts; do
	[[ -d "$fresh" ]] || continue
	rebundled=$((rebundled + 1))
	rel="${fresh#"$rebundle_root"/}"
	if [[ ! -d "$ROOT_DIR/$rel" || "$(tree_state "$fresh")" != "$(tree_state "$ROOT_DIR/$rel")" ]]; then
		rebundle_drift="$rebundle_drift $rel"
	fi
done
rm -rf "$rebundle_root"
if [[ "$rebundled" -gt 0 && -z "$rebundle_drift" ]]; then
	pass "idempotency (re-bundle produced no diff)"
else
	fail "idempotency (re-bundle would change the tree; run just bundle-appliers):$rebundle_drift"
fi

# --- 2. Byte-identity: canonical vs every bundled copy, all mirrors ---------
for skill in "${BUNDLE_SKILLS[@]}"; do
	applier="$(bundle_applier_for "$skill")"
	files=("${BUNDLE_SHARED[@]}" "$applier")
	# Per-skill extras (review-plan's marker.py + write-review-marker.py) are
	# bundled alongside the shared pipeline; include them so byte-identity is
	# checked and the stale-leftover guard does not flag them as unexpected.
	while IFS= read -r extra; do
		[[ -n "$extra" ]] && files+=("$extra")
	done < <(bundle_extra_for "$skill")
	for mirror in "${MIRRORS[@]}"; do
		dest="$ROOT_DIR/$mirror/skills/$skill/scripts"
		for f in "${files[@]}"; do
			if [[ ! -f "$dest/$f" ]]; then
				fail "missing bundled $mirror/skills/$skill/scripts/$f"
			elif ! cmp -s "$SRC/$f" "$dest/$f"; then
				fail "drift $mirror/skills/$skill/scripts/$f != canonical scripts/$f"
			else
				pass "byte-identical $mirror/skills/$skill/scripts/$f"
			fi
		done
		# No extra files beyond the declared set (stale-leftover guard).
		while IFS= read -r found; do
			rel="${found#"$dest"/}"
			declared=0
			for f in "${files[@]}"; do
				[[ "$rel" == "$f" ]] && declared=1 && break
			done
			[[ "$declared" -eq 0 ]] && fail "unexpected bundled file $mirror/skills/$skill/scripts/$rel"
			# Exclude __pycache__: importing a bundled .py entrypoint writes
			# transient, gitignored .pyc files into the bundle dir; they are
			# not part of the declared set and must not read as drift.
		done < <(find "$dest" -type f -not -path '*/__pycache__/*' 2>/dev/null)
	done
done

# --- 2b. Pi exclusion: Pi gets the canonical bundle MINUS BUNDLE_PI_EXCLUDE ---
# plugins/skein-pi is out of scope for the opt-in HTML report, so it must hold
# no copy of the BUNDLE_REPORT pair, and every Pi skill scripts/ tree must equal
# the canonical bundle minus BUNDLE_PI_EXCLUDE (bundle-map.sh owns both lists).
# Pi bundles only deep-review and review-plan (bundle-appliers.sh skips the
# review-gauntlet Pi tree); a review-gauntlet Pi scripts/ dir, if one ever
# appears, is held to the same no-report rule.
pi_excluded() {
	local name="$1" ex
	for ex in "${BUNDLE_PI_EXCLUDE[@]}"; do
		[[ "$name" == "$ex" ]] && return 0
	done
	return 1
}
if [[ "${#BUNDLE_PI_EXCLUDE[@]}" -eq 0 ]]; then
	fail "Pi exclusion: BUNDLE_PI_EXCLUDE is empty -- the check would be vacuous"
fi
for skill in "${BUNDLE_SKILLS[@]}"; do
	pi_dest="$ROOT_DIR/plugins/skein-pi/skills/$skill/scripts"
	if [[ ! -d "$pi_dest" ]]; then
		if [[ "$skill" == "deep-review" || "$skill" == "review-plan" ]]; then
			fail "Pi exclusion: missing plugins/skein-pi/skills/$skill/scripts"
		fi
		continue
	fi
	for ex in "${BUNDLE_PI_EXCLUDE[@]}"; do
		if [[ -e "$pi_dest/$ex" ]]; then
			fail "Pi exclusion: plugins/skein-pi/skills/$skill/scripts/$ex must not exist"
		else
			pass "Pi exclusion: plugins/skein-pi/skills/$skill/scripts holds no $ex"
		fi
	done
	[[ "$skill" == "deep-review" || "$skill" == "review-plan" ]] || continue
	pi_files=("${BUNDLE_SHARED[@]}" "$(bundle_applier_for "$skill")")
	while IFS= read -r extra; do
		[[ -n "$extra" ]] && pi_files+=("$extra")
	done < <(bundle_extra_for "$skill")
	for f in "${pi_files[@]}"; do
		pi_excluded "$f" && continue
		if [[ ! -f "$pi_dest/$f" ]]; then
			fail "Pi exclusion: missing plugins/skein-pi/skills/$skill/scripts/$f"
		elif ! cmp -s "$SRC/$f" "$pi_dest/$f"; then
			fail "Pi exclusion: drift plugins/skein-pi/skills/$skill/scripts/$f != canonical scripts/$f"
		else
			pass "Pi exclusion: byte-identical plugins/skein-pi/skills/$skill/scripts/$f"
		fi
	done
	while IFS= read -r found; do
		rel="${found#"$pi_dest"/}"
		declared=0
		for f in "${pi_files[@]}"; do
			pi_excluded "$f" && continue
			[[ "$rel" == "$f" ]] && declared=1 && break
		done
		[[ "$declared" -eq 0 ]] && fail "Pi exclusion: unexpected file plugins/skein-pi/skills/$skill/scripts/$rel"
	done < <(find "$pi_dest" -type f -not -path '*/__pycache__/*' 2>/dev/null)
done

# --- 2c. Docs skills: only their own extras, byte-identical in all three mirrors
# BUNDLE_DOCS_SKILLS bundles no auto-fix pipeline, so none of BUNDLE_SHARED may
# appear there; Pi is held to the same set because no docs extra is a report.
for skill in "${BUNDLE_DOCS_SKILLS[@]}"; do
	docs_files=()
	while IFS= read -r extra; do
		[[ -n "$extra" ]] && docs_files+=("$extra")
	done < <(bundle_docs_extra_for "$skill")
	for mirror in plugins/skein plugins/skein-codex plugins/skein-pi; do
		dest="$ROOT_DIR/$mirror/skills/$skill/scripts"
		for f in "${docs_files[@]}"; do
			if [[ ! -f "$dest/$f" ]]; then
				fail "docs bundle: missing $mirror/skills/$skill/scripts/$f"
			elif ! cmp -s "$SRC/$f" "$dest/$f"; then
				fail "docs bundle: drift $mirror/skills/$skill/scripts/$f != canonical scripts/$f"
			else
				pass "docs bundle: byte-identical $mirror/skills/$skill/scripts/$f"
			fi
		done
		while IFS= read -r found; do
			rel="${found#"$dest"/}"
			declared=0
			for f in "${docs_files[@]}"; do
				[[ "$rel" == "$f" ]] && declared=1 && break
			done
			[[ "$declared" -eq 0 ]] && fail "docs bundle: unexpected file $mirror/skills/$skill/scripts/$rel"
		done < <(find "$dest" -type f -not -path '*/__pycache__/*' 2>/dev/null)
	done
done

# --- 3. Drift-injection: prove the comparison detects a mutated copy --------
drift_tmp="$(mktemp -d)"
trap 'rm -rf "$drift_tmp"' EXIT
printf 'canonical bundle payload\n' >"$drift_tmp/canonical"
printf 'canonical bundle payload\n# injected drift\n' >"$drift_tmp/mutated"
if cmp -s "$drift_tmp/canonical" "$drift_tmp/mutated"; then
	fail "drift-injection (cmp did not detect a mutated copy)"
else
	pass "drift-injection (cmp detects mutation)"
fi

# --- 4. Lib-resolution: bundled lib resolves allowlist to the bundled copy --
for mirror in "${MIRRORS[@]}"; do
	for skill in "${BUNDLE_SKILLS[@]}"; do
		lib="$ROOT_DIR/$mirror/skills/$skill/scripts/lib/auto-fix-common.sh"
		expected="$ROOT_DIR/$mirror/skills/$skill/scripts/auto-fix-allowlist.json"
		if [[ ! -f "$lib" ]]; then
			fail "lib-resolution (missing bundled lib for $mirror/$skill)"
			continue
		fi
		resolved="$(bash -c 'source "$1"; printf "%s\n" "$AF_ALLOWLIST_PATH"' _ "$lib")"
		if [[ "$resolved" == "$expected" ]]; then
			pass "lib-resolution $mirror/$skill (allowlist -> bundled copy)"
		else
			fail "lib-resolution $mirror/$skill (resolved $resolved, expected $expected)"
		fi
	done
done

# --- 5. Skill-identity pin: apply-auto-fix-code.sh's hardcoded SKILL --------
# review-gauntlet has no first-class identity in the auto-fix subsystem — it
# masquerades as `--skill deep-review` (see run-gate.sh route) to match this
# hardcoded value, so it silently inherits deep-review's allowlist. Pin the
# value here so a future change to it fails loudly instead of silently
# shifting review-gauntlet's (and review-plan's) apply policy underneath them.
if grep -qx 'SKILL="deep-review"' "$SRC/apply-auto-fix-code.sh"; then
	pass "skill-identity pin: scripts/apply-auto-fix-code.sh hardcodes SKILL=\"deep-review\""
else
	fail "skill-identity pin: scripts/apply-auto-fix-code.sh no longer hardcodes SKILL=\"deep-review\" — review-gauntlet's run-gate.sh route (--skill deep-review) and review-plan's applier invocation both assume this value"
fi

# --- 6. Authored-lib mirror parity: review-gauntlet's lib/ scripts are hand- --
# maintained in both plugins (not canonical-bundled from scripts/), so byte-
# identity has to be checked mirror-to-mirror directly. run-gate.sh,
# convergence-ledger.sh, gate-bounded.sh, resolve-plan.sh, and
# write-design-deltas.sh are documented as byte-identical across runtimes
# (they are harness-neutral and have no runtime-specific anchor to resolve);
# gauntlet-common.sh legitimately diverges (it resolves a runtime-specific
# anchor: ${CLAUDE_PLUGIN_ROOT} on Claude, $SKILL_DIR on Codex) so it is
# intentionally excluded from this check. state-path-guard.sh (round 6) is the
# skill's single state-path containment policy — it is sourced by its siblings
# through their own directory, has no anchor to resolve, and is therefore
# byte-identical too; registering it here is what stops a per-caller copy of
# that policy reappearing and drifting.
# ledger-promote.jq (r11/F9) is not a shell file but is authored here, is
# byte-identical across mirrors, and is loaded by convergence-ledger.sh with
# `jq -f` -- a drifted copy changes what the ledger treats as proven-fixed
# with no shell diff to notice. Hence the enumeration below walks *.jq as
# well as *.sh.
# findings-ledger.sh derives the read-only per-finding table from the ledger
# and round files; a drifted copy would change what the terminal summary shows.
GAUNTLET_LIB_PARITY_FILES=(run-gate.sh convergence-ledger.sh gate-bounded.sh state-path-guard.sh resolve-plan.sh write-design-deltas.sh ledger-promote.jq findings-ledger.sh write-root-causes.sh root-causes-common.sh root-cause-stop.sh strict-report.jq publish-fixer-report.sh)
for f in "${GAUNTLET_LIB_PARITY_FILES[@]}"; do
	claude_f="$ROOT_DIR/plugins/skein/skills/review-gauntlet/lib/$f"
	codex_f="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet/lib/$f"
	if [[ ! -f "$claude_f" ]] || [[ ! -f "$codex_f" ]]; then
		fail "gauntlet lib mirror parity: missing $f in one or both plugins"
	elif ! cmp -s "$claude_f" "$codex_f"; then
		fail "gauntlet lib mirror parity: $f differs between plugins/skein and plugins/skein-codex"
	else
		pass "gauntlet lib mirror parity: $f byte-identical across plugins"
	fi
done

# ENUMERATION HALF (r2 finding #17). GAUNTLET_LIB_PARITY_FILES above is
# hand-maintained, so the byte-identity loop only covers files someone
# remembered to register: a future lib/*.sh would be exempt from mirror
# parity forever, silently. Walk the canonical lib/ and fail on any basename
# outside the declared set. `gauntlet-common.sh` is the one documented
# exclusion — it carries the harness-divergent path anchor
# (${CLAUDE_PLUGIN_ROOT} vs $SKILL_DIR), so it is deliberately NOT
# byte-identical across mirrors. Mirrors scripts/check-sync.sh's own
# stale-leftover guard in check_bundle_dir.
GAUNTLET_LIB_ANCHOR_DIVERGENT=(gauntlet-common.sh)
# PARITY_GAUNTLET_LIB_ROOT repoints ONLY §6's lib enumeration at a fixture
# tree. It is the minimum override needed to make this guard testable: there
# is no way to introduce a Codex-only lib file into the real repo just to
# assert it is caught, and overriding the whole ROOT_DIR would drag every
# other section of this suite into the fixture too. Unset in normal runs.
GAUNTLET_LIB_ROOT="${PARITY_GAUNTLET_LIB_ROOT:-$ROOT_DIR}"
GAUNTLET_LIB_CLAUDE_DIR="$GAUNTLET_LIB_ROOT/plugins/skein/skills/review-gauntlet/lib"
GAUNTLET_LIB_CODEX_DIR="$GAUNTLET_LIB_ROOT/plugins/skein-codex/skills/review-gauntlet/lib"

# G9: the enumeration is the UNION of both mirrors' lib/, not just the
# Claude side. Walking only the canonical tree left a hole the byte-identity
# loop above cannot cover: a lib/*.sh added SOLELY to the Codex mirror is not
# in GAUNTLET_LIB_PARITY_FILES (so it is never byte-compared) and never
# appeared in the enumeration (so it was never reported unregistered) — the
# guard passed vacuously on exactly the file it exists to catch. The
# byte-identity loop's "missing in one or both plugins" arm only fires for
# DECLARED files; the union enumeration is what routes an undeclared
# Codex-only file into any failure at all. scripts/check-sync.sh:60-61
# already runs check_bundle_dir against both paths — this follows it.
while IFS= read -r lib_base; do
	[[ -n "$lib_base" ]] || continue
	declared=0
	for d in "${GAUNTLET_LIB_PARITY_FILES[@]}" "${GAUNTLET_LIB_ANCHOR_DIVERGENT[@]}"; do
		[[ "$lib_base" == "$d" ]] && declared=1 && break
	done
	if [[ "$declared" -eq 0 ]]; then
		fail "gauntlet lib enumeration: $lib_base is not in GAUNTLET_LIB_PARITY_FILES (nor the documented anchor-divergent exclusion) -- register it or its mirror parity is never checked"
	else
		pass "gauntlet lib enumeration: $lib_base is registered"
	fi

	# Mirror-presence: a lib file in one mirror and not the other is a
	# parity failure in its own right, independent of registration.
	in_claude=0
	in_codex=0
	[[ -f "$GAUNTLET_LIB_CLAUDE_DIR/$lib_base" ]] && in_claude=1
	[[ -f "$GAUNTLET_LIB_CODEX_DIR/$lib_base" ]] && in_codex=1
	if [[ "$in_claude" -eq 1 && "$in_codex" -eq 1 ]]; then
		pass "gauntlet lib mirror presence: $lib_base exists in both mirrors"
	elif [[ "$in_claude" -eq 1 ]]; then
		fail "gauntlet lib mirror presence: $lib_base exists only in plugins/skein -- add it to plugins/skein-codex or remove it"
	else
		fail "gauntlet lib mirror presence: $lib_base exists only in plugins/skein-codex -- add it to plugins/skein or remove it"
	fi
done < <({
	find "$GAUNTLET_LIB_CLAUDE_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.jq' -o -name '*.py' \) 2>/dev/null
	find "$GAUNTLET_LIB_CODEX_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.jq' -o -name '*.py' \) 2>/dev/null
} | while IFS= read -r p; do basename "$p"; done | sort -u)

# ---------------------------------------------------------------------------
# (G9) Self-test: the union enumeration must actually catch a Codex-ONLY lib
# file. Before this fix the enumeration walked only plugins/skein, so such a
# file was neither byte-compared (not in GAUNTLET_LIB_PARITY_FILES) nor
# reported unregistered -- the guard passed vacuously on exactly the case it
# exists to catch.
#
# Run against a FIXTURE lib tree via PARITY_GAUNTLET_LIB_ROOT (there is no
# way to add a Codex-only lib file to the real repo just to assert it is
# caught), and only when this process is not itself the fixture run.
# ---------------------------------------------------------------------------
if [[ -z "${PARITY_GAUNTLET_LIB_ROOT:-}" && -z "${PARITY_RELEASE_LIB_ROOT:-}" ]]; then
	g9_fixture="$(mktemp -d)"
	mkdir -p "$g9_fixture/plugins/skein/skills/review-gauntlet/lib" \
		"$g9_fixture/plugins/skein-codex/skills/review-gauntlet/lib"
	for g9_f in "${GAUNTLET_LIB_PARITY_FILES[@]}" "${GAUNTLET_LIB_ANCHOR_DIVERGENT[@]}"; do
		printf '%s\n' '#!/usr/bin/env bash' >"$g9_fixture/plugins/skein/skills/review-gauntlet/lib/$g9_f"
		cp "$g9_fixture/plugins/skein/skills/review-gauntlet/lib/$g9_f" \
			"$g9_fixture/plugins/skein-codex/skills/review-gauntlet/lib/$g9_f"
	done
	# The orphan: present in the Codex mirror ONLY, and undeclared.
	printf '%s\n' '#!/usr/bin/env bash' >"$g9_fixture/plugins/skein-codex/skills/review-gauntlet/lib/orphan.sh"

	g9_rc=0
	g9_out="$(PARITY_GAUNTLET_LIB_ROOT="$g9_fixture" bash "${BASH_SOURCE[0]}" 2>&1)" || g9_rc=$?

	if [[ "$g9_rc" -ne 0 ]]; then
		pass "G9: a Codex-only lib file makes the enumeration fail (rc=$g9_rc)"
	else
		fail "G9: a Codex-only lib file must make the enumeration fail (got rc=0)"
	fi
	if grep -q 'orphan.sh' <<<"$g9_out"; then
		pass "G9: the failure names the offending Codex-only basename"
	else
		fail "G9: the failure does not name orphan.sh"
	fi
	if grep -q 'mirror presence: orphan.sh exists only in plugins/skein-codex' <<<"$g9_out"; then
		pass "G9: the Codex-only file is reported as a mirror-presence failure"
	else
		fail "G9: no mirror-presence failure was reported for orphan.sh"
	fi
	rm -rf "$g9_fixture"
fi

# ---------------------------------------------------------------------------
# §7 (round 9, F12) — "bundled == operative", FORWARD direction only.
#
# §6 guards the sibling invariant for authored lib/ files: it enumerates the
# directory and fails on an unregistered member. Nothing did the equivalent for
# scripts/: a canonical script absent from BUNDLE_SHARED or from its skill's
# bundle_extra_for arm never reaches any mirror no matter how often
# bundle-appliers.sh runs (scripts/bundle-appliers.sh states the hazard in
# prose), and this branch hand-registered four such scripts under exactly that
# rule (lens-budget.sh, persist-lens-result.sh, collect-lens-results.sh,
# finding-key.sh). This section turns the prose into a check: every
# `skills/<skill>/scripts/<X>` path any mirror's SKILL.md names must exist in
# BOTH mirrors of that skill.
#
# THE REVERSE DIRECTION IS DELIBERATELY NOT CHECKED, and this is not an
# oversight. A bundled file can be operative WITHOUT appearing in SKILL.md:
# review-gauntlet bundles audit-auto-fix-eligibility.sh and never names it,
# because `run-gate.sh route` delegates to it internally
# (review-gauntlet/SKILL.md: "route already delegates ... internally"). A
# SKILL.md-derived reverse enumeration would flag that file every run. Reverse
# coverage, if ever wanted, has to read the lib/ sources, not the prose.
#
# scripts/check-sync.sh walks the DECLARED set only (its check_bundle_dir
# catches a stale leftover: a bundled file with no map entry). §7 is the third,
# missing direction: a REFERENCED file with no map entry. The three are
# complementary and none subsumes another.
#
# PARITY_BUNDLE_REF_ROOT repoints ONLY this section at a fixture tree, the same
# minimum-override pattern §6 uses for PARITY_GAUNTLET_LIB_ROOT.
# ---------------------------------------------------------------------------
BUNDLE_REF_ROOT="${PARITY_BUNDLE_REF_ROOT:-$ROOT_DIR}"
bundle_ref_seen=0
while IFS= read -r skill_ref; do
	[[ -n "$skill_ref" ]] || continue
	bundle_ref_seen=$((bundle_ref_seen + 1))
	ref_missing=""
	for mirror in skein skein-codex; do
		if [[ ! -f "$BUNDLE_REF_ROOT/plugins/$mirror/$skill_ref" ]]; then
			ref_missing="$ref_missing plugins/$mirror"
		fi
	done
	if [[ -z "$ref_missing" ]]; then
		pass "bundle reference: $skill_ref resolves in both mirrors"
	else
		fail "bundle reference: $skill_ref is named by a SKILL.md but is not bundled into:$ref_missing -- register it in scripts/lib/bundle-map.sh (BUNDLE_SHARED or bundle_extra_for) and re-run 'just bundle-appliers'"
	fi
done < <(grep -rhoE 'skills/[a-z0-9-]+/scripts/[A-Za-z0-9._-]+\.(sh|py)' \
	"$BUNDLE_REF_ROOT"/plugins/*/skills/*/{SKILL.md,references/*.md} 2>/dev/null | sort -u)

if [[ "$bundle_ref_seen" -eq 0 ]]; then
	fail "bundle reference: no skills/<skill>/scripts/<X>.(sh|py) reference found in any SKILL.md -- the enumeration is vacuous"
fi

# ---------------------------------------------------------------------------
# R9-G8a — self-test: a sweep that cannot fail is not a check. Point §7 at a
# fixture whose SKILL.md names a script that is bundled nowhere, and assert §7
# fails and names it. Modelled on §6's G9 control. Skipped when this process is
# itself a fixture run (either override set), which is what bounds the
# recursion.
# ---------------------------------------------------------------------------
if [[ -z "${PARITY_BUNDLE_REF_ROOT:-}" && -z "${PARITY_GAUNTLET_LIB_ROOT:-}" && -z "${PARITY_RELEASE_LIB_ROOT:-}" ]]; then
	r9g8_fixture="$(mktemp -d)"
	for mirror in skein skein-codex; do
		mkdir -p "$r9g8_fixture/plugins/$mirror/skills/deep-review/scripts"
		printf '%s\n' 'x' >"$r9g8_fixture/plugins/$mirror/skills/deep-review/scripts/present.sh"
	done
	printf '%s\n' \
		'Run skills/deep-review/scripts/present.sh then' \
		'skills/deep-review/scripts/not-bundled.sh and' \
		'skills/deep-review/scripts/not-bundled.py to finish.' \
		>"$r9g8_fixture/plugins/skein/skills/deep-review/SKILL.md"
	r9g8_rc=0
	r9g8_out="$(PARITY_BUNDLE_REF_ROOT="$r9g8_fixture" bash "${BASH_SOURCE[0]}" 2>&1)" || r9g8_rc=$?

	if [[ "$r9g8_rc" -ne 0 ]]; then
		pass "R9-G8a: a SKILL.md-referenced but unbundled script makes §7 fail (rc=$r9g8_rc)"
	else
		fail "R9-G8a: a SKILL.md-referenced but unbundled script must make §7 fail (got rc=0)"
	fi
	if grep -q 'bundle reference: skills/deep-review/scripts/not-bundled.sh is named by a SKILL.md' <<<"$r9g8_out"; then
		pass "R9-G8a: the failure names the unbundled script"
	else
		fail "R9-G8a: the failure does not name not-bundled.sh"
	fi
	if grep -q 'bundle reference: skills/deep-review/scripts/not-bundled.py is named by a SKILL.md' <<<"$r9g8_out"; then
		pass "R9-G8a: an unbundled .py reference also makes §7 fail and is named"
	else
		fail "R9-G8a: the widened §7 regex does not catch an unbundled .py reference"
	fi
	if grep -q 'bundle reference: skills/deep-review/scripts/present.sh resolves in both mirrors' <<<"$r9g8_out"; then
		pass "R9-G8a: a genuinely bundled reference still passes in the same fixture"
	else
		fail "R9-G8a: present.sh should have passed in the fixture"
	fi
	rm -rf "$r9g8_fixture"
fi

# --- 7. release/lib mirror parity (release-skill restructure, Phase 2+) -------
# The release skill's hand-authored lib/ scripts (created in Phase 2 of
# docs/dev_plans/20260917-refactor-release-skill-structure.md) are byte-identical
# across mirrors except for the documented anchor-divergent set (none yet).
# Until they exist this section is vacuous by design: the directories are
# absent on both mirrors. RELEASE_LAGGING_MIRROR_OK's `release-lib` plane
# acknowledges known-in-flight drift (grilled decision 23); an unrecognised
# plane name is an error. PARITY_RELEASE_LIB_ROOT repoints only this section at
# a fixture tree (self-test seam), like PARITY_GAUNTLET_LIB_ROOT above.
RELEASE_LAGGING_PLANES_KNOWN=(release-skill-md release-lib release-references)
release_lib_acknowledged=0
for plane in $(printf %s "${RELEASE_LAGGING_MIRROR_OK:-}" | tr , " "); do
	plane_known=0
	for known in "${RELEASE_LAGGING_PLANES_KNOWN[@]}"; do
		[[ "$plane" == "$known" ]] && plane_known=1
	done
	if [[ "$plane_known" -eq 0 ]]; then
		fail "RELEASE_LAGGING_MIRROR_OK: unrecognised plane '$plane' (expected one of: ${RELEASE_LAGGING_PLANES_KNOWN[*]})"
	elif [[ "$plane" == "release-lib" ]]; then
		release_lib_acknowledged=1
	fi
done

RELEASE_LIB_ROOT="${PARITY_RELEASE_LIB_ROOT:-$ROOT_DIR}"
RELEASE_LIB_CLAUDE_DIR="$RELEASE_LIB_ROOT/plugins/skein/skills/release/lib"
RELEASE_LIB_CODEX_DIR="$RELEASE_LIB_ROOT/plugins/skein-codex/skills/release/lib"
# RELEASE_LIB_PARITY_FILES is the hand-maintained registration list (modelled
# on GAUNTLET_LIB_PARITY_FILES); the enumeration below walks the UNION of both
# mirrors' lib/ and fails on any basename outside it. The anchor-divergent
# exclusion is EMPTY by design (grilled decision 9): the scripts are pure over
# injected inputs with pre-resolved executables, so they carry no
# ${CLAUDE_PLUGIN_ROOT}/$SKILL_DIR anchor and are byte-identical across mirrors.
RELEASE_LIB_PARITY_FILES=(release-common.sh read-release-template.sh resolve-template-marker.sh editorial-preflight.sh release-preflight.sh)
RELEASE_LIB_ANCHOR_DIVERGENT=()
release_lib_drift=()
while IFS= read -r lib_base; do
	[[ -n "$lib_base" ]] || continue
	registered=0
	for d in "${RELEASE_LIB_PARITY_FILES[@]}" "${RELEASE_LIB_ANCHOR_DIVERGENT[@]+"${RELEASE_LIB_ANCHOR_DIVERGENT[@]}"}"; do
		[[ "$lib_base" == "$d" ]] && registered=1 && break
	done
	if [[ "$registered" -eq 0 ]]; then
		fail "release lib enumeration: $lib_base is not in RELEASE_LIB_PARITY_FILES (nor the anchor-divergent exclusion) -- register it or its mirror parity is never checked"
	else
		pass "release lib enumeration: $lib_base is registered"
	fi
	divergent=0
	for d in "${RELEASE_LIB_ANCHOR_DIVERGENT[@]+"${RELEASE_LIB_ANCHOR_DIVERGENT[@]}"}"; do
		[[ "$lib_base" == "$d" ]] && divergent=1
	done
	[[ "$divergent" -eq 1 ]] && continue
	c_f="$RELEASE_LIB_CLAUDE_DIR/$lib_base"
	x_f="$RELEASE_LIB_CODEX_DIR/$lib_base"
	if [[ ! -f "$c_f" || ! -f "$x_f" ]] || ! cmp -s "$c_f" "$x_f"; then
		release_lib_drift+=("$lib_base")
	else
		pass "release lib mirror parity: $lib_base byte-identical across plugins"
	fi
done < <({
	find "$RELEASE_LIB_CLAUDE_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.jq' \) 2>/dev/null
	find "$RELEASE_LIB_CODEX_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.jq' \) 2>/dev/null
} | while IFS= read -r p; do basename "$p"; done | sort -u)
if [[ ${#release_lib_drift[@]} -gt 0 ]]; then
	if [[ "$release_lib_acknowledged" -eq 1 ]]; then
		echo "expected lagging-mirror drift: release-lib: ${release_lib_drift[*]} (RELEASE_LAGGING_MIRROR_OK)" >&2
		pass "release lib mirror parity: drift acknowledged via RELEASE_LAGGING_MIRROR_OK (${release_lib_drift[*]})"
	else
		for lib_base in "${release_lib_drift[@]}"; do
			fail "release lib mirror parity: $lib_base missing or differs between plugins/skein and plugins/skein-codex"
		done
	fi
fi

# Registered files must exist on the Claude mirror (the Codex half lands in
# Phase 3.5 and is covered by the acknowledged drift above).
for f in "${RELEASE_LIB_PARITY_FILES[@]}"; do
	if [[ -n "${PARITY_RELEASE_LIB_ROOT:-}" ]]; then
		break # fixture runs carry only the files under test
	elif [[ -f "$RELEASE_LIB_CLAUDE_DIR/$f" ]]; then
		pass "release lib registration: $f exists in plugins/skein"
	else
		fail "release lib registration: $f is registered but missing from plugins/skein"
	fi
done

# The anchor-divergent exclusion must stay empty (grilled decision 9).
if [[ ${#RELEASE_LIB_ANCHOR_DIVERGENT[@]} -eq 0 ]]; then
	pass "release lib: anchor-divergent exclusion list is empty"
else
	fail "release lib: anchor-divergent exclusion list must be empty (scripts are anchor-free)"
fi

# Self-test (G9-style): the enumeration must catch an unregistered, Codex-only
# lib file. Runs against a fixture via PARITY_RELEASE_LIB_ROOT with the lagging
# acknowledgment scrubbed, and is skipped inside any fixture run, which bounds
# the recursion.
if [[ -z "${PARITY_RELEASE_LIB_ROOT:-}" && -z "${PARITY_GAUNTLET_LIB_ROOT:-}" && -z "${PARITY_BUNDLE_REF_ROOT:-}" ]]; then
	rl_fixture="$(mktemp -d)"
	mkdir -p "$rl_fixture/plugins/skein/skills/release/lib" "$rl_fixture/plugins/skein-codex/skills/release/lib"
	for rl_f in "${RELEASE_LIB_PARITY_FILES[@]}"; do
		printf '%s\n' '#!/usr/bin/env bash' >"$rl_fixture/plugins/skein/skills/release/lib/$rl_f"
		cp "$rl_fixture/plugins/skein/skills/release/lib/$rl_f" "$rl_fixture/plugins/skein-codex/skills/release/lib/$rl_f"
	done
	printf '%s\n' '#!/usr/bin/env bash' >"$rl_fixture/plugins/skein-codex/skills/release/lib/orphan.sh"
	rl_rc=0
	rl_out="$(RELEASE_LAGGING_MIRROR_OK="" PARITY_RELEASE_LIB_ROOT="$rl_fixture" bash "${BASH_SOURCE[0]}" 2>&1)" || rl_rc=$?
	if [[ "$rl_rc" -ne 0 ]] && grep -q 'release lib enumeration: orphan.sh is not in RELEASE_LIB_PARITY_FILES' <<<"$rl_out"; then
		pass "release lib self-test: an unregistered Codex-only lib file fails the enumeration and is named"
	else
		fail "release lib self-test: an unregistered Codex-only lib file must fail the enumeration (rc=$rl_rc)"
	fi
	rm -rf "$rl_fixture"
fi

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
# Non-vacuous-pass guard: if the bundle glob matched zero files we would exit 0
# with nothing checked. Require at least one byte-identity pass.
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass — no bundled files were checked (layout drift?)"
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
