# shellcheck shell=bash disable=SC1091,SC2034,SC2154 # sourced; inputs and results are caller variables
# design-delta-sink.sh: sourced by the review-gauntlet terminal.md step.
#
# Log the run's design deltas to the plan or a sidecar. Needs gauntlet-
# common.sh, canonical_target, ledger_path and run_dir. Warns and returns 0
# on every failure.
: "${SKILL_DIR:?set it to the skill directory before sourcing this file}"
# --- body ---
run_design_delta_sink() {
	PLAN_PATH="${PLAN_PATH:-}"
	if [[ -z "${canonical_target:-}" || -z "${ledger_path:-}" || -z "${run_dir:-}" ]]; then
		echo "warning: design delta sink needs canonical_target, ledger_path and run_dir; skipping" >&2
		return 0
	fi
	. "$SKILL_DIR"/lib/state-path-guard.sh
	REPO_ROOT="${checkout_root:-}"
	if [[ -z "$REPO_ROOT" ]] && ! REPO_ROOT="$(gauntlet_checkout_root)"; then
		echo "warning: cannot identify reviewed checkout for design delta sink; skipping" >&2
		return 0
	fi
	design_delta_write_path_is_untracked() {
		local target="$1" rc=0
		gauntlet_state_path_writable "$target" design-delta-sink file "$REPO_ROOT" || rc=$?
		case "$rc" in
		0) return 0 ;;
		1) ;;
		2) echo "warning: refusing non-regular or hard-linked design delta write path: $target" >&2 ;;
		3) echo "warning: refusing to write tracked design delta path: ${target#"$REPO_ROOT"/}" >&2 ;;
		*) echo "warning: cannot classify design delta write path: ${target#"$REPO_ROOT"/}" >&2 ;;
		esac
		return 1
	}
	design_delta_single_link_file() {
		[[ -f "$1" && ! -L "$1" ]] && design_delta_write_path_is_untracked "$1"
	}
	design_delta_private_temp() {
		local template="$1" target
		target="$(mktemp "$template")" || return 1
		if ! design_delta_write_path_is_untracked "$target" || ! design_delta_single_link_file "$target"; then
			design_delta_write_path_is_untracked "$target" && rm -f -- "$target"
			return 1
		fi
		printf '%s\n' "$target"
	}
	report_unknown_design_deltas() {
		echo "warning: Design deltas: unknown — $1" >&2
	}
	BASE_OID="${round_base:-${resolved_base_oid:-}}"
	HEAD_OID="${round_head:-${resolved_head_oid:-}}"
	branch_name=""
	case "$canonical_target" in
	branch:*)
		branch_name="${canonical_target#branch:}"
		case "$branch_name" in
		*...*)
			range_base="${branch_name%%...*}"
			range_head="${branch_name##*...}"
			range_kind=three-dot
			;;
		*..*)
			range_base="${branch_name%%..*}"
			range_head="${branch_name##*..}"
			range_kind=two-dot
			;;
		*)
			range_base="$(gauntlet_clean_git -C "$REPO_ROOT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || echo main)"
			range_head="$branch_name"
			range_kind=bare
			;;
		esac
		HEAD_OID="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_head}^{commit}" 2>/dev/null || true)"
		if [[ "$range_kind" == two-dot ]]; then
			BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${range_base}^{commit}" 2>/dev/null || true)"
		else
			BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" merge-base --end-of-options "$range_base" "$range_head" 2>/dev/null || true)"
		fi
		[[ "$branch_name" == *..* ]] && branch_name="$range_head"
		[[ "$branch_name" == HEAD ]] && branch_name="$(gauntlet_clean_git -C "$REPO_ROOT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
		;;
	pr:*)
		# Legacy ledgers may lack review_scope. Re-resolve the PR from its base
		# branch tip and head, but persist and diff only their merge base.
		pr_number="${canonical_target#pr:}"
		BASE_OID=""
		HEAD_OID=""
		branch_name=""
		if [[ "$pr_number" =~ ^[0-9]+$ ]]; then
			pr_json="$(gh pr view "$pr_number" --json baseRefOid,headRefOid,headRefName 2>/dev/null || true)"
			pr_base_ref_oid="$(jq -r '.baseRefOid // empty' <<<"$pr_json" 2>/dev/null || true)"
			pr_head_oid="$(jq -r '.headRefOid // empty' <<<"$pr_json" 2>/dev/null || true)"
			branch_name="$(jq -r '.headRefName // empty' <<<"$pr_json" 2>/dev/null || true)"
			pr_base_oid="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${pr_base_ref_oid}^{commit}" 2>/dev/null || true)"
			HEAD_OID="$(gauntlet_clean_git -C "$REPO_ROOT" rev-parse --verify --quiet --end-of-options "${pr_head_oid}^{commit}" 2>/dev/null || true)"
			if [[ -n "$pr_base_oid" && -n "$HEAD_OID" ]]; then
				BASE_OID="$(gauntlet_clean_git -C "$REPO_ROOT" merge-base --end-of-options "$pr_base_oid" "$HEAD_OID" 2>/dev/null || true)"
			fi
		fi
		;;
	esac

	state_dir="$(dirname "$ledger_path")"
	for guarded in "$state_dir" "$ledger_path" "$run_dir"; do
		if ! gauntlet_assert_no_symlink "$guarded" design-delta-sink; then
			echo "warning: design delta state path refused; continuing terminal handoff" >&2
			return 0
		fi
	done
	if [[ ! -f "$ledger_path" || ! -r "$ledger_path" ]]; then
		echo "warning: design delta ledger is not a readable regular file; continuing terminal handoff" >&2
		return 0
	fi
	if [[ ! -d "$run_dir" || ! -r "$run_dir" || ! -x "$run_dir" ]]; then
		echo "warning: design delta run state is not a readable searchable directory; continuing terminal handoff" >&2
		return 0
	fi
	if ! target_key="$(printf '%s' "$(basename "${ledger_path%.json}")" | gc_sha1)" ||
		[[ ! "$target_key" =~ ^[0-9a-f]{40}$ ]]; then
		echo "warning: cannot derive a bounded design delta state key; continuing terminal handoff" >&2
		return 0
	fi
	if ! delta_items_file="$(design_delta_private_temp "$state_dir/.design-delta-items.XXXXXX")" ||
		! run_deltas_file="$(design_delta_private_temp "$state_dir/.design-delta-array.XXXXXX")" ||
		! resolution_file="$(design_delta_private_temp "$state_dir/.design-delta-resolution.XXXXXX")"; then
		echo "warning: cannot create private design delta collection files; continuing terminal handoff" >&2
		report_unknown_design_deltas "cannot initialize the collection files"
		return 0
	fi

	ledger_run_id="$(jq -r '.run_id // empty' "$ledger_path" 2>/dev/null || true)"
	if [[ ! "$ledger_run_id" =~ ^[0-9a-f]{20}$ ]] && declare -F gc_sha1 >/dev/null; then
		legacy_seed="$(jq -c '{target:(.target // ""),cap:(.cap // null),k:(.k // null),first_round:(.rounds[0] // null)}' "$ledger_path" 2>/dev/null || true)"
		[[ -n "$legacy_seed" ]] && ledger_run_id="$(printf '%s' "$legacy_seed" | gc_sha1 | cut -c1-20)"
	fi
	run_id="codex-${ledger_run_id:0:12}"
	if [[ ! "$run_id" =~ ^codex-[0-9a-f]{12}$ ]]; then
		echo "warning: cannot derive a design delta run id; skipping" >&2
		return 0
	fi

	ledger_scope=false
	if jq -e 'has("review_scope")' "$ledger_path" >/dev/null 2>&1; then
		if ! jq -e '
      def control_free: type == "string" and (explode | all(. >= 32 and . != 127));
      .review_scope | type == "object"
      and (.base_oid | control_free and test("^[0-9a-f]{40}([0-9a-f]{24})?$"))
      and (.head_oid | control_free and test("^[0-9a-f]{40}([0-9a-f]{24})?$"))
      and (.branch | control_free)
    ' "$ledger_path" >/dev/null 2>&1; then
			echo "warning: invalid reviewed scope in ledger; continuing terminal handoff" >&2
			return 0
		fi
		ledger_scope=true
		# Validate with jq before raw extraction: shell command substitution drops
		# NUL bytes, so extraction must never be the operation that discovers one.
		BASE_OID="$(jq -r '.review_scope.base_oid' "$ledger_path")"
		HEAD_OID="$(jq -r '.review_scope.head_oid' "$ledger_path")"
		branch_name="$(jq -r '.review_scope.branch' "$ledger_path")"
	fi

	scope_file="$state_dir/design-deltas-$target_key-$run_id.scope.json"
	if ! gauntlet_assert_no_symlink "$scope_file" design-delta-sink; then
		echo "warning: design delta scope path refused; continuing terminal handoff" >&2
		return 0
	fi
	if ! design_delta_write_path_is_untracked "$scope_file"; then
		echo "warning: tracked or indeterminate design delta scope path; continuing terminal handoff" >&2
		return 0
	fi
	if [[ -e "$scope_file" ]]; then
		if ! design_delta_single_link_file "$scope_file" ||
			! jq -e --arg run_id "$run_id" --arg target "$canonical_target" --argjson enforce_scope "$ledger_scope" \
				--arg base_oid "$BASE_OID" --arg head_oid "$HEAD_OID" --arg branch "$branch_name" '
      def control_free: type == "string" and (explode | all(. >= 32 and . != 127));
      type == "object"
      and .run_id == $run_id
      and .target == $target
      and (.base_oid | control_free and (. == "" or test("^[0-9a-f]{40}([0-9a-f]{24})?$")))
      and (.head_oid | control_free and (. == "" or test("^[0-9a-f]{40}([0-9a-f]{24})?$")))
      and (.branch | control_free)
      and (($enforce_scope | not) or (.base_oid == $base_oid and .head_oid == $head_oid and .branch == $branch))
    ' "$scope_file" >/dev/null 2>&1; then
			echo "warning: invalid persisted design delta scope; continuing terminal handoff" >&2
			return 0
		fi
		BASE_OID="$(jq -r '.base_oid' "$scope_file")"
		HEAD_OID="$(jq -r '.head_oid' "$scope_file")"
		branch_name="$(jq -r '.branch' "$scope_file")"
	else
		if ! jq -en --arg base_oid "$BASE_OID" --arg head_oid "$HEAD_OID" --arg branch "$branch_name" '
      def control_free: type == "string" and (explode | all(. >= 32 and . != 127));
      ($base_oid | control_free and (. == "" or test("^[0-9a-f]{40}([0-9a-f]{24})?$")))
      and ($head_oid | control_free and (. == "" or test("^[0-9a-f]{40}([0-9a-f]{24})?$")))
      and ($branch | control_free)
    ' >/dev/null 2>&1; then
			echo "warning: invalid reviewed scope before persistence; continuing terminal handoff" >&2
			return 0
		fi
		if [[ -n "$BASE_OID" && -n "$HEAD_OID" ]]; then
			if ! scope_tmp="$(design_delta_private_temp "$state_dir/.design-delta-scope.XXXXXX")"; then
				echo "warning: cannot create private design delta scope temp path; continuing terminal handoff" >&2
				return 0
			fi
			if ! design_delta_single_link_file "$scope_tmp" ||
				! jq -cn --arg run_id "$run_id" --arg target "$canonical_target" \
					--arg base_oid "$BASE_OID" --arg head_oid "$HEAD_OID" --arg branch "$branch_name" \
					'{run_id:$run_id,target:$target,base_oid:$base_oid,head_oid:$head_oid,branch:$branch}' >"$scope_tmp" ||
				! design_delta_write_path_is_untracked "$scope_file" ||
				! design_delta_write_path_is_untracked "$scope_tmp" ||
				! design_delta_single_link_file "$scope_tmp" ||
				! mv "$scope_tmp" "$scope_file"; then
				design_delta_write_path_is_untracked "$scope_tmp" && rm -f "$scope_tmp"
				echo "warning: cannot persist design delta scope; continuing terminal handoff" >&2
				return 0
			fi
		else
			echo "warning: reviewed scope is unavailable; deferring scope persistence" >&2
		fi
	fi

	if ! design_delta_write_path_is_untracked "$delta_items_file" ||
		! design_delta_write_path_is_untracked "$run_deltas_file" ||
		! design_delta_write_path_is_untracked "$resolution_file" ||
		! design_delta_single_link_file "$delta_items_file" ||
		! design_delta_single_link_file "$run_deltas_file" ||
		! design_delta_single_link_file "$resolution_file" ||
		! : >"$delta_items_file" || ! : >"$run_deltas_file" || ! : >"$resolution_file"; then
		echo "warning: cannot initialize design delta collection; continuing terminal handoff" >&2
		report_unknown_design_deltas "cannot initialize the collection files"
		return 0
	fi
	quick_report_digest=""
	collection_complete=true
	triaged_report_stops='[]'
	if [[ -n "${design_delta_quick_round:-}" ]]; then
		if [[ ! "$design_delta_quick_round" =~ ^[1-9][0-9]*$ ]]; then
			echo "warning: invalid quick-mode design delta round; continuing terminal handoff" >&2
			report_unknown_design_deltas "invalid quick-mode report selection"
			return 0
		fi
		first_report_n="$design_delta_quick_round"
		round_count="$design_delta_quick_round"
	else
		first_report_n=1
		round_count="$(jq -er '.rounds | select(type == "array") | length' "$ledger_path" 2>/dev/null || true)"
		if [[ ! "$round_count" =~ ^[0-9]+$ ]]; then
			echo "warning: ledger round count is not an integer; continuing terminal handoff" >&2
			report_unknown_design_deltas "ledger round count is unavailable"
			return 0
		fi
		stop_record="$run_dir/root-cause-stop.json"
		if ! gauntlet_assert_no_symlink "$stop_record" design-delta-sink; then
			collection_complete=false
		elif [[ -e "$stop_record" ]]; then
			if [[ ! -f "$stop_record" ]] ||
				! "$SKILL_DIR"/lib/root-cause-stop.sh --clusters --ledger "$ledger_path" >/dev/null ||
				! triaged_report_stops="$(jq -ces '
        select(length == 1) | .[0]
        | select(type == "object" and .v == 1 and (.stops | type == "array")
          and all(.stops[]; type == "object"))
        | [.stops[] | select(.status == "triaged" and .triage_path == "fixer") | {key, stop_round}]
        | select(all(.[]; (.key | type == "string" and test("\\A[0-9a-f]{64}\\z"))))
      ' "$stop_record")"; then
				echo "warning: cannot read triage report provenance" >&2
				collection_complete=false
				triaged_report_stops='[]'
			fi
		fi
	fi
	for ((round_i = first_report_n; round_i <= round_count; round_i++)); do
		report="$run_dir/round-$round_i/fixer-report.json"
		round_reports=("$report")
		if [[ -z "${design_delta_quick_round:-}" ]]; then
			if ! triage_keys="$(jq -r --argjson round "$round_i" '
        .[] | select(.stop_round == $round) | .key[0:12]
      ' <<<"$triaged_report_stops")"; then
				collection_complete=false
				continue
			fi
			while IFS= read -r triage_key; do
				[[ -n "$triage_key" ]] || continue
				triage_report="$run_dir/round-$round_i/triage-report-$triage_key.json"
				if [[ "$triage_keys" == "$triage_key" && ! -e "$triage_report" && ! -L "$triage_report" ]]; then
					triage_report="$run_dir/round-$round_i/triage-report.json"
				fi
				round_reports+=("$triage_report")
			done <<<"$triage_keys"
		fi
		for report in "${round_reports[@]}"; do
			if ! gauntlet_assert_no_symlink "$report" design-delta-sink; then
				echo "warning: unsafe fixer report skipped: $report" >&2
				collection_complete=false
				continue
			fi
			if [[ ! -e "$report" && ! -L "$report" ]]; then
				if [[ "${report##*/}" != fixer-report.json ]]; then
					echo "warning: missing triage report: $report" >&2
					collection_complete=false
				elif [[ -n "${design_delta_quick_round:-}" ]]; then
					echo "warning: missing quick-mode fixer report: $report" >&2
					collection_complete=false
				fi
				continue
			fi
			if [[ ! -f "$report" ]]; then
				echo "warning: non-regular fixer report skipped: $report" >&2
				collection_complete=false
				continue
			fi
			if [[ -n "${design_delta_quick_round:-}" ]]; then
				quick_report_digest="$(gc_sha1 <"$report")" || {
					echo "warning: cannot hash quick-mode fixer report; continuing terminal handoff" >&2
					report_unknown_design_deltas "cannot identify the quick-mode fixer report"
					return 0
				}
			fi
			if ! report_deltas="$(
				set -o pipefail
				iconv -f UTF-8 -t UTF-8 <"$report" |
					jq -ceRs -L "$SKILL_DIR/lib" '
            include "strict-report";
            strict_report | if has("design_deltas") then .design_deltas else [] end
          '
			)"; then
				echo "warning: invalid fixer report skipped: $report" >&2
				collection_complete=false
				continue
			fi
			if ! design_delta_write_path_is_untracked "$delta_items_file" || ! design_delta_single_link_file "$delta_items_file" ||
				! jq -c '.[]' <<<"$report_deltas" >>"$delta_items_file"; then
				echo "warning: unreadable design_deltas skipped: $report" >&2
				collection_complete=false
			fi
		done
	done
	if [[ "$collection_complete" != true ]]; then
		report_unknown_design_deltas "one or more selected fixer reports could not be collected"
		return 0
	fi
	if ! design_delta_write_path_is_untracked "$run_deltas_file" || ! design_delta_single_link_file "$run_deltas_file" ||
		! jq -s '.' "$delta_items_file" >"$run_deltas_file" 2>/dev/null; then
		echo "warning: design delta collection failed; continuing terminal handoff" >&2
		report_unknown_design_deltas "collection failed or the items file is unreadable"
		return 0
	fi
	if ! delta_count="$(jq -er 'length' "$run_deltas_file" 2>/dev/null)" || [[ ! "$delta_count" =~ ^[0-9]+$ ]]; then
		echo "warning: cannot count collected design deltas; continuing terminal handoff" >&2
		report_unknown_design_deltas "cannot count the collected deltas"
		return 0
	fi
	section_run_id="$run_id"
	if [[ -n "${design_delta_quick_round:-}" ]]; then
		if [[ ! "$quick_report_digest" =~ ^[0-9a-f]{40}$ ]]; then
			echo "warning: cannot derive quick-mode design delta identity; continuing terminal handoff" >&2
			report_unknown_design_deltas "cannot identify the quick-mode fixer report"
			return 0
		fi
		section_run_id="${run_id}-quick-${quick_report_digest:0:12}"
	fi

	resolver_base="${BASE_OID:-__review_base_unavailable__}"
	resolver_head="${HEAD_OID:-__review_head_unavailable__}"
	resolve_args=(--repo-root "$REPO_ROOT" --base "$resolver_base" --head "$resolver_head" --branch "$branch_name")
	[[ -n "$PLAN_PATH" ]] && resolve_args+=(--plan "$PLAN_PATH")
	resolution_reason=""
	if [[ -z "${design_delta_sidecar_reason:-}" ]] &&
		{ ! design_delta_write_path_is_untracked "$resolution_file" || ! design_delta_single_link_file "$resolution_file" ||
			! gauntlet_clean_command "$SKILL_DIR"/lib/resolve-plan.sh "${resolve_args[@]}" >"$resolution_file"; }; then
		resolution_reason="plan resolver failed"
		echo "warning: design delta plan resolution failed; using sidecar" >&2
	elif [[ -z "${design_delta_sidecar_reason:-}" ]] &&
		! jq -e 'type == "object" and (.status | IN("explicit", "unique", "none", "ambiguous")) and (.plan | type == "string") and (.reason | type == "string")' "$resolution_file" >/dev/null 2>&1; then
		resolution_reason="plan resolver returned unusable output"
		echo "warning: unusable design delta plan resolution; using sidecar" >&2
	fi
	if [[ -n "$resolution_reason" ]]; then
		if ! design_delta_write_path_is_untracked "$resolution_file" || ! design_delta_single_link_file "$resolution_file"; then
			return 0
		elif ! jq -cn --arg reason "$resolution_reason" '{status:"none",plan:"",reason:$reason}' >"$resolution_file"; then
			design_delta_write_path_is_untracked "$resolution_file" && design_delta_single_link_file "$resolution_file" || return 0
			printf '{"status":"none","plan":"","reason":"plan resolution unavailable"}\n' >"$resolution_file" || return 0
		fi
	fi

	writer_args=(--repo-root "$REPO_ROOT" --deltas "$run_deltas_file" --run-id "$section_run_id" --target-key "$target_key")
	if [[ -n "${design_delta_sidecar_reason:-}" ]]; then
		writer_args+=(--sidecar-only "$design_delta_sidecar_reason")
	else
		writer_args+=(--resolution "$resolution_file")
	fi
	sink_json=""
	if ! sink_json="$("$SKILL_DIR"/lib/write-design-deltas.sh "${writer_args[@]}")"; then
		echo "warning: design delta write failed; continuing terminal handoff" >&2
		if [[ "$delta_count" -eq 0 ]]; then
			echo "Design deltas: none"
		else
			echo "warning: Design deltas: $delta_count dropped — writer exited without a result envelope" >&2
		fi
		return 0
	fi
	if ! sink_name="$(jq -er 'select(type == "object" and (.sink | IN("none", "plan", "sidecar", "dropped")) and (.path | type == "string") and (.reason | type == "string")) | .sink' <<<"$sink_json" 2>/dev/null)"; then
		echo "warning: unusable design delta sink result; continuing terminal handoff" >&2
		if [[ "$delta_count" -eq 0 ]]; then
			echo "Design deltas: none"
		else
			echo "warning: Design deltas: $delta_count dropped — writer returned no usable result envelope" >&2
		fi
	elif [[ "$sink_name" == "none" ]]; then
		if [[ "$delta_count" -eq 0 ]]; then
			echo "Design deltas: none"
		else
			echo "warning: Design deltas: $delta_count dropped — writer incorrectly reported none" >&2
		fi
	elif [[ "$sink_name" == "dropped" ]]; then
		if [[ "$delta_count" -eq 0 ]] || ! sink_reason="$(jq -er 'select(.reason | length > 0) | .reason' <<<"$sink_json" 2>/dev/null)"; then
			echo "warning: unusable dropped design delta result; continuing terminal handoff" >&2
			if [[ "$delta_count" -eq 0 ]]; then
				echo "Design deltas: none"
			else
				echo "warning: Design deltas: $delta_count dropped — writer omitted the drop reason" >&2
			fi
		else
			echo "warning: Design deltas: $delta_count dropped — $sink_reason" >&2
		fi
	elif sink_path="$(jq -er '.path' <<<"$sink_json" 2>/dev/null)"; then
		if [[ "$sink_name" == sidecar && -n "${design_delta_sidecar_reason:-}" ]] &&
			sink_reason="$(jq -er '.reason | select(length > 0)' <<<"$sink_json" 2>/dev/null)"; then
			printf 'Design deltas: %s (%s)\n' "$sink_path" "$sink_reason"
		else
			echo "Design deltas: $sink_path"
		fi
	else
		echo "warning: design delta sink omitted its path; continuing terminal handoff" >&2
		if [[ "$delta_count" -eq 0 ]]; then
			echo "Design deltas: none"
		else
			echo "warning: Design deltas: $delta_count dropped — writer omitted the sink path" >&2
		fi
	fi
	return 0
}
