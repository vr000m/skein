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
# --table: print Markdown from that persisted file, with ledger footnotes and
#   one line per recorded root-cause stop.
# --schema: print JSON with schema_version, fields, finding_fields, statuses.
# Exit 0 on success, 1 on state/I/O errors, 2 on invalid arguments.
# Errors leave stdout empty and preserve any prior findings file.

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh disable=SC1091
. "$SCRIPT_DIR/gauntlet-common.sh"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh disable=SC1091
. "$SCRIPT_DIR/root-causes-common.sh"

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

guard_writable() {
	local rc=0
	gauntlet_state_path_writable "$1" findings-ledger file || rc=$?
	case "$rc" in
	0) ;;
	1) exit 1 ;;
	2) fail "expected a regular file with one hard link at $1" ;;
	*) fail "refusing to write tracked or indeterminate path $1" ;;
	esac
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
	# A blank line carries no row, as in finding-key.sh; printf '%s\n' "$rows"
	# writes one for an empty list, and refusing it would hide every status.
	jq -cRs '
		split("\n") | map(select(test("^[ \t\r]*$") | not)
			| fromjson | if type == "object" and (.key | type == "string" and length > 0)
			then . else error("expected a keyed object") end)
	' "$path" || fail "invalid keyed JSONL at $path"
}

# A ledger the convergence reader refuses would publish a findings file for
# state the loop cannot resume, so its verdict comes first.
validate_ledger() {
	local effective_version reader_err reader_rc=0
	reader_err="$("$SCRIPT_DIR/convergence-ledger.sh" --last-decision --ledger "$ledger_path" 2>&1 >/dev/null)" ||
		reader_rc=$?
	case "$reader_rc" in
	0 | 5) ;;
	*) fail "the convergence reader refuses the ledger at $ledger_path: ${reader_err##*$'\n'}" ;;
	esac
	effective_version="$(jq -er --argjson max "$LEDGER_SCHEMA_VERSION" "$GC_JQ_LEDGER_INT"'
		def keys_ok:
			type == "array" and all(.[]; type == "string" and length > 0);
		def optional_keys($field):
			(has($field) | not) or (.[$field] | keys_ok);
		if (.rounds | type != "array") or
		   (optional_keys("fixed_keys") and optional_keys("pending_claims") | not) or
		   (all(.rounds[]; type == "object" and optional_keys("present_keys") and optional_keys("claimed_keys")) | not)
		then error("invalid convergence ledger shape") else . end
		| (if has("schema_version") then .schema_version else 1 end)
		| if (ledger_int | not) then error("schema_version must be an integer")
		  elif . > $max then tostring
		  else "known" end
	' <<<"$ledger")" || fail "cannot read ledger at $ledger_path"
	if [[ "$effective_version" != known ]]; then
		printf 'findings-ledger: warning: schema_version %s exceeds supported version %s; reading known fields\n' \
			"$effective_version" "$LEDGER_SCHEMA_VERSION" >&2
	fi
}

# The derivation takes nothing from fixer-report.json: claims come from the
# ledger and the round's key files. So an unusable report only earns a
# warning. The file is opened only once it is a regular non-symlink, so a
# FIFO or a link is never read.
warn_unusable_report() {
	local path="$1" round="$2" usable=1
	if ! gauntlet_assert_no_symlink "$path" findings-ledger 2>/dev/null; then
		usable=0
	elif [[ -e "$path" ]]; then
		if [[ ! -f "$path" || ! -r "$path" ]] ||
			! jq -es 'length == 1 and (.[0] | type == "object")' "$path" >/dev/null 2>&1; then
			usable=0
		fi
	else
		return 0
	fi
	if [[ "$usable" -eq 0 ]]; then
		printf 'findings-ledger: warning: ignoring unusable fixer-report.json in round %s\n' "$round" >&2
	fi
}

