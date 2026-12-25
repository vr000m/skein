#!/usr/bin/env bash
# convergence-ledger.sh - deterministic convergence decision and persistence
# for the review-gauntlet conductor loop.
#
# Usage:
#   convergence-ledger.sh --init --ledger <path> --target <target> [--force] \
#       [--review-base <oid> --review-head <oid> --review-branch <name>]
#   convergence-ledger.sh --bind-review-scope --ledger <path> --target <target> \
#       --review-base <oid> --review-head <oid> --review-branch <name>
#   convergence-ledger.sh --run-dir --ledger <path>
#   convergence-ledger.sh --prepare-round <N> --ledger <path>
#   convergence-ledger.sh --last-decision --ledger <path> [--target <target>] \
#       [--cap 10] [--k 2]
#   convergence-ledger.sh --ledger <path> [--target <target>] --count <N> \
#       --structural <N> --local <N> --pass-type <full|confirm> \
#       --quarantine <N> [--unresolved <N>] [--cap 10] [--k 2] \
#       [--present-keys <file>] [--claimed-keys <file>]
#
# Exit codes:
#   0 - success / non-terminal decision
#   2 - usage error or malformed ledger
#   3 - target mismatch
#   4 - --last-decision ledger not found
#   5 - --last-decision reached a terminal decision
#   6 - --init refused to overwrite an existing ledger
#
# --run-dir derives the per-run round directory from the ledger path: the
# ledger file's path with the trailing `.json` removed (`<ledger-stem>/`, e.g.
# `.gauntlet/ledger-claude-<slug>-<digest12>/`). It runs
# `gauntlet_assert_no_symlink` on that directory AND on the sibling report path
# `<ledger-stem>.report.html` (a refusal exits 1 with the guard's diagnostic;
# the orchestrator then skips the report with a warning), runs `mkdir -p`, and
# prints the directory on stdout. It never deletes anything. The ledger path
# has one owner (`gc_ledger_path`); this mode only derives from it, so the
# stem is exactly the basename of the ledger without `.json`. A ledger path not
# ending in `.json`, or ending in `.findings.json` in any letter case (every
# mode, see `gc_is_findings_name`), is a usage error (exit 2).
#
# A fresh ledger has zero rounds, so any pre-existing `<ledger-stem>/` is a
# prior run's stale round dir and would collide with the new run's `round-1/`.
# Both `--init` and `--init --force` therefore remove it, including the
# writer-owned `open-guardrail8.jsonl`, `seam-tripwire.json`,
# `.seam-tripwire.tmp`, `root-cause-stop.json` and `.root-cause-stop.tmp` files, and remove the stale siblings
# `<ledger-stem>.report.html` and `<ledger-stem>.findings.json`, after the ledger-path guards pass and right
# before they write the fresh ledger — but only when the ledger's parent dir is
# named `.gauntlet`. Recognized owned entries are removed individually; unknown
# files and directories are preserved with a warning. A symlink or wrong-type
# owned entry refuses initialization. A sibling is removed only when it is an
# untracked regular non-symlink file. `--init`
# refused (exit 6, or a guard refusal) touches nothing.
# Target/run-keyed `design-deltas-*.scope.json` files sit beside the ledger,
# are small immutable sink evidence, and are intentionally retained.
#
# The append mode records exactly one round into the persistent JSON ledger at
# <path>, increments loop_counter by 1, then prints exactly one decision token:
#
# SINGLE-WRITER BY CONTRACT. The append path is an unlocked
# read-modify-write (read the ledger, build a new one into an IN-DIRECTORY
# mktemp — a sibling of the ledger, so the `mv` is a same-filesystem
# rename(2) — then `mv` over the original). That is safe because there is exactly one conductor
# per gauntlet run and exactly one `--append` per round — no documented
# flow has a second concurrent writer. Concurrent `--append` against one
# ledger is UNSUPPORTED and will lose a round: the later `mv` wins whole.
# Adding a portable lock would mean a hand-rolled lock-file lifecycle
# (`flock` is not available on macOS) for a hazard no current flow can
# reach, so this is documented rather than defended. Revisit only if a
# parallel-gauntlet mode is ever designed.
#
# --mark-epoch sets the top-level `epoch_floor` to the next round's index, so
# the non-convergence epoch starts no earlier than that round. It records no
# round, and a rerun at the same round count leaves the ledger unchanged.
#
#   continue | restart | confirm | success | success_with_quarantine
#       | regression | cap | non-converge
#
# --last-decision is read-only. It recomputes the token implied by the current
# on-disk ledger and exits 5 for terminal tokens so the conductor can refuse
# resume deterministically.
# New ledgers carry schema_version 2. Unstamped ledgers read as version 1
# and keep their on-disk shape when appended to. Future versions warn once.
#
# --present-keys <file> and --claimed-keys <file> (both optional) feed the
# regression-loop stop condition with DEFERRED (next-full-pass) promotion
# semantics:
#
#   --present-keys <file>  newline-separated regression keys (from the
#                           bundled scripts/finding-key.sh) observed in THIS
#                           round's reconciled findings. The path, if given,
#                           MUST be an existing readable regular file — an
#                           empty file is legitimate evidence (a genuinely
#                           clean pass), but a missing/unreadable one is a
#                           wiring bug and is a hard error (exit 2), never a
#                           silent empty-list fallback. Persisted verbatim
#                           onto this round (`rounds[-1].present_keys`) so a
#                           later --last-decision peek can recompute the same
#                           regression check without re-deriving it.
#   --claimed-keys <file>  newline-separated regression keys the fixer
#                           subagent claims to have fixed THIS round (schema
#                           `{claimed:[finding...]}` on the SKILL.md side; the
#                           caller derives the keys via finding-key.sh and
#                           writes them to the file). Requires --present-keys
#                           to also be supplied (a claim is only meaningful
#                           against an observed round) — omitting
#                           --present-keys while passing --claimed-keys is a
#                           usage error (exit 2). A missing/unreadable
#                           --claimed-keys file, by contrast, degrades to an
#                           empty claim list with a warning: a claimless
#                           fixer round is normal.
#
# Promotion is DEFERRED, not same-round: a claimed key never proves itself
# fixed against the very round that produced the claim (in the real
# conductor ordering, --present-keys IS that round's reconciled findings, so
# a claimed key is by construction still present that round — same-round
# promotion is unreachable in practice). Instead:
#
#   - every claimed key (this round's --claimed-keys, minus anything already
#     in `fixed_keys`) is added to a cumulative `pending_claims` set;
#   - a pending claim is only EVALUATED on a later round that is a COMPLETE
#     FULL PASS WITH EVIDENCE (`pass_type == full AND unresolved == 0 AND
#     --present-keys was supplied on that invocation`): any pending claim
#     absent from that round's `present_keys` is promoted into the
#     cumulative `fixed_keys` set; every pending claim (promoted or not) is
#     then cleared — a still-present claim is DROPPED, never promoted, and
#     never retried automatically; the fixer must claim it again on some
#     later round that actually shows it gone;
#   - a `pass_type: confirm` round, or a full round with `unresolved > 0`, or
#     a full round that itself omits --present-keys, neither evaluates nor
#     drops pending claims — it can only add to them (via its own
#     --claimed-keys, if any);
#   - evaluation of THIS round's pending claims always happens BEFORE this
#     round's own --claimed-keys are recorded into `pending_claims`, so a
#     claim can never be evaluated by the very round that made it.
#
# `fixed_keys` and `pending_claims` are both cumulative, top-level sets that
# survive a structural restart (nothing in this script ever removes from
# either short of `--init --force` starting a brand new ledger, or step 2's
# ordinary pending-claim clear above).
#
# `regression` fires whenever THIS round's `--present-keys` intersects the
# ledger's cumulative `fixed_keys` — on BOTH pass types (a previously-fixed
# bug reappearing during a confirm pass is exactly as much a regression as
# one reappearing on a full pass) — and is terminal, slotted in the decision
# priority chain immediately after `success`/`success_with_quarantine` and
# before `cap`. A ledger with neither flag ever supplied has `fixed_keys: []`
# and no round ever carries `present_keys`, so `regression` can never fire and
# every other decision is computed exactly as before these flags existed —
# the regression key machinery is additive, not a modification of the
# existing decision table.
#
# Dependencies: bash + jq + shasum|sha1sum (via gauntlet-common.sh).

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/gauntlet-common.sh disable=SC1091
. "$SCRIPT_DIR/gauntlet-common.sh"
# shellcheck source=plugins/skein/skills/review-gauntlet/lib/state-path-guard.sh disable=SC1091
. "$SCRIPT_DIR/state-path-guard.sh"

