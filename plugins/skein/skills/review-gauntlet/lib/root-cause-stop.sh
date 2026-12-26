#!/usr/bin/env bash
# The root-cause stop rule, its stop record and the post-triage-stop helpers.
#
# Usage: root-cause-stop.sh <mode> --ledger <path>, where <mode> is one of
#   --prior                          one {root_cause_key, label, mechanism}
#                                    line per key in the ledger-listed rounds
#   --check                          `none`, or the cluster that fires the stop
#   --clusters                       one line per stop-record entry
#   --show --key K                   the recorded cluster of K
#   --scope-check --key K --plan P   `in_scope`, or `needs_input: <reason>`
#   --record --head-oid O            record the cluster --check reports
#   --begin-triage --start-oid O
#   --escalate --reason R
#   --mark-triaged --commit C --path redesign
#   --commit-triage --paths-file P --expected-tree T   commit message on stdin
#   --resume-triage                  finish closing a committed fixer triage
#   --repair-triage                  repair a last-round triaged stop
#   --reopen
#   --resolve --as waived
#   --write-triage-report --round N  one JSON object on stdin
#
# Pass the convergence ledger as .gauntlet/<ledger-stem>.json. The stop record
# is <ledger-stem>/root-cause-stop.json. --prior, --check, --clusters, --show
# and --scope-check are read-only. Transition mutators act on the one open
# stop (pending_triage or escalated). Repair operates on a last-round triaged
# stop. Embed rendered JSON directly in prompts so its escapes stay intact.
# Exit 0 on success, 1 on a refused transition or a state/I/O error, 2 on
# invalid arguments. Exit 3 means interrupted triage or recovery must use
# --resume-triage. Exit 4 means the candidate or the checkout failed verification.
# shellcheck disable=SC2016  # jq programs use jq variables, not shell variables.

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/root-causes-common.sh disable=SC1091
. "$SCRIPT_DIR/root-causes-common.sh"

ESCALATION_REASONS="needs_input stop_round_uncommitted dirty_tree retired_key interrupted_triage missing_evidence redesign_ci_unverified"

prompt_json() {
	# Escape after serialization so decoding recovers the original field bytes.
	jq -ac "$@" | sed -e 's/</\\u003c/g' -e 's/>/\\u003e/g'
}

usage() {
	cat >&2 <<'USAGE'
usage: root-cause-stop.sh <mode> --ledger <path>
  --prior | --check | --clusters | --reopen
  --show --key K
  --scope-check --key K --plan <path>
  --record --head-oid <oid>
  --begin-triage --start-oid <oid>
  --escalate --reason <reason>
  --mark-triaged --commit <commit> --path redesign
  --commit-triage --paths-file <file> --expected-tree <oid>   (commit message on stdin)
  --resume-triage
  --repair-triage
  --resolve --as waived
  --write-triage-report --round N   (JSON object on stdin)
USAGE
}

fail() {
	printf 'root-cause-stop: %s\n' "$1" >&2
	exit 1
}

invalid_usage() {
	usage
	exit 2
}

require_ledger() {
	gauntlet_assert_no_symlink "$ledger_path" root-cause-stop || exit 1
	[[ -f "$ledger_path" && -r "$ledger_path" ]] || fail "expected a readable regular file at $ledger_path"
}

ledger_round_count() {
	require_ledger
	jq -ers 'if length == 1 and (.[0].rounds | type == "array")
		then .[0].rounds | length else error("no rounds array") end' "$ledger_path" ||
		fail "cannot read ledger at $ledger_path"
}

# The usable root-cause rows of the rounds the ledger lists, never of a round
# directory found by globbing.
counted_rows() {
	local count="$1" round rows
	for ((round = 1; round <= count; round++)); do
		rows="$(root_causes_read_round "$run_dir" "$round")" ||
			fail "cannot read the root causes of round $round"
		[[ -z "$rows" ]] || printf '%s\n' "$rows"
	done
}

