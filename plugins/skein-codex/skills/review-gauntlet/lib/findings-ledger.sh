#!/usr/bin/env bash
# Derive findings from completed gauntlet rounds without writing any inputs.
#
# Usage:
#   findings-ledger.sh --ledger <path>
#   findings-ledger.sh --table --ledger <path>
#   findings-ledger.sh --schema
#   findings-ledger.sh --help
#
# Pass the convergence ledger as .gauntlet/<ledger-stem>.json (absolute or
# relative to cwd). The round directory is derived by removing .json.
# Default: atomically replace the sibling <ledger-stem>.findings.json.
# --table: print Markdown from that persisted file, with ledger footnotes.
# --schema: print JSON with schema_version, fields, finding_fields, statuses.
# Exit 0 on success, 1 on state/I/O errors, 2 on invalid arguments.
# Errors leave stdout empty and preserve any prior findings file.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"

LEDGER_SCHEMA_VERSION=2
FINDINGS_SCHEMA_VERSION=1

usage() {
	cat <<'USAGE'
usage: findings-ledger.sh [--table] --ledger <path>
       findings-ledger.sh --schema
       findings-ledger.sh --help

Pass .gauntlet/<ledger-stem>.json. Rounds are read from .gauntlet/<ledger-stem>/.
Default writes the sibling <ledger-stem>.findings.json with no stdout.
--table reads it and prints Markdown. --schema prints the JSON field and status lists.
Exit 0 on success, 1 on state/I/O errors, or 2 on invalid arguments.
USAGE
}

fail() {
	printf 'findings-ledger: %s\n' "$1" >&2
	exit 1
}

invalid_usage() {
	usage >&2
	exit 2
}

schema() {
	jq -n --argjson version "$FINDINGS_SCHEMA_VERSION" '{
		schema_version: $version,
		fields: ["schema_version", "tracking", "skipped_rounds", "findings"],
		finding_fields: ["id", "key", "status", "file", "line", "category", "summary",
			"round_found", "round_claimed", "round_fixed", "found_at_oid", "fix_oid", "root_cause_key"],
		statuses: ["regressed", "fixed", "deferred", "claimed", "open"]
	}'
}

guard() {
	gauntlet_assert_no_symlink "$1" findings-ledger || exit 1
}

guard_directory() {
	guard "$1"
	if [[ -e "$1" && (! -d "$1" || ! -r "$1" || ! -x "$1") ]]; then
		fail "expected a readable, searchable directory at $1"
	fi
}

guard_regular() {
	guard "$1"
	if [[ -e "$1" && ! -f "$1" ]]; then
		fail "expected a regular file at $1"
	fi
}

read_object() {
	local path="$1"
	guard_regular "$path"
	if [[ ! -f "$path" || ! -r "$path" ]]; then
		fail "file not found or unreadable at $path"
	fi
	jq -ces 'select(length == 1) | .[0] | objects' "$path" ||
		fail "expected one JSON object at $path"
}

read_optional_object() {
	if [[ ! -e "$1" && ! -L "$1" ]]; then
		printf 'null\n'
	else
		read_object "$1"
	fi
}

read_optional_rows() {
	local path="$1"
	guard_regular "$path"
	if [[ ! -e "$path" ]]; then
		printf 'null\n'
		return
	fi
	jq -cRs '
		if length == 0 then []
		else ((endswith("\n")) as $terminated | split("\n") | if $terminated then .[:-1] else . end) | map(
			fromjson | if type == "object" and (.key | type == "string" and length > 0)
			then . else error("expected a keyed object") end)
		end
	' "$path" || fail "invalid keyed JSONL at $path"
}

validate_ledger() {
	local effective_version
	effective_version="$(jq -er --argjson max "$LEDGER_SCHEMA_VERSION" '
		def keys_ok:
			type == "array" and all(.[]; type == "string" and length > 0);
		def optional_keys($field):
			(has($field) | not) or (.[$field] | keys_ok);
		if (.rounds | type != "array") or
		   (optional_keys("fixed_keys") and optional_keys("pending_claims") | not) or
		   (all(.rounds[]; type == "object" and optional_keys("present_keys") and optional_keys("claimed_keys")) | not)
		then error("invalid convergence ledger shape") else . end
		| (if has("schema_version") then .schema_version else 1 end)
		| if type != "number" or floor != . then error("schema_version must be an integer")
		  elif . > $max then tostring
		  else "known" end
	' <<<"$ledger")" || fail "cannot read ledger at $ledger_path"
	if [[ "$effective_version" != known ]]; then
		printf 'findings-ledger: warning: schema_version %s exceeds supported version %s; reading known fields\n' \
			"$effective_version" "$LEDGER_SCHEMA_VERSION" >&2
	fi
}