# The conductor is the source of these run-directory filenames, including its
# exact atomic-write temp name. Keep every writer-owned file in one list so
# cleanup validation and guarding cannot drift onto different hardcoded sets.
RUN_DIR_OWNED_FILES=("open-guardrail8.jsonl" "seam-tripwire.json" ".seam-tripwire.tmp" "root-cause-stop.json" ".root-cause-stop.tmp")
# open-guardrail8.jsonl as it stood when round N began, kept in round-N/.
# findings-ledger.sh reads the same name.
GUARDRAIL8_BASE="open-guardrail8.base.jsonl"
GUARDRAIL8_TMP_PREFIX=".open-guardrail8.tmp"
LEDGER_SCHEMA_VERSION=2

usage() {
	cat >&2 <<'EOF'
usage: convergence-ledger.sh --init --ledger <path> --target <target> [--force] \
              [--review-base <oid> --review-head <oid> --review-branch <name>]
       convergence-ledger.sh --bind-review-scope --ledger <path> --target <target> \
              --review-base <oid> --review-head <oid> --review-branch <name>
       convergence-ledger.sh --run-dir --ledger <path>
       convergence-ledger.sh --prepare-round <N> --ledger <path>
       convergence-ledger.sh --mark-epoch --ledger <path>
       convergence-ledger.sh --last-decision --ledger <path> [--target <target>] [--cap 10] [--k 2]
       convergence-ledger.sh --ledger <path> [--target <target>] --count <N> --structural <N> \
              --local <N> --pass-type <full|confirm> --quarantine <N> \
              [--unresolved <N>] [--cap 10] [--k 2] \
              [--present-keys <file>] [--claimed-keys <file>]
EOF
}

LEDGER_PATH=""
TARGET=""
COUNT=""
STRUCTURAL=""
LOCAL=""
PASS_TYPE=""
QUARANTINE=""
UNRESOLVED=0
CAP=10
K=2
MODE="append"
FORCE=0
ROUND_ARG_SEEN=0
PRESENT_KEYS_FILE=""
CLAIMED_KEYS_FILE=""
PREPARE_ROUND=""
REVIEW_BASE=""
REVIEW_HEAD=""
REVIEW_BRANCH=""
REVIEW_SCOPE_ARG_COUNT=0
REVIEW_BASE_SEEN=0
REVIEW_HEAD_SEEN=0
REVIEW_BRANCH_SEEN=0

# Shell argv cannot contain NUL. Reject every other C0 control byte and DEL
# over the complete value; unlike a line-oriented grep, this sees embedded LF.
control_free_arg() {
	local count
	count="$(printf '%s' "$1" | LC_ALL=C tr -d '\040-\176\200-\377' | wc -c)"
	count="${count//[[:space:]]/}"
	[[ "$count" == 0 ]]
}

while [[ $# -gt 0 ]]; do
	case "$1" in
	--init)
		if [[ "$MODE" != "append" && "$MODE" != "init" ]]; then
			echo "convergence-ledger: --init cannot be combined with --last-decision or --run-dir" >&2
			usage
			exit 2
		fi
		MODE="init"
		;;
	--last-decision)
		if [[ "$MODE" != "append" && "$MODE" != "last-decision" ]]; then
			echo "convergence-ledger: --last-decision cannot be combined with --init or --run-dir" >&2
			usage
			exit 2
		fi
		MODE="last-decision"
		;;
	--bind-review-scope)
		if [[ "$MODE" != "append" && "$MODE" != "bind-review-scope" ]]; then
			echo "convergence-ledger: --bind-review-scope cannot be combined with another mode" >&2
			usage
			exit 2
		fi
		MODE="bind-review-scope"
		;;
	--run-dir)
		if [[ "$MODE" != "append" && "$MODE" != "run-dir" ]]; then
			echo "convergence-ledger: --run-dir cannot be combined with --init or --last-decision" >&2
			usage
			exit 2
		fi
		MODE="run-dir"
		;;
	--mark-epoch)
		if [[ "$MODE" != "append" && "$MODE" != "mark-epoch" ]]; then
			echo "convergence-ledger: --mark-epoch cannot be combined with another mode" >&2
			exit 2
		fi
		MODE="mark-epoch"
		;;
	--prepare-round)
		if [[ "$MODE" != "append" && "$MODE" != "prepare-round" ]]; then
			echo "convergence-ledger: --prepare-round cannot be combined with another mode" >&2
			exit 2
		fi
		MODE="prepare-round"
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		PREPARE_ROUND="$1"
		;;
	--force)
		FORCE=1
		;;
	--ledger)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		LEDGER_PATH="$1"
		;;
	--target)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		TARGET="$1"
		;;
	--review-base | --review-head | --review-branch)
		flag="$1"
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		case "$flag" in
		--review-base)
			REVIEW_BASE="$1"
			REVIEW_BASE_SEEN=1
			;;
		--review-head)
			REVIEW_HEAD="$1"
			REVIEW_HEAD_SEEN=1
			;;
		--review-branch)
			REVIEW_BRANCH="$1"
			REVIEW_BRANCH_SEEN=1
			;;
		esac
		;;
	--count)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		COUNT="$1"
		ROUND_ARG_SEEN=1
		;;
	--structural)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		STRUCTURAL="$1"
		ROUND_ARG_SEEN=1
		;;
	--local)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		LOCAL="$1"
		ROUND_ARG_SEEN=1
		;;
	--pass-type)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		PASS_TYPE="$1"
		ROUND_ARG_SEEN=1
		;;
	--quarantine)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		QUARANTINE="$1"
		ROUND_ARG_SEEN=1
		;;
	--unresolved)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		UNRESOLVED="$1"
		ROUND_ARG_SEEN=1
		;;
	--present-keys)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		PRESENT_KEYS_FILE="$1"
		ROUND_ARG_SEEN=1
		;;
	--claimed-keys)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		CLAIMED_KEYS_FILE="$1"
		ROUND_ARG_SEEN=1
		;;
	--cap)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		CAP="$1"
		;;
	--k)
		shift
		[[ $# -gt 0 ]] || {
			usage
			exit 2
		}
		K="$1"
		;;
	--help | -h)
		usage
		exit 0
		;;
	*)
		echo "convergence-ledger: unknown argument: $1" >&2
		usage
		exit 2
		;;
	esac
	shift
done

is_nonneg_int() {
	gc_is_ledger_uint "$1"
}

# read_claimed_keys_file <path> — echo a JSON array of newline-separated keys
# read from <path>. An empty/unset <path>, a missing file, or any unreadable/
# non-utf8 content all degrade to an empty array rather than a crash: this is
# the "malformed/missing --claimed-keys file -> defined behaviour, never a
# crash" contract (F2 keeps this tolerant path for --claimed-keys only — see
# validate_append_args for the --present-keys hard-error path). `jq -R -s` on
# raw text can only fail to produce the structure we want (never fails to
# parse — it treats its input as raw text), so the fallback branch below
# only guards the pathological case of `jq` itself being unable to run
# against the file (e.g. a directory path). Blank/whitespace-only lines are
# trimmed (`test("\\S")`), not merely non-empty-checked, so a stray line of
# spaces can never become a key.
read_claimed_keys_file() {
	local path="$1"
	if [[ -z "$path" ]]; then
		printf '[]'
		return 0
	fi
	if [[ ! -f "$path" ]]; then
		echo "convergence-ledger: --claimed-keys file not found: $path (treating as empty)" >&2
		printf '[]'
		return 0
	fi
	jq -R -s 'split("\n") | map(select(test("\\S")))' "$path" 2>/dev/null || printf '[]'
}

# read_present_keys_file <path> — echo a JSON array of newline-separated keys
# read from <path>. Unlike read_claimed_keys_file, this has NO tolerant
# fallback: by the time this is called, validate_append_args has already
# guaranteed <path> is either empty/unset or an existing readable regular
# file (F2) — a missing/unreadable --present-keys file is a hard error
# (exit 2) raised before this function is ever reached, never a silent
# empty-list degrade. Blank/whitespace-only lines are trimmed, same as
# read_claimed_keys_file.
read_present_keys_file() {
	local path="$1"
	if [[ -z "$path" ]]; then
		printf '[]'
		return 0
	fi
	jq -R -s 'split("\n") | map(select(test("\\S")))' "$path"
}

