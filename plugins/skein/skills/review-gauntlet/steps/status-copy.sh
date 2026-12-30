# shellcheck shell=bash disable=SC1091,SC2034,SC2154 # sourced; inputs and results are caller variables
# status-copy.sh: sourced by the review-gauntlet round-commands.md step.
#
# Print the path of a status-only copy of a gate envelope that counts
# actionable findings only. Needs gate_out_dir and state-path-guard.sh.
: "${CLAUDE_PLUGIN_ROOT:?set it to the plugin root before sourcing this file}"
# --- body ---
gauntlet_status_copy() {
	local envelope="$1" name copy normalized
	name="$(basename "$envelope" .envelope.json)"
	copy="$gate_out_dir/$name.status.tool-out.json"
	normalized="$gate_out_dir/$name.normalized.jsonl"
	[[ -f "$normalized" ]] || normalized=/dev/null
	gauntlet_assert_no_symlink "$copy" status-copy || {
		printf '%s\n' "$copy"
		return 1
	}
	gauntlet_assert_no_symlink "$envelope" status-copy || {
		printf '%s\n' "$envelope"
		return 1
	}
	if jq --arg lens "$name" --slurpfile actionable "$gate_out_dir/findings.jsonl" \
		--slurpfile normalized "$normalized" '
      [$actionable[] | select(.lens == $lens)] as $kept
      | (if .degraded_reason != null and (.status == "approve" or .status == "needs-attention") then .status = "error"
         elif ((.findings // []) | length) > 0 and ($kept | length) == 0 then
           (if ($normalized | length) == 0 then .status = "error" | .degraded_reason = "normalized findings missing"
            elif .status == "needs-attention" then .status = "approve" else . end)
         else . end)
      | .findings = $kept
    ' "$envelope" >"$copy" 2>/dev/null; then
		printf '%s\n' "$copy"
	else
		printf '%s\n' "$envelope"
	fi
}
