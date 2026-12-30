# shellcheck shell=bash disable=SC1091,SC2034,SC2154 # sourced; inputs and results are caller variables
# quick-state.sh: sourced by the review-gauntlet quick-mode.md step.
#
# Select or initialise the quick-mode ledger generation: sets ledger_path,
# run_dir, round_n and quick_ledger_rc. Needs the resolved scope.
: "${SKILL_DIR:?set it to the skill directory before sourcing this file}"
# --- body ---
prepare_quick_design_delta_state() {
	local quick_scope_json quick_scope_digest quick_scoped_target quick_scoped_path
	local legacy_ledger_path selected_target legacy_rc
	if ! declare -F gc_ledger_path >/dev/null; then
		. "$SKILL_DIR"/lib/gauntlet-common.sh
	fi
	quick_scope_json="$(jq -cn --arg base "$resolved_base_oid" --arg head "$resolved_head_oid" --arg branch "$review_branch" \
		'{base_oid:$base,head_oid:$head,branch:$branch}')" || return 1
	quick_scope_digest="$(printf '%s' "$quick_scope_json" | gc_sha1)" || return 1
	[[ "$quick_scope_digest" =~ ^[0-9a-f]{40}$ ]] || return 1
	quick_scoped_target="${canonical_target}:quick-scope:${quick_scope_digest}"
	quick_scoped_path="$(gc_ledger_path "$quick_scoped_target" codex)" || return 1
	legacy_ledger_path="$(gc_ledger_path "$canonical_target" codex)" || return 1
	ledger_path="$quick_scoped_path"
	selected_target="$quick_scoped_target"
	quick_ledger_rc=0
	"$SKILL_DIR"/lib/convergence-ledger.sh --last-decision --ledger "$ledger_path" --target "$selected_target" >/dev/null || quick_ledger_rc=$?
	if [[ "$quick_ledger_rc" -eq 4 ]]; then
		legacy_rc=0
		"$SKILL_DIR"/lib/convergence-ledger.sh --last-decision --ledger "$legacy_ledger_path" --target "$canonical_target" >/dev/null || legacy_rc=$?
		case "$legacy_rc" in
		0 | 5)
			if jq -e '.quick_owner == "codex-quick-v1" and has("review_scope")' "$legacy_ledger_path" >/dev/null 2>&1; then
				if jq -e --arg base "$resolved_base_oid" --arg head "$resolved_head_oid" --arg branch "$review_branch" \
					'.review_scope == {base_oid:$base,head_oid:$head,branch:$branch}' "$legacy_ledger_path" >/dev/null 2>&1; then
					ledger_path="$legacy_ledger_path"
					selected_target="$canonical_target"
					quick_ledger_rc="$legacy_rc"
				fi
			elif jq -e '.quick_owner == "codex-quick-v1" and (has("review_scope") | not)' "$legacy_ledger_path" >/dev/null 2>&1; then
				"$SKILL_DIR"/lib/convergence-ledger.sh --bind-review-scope --ledger "$legacy_ledger_path" --target "$canonical_target" \
					--review-base "$resolved_base_oid" --review-head "$resolved_head_oid" --review-branch "$review_branch" >/dev/null || return 1
				ledger_path="$legacy_ledger_path"
				selected_target="$canonical_target"
				quick_ledger_rc="$legacy_rc"
			else
				echo "warning: legacy target ledger is not provably quick-owned; refusing migration" >&2
				return 1
			fi
			;;
		4) ;;
		*)
			echo "warning: legacy quick-mode ledger startup failed; stopping before gates" >&2
			return 1
			;;
		esac
	fi
	case "$quick_ledger_rc" in
	4)
		"$SKILL_DIR"/lib/convergence-ledger.sh --init --ledger "$ledger_path" --target "$selected_target" \
			--review-base "$resolved_base_oid" --review-head "$resolved_head_oid" --review-branch "$review_branch" >/dev/null || return 1
		;;
	0 | 5)
		if ! jq -e --arg base "$resolved_base_oid" --arg head "$resolved_head_oid" --arg branch "$review_branch" '
        .review_scope == {base_oid:$base,head_oid:$head,branch:$branch}
      ' "$ledger_path" >/dev/null 2>&1; then
			echo "warning: quick-mode ledger generation has an invalid review scope; stopping before gates" >&2
			return 1
		fi
		;;
	*)
		echo "warning: quick-mode ledger startup failed; stopping before gates" >&2
		return 1
		;;
	esac
	run_dir="$("$SKILL_DIR"/lib/convergence-ledger.sh --run-dir --ledger "$ledger_path")" || return 1
	quick_round_count="$(jq -er '.rounds | select(type == "array") | length' "$ledger_path")" || return 1
	round_n="$((quick_round_count + 1))"
	"$SKILL_DIR"/lib/convergence-ledger.sh --prepare-round "$round_n" --ledger "$ledger_path" || return 1
}