validate_common_args() {
	if [[ -z "$LEDGER_PATH" ]]; then
		echo "convergence-ledger: --ledger <path> is required" >&2
		exit 2
	fi
	# <stem>.findings.json is the derived file of ledger <stem>.json, which
	# findings-ledger.sh replaces and --init removes, so no ledger may hold it.
	if gc_is_findings_name "${LEDGER_PATH##*/}"; then
		echo "convergence-ledger: a ledger path cannot end in .findings.json in any letter case (the derived findings file of another ledger): $LEDGER_PATH" >&2
		exit 2
	fi
	if gauntlet_is_stop_lock_ledger "$LEDGER_PATH"; then
		echo "convergence-ledger: reserved stop-lock ledger name: $LEDGER_PATH" >&2
		exit 2
	fi
	if ! is_nonneg_int "$CAP" || [[ "$CAP" -eq 0 ]]; then
		echo "convergence-ledger: --cap must be a positive integer (got '${CAP}')" >&2
		exit 2
	fi
	if ! is_nonneg_int "$K" || [[ "$K" -eq 0 ]]; then
		echo "convergence-ledger: --k must be a positive integer (got '${K}')" >&2
		exit 2
	fi
}

validate_append_args() {
	if [[ -z "$COUNT" ]] || ! is_nonneg_int "$COUNT"; then
		echo "convergence-ledger: --count must be a non-negative integer (got '${COUNT}')" >&2
		exit 2
	fi
	if [[ -z "$STRUCTURAL" ]] || ! is_nonneg_int "$STRUCTURAL"; then
		echo "convergence-ledger: --structural must be a non-negative integer (got '${STRUCTURAL}')" >&2
		exit 2
	fi
	if [[ -z "$LOCAL" ]] || ! is_nonneg_int "$LOCAL"; then
		echo "convergence-ledger: --local must be a non-negative integer (got '${LOCAL}')" >&2
		exit 2
	fi
	if [[ "$PASS_TYPE" != "full" && "$PASS_TYPE" != "confirm" ]]; then
		echo "convergence-ledger: --pass-type must be 'full' or 'confirm' (got '${PASS_TYPE}')" >&2
		exit 2
	fi
	if [[ -z "$QUARANTINE" ]] || ! is_nonneg_int "$QUARANTINE"; then
		echo "convergence-ledger: --quarantine must be a non-negative integer (got '${QUARANTINE}')" >&2
		exit 2
	fi
	if [[ -z "$UNRESOLVED" ]] || ! is_nonneg_int "$UNRESOLVED"; then
		echo "convergence-ledger: --unresolved must be a non-negative integer (got '${UNRESOLVED}')" >&2
		exit 2
	fi
	# F2: a claim is only evaluated against observed findings, so
	# --claimed-keys without --present-keys is a usage error, not a
	# degraded-to-empty tolerance.
	if [[ -n "$CLAIMED_KEYS_FILE" && -z "$PRESENT_KEYS_FILE" ]]; then
		echo "convergence-ledger: --claimed-keys requires --present-keys (a claim is only evaluated against observed findings)" >&2
		exit 2
	fi
	# F2: an empty --present-keys FILE is legitimate evidence (a genuinely
	# clean full pass); a missing/unreadable one is always a wiring bug —
	# no empty-list fallback, checked before any ledger mutation.
	if [[ -n "$PRESENT_KEYS_FILE" ]]; then
		if [[ ! -f "$PRESENT_KEYS_FILE" || ! -r "$PRESENT_KEYS_FILE" ]]; then
			echo "convergence-ledger: --present-keys file not found or unreadable: $PRESENT_KEYS_FILE" >&2
			exit 2
		fi
	fi
}

validate_ledger_shape() {
	local ledger_path="$1"
	local version_state
	if ! version_state="$(jq -ers --argjson max "$LEDGER_SCHEMA_VERSION" "$GC_JQ_LEDGER_INT"'
		select(length == 1) | .[0]
		| select(type == "object" and (.loop_counter | type == "number") and (.rounds | type == "array"))
		| (if has("schema_version") then .schema_version else 1 end)
		| if (ledger_int | not) then "invalid"
		  elif . > $max then "future \(.)"
		  else "known" end
	' "$ledger_path" 2>/dev/null)"; then
		echo "convergence-ledger: ledger at $ledger_path is not a valid gauntlet ledger (expected {loop_counter, rounds})" >&2
		exit 2
	fi
	case "$version_state" in
	invalid)
		echo "convergence-ledger: ledger at $ledger_path has a non-integer schema_version" >&2
		exit 2
		;;
	future\ *)
		if [[ "${2:-}" != quiet ]]; then
			echo "convergence-ledger: warning: schema_version ${version_state#future } exceeds supported version $LEDGER_SCHEMA_VERSION; reading known fields" >&2
		fi
		;;
	esac
}

# validate_ledger_fields guards decision_from_ledger's bash arithmetic
# tests (`[[ "$x" -eq N ]]`) against a malformed on-disk ledger. --last-decision
# reads back arbitrary, possibly stale ledger state from a prior/interrupted
# session, a plugin upgrade, or a hand-edited file — validate_ledger_shape
# alone only checks the top-level {loop_counter, rounds} shape, not that the
# LAST round actually has INTEGER count/structural_tally/local_tally/
# quarantine_size/unresolved_gates or a valid pass_type. Without this check a null/missing
# field becomes the literal string "null", and bash's arithmetic evaluator
# aborts with an "unbound variable" crash instead of the documented exit-code
# contract. Only called once round_len > 0 is already established.
#
# INVARIANT (R11/F5): every ledger field that reaches a bash arithmetic
# comparison in decision_from_ledger is integer-validated HERE, before the
# read. That is two groups, not one, because they live at different depths:
#   - LAST-ROUND fields (below): count, structural_tally, local_tally,
#     quarantine_size, unresolved_gates, pass_type.
#   - ROOT fields (validate_ledger_root_fields, called from here AND from
#     both entry points before the no-rounds short-circuit): loop_counter,
#     cap, k, which feed `((loop_counter >= cap))` and `((epoch_len >= k+1))`.
# A malformed member of either group exits 2 ("invalid ledger"), the code
# already reserved for this class. Before R11 the root group was ungated, so a
# fractional `cap` degraded a terminal `cap` stop into `continue` (exit 0) and
# a non-numeric `k` crashed with exit 1 — outside the documented 0/2/3/4/5/6
# alphabet. Renamed from validate_last_round_fields (single call site) because
# it no longer validates only the last round.
validate_ledger_fields() {
	local ledger_path="$1"
	# Every one of these five values enters bash arithmetic below, so
	# `type == "number"` is not enough: it admits 1.5, which crashes
	# `[[ "$x" -eq N ]]`. Require an INTEGER. `unresolved_gates` is checked
	# here too — it was previously unvalidated and reached the arithmetic
	# unguarded — but it stays OPTIONAL (absent defaults to 0, per the
	# decoder's `// 0`), so only a PRESENT non-integral value is rejected.
	if ! jq -e "$GC_JQ_LEDGER_INT"'
		def is_int: ledger_int;
		.rounds[-1] as $r
		| ($r.count | is_int)
		and ($r.structural_tally | is_int)
		and ($r.local_tally | is_int)
		and ($r.quarantine_size | is_int)
		and (($r | has("unresolved_gates") | not) or ($r.unresolved_gates | is_int))
		and ($r.pass_type == "full" or $r.pass_type == "confirm")
	' "$ledger_path" >/dev/null 2>&1; then
		echo "convergence-ledger: ledger at $ledger_path has a malformed last round (missing/invalid count, structural_tally, local_tally, quarantine_size, unresolved_gates, or pass_type -- the five numeric fields must be integers)" >&2
		exit 2
	fi
	validate_ledger_root_fields "$ledger_path"
}

