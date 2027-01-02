#!/usr/bin/env bash
set -euo pipefail

# fan-out.sh — Worktree setup, agent spawning, monitoring, and cleanup
# Companion script for the /fan-out skill.

DEFAULT_MODEL="sonnet"
DEFAULT_EFFORT="medium"

usage() {
	cat <<'EOF'
Usage: fan-out.sh <command> [options]

Commands:
  tasks   --plan <path> [--plan-sha256 <hex>] <repo-root>
          Print one record per Implementation Checklist item as
          <task-id>\t<task-slug>\t<title>. Items are numbered 1-based in file
          order, counting both '- [ ]' and '- [x]' lines, so an ordinal does
          not move when a worker ticks a box mid-run. <path> must sit inside
          <repo-root> with no '..' component and no symlink below the root.
          With --plan-sha256 the plan's shasum -a 256 digest must match.
  setup   --plan <path> --task-id N --plan-sha256 <hex> <repo-root>
          Create branch + worktree for checklist task N. The slug is DERIVED
          here from the plan the caller pinned by digest, never spelled by the
          caller, so a task id can only ever name the task that ordinal
          actually holds in that exact plan revision.
  setup   <task-slug> <repo-root>    Create branch + worktree
          Test-only call shape: the slug is spelled on the command line, so it
          derives nothing and pins nothing. Refused unless
          FANOUT_TEST_LITERAL_SLUG=1 is set. The skill always uses the --plan
          form. <task-slug> must be <task-id>-<slug>: digits, then '-', then
          [a-z0-9-]; and already in slugify normal form (no '--', no leading
          or trailing '-', 50 characters or fewer). Anything slugify would
          rewrite is refused. The same two guards apply to the derived slug.
  inventory                                        List current-base task records at the repo root
  publish <slug> <expected-tip-oid>                 Publish one approved tip from the repo root
  merge   <slug> <expected-tip-oid>                 Merge one approved tip from the repo root
  primary-root                                     Print the main checkout for the state file
  spawn   <worktree-path> <prompt-file> <log-file> [--model MODEL] [--effort LEVEL] [--permission-mode auto|bypassPermissions]  Launch claude -p
  status  <state-file>                              Check agent PIDs
  cancel  <state-file> [task-id]                    Kill agent(s)
  cleanup [<state-file>]                            Remove worktrees and merged branches;
                                                    with no file, revisit run records only
  help                                              Show this message

Environment:
  FANOUT_MODEL=opus|sonnet|haiku   Override default model (sonnet)
  FANOUT_EFFORT=high|medium|low   Override default effort (medium)
  FANOUT_PERMISSION_MODE=auto|bypassPermissions   Override default permission mode (auto)
EOF
}

# `printf '%s\n'` and not `echo`: slugify's input is now plan-derived TITLE text,
# and bash's `echo` eats a leading `-n`/`-e`/`-E` as an option instead of
# printing it. A title such as `-e do the thing` would then slugify from the
# wrong bytes. printf takes its operand as data whatever it starts with. The
# output alphabet is unchanged.
slugify() {
	printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g' | sed 's/--*/-/g' | sed 's/^-//' | sed 's/-$//' | cut -c1-50 | sed 's/-$//'
}

# --- task identity: derive the slug, never accept one ----------------------
#
# WHY THIS EXISTS. The slug used to be derived by the MODEL and handed to this
# script, which meant the script could only check the slug's SHAPE, never its
# MEANING. A slug that passed every shape guard but named a different task than
# the one the user approved -- `7-delete-api` for approved task `7-add-api` --
# was accepted, and setup then force-removes any worktree already standing at
# the derived path. Task identity has to be executable, so the caller now names
# an ORDINAL in a plan revision it pins by digest, and the mapping from ordinal
# to slug is computed here from the plan's own bytes.
#
# ORDINALS COUNT BOTH BOX STATES on purpose. A worker ticking `- [ ]` to `- [x]`
# mid-run must not renumber the tasks still to be set up; numbering only the
# unticked lines would do exactly that.

