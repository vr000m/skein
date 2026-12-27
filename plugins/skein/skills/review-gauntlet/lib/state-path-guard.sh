#!/usr/bin/env bash
# state-path-guard.sh — THE containment policy for every path the
# review-gauntlet skill writes into its own state tree (`.gauntlet/`, and any
# sibling repo-rooted location a gate is pointed at).
#
# Lives in review-gauntlet's lib/ dir in BOTH plugin mirrors, byte-identical
# (GAUNTLET_LIB_PARITY_FILES in tests/parity/test-applier-bundle-parity.sh).
# It has no harness-specific anchor to resolve — it is sourced by its siblings
# through `${BASH_SOURCE[0]%/*}`-style directory resolution, never through a
# plugin-root substitution — so both copies are the same file and stay that
# way.
#
# Source this file; it does not run on its own (no top-level side effects).
# Never uses `exit` — only `return` — since it runs inside the caller's shell.
#
# Provides:
#   gauntlet_assert_no_symlink <path> <label>
#     0 when <path> is safe to create/write, 1 with a diagnostic on stderr
#     otherwise. <label> prefixes the diagnostic so each caller keeps its own
#     wording (`convergence-ledger: …`, `gate_run_bounded: …`, `run-gate: …`).
#     The caller decides what to do with a refusal; this function never exits.
#   gauntlet_path_is_untracked <path> [<checkout-root>]
#     The one scrubbed-Git trackedness query for `.gauntlet/` state, so no
#     caller keeps a hand-written copy that can drift. Exit 0 untracked, 1 tracked, 2 indeterminate, 3 outside
#     <checkout-root> (only when a root is named). See the function.
#   gauntlet_state_path_writable <path> <label> [file|directory] [<checkout-root>]
#     The one safe-to-write predicate: the symlink guard, the type
#     check (a file must have one hard link) and the trackedness query above,
#     composed once. Exit 0 writable,
#     1 symlink refusal, 2 wrong type, 3 tracked, 4 indeterminate.
#   gauntlet_clean_git <git args...>
#   gauntlet_clean_git_environment <command> [args...]
#     Run Git with the environment allowlist below plus author and committer identity.
#   gauntlet_clean_command <command> [args...]
#     Inherit only PATH, HOME, XDG_CONFIG_HOME and TMPDIR.
#   gauntlet_checkout_root
#     Print the physical root of the current Git checkout.
#   gauntlet_checkout_ledger_path <ledger>
#     Guard an existing ledger in that checkout and print its canonical path.
#   gauntlet_with_stop_lock <ledger> <label> <command> [args...]
#     Serialize writes to one ledger and its stop state. Use as the CLI's
#     final operation so its EXIT trap releases the lock in the same process.
#   gauntlet_guarded_atomic_write <target> <temp> <label> <replace|once> <payload>
#     Atomically publish the payload via a guarded, exclusively created temp.
#   gauntlet_guarded_atomic_generate <target> <temp> <label> <replace|once> <producer> [args...]
#     Publish the producer's stdout. An empty temp argument selects a sibling name.
#
# Every function here gives the same verdict under bash 3.2, bash 5 and zsh.
#
# WHY ONE FUNCTION AND NOT A COPY PER CALLER (round 6, F1/F2/F3). Round 5
# closed "gate-bounded.sh has no symlink guard" by writing a NEW, WEAKER copy
# of a walk that already existed twice in the tree: a leaf + immediate-parent
# test with no `..` rejection, versus convergence-ledger.sh's `..` rejection
# plus a two-pass in-worktree ancestor walk. Two writers into ONE state tree
# then applied TWO policies — and the weaker one covered the deeper path, so
# `.gauntlet -> /somewhere/else` was refused by the ledger and followed by the
# gate, which wrote its envelope and tool output outside the repo. The defect
# was never "the gate's walk is short"; it was that the walk was a
# copy-per-caller, so every new caller re-derived a policy and got it wrong.
# The policy now has exactly one owner, in a parity-enforced file.
#
# WHY NOT gauntlet-common.sh: it is the documented anchor-divergent EXCLUSION
# from mirror parity (it resolves a harness-specific plugin-root anchor, and
# the two mirrors spell that anchor differently on purpose), so a guard placed
# there is never byte-compared between
# the mirrors and can silently drift — which is the exact failure this file
# exists to end.
#
# WHY NOT scripts/lib/auto-fix-common.sh's af_assert_no_symlink (round 7, F4).
# Not for reachability: `scripts/lib/auto-fix-common.sh` IS in BUNDLE_SHARED
# (scripts/lib/bundle-map.sh) and review-gauntlet IS in BUNDLE_SKILLS, so a
# bundled copy of it sits in this skill's `scripts/lib/` in both mirrors. An
# earlier version of this paragraph claimed otherwise and was checkably false,
# which is worse than no rationale at all. The three reasons that are true:
#
#   1. LAYERING. `plugins/*/skills/review-gauntlet/scripts/**` is a GENERATED
#      artifact (`just bundle-appliers`, `just check-sync`, byte-parity
#      enforced). An AUTHORED file sourcing a generated one inverts the
#      dependency: this lib would stop working in the canonical repo layout
#      the moment the bundle map changed, and check-sync would be gating a
#      runtime dependency rather than an artifact.
#   2. `bundled == operative`. bundle-map.sh's rule is that a file is bundled
#      into a skill IFF that skill's SKILL.md invokes it. Sourcing
#      persist_path_is_inside_root would mean adding lib/persist-common.sh to
#      `bundle_extra_for review-gauntlet` for a predicate the gauntlet does
#      not otherwise need, breaking that invariant.
#   3. DIFFERENT QUESTIONS, OPPOSITE FAILURE DIRECTIONS.
#      persist_path_is_inside_root is a SCOPING predicate — lexical,
#      fail-OPEN, and required to answer "outside" for legitimate out-of-tree
#      fixtures. This function is a fail-CLOSED enforcement walk that composes
#      its own paths and rejects `..` outright. Collapsing them would force one
#      failure direction onto the other.
#
# So: one owner per state tree, two implementations, and the boundary written
# down AND test-asserted. af_assert_no_symlink owns the `.deep-review/` /
# `.review-plan/` trees; this function owns `.gauntlet/`. The relation between
# them is asserted by `R7-G2a` in tests/gauntlet/test-gate-timeout.sh, not by
# this paragraph.
#
# `.gauntlet/` is gitignored (.gitignore:9), but a *tracked* symlink at that
# path still materialises on checkout, and `mkdir -p` follows it — so a
# malicious clone could point it outside the repo and have a state write land
# on an arbitrary user-writable file. Impact is bounded (the attacker chooses
# the directory, not the contents), but the asymmetry inside one change set —
# some state writes guarded, others not — is the actual defect.
#
# PARENT-WALK BOUND — THE OUTERMOST CHECKOUT BOUNDARY ON THE PATH'S OWN
# ANCESTOR CHAIN (round 8, F1/F2). The invariant, stated once and in full:
#
#   Let N(P) be the NORMALISED spelling of a guarded path P (round 9,
#   F1/F2): P absolutised against $PWD, then every run of `/` collapsed to
#   one and every trailing `/` removed (`/` itself excepted). An empty P is
#   refused before normalisation. Every test below is applied to N(P), so P
#   and any `P` + `/`* spelling of it receive the SAME verdict.
#
#   For a guarded path P, let A(P) be N(P)'s lexical ancestor chain
#   (`${p%/*}` repeatedly, up to `/`), and let B be the SHALLOWEST element
#   of A(P) that is not itself a symlink and carries a `.git` entry.
#   gauntlet_assert_no_symlink returns 1 iff N(P) contains a `..` component,
#   or N(P) itself is a symlink, or any element of A(P) strictly below B is
#   a symlink. If no such B exists, only N(P) and its parent are tested. The
#   verdict is a pure function of N(P)'s spelling and the `-L`/`-e` state of
#   the named components. NO SUBPROCESS, NO ENVIRONMENT VARIABLE, no
#   `cd`/`pwd -P`, and NO EXTERNAL COMMAND — `dirname` included —
#   participates.
#
# OUTERMOST, NOT INNERMOST (round 8, F1). Round 7 stopped at the FIRST
# (innermost) worktree-bearing ancestor, which let an attacker CHOOSE the
# bound: plant `.gauntlet -> <dir>` and a `.git` under `<dir>/<run-dir>`, and
# the bound becomes the guarded path's own parent — pass 2's loop body never
# runs and the escaping symlink at `.gauntlet` is never `-L`-tested. A bound
# found further UP can only ADD components to the tested set, never remove
# one, so the shallowest match is the only bound an attacker standing below
# it cannot lower.
#
# A `.git` ENTRY, NOT `git rev-parse` (round 8, F2). `git -C <dir> rev-parse
# --show-toplevel` answers about GIT_DIR/GIT_WORK_TREE when those are
# exported — and git exports them into every hook process — so the answer
# stopped being about <dir> at all: no ancestor matched, the bound vanished,
# and the guard silently degraded to the leaf-plus-parent bound this file
# exists to replace. `-e`/`-L` on `<cand>/.git` cannot be redirected by any
# environment variable. Its error direction is also the safe one: a stray
# `.git` makes the bound SHALLOWER (more components tested, fail-closed); the
# only way to lose a bound is for the victim's own `.git` to be absent.
#
# The walk stops AT that boundary — the boundary and everything above it is
# never `-L`-tested by the loop. Platform aliases (macOS `/tmp` ->
# `/private/tmp`, `/var` -> `/private/var`) sit above every `.git` on any real
# host, so they are never tested and never falsely refused. A path with no
# `.git` anywhere on its chain (a test fixture, a temp dir) is bounded at its
# immediate parent — the two positions the threat actually occupies.
#
# A CANDIDATE THAT IS ITSELF A SYMLINK can never be the boundary
# (`! -L "$cand"`): `…/.gauntlet -> <another checkout>` would otherwise end
# the walk AT the symlink and exempt from pass 2 the one component the guard
# exists to catch.
#
# ANCESTORS THAT DO NOT EXIST YET ARE STILL WALKED. Callers guard and then
# `mkdir -p`, so the components `mkdir -p` is about to create are exactly the
# ones an attacker wants a symlink under. An ancestor that cannot be
# canonicalised is NOT evidence of safety: the walk continues upward with
# containment undecided until it reaches one that exists.
#
# RESIDUALS — THREE, documented rather than claimed away:
#
#   1. TOCTOU. The guard -> write (or guard -> mkdir) window is unclosed.
#      Closing it needs openat(O_NOFOLLOW), which portable bash lacks.
#
#   2. A CHECKOUT WITH NO `.git` ENTRY AT ITS ROOT — a bare repository
#      addressed through an exported GIT_DIR, or a `core.worktree`
#      configuration — presents no filesystem boundary to find, so no bound
#      exists and the guard falls back to the documented out-of-worktree
#      bound: the leaf and its immediate parent. Weaker, never a false
#      refusal.
#
#   3. A WIDENED REFUSAL, deliberate (round 8). When a symlinked ancestor
#      sits BELOW the outermost boundary, round 7 accepted (its bound sat
#      below the symlink, so pass 2 never reached it) and round 8 refuses.
#      The concrete case is `~/proj -> /Volumes/x/proj` WITH a `.git` in
#      $HOME (a dotfiles repo): the bound becomes $HOME, pass 2 reaches
#      `~/proj`, `-L` hits, refusal. That is correct fail-closed behaviour —
#      the guard cannot distinguish that symlink from an attack — and the
#      diagnostic names the offending component. Without a `.git` in $HOME
#      the round-7 behaviour is unchanged (no bound, leaf+parent, accept).
#      Pinned by `R8-G1c` in tests/gauntlet/test-gate-timeout.sh so a later
#      round cannot quietly "fix" it back.
gauntlet_assert_no_symlink() {
	local target="$1" label="${2:-state-path-guard}"

	# Absolutise first. Everything below reasons about ANCESTORS, and a
	# relative path's ancestor chain terminates at "." rather than at the
	# filesystem root, so a relative spelling would silently shorten the
	# walk. Absolutising against $PWD resolves no component, and it is the
	# ONLY thing the cwd is used for: the containment bound below is derived
	# from the path's own ancestors, never from where the process is
	# standing (round 7, F1/F2/F3). A $PWD that is itself a symlinked alias
	# therefore cannot change a verdict for an already-absolute path; for a
	# relative one it merely picks which spelling of the same file is being
	# guarded, and this guard's failure direction is fail-CLOSED (a `-L` hit
	# refuses loudly) either way.
	# An empty path is never a legitimate guard subject, and it is the one
	# input that would otherwise be silently rewritten into $PWD by the
	# absolutisation below — guarding the process's cwd instead of refusing.
	if [[ -z "$target" ]]; then
		echo "$label: refusing an empty state path" >&2
		return 1
	fi

	[[ "$target" == /* ]] || target="$PWD/$target"

	# NORMALISE THE SPELLING ONCE, BEFORE ANY TEST (round 9, F1/F2). Every
	# check below is lexical, and `-L` and `${p%/*}` do not agree with a
	# caller's slash spelling: `[[ -L "$p/" ]]` is ALWAYS false (a trailing
	# slash forces bash to resolve the symlink), and a `//` run makes
	# `${p%/*}` strip an EMPTY component instead of a real one. Collapsing
	# runs and dropping trailing slashes makes the guard's verdict a function
	# of the path, not of how the caller happened to type it — the property
	# the header's invariant claims and the round-8 spelling did not have.
	while [[ "$target" == *//* ]]; do target="${target//\/\///}"; done
	while [[ "$target" == */ && "$target" != "/" ]]; do target="${target%/}"; done

	# Then refuse any `..` component, before a single other check runs.
	#
	# This is not tidiness. Every check below is LEXICAL -- it looks at path
	# components without resolving them -- and lexical reasoning is unsound
	# the moment `..` is in play, because `..` does not mean "the parent
	# component" on disk: `$repo/link/../.gauntlet` with `link` a symlink is
	# NOT `$repo/.gauntlet`, it is a directory beside `link`'s TARGET,
	# somewhere else entirely. So a `..` lets a path re-enter the tree at a
	# position no component of its own spelling names, which is exactly what
	# an ancestor walk cannot see. Resolving it first is no fix either: the
	# resolution itself follows the symlink we are trying to catch.
	#
	# There is no legitimate caller that needs it -- every caller composes
	# its path from a repo root and a fixed subpath -- so the fail-closed
	# answer is to reject the SHAPE. The `/$target/` wrapping makes the
	# slash-delimited match cover the first and last components too, so an
	# ordinary filename that merely contains dots (`a..b.json`) is untouched.
	case "/$target/" in
	*/../*)
		echo "$label: refusing a state path containing '..': $target" >&2
		return 1
		;;
	esac

	if [[ -L "$target" ]]; then
		echo "$label: refusing to operate on symlink: $target" >&2
		return 1
	fi

	# `${p%/*}` REPLACES `dirname` (round 9, F3). `dirname` is a PATH
	# lookup, and a shadowing `dirname` that answers `/` collapses the bound
	# search below to nothing — a containment guard whose verdict an
	# attacker-controlled PATH entry can flip. On the normalised alphabet
	# above (absolute, no `//`, no trailing `/`) `${p%/*}` is exactly
	# `dirname`, with `""` -> `/` the only special case, and it invokes
	# nothing.
	local parent next
	parent="${target%/*}"
	[[ -n "$parent" ]] || parent="/"
	if [[ -L "$parent" ]]; then
		echo "$label: refusing to operate on symlink: $parent" >&2
		return 1
	fi

	# Decide how far up to walk. The extra parents are only worth checking
	# when this path lives INSIDE a checkout, because a checkout is the only
	# way an attacker materialises a symlink here. A path with no checkout
	# on its chain (a test fixture, a temp dir) is bounded at the immediate
	# parent: walking further would reject perfectly ordinary platform
	# symlinks — macOS puts $TMPDIR under `/var`, which IS a symlink to
	# `/private/var` — and turn the guard into a false refusal.
	#
	# Two round-4 defects still bound the SHAPE of this code, so they are
	# recorded here rather than rediscovered:
	#
	# F7 — the old code advanced `parent` past the already-checked parent and
	#   applied `-L` BEFORE the boundary break, so when the checked parent
	#   WAS the boundary the first iteration tested the BOUNDARY'S PARENT. On
	#   macOS a repo under $TMPDIR sits below `/var` -> `/private/var`, so a
	#   perfectly legitimate write was refused.
	#
	# Codex addendum — the containment probe treated an ancestor it could not
	#   `cd` into as PROOF OF SAFETY (`|| return 0`). For
	#   `"$repo/link/sub/new/ledger.json"` with `link` a symlink out of the
	#   repo, `$repo/link/sub/new` does not exist, the probe bailed out with
	#   success, and `mkdir -p` then followed `link` and wrote outside the
	#   worktree. A not-yet-existing ancestor is exactly what `mkdir -p` is
	#   about to create: it must be WALKED, never trusted. The lexical loop
	#   below walks it for free — `-L` and `-e` on a missing component are
	#   simply false, never an answer.
	#
	# The bound is the OUTERMOST checkout boundary on the path's own lexical
	# ancestor chain: the shallowest ancestor that is not itself a symlink
	# and carries a `.git` entry. Two properties, and both are the round-8
	# fix (F1 and F2 — see the OUTERMOST and `.git` ENTRY paragraphs in this
	# file's header for why each one is the whole finding). `-L "$cand/.git"`
	# is ORed in so a DANGLING `.git` symlink still marks a boundary — the
	# same fail-closed direction. There is deliberately NO early exit: the
	# loop always climbs to `/`, because a shallower boundary must win.
	local cand="$parent" bound=""
	while [[ "$cand" != "/" && "$cand" != "." ]]; do
		if [[ ! -L "$cand" ]] && { [[ -e "$cand/.git" ]] || [[ -L "$cand/.git" ]]; }; then
			bound="$cand"
		fi
		next="${cand%/*}"
		[[ -n "$next" ]] || next="/"
		# Termination is not assumed: on the normalised alphabet each step
		# removes at least one component, so `next == cand` is impossible
		# for any `cand != "/"`. The break is a backstop that turns a
		# violated premise into a return, never a hang.
		[[ "$next" != "$cand" ]] || break
		cand="$next"
	done
	[[ -n "$bound" ]] || return 0

	# Pass 2: `-L`-test every component from the path's parent up to, but NOT
	# including, $bound. Everything strictly inside the boundary is tested,
	# including ancestors that do not exist yet; nothing at or above the
	# boundary ever is.
	while [[ "$parent" != "$bound" && "$parent" != "/" && "$parent" != "." ]]; do
		if [[ -L "$parent" ]]; then
			echo "$label: refusing to operate on symlink: $parent" >&2
			return 1
		fi
		next="${parent%/*}"
		[[ -n "$next" ]] || next="/"
		# Same textual-progress backstop as the bound search above.
		[[ "$next" != "$parent" ]] || break
		parent="$next"
	done

	return 0
}

# gauntlet_path_is_untracked <path> [<checkout-root>] — does Git prove that no
# case-insensitively equal literal path at or below <path> is tracked?
#
#   0  untracked (a directory counts only when nothing beneath it is tracked)
#   1  tracked
#   2  indeterminate: no git/env binary, `..` or a newline in the path, an
#      ancestor that exists but is not a directory, no checkout around the
#      path, a <checkout-root> that is not a checkout's top level, a path
#      under <checkout-root> that Git places in no work tree (inside `.git`),
#      or a Git error
#   3  outside <checkout-root>; returned only when a root is named, so the
#      caller decides whether a write outside the reviewed checkout is in scope
#
# GIT SPELLS THE PATH. The deepest existing ancestor is handed to
# Git, which answers both the checkout's top level and the ancestor's place
# below it (`--show-prefix`); the components that do not exist yet are
# appended as typed. Spelling that ancestor with `pwd -P` and comparing the
# string with Git's top level fails: Bash's `pwd -P` keeps the typed letter
# case while Git prints the on-disk case, so on a case-insensitive volume a
# wrong-case spelling of the checkout would answer "indeterminate" (or
# "outside" with a named root). Every string compared here comes from Git, so case,
# `./`, `//`, a relative form and a symlinked prefix all reach the verdict of
# the file the path names; the `:(icase,literal)` lookup makes the case of the
# appended components irrelevant too. Symlinks inside the checkout are
# gauntlet_assert_no_symlink's concern, which gauntlet_state_path_writable
# runs first.
#
# A NAMED ROOT IS COMPARED BY TOP LEVEL. <checkout-root> must be a top level
# (empty `--show-prefix`). A path whose top level is the root's, or a checkout
# nested below it, is looked up in the root's index. A path Git places in no
# work tree is "outside" unless it lies inside a Git directory or physically
# under the root, both indeterminate.
#
# GIT RUNS WITH AN ENVIRONMENT ALLOWLIST. `env -i` passes PATH, for
# a `git` that is a wrapper script, and HOME and XDG_CONFIG_HOME, which locate
# `safe.directory`. TMPDIR keeps helpers' scratch files in the session's
# writable temp directory. Git also receives the six author and committer
# fields used by commits with `user.useConfigOnly`. None changes a pathspec.
# Removing named variables instead misses one such as GIT_LITERAL_PATHSPECS, under which Git reads the
# `:(icase,literal)` prefix as filename text and calls every tracked path
# untracked. Git honours many such variables (the pathspec modes, the
# GIT_CONFIG_* overrides, GIT_CEILING_DIRECTORIES), so a list of names to
# remove is one release away from being a name short; an allowlist is not.
# A case-insensitive match on a case-sensitive filesystem is an intentional
# fail-closed false positive.
#
# No local in this file is named `path`: zsh ties `path` to PATH, so
# `local path=…` replaced the command search path and the git lookup failed.
#
# Index entries ABOVE the path are not consulted. A tracked regular file there
# is an ancestor that is not a directory (2); below a tracked gitlink no
# outer-tracked path exists at or below the path, so it answers 0.
gauntlet_clean_git() {
	local git_bin
	git_bin="$(command -v git || true)"
	[[ -n "$git_bin" && -x "$git_bin" ]] || return 2
	gauntlet_clean_git_environment "$git_bin" "$@"
}

gauntlet_clean_git_environment() {
	gauntlet_clean_command \
		${GIT_AUTHOR_NAME+"GIT_AUTHOR_NAME=$GIT_AUTHOR_NAME"} \
		${GIT_AUTHOR_EMAIL+"GIT_AUTHOR_EMAIL=$GIT_AUTHOR_EMAIL"} \
		${GIT_AUTHOR_DATE+"GIT_AUTHOR_DATE=$GIT_AUTHOR_DATE"} \
		${GIT_COMMITTER_NAME+"GIT_COMMITTER_NAME=$GIT_COMMITTER_NAME"} \
		${GIT_COMMITTER_EMAIL+"GIT_COMMITTER_EMAIL=$GIT_COMMITTER_EMAIL"} \
		${GIT_COMMITTER_DATE+"GIT_COMMITTER_DATE=$GIT_COMMITTER_DATE"} \
		${SSH_AUTH_SOCK+"SSH_AUTH_SOCK=$SSH_AUTH_SOCK"} \
		${GNUPGHOME+"GNUPGHOME=$GNUPGHOME"} \
		${GPG_TTY+"GPG_TTY=$GPG_TTY"} \
		"$@"
}

gauntlet_clean_command() {
	local env_bin
	local -a scrub=()
	env_bin="$(command -v env || true)"
	[[ -n "$env_bin" && -x "$env_bin" ]] || return 2
	scrub=("$env_bin" -i)
	[[ -z "${PATH:-}" ]] || scrub+=("PATH=$PATH")
	[[ -z "${HOME:-}" ]] || scrub+=("HOME=$HOME")
	[[ -z "${XDG_CONFIG_HOME:-}" ]] || scrub+=("XDG_CONFIG_HOME=$XDG_CONFIG_HOME")
	[[ -z "${TMPDIR:-}" ]] || scrub+=("TMPDIR=$TMPDIR")
	"${scrub[@]}" "$@"
}

gauntlet_checkout_root() {
	local root candidate
	candidate="$(pwd -P)" || return 1
	root="$(gauntlet_clean_git -C "$candidate" rev-parse --show-toplevel)" || return 1
	# Round preparation uses the nearest physical .git boundary for ownership.
	while [[ "$candidate" != / && ! -e "$candidate/.git" && ! -L "$candidate/.git" ]]; do
		candidate="${candidate%/*}"
		[[ -n "$candidate" ]] || candidate=/
	done
	if [[ "$candidate" == / || ! "$candidate" -ef "$root" ]]; then
		printf '%s\n' "gauntlet: Git root does not match the current physical checkout" >&2
		return 1
	fi
	printf '%s\n' "$candidate"
}

gauntlet_checkout_ledger_path() {
	local ledger="$1" root parent
	[[ -n "$ledger" ]] || return 1
	[[ "$ledger" == /* ]] || ledger="$PWD/$ledger"
	while [[ "$ledger" == *//* ]]; do ledger="${ledger//\/\///}"; done
	while [[ "$ledger" == */./* ]]; do ledger="${ledger//\/.\///}"; done
	gauntlet_assert_no_symlink "$ledger" checkout-ledger || return 1
	root="$(gauntlet_checkout_root)" || return 1
	parent="$(CDPATH='' cd -- "${ledger%/*}" && pwd -P)" || return 1
	if [[ "${ledger##*/}" != ledger-*.json || ! -f "$ledger" || ! -r "$ledger" ||
		"${parent##*/}" != .gauntlet || ! "$parent/.." -ef "$root" ]]; then
		printf '%s\n' "resume requires a readable ledger in the current checkout's .gauntlet directory" >&2
		return 1
	fi
	ledger="$root/.gauntlet/${ledger##*/}"
	gauntlet_assert_no_symlink "$ledger" checkout-ledger || return 1
	printf '%s\n' "$ledger"
}