# validate_ledger_root_fields guards the ROOT arithmetic inputs — loop_counter,
# cap, k — which feed `((loop_counter >= cap))` and `((epoch_len >= k+1))`.
#
# WHY IT IS A SEPARATE FUNCTION AND A SEPARATE CALL SITE (R12/F-ledger-root).
# The root fields do NOT depend on a round existing, but the only caller used
# to be validate_ledger_fields, which decision_from_ledger invokes AFTER its
# `round_len == 0 -> echo no-rounds; return 0` short-circuit. So a ledger with
# zero rounds and a fractional `cap` (or a string `k`, or a negative
# loop_counter) sailed past every guard and reported `no-rounds` at exit 0 —
# the caller then kept looping against a cap that would crash the moment the
# first round landed. Root validation now runs at BOTH entry points
# (--last-decision and the append path, each immediately after
# validate_ledger_shape) so it precedes the short-circuit, and stays inside
# validate_ledger_fields as well so no future call site can reintroduce the
# hole. The duplicate jq is one subprocess on a path that already runs
# several; the alternative is a guard that is correct only by call-order luck.
#
# `loop_counter` is REQUIRED (validate_ledger_shape already demands
# `type == "number"`; this tightens that to a non-negative INTEGER).
# `cap`/`k` are OPTIONAL by construction: the decoder reads them as
# `(.cap // "" | tostring)` and falls back to the CLI-supplied `--cap`/`--k`,
# which `is_nonneg_int` has already validated. So absent-or-null is legitimate
# and must stay legitimate; only a PRESENT, non-null, non-integral value is
# rejected — the same OPTIONAL-but-checked shape `unresolved_gates` uses.
validate_ledger_root_fields() {
	local ledger_path="$1"
	if ! jq -e "$GC_JQ_LEDGER_INT"'
		def is_int: ledger_int and . >= 0;
		def control_free: type == "string" and (explode | all(. >= 32 and . != 127));
		. as $root
		| ($root.loop_counter | is_int)
		and (($root | has("run_id") | not) or
		     ($root.run_id | type == "string" and test("^[0-9a-f]{20}$")))
		and (($root | has("review_scope") | not) or
		     ($root.review_scope | type == "object"
		      and (.base_oid | control_free and test("^[0-9a-f]{40}([0-9a-f]{24})?$"))
		      and (.head_oid | control_free and test("^[0-9a-f]{40}([0-9a-f]{24})?$"))
		      and (.branch | control_free)))
		and (($root | has("epoch_floor") | not) or
		     ($root.epoch_floor | is_int and . >= 1 and . <= (($root.rounds | length) + 1)))
		and all(["cap", "k"][];
			. as $f
			| ($root[$f] == null) or ($root[$f] | is_int))
	' "$ledger_path" >/dev/null 2>&1; then
		echo "convergence-ledger: ledger at $ledger_path has malformed root fields (loop_counter must be a non-negative integer; cap and k, when present, must be non-negative integers; epoch_floor, when present, must be an integer from 1 to the round count + 1)" >&2
		exit 2
	fi
}

check_target_match() {
	local ledger_path="$1"
	local target="$2"
	local existing
	[[ -n "$target" ]] || return 0
	existing="$(jq -r 'if has("target") and (.target != null) then .target else empty end' "$ledger_path")"
	if [[ -n "$existing" && "$existing" != "$target" ]]; then
		echo "convergence-ledger: target mismatch for $ledger_path (ledger has '$existing', got '$target')" >&2
		exit 3
	fi
}

# write_fresh_ledger writes via a temp file + atomic rename, matching the
# round-append path below — this is the one write meant to survive an
# interruption (it runs before a possibly-long, droppable loop even starts),
# so it must not leave a truncated/partial file at $ledger_path if killed
# mid-write. cap/k are persisted alongside target so a later --last-decision
# peek reads the SAME cap/k the run was created with, rather than falling
# back to this script's own (possibly different) --cap/--k defaults.
# ledger_assert_no_symlink <path> — refuse to create or replace the ledger
# through a symlink, at the ledger path itself or at any parent directory.
#
# WHY THIS EXISTS. `scripts/lib/persist-common.sh`'s persist_atomic_write
# guards this exact case for the state files and documents the threat:
# ledger_assert_no_symlink <path> -> 0 safe, 1 with a diagnostic on stderr.
#
# A ONE-LINE WRAPPER, deliberately (round 6, F1). The containment policy for
# every review-gauntlet state path lives in exactly one place,
# lib/state-path-guard.sh, because the previous arrangement — a hardened walk
# here and a weaker hand-rolled copy in gate-bounded.sh — meant two writers
# into ONE `.gauntlet/` tree applied TWO policies, and the weaker one covered
# the deeper path. The rationale that used to sit here (the `..`-is-unsound-
# lexically argument, the worktree bound, why unborn ancestors are still
# walked, the residual TOCTOU) moved with the code; read it there.
#
# The label keeps every diagnostic this file has ever emitted byte-identical.
# Returns 0 when the path is safe, 1 otherwise. The caller exits; this
# function never does.
ledger_assert_no_symlink() {
	gauntlet_assert_no_symlink "$1" convergence-ledger
}

# ledger_run_dir <ledger-path> — print the derived round dir: the ledger path
# without its trailing `.json`. Returns 1 (no output) for a path that does not
# end in `.json`.
ledger_run_dir() {
	local ledger_path="$1" stem
	stem="${ledger_path%.json}"
	[[ "$stem" != "$ledger_path" && -n "${stem##*/}" ]] || return 1
	printf '%s' "$stem"
}

# ledger_in_gauntlet_dir <ledger-path> — 0 when the ledger's parent directory
# is named `.gauntlet`. The only shape `gc_ledger_path` ever produces; any other
# parent means the caller pointed --ledger somewhere this script does not own,
# so nothing beside the ledger may be deleted.
ledger_in_gauntlet_dir() {
	local parent="${1%/*}"
	[[ "$parent" != "$1" ]] || parent="."
	[[ "${parent##*/}" == ".gauntlet" ]]
}

# ledger_in_current_checkout <ledger-path> — require the ledger's .gauntlet
# directory to be the one directly under the caller's actual checkout root.
# A matching basename alone (or a .git entry in an arbitrary temp directory)
# is not ownership evidence for destructive round preparation.
ledger_in_current_checkout() {
	local parent repo_root cwd candidate
	parent="${1%/*}"
	[[ "$parent" != "$1" ]] || parent="."
	cwd="$(builtin pwd -P)" || return 1
	[[ "$parent" == /* ]] || parent="$cwd/$parent"
	while [[ "$parent" == *//* ]]; do parent="${parent//\/\//\/}"; done
	while [[ "$parent" == */ && "$parent" != "/" ]]; do parent="${parent%/}"; done
	repo_root=""
	candidate="$cwd"
	while :; do
		if [[ ! -L "$candidate" && (-e "$candidate/.git" || -L "$candidate/.git") ]]; then
			repo_root="$candidate"
			break
		fi
		[[ "$candidate" != "/" ]] || break
		candidate="${candidate%/*}"
		[[ -n "$candidate" ]] || candidate="/"
	done
	[[ -n "$repo_root" ]] || return 1
	[[ "$parent" == "$repo_root/.gauntlet" ]]
}

# A round directory is removable only when its direct children are regular
# files produced by the orchestrator and Git proves none of them tracked.
# Unknown names, nested directories, symlinks, special files and tracked or
# indeterminate content are treated as user data and preserved: a writer
# refuses a tracked file, so `rm -rf` must not delete one either.
round_dir_is_runtime_owned() {
	local dir="$1" entry name
	local -a entries=()
	[[ -d "$dir" && ! -L "$dir" ]] || return 1
	local restore
	restore="$(shopt -p nullglob dotglob || true)"
	shopt -s nullglob dotglob
	entries=("$dir"/*)
	eval "$restore"
	for entry in ${entries[@]+"${entries[@]}"}; do
		[[ -f "$entry" && ! -L "$entry" ]] || return 1
		name="${entry##*/}"
		case "$name" in
		*.envelope.json | *.tool-out.json | *.normalized.jsonl | autofix-cache.jsonl | findings.jsonl | reconciled.json | route_output.json | annotated-envelope.json | present-keys.txt | claimed-findings.jsonl | claimed-keys.txt | fixer-report.json | status-rows.json | oids.json | quarantine.jsonl | present-findings.jsonl | root-causes.jsonl | .root-causes.tmp | triage-report.json | .triage-report.tmp | "$GUARDRAIL8_BASE" | "$GUARDRAIL8_TMP_PREFIX".??????) ;;
		*) [[ "$name" =~ ^(triage-report-[0-9a-f]{12}\.json|\.triage-report-[0-9a-f]{12}\.tmp)$ ]] || return 1 ;;
		esac
	done
	# An empty directory holds nothing Git could track; it needs no Git call.
	[[ "${#entries[@]}" -eq 0 ]] || runtime_path_is_untracked "$dir"
}