collect_round_files() {
	local round dir reconciled rows quarantine oids
	for ((round = 1; round <= round_count; round++)); do
		dir="$run_dir/round-$round"
		guard_directory "$dir"
		reconciled="$(read_optional_object "$dir/reconciled.json")" || return 1
		read_optional_object "$dir/fixer-report.json" >/dev/null || return 1
		guard_regular "$dir/claimed-keys.txt"
		if [[ -e "$dir/claimed-keys.txt" && ! -r "$dir/claimed-keys.txt" ]]; then
			fail "file unreadable at $dir/claimed-keys.txt"
		fi
		rows="$(read_optional_rows "$dir/present-findings.jsonl")" || return 1
		quarantine="$(read_optional_rows "$dir/quarantine.jsonl")" || return 1
		oids="$(read_optional_object "$dir/oids.json")" || return 1
		if [[ "$reconciled" == null || "$rows" == null ]]; then
			rows=null
		fi
		printf '{"rows":%s,"quarantine":%s,"oids":%s}\n' "$rows" "$quarantine" "$oids"
	done
}

derive_findings() {
	{
		printf '%s\n' "$ledger"
		collect_round_files || exit 1
		read_optional_rows "$run_dir/open-guardrail8.jsonl"
	} | jq -s --argjson version "$FINDINGS_SCHEMA_VERSION" '
		def first_seen($rounds; rows):
			reduce ($rounds | to_entries[]) as {$key, $value} ({};
				reduce ($value | rows)[] as $finding (.;
					.[$finding] //= ($key + 1)));

		# Replay ledger-promote.jq in order: evaluate existing claims before
		# adding current claims. The fixed set gates legacy replay, since
		# older ledgers could omit present-key evidence without recording it.
		def promotions($rounds; $fixed):
			reduce ($rounds | to_entries[]) as {$key, $value} ({pending: [], rounds: {}};
				if $value.pass_type == "full" and ($value.unresolved_gates // 0) == 0
					and ($value | has("present_keys")) and $value.present_supplied != false
				then reduce (.pending - $value.present_keys)[] as $promoted (.;
					if $fixed | has($promoted) then .rounds[$promoted] = ($key + 1) else . end)
					| .pending = []
				else . end
				| .rounds as $confirmed
				| .pending = ((.pending + (($value.claimed_keys // []) | map(
					select(. as $claim | $confirmed | has($claim) | not)))) | unique))
			| .rounds;

		def index_keys: map({key: ., value: true}) | from_entries;
		def oid: strings | select(length > 0);

		.[0] as $ledger
		| .[1:-1] as $files
		| $ledger.rounds as $rounds
		| ($ledger | has("fixed_keys") or has("pending_claims")
			or any(.rounds[]; has("present_keys") or has("claimed_keys"))) as $tracking
		| (($ledger.fixed_keys // []) | index_keys) as $fixed
		| (($ledger.pending_claims // []) | index_keys) as $pending
		| (($rounds[-1].present_keys // []) | index_keys) as $last
		| ([($files[-1].quarantine // [])[], (.[-1] // [])[] | .key] | index_keys) as $deferred
		| first_seen($rounds; .present_keys // []) as $seen
		| first_seen($files; [.rows[]?.key]) as $display_seen
		| (reduce ($rounds | to_entries[]) as {$key, $value} ({};
			reduce ($value.claimed_keys // [])[] as $claim (.; .[$claim] = ($key + 1)))) as $claimed
		| promotions($rounds; $fixed) as $confirmed
		| (if $tracking then (($seen + $claimed + $fixed + $pending) | keys)
		   else (($display_seen + $deferred) | keys) end) as $keys
		| ($keys | group_by(.[0:6]) | map({key: .[0][0:6], value: length}) | from_entries) as $prefixes
		| {
			schema_version: $version,
			tracking: $tracking,
			skipped_rounds: ([$files[] | select(.rows == null)] | length),
			findings: [$keys[] as $key
				| $seen[$key] as $found
				| $claimed[$key] as $claim
				| (if $tracking then $found else $display_seen[$key] end) as $display_round
				| (if $display_round == null then null
				   else (first($files[$display_round - 1].rows[]? | select(.key == $key)) // null)
				   end) as $display
				| (if $fixed[$key] and $last[$key] then "regressed"
				   elif $fixed[$key] then "fixed"
				   elif $deferred[$key] then "deferred"
				   elif $pending[$key] then "claimed"
				   else "open" end) as $status
				| (if $claim == null then null else $files[$claim - 1].oids end) as $claim_oids
				| ($key[0:6]) as $prefix
				| {
					id: ("F-" + (if $prefixes[$prefix] > 1 then $key[0:8] else $prefix end)),
					key: $key,
					status: $status,
					file: $display.file,
					line: $display.line,
					category: $display.category,
					summary: $display.summary,
					round_found: $found,
					round_claimed: $claim,
					round_fixed: $confirmed[$key],
					found_at_oid: (if $found == null then null else ($files[$found - 1].oids.start_oid | oid // null) end),
					fix_oid: (if ($status == "claimed" or $status == "fixed" or $status == "regressed")
							and ($claim_oids.start_oid | oid // null) != null
							and $claim_oids.end_oid != $claim_oids.start_oid
						then ($claim_oids.end_oid | oid // null) else null end),
					root_cause_key: null
				}]
		}
	'
}

render_table() {
	local report quarantine_path legacy_quarantine=0
	report="$(read_object "$output_path")" || exit 1
	if ((round_count > 0)); then
		guard_directory "$run_dir/round-$round_count"
		quarantine_path="$run_dir/round-$round_count/quarantine.jsonl"
		guard_regular "$quarantine_path"
		if [[ ! -f "$quarantine_path" ]]; then
			legacy_quarantine="$(jq -er '
				(.rounds[-1].quarantine_size // 0)
				| select(type == "number" and . >= 0 and floor == .)
			' <<<"$ledger")" || fail "invalid last-round quarantine_size at $ledger_path"
		fi
	fi
	jq -er --argjson legacy_quarantine "$legacy_quarantine" '
		def cell:
			gsub("[[:cntrl:]]"; " ")
			| gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")
			| gsub("(?<char>[|`*_\\[\\]\\\\])"; "&#\(.char | explode[0]);");
		def short: if length > 80 then .[0:79] + "…" else . end;
		if (.tracking | type != "boolean") or (.findings | type != "array") then error("invalid findings file")
		else [
			"| ID | Status | File | Summary |",
			"| --- | --- | --- | --- |",
			(.findings[] | "| \(.id | cell) | \(.status | cell) | \((.file // "—") | cell) | \((.summary // "—") | short | cell) |"),
			(if .tracking then empty else "", "Key tracking was unavailable. Only open and deferred statuses are shown." end),
			(if $legacy_quarantine > 0 then "", "The last round recorded \($legacy_quarantine) quarantined findings without a per-finding quarantine file." else empty end)
		] | join("\n") end
	' <<<"$report"
}

mode="write"
ledger_path=""
if [[ $# -eq 1 ]]; then
	case "$1" in
	--help | -h)
		usage
		exit 0
		;;
	--schema)
		schema || fail "cannot render schema"
		exit 0
		;;
	esac
fi
while (($# > 0)); do
	case "$1" in
	--table)
		[[ "$mode" == write ]] || invalid_usage
		mode=table
		;;
	--ledger)
		[[ $# -ge 2 && -z "$ledger_path" && -n "$2" ]] || invalid_usage
		ledger_path="$2"
		shift
		;;
	*) invalid_usage ;;
	esac
	shift
done
ledger_name="${ledger_path##*/}"
ledger_parent="${ledger_path%/*}"
[[ -n "${ledger_name%.json}" && "$ledger_name" == *.json && "${ledger_parent##*/}" == .gauntlet ]] ||
	invalid_usage
[[ "$ledger_path" == /* ]] || ledger_path="$PWD/$ledger_path"
run_dir="${ledger_path%.json}"
output_path="$run_dir.findings.json"

ledger="$(read_object "$ledger_path")" || exit 1
validate_ledger
round_count="$(jq -er '.rounds | length' <<<"$ledger")" || fail "cannot count rounds at $ledger_path"
guard_directory "$run_dir"

if [[ "$mode" == table ]]; then
	table="$(render_table)" || fail "cannot render table from $output_path"
	printf '%s\n' "$table"
	exit 0
fi

guard_regular "$output_path"
tmp="$(mktemp "${ledger_path%/*}/.findings.XXXXXX")" || fail "cannot create findings temp file"
trap 'rm -f -- "$tmp"' EXIT
derive_findings >"$tmp" || fail "cannot derive findings for $ledger_path"
guard_regular "$output_path"
mv -f -- "$tmp" "$output_path" || fail "cannot replace $output_path"