read_record() {
	local count
	if [[ ! -e "$stop_file" && ! -L "$stop_file" ]]; then
		printf '{"v":1,"stops":[]}\n'
		return
	fi
	gauntlet_assert_no_symlink "$stop_file" root-cause-stop || exit 1
	[[ -f "$stop_file" && -r "$stop_file" ]] || fail "expected a readable regular file at $stop_file"
	count="$(ledger_round_count)" || exit 1
	jq -ces --argjson count "$count" '
		def round_number: type == "number" and (tostring | test("^[1-9][0-9]{0,14}$")) and . <= $count;
		def commit_oid: type == "string" and test("\\A(?:[0-9a-f]{40}|[0-9a-f]{64})\\z");
		select(length == 1) | .[0]
		| select(type == "object" and .v == 1 and (.stops | type == "array")
			and all(.stops[]; type == "object"
				and (.key | type == "string")
				and (.cluster | type == "object")
				and (.stop_round | round_number)
				and (if has("triage_commit_intent") then
					(.triage_start_oid | commit_oid)
					and (.triage_commit_intent | type == "object" and (.tree | commit_oid)
						and (.ref | type == "string" and startswith("refs/heads/")))
					and (if has("stop_branch") then .triage_commit_intent.ref == ("refs/heads/" + .stop_branch)
						else true end)
				else true end)
				and (if .status == "triaged" or .status == "waived" then
					(.triage_round | round_number) and .triage_round == .stop_round
				else true end)
				and (if .status == "triaged" then
					(.triage_commit | commit_oid) and (.triage_path == "fixer" or .triage_path == "redesign")
				else true end)
				and (.status | . == "pending_triage" or . == "escalated"
					or . == "triaged" or . == "waived")))
	' "$stop_file" || fail "invalid stop record at $stop_file"
}

# write_state <destination> <temp> <content>
write_state() {
	local target="$1" tmp="$2"
	[[ -d "${target%/*}" ]] || fail "no directory at ${target%/*}"
	gauntlet_guarded_atomic_write "$target" "$tmp" root-cause-stop replace "$3"$'\n' ||
		fail "cannot replace $target"
}

with_stop_lock() {
	gauntlet_with_stop_lock "$ledger_path" root-cause-stop "$@"
}

repo_git() {
	gauntlet_clean_git -C "$repo_root" "$@"
}

require_clean_tree() {
	local changes
	changes="$(repo_git status --porcelain --untracked-files=no --ignore-submodules=none)" ||
		fail "cannot read the tracked working tree state of $repo_root"
	[[ -z "$changes" ]] || fail "$1"
	# Only untracked runtime state is exempt, including in repos without an ignore rule.
	changes="$(repo_git status --porcelain --untracked-files=normal -- . ':(top,exclude).gauntlet' ':(top,exclude).deep-review')" ||
		fail "cannot read the working tree state of $repo_root"
	[[ -z "$changes" ]] || fail "$1"
}

require_stop_branch() {
	local current
	jq -e 'has("stop_branch") | not' <<<"$open" >/dev/null && return 0
	current="$(repo_git symbolic-ref --quiet HEAD)" || fail "HEAD is detached from the stop branch"
	jq -e --arg current "${current#refs/heads/}" '.stop_branch == $current' <<<"$open" >/dev/null ||
		fail "HEAD does not match stop_branch in $stop_file"
}

stop_round_oid() {
	local file="$run_dir/round-$1/oids.json"
	[[ -e "$file" || -L "$file" ]] || return 0
	gauntlet_assert_no_symlink "$file" root-cause-stop || exit 1
	[[ -f "$file" && -r "$file" ]] || fail "expected a readable regular file at $file"
	jq -r --arg field "$2" '.[$field] | strings' "$file" || fail "cannot read $file"
}

prior() {
	local count rows
	[[ -e "$ledger_path" || -L "$ledger_path" ]] || return 0
	count="$(ledger_round_count)" || exit 1
	rows="$(counted_rows "$count")" || exit 1
	printf '%s' "$rows" | prompt_json -s '
		reduce .[] as $row ([];
			if any(.[]; .root_cause_key == $row.root_cause_key) then .
			else . + [$row | {root_cause_key, label, mechanism}] end)
		| .[]
	'
}