# The conductor replaces and removes open-guardrail8.jsonl rows during a
# round, before that round's ledger append. An attempt that never reaches the
# append must not keep those edits, because a replaced or removed row from a
# completed round cannot be recovered from the file itself. --prepare-round
# therefore restores the copy an earlier attempt at the same round took, then
# takes a fresh copy for this attempt.
restore_guardrail8_base() {
	local run_dir="$1" round_dir="$2" base live rc=0
	base="$round_dir/$GUARDRAIL8_BASE"
	live="$run_dir/open-guardrail8.jsonl"
	[[ -e "$base" ]] || return 0
	gauntlet_state_path_writable "$live" convergence-ledger file || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		[[ "$rc" -eq 1 ]] || echo "convergence-ledger: refusing to restore unsafe, tracked or indeterminate $live" >&2
		return 1
	fi
	guardrail8_copy "$round_dir" "$base" "$live"
}

snapshot_guardrail8_base() {
	local run_dir="$1" round_dir="$2" live
	live="$run_dir/open-guardrail8.jsonl"
	ledger_assert_no_symlink "$live" || return 1
	if [[ -e "$live" && ! -f "$live" ]]; then
		echo "convergence-ledger: open Guardrail 8 state is not a regular file: $live" >&2
		return 1
	fi
	guardrail8_copy "$round_dir" "$live" "$round_dir/$GUARDRAIL8_BASE"
}

# guardrail8_copy <round-dir> <source> <destination> — replace <destination>
# with <source>, or with an empty file when <source> is absent, through an
# exclusively created temp in <round-dir> that round_dir_is_runtime_owned
# accepts, so a crash leaves nothing that blocks the next --prepare-round.
guardrail8_copy() {
	local round_dir="$1" source="$2" destination="$3" tmp
	tmp="$(mktemp "$round_dir/$GUARDRAIL8_TMP_PREFIX.XXXXXX")" || return 1
	if { [[ ! -e "$source" ]] || cat -- "$source" >"$tmp"; } &&
		ledger_assert_no_symlink "$tmp" && [[ -f "$tmp" ]] &&
		mv -f -- "$tmp" "$destination"; then
		return 0
	fi
	rm -f -- "$tmp"
	return 1
}

run_dir_owned_file_name() {
	local candidate="$1" owned
	for owned in "${RUN_DIR_OWNED_FILES[@]}"; do
		[[ "$candidate" == "$owned" ]] && return 0
	done
	return 1
}

runtime_path_is_untracked() {
	gauntlet_path_is_untracked "$1"
}

clear_run_dir_owned_entries() {
	local dir="$1" entry name restore
	local -a entries=() removable=() unknown=()
	[[ -d "$dir" ]] || return 1
	restore="$(shopt -p nullglob dotglob || true)"
	shopt -s nullglob dotglob
	entries=("$dir"/*)
	eval "$restore"
	for entry in ${entries[@]+"${entries[@]}"}; do
		name="${entry##*/}"
		if ! gauntlet_assert_no_symlink "$entry" convergence-ledger; then
			echo "convergence-ledger: refusing stale run directory entry: $entry" >&2
			return 1
		fi
		if [[ "$name" == round-* ]]; then
			if [[ ! -d "$entry" ]]; then
				echo "convergence-ledger: refusing stale run directory entry: $entry" >&2
				return 1
			elif round_dir_is_runtime_owned "$entry"; then
				removable+=("$entry")
			else
				unknown+=("$entry")
			fi
		elif run_dir_owned_file_name "$name"; then
			if [[ ! -f "$entry" ]]; then
				echo "convergence-ledger: refusing stale run directory entry: $entry" >&2
				return 1
			fi
			removable+=("$entry")
		else
			if [[ ! -f "$entry" && ! -d "$entry" ]]; then
				echo "convergence-ledger: refusing stale run directory entry: $entry" >&2
				return 1
			fi
			unknown+=("$entry")
		fi
	done
	# BEGIN OWNED ENTRY REMOVAL
	for entry in ${removable[@]+"${removable[@]}"}; do
		if [[ ! -d "$entry" ]] && ! runtime_path_is_untracked "$entry"; then
			echo "convergence-ledger: refusing to remove tracked or indeterminate stale run file: $entry" >&2
			return 1
		fi
		if [[ -d "$entry" ]]; then
			rm -rf -- "$entry" || return 1
		else
			rm -f -- "$entry" || return 1
		fi
	done
	# END OWNED ENTRY REMOVAL
	for entry in ${unknown[@]+"${unknown[@]}"}; do
		echo "convergence-ledger: warning: preserving unknown stale run directory entry: $entry" >&2
	done
	if [[ "${#unknown[@]}" -eq 0 ]]; then
		rmdir -- "$dir" || return 1
	fi
	return 0
}

# clear_stale_run_dir <ledger-path> — remove a prior run's artifacts beside the
# ledger: `<ledger-stem>/`, `<ledger-stem>.report.html` and `<ledger-stem>.findings.json`.
# Called only when a fresh ledger is about to be written (i.e. any existing
# round dir is stale by construction), and only AFTER the ledger path itself
# passed every guard.
#
# Deletes nothing unless the ledger's parent directory is named `.gauntlet`
# and its basename starts with `ledger-` (the namespace gc_ledger_path owns;
# otherwise `--ledger .gauntlet/cache.json` could delete `cache/`). The round
# recognized writer-owned entries are removed individually. Unknown regular
# files and directories are kept with a warning. A symlink or wrong-type owned
# entry is refused (exit 1, nothing removed). A sibling is removed only
# when the guard accepts it, it is a regular file and Git proves it untracked;
# otherwise it is left in place with a warning.
clear_stale_run_dir() {
	local run_dir sibling ledger_name owned_name owned_path
	run_dir="$(ledger_run_dir "$1")" || return 0
	ledger_in_gauntlet_dir "$1" || return 0
	ledger_name="${1##*/}"
	[[ "$ledger_name" == ledger-*.json ]] || return 0
	# A .gauntlet basename and ledger namespace are not ownership evidence:
	# only the active checkout's state directory may authorize stale cleanup.
	ledger_in_current_checkout "$1" || return 0
	if [[ -e "$run_dir" || -L "$run_dir" ]]; then
		if ! ledger_assert_no_symlink "$run_dir"; then
			exit 1
		fi
		for owned_name in "${RUN_DIR_OWNED_FILES[@]}"; do
			owned_path="$run_dir/$owned_name"
			if [[ -e "$owned_path" || -L "$owned_path" ]]; then
				ledger_assert_no_symlink "$owned_path" || exit 1
			fi
		done
		if ! clear_run_dir_owned_entries "$run_dir"; then
			return 1
		fi
	fi
	for sibling in "$run_dir.report.html" "$run_dir.findings.json"; do
		if [[ -e "$sibling" || -L "$sibling" ]]; then
			if ! ledger_assert_no_symlink "$sibling" || [[ ! -f "$sibling" ]]; then
				echo "convergence-ledger: warning: leaving $sibling in place (not a regular file)" >&2
			elif ! runtime_path_is_untracked "$sibling"; then
				echo "convergence-ledger: warning: leaving $sibling in place (tracked or indeterminate)" >&2
			else
				rm -f -- "$sibling"
			fi
		fi
	done
}

# assert_fresh_ledger_path <ledger-path> — every guard write_fresh_ledger runs,
# hoisted so --init can run them BEFORE clear_stale_run_dir deletes anything:
# a refused init must leave the prior run's round files intact.
assert_fresh_ledger_path() {
	if ! ledger_assert_no_symlink "$(dirname "$1")"; then
		exit 1
	fi
	if ! ledger_assert_no_symlink "$1"; then
		exit 1
	fi
}