collect_round_files() {
	local round dir reconciled rows quarantine oids causes
	for ((round = 1; round <= round_count; round++)); do
		dir="$run_dir/round-$round"
		guard_directory "$dir"
		reconciled="$(read_optional_object "$dir/reconciled.json")" || return 1
		warn_unusable_report "$dir/fixer-report.json" "$round"
		guard_regular "$dir/claimed-keys.txt"
		if [[ -e "$dir/claimed-keys.txt" && ! -r "$dir/claimed-keys.txt" ]]; then
			fail "file unreadable at $dir/claimed-keys.txt"
		fi
		rows="$(read_optional_rows "$dir/present-findings.jsonl")" || return 1
		# finding-key.sh keys no row with a non-string file, category or
		# summary, and --table renders file and summary as text.
		if [[ "$rows" != null ]] && ! jq -e 'all(.[]; all(.file, .category, .summary; . == null or type == "string"))' <<<"$rows" >/dev/null; then
			fail "non-string file, category or summary in $dir/present-findings.jsonl"
		fi
		quarantine="$(read_optional_rows "$dir/quarantine.jsonl")" || return 1
		oids="$(read_optional_object "$dir/oids.json")" || return 1
		causes="$(root_causes_read_round "$run_dir" "$round")" || fail "cannot read $dir/root-causes.jsonl"
		causes="$(jq -cs . <<<"$causes")" || fail "cannot collect $dir/root-causes.jsonl"
		if [[ "$reconciled" == null || "$rows" == null ]]; then
			rows=null
		fi
		printf '{"rows":%s,"quarantine":%s,"oids":%s,"causes":%s}\n' "$rows" "$quarantine" "$oids" "$causes"
	done
}

# The Guardrail 8 rows of completed rounds. Once --prepare-round has started
# the next round, the run-level file can lack rows that unfinished round
# replaced or removed; the copy taken at its start still holds them. The two
# are unioned, so a stray or stale copy can add rows but never hide a live
# one, and a copy is read only from a round directory --prepare-round would
# accept, so a tracked one adds nothing.
read_guardrail8_rows() {
	local round_dir="$run_dir/round-$((round_count + 1))" base live rc=0
	base=null
	gauntlet_state_path_writable "$round_dir" findings-ledger directory || rc=$?
	case "$rc" in
	0) base="$(read_optional_rows "$round_dir/open-guardrail8.base.jsonl")" || return 1 ;;
	1) return 1 ;;
	2) ;;
	*) printf 'findings-ledger: warning: ignoring the Guardrail 8 copy in tracked or indeterminate %s\n' "$round_dir" >&2 ;;
	esac
	live="$(read_optional_rows "$run_dir/open-guardrail8.jsonl")" || return 1
	printf '%s\n%s\n' "$base" "$live" | jq -cs 'map(. // []) | add'
}