# Prints null, or {cluster, retired, other_keys} for the lowest firing key.
firing_cluster() {
	local record="$1" rc=0 count rows
	require_ledger
	"$SCRIPT_DIR/convergence-ledger.sh" --last-decision --ledger "$ledger_path" >/dev/null || rc=$?
	case "$rc" in
	0) ;;
	5)
		printf 'null\n'
		return
		;;
	*) fail "the convergence reader refuses the ledger at $ledger_path" ;;
	esac
	count="$(ledger_round_count)" || exit 1
	rows="$(counted_rows "$count")" || exit 1
	printf '%s' "$rows" | jq -cs --argjson record "$record" '
		(reduce ($record.stops[] | select(.status == "triaged" or .status == "waived")) as $stop
			({}; .[$stop.key] = ([.[$stop.key] // 0, $stop.triage_round] | max))) as $retired
		| [group_by(.root_cause_key)[]
			| .[0].root_cause_key as $key
			| $retired[$key] as $after
			| map(select($after == null or .round > $after))
			| select((map(.round) | unique | length) >= (if $after == null then 2 else 1 end))
			| {
				retired: ($after != null),
				cluster: {
					key: $key,
					label: .[0].label,
					mechanism: .[0].mechanism,
					rounds: (map(.round) | unique),
					findings: (map({finding_key, file, round}) | unique_by([.round, .finding_key])),
					files: (map(.file) | unique)
				}
			}]
		| if length == 0 then null
		  else .[0] + {other_keys: [.[1:][].cluster.key]}
		  end
	'
}

check() {
	local record firing
	record="$(read_record)" || exit 1
	firing="$(firing_cluster "$record")" || exit 1
	if [[ "$firing" == null ]]; then
		printf 'none\n'
		return
	fi
	prompt_json '.cluster + {other_keys}' <<<"$firing"
}

clusters() {
	local record
	record="$(read_record)" || exit 1
	prompt_json '
		.stops[]
		| {key, label: .cluster.label, mechanism: .cluster.mechanism, rounds: .cluster.rounds, status}
	' <<<"$record"
}

show() {
	local record
	require_ledger
	record="$(read_record)" || exit 1
	prompt_json -e --arg key "$key" '
		[.stops[] | select(.key == $key)] | last // empty
		| .cluster
	' <<<"$record" || fail "no recorded stop for that key"
}

# The plan's scope paths, one per line. Fences and headings follow
# scripts/plan-scope-detect.sh.
plan_scope_tokens() {
	awk '
		{ sub(/\r$/, "") }
		{
			fence_line = $0
			sub(/^ {0,3}/, "", fence_line)
			if (!in_fence && fence_line ~ /^(```|~~~)/) {
				in_fence = 1
				fence_char = substr(fence_line, 1, 1)
				match(fence_line, /^(`+|~+)/)
				fence_length = RLENGTH
				next
			}
			if (in_fence) {
				if (substr(fence_line, 1, 1) == fence_char && match(fence_line, /^(`+|~+)/) &&
					RLENGTH >= fence_length && substr(fence_line, RLENGTH + 1) ~ /^[ \t]*$/) in_fence = 0
				next
			}
		}
		/^#{1,6}[ \t]/ {
			match($0, /^#+/)
			if (RLENGTH > 3) next
			heading = $0
			sub(/[ \t]+$/, "", heading)
			section = ""
			if (heading == "### Files to Modify" || heading == "### New Files to Create") section = "files"
			else if (heading ~ /^### Phase [0-9]+[a-z]?:/) section = "phase"
			next
		}
		section == "files" && /^[-*+][ \t]+`[^`]+`/ {
			split($0, part, "`")
			print part[2]
			next
		}
		section == "phase" && /^\*\*Impl files:\*\*/ {
			rest = $0
			sub(/^\*\*Impl files:\*\*/, "", rest)
			gsub(/`/, "", rest)
			count = split(rest, item, ",")
			for (i = 1; i <= count; i++) {
				gsub(/^[ \t]+|[ \t]+$/, "", item[i])
				if (item[i] != "") print item[i]
			}
		}
	' "$1"
}

scope_check() {
	local record files tokens plan="$plan_path"
	require_ledger
	record="$(read_record)" || exit 1
	files="$(jq -ce --arg key "$key" '
		[.stops[] | select(.key == $key and .status == "pending_triage")]
		| select(length == 1) | .[0].cluster.files | if type == "array" then . else [] end
	' <<<"$record")" || fail "that key has no pending_triage stop"
	[[ -z "$plan" || "$plan" == /* ]] || plan="$repo_root/$plan"
	if [[ -z "$plan" ]] || ! gauntlet_assert_no_symlink "$plan" root-cause-stop 2>/dev/null ||
		[[ ! -f "$plan" || ! -r "$plan" ]]; then
		echo "needs_input: the plan is missing, unreadable, symlinked or unresolvable"
		return
	fi
	if ! tokens="$(plan_scope_tokens "$plan")"; then
		echo "needs_input: the plan cannot be read"
		return
	fi
	printf '%s' "$tokens" | jq -rRs --argjson files "$files" '
		(split("\n") | map(select(. != ""))) as $tokens
		| if any($tokens[]; test("[*?\\[]")) then "needs_input: a plan scope path holds a glob character"
		  elif ($files | length) == 0 or any($files[];
				type != "string" or . == "" or startswith("/") or (split("/") | index([".."])) != null)
			then "needs_input: a cluster file is empty, absolute or holds a .. component"
		  elif any($files[]; . as $file | all($tokens[]; . as $token
				| (if ($token | endswith("/")) then ($file | startswith($token)) else $file == $token end) | not))
			then "needs_input: a cluster file is outside the plan scope paths"
		  else "in_scope" end
	'
}

record_stop() {
	local record firing count updated branch head
	require_ledger
	branch="$(repo_git symbolic-ref --quiet HEAD)" || fail "refusing --record on detached HEAD"
	branch="${branch#refs/heads/}"
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	[[ "$head_oid" == "$head" ]] || fail "entry check failed: --head-oid is not HEAD"
	record="$(read_record)" || exit 1
	jq -e 'all(.stops[]; .status == "triaged" or .status == "waived")' <<<"$record" >/dev/null ||
		fail "refusing --record while a stop is open"
	firing="$(firing_cluster "$record")" || exit 1
	[[ "$firing" != null ]] || fail "no stop to record"
	count="$(ledger_round_count)" || exit 1
	updated="$(jq -c --argjson firing "$firing" --arg head "$head_oid" --arg branch "$branch" --argjson round "$count" '
		.stops += [{
			key: $firing.cluster.key,
			cluster: $firing.cluster,
			status: (if $firing.retired then "escalated" else "pending_triage" end),
			stop_round: $round,
			stop_head_oid: $head,
			stop_branch: $branch
		} + (if $firing.retired then {escalation_reason: "retired_key"} else {} end)]
	' <<<"$record")" || fail "cannot build the stop record"
	write_state "$stop_file" "$stop_tmp" "$updated"
	jq -c '.stops[-1] | {key, status}' <<<"$updated"
}

# Loads the one open stop into $record, $open, $status, $round and $start_oid.
load_open_stop() {
	require_ledger
	record="$(read_record)" || exit 1
	open="$(jq -ce '[.stops[] | select(.status == "pending_triage" or .status == "escalated")]
		| select(length == 1) | .[0]' <<<"$record")" || fail "expected exactly one open stop"
	status="$(jq -r .status <<<"$open")"
	round="$(jq -r .stop_round <<<"$open")"
	[[ "$round" =~ ^[1-9][0-9]{0,14}$ ]] || fail "invalid stop_round in $stop_file"
	start_oid="$(jq -r '.triage_start_oid // ""' <<<"$open")"
}

require_status() {
	[[ "$status" == "$1" ]] || fail "refusing --$mode on a $status stop"
}

# update_open_stop <jq-filter> [jq args...]
update_open_stop() {
	local filter="$1" updated
	shift
	updated="$(jq -c "$@" "(.stops[] | select(.status == \"pending_triage\" or .status == \"escalated\")) |= ($filter)" <<<"$record")" ||
		fail "cannot update the stop record"
	write_state "$stop_file" "$stop_tmp" "$updated"
}

require_automatic_stop_head() {
	jq -e --arg head "$1" '.stop_head_oid == $head' <<<"$open" >/dev/null ||
		fail "entry check failed: HEAD does not match stop_head_oid"
}

begin_triage() {
	local head end_oid cluster_paths entry
	local -a paths=()
	load_open_stop
	require_status pending_triage
	require_stop_branch
	[[ -z "$start_oid" ]] || fail "refusing --begin-triage: triage_start_oid is already set"
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	[[ "$head_oid" == "$head" ]] || fail "entry check failed: --start-oid is not HEAD"
	require_clean_tree "entry check failed: the working tree is not clean"
	if ! jq -e '.reopened == true' <<<"$open" >/dev/null; then
		require_automatic_stop_head "$head"
		end_oid="$(stop_round_oid "$round" end_oid)" || exit 1
		[[ -n "$end_oid" ]] || fail "entry check failed: round $round has no end_oid"
	fi
	# Before dispatch, only the cluster paths are known. Commit checks the full
	# verified change set, including any paths the fixer adds to its scope.
	cluster_paths="$(jq -ce '.cluster.files // [] | select(type == "array")
		| map(select(type == "string" and length > 0 and (contains("\u0000") | not)
			and (startswith("/") | not) and (split("/") | index("..") == null)))' <<<"$open")" ||
		fail "cannot read the cluster paths"
	while IFS= read -r -d '' entry; do
		paths+=("$entry")
	done < <(jq -j '.[] | ., "\u0000"' <<<"$cluster_paths")
	if [[ "${#paths[@]}" -gt 0 ]]; then
		require_visible_triage_paths "${paths[@]}"
	fi
	update_open_stop '.triage_start_oid = $oid' --arg oid "$head_oid"
}

escalate() {
	load_open_stop
	require_status pending_triage
	require_stop_branch
	update_open_stop '.status = "escalated" | .escalation_reason = $reason' --arg reason "$reason"
}

resolve_commit() {
	[[ "$(repo_git cat-file -t "$1" 2>/dev/null)" == commit ]] || return 1
	repo_git rev-parse --verify --quiet "$1^{commit}"
}

prepare_triage_epoch() {
	local oid="$1" path="$2" seam="$run_dir/seam-tripwire.json"
	[[ "$(ledger_round_count)" == "$round" ]] || fail "the stop is no longer at the last ledger round"
	if [[ "$path" == fixer ]]; then
		gauntlet_state_path_writable "$seam" seam-tripwire file || fail "unsafe seam path $seam for commit $oid"
		if [[ ! -f "$seam" ]] ||
			! jq -es --argjson round "$round" '. == [{round: $round, seams: []}]' "$seam" >/dev/null 2>&1; then
			gauntlet_guarded_atomic_generate "$seam" "$run_dir/.seam-tripwire.tmp" \
				seam-tripwire replace jq -n --argjson round "$round" '{round: $round, seams: []}' ||
				fail "cannot reset seam-tripwire.json for commit $oid"
		fi
	fi
	"$SCRIPT_DIR/convergence-ledger.sh" --mark-epoch --ledger "$ledger_path" ||
		fail "cannot mark the epoch for commit $oid"
}

close_triage() {
	local oid="$1" path="$2" stop_ref="${3:-}"
	prepare_triage_epoch "$oid" "$path"
	if [[ "$path" == fixer ]]; then
		triage_head_matches "$stop_ref" "$oid" || exit 4
	fi
	update_open_stop '.status = "triaged" | .triage_commit = $commit | .triage_path = $path
		| .triage_round = .stop_round | del(.triage_commit_intent)' --arg commit "$oid" --arg path "$path"
}

mark_triaged() {
	local oid end_oid round_start head
	load_open_stop
	require_status pending_triage
	require_stop_branch
	oid="$(resolve_commit "$commit")" || fail "--commit does not name a commit object"
	if jq -e '.reopened == true' <<<"$open" >/dev/null; then
		fail "refusing --path redesign: stop was reopened"
	fi
	[[ -z "$start_oid" ]] || fail "refusing --path redesign: triage was begun"
	end_oid="$(stop_round_oid "$round" end_oid)" || exit 1
	round_start="$(stop_round_oid "$round" start_oid)" || exit 1
	[[ -n "$end_oid" && "$oid" == "$end_oid" ]] || fail "--commit is not the end_oid of round $round"
	[[ "$oid" != "$round_start" ]] || fail "--commit equals the start_oid of round $round"
	repo_git merge-base --is-ancestor "$oid" HEAD || fail "--commit is not reachable from HEAD"
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	require_automatic_stop_head "$head"
	close_triage "$oid" redesign
}

repair_triage() {
	local oid path
	record="$(read_record)" || exit 1
	round="$(ledger_round_count)" || exit 1
	open="$(jq -ce --argjson round "$round" '
		select(all(.stops[]; .status == "triaged" or .status == "waived"))
		| [.stops[] | select(.status == "triaged" and .triage_round == $round)]
		| last // empty
	' <<<"$record")" || fail "expected a last-round triaged stop and no open stop"
	require_stop_branch
	oid="$(jq -r .triage_commit <<<"$open")"
	path="$(jq -r .triage_path <<<"$open")"
	if [[ "$(repo_git --no-replace-objects cat-file -t "$oid")" != commit ]] ||
		! repo_git --no-replace-objects merge-base --is-ancestor "$oid" HEAD; then
		fail "triage_commit $oid is not reachable from HEAD"
	fi
	prepare_triage_epoch "$oid" "$path"
}

require_approved_worktree_paths() {
	local kind="$1" changed approved
	shift
	while IFS= read -r -d '' changed; do
		if [[ "$kind" == untracked && ("$changed" == .gauntlet/* || "$changed" == .deep-review/*) ]]; then
			continue
		fi
		for approved in "$@"; do
			[[ "$changed" != "$approved" ]] || continue 2
		done
		printf 'root-cause-stop: unapproved %s change: %q\n' "$kind" "$changed" >&2
		return 1
	done
}

require_visible_triage_paths() {
	if ! repo_git --literal-pathspecs ls-files -v -z -- "$@" | (
		while IFS= read -r -d '' entry; do
			case "$entry" in
			[[:lower:]]' '* | 'S '*)
				printf 'root-cause-stop: flagged index entry on triage path: %q\n' "${entry:2}" >&2
				exit 1
				;;
			esac
		done
	) then
		fail "cannot verify index entries on the triage paths"
	fi
	if ! repo_git --literal-pathspecs ls-files --others --ignored --exclude-standard -z -- "$@" | (
		if IFS= read -r -d '' entry; then
			printf 'root-cause-stop: ignored untracked triage path: %q\n' "$entry" >&2
			exit 1
		fi
	); then
		fail "cannot verify ignored files on the triage paths"
	fi
}

report_triage_drift() {
	local changed dirty=0
	while IFS= read -r -d '' changed; do
		printf 'root-cause-stop: path differs from the triage commit: %q\n' "$changed" >&2
		dirty=1
	done
	return "$dirty"
}

verify_triage_worktree() {
	local oid="$1" deleted
	if ! {
		repo_git diff --cached --name-only --no-renames --ignore-submodules=none -z "$oid" -- &&
			repo_git diff --name-only --no-renames --ignore-submodules=none -z -- &&
			repo_git diff-tree --no-commit-id --no-renames --diff-filter=D --name-only -r -z "$start_oid" "$oid" |
			while IFS= read -r -d '' deleted; do
				# A hook can recreate an approved deletion as an untracked file.
				repo_git --literal-pathspecs ls-files --others -z -- "$deleted" || exit 1
			done
	} | report_triage_drift; then
		printf 'root-cause-stop: cannot verify the working tree at %s; stop remains pending\n' "$oid" >&2
		exit 4
	fi
}

require_triage_start_head() {
	local head
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	if [[ "$head" != "$start_oid" ]]; then
		printf 'root-cause-stop: interrupted_triage: HEAD moved from %s to %s\n' "$start_oid" "$head" >&2
		exit 3
	fi
}

match_triage_paths() {
	local changed approved count=0
	while IFS= read -r -d '' changed; do
		for approved in "$@"; do
			[[ "$changed" != "$approved" ]] || break
		done
		[[ "$changed" == "$approved" ]] || return 1
		count=$((count + 1))
	done
	[[ "$count" -eq "$#" ]]
}

triage_head_matches() {
	local ref="$1" oid="$2"
	if [[ "$(repo_git symbolic-ref --quiet HEAD)" != "$ref" ||
	"$(repo_git rev-parse --verify HEAD)" != "$oid" ]]; then
		printf 'root-cause-stop: expected symbolic HEAD %s at %s; stop remains pending\n' "$ref" "$oid" >&2
		return 1
	fi
}

finish_fixer_triage() {
	local expected_tree="$1" stop_ref="$2" commit="$3" stop_tip entry commit_data committed_tree="" parents=""
	stop_tip="$(repo_git rev-parse --verify --end-of-options "$stop_ref")" || stop_tip='<unavailable>'
	if commit_data="$(repo_git --no-replace-objects cat-file commit "$commit" | sed -n '1,/^$/p')"; then
		while IFS= read -r entry && [[ -n "$entry" ]]; do
			case "$entry" in
			'tree '*) committed_tree="${entry#tree }" ;;
			'parent '*) parents+="${parents:+ }${entry#parent }" ;;
			esac
		done <<<"$commit_data"
	fi
	if [[ "$expected_tree" != "$committed_tree" || "$parents" != "$start_oid" || "$stop_tip" != "$commit" ]]; then
		printf 'root-cause-stop: cannot verify commit %s; stop remains pending. Inspect HEAD and the index\n' "$commit" >&2
		printf 'expected tree: %s\nactual tree: %s\nexpected parent: %s\nactual parents: %s\n' \
			"$expected_tree" "${committed_tree:-<unavailable>}" "$start_oid" "${parents:-<none>}" >&2
		printf 'expected %s: %s\nactual %s: %s\n' "$stop_ref" "$commit" "$stop_ref" "$stop_tip" >&2
		exit 4
	fi
	triage_head_matches "$stop_ref" "$commit" || exit 4
	verify_triage_worktree "$commit"
	close_triage "$commit" fixer "$stop_ref"
	printf '%s\n' "$commit"
}

resume_triage() {
	local head recorded_tree stop_ref
	load_open_stop
	require_status pending_triage
	require_stop_branch
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	if [[ "$head" == "$start_oid" ]] || ! jq -e 'has("triage_commit_intent")' <<<"$open" >/dev/null; then
		printf 'root-cause-stop: interrupted_triage: no candidate from a recorded commit attempt\n' >&2
		exit 3
	fi
	recorded_tree="$(jq -r .triage_commit_intent.tree <<<"$open")"
	stop_ref="$(jq -r .triage_commit_intent.ref <<<"$open")"
	finish_fixer_triage "$recorded_tree" "$stop_ref" "$head"
}

commit_triage() {
	local entry="" tree stop_ref head stop_branch
	local -a paths=()
	load_open_stop
	require_status pending_triage
	require_stop_branch
	[[ -n "$start_oid" ]] || fail "refusing --commit-triage: triage was not begun"
	head="$(repo_git rev-parse --verify HEAD)" || fail "cannot read HEAD of $repo_root"
	if [[ "$head" != "$start_oid" ]] && jq -e 'has("triage_commit_intent")' <<<"$open" >/dev/null; then
		printf 'root-cause-stop: HEAD moved after a recorded commit attempt. Use --resume-triage to verify and close the stop.\n' >&2
		exit 3
	fi
	gauntlet_assert_no_symlink "$paths_file" root-cause-stop || exit 1
	[[ -f "$paths_file" && -r "$paths_file" ]] || fail "expected a readable paths file"
	while IFS= read -r -d '' entry; do
		if [[ -z "$entry" || "$entry" == /* || "/$entry/" == */../* ]]; then
			invalid_usage
		fi
		paths+=("$entry")
	done <"$paths_file"
	[[ -z "$entry" && "${#paths[@]}" -gt 0 ]] || invalid_usage

	require_triage_start_head
	for entry in "$stop_file" "$stop_tmp"; do
		gauntlet_state_path_writable "$entry" root-cause-stop file || fail "unsafe stop record path $entry"
	done
	[[ ! -e "$stop_tmp" ]] || fail "cannot create $stop_tmp exclusively"
	[[ "$(repo_git cat-file -t "$expected_tree" 2>/dev/null)" == tree ]] ||
		fail "--expected-tree does not name a tree object"
	repo_git diff --cached --quiet --ignore-submodules=none "$start_oid" -- ||
		fail "expected an unchanged index before staging"
	require_visible_triage_paths "${paths[@]}"
	require_triage_report
	if ! repo_git diff --name-only --no-renames --ignore-submodules=none -z "$start_oid" -- |
		require_approved_worktree_paths tracked "${paths[@]}" ||
		! repo_git ls-files --others --exclude-standard -z -- |
		require_approved_worktree_paths untracked "${paths[@]}"; then
		fail "the working tree must contain only approved triage paths"
	fi
	repo_git --literal-pathspecs add -- "${paths[@]}" || fail "cannot stage verified triage paths"
	tree="$(repo_git write-tree)" || fail "cannot read the staged triage tree"
	if ! repo_git diff-tree --no-commit-id --no-renames --name-only -r -z "$start_oid" "$tree" |
		match_triage_paths "${paths[@]}"; then
		fail "staged tree paths do not match --paths-file. Inspect the index before retrying"
	fi
	[[ "$tree" == "$expected_tree" ]] ||
		fail "staged tree $tree differs from approved tree $expected_tree. Inspect the index before retrying"
	stop_branch="$(jq -r '.stop_branch // ""' <<<"$open")"
	if [[ -n "$stop_branch" ]]; then
		stop_ref="refs/heads/$stop_branch"
		[[ "$(repo_git symbolic-ref --quiet HEAD)" == "$stop_ref" ]] ||
			fail "HEAD does not match stop_branch in $stop_file"
	else
		stop_ref="$(repo_git symbolic-ref --quiet HEAD)" || fail "HEAD is detached from the stop branch"
	fi
	require_triage_start_head
	# Persist the approval before Git can move the ref, including on a crash
	# before the helper gets to inspect the new commit.
	update_open_stop '.triage_commit_intent = {tree: $tree, ref: $ref}' --arg tree "$tree" --arg ref "$stop_ref"
	load_open_stop
	[[ "$(repo_git symbolic-ref --quiet HEAD)" == "$stop_ref" ]] ||
		fail "HEAD does not match stop_branch in $stop_file"
	require_triage_start_head
	if ! repo_git commit --cleanup=verbatim -F - >&2; then
		head="$(repo_git rev-parse --verify HEAD)" || head='<unavailable>'
		fail "cannot commit verified triage paths (HEAD: $head). Inspect HEAD and the index before retrying"
	fi
	head="$(repo_git rev-parse --verify HEAD)" || head='<unavailable>'
	finish_fixer_triage "$expected_tree" "$stop_ref" "$head"
}

reopen() {
	load_open_stop
	require_status escalated
	require_stop_branch
	require_clean_tree "refusing --reopen on a dirty tree: commit or discard the changes first"
	update_open_stop '.status = "pending_triage" | .reopened = true | del(.triage_start_oid, .triage_commit_intent)'
}

resolve() {
	load_open_stop
	require_status escalated
	require_stop_branch
	update_open_stop '.status = "waived" | .triage_round = .stop_round | del(.triage_commit_intent)'
}

triage_report_key_prefix() {
	jq -er '.key | select(test("\\A[0-9a-f]{64}\\z")) | .[0:12]' <<<"$open" ||
		fail "invalid stop key in $stop_file"
}

require_triage_report() {
	local key_prefix report
	key_prefix="$(triage_report_key_prefix)" || exit 1
	report="$run_dir/round-$round/triage-report-$key_prefix.json"
	gauntlet_state_path_writable "$report" root-cause-stop file || fail "unsafe triage report at $report"
	[[ -f "$report" && -r "$report" ]] || fail "expected a readable regular triage report at $report"
	iconv -f UTF-8 -t UTF-8 <"$report" |
		jq -eRs -L "$SCRIPT_DIR" 'include "strict-report"; strict_report' >/dev/null ||
		fail "invalid triage report at $report"
}

write_triage_report() {
	local report stop_key dir requested_round="$round"
	load_open_stop
	require_status pending_triage
	require_stop_branch
	[[ -n "$start_oid" ]] || fail "refusing --write-triage-report: triage was not begun"
	[[ "$requested_round" == "$round" ]] || fail "--round does not match the open stop's round $round"
	stop_key="$(triage_report_key_prefix)" || exit 1
	report="$(iconv -f UTF-8 -t UTF-8 |
		jq -ceRs -L "$SCRIPT_DIR" 'include "strict-report"; strict_report')" ||
		fail "expected one JSON object on stdin with an array-valued design_deltas field if present"
	dir="$run_dir/round-$round"
	write_state "$dir/triage-report-$stop_key.json" "$dir/.triage-report-$stop_key.tmp" "$report"
}

mode=""
ledger_path=""
key=""
plan_path=""
head_oid=""
reason=""
commit=""
triage_path=""
paths_file=""
expected_tree=""
resolve_as=""
round=""
seen=" "
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
	usage
	exit 0
fi
while (($# > 0)); do
	case "$1" in
	--prior | --check | --clusters | --show | --scope-check | --record | --begin-triage | \
		--escalate | --mark-triaged | --commit-triage | --resume-triage | --repair-triage | \
		--reopen | --resolve | --write-triage-report)
		[[ -z "$mode" ]] || invalid_usage
		mode="${1#--}"
		;;
	--ledger | --key | --plan | --head-oid | --start-oid | --reason | --commit | --path | --paths-file | --expected-tree | --as | --round)
		[[ $# -ge 2 && "$seen" != *" $1 "* ]] || invalid_usage
		# An empty --plan is an unresolved plan, which is a verdict.
		[[ -n "$2" || "$1" == --plan ]] || invalid_usage
		seen+="$1 "
		case "$1" in
		--ledger) ledger_path="$2" ;;
		--key) key="$2" ;;
		--plan) plan_path="$2" ;;
		--head-oid | --start-oid) head_oid="$2" ;;
		--reason) reason="$2" ;;
		--commit) commit="$2" ;;
		--path) triage_path="$2" ;;
		--paths-file) paths_file="$2" ;;
		--expected-tree) expected_tree="$2" ;;
		--as) resolve_as="$2" ;;
		--round) round="$2" ;;
		esac
		shift
		;;
	*) invalid_usage ;;
	esac
	shift
done

case "$mode" in
prior | check | clusters | reopen | resume-triage | repair-triage) wanted="" ;;
show) wanted="--key" ;;
scope-check) wanted="--key --plan" ;;
record) wanted="--head-oid" ;;
begin-triage) wanted="--start-oid" ;;
escalate) wanted="--reason" ;;
mark-triaged) wanted="--commit --path" ;;
commit-triage) wanted="--paths-file --expected-tree" ;;
resolve) wanted="--as" ;;
write-triage-report) wanted="--round" ;;
*) invalid_usage ;;
esac
read -ra wanted_flags <<<"--ledger $wanted"
read -ra seen_flags <<<"$seen"
[[ "${#seen_flags[@]}" -eq "${#wanted_flags[@]}" ]] || invalid_usage
for flag in "${wanted_flags[@]}"; do
	[[ "$seen" == *" $flag "* ]] || invalid_usage
done
case "$mode" in
record | begin-triage) [[ "$head_oid" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || invalid_usage ;;
escalate) [[ "$reason" != *" "* && " $ESCALATION_REASONS " == *" $reason "* ]] || invalid_usage ;;
mark-triaged) [[ "$triage_path" == redesign ]] || invalid_usage ;;
commit-triage) [[ "$expected_tree" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || invalid_usage ;;
resolve) [[ "$resolve_as" == waived ]] || invalid_usage ;;
write-triage-report) [[ "$round" =~ ^[1-9][0-9]{0,14}$ ]] || invalid_usage ;;
esac

ledger_name="${ledger_path##*/}"
ledger_parent="${ledger_path%/*}"
[[ -n "${ledger_name%.json}" && "$ledger_name" == *.json && "${ledger_parent##*/}" == .gauntlet ]] ||
	invalid_usage
if gauntlet_is_stop_lock_ledger "$ledger_path"; then
	printf 'root-cause-stop: reserved stop-lock ledger name: %s\n' "$ledger_path" >&2
	exit 2
fi
[[ "$ledger_path" == /* ]] || ledger_path="$PWD/$ledger_path"
run_dir="${ledger_path%.json}"
repo_root="${ledger_path%/.gauntlet/*}"
stop_file="$run_dir/root-cause-stop.json"
stop_tmp="$run_dir/.root-cause-stop.tmp"

case "$mode" in
record) with_stop_lock record_stop ;;
scope-check) scope_check ;;
begin-triage) with_stop_lock begin_triage ;;
mark-triaged) with_stop_lock mark_triaged ;;
commit-triage) with_stop_lock commit_triage ;;
resume-triage) with_stop_lock resume_triage ;;
repair-triage) with_stop_lock repair_triage ;;
write-triage-report) with_stop_lock write_triage_report ;;
escalate | reopen | resolve) with_stop_lock "$mode" ;;
*) "$mode" ;;
esac