write_fresh_ledger() {
	local ledger_path="$1"
	local target="$2"
	local cap="$3"
	local k="$4"
	local review_base="$5"
	local review_head="$6"
	local review_branch="$7"
	local tmp run_id
	# Guard BEFORE mkdir -p: mkdir follows a symlinked component, so the
	# check has to happen while there is still nothing to create.
	assert_fresh_ledger_path "$ledger_path"
	mkdir -p "$(dirname "$ledger_path")"
	# In-directory template, not a bare `mktemp`: the atomicity this write
	# path asserts comes from `mv` being a same-filesystem rename(2). A bare
	# `mktemp` lands in $TMPDIR, which is commonly a different filesystem
	# (tmpfs on Linux CI), making the `mv` a copy-then-unlink with no such
	# guarantee. Same template shape `persist_atomic_write` already uses.
	tmp="$(mktemp "$(dirname "$ledger_path")/.ledger.XXXXXX")"
	# Reuse the already-random temp basename as per-init entropy. The stored
	# digest stays stable as rounds are appended; --init --force gets a new one.
	run_id="$(printf '%s' "$tmp" | gc_sha1 | cut -c1-20)"
	if [[ ! "$run_id" =~ ^[0-9a-f]{20}$ ]]; then
		rm -f "$tmp"
		echo "convergence-ledger: cannot derive run id" >&2
		exit 2
	fi
	# fixed_keys/pending_claimed are deliberately NOT written here: a ledger
	# that never sees --present-keys/--claimed-keys must stay byte-for-byte
	# identical to the pre-Phase-3 shape (no key-tracking pollution). Both
	# fields are added lazily, only once a round actually supplies one of
	# those flags — see the append-mode handler below.
	if [[ "$REVIEW_SCOPE_ARG_COUNT" -eq 3 && -n "$target" ]]; then
		jq -n --argjson version "$LEDGER_SCHEMA_VERSION" --arg target "$target" --arg run_id "$run_id" --argjson cap "$cap" --argjson k "$k" \
			--arg base_oid "$review_base" --arg head_oid "$review_head" --arg branch "$review_branch" \
			'{schema_version: $version, target: $target, run_id: $run_id, review_scope: {base_oid: $base_oid, head_oid: $head_oid, branch: $branch}, cap: $cap, k: $k, loop_counter: 0, rounds: []}' >"$tmp"
	elif [[ -n "$target" ]]; then
		jq -n --argjson version "$LEDGER_SCHEMA_VERSION" --arg target "$target" --arg run_id "$run_id" --argjson cap "$cap" --argjson k "$k" \
			'{schema_version: $version, target: $target, run_id: $run_id, cap: $cap, k: $k, loop_counter: 0, rounds: []}' >"$tmp"
	else
		jq -n --argjson version "$LEDGER_SCHEMA_VERSION" --arg run_id "$run_id" --argjson cap "$cap" --argjson k "$k" \
			'{schema_version: $version, run_id: $run_id, cap: $cap, k: $k, loop_counter: 0, rounds: []}' >"$tmp"
	fi
	mv "$tmp" "$ledger_path"
}

ensure_ledger_for_append() {
	if [[ -e "$LEDGER_PATH" ]]; then
		validate_ledger_shape "$LEDGER_PATH"
		# Root fields BEFORE the append writes: an existing ledger with a
		# fractional cap would otherwise be carried forward verbatim by the
		# `if has("cap") then . else .cap = $cap end` backfill below and only
		# be caught by decision_from_ledger AFTER the bad state was rewritten
		# to disk with loop_counter incremented.
		validate_ledger_root_fields "$LEDGER_PATH"
		check_target_match "$LEDGER_PATH" "$TARGET"
	else
		write_fresh_ledger "$LEDGER_PATH" "$TARGET" "$CAP" "$K" "$REVIEW_BASE" "$REVIEW_HEAD" "$REVIEW_BRANCH"
	fi
}

