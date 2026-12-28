# shellcheck shell=bash disable=SC1091,SC2034,SC2154 # sourced; inputs and results are caller variables
# review-scope.sh: sourced by the review-gauntlet target-and-resume.md step.
#
# Resolve $canonical_target to immutable commit ids: sets resolved_base_oid,
# resolved_head_oid, review_branch, pr_head_ref and pr_base_ref_oid. An
# unresolvable id stays empty and the caller stops.
: "${CLAUDE_PLUGIN_ROOT:?set it to the plugin root before sourcing this file}"
# --- body ---
resolve_review_scope() {
	local pr_number pr_json pr_base_oid range_base range_head range_kind
	local repo_root="${checkout_root:-}"
	. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh
	[[ -n "$repo_root" ]] || repo_root="$(gauntlet_checkout_root)" || return 1
	resolved_base_oid=""
	resolved_head_oid=""
	review_branch=""
	pr_head_ref=""
	pr_base_ref_oid=""
	case "$canonical_target" in
	pr:*)
		pr_number="${canonical_target#pr:}"
		[[ "$pr_number" =~ ^[0-9]+$ ]] || return 1
		pr_json="$(gh pr view "$pr_number" --json baseRefOid,headRefOid,headRefName 2>/dev/null || true)"
		pr_base_ref_oid="$(jq -r '.baseRefOid // empty' <<<"$pr_json" 2>/dev/null || true)"
		resolved_head_oid="$(jq -r '.headRefOid // empty' <<<"$pr_json" 2>/dev/null || true)"
		review_branch="$(jq -r '.headRefName // empty' <<<"$pr_json" 2>/dev/null || true)"
		pr_head_ref="$review_branch"
		pr_base_oid="$(gauntlet_clean_git -C "$repo_root" rev-parse --verify --quiet --end-of-options "${pr_base_ref_oid}^{commit}" 2>/dev/null || true)"
		resolved_head_oid="$(gauntlet_clean_git -C "$repo_root" rev-parse --verify --quiet --end-of-options "${resolved_head_oid}^{commit}" 2>/dev/null || true)"
		if [[ -n "$pr_base_oid" && -n "$resolved_head_oid" ]]; then
			resolved_base_oid="$(gauntlet_clean_git -C "$repo_root" merge-base --end-of-options "$pr_base_oid" "$resolved_head_oid" 2>/dev/null || true)"
		fi
		;;
	branch:*)
		review_branch="${canonical_target#branch:}"
		case "$review_branch" in
		*...*)
			range_base="${review_branch%%...*}"
			range_head="${review_branch##*...}"
			range_kind=three-dot
			;;
		*..*)
			range_base="${review_branch%%..*}"
			range_head="${review_branch##*..}"
			range_kind=two-dot
			;;
		*)
			range_base="$(gauntlet_clean_git -C "$repo_root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo main)"
			range_head="$review_branch"
			range_kind=bare
			;;
		esac
		resolved_head_oid="$(gauntlet_clean_git -C "$repo_root" rev-parse --verify --quiet --end-of-options "${range_head}^{commit}" 2>/dev/null || true)"
		if [[ "$range_kind" == two-dot ]]; then
			resolved_base_oid="$(gauntlet_clean_git -C "$repo_root" rev-parse --verify --quiet --end-of-options "${range_base}^{commit}" 2>/dev/null || true)"
		elif [[ -n "$resolved_head_oid" ]]; then
			resolved_base_oid="$(gauntlet_clean_git -C "$repo_root" merge-base --end-of-options "$range_base" "$resolved_head_oid" 2>/dev/null || true)"
		fi
		[[ "$review_branch" == *..* ]] && review_branch="$range_head"
		if [[ "$review_branch" == HEAD ]]; then
			review_branch="$(gauntlet_clean_git -C "$repo_root" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
		fi
		;;
	*) return 1 ;;
	esac
}