gauntlet_path_is_untracked() {
	local target="$1" root="${2:-}" dir leaf suffix="" top="" prefix="" rel root_top root_prefix phys root_phys
	local tracked_output
	[[ -n "$target" && "$target" != *$'\n'* ]] || return 2

	[[ "$target" == /* ]] || target="$PWD/$target"
	while [[ "$target" == *//* ]]; do target="${target//\/\///}"; done
	while [[ "$target" == */./* ]]; do target="${target//\/.\///}"; done
	while [[ "$target" == */ || "$target" == */. ]]; do
		[[ "$target" != "/" ]] || return 2
		target="${target%.}"
		target="${target%/}"
	done
	case "/$target/" in */../*) return 2 ;; esac
	leaf="${target##*/}"
	[[ -n "$leaf" ]] || return 2
	dir="${target%/*}"
	[[ -n "$dir" ]] || dir="/"
	while [[ ! -d "$dir" ]]; do
		[[ ! -e "$dir" && ! -L "$dir" ]] || return 2
		suffix="/${dir##*/}$suffix"
		dir="${dir%/*}"
		[[ -n "$dir" ]] || dir="/"
	done

	if top="$(gauntlet_clean_git -C "$dir" rev-parse --show-toplevel 2>/dev/null)"; then
		prefix="$(gauntlet_clean_git -C "$dir" rev-parse --show-prefix 2>/dev/null)" || return 2
	else
		top=""
	fi
	rel="$prefix${suffix#/}"
	[[ -z "$suffix" ]] || rel="$rel/"
	rel="$rel$leaf"

	if [[ -n "$root" ]]; then
		root_top="$(gauntlet_clean_git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || return 2
		root_prefix="$(gauntlet_clean_git -C "$root" rev-parse --show-prefix 2>/dev/null)" || return 2
		[[ -n "$root_top" && -z "$root_prefix" ]] || return 2
		if [[ -z "$top" ]]; then
			! gauntlet_clean_git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || return 2
			phys="$(CDPATH='' cd -- "$dir" 2>/dev/null && pwd -P)" || return 2
			root_phys="$(CDPATH='' cd -- "$root" 2>/dev/null && pwd -P)" || return 2
			case "${phys%/}/" in "${root_phys%/}"/*) return 2 ;; esac
			return 3
		fi
		if [[ "$top" != "$root_top" ]]; then
			case "$top" in
			"$root_top"/*) rel="${top#"$root_top"/}/$rel" ;;
			*) return 3 ;;
			esac
			top="$root_top"
		fi
	fi
	[[ -n "$top" ]] || return 2
	tracked_output="$(gauntlet_clean_git -C "$top" ls-files -- ":(icase,literal)$rel" 2>/dev/null)" || return 2
	[[ -z "$tracked_output" ]] || return 1
	return 0
}

# gauntlet_state_path_writable <path> <label> [file|directory] [<checkout-root>]
# — the whole safe-to-write predicate for gauntlet state, so no caller
# assembles its own: gauntlet_assert_no_symlink, then the expected
# type when the path exists, then gauntlet_path_is_untracked.
#
#   0  writable: absent or of the expected type (default `file`, with a
#      single link), no symlink, and untracked, or outside a named
#      <checkout-root>
#   1  refused by gauntlet_assert_no_symlink, whose diagnostic names <label>
#   2  exists with another type, is a file with more than one hard link, or
#      the type word is unknown
#   3  tracked
#   4  indeterminate
#
# Codes 2-4 print nothing; each caller words its own refusal.
gauntlet_state_path_writable() {
	local target="$1" label="${2:-state-path-guard}" kind="${3:-file}" root="${4:-}" rc=0 probe links
	case "$kind" in file | directory) ;; *) return 2 ;; esac
	gauntlet_assert_no_symlink "$target" "$label" || return 1
	if [[ -e "$target" || -L "$target" ]]; then
		if [[ "$kind" == file ]]; then
			[[ -f "$target" && ! -L "$target" ]] || return 2
			# A second name for the inode can be a tracked file, and a
			# redirection truncates the inode in place, changing that file.
			probe="$target"
			[[ "$probe" == /* ]] || probe="./$probe"
			links="$(find "$probe" -prune -links +1 -print 2>/dev/null)" || return 4
			[[ -z "$links" ]] || return 2
		else
			[[ -d "$target" && ! -L "$target" ]] || return 2
		fi
	fi
	if [[ -n "$root" ]]; then
		gauntlet_path_is_untracked "$target" "$root" || rc=$?
	else
		gauntlet_path_is_untracked "$target" || rc=$?
	fi
	case "$rc" in
	0 | 3) return 0 ;;
	1) return 3 ;;
	*) return 4 ;;
	esac
}

GAUNTLET_STOP_LOCK_BASENAME=.root-cause-stop.lock

gauntlet_is_stop_lock_ledger() {
	local ledger_name="$1"
	[[ "$ledger_name" == /* ]] || ledger_name="$(pwd -P)/$ledger_name"
	while [[ "$ledger_name" == */ || "$ledger_name" == */. ]]; do
		ledger_name="${ledger_name%/.}"
		ledger_name="${ledger_name%/}"
	done
	# APFS folds long s, the Kelvin sign and both st ligatures to ASCII.
	jq -en --arg name "$ledger_name" --arg reserved "$GAUNTLET_STOP_LOCK_BASENAME" '
		($name | ascii_downcase | gsub("\u017f"; "s") | gsub("\u212a"; "k") | gsub("[\ufb05\ufb06]"; "st") | split("/")) as $folded
		| ($folded | index($reserved)) != null or $folded[-1] == ($reserved + ".json")
	' >/dev/null
}