# decision_from_ledger's cap/k args are CLI-supplied fallbacks only. Once a
# ledger has cap/k persisted (write_fresh_ledger and every append backfill
# them — see below), the LEDGER'S stored values are authoritative and win
# over whatever --cap/--k a given --last-decision/append call happens to
# pass, so a peek always resolves the terminal/non-terminal boundary the same
# way the run that produced the ledger did — not against this script's
# current defaults, which may differ (a version bump, an operator override
# on only one of the two calls, etc).
decision_from_ledger() {
	local ledger_path="$1"
	local cli_cap="$2"
	local cli_k="$3"
	local round_len loop_counter cap k count structural local_tally pass_type quarantine unresolved regression_hit
	# R11/F14: epoch_stats/epoch_len/stall_streak (assigned in step 5 below)
	# were the only assignments in this function that leaked into the global
	# namespace. Harmless today — one decision_from_ledger call per process —
	# but the file's convention is that every function-scoped variable is
	# declared `local`, and step 5 is now adjacent to validated arithmetic.
	local epoch_stats epoch_len stall_streak

	round_len="$(jq -r '.rounds | length' "$ledger_path")"
	if [[ "$round_len" -eq 0 ]]; then
		echo "no-rounds"
		return 0
	fi

	validate_ledger_fields "$ledger_path"

	# One combined jq call for loop_counter, ledger-persisted cap/k, and every
	# field of the last round, instead of one jq subprocess per field.
	# Separator is \x1f (US), NOT tab. Tab is IFS-whitespace, so
	# `IFS=$'\t' read` COLLAPSES runs of tabs and empty fields vanish,
	# shifting every subsequent field: on a ledger without persisted cap/k
	# the decision chain read `pass_type` as `0` (so a clean full pass could
	# never fire `success`) and `structural` as `full`. \x1f is not
	# IFS-whitespace, so an empty field survives as an empty field and the
	# nine positions are stable.
	#
	# `(.cap // "" | tostring)` rather than `has("cap")`: an EXPLICIT
	# `"cap": null` emitted the literal string "null" under the old guard.
	# `//` treats null and absent alike, and the `cap="${cap:-$cli_cap}"`
	# fallback below already handles an empty string correctly.
	IFS=$'\x1f' read -r loop_counter cap k count structural local_tally pass_type quarantine unresolved < <(
		jq -r '
			[
				(.loop_counter | tostring),
				(.cap // "" | tostring),
				(.k // "" | tostring),
				(.rounds[-1].count | tostring),
				(.rounds[-1].structural_tally | tostring),
				(.rounds[-1].local_tally | tostring),
				(.rounds[-1].pass_type | tostring),
				(.rounds[-1].quarantine_size | tostring),
				((.rounds[-1].unresolved_gates // 0) | tostring)
			] | join("\u001f")
		' "$ledger_path"
	)
	cap="${cap:-$cli_cap}"
	k="${k:-$cli_k}"

	# 1. Clean full pass -> success / success_with_quarantine. An unresolved gate
	# blocks a clean pass even at count=0 because the gate did not review.
	if [[ "$pass_type" == "full" && "$count" -eq 0 && "$unresolved" -eq 0 ]]; then
		if [[ "$quarantine" -gt 0 ]]; then
			echo "success_with_quarantine"
		else
			echo "success"
		fi
		return 0
	fi

	# 2. Regression: THIS round's present_keys intersects the ledger's
	# cumulative fixed_keys — a previously-confirmed-fixed finding has
	# reappeared. Fires on BOTH pass types (full and confirm alike — a
	# reappearance during a confirm pass is exactly as much a regression);
	# promotion into fixed_keys itself only ever happens on a full pass (see
	# the append-mode handler below). A ledger where neither field was ever
	# populated (no --present-keys/--claimed-keys flag ever passed) has
	# fixed_keys == [] and every round's present_keys == [], so this check is
	# a no-op and every other decision below is unaffected.
	regression_hit="$(jq -r '
		(.fixed_keys // []) as $fixed
		| (.rounds[-1].present_keys // []) as $present
		| (([$present[] as $p | $fixed | index($p)] | map(select(. != null)) | length) > 0)
	' "$ledger_path")"
	if [[ "$regression_hit" == "true" ]]; then
		echo "regression"
		return 0
	fi

	# 3. Cap.
	if [[ "$loop_counter" -ge "$cap" ]]; then
		echo "cap"
		return 0
	fi

	# 4. Restart: any structural fix this round. Checked before non-convergence.
	if [[ "$structural" -gt 0 ]]; then
		echo "restart"
		return 0
	fi

	# 5. Non-convergence: running-minimum stall scoped to the current epoch.
	epoch_stats="$(jq -c '
		(.rounds | to_entries | map(select(.value.structural_tally > 0)) | last | .key) as $restart_idx
		| ([(if $restart_idx == null then 0 else $restart_idx + 1 end),
		    ((.epoch_floor // 1) - 1)] | max) as $epoch_start
		| .rounds[$epoch_start:] as $epoch
		| {
			epoch_len: ($epoch | length),
			streak: ($epoch
				| reduce .[] as $round ({min: null, streak: 0};
					if (.min == null) or ($round.count < .min)
					then {min: $round.count, streak: 0}
					else {min: .min, streak: (.streak + 1)}
					end)
				| .streak)
		}
	' "$ledger_path")"
	epoch_len="$(printf '%s' "$epoch_stats" | jq -r '.epoch_len')"
	if [[ "$epoch_len" -ge $((k + 1)) ]]; then
		stall_streak="$(printf '%s' "$epoch_stats" | jq -r '.streak')"
		if [[ "$stall_streak" -ge "$k" ]]; then
			echo "non-converge"
			return 0
		fi
	fi

	# 6. Confirm: only-local round with remaining findings.
	if [[ "$count" -gt 0 && "$structural" -eq 0 && "$local_tally" -gt 0 ]]; then
		echo "confirm"
		return 0
	fi

	# 7. Clean confirm pass is not terminal; return to the full loop.
	if [[ "$pass_type" == "confirm" && "$count" -eq 0 ]]; then
		echo "continue"
		return 0
	fi

	# 8. Otherwise, continue.
	echo "continue"
}

validate_review_scope_cli() {
	if [[ "$REVIEW_SCOPE_ARG_COUNT" -ne 3 ]]; then
		echo "convergence-ledger: --review-base, --review-head and --review-branch must be supplied together" >&2
		exit 2
	fi
	if [[ ! "$REVIEW_BASE" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ || ! "$REVIEW_HEAD" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] ||
		! control_free_arg "$REVIEW_BASE" || ! control_free_arg "$REVIEW_HEAD" || ! control_free_arg "$REVIEW_BRANCH"; then
		echo "convergence-ledger: invalid reviewed scope" >&2
		exit 2
	fi
}

bind_review_scope() {
	local tmp
	assert_fresh_ledger_path "$LEDGER_PATH"
	if [[ ! -f "$LEDGER_PATH" || ! -r "$LEDGER_PATH" || -L "$LEDGER_PATH" ]]; then
		echo "convergence-ledger: ledger not found or not a readable regular file at $LEDGER_PATH" >&2
		exit 4
	fi
	validate_ledger_shape "$LEDGER_PATH"
	validate_ledger_root_fields "$LEDGER_PATH"
	check_target_match "$LEDGER_PATH" "$TARGET"
	if jq -e 'has("review_scope")' "$LEDGER_PATH" >/dev/null; then
		if jq -e --arg base "$REVIEW_BASE" --arg head "$REVIEW_HEAD" --arg branch "$REVIEW_BRANCH" \
			'.review_scope == {base_oid:$base,head_oid:$head,branch:$branch}' "$LEDGER_PATH" >/dev/null; then
			return 0
		fi
		echo "convergence-ledger: reviewed scope mismatch for $LEDGER_PATH" >&2
		exit 3
	fi
	tmp="$(mktemp "$(dirname "$LEDGER_PATH")/.ledger.XXXXXX")"
	if ! jq --arg target "$TARGET" --arg base "$REVIEW_BASE" --arg head "$REVIEW_HEAD" --arg branch "$REVIEW_BRANCH" '
		.target = (if has("target") and .target != null then .target else $target end)
		| .review_scope = {base_oid:$base,head_oid:$head,branch:$branch}
	' "$LEDGER_PATH" >"$tmp"; then
		rm -f -- "$tmp"
		echo "convergence-ledger: cannot bind reviewed scope" >&2
		exit 2
	fi
	validate_ledger_shape "$tmp" quiet
	validate_ledger_root_fields "$tmp"
	assert_fresh_ledger_path "$LEDGER_PATH"
	mv -- "$tmp" "$LEDGER_PATH"
}

mark_epoch() {
	assert_fresh_ledger_path "$LEDGER_PATH"
	if [[ ! -f "$LEDGER_PATH" || ! -r "$LEDGER_PATH" ]]; then
		echo "convergence-ledger: ledger not found or unreadable at $LEDGER_PATH" >&2
		exit 4
	fi
	validate_ledger_shape "$LEDGER_PATH"
	validate_ledger_root_fields "$LEDGER_PATH"
	check_target_match "$LEDGER_PATH" "$TARGET"
	if jq -e '.epoch_floor == (.rounds | length) + 1' "$LEDGER_PATH" >/dev/null; then
		return 0
	fi
	gauntlet_guarded_atomic_generate "$LEDGER_PATH" "" convergence-ledger replace \
		jq '.epoch_floor = (.rounds | length) + 1' "$LEDGER_PATH" || {
		echo "convergence-ledger: cannot set epoch_floor" >&2
		exit 2
	}
}

init_parent_may_be_in_checkout() {
	local candidate
	candidate="$(CDPATH='' cd -- "$1" && pwd -P)" || return 0
	# A failed Git query must not bypass the lock inside a checkout.
	while :; do
		if [[ ! -x "$candidate" || -e "$candidate/.git" || -L "$candidate/.git" ]]; then
			return 0
		fi
		[[ "$candidate" != / ]] || break
		candidate="${candidate%/*}"
		[[ -n "$candidate" ]] || candidate=/
	done
	gauntlet_clean_git -C "$1" rev-parse --git-dir >/dev/null 2>&1
}

init_ledger() {
	if [[ -e "$LEDGER_PATH" && "$FORCE" -eq 0 ]]; then
		echo "convergence-ledger: ledger already exists at $LEDGER_PATH; pass --force to discard it" >&2
		exit 6
	fi
	# Guards first, then clear, then write: a refused init deletes nothing.
	assert_fresh_ledger_path "$LEDGER_PATH"
	clear_stale_run_dir "$LEDGER_PATH"
	write_fresh_ledger "$LEDGER_PATH" "$TARGET" "$CAP" "$K" "$REVIEW_BASE" "$REVIEW_HEAD" "$REVIEW_BRANCH"
}

REVIEW_SCOPE_ARG_COUNT=$((REVIEW_BASE_SEEN + REVIEW_HEAD_SEEN + REVIEW_BRANCH_SEEN))
validate_common_args
gc_have_jq

if [[ "$MODE" != "init" && "$MODE" != "bind-review-scope" && "$REVIEW_SCOPE_ARG_COUNT" -ne 0 ]]; then
	echo "convergence-ledger: reviewed-scope flags are only valid with --init or --bind-review-scope" >&2
	exit 2
fi

case "$MODE" in
init)
	if [[ -z "$TARGET" ]]; then
		echo "convergence-ledger: --init requires --target <target>" >&2
		exit 2
	fi
	if [[ "$ROUND_ARG_SEEN" -eq 1 ]]; then
		echo "convergence-ledger: --init cannot be combined with round-input flags" >&2
		exit 2
	fi
	if [[ "$REVIEW_SCOPE_ARG_COUNT" -eq 3 ]]; then
		validate_review_scope_cli
	elif [[ "$REVIEW_SCOPE_ARG_COUNT" -ne 0 ]]; then
		validate_review_scope_cli
	fi
	assert_fresh_ledger_path "$LEDGER_PATH"
	init_parent="$(dirname "$LEDGER_PATH")"
	mkdir -p -- "$init_parent"
	# A caller in .gauntlet can name the same ledger with no directory prefix.
	if [[ "$LEDGER_PATH" == *.[jJ][sS][oO][nN] && "$init_parent" -ef "$init_parent/../.gauntlet" ]] &&
		init_parent_may_be_in_checkout "$init_parent"; then
		gauntlet_with_stop_lock "$LEDGER_PATH" convergence-ledger init_ledger
	else
		init_ledger
	fi
	;;
bind-review-scope)
	if [[ -z "$TARGET" || "$FORCE" -eq 1 || "$ROUND_ARG_SEEN" -eq 1 ]]; then
		echo "convergence-ledger: --bind-review-scope requires --target and cannot use --force or round-input flags" >&2
		exit 2
	fi
	validate_review_scope_cli
	bind_review_scope
	;;
run-dir)
	if [[ "$FORCE" -eq 1 ]]; then
		echo "convergence-ledger: --force is only valid with --init" >&2
		exit 2
	fi
	if [[ "$ROUND_ARG_SEEN" -eq 1 ]]; then
		echo "convergence-ledger: --run-dir cannot be combined with round-input flags" >&2
		exit 2
	fi
	if ! run_dir="$(ledger_run_dir "$LEDGER_PATH")"; then
		echo "convergence-ledger: --run-dir needs a --ledger path ending in .json (got '$LEDGER_PATH')" >&2
		exit 2
	fi
	if ! ledger_assert_no_symlink "$run_dir"; then
		exit 1
	fi
	if ! ledger_assert_no_symlink "$run_dir.report.html"; then
		exit 1
	fi
	mkdir -p "$run_dir"
	printf '%s\n' "$run_dir"
	;;
mark-epoch)
	if [[ "$FORCE" -eq 1 || "$ROUND_ARG_SEEN" -eq 1 ]]; then
		echo "convergence-ledger: --mark-epoch cannot use --force or round-input flags" >&2
		exit 2
	fi
	mark_epoch
	;;
prepare-round)
	ledger_name="${LEDGER_PATH##*/}"
	if [[ "$FORCE" -eq 1 || "$ROUND_ARG_SEEN" -eq 1 || ! "$PREPARE_ROUND" =~ ^[1-9][0-9]*$ ]]; then
		echo "convergence-ledger: --prepare-round needs a positive round number and no round-input flags" >&2
		exit 2
	fi
	if ! ledger_in_gauntlet_dir "$LEDGER_PATH" || ! ledger_in_current_checkout "$LEDGER_PATH" || [[ "$ledger_name" != ledger-*.json ]]; then
		echo "convergence-ledger: --prepare-round only accepts an owned .gauntlet ledger path" >&2
		exit 2
	fi
	if ! run_dir="$(ledger_run_dir "$LEDGER_PATH")"; then
		echo "convergence-ledger: --prepare-round needs a --ledger path ending in .json" >&2
		exit 2
	fi
	if [[ ! -f "$LEDGER_PATH" || ! -r "$LEDGER_PATH" ]]; then
		echo "convergence-ledger: ledger not found or unreadable at $LEDGER_PATH" >&2
		exit 4
	fi
	validate_ledger_shape "$LEDGER_PATH"
	validate_ledger_root_fields "$LEDGER_PATH"
	completed_rounds="$(jq -r '.rounds | length' "$LEDGER_PATH")"
	if [[ "$PREPARE_ROUND" -ne $((completed_rounds + 1)) ]]; then
		echo "convergence-ledger: --prepare-round requires the next unfinished round ($((completed_rounds + 1)))" >&2
		exit 2
	fi
	ledger_assert_no_symlink "$run_dir" || exit 1
	round_dir="$run_dir/round-$PREPARE_ROUND"
	# An index entry below round-N whose file is missing passes every type
	# check, and each later write into the round would recreate it as a
	# tracked file. Prove the whole directory untracked, present or not.
	prepare_rc=0
	gauntlet_state_path_writable "$round_dir" convergence-ledger directory || prepare_rc=$?
	if [[ "$prepare_rc" -ne 0 ]]; then
		[[ "$prepare_rc" -eq 1 ]] || echo "convergence-ledger: refusing round directory that is not an untracked directory: $round_dir" >&2
		exit 1
	fi
	if [[ -e "$round_dir" ]]; then
		if round_dir_is_runtime_owned "$round_dir"; then
			restore_guardrail8_base "$run_dir" "$round_dir" || exit 1
			rm -rf -- "$round_dir"
		else
			echo "convergence-ledger: refusing to clear round directory containing non-runtime content" >&2
			exit 1
		fi
	fi
	mkdir -p -- "$round_dir"
	snapshot_guardrail8_base "$run_dir" "$round_dir" || exit 1
	;;
last-decision)
	if [[ "$FORCE" -eq 1 ]]; then
		echo "convergence-ledger: --force is only valid with --init" >&2
		exit 2
	fi
	if [[ "$ROUND_ARG_SEEN" -eq 1 ]]; then
		echo "convergence-ledger: --last-decision cannot be combined with round-input flags" >&2
		exit 2
	fi
	if [[ ! -e "$LEDGER_PATH" ]]; then
		echo "convergence-ledger: ledger not found at $LEDGER_PATH" >&2
		exit 4
	fi
	validate_ledger_shape "$LEDGER_PATH"
	# Root fields BEFORE decision_from_ledger, whose `no-rounds`
	# short-circuit returns 0 without ever reaching validate_ledger_fields.
	validate_ledger_root_fields "$LEDGER_PATH"
	check_target_match "$LEDGER_PATH" "$TARGET"
	decision="$(decision_from_ledger "$LEDGER_PATH" "$CAP" "$K")"
	echo "$decision"
	case "$decision" in
	success | success_with_quarantine | regression | cap | non-converge)
		exit 5
		;;
	*)
		exit 0
		;;
	esac
	;;
append)
	if [[ "$FORCE" -eq 1 ]]; then
		echo "convergence-ledger: --force is only valid with --init" >&2
		exit 2
	fi
	validate_append_args
	ensure_ledger_for_append

	present_keys_json="$(read_present_keys_file "$PRESENT_KEYS_FILE")"
	claimed_keys_json="$(read_claimed_keys_file "$CLAIMED_KEYS_FILE")"

	# present_supplied is true iff --present-keys was passed on THIS
	# invocation — NOT whether the file was non-empty. An empty file is
	# legitimate evidence (a genuinely clean full pass); an absent flag is
	# not, and must never be treated as vacuous "present_keys == []"
	# evidence, or a full round that omits --present-keys entirely (ledger
	# already keys_active via fixed_keys on disk) would promote every
	# pending claim against nothing (see F1/F2 in the dev-plan fix spec).
	present_supplied="false"
	[[ -n "$PRESENT_KEYS_FILE" ]] && present_supplied="true"

	# keys_active gates EVERY bit of the regression-key machinery below,
	# including whether a round even GAINS a `present_keys`/`claimed_keys`
	# field: a ledger that has never once seen --present-keys/--claimed-keys
	# (this round OR any prior round already on disk) must come out of this
	# append byte-for-byte identical to the pre-Phase-3 shape — no
	# `fixed_keys`, no `pending_claims`, no `present_keys` anywhere. Once
	# either flag is used for the first time, the ledger switches into
	# key-tracking mode for good (fixed_keys/pending_claims persist across
	# every later round, structural restarts included), which is why
	# "already has fixed_keys on disk" also counts as active even on a round
	# that itself supplies neither flag.
	keys_active="false"
	if [[ -n "$PRESENT_KEYS_FILE" || -n "$CLAIMED_KEYS_FILE" ]]; then
		keys_active="true"
	elif jq -e 'has("fixed_keys")' "$LEDGER_PATH" >/dev/null 2>&1; then
		keys_active="true"
	fi

	# Same symlink guard as write_fresh_ledger: this path also creates a
	# file (the in-directory temp) and then `mv`s over $LEDGER_PATH, so a
	# symlinked ancestor redirects both.
	if ! ledger_assert_no_symlink "$(dirname "$LEDGER_PATH")"; then
		exit 1
	fi
	if ! ledger_assert_no_symlink "$LEDGER_PATH"; then
		exit 1
	fi
	# In-directory template — see write_fresh_ledger above for why a bare
	# `mktemp` would break the atomic-replace guarantee this path relies on.
	tmp_ledger="$(mktemp "$(dirname "$LEDGER_PATH")/.ledger.XXXXXX")"
	trap 'rm -f "$tmp_ledger"' EXIT
	# The filter itself lives in lib/ledger-promote.jq -- see that file's
	# header for why (r11/F9: it is the pending_claims/fixed_keys promotion
	# state machine, the most safety-critical logic in the ledger, and as an
	# inline single-quoted program every apostrophe in its comments had to be
	# escaped through a four-character shell dance). It is a pure function of
	# {this ledger, the twelve args below}; jq errors on an undefined
	# $variable, so dropping one is a hard failure, not a silent behaviour
	# change. Resolved through SCRIPT_DIR so it works in both plugin mirrors.
	jq \
		--argjson count "$COUNT" \
		--argjson structural "$STRUCTURAL" \
		--argjson local "$LOCAL" \
		--arg pass_type "$PASS_TYPE" \
		--argjson quarantine "$QUARANTINE" \
		--argjson unresolved "$UNRESOLVED" \
		--argjson cap "$CAP" \
		--argjson k "$K" \
		--argjson present_keys "$present_keys_json" \
		--argjson claimed_keys "$claimed_keys_json" \
		--argjson keys_active "$keys_active" \
		--argjson present_supplied "$present_supplied" \
		-f "$SCRIPT_DIR/ledger-promote.jq" \
		"$LEDGER_PATH" | {
		# An omitted input and a supplied empty file both serialize as [].
		# Preserve the distinction on rounds that could evaluate claims.
		if [[ "$keys_active" == true && "$present_supplied" == false && "$PASS_TYPE" == full && "$UNRESOLVED" -eq 0 ]]; then
			jq '.rounds[-1].present_supplied = false'
		else
			cat
		fi
	} >"$tmp_ledger"
	mv "$tmp_ledger" "$LEDGER_PATH"

	decision_from_ledger "$LEDGER_PATH" "$CAP" "$K"
	;;
*)
	echo "convergence-ledger: internal mode error: $MODE" >&2
	exit 2
	;;
esac
