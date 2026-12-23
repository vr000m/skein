#!/usr/bin/env bash
# gauntlet-common.sh — shared helpers for review-gauntlet's authored scripts
# (`run-gate.sh`, `convergence-ledger.sh`). Lives in the skill's lib/ dir,
# alongside them; the bundled shared pipeline lives in the sibling scripts/.
#
# Source this file; it does not run on its own (no top-level side effects).
#
# Helpers provided:
#   gc_have_jq                        — exit 2 if jq is missing.
#   gc_have_sha                       — exit 2 if neither shasum nor sha1sum
#                                        is available.
#   gc_bundled_scripts_dir            — echo this skill's own bundled
#                                        scripts/ dir, anchored via
#                                        ${CLAUDE_PLUGIN_ROOT} when set, else
#                                        derived from this file's own
#                                        location. Aborts (non-zero + stderr)
#                                        if the directory is absent — never
#                                        falls back to a hand copy or to
#                                        ../../deep-review/scripts.
#   gc_bundled_script <basename>      — echo the absolute path to a bundled
#                                        script/asset by basename, resolved
#                                        under gc_bundled_scripts_dir.
#                                        Aborts if the file itself is absent.
#   gc_normalize_finding <json>       — echo a finding normalised to exactly
#                                        the common schema keys
#                                        (file, line, category, severity,
#                                        confidence, summary, evidence),
#                                        defaulting absent keys to null/"".
#   gc_ledger_path <target> <author>  — echo a target-keyed ledger path under
#                                        the current repo's .gauntlet/ dir.
#   GC_JQ_LEDGER_INT                  — jq `def ledger_int`, the integer rule
#                                        for every numeric ledger field.
#   gc_is_ledger_uint <string>        — the same rule for a non-negative
#                                        integer argument.
#   GC_JQ_FINDINGS_NAME               — jq `def findings_name`, true for a
#                                        name that folds to `*.findings.json`.
#   gc_is_findings_name <name>        — 0 unless that def says false.
#
# Dependencies: bash + jq + shasum|sha1sum. jq is required — the gauntlet's
# finding schema is JSON throughout, matching the reconciler and appliers this
# skill bundles.

set -euo pipefail

gc_have_jq() {
	if ! command -v jq >/dev/null 2>&1; then
		echo "gauntlet: jq is required" >&2
		exit 2
	fi
}

gc_have_sha() {
	if command -v shasum >/dev/null 2>&1 || command -v sha1sum >/dev/null 2>&1; then
		return 0
	fi
	echo "gauntlet: shasum or sha1sum is required" >&2
	exit 2
}

gc_sha1() {
	gc_have_sha
	if command -v shasum >/dev/null 2>&1; then
		shasum | awk '{print $1}'
	else
		sha1sum | awk '{print $1}'
	fi
}

# GC_LIB_DIR — this file's own directory, used only as the last-resort
# derivation base when CLAUDE_PLUGIN_ROOT is unset (e.g. direct script
# invocation during development/testing outside the installed plugin tree).
GC_LIB_DIR="$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly GC_LIB_DIR

gc_bundled_scripts_dir() {
	local dir
	if [[ -n "${CLAUDE_PLUGIN_ROOT:-}" ]]; then
		dir="${CLAUDE_PLUGIN_ROOT}/skills/review-gauntlet/scripts"
	else
		# GC_LIB_DIR is .../review-gauntlet/lib (this skill's authored scripts);
		# the bundled shared pipeline lives in the sibling scripts/ dir. If it is
		# not present yet (pre-bundle dev tree), the command substitution yields
		# an empty string and the -d guard below aborts.
		dir="$(CDPATH='' cd -- "$GC_LIB_DIR/../scripts" && pwd)"
	fi
	if [[ ! -d "$dir" ]]; then
		echo "gauntlet: bundled scripts dir not found at $dir — never falling back to a hand copy or ../../deep-review/scripts" >&2
		return 3
	fi
	printf '%s\n' "$dir"
}

gc_bundled_script() {
	local basename="$1"
	local dir path
	dir="$(gc_bundled_scripts_dir)" || return $?
	path="$dir/$basename"
	if [[ ! -e "$path" ]]; then
		echo "gauntlet: bundled script/asset missing: $path — run scripts/bundle-appliers.sh (Phase 6) or check the install; never fall back to a relative deep-review path" >&2
		return 3
	fi
	printf '%s\n' "$path"
}

# A ledger integer is canonical decimal of at most 15 digits, checked on the
# text jq prints, which is the text bash compares. Infinity (printed as
# 1.7976931348623157e+308), 1E+2, 1.0 and values past 64-bit arithmetic all
# pass a floor test yet are not plain integers to bash.
# shellcheck disable=SC2034 # read by the ledger scripts that source this file
GC_JQ_LEDGER_INT='def ledger_int: type == "number" and (tostring | test("^-?(0|[1-9][0-9]{0,14})$"));'

gc_is_ledger_uint() {
	[[ "$1" =~ ^(0|[1-9][0-9]{0,14})$ ]]
}

# `<stem>.findings.json` is the derived file of ledger `<stem>.json`, and a
# case-insensitive volume such as APFS opens one file for every name equal to
# it under case folding: ASCII case, plus U+FB01 for "fi" and U+017F for "s",
# the only other code points whose folding lands in the suffix. Matching that
# folding keeps the findings file and the ledger names apart on such a volume.
GC_JQ_FINDINGS_NAME='def findings_name: ascii_downcase | gsub("\ufb01"; "fi") | gsub("\u017f"; "s") | endswith(".findings.json");'

# Anything but jq's `false` counts as a findings name, so a jq failure refuses.
gc_is_findings_name() {
	gc_have_jq
	[[ "$(jq -nr --arg n "$1" "$GC_JQ_FINDINGS_NAME"' $n | findings_name' 2>/dev/null)" != false ]]
}

gc_normalize_finding() {
	local finding="$1"
	gc_have_jq
	printf '%s' "$finding" | jq -c '{
		file: (.file // ""),
		line: (.line // null),
		category: (.category // ""),
		severity: (.severity // ""),
		confidence: (.confidence // null),
		summary: (.summary // ""),
		evidence: (.evidence // "")
	}'
}

gc_ledger_path() {
	local ledger_target="${1:-}"
	local author="${2:-}"
	local repo_root slug digest

	if [[ -z "$ledger_target" ]]; then
		echo "gauntlet: gc_ledger_path requires a target" >&2
		return 2
	fi
	if [[ "$author" != "claude" && "$author" != "codex" ]]; then
		echo "gauntlet: gc_ledger_path author must be 'claude' or 'codex' (got '$author')" >&2
		return 2
	fi
	if ! repo_root="$(
		# shellcheck source=plugins/skein-codex/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
		. "$GC_LIB_DIR/state-path-guard.sh" && gauntlet_checkout_root
	)" 2>/dev/null; then
		echo "gauntlet: gc_ledger_path must run inside a git worktree" >&2
		return 3
	fi

	slug="$(printf '%s' "$ledger_target" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
	if [[ -z "$slug" ]]; then
		slug="target"
	fi
	digest="$(printf '%s' "$ledger_target" | gc_sha1)"
	printf '%s/.gauntlet/ledger-%s-%s-%s.json\n' "$repo_root" "$author" "$slug" "${digest:0:12}"
}