# Standalone ledgers can live outside Git. Only use the filesystem guard
# there when every ancestor is accessible and there is no checkout boundary.
gauntlet_stop_lock_outside_checkout() {
	local candidate
	candidate="$(CDPATH='' cd -- "$1" && pwd -P)" || return 1
	while :; do
		[[ -x "$candidate" && ! -e "$candidate/.git" && ! -L "$candidate/.git" ]] || return 1
		[[ "$candidate" != / ]] || break
		candidate="${candidate%/*}"
		[[ -n "$candidate" ]] || candidate=/
	done
	! gauntlet_clean_git -C "$1" rev-parse --git-dir >/dev/null 2>&1
}

gauntlet_release_stop_lock() {
	trap '' HUP INT TERM
	local retired
	if [[ "$gauntlet_stop_lock_owned" == true ]]; then
		retired="$(mktemp -d "${gauntlet_stop_lock%/*}/.released.XXXXXX")" || return 1
		# Keep the token intact until the lock name is free for the next holder.
		if ! mv -- "$gauntlet_stop_lock" "$retired/lock"; then
			rmdir -- "$retired"
			return 1
		fi
		gauntlet_stop_lock_owned=false
		rm -f -- "$retired/lock/token"
		rmdir -- "$retired/lock" "$retired"
	fi
}

gauntlet_stop_lock_signal() {
	if [[ "$gauntlet_stop_lock_acquiring" == true ]]; then
		gauntlet_stop_lock_signal_status="$1"
	else
		trap '' HUP INT TERM
		exit "$1"
	fi
}

gauntlet_with_stop_lock() {
	local ledger_parent lock_namespace lock_path token_file gauntlet_stop_lock_holder ledger_name="${1##*/}" guard_rc=0
	[[ -n "$ledger_name" && "$ledger_name" != . && "$ledger_name" != .. ]] || return 1
	ledger_parent="$(dirname -- "$1")"
	lock_namespace="$ledger_parent/$GAUNTLET_STOP_LOCK_BASENAME"
	# Reuse the basename under the reserved directory so the filesystem
	# applies the same length and filename-equivalence rules to both paths.
	lock_path="$lock_namespace/$ledger_name"
	gauntlet_state_path_writable "$lock_path" "$2" directory || guard_rc=$?
	if [[ "$guard_rc" -ne 0 ]] &&
		! { [[ "$guard_rc" -eq 4 ]] && gauntlet_stop_lock_outside_checkout "$ledger_parent"; }; then
		printf '%s: unsafe lock path %s\n' "$2" "$lock_path" >&2
		return 1
	fi
	token_file="$lock_path/token"
	if [[ -n "${GAUNTLET_STOP_LOCK_TOKEN:-}" && ! -L "$token_file" && -f "$token_file" ]] &&
		IFS= read -r gauntlet_stop_lock_holder <"$token_file" &&
		[[ "$GAUNTLET_STOP_LOCK_TOKEN" == "$gauntlet_stop_lock_holder" ]]; then
		shift 2
		"$@"
		return
	fi
	# Bash 3.2 unwinds function locals before EXIT on an explicit exit.
	gauntlet_stop_lock="$lock_path"
	gauntlet_stop_lock_token_file="$token_file"
	gauntlet_stop_lock_owned=false
	gauntlet_stop_lock_acquiring=true
	gauntlet_stop_lock_signal_status=0
	trap gauntlet_release_stop_lock EXIT
	trap 'gauntlet_stop_lock_signal 129' HUP
	trap 'gauntlet_stop_lock_signal 130' INT
	trap 'gauntlet_stop_lock_signal 143' TERM
	# Defer the parent's exit until the foreground mkdir has reported ownership.
	if (
		trap '' HUP INT TERM
		umask 077 && [[ -d "$ledger_parent" ]] && mkdir -p -- "$lock_namespace" && mkdir -- "$gauntlet_stop_lock"
	); then
		gauntlet_stop_lock_owned=true
	fi
	gauntlet_stop_lock_acquiring=false
	[[ "$gauntlet_stop_lock_signal_status" == 0 ]] || gauntlet_stop_lock_signal "$gauntlet_stop_lock_signal_status"
	if [[ "$gauntlet_stop_lock_owned" != true ]]; then
		printf '%s: cannot acquire %s\n' "$2" "$gauntlet_stop_lock" >&2
		return 1
	fi
	if ! GAUNTLET_STOP_LOCK_TOKEN="$(od -An -N 32 -tx1 /dev/urandom | tr -d '[:space:]')" ||
		[[ ! "$GAUNTLET_STOP_LOCK_TOKEN" =~ ^[0-9a-f]{64}$ ]] ||
		! (
			umask 077
			set -C
			printf '%s\n' "$GAUNTLET_STOP_LOCK_TOKEN" >"$gauntlet_stop_lock_token_file"
		); then
		printf '%s: cannot create a holder token for %s\n' "$2" "$gauntlet_stop_lock" >&2
		return 1
	fi
	export GAUNTLET_STOP_LOCK_TOKEN
	shift 2
	"$@"
}