derive_findings() {
	# Collected first: a failed read must stop here, not feed jq a truncated
	# stream whose type errors bury the real diagnostic.
	local round_files guardrail8_rows
	round_files="$(collect_round_files)" || return 1
	guardrail8_rows="$(read_guardrail8_rows)" || return 1
	{
		printf '%s\n' "$ledger"
		[[ -z "$round_files" ]] || printf '%s\n' "$round_files"
		printf '%s\n' "$guardrail8_rows"
	} | jq -s --argjson version "$FINDINGS_SCHEMA_VERSION" '
		def first_seen($rounds; rows):
			reduce ($rounds | to_entries[]) as {$key, $value} ({};
				reduce ($value | rows)[] as $finding (.;
					.[$finding] //= ($key + 1)));

		# Replay ledger-promote.jq in order: evaluate existing claims before
		# adding current claims. A version 1 ledger, stamped or not, may hold
		# 0.16.1 rounds that stored an omitted --present-keys as [] without
		# marking it, so such a round is replayed both ways. Only replays that
		# end on the ledger fixed_keys and pending_claims survive, and a key
		# gets a round only when every surviving replay agrees on it.
		def promotions($rounds; $fixed; $pending; $legacy):
			reduce ($rounds | to_entries[]) as {$key, $value} ([{pending: [], rounds: {}}];
				(if $value.pass_type != "full" or ($value.unresolved_gates // 0) != 0
					or ($value | has("present_keys") | not) or $value.present_supplied == false
				 then [false]
				 elif $legacy and ($value | has("present_supplied") | not) and $value.present_keys == []
				 then [true, false]
				 else [true] end) as $evaluations
				| [.[] as $replay | $evaluations[] as $evaluates | $replay
					| if $evaluates then
						(.pending - $value.present_keys) as $promoted
						| select(all($promoted[]; . as $p | $fixed | has($p)))
						| reduce $promoted[] as $p (.; .rounds[$p] = ($key + 1))
						| .pending = []
					  else . end
					| .rounds as $confirmed
					| .pending = ((.pending + (($value.claimed_keys // []) | map(
						select(. as $claim | $confirmed | has($claim) | not)))) | unique)]
				| unique)
			| map(select((.rounds | keys) == ($fixed | keys) and .pending == ($pending | keys)))
			| if length == 0 then {}
			  else reduce .[1:][] as $replay (.[0].rounds;
				with_entries(select($replay.rounds[.key] == .value)))
			  end;

		# Longest prefix a key shares with any other key; in sorted order the
		# longest shared prefix is always with a neighbour.
		def shared_prefixes:
			def common($a; $b):
				([$a, $b | length] | min) as $n
				| first((range(0; $n) | select($a[.:. + 1] != $b[.:. + 1])), $n);
			. as $sorted
			| [range(0; length) as $i | {key: $sorted[$i], value: ([
				(if $i > 0 then common($sorted[$i - 1]; $sorted[$i]) else 0 end),
				(if $i + 1 < ($sorted | length) then common($sorted[$i]; $sorted[$i + 1]) else 0 end)
			] | max)}] | from_entries;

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
		# A Guardrail 8 row counts only once the ledger lists its round: the
		# conductor writes it before the ledger append of its round, which an
		# interrupted run never reaches.
		| ([$files[].quarantine[]?, ((.[-1] // [])[]
			| select(.round | type == "number" and floor == . and . >= 1 and . <= ($rounds | length)))
			| .key] | index_keys) as $deferred
		| first_seen($rounds; .present_keys // []) as $seen
		| first_seen($files; [.rows[]?.key]) as $display_seen
		| (reduce ($rounds | to_entries[]) as {$key, $value} ({};
			reduce ($value.claimed_keys // [])[] as $claim (.; .[$claim] = ($key + 1)))) as $claimed
		| promotions($rounds; $fixed; $pending;
			($ledger | if has("schema_version") then .schema_version else 1 end) < 2) as $confirmed
		| (if $tracking then (($seen + $claimed + $fixed + $pending + $deferred) | keys)
		   else (($display_seen + $deferred) | keys) end) as $keys
		| ($keys | shared_prefixes) as $shared
		| {
			schema_version: $version,
			tracking: $tracking,
			skipped_rounds: ([$files[] | select(.rows == null)] | length),
			findings: [$keys[] as $key
				| $seen[$key] as $found
				| $claimed[$key] as $claim
				| $display_seen[$key] as $display_round
				| (if $display_round == null then null
				   else (first($files[$display_round - 1].rows[]? | select(.key == $key)) // null)
				   end) as $display
				| (if $fixed[$key] and $last[$key] then "regressed"
				   elif $fixed[$key] then "fixed"
				   elif $deferred[$key] then "deferred"
				   elif $pending[$key] then "claimed"
				   else "open" end) as $status
				| (if $claim == null then null else $files[$claim - 1].oids end) as $claim_oids
				| {
					id: ("F-" + $key[0:(if $shared[$key] < 6 then 6 else ([8, $shared[$key] + 1] | max) end)]),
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
					root_cause_key: (if $claim == null then null
						else (first($files[$claim - 1].causes[] | select(.finding_key == $key) | .root_cause_key) // null)
						end)
				}]
		}
	'
}

render_table() {
	local report round quarantine_path legacy_quarantine=0 stops
	report="$(read_object "$output_path")" || exit 1
	for ((round = 1; round <= round_count; round++)); do
		guard_directory "$run_dir/round-$round"
		quarantine_path="$run_dir/round-$round/quarantine.jsonl"
		guard_regular "$quarantine_path"
		if [[ ! -f "$quarantine_path" ]]; then
			legacy_quarantine="$(jq -er "$GC_JQ_LEDGER_INT"'
				(.rounds[-1].quarantine_size // 0)
				| select(ledger_int and . >= 0)
			' <<<"$ledger")" || fail "invalid last-round quarantine_size at $ledger_path"
			break
		fi
	done
	if ! stops="$("$SCRIPT_DIR/root-cause-stop.sh" --clusters --ledger "$ledger_path")" ||
		! stops="$(jq -ces '
			select(all(.[]; (.key | type == "string") and (.status | type == "string")
				and (.rounds | type == "array")
				and (.label | type == "string") and (.mechanism | type == "string")))
		' <<<"$stops")"; then
		printf 'findings-ledger: warning: skipping unusable root-cause stop history for %s\n' "$ledger_path" >&2
		stops='[]'
	fi
	jq -er --argjson legacy_quarantine "$legacy_quarantine" --argjson rounds "$round_count" --argjson stops "$stops" '
		def cell:
			# Bidi marks, embeddings, overrides and isolates in untrusted
			# finding text would reorder how a reader sees the row.
			gsub("[[:cntrl:]\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]"; " ")
			| gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")
			| gsub("(?<char>[|`*_\\[\\]\\\\])"; "&#\(.char | explode[0]);");
		def short: if length > 80 then .[0:79] + "…" else . end;
		if (.tracking | type != "boolean") or (.findings | type != "array") then error("invalid findings file")
		else [
			"| ID | Status | File | Summary |",
			"| --- | --- | --- | --- |",
			(.findings[] | "| \(.id | cell) | \(.status | cell) | \((.file // "—") | cell) | \((.summary // "—") | short | cell) |"),
			(if .tracking or $rounds == 0 or (.findings | length) == 0 then empty
			 else "", "Key tracking was unavailable. Only open and deferred statuses are shown." end),
			(if $legacy_quarantine > 0 then "", "The last round recorded \($legacy_quarantine) quarantined findings. Rounds without a per-finding quarantine file can list some of them as open." else empty end),
			(if ($stops | length) > 0 then "", ($stops[]
				| "- Root-cause stop \(.key[0:8] | cell) (\(.status | cell)), rounds \([.rounds[]? | tostring] | join(", ") | cell): \((.label // "—") | cell): \((.mechanism // "—") | cell)")
			 else empty end)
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
# A *.findings.json name in any letter case is another ledger's output, never
# a ledger, so the output below can never name a ledger, even on a
# case-insensitive volume (convergence-ledger.sh refuses it too).
[[ -n "${ledger_name%.json}" && "$ledger_name" == *.json && "${ledger_parent##*/}" == .gauntlet ]] ||
	invalid_usage
gc_is_findings_name "$ledger_name" && invalid_usage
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

guard_writable "$output_path"
tmp="$(mktemp "${ledger_path%/*}/.findings.XXXXXX")" || fail "cannot create findings temp file"
trap 'rm -f -- "$tmp"' EXIT
derive_findings >"$tmp" || fail "cannot derive findings for $ledger_path"
guard_writable "$output_path"
mv -f -- "$tmp" "$output_path" || fail "cannot replace $output_path"
