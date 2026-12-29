# shellcheck shell=bash disable=SC1091,SC2034,SC2154 # sourced; inputs and results are caller variables
# auto-chain-state.sh: sourced by the review-gauntlet target-and-resume.md step.
#
# Select or initialise the ledger for an auto-chained run: sets
# canonical_target, ledger_path and auto_chain_ledger_rc. Needs gauntlet-
# common.sh and the resolved scope.
: "${CLAUDE_PLUGIN_ROOT:?set it to the plugin root before sourcing this file}"
# --- body ---
prepare_auto_chain_full_state() {
	local canonical_path scope_json scope_digest scoped_target scoped_path
	canonical_path="$(gc_ledger_path "$canonical_target" claude)" || return 1
	scope_json="$(jq -cn --arg base "$resolved_base_oid" --arg head "$resolved_head_oid" --arg branch "$review_branch" \
		'{base_oid:$base,head_oid:$head,branch:$branch}')" || return 1
	scope_digest="$(printf '%s' "$scope_json" | gc_sha1)" || return 1
	[[ "$scope_digest" =~ ^[0-9a-f]{40}$ ]] || return 1
	ledger_path="$canonical_path"
	auto_chain_ledger_rc=0
	"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --last-decision --ledger "$ledger_path" --target "$canonical_target" >/dev/null || auto_chain_ledger_rc=$?
	if [[ "$auto_chain_ledger_rc" -ne 4 ]] && ! jq -e --argjson scope "$scope_json" '.review_scope == $scope' "$ledger_path" >/dev/null 2>&1; then
		scoped_target="${canonical_target}:auto-scope:${scope_digest}"
		scoped_path="$(gc_ledger_path "$scoped_target" claude)" || return 1
		canonical_target="$scoped_target"
		ledger_path="$scoped_path"
		auto_chain_ledger_rc=0
		"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --last-decision --ledger "$ledger_path" --target "$canonical_target" >/dev/null || auto_chain_ledger_rc=$?
	fi
	if [[ "$auto_chain_ledger_rc" -eq 4 ]]; then
		"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --init --ledger "$ledger_path" --target "$canonical_target" \
			--review-base "$resolved_base_oid" --review-head "$resolved_head_oid" --review-branch "$review_branch" >/dev/null || return 1
		auto_chain_ledger_rc=0
	elif [[ "$auto_chain_ledger_rc" -ne 0 && "$auto_chain_ledger_rc" -ne 5 ]]; then
		return 1
	elif ! jq -e --argjson scope "$scope_json" '.review_scope == $scope' "$ledger_path" >/dev/null 2>&1; then
		printf 'review-gauntlet: the scope-keyed ledger holds a different review scope: %s\n' "$ledger_path" >&2
		return 1
	fi
}