gauntlet_guarded_atomic_write() {
	[[ "$#" -eq 5 ]] || return 1
	gauntlet_guarded_atomic_generate "$1" "$2" "$3" "$4" printf '%s' "$5"
}

gauntlet_guarded_atomic_generate() (
	[[ "$#" -ge 5 ]] || return 1
	local target="$1" tmp="$2" label="$3" write_mode="$4"
	local candidate created=false
	shift 4
	[[ "$write_mode" == replace || "$write_mode" == once ]] || return 1
	[[ -n "$target" ]] || return 1
	[[ "$target" == */* ]] || target="./$target"
	[[ -n "$tmp" ]] || tmp="${target%/*}/.gauntlet-write.$$.$RANDOM.$RANDOM"
	[[ "$tmp" == */* ]] || tmp="./$tmp"
	[[ "${target%/*}" == "${tmp%/*}" && "$target" != "$tmp" ]] || return 1
	for candidate in "$target" "$tmp"; do
		gauntlet_state_path_writable "$candidate" "$label" file || {
			printf '%s: refusing to write unsafe, tracked or indeterminate path %s\n' "$label" "$candidate" >&2
			return 1
		}
	done
	if [[ "$write_mode" == once && -e "$target" ]]; then
		printf '%s: already written: %s\n' "$label" "$target" >&2
		return 1
	fi
	[[ ! -e "$tmp" && ! -L "$tmp" ]] || {
		printf '%s: cannot create %s exclusively\n' "$label" "$tmp" >&2
		return 1
	}
	trap 'if [[ "$created" == true ]]; then rm -f -- "$tmp"; fi' EXIT
	umask 077
	set -C
	# The producer inherits the exclusive descriptor. Reopening the pathname
	# could write into a link swapped in after creation.
	{
		created=true
		set +C
		"$@"
	} >"$tmp" || return 1
	for candidate in "$tmp" "$target"; do
		gauntlet_state_path_writable "$candidate" "$label" file || {
			printf '%s: refusing to write unsafe, tracked or indeterminate path %s\n' "$label" "$candidate" >&2
			return 1
		}
	done
	if [[ "$write_mode" == once && -e "$target" ]]; then
		printf '%s: already written: %s\n' "$label" "$target" >&2
		return 1
	fi
	mv -f -- "$tmp" "$target" || return 1
	trap - EXIT
)