# Print `<ordinal>\t<title>` for every checklist item in <plan-path>.
#
# The region is the one after a heading whose text contains `Implementation
# Checklist`, ending at the next heading of the same or a higher level (a `###`
# subsection inside a `##` checklist stays in the region; the next `##` ends
# it). Tabs inside a title are folded to spaces because the record itself is
# tab-separated.
fanout_checklist_lines() {
	awk '
    function heading_level(s,   i) {
      if (s !~ /^#+[ \t]/) return 0
      i = 0
      while (substr(s, i + 1, 1) == "#") i++
      return i
    }
    {
      hl = heading_level($0)
      if (!in_region) {
        if (hl > 0 && index($0, "Implementation Checklist") > 0) {
          in_region = 1
          level = hl
        }
        next
      }
      if (hl > 0 && hl <= level) exit
      if ($0 ~ /^[ \t]*- \[[ xX]\][ \t]+/) {
        n++
        title = $0
        sub(/\r$/, "", title)
        sub(/^[ \t]*- \[[ xX]\][ \t]+/, "", title)
        sub(/[ \t]+$/, "", title)
        gsub(/\t/, " ", title)
        printf "%d\t%s\n", n, title
      }
    }
  ' "$1"
}

# The ordinal and separator share the 50-character limit with the title.
fanout_task_slug() {
	local id="$1" budget title_slug
	budget=$((50 - ${#id} - 1))
	title_slug="$(slugify "$2")"
	title_slug="${title_slug:0:budget}"
	printf '%s-%s' "$id" "${title_slug%-}"
}

# Print `<task-id>\t<task-slug>\t<title>` for task <task-id> in <plan-path>.
# Returns non-zero (printing nothing) when the plan has no such ordinal.
#
# The title is UNTRUSTED plan text throughout: it is carried in shell variables
# and printf OPERANDS only, never spelled into a command line, never eval'd, and
# never used as a printf FORMAT.
fanout_task_record() {
	local plan="$1" want="$2" id title
	while IFS=$'\t' read -r id title; do
		[[ "$id" == "$want" ]] || continue
		printf '%s\t%s\t%s\n' "$id" "$(fanout_task_slug "$id" "$title")" "$title"
		return 0
	done < <(fanout_checklist_lines "$plan")
	return 1
}

# Digest a plan file the way `tasks --plan-sha256` and `setup --plan-sha256`
# both expect it. Called only AFTER the containment walk has passed.
fanout_plan_sha256() {
	shasum -a 256 "$1" | awk '{print $1}'
}

fanout_snapshot_plan() {
	local path="$1" expected="$2" actual
	plan_snapshot="$(mktemp)" || fanout_error "cannot create plan snapshot"
	trap 'rm -f -- "$plan_snapshot"' EXIT
	cat -- "$path" >"$plan_snapshot" || fanout_error "cannot read plan: $path"
	if [[ -n "$expected" ]]; then
		actual="$(fanout_plan_sha256 "$plan_snapshot")" || fanout_error "cannot hash plan: $path"
		[[ "$actual" == "$expected" ]] ||
			fanout_error "refusing plan (sha256 mismatch; the plan changed since it was read): $path"
	fi
}

# The ONE definition of an accepted task slug: <task-id>-<slug> -- digits, then
# '-', then [a-z0-9-]. Two call sites share it on purpose. cmd_setup validates
# the incoming slug against it, and fanout_worktree_is_ours applies it to the
# suffix of a worktree basename, so cleanup's ownership test can never be
# broader than the names setup is able to produce. Keeping one definition is
# what makes that equality checkable rather than a convention.
FANOUT_TASK_SLUG_RE='^[0-9]+-[a-z0-9-]+$'

# --- containment guard for the plan path -----------------------------------
# Refuses a path that is not lexically inside <repo-root>, that contains a
# '..' component, or that is reached through a symlink at any component
# strictly below <repo-root>.
#
# WHY A LOCAL WALK AND NOT review-gauntlet's lib/state-path-guard.sh: that file
# is the single owner of the `.gauntlet/` tree's policy and ships in THAT
# skill's lib/ directory, which fan-out does not carry; sourcing it across skill
# directories would make this skill's runtime depend on another skill's bundle
# layout. The question asked here is also the narrower one -- a fixed path under
# a repo root the caller already named -- so the walk is bounded at <repo-root>
# instead of at a discovered checkout boundary. Bounding there is also what
# keeps ordinary platform symlinks ABOVE the repo (macOS puts $TMPDIR under
# /var -> /private/var) from turning into a false refusal.
#
# WHY NOT scripts/lib/ EITHER: this repo does share bash helpers by copying
# scripts/lib/*.sh into each skill bundle through scripts/lib/bundle-map.sh.
# Routing this walk through that mechanism would add fan-out to the bundle map
# and to the mirror sync gate for the sake of one function that only fan-out
# calls, so it is deliberately deferred until a second skill needs a
# repo-root-bounded walk. Do not promote it before then.

# Normalise a path's spelling so every later test is spelling-independent:
# collapse '//' runs and '/./' components, and strip a trailing '/' or '/.'.
# `[[ -L "$p/" ]]` is always false and a '//' run makes `${p%/*}` strip an
# empty component instead of a real one, so the verdict must not depend on how
# the caller typed the path. A '.' component is likewise inert, and leaving it
# in place turned a repo root spelled `/a/./b` into a false refusal.
fanout_normalise_path() {
	local p="$1"
	while [[ "$p" == *//* ]]; do p="${p//\/\///}"; done
	while [[ "$p" == *"/./"* ]]; do p="${p//\/.\///}"; done
	while [[ "$p" == */. ]]; do
		p="${p%/.}"
		[[ -n "$p" ]] || p="/"
	done
	while [[ "$p" == */ && "$p" != "/" ]]; do p="${p%/}"; done
	printf '%s' "$p"
}

fanout_assert_inside_repo() {
	local path="$1" root="$2" label="$3"

	[[ "$path" == /* ]] || path="$PWD/$path"
	[[ "$root" == /* ]] || root="$PWD/$root"
	path="$(fanout_normalise_path "$path")"
	root="$(fanout_normalise_path "$root")"

	# Every check below is lexical, and lexical reasoning is unsound once '..' is
	# in play: `$root/link/../plan.md` with `link` a symlink names a file
	# beside link's TARGET, not a child of $root. Reject the shape.
	case "/$path/" in
	*/../*)
		echo "fan-out: refusing $label containing '..': $path" >&2
		return 1
		;;
	esac

	# Containment by prefix STRIP, not by pattern match: `[[ $path != "$root"/* ]]`
	# relies on the reader knowing the quoted operand is literal while the trailing
	# `/*` is a pattern. Stripping is unambiguous -- if removing "$root/" from the
	# front changes nothing, the prefix was not there -- and no byte of $root is
	# ever read as a glob metacharacter.
	if [[ "${path#"$root"/}" == "$path" ]]; then
		echo "fan-out: refusing $label outside the repo root $root: $path" >&2
		return 1
	fi

	local cur="$path" next
	while [[ "$cur" != "$root" && "$cur" != "/" ]]; do
		if [[ -L "$cur" ]]; then
			echo "fan-out: refusing $label reached through a symlink: $cur" >&2
			return 1
		fi
		next="${cur%/*}"
		[[ -n "$next" ]] || next="/"
		# Textual-progress backstop: on the normalised alphabet each step drops at
		# least one component, so this can only fire on a violated premise.
		[[ "$next" != "$cur" ]] || break
		cur="$next"
	done

	return 0
}

# Does <worktree> carry the name cmd_setup would have given it under <repo-root>?
# One half of cleanup's ownership test: before a path from `git worktree list`
# can be a removal target it must be one this script could itself have created
# -- absolute, no '..', a sibling of the repo root, and named
# `<repo-name>-fanout-<task-id>-<slug>`. The suffix is tested with
# $FANOUT_TASK_SLUG_RE, the same expression cmd_setup accepts a slug by, so the
# set of names cleanup will act on is exactly the set setup can create. A
# trailing `-fanout-*` glob was broader than that: it also matched an empty
# suffix (`<repo>-fanout-`) and arbitrary hand-made siblings such as
# `<repo>-fanout-private`, which setup never produces and cleanup must not
# remove. The other half is the branch namespace check at the call site; a path
# passing this alone is not a target. Both operands are expected in the same
# spelling (see fanout_canonical_worktree).
fanout_worktree_is_ours() {
	local wt="$1" root="$2" wt_base root_base suffix

	[[ "$wt" == /* ]] || return 1
	case "/$wt/" in
	*/../*) return 1 ;;
	esac
	wt="$(fanout_normalise_path "$wt")"
	root="$(fanout_normalise_path "$root")"
	[[ "$(dirname "$wt")" == "$(dirname "$root")" ]] || return 1
	wt_base="$(basename "$wt")"
	root_base="$(basename "$root")"
	[[ "$wt_base" == "$root_base-fanout-"* ]] || return 1
	suffix="${wt_base#"$root_base-fanout-"}"
	[[ "$suffix" =~ $FANOUT_TASK_SLUG_RE ]] || return 1
	return 0
}

# Spell a path the way every other spelling of the same directory spells it:
# physical form when it exists (a checkout reached through a symlinked parent --
# macOS puts $TMPDIR under /var -> /private/var -- is listed by git in physical
# form while the state file may name the symlinked one), normalised form when it
# does not. Only used to compare two paths for identity, never to open one.
fanout_canonical_path() {
	local p
	p="$(fanout_normalise_path "$1")"
	if [[ -d "$p" ]]; then
		(cd -P "$p" 2>/dev/null && pwd -P) || printf '%s' "$p"
	else
		printf '%s' "$p"
	fi
}

# Spell a WORKTREE path the way git spells it. Same purpose as
# fanout_canonical_path, but the physical resolution is taken on the PARENT and
# the basename re-appended, so the answer does not change when the worktree
# directory itself is missing -- which is exactly the case cleanup has to handle
# (a worktree deleted by hand is still listed by git, marked `prunable`). git
# prints physical paths, while the state file may name the same worktree through
# a symlinked parent, so both sides go through this before being compared.
fanout_canonical_worktree() {
	local p parent
	p="$(fanout_normalise_path "$1")"
	parent="$(fanout_canonical_path "$(dirname "$p")")"
	[[ "$parent" != "/" ]] || parent=""
	printf '%s/%s' "$parent" "$(basename "$p")"
}

# --- tasks: print the plan's checklist as <id>\t<slug>\t<title> ---
#
# The ONE place the ordinal-to-slug mapping is published. The skill calls this
# once per fan-out, shows the user those records, and then names ordinals from
# it -- so the identity the user approves and the identity `setup` re-derives
# come from the same function over the same bytes.
cmd_tasks() (
	local plan_path="" plan_sha="" repo_root=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--plan)
			if [[ $# -lt 2 ]]; then
				echo "fan-out: tasks --plan requires a value" >&2
				exit 1
			fi
			plan_path="$2"
			shift 2
			;;
		--plan-sha256)
			if [[ $# -lt 2 ]]; then
				echo "fan-out: tasks --plan-sha256 requires a value" >&2
				exit 1
			fi
			plan_sha="$2"
			shift 2
			;;
		-*)
			echo "fan-out: tasks: unknown option: $1" >&2
			exit 1
			;;
		*)
			if [[ -n "$repo_root" ]]; then
				echo "fan-out: tasks takes exactly one <repo-root>" >&2
				exit 1
			fi
			repo_root="$1"
			shift
			;;
		esac
	done

	if [[ -z "$plan_path" ]]; then
		echo "fan-out: tasks requires --plan <path> [--plan-sha256 <hex>] <repo-root>" >&2
		exit 1
	fi

	# Same repo-root discipline as cmd_setup, for the same reason: every guard
	# below reasons lexically about an absolute, '..'-free, normalised root.
	if [[ -z "$repo_root" || "$repo_root" != /* ]]; then
		echo "fan-out: refusing repo root (must be an absolute path): $repo_root" >&2
		exit 1
	fi
	case "/$repo_root/" in
	*/../*)
		echo "fan-out: refusing repo root (contains '..'): $repo_root" >&2
		exit 1
		;;
	esac
	repo_root="$(fanout_normalise_path "$repo_root")"

	fanout_assert_inside_repo "$plan_path" "$repo_root" "plan file" || exit 1

	if [[ ! -f "$plan_path" ]]; then
		echo "fan-out: missing plan file: $plan_path" >&2
		exit 1
	fi

	# Optional here and mandatory on `setup`: this call is what the caller uses to
	# LEARN the digest, so requiring one would be circular. `setup` is the call
	# that acts, and that one always pins.
	plan_snapshot=""
	fanout_snapshot_plan "$plan_path" "$plan_sha"

	local id title slug
	while IFS=$'\t' read -r id title; do
		[[ -n "$id" ]] || continue
		slug="$(fanout_task_slug "$id" "$title")"
		[[ "$slug" =~ $FANOUT_TASK_SLUG_RE ]] ||
			fanout_error "refusing task slug (must match ^[0-9]+-[a-z0-9-]+\$) derived for task $id of $plan_path"
		printf '%s\t%s\t%s\n' "$id" "$slug" "$title"
	done < <(fanout_checklist_lines "$plan_snapshot")
)

fanout_error() {
	printf 'fan-out: %s\n' "$1" >&2
	exit 1
}

fanout_base_is_valid() {
	[[ -n "$1" && "$1" != -* ]] && git check-ref-format "refs/heads/$1" >/dev/null 2>&1
}

fanout_base_digest() {
	printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
}

fanout_branch_for() {
	local base="$1" slug="$2" base_slug suffix=""
	base_slug="$(slugify "$base")"
	# Slugification can collapse distinct bases. A digit after a hyphen
	# can also make the base/task boundary ambiguous in the legacy name.
	if [[ "$base" != "$base_slug" || "$base" =~ -[0-9] ]]; then
		suffix="--$(fanout_base_digest "$base")" || return 1
	fi
	printf 'fanout/%s-%s%s' "$base_slug" "$slug" "$suffix"
}

fanout_path_for() {
	local suffix=""
	if [[ "$3" != main ]]; then
		suffix="--$(fanout_base_digest "$3")" || return 1
	fi
	printf '%s/%s-fanout-%s%s' "$(dirname "$1")" "$(basename "$1")" "$2" "$suffix"
}

fanout_common_dir() {
	git -C "$1" rev-parse --path-format=absolute --git-common-dir
}

fanout_records_dir() {
	local common
	common="$(fanout_common_dir "$1")" || return 1
	[[ "$common" == /* && ! -L "$common/skein-fanout" ]] || return 1
	printf '%s/skein-fanout' "$common"
}

fanout_write_record() {
	printf 'v=1\nslug=%s\nbase=%s\nbranch=%s\nworktree=%s\ntitle=%s\n' "$@"
}

fanout_require_git_floor() {
	local -r floor="2.36"
	local version pattern='^git version ([0-9]+)\.([0-9]+)([-.[:space:]]|$)'
	if ! version="$(git --version 2>/dev/null)" || [[ ! "$version" =~ $pattern ]]; then
		fanout_error "requires Git $floor or later (could not determine Git version)"
	fi
	local major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
	local floor_major="${floor%.*}" floor_minor="${floor#*.}"
	((10#$major > floor_major || (10#$major == floor_major && 10#$minor >= floor_minor))) ||
		fanout_error "requires Git $floor or later (found Git $major.$minor)"
}

fanout_primary_root() {
	local root="$1" entry common primary admin
	IFS= read -r -d '' entry < <(git -C "$root" worktree list --porcelain -z) &&
		[[ "$entry" == 'worktree '/* ]] || return 1
	primary="${entry#worktree }"
	common="$(fanout_common_dir "$root")" || return 1
	if [[ "$primary" -ef "$common" || "$primary" == "$common/"* ]]; then
		# With no core.worktree, --git-dir can report the caller's cwd.
		primary="$(git -C "$root" --git-dir="$common" rev-parse --show-toplevel 2>/dev/null)" || return 1
		admin="$(git -C "$primary" rev-parse --absolute-git-dir 2>/dev/null)" || return 1
		[[ "$admin" -ef "$common" ]] || return 1
	fi
	printf '%s\n' "$primary"
}

# Sets the caller's record_* locals. The fixed line order detects duplicate,
# missing and extra keys while allowing values to contain '='.
fanout_read_record() {
	local file="$1" primary="$2" raw key line value expected
	[[ -f "$file" && ! -L "$file" ]] || return 1
	# A successful NUL-delimited read means the file has a byte Bash would discard.
	if IFS= read -r -d '' raw <"$file"; then return 1; fi
	[[ "$raw" == *$'\n' ]] || return 1
	{
		if ! IFS= read -r line || [[ "$line" != v=1 ]]; then
			printf 'fan-out: unsupported run record version in %q (expected v=1)\n' "$file" >&2
			return 1
		fi
		for key in slug base branch worktree title; do
			IFS= read -r line || return 1
			[[ "$line" == "$key="* ]] || return 1
			value="${line#*=}"
			[[ -n "$value" && "$value" != *[[:cntrl:]]* ]] || return 1
			case "$key" in
			slug) record_slug="$value" ;;
			base) record_base="$value" ;;
			branch) record_branch="$value" ;;
			worktree) record_worktree="$value" ;;
			title) record_title="$value" ;;
			esac
		done
		if IFS= read -r line; then return 1; fi
	} <<<"${raw%$'\n'}"
	[[ "$record_slug" =~ $FANOUT_TASK_SLUG_RE && "$(slugify "$record_slug")" == "$record_slug" ]] &&
		fanout_base_is_valid "$record_base" &&
		[[ "${file##*/}" == "${record_branch#fanout/}.rec" &&
			"$record_branch" == "$(fanout_branch_for "$record_base" "$record_slug")" ]] || return 1
	expected="$(fanout_path_for "$primary" "$record_slug" "$record_base")" || return 1
	[[ "$record_worktree" == "$expected" ]]
}

fanout_checkout_root() {
	local top
	if ! top="$(git rev-parse --show-toplevel 2>/dev/null)" ||
		[[ -L .git || ! . -ef "$top" || "$(git rev-parse --is-inside-work-tree)" != true ]]; then
		fanout_error "run from the checkout root"
	fi
	# Derive sibling paths from Git's spelling even when cwd uses a case alias.
	printf '%s\n' "$top"
}

cmd_primary_root() {
	fanout_require_git_floor
	[[ $# -eq 0 ]] || fanout_error "primary-root takes no arguments"
	local root
	root="$(fanout_checkout_root)" || exit 1
	fanout_primary_root "$root" || fanout_error "primary-root: cannot locate main checkout"
}

cmd_inventory() {
	fanout_require_git_floor
	[[ $# -eq 0 ]] || fanout_error "inventory takes no arguments"
	local root primary records base file tip record_slug record_base record_branch record_worktree record_title
	root="$(fanout_checkout_root)" || exit 1
	primary="$(fanout_primary_root "$root")" || fanout_error "inventory: cannot locate main checkout"
	base="$(git branch --show-current)" || fanout_error "inventory: cannot read current branch"
	fanout_base_is_valid "$base" || fanout_error "inventory: check out a base branch"
	records="$(fanout_records_dir "$root")" || fanout_error "inventory: cannot resolve record directory"
	for file in "$records"/*.rec; do
		[[ -e "$file" || -L "$file" ]] || continue
		if ! fanout_read_record "$file" "$primary"; then
			printf 'Skipped %q (invalid run record)\n' "${file##*/}" >&2
		elif [[ "$record_base" != "$base" ]]; then
			printf 'Skipped %s (base %s)\n' "$record_slug" "$record_base" >&2
		elif ! tip="$(git rev-parse --verify --quiet "refs/heads/$record_branch")"; then
			printf 'Skipped %s (branch missing)\n' "$record_slug" >&2
		else
			printf '%s\t%s\t%s\t%s\t%s\n' "$record_slug" "$record_branch" "$record_worktree" "$tip" "$record_base"
		fi
	done
}

fanout_validate_task() {
	# Sets the caller's base, record_branch, record_worktree and record_title locals.
	local action="$1" slug="${2:-}" expected_tip_oid="${3:-}"
	[[ $# -eq 3 && -n "$slug" && -n "$expected_tip_oid" ]] ||
		fanout_error "$action requires <slug> <expected-tip-oid>"
	[[ "$slug" =~ $FANOUT_TASK_SLUG_RE && "$(slugify "$slug")" == "$slug" ]] ||
		fanout_error "$action: invalid slug"
	[[ "$expected_tip_oid" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] ||
		fanout_error "$action: invalid expected tip OID"

	local root primary records branch tip record_slug record_base
	root="$(fanout_checkout_root)" || exit 1
	primary="$(fanout_primary_root "$root")" || fanout_error "$action: cannot locate main checkout"
	base="$(git branch --show-current)" || fanout_error "$action: cannot read current branch"
	fanout_base_is_valid "$base" || fanout_error "$action: check out a base branch"
	records="$(fanout_records_dir "$root")" || fanout_error "$action: cannot resolve record directory"
	branch="$(fanout_branch_for "$base" "$slug")" || fanout_error "$action: cannot determine task branch"
	fanout_read_record "$records/${branch#fanout/}.rec" "$primary" ||
		fanout_error "$action: missing or invalid run record for $slug on base $base"
	[[ "$record_base" == "$base" && "$record_slug" == "$slug" ]] ||
		fanout_error "$action: run record does not match the current base and slug"
	tip="$(git rev-parse --verify --quiet "refs/heads/$record_branch")" ||
		fanout_error "$action: task branch is missing: $record_branch"
	[[ "$tip" == "$expected_tip_oid" ]] ||
		fanout_error "$action: task tip moved for $record_branch; expected $expected_tip_oid, found $tip. Refresh inventory and approval."
}

fanout_origin_push_url() {
	local url
	# Preserve trailing newlines until the single-value check has run.
	url="$(git remote get-url --push --all origin && printf '.')" ||
		fanout_error "publish: origin push URL lookup failed"
	[[ "$url" == *$'\n.' ]] || fanout_error "publish: expected exactly one origin push URL"
	url="${url%$'\n.'}"
	[[ -n "$url" && "$url" != *[[:cntrl:]]* ]] ||
		fanout_error "publish: expected exactly one origin push URL"
	printf '%s\n' "$url"
}

cmd_publish() {
	fanout_require_git_floor
	local base record_branch record_worktree record_title
	fanout_validate_task publish "$@"
	local expected_tip_oid="$2" origin_url current_url origin_repo report existing
	origin_url="$(fanout_origin_push_url)" || exit 1
	origin_repo="$(gh repo view --json url --jq '.url | sub("^https?://"; "")' -- "$origin_url")" ||
		fanout_error "publish: origin repository lookup failed"
	[[ -n "$origin_repo" && "$origin_repo" != *[[:cntrl:]]* ]] ||
		fanout_error "publish: empty or invalid origin repository"

	# Git resolves a named remote the same way as remote get-url --push;
	# using the expanded URL as the push operand would rewrite it again.
	current_url="$(fanout_origin_push_url)" || exit 1
	[[ "$current_url" == "$origin_url" ]] || fanout_error "publish: origin push URL changed after pinning the PR repository"
	git push --no-follow-tags --recurse-submodules=no -- origin "refs/heads/$base:refs/heads/$base" ||
		fanout_error "publish: base push failed for $base"
	current_url="$(fanout_origin_push_url)" || exit 1
	[[ "$current_url" == "$origin_url" ]] || fanout_error "publish: origin push URL changed after pinning the PR repository"
	git push --no-follow-tags --recurse-submodules=no -- origin "$expected_tip_oid:refs/heads/$record_branch" ||
		fanout_error "publish: task push failed for $record_branch"

	existing="$(gh pr list --repo "$origin_repo" --head "$record_branch" --state open --base "$base" \
		--json isCrossRepository --jq 'any(.[]; .isCrossRepository == false)')" ||
		fanout_error "publish: PR lookup failed for $record_branch"
	case "$existing" in
	true)
		printf '%s\talready-published\n' "$record_branch"
		return 0
		;;
	false) ;;
	*) fanout_error "publish: invalid PR lookup result for $record_branch" ;;
	esac

	local body_args
	report="$record_worktree/.fan-out-result.md"
	if [[ ! -L "$record_worktree" && -f "$report" && ! -L "$report" ]]; then
		body_args=(--body-file "$report")
	else
		printf 'Omitted the worker report because it is missing or unsafe.\n' >&2
		body_args=(--body 'Fan-out task report omitted.')
	fi
	gh pr create --repo "$origin_repo" --base "$base" --head "$record_branch" \
		--title "Fan-out: $record_title" "${body_args[@]}" ||
		fanout_error "publish: PR creation failed for $record_branch into $base"
	printf '%s\tpushed\n' "$record_branch"
}

cmd_merge() {
	fanout_require_git_floor
	local base record_branch record_worktree record_title dirty merge_head before after squash_msg
	fanout_validate_task merge "$@"
	dirty="$(git status --porcelain --untracked-files=no)" || fanout_error "merge: cannot check working tree"
	merge_head="$(git rev-parse --git-path MERGE_HEAD)" || fanout_error "merge: cannot locate MERGE_HEAD"
	if [[ -n "$dirty" || -e "$merge_head" || -L "$merge_head" ]]; then
		fanout_error "merge: requires a clean index and tracked working tree with no merge in progress"
	fi
	before="$(git rev-parse --verify HEAD)" || fanout_error "merge: cannot resolve HEAD"
	if git merge --quiet --no-squash --no-ff --commit -m "Merge fan-out task $1" -- "$2" &&
		[[ ! -e "$merge_head" && ! -L "$merge_head" ]] &&
		after="$(git rev-parse --verify HEAD)" && [[ "$after" != "$before" ]] &&
		git merge-base --is-ancestor "$2" "$after"; then
		printf '%s\tmerged\n' "$record_branch"
		return 0
	fi
	if [[ -e "$merge_head" || -L "$merge_head" ]]; then
		git merge --abort || fanout_error "merge: failed and could not abort for $record_branch"
		fanout_error "merge: failed for $record_branch; merge aborted"
	fi
	# A squash can leave staged changes without MERGE_HEAD.
	if [[ "${after:-}" == "$before" ]] &&
		squash_msg="$(git rev-parse --git-path SQUASH_MSG)" && [[ -f "$squash_msg" ]]; then
		git reset --merge "$before" || fanout_error "merge: could not clear staged squash for $record_branch"
	fi
	fanout_error "merge: no verified merge commit for $record_branch"
}

# --- setup: create branch + worktree ---
cmd_setup() (
	fanout_require_git_floor
	local base_branch title

	# Two call shapes: the derived `--plan <path> --task-id N --plan-sha256 <hex>
	# <repo-root>` form the skill uses, where the caller names an ordinal and the
	# slug is computed here; and the positional `<task-slug> <repo-root>` form,
	# kept for the guard tests that drive the slug regex and fixed-point branches
	# directly.
	local task_slug="" repo_root=""
	local plan_path="" task_id="" plan_sha="" derived=0
	if [[ "${1:-}" == "--plan" ]]; then
		derived=1
		while [[ $# -gt 0 ]]; do
			case "$1" in
			--plan)
				if [[ $# -lt 2 ]]; then
					echo "fan-out: setup --plan requires a value" >&2
					exit 1
				fi
				plan_path="$2"
				shift 2
				;;
			--task-id)
				if [[ $# -lt 2 ]]; then
					echo "fan-out: setup --task-id requires a value" >&2
					exit 1
				fi
				task_id="$2"
				shift 2
				;;
			--plan-sha256)
				if [[ $# -lt 2 ]]; then
					echo "fan-out: setup --plan-sha256 requires a value" >&2
					exit 1
				fi
				plan_sha="$2"
				shift 2
				;;
			-*)
				echo "fan-out: setup: unknown option: $1" >&2
				exit 1
				;;
			*)
				if [[ -n "$repo_root" ]]; then
					echo "fan-out: setup takes exactly one <repo-root>" >&2
					exit 1
				fi
				repo_root="$1"
				shift
				;;
			esac
		done
		# All three are mandatory together: the digest is what makes the ordinal
		# mean anything, so an unpinned --plan is not a lesser form of this call, it
		# is the vulnerability this call shape exists to close.
		if [[ -z "$plan_path" || -z "$task_id" || -z "$plan_sha" ]]; then
			echo "fan-out: setup --plan requires --plan <path> --task-id N --plan-sha256 <hex> <repo-root>" >&2
			exit 1
		fi
	else
		# The positional form spells the slug on the command line, which is exactly
		# what the derived form exists to prevent. It stays only so the guard tests
		# can drive the regex and fixed-point branches directly, and it is refused
		# unless the caller opts in with FANOUT_TEST_LITERAL_SLUG=1.
		if [[ "${FANOUT_TEST_LITERAL_SLUG:-}" != "1" ]]; then
			echo "fan-out: refusing positional slug form (test-only; set FANOUT_TEST_LITERAL_SLUG=1). The skill uses: setup --plan <path> --task-id N --plan-sha256 <hex> <repo-root>" >&2
			exit 1
		fi
		[[ $# -eq 2 ]] || fanout_error "setup requires <task-slug> <repo-root>"
		task_slug="$1"
		repo_root="$2"
		title="$task_slug"
	fi

	# NORMALISE repo_root ONCE, and reason about that single value everywhere
	# below. Every guard in this file normalises before judging, so if
	# `basename`, `dirname` and `git -C` kept the caller's raw spelling the
	# script would build a path the guards never looked at: `<repo>/.` has
	# basename `.` and dirname `<repo>`, which puts the worktree INSIDE the
	# checkout while the guards reason about the sibling -- and cleanup, which
	# does normalise, then refuses to remove it. Refuse the two shapes cleanup
	# refuses, for the same reason it does: a relative path is meaningless once
	# `git -C` has changed directory, and lexical reasoning is unsound with '..'
	# in play.
	#
	# Deliberately LEXICAL only -- no `cd -P`/`pwd -P`. Resolving to the physical
	# path here would spell the root differently from the slug file the caller
	# names through the same symlinked parent (macOS puts $TMPDIR under
	# /var -> /private/var), and `fanout_assert_inside_repo` would then reject a
	# containment that holds. Identity comparisons that DO need the physical form
	# use `fanout_canonical_path` at the point of comparison instead.
	if [[ -z "$repo_root" || "$repo_root" != /* ]]; then
		echo "fan-out: refusing repo root (must be an absolute path): $repo_root" >&2
		exit 1
	fi
	case "/$repo_root/" in
	*/../*)
		echo "fan-out: refusing repo root (contains '..'): $repo_root" >&2
		exit 1
		;;
	esac
	repo_root="$(fanout_normalise_path "$repo_root")"

	if [[ "$derived" -eq 1 ]]; then
		# A BARE POSITIVE INTEGER and nothing else. This value is compared against
		# awk's own ordinal, which is printed with %d, so anything that is not the
		# same spelling of the same number (`07`, `1 `, `+1`, `1e0`) could only ever
		# fail to match -- refusing it outright says so, instead of reporting the
		# task as absent from the plan.
		if [[ ! "$task_id" =~ ^[1-9][0-9]*$ ]]; then
			echo "fan-out: refusing task id (must be a positive integer): $task_id" >&2
			exit 1
		fi

		# Contain the plan path before reading it, for the same reason the slug
		# transport used to be contained: the path is caller-supplied, and a `..`
		# component or a symlinked directory below the root would let a call name a
		# "plan" outside the checkout the digest was computed against.
		fanout_assert_inside_repo "$plan_path" "$repo_root" "plan file" || exit 1

		if [[ ! -f "$plan_path" ]]; then
			echo "fan-out: missing plan file: $plan_path" >&2
			exit 1
		fi

		plan_snapshot=""
		fanout_snapshot_plan "$plan_path" "$plan_sha"
		local record
		if ! record="$(fanout_task_record "$plan_snapshot" "$task_id")"; then
			echo "fan-out: no task $task_id in the plan's Implementation Checklist: $plan_path" >&2
			exit 1
		fi
		IFS=$'\t' read -r task_id task_slug title <<<"$record"
	fi

	# Fail closed on any slug that is not <task-id>-<lowercase-slug>. In the
	# derived form this is a backstop rather than the primary boundary -- slugify
	# already emits only [a-z0-9-] -- and it is what catches a title that
	# slugifies to nothing (`- [ ] ???` would derive `7-`, which has an empty
	# suffix and must not become a branch).
	#
	# Echoing the value is safe on both paths: the positional form's value came
	# from the caller's own argv, and the derived form's came out of slugify, so
	# its alphabet is already [0-9a-z-].
	if [[ ! "$task_slug" =~ $FANOUT_TASK_SLUG_RE ]]; then
		if [[ "$derived" -eq 1 ]]; then
			echo "fan-out: refusing task slug (must match ^[0-9]+-[a-z0-9-]+\$) derived for task $task_id of $plan_path: $task_slug" >&2
		else
			echo "fan-out: refusing task slug (must match ^[0-9]+-[a-z0-9-]+\$): $task_slug" >&2
		fi
		exit 1
	fi

	# The regex alone is not enough: slugify() collapses runs of '-', strips edge
	# hyphens and truncates to 50 chars, so two distinct slugs that pass the regex
	# (1-foo--bar and 1-foo-bar) can still map to one branch and one worktree.
	# Require the slug to be a slugify fixed point, so the value the caller passed
	# is literally the value used for the branch and the worktree path.
	local slug
	slug="$(slugify "$task_slug")"
	if [[ "$slug" != "$task_slug" ]]; then
		echo "fan-out: refusing task slug (would be rewritten by slugify to '$slug'): $task_slug" >&2
		exit 1
	fi

	repo_root="$(cd -P -- "$repo_root" && fanout_checkout_root)" || fanout_error "setup: use the checkout root"
	base_branch="$(git -C "$repo_root" branch --show-current)" || fanout_error "setup: cannot read current branch"
	fanout_base_is_valid "$base_branch" || fanout_error "setup: refusing base branch: $base_branch"
	local branch_name worktree_path records primary
	branch_name="$(fanout_branch_for "$base_branch" "$slug")" || fanout_error "setup: cannot determine task branch"
	primary="$(fanout_primary_root "$repo_root")" || fanout_error "setup: cannot locate main checkout"
	worktree_path="$(fanout_path_for "$primary" "$slug" "$base_branch")" || fanout_error "setup: cannot determine worktree path"
	[[ "$worktree_path" != *[[:cntrl:]]* && -n "$title" && "$title" != *[[:cntrl:]]* ]] ||
		fanout_error "setup: invalid worktree path or task title"
	records="$(fanout_records_dir "$repo_root")" || fanout_error "setup: cannot resolve record directory"
	mkdir -p -- "$records" || fanout_error "setup: cannot create record directory"
	local target="$records/${branch_name#fanout/}.rec"
	if [[ -L "$target" || (-e "$target" && ! -f "$target") ]]; then
		fanout_error "setup: unsafe run record: $target"
	fi

	# The shipped worker path used the launcher's name and no base digest.
	local registered legacy
	legacy="$(fanout_path_for "$repo_root" "$slug" main)"
	registered="$(git -C "$repo_root" branch --list --format='%(worktreepath)' -- "$branch_name")" ||
		fanout_error "setup: cannot verify existing worker for $branch_name"

	local tmp
	tmp="$(mktemp "$records/.record.XXXXXX")" || fanout_error "setup: cannot create temporary record"
	if ! fanout_write_record \
		"$slug" "$base_branch" "$branch_name" "$worktree_path" "$title" >"$tmp"; then
		rm -f -- "$tmp"
		fanout_error "setup: cannot write temporary record"
	fi

	if [[ "$registered" == "$worktree_path" || "$registered" == "$legacy" ]]; then
		echo "WARNING: Removing existing worktree at $registered" >&2
		git -C "$repo_root" worktree remove "$registered" --force 2>/dev/null || true
	fi

	# Resolve the base through its full ref so same-named tags cannot shadow it.
	local base_ref="refs/heads/$base_branch"
	local old_tip unmerged_count
	if old_tip="$(git -C "$repo_root" rev-parse --verify --quiet "refs/heads/$branch_name")" &&
		unmerged_count="$(git -C "$repo_root" rev-list --count "$base_ref..$old_tip")" &&
		[[ "$unmerged_count" -gt 0 ]]; then
		printf 'warning: resetting existing branch %s with %s unmerged commit(s); old tip %s\n' \
			"$branch_name" "$unmerged_count" "$old_tip" >&2
	fi
	if ! git -C "$repo_root" worktree add -q -B "$branch_name" "$worktree_path" "$base_ref"; then
		rm -f -- "$tmp"
		fanout_error "setup: worktree creation failed for $branch_name"
	fi
	if ! mv -f -- "$tmp" "$target"; then
		rm -f -- "$tmp"
		fanout_error "setup: cannot write run record: $target"
	fi

	echo "$worktree_path"
)

# --- spawn: launch claude agent in background ---
cmd_spawn() {
	local worktree_path="$1"
	local prompt_file="$2"
	local log_file="$3"
	local model="${FANOUT_MODEL:-$DEFAULT_MODEL}"
	local effort="${FANOUT_EFFORT:-$DEFAULT_EFFORT}"
	local permission_mode="${FANOUT_PERMISSION_MODE:-auto}"

	# A flag that is dropped here could start a worker without its checks, so an
	# argument that is not understood is an error.
	shift 3
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--model=* | --effort=* | --permission-mode=*)
			set -- "${1%%=*}" "${1#*=}" "${@:2}"
			;;
		--model)
			if [[ $# -lt 2 ]]; then
				echo "ERROR: --model requires a value" >&2
				return 1
			fi
			model="$2"
			shift 2
			;;
		--effort)
			if [[ $# -lt 2 ]]; then
				echo "ERROR: --effort requires a value" >&2
				return 1
			fi
			effort="$2"
			shift 2
			;;
		--permission-mode)
			if [[ $# -lt 2 ]]; then
				echo "ERROR: --permission-mode requires a value" >&2
				return 1
			fi
			permission_mode="$2"
			shift 2
			;;
		*)
			echo "ERROR: unknown spawn argument: $1" >&2
			return 1
			;;
		esac
	done

	if [[ ! -d "$worktree_path" ]]; then
		echo "ERROR: Worktree does not exist: $worktree_path" >&2
		return 1
	fi

	if [[ ! -f "$prompt_file" ]]; then
		echo "ERROR: Prompt file does not exist: $prompt_file" >&2
		return 1
	fi

	# A worker has nobody to ask, so only these two modes can finish a task. Never
	# fall back from auto to bypass: removing the checks is the user's choice.
	case "$permission_mode" in
	auto)
		if ! command_supports_auto_mode claude; then
			echo "ERROR: this Claude Code version has no auto permission mode. Update it, or pass --permission-mode bypassPermissions to run workers with no permission checks." >&2
			return 1
		fi
		local started_mode
		started_mode="$(session_permission_mode "$worktree_path" "$model")"
		if [[ -z "$started_mode" ]]; then
			echo "WARNING: could not confirm that auto mode is available; check the worker's log for denied actions." >&2
		elif [[ "$started_mode" != auto ]]; then
			echo "ERROR: Claude Code started in '$started_mode' mode instead of auto, so a worker would be denied most actions. Your settings, organization or model ($model) may not allow auto mode. Pass --permission-mode bypassPermissions to run workers with no permission checks." >&2
			return 1
		fi
		;;
	bypassPermissions) ;;
	*)
		echo "ERROR: --permission-mode must be auto or bypassPermissions, got: $permission_mode" >&2
		return 1
		;;
	esac

	local -a cmd_args
	cmd_args=(claude -p "$(cat "$prompt_file")" --permission-mode "$permission_mode" --model "$model")
	if [[ -n "$effort" ]]; then
		if command_supports_effort claude; then
			cmd_args+=(--effort "$effort")
		else
			echo "WARNING: --effort '$effort' requested but the resolved Claude command 'claude' does not advertise --effort; effort intent NOT applied." >&2
		fi
	fi

	# A rerun must not show the previous attempt's report as its own.
	rm -f -- "$worktree_path/.fan-out-result.md"

	# Launch claude in the worktree directory.
	# Unset CLAUDECODE to allow spawning from within a Claude Code session.
	# exec replaces the subshell so $! is the claude process PID (not a wrapper),
	# which lets cancel verify the process identity before sending SIGTERM.
	(
		cd "$worktree_path"
		unset CLAUDECODE
		exec "${cmd_args[@]}" >"$log_file" 2>&1
	) &

	local pid=$!
	echo "Worker $pid permission mode: $permission_mode" >&2
	echo "$pid"
}

# The mode a session really gets when it asks for auto, or nothing if unknown.
# `claude --help` lists auto also where settings, the organization or the model
# forbid it. The first event of a session names the mode, before any model
# answer, so the session is stopped as soon as that event is written.
session_permission_mode() {
	local worktree_path="$1" model="$2" events pid mode="" tries=0
	events="$(mktemp "${TMPDIR:-/tmp}/fanout-mode.XXXXXX")" || return 0
	(
		cd "$worktree_path"
		unset CLAUDECODE
		# No hooks, MCP servers or saved session: the worker runs those itself, and
		# this session is stopped midway.
		exec claude -p "Reply with OK." --permission-mode auto --model "$model" \
			--settings '{"disableAllHooks":true}' --strict-mcp-config --no-session-persistence \
			--output-format stream-json --verbose </dev/null >"$events" 2>/dev/null
	) &
	pid=$!
	while ((++tries <= 150)); do
		mode="$(sed -n 's/.*"subtype":"init".*"permissionMode":"\([A-Za-z]*\)".*/\1/p' "$events" | head -n 1)"
		[[ -z "$mode" ]] || break
		kill -0 "$pid" 2>/dev/null || {
			# It may have written the event just before it ended.
			mode="$(sed -n 's/.*"subtype":"init".*"permissionMode":"\([A-Za-z]*\)".*/\1/p' "$events" | head -n 1)"
			break
		}
		sleep 0.2
	done
	kill "$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
	rm -f -- "$events"
	printf '%s\n' "$mode"
}

command_supports_effort() {
	local cmd="$1"
	"$cmd" --help 2>/dev/null | grep -q -- '--effort'
}

command_supports_auto_mode() {
	local cmd="$1" help
	help="$("$cmd" --help 2>/dev/null | tr -s '[:space:]' ' ')" || return 1
	# Plain patterns, not =~: bash 3.2 and 5 read a quoted regular expression
	# in different ways.
	[[ "$help" == *"--permission-mode <mode>"* ]] || return 1
	help="${help#*"--permission-mode <mode>"}"
	[[ "${help%%")"*}" == *'"auto"'* ]]
}

# --- status: check agent PIDs from state file ---
cmd_status() {
	local state_file="$1"

	if [[ ! -f "$state_file" ]]; then
		echo "No state file found at $state_file" >&2
		return 1
	fi

	# Read agents array from JSON state file (pass path via sys.argv to avoid injection)
	local agent_count
	agent_count=$(
		python3 - "$state_file" <<'PYEOF'
import json, os, sys

with open(sys.argv[1]) as f:
    state = json.load(f)
agents = state.get('agents', [])
print(len(agents))
for a in agents:
    pid = a.get('pid', 0)
    task_id = a.get('task_id', '?')
    task_name = a.get('task_name', 'unknown')
    branch = a.get('branch', 'unknown')
    worktree = a.get('worktree', 'unknown')
    log_file = a.get('log_file', 'unknown')
    if pid <= 0:
        status = 'INVALID_PID'
    else:
        try:
            os.kill(pid, 0)
            status = 'RUNNING'
        except (ProcessLookupError, PermissionError):
            status = 'FINISHED'
        except Exception:
            status = 'UNKNOWN'
    print(f'{task_id}|{task_name}|{branch}|{worktree}|{log_file}|{pid}|{status}')
PYEOF
	)

	# Parse output
	local count
	count=$(echo "$agent_count" | head -1)
	echo ""
	echo "Fan-out status: $count agent(s)"
	echo "==============================="
	echo ""

	echo "$agent_count" | tail -n +2 | while IFS='|' read -r tid tname tbranch tworktree tlog tpid tstatus; do
		echo "Agent $tid: $tname"
		echo "  Branch:   $tbranch"
		echo "  Worktree: $tworktree"
		echo "  Log:      $tlog"
		echo "  PID:      $tpid"
		echo "  Status:   $tstatus"

		# Check for result file
		if [[ -f "$tworktree/.fan-out-result.md" ]]; then
			echo "  Result:   .fan-out-result.md found"
		fi
		echo ""
	done
}

# --- cancel: kill agent(s) ---
cmd_cancel() {
	local state_file="$1"
	local target_id="${2:-all}"

	if [[ ! -f "$state_file" ]]; then
		echo "No state file found at $state_file" >&2
		return 1
	fi

	python3 - "$state_file" "$target_id" <<'PYEOF'
import json, os, signal, subprocess, sys

with open(sys.argv[1]) as f:
    state = json.load(f)

target = sys.argv[2]
killed = 0

def is_claude_process(pid):
    """Verify PID is still a claude process (not a reused PID)."""
    try:
        result = subprocess.run(
            ['ps', '-p', str(pid), '-o', 'args='],
            capture_output=True, text=True, timeout=5
        )
        return result.returncode == 0 and 'claude' in result.stdout
    except Exception:
        return False

for agent in state.get('agents', []):
    tid = str(agent.get('task_id', ''))
    pid = agent.get('pid', 0)
    name = agent.get('task_name', 'unknown')

    if target != 'all' and tid != target:
        continue

    if pid <= 0:
        print(f'Agent {tid} ({name}) has invalid PID {pid} — skipping')
        continue

    if not is_claude_process(pid):
        print(f'Agent {tid} ({name}) PID {pid} is no longer a claude process — skipping')
        continue

    try:
        os.kill(pid, signal.SIGTERM)
        print(f'Killed agent {tid} ({name}) PID {pid}')
        killed += 1
    except ProcessLookupError:
        print(f'Agent {tid} ({name}) PID {pid} already finished')
    except PermissionError:
        print(f'Cannot kill agent {tid} PID {pid} - permission denied')

if killed == 0 and target == 'all':
    print('No running agents to cancel')
elif target != 'all' and killed == 0:
    print(f'Agent {target} not found or already finished')
PYEOF
}

fanout_rebase_is_clear() {
	local common="$1" ref="$2" head name kind expected branch="${2#refs/heads/}"
	# A paused operation can detach HEAD while retaining a return branch.
	for head in "$common"/{,worktrees/*/}{rebase-{merge,apply}/head-name,BISECT_START}; do
		[[ -e "$head" || -L "$head" ]] || continue
		case "$head" in
		*/BISECT_START) kind=bisect expected="$branch" ;;
		*) kind=rebase expected="$ref" ;;
		esac
		if [[ ! -f "$head" ]] || ! IFS= read -r name <"$head"; then
			printf '  Keeping branch %s: cannot read %s state at %s\n' "$branch" "$kind" "$head" >&2
			return 1
		fi
		if [[ "$name" == "$expected" ]]; then
			printf '  Keeping branch %s: %s in progress at %s\n' "$branch" "$kind" "$head" >&2
			return 1
		fi
	done
	return 0
}

fanout_cleanup_branches() (
	local root="$1" primary="$2" common records file branch ref base_ref tip checkout rc
	local record_slug record_base record_branch record_worktree record_title
	records="$(fanout_records_dir "$root")" || fanout_error "cleanup: cannot resolve record directory"
	common="$(fanout_common_dir "$root")" || fanout_error "cleanup: cannot locate Git common directory"
	shopt -s dotglob
	for file in "$records"/*.rec; do
		[[ -e "$file" || -L "$file" ]] || continue
		if ! fanout_read_record "$file" "$primary"; then
			if [[ -d "$file" && ! -L "$file" ]]; then
				printf 'Skipped %q (invalid run record); remove manually with: rm -ri -- %q\n' "${file##*/}" "$file" >&2
			else
				printf 'Skipped %q (invalid run record); remove manually with: rm -f -- %q\n' "${file##*/}" "$file" >&2
			fi
			continue
		fi
		branch="$record_branch"
		ref="refs/heads/$branch"
		if git -C "$root" show-ref --verify --quiet "$ref"; then
			tip="$(git -C "$root" rev-parse --verify --quiet "$ref")" || continue
		else
			rc=$?
			if [[ "$rc" -eq 1 ]]; then
				rm -f -- "$file"
				printf 'Removed orphan run record for %s (branch missing)\n' "$record_slug" >&2
			else
				printf 'Skipped %s (cannot verify branch)\n' "$record_slug" >&2
			fi
			continue
		fi
		base_ref="refs/heads/$record_base"
		if ! git -C "$root" show-ref --verify --quiet "$base_ref"; then
			echo "  Keeping branch $branch: cannot verify recorded base $base_ref" >&2
			continue
		fi
		if ! git -C "$root" merge-base --is-ancestor "$tip" "$base_ref"; then
			echo "  Keeping branch $branch: its tip is not known to be merged into $base_ref" >&2
			continue
		fi
		# update-ref locks the ref but does not check registered worktrees.
		if ! checkout="$(git -C "$root" branch --list --format='%(worktreepath)' -- "$branch")" ||
			[[ -n "$checkout" ]]; then
			echo "  Keeping branch $branch: could not verify it is free of worktrees" >&2
			continue
		fi
		fanout_rebase_is_clear "$common" "$ref" || continue
		if git -C "$root" update-ref --no-deref -d "$ref" "$tip"; then
			echo "Removed branch: $branch"
			git -C "$root" config --local --remove-section "branch.$branch" 2>/dev/null || true
			if fanout_read_record "$file" "$primary" && [[ "$record_branch" == "$branch" ]]; then
				rm -f -- "$file"
			fi
		else
			echo "  Branch $branch could not be removed" >&2
		fi
	done
)

# --- cleanup: remove worktrees and branches ---
cmd_cleanup() {
	fanout_require_git_floor
	[[ $# -le 1 ]] || fanout_error "cleanup takes at most one state file"
	if [[ $# -eq 0 ]]; then
		local root primary
		root="$(fanout_checkout_root)" || exit 1
		primary="$(fanout_primary_root "$root")" || fanout_error "cleanup: cannot locate main checkout"
		if [[ -e .fan-out-state.json || -L .fan-out-state.json ]]; then
			fanout_error "cleanup: pass .fan-out-state.json while fan-out state exists"
		fi
		fanout_cleanup_branches "$root" "$primary"
		return
	fi
	local state_file="$1"

	if [[ ! -f "$state_file" ]]; then
		echo "No state file found at $state_file" >&2
		return 1
	fi

	local state_data repo_root still_running named_worktrees
	# Check PIDs and authorize paths from the same state snapshot.
	state_data="$(
		python3 - "$state_file" <<'PYEOF'
import json, os, sys

with open(sys.argv[1]) as f:
    state = json.load(f)
root = state.get('repo_root', '')
if not isinstance(root, str) or any(ord(c) < 32 for c in root):
    sys.exit('fan-out: invalid repo_root in cleanup state')

running = 0
paths = []
for agent in state.get('agents', []):
    pid = agent.get('pid', 0)
    if pid > 0:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            pass
        except PermissionError:
            running += 1
        else:
            running += 1
    path = agent.get('worktree')
    if isinstance(path, str) and path.startswith('/') and not any(ord(c) < 32 for c in path):
        paths.append(path)

print(root)
print(running)
print('\n'.join(paths))
PYEOF
	)" || fanout_error "cleanup: cannot read run state"
	{
		IFS= read -r repo_root
		IFS= read -r still_running
		named_worktrees="$(cat)"
	} <<<"$state_data"

	if [[ -z "$repo_root" || "$repo_root" != /* ]]; then
		echo "fan-out: refusing repo_root from state file (must be an absolute path): $repo_root" >&2
		exit 1
	fi
	case "/$repo_root/" in
	*/../*)
		echo "fan-out: refusing repo_root from state file (contains '..'): $repo_root" >&2
		exit 1
		;;
	esac

	local root primary records
	root="$(fanout_checkout_root)" || exit 1
	primary="$(fanout_primary_root "$root")" || fanout_error "cleanup: cannot locate main checkout"
	[[ "$repo_root" -ef "$primary" ]] ||
		fanout_error "refusing repo_root from state file: $repo_root does not match the main checkout $primary"

	if [[ "$still_running" -gt 0 ]]; then
		echo "WARNING: $still_running agent(s) still running. Cancel them first with:" >&2
		echo "  fan-out.sh cancel $state_file" >&2
		return 1
	fi

	local current_base
	current_base="$(git -C "$root" branch --show-current)" || fanout_error "cleanup: cannot read current branch"
	fanout_base_is_valid "$current_base" || fanout_error "cleanup: check out the run's base branch"
	records="$(fanout_records_dir "$root")" || fanout_error "cleanup: cannot resolve record directory"

	local named named_canon named_paths=""
	while IFS= read -r named; do
		[[ -n "$named" ]] || continue
		named_paths+="$(fanout_canonical_worktree "$named")"$'\n'
	done <<<"$named_worktrees"

	# Read registrations before pruning, including workers missing on disk.
	local owned_map
	owned_map="$(git -C "$root" worktree list --porcelain |
		awk '
      /^worktree / { wt = substr($0, 10) }
      /^branch /   { if (wt != "") print wt "\t" substr($0, 8) }
      /^$/         { wt = "" }
    ')"

	local owned="" owned_canon="" map_path map_ref map_canon
	local record_slug record_base record_branch record_worktree record_title
	while IFS=$'\t' read -r map_path map_ref; do
		[[ -n "$map_path" && "$map_ref" == refs/heads/fanout/* ]] || continue
		map_canon="$(fanout_canonical_worktree "$map_path")"
		fanout_worktree_is_ours "$map_canon" "$primary" || continue
		case $'\n'"$named_paths" in
		*$'\n'"$map_canon"$'\n'*) ;;
		*)
			printf '  Keeping worktree %s: absent from this run state\n' "$map_path" >&2
			continue
			;;
		esac
		if ! fanout_read_record "$records/${map_ref#refs/heads/fanout/}.rec" "$primary" ||
			[[ "$record_base" != "$current_base" || "$record_worktree" != "$map_canon" ]]; then
			printf '  Keeping worktree %s: no matching record for current base %s\n' "$map_path" "$current_base" >&2
			continue
		fi
		owned+="$map_path"$'\n'
		owned_canon+="$map_canon"$'\n'
	done <<<"$owned_map"

	while IFS= read -r named; do
		[[ -n "$named" ]] || continue
		named_canon="$(fanout_canonical_worktree "$named")"
		case $'\n'"$owned_canon" in
		*$'\n'"$named_canon"$'\n'*) continue ;;
		esac
		echo "WARNING: state file names a worktree git does not attribute to fan-out; left alone: $named" >&2
	done <<<"$named_worktrees"

	# Drop stale registrations before checking whether branches are checked out.
	git -C "$root" worktree prune 2>/dev/null || true

	local worktree
	while IFS= read -r worktree; do
		if [[ -d "$worktree" ]]; then
			echo "Removing worktree: $worktree"
			git -C "$root" worktree remove "$worktree" --force 2>/dev/null || true
		fi
	done <<<"$owned"
	fanout_cleanup_branches "$root" "$primary"

	# Prune worktree references
	git -C "$root" worktree prune 2>/dev/null || true

	# Remove state file
	rm -f "$state_file"
	echo "Cleanup complete. State file removed."
}

# --- main ---
cmd="${1:-help}"
shift || true

case "$cmd" in
tasks) cmd_tasks "$@" ;;
setup) cmd_setup "$@" ;;
inventory) cmd_inventory "$@" ;;
publish) cmd_publish "$@" ;;
merge) cmd_merge "$@" ;;
primary-root) cmd_primary_root "$@" ;;
spawn) cmd_spawn "$@" ;;
status) cmd_status "$@" ;;
cancel) cmd_cancel "$@" ;;
cleanup) cmd_cleanup "$@" ;;
help | -h | --help) usage ;;
*)
	echo "Unknown command: $cmd" >&2
	usage
	exit 1
	;;
esac
