#!/usr/bin/env bash
# test-just-push.sh — `just push [args]`, the pre-push check. It validates its
# arguments against an allowlist, runs `just ci-fast`, and only on success runs
# `git push [args]`. No Git hook is installed.
#
# Every push goes to a scratch bare remote from a scratch clone of the working
# tree (tracked and untracked files, not HEAD: conduct tests before it commits).
# A PATH `git` wrapper logs each `git push` (the guard's own `--dry-run` reads
# included; `log` hides them, `full_log` keeps them), so "never pushes" and
# "reaches git push unchanged" are asserted on what git was asked to do, not
# on the remote alone. Cases that are not about the real ci-fast replace the
# recipe with a stub; one case runs the real ci-fast against a lint error.
#
# Run it as `/bin/bash tests/ci/test-just-push.sh` (bash 3.2 on macOS).
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted text that must stay literal
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH="$(mktemp -d)"
cd "$ROOT"
trap 'rm -rf "$SCRATCH"' EXIT

pass_count=0
fail_count=0

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

for tool in git just tar; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done
REAL_GIT="$(command -v git)"

if ! just --show push >/dev/null 2>&1; then
	fail "the justfile has no push recipe"
	echo "---"
	echo "Passed: $pass_count  Failed: $fail_count"
	exit 1
fi

# --- hermetic git environment --------------------------------------------

# A developer's global hook path or template directory must not change the
# result; the scratch clone gets its own empty hooks directory below.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export UV_PYTHON="${UV_PYTHON:-3.12}"
NOHOOKS="$SCRATCH/nohooks"
mkdir -p "$NOHOOKS"

STUB_BIN="$SCRATCH/bin"
mkdir -p "$STUB_BIN"
cat >"$STUB_BIN/git" <<EOF
#!/bin/sh
if [ "\$1" = push ]; then
	echo "git \$*" >>"\$STUB_LOG"
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$STUB_BIN/git"

# --- scratch tree --------------------------------------------------------

# Copy of the working tree: tracked plus untracked-not-ignored files that exist
# on disk (a tracked file deleted in the tree is not copied).
TREE="$SCRATCH/tree"
mkdir -p "$TREE"
: >"$SCRATCH/files.lst"
while IFS= read -r -d '' f; do
	if [[ -e "$f" || -L "$f" ]]; then printf '%s\0' "$f" >>"$SCRATCH/files.lst"; fi
done < <(git ls-files -z --cached --others --exclude-standard)
tar -cf - --null -T "$SCRATCH/files.lst" | tar -xf - -C "$TREE"

SEED="$SCRATCH/seed.git"
"$REAL_GIT" init -q --bare --template= "$SEED"
"$REAL_GIT" -C "$SEED" symbolic-ref HEAD refs/heads/main
"$REAL_GIT" -C "$TREE" init -q --template=
"$REAL_GIT" -C "$TREE" symbolic-ref HEAD refs/heads/main
"$REAL_GIT" -C "$TREE" config commit.gpgsign false
"$REAL_GIT" -C "$TREE" config core.hooksPath "$NOHOOKS"
"$REAL_GIT" -C "$TREE" add -f -- . >/dev/null
"$REAL_GIT" -C "$TREE" commit -q -m seed
"$REAL_GIT" -C "$TREE" push -q "$SEED" main

n=0
# new_case: sets WORK (a clone on branch `feat` one commit ahead of main) and
# REMOTE (its own bare origin holding only main).
new_case() {
	n=$((n + 1))
	REMOTE="$SCRATCH/remote$n.git"
	WORK="$SCRATCH/work$n"
	"$REAL_GIT" init -q --bare --template= "$REMOTE"
	"$REAL_GIT" -C "$REMOTE" symbolic-ref HEAD refs/heads/main
	"$REAL_GIT" clone -q --template= "$SEED" "$WORK"
	"$REAL_GIT" -C "$WORK" config core.hooksPath "$NOHOOKS"
	"$REAL_GIT" -C "$WORK" config commit.gpgsign false
	"$REAL_GIT" -C "$WORK" remote set-url origin "$REMOTE"
	"$REAL_GIT" -C "$WORK" push -q origin main
	"$REAL_GIT" -C "$WORK" checkout -q -b feat
	printf 'change %s\n' "$n" >"$WORK/pushed.txt"
	"$REAL_GIT" -C "$WORK" add -- pushed.txt
	"$REAL_GIT" -C "$WORK" commit -q -m "feat $n"
	STUB_LOG="$SCRATCH/log$n"
	: >"$STUB_LOG"
	export STUB_LOG
}

# stub_ci_fast: replace the real ci-fast recipe in the clone's justfile with a
# stub that logs and fails when STUB_FAIL=1.
stub_ci_fast() {
	local jf="$WORK/justfile" tmp="$SCRATCH/justfile.stub"
	# The header line, its dependencies and every indented body line go: a
	# surviving body would run after the stub and could change the outcome.
	awk '
		/^ci-fast:/ {
			print "ci-fast:"
			print "    #!/usr/bin/env bash"
			print "    echo ci-fast >>\"$STUB_LOG\""
			print "    if [ \"${STUB_FAIL:-}\" = 1 ]; then echo \"ci-group: group core failed\" >&2; exit 1; fi"
			print "    if [ -n \"${STUB_DURING:-}\" ]; then eval \"$STUB_DURING\"; fi"
			replaced = 1
			skipping = 1
			next
		}
		skipping && /^[ \t]/ { next }
		{ skipping = 0; print }
		END { if (!replaced) exit 3 }
	' "$jf" >"$tmp" || {
		fail "could not stub ci-fast in the scratch justfile (no 'ci-fast:' line)"
		return 1
	}
	cp "$tmp" "$jf"
}

refs() { "$REAL_GIT" -C "$REMOTE" for-each-ref --format='%(refname) %(objectname)'; }

# PUSH_FLAGS: flags for the outer `just` (e.g. --no-dotenv); PUSH_ENV: one
# extra NAME=VALUE for its environment (a name such as BASH_FUNC_git%% cannot
# be a shell assignment prefix). Neither is exported, so neither is a JUST_*.
ERR="" RC=0 PUSH_FLAGS="" PUSH_ENV=""
run_push() {
	local before
	before="$(refs)"
	set +e
	# shellcheck disable=SC2086  # PUSH_FLAGS is a word list
	(cd "$WORK" && env ${PUSH_ENV:+"$PUSH_ENV"} PATH="$STUB_BIN:$PATH" just $PUSH_FLAGS push "$@") >"$SCRATCH/out" 2>"$SCRATCH/err"
	RC=$?
	set -e
	ERR="$(cat "$SCRATCH/err")"
	REMOTE_UNCHANGED=0
	[[ "$(refs)" == "$before" ]] && REMOTE_UNCHANGED=1
	return 0
}

log() { grep -v -e '--dry-run' "$STUB_LOG" || true; }
full_log() { cat "$STUB_LOG"; }

# --- accepted forms ------------------------------------------------------

check_accepted() {
	local label="$1" want_push="$2" want_ref="$3"
	shift 3
	new_case
	stub_ci_fast || return 0
	run_push "$@"
	if [[ "$RC" -ne 0 ]]; then
		fail "$label: rc $RC (stderr: $ERR)"
	elif [[ "$(log)" != "$(printf 'ci-fast\n%s' "$want_push")" ]]; then
		fail "$label: expected ci-fast then [$want_push], log was [$(log | tr '\n' '|')]"
	elif ! "$REAL_GIT" -C "$REMOTE" rev-parse --verify -q "$want_ref" >/dev/null; then
		fail "$label: $want_ref missing on the remote"
	else
		pass "$label"
	fi
}

check_accepted "remote and branch push after ci-fast" "git push origin feat" refs/heads/feat origin feat
check_accepted "-u is allowed" "git push -u origin feat" refs/heads/feat -u origin feat
check_accepted "--set-upstream is allowed" "git push --set-upstream origin feat" refs/heads/feat --set-upstream origin feat
check_accepted "origin HEAD:refs/heads/x reaches git push unchanged" "git push origin HEAD:refs/heads/x" refs/heads/x origin HEAD:refs/heads/x

# --- rejected forms ------------------------------------------------------

check_rejected() {
	local label="$1" bad="$2"
	shift 2
	new_case
	stub_ci_fast || return 0
	run_push "$@"
	if [[ "$RC" -eq 0 ]]; then
		fail "$label: expected non-zero, got 0"
	elif [[ "$REMOTE_UNCHANGED" -ne 1 ]]; then
		fail "$label: remote changed"
	elif [[ -n "$(log)" ]]; then
		fail "$label: ci-fast or git push ran before rejection (log: $(log | tr '\n' '|'))"
	elif [[ -z "$ERR" ]] || ! grep -qF -- "$bad" <<<"$ERR"; then
		fail "$label: stderr does not name the rejected argument [$bad]: [$ERR]"
	else
		pass "$label"
	fi
}

check_rejected "--force is rejected before ci-fast" "--force" origin feat --force
check_rejected "-f is rejected before ci-fast" "-f" -f origin feat
check_rejected "--force-with-lease=<ref> is rejected before ci-fast" "--force-with-lease=feat" --force-with-lease=feat origin feat
check_rejected "--force-with-lease (bare) is rejected before ci-fast" "--force-with-lease" --force-with-lease origin feat
check_rejected "--force-if-includes is rejected before ci-fast" "--force-if-includes" --force-if-includes origin feat
check_rejected "bundled -uf is rejected before ci-fast" "-uf" -uf origin feat
check_rejected "abbreviated --forc is rejected before ci-fast" "--forc" --forc origin feat
check_rejected "--mirror is rejected before ci-fast" "--mirror" --mirror origin
check_rejected "--delete is rejected before ci-fast" "--delete" --delete origin feat
check_rejected "-d is rejected before ci-fast" "-d" -d origin feat
check_rejected "--prune is rejected before ci-fast" "--prune" --prune origin feat
check_rejected "--no-verify is rejected before ci-fast" "--no-verify" --no-verify origin feat
check_rejected "--receive-pack=<cmd> is rejected before ci-fast" "--receive-pack=true" --receive-pack=true origin feat
check_rejected "+ref is rejected before ci-fast" "+feat" origin +feat
check_rejected "+src:dst is rejected before ci-fast" "+feat:feat" origin +feat:feat
check_rejected ":branch is rejected before ci-fast" ":feat" origin :feat
check_rejected "a flag after valid arguments is rejected before ci-fast" "--force" origin feat --force

new_case
stub_ci_fast && {
	run_push origin "feat x"
	if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" && -n "$ERR" ]]; then
		pass "an argument holding whitespace fails with a message before ci-fast"
	else
		fail "whitespace argument: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# --- config and environment forces --------------------------------------

# check_rejected_forced LABEL WANT_TEXT SETUP...: a scratch clone with the
# forcing configuration applied by SETUP (a command run with WORK set); the
# push is rejected before ci-fast and the message names WANT_TEXT.
check_rejected_forced() {
	local label="$1" want="$2" setup="$3"
	new_case
	stub_ci_fast || return 0
	eval "$setup"
	run_push origin feat
	if [[ "$RC" -eq 0 ]]; then
		fail "$label: expected non-zero, got 0"
	elif [[ "$REMOTE_UNCHANGED" -ne 1 ]]; then
		fail "$label: remote changed"
	elif [[ -n "$(log)" ]]; then
		fail "$label: ci-fast or git push ran before rejection (log: $(log | tr '\n' '|'))"
	elif ! grep -qF -- "$want" <<<"$ERR"; then
		fail "$label: stderr does not name [$want]: [$ERR]"
	else
		pass "$label"
	fi
}

check_rejected_forced "remote.<name>.mirror=true is rejected before ci-fast" "remote.<name>.mirror" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.mirror true'
check_rejected_forced "a '+' remote.<name>.push refspec is rejected before ci-fast" "'+' (forced) refspec" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.push "+refs/heads/*:refs/heads/*"'
check_rejected_forced "a '+' refspec added as a second remote.<name>.push value is rejected" "'+' (forced) refspec" \
	'"$REAL_GIT" -C "$WORK" config --add remote.origin.push refs/heads/feat; "$REAL_GIT" -C "$WORK" config --add remote.origin.push "+refs/heads/x:refs/heads/x"'
check_rejected_forced "a delete refspec in remote.<name>.push is rejected before ci-fast" "delete refspec" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.push ":feat"'
check_rejected_forced "a delete refspec as a later remote.<name>.push value is rejected" "delete refspec" \
	'"$REAL_GIT" -C "$WORK" config --add remote.origin.push refs/heads/feat; "$REAL_GIT" -C "$WORK" config --add remote.origin.push ":old"'
check_rejected_forced "GIT_CONFIG_COUNT is rejected before ci-fast" "GIT_CONFIG_COUNT" \
	'export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=remote.origin.mirror GIT_CONFIG_VALUE_0=true'
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
check_rejected_forced "GIT_CONFIG_PARAMETERS is rejected before ci-fast" "GIT_CONFIG_PARAMETERS" \
	"export GIT_CONFIG_PARAMETERS=\"'remote.origin.mirror=true'\""
unset GIT_CONFIG_PARAMETERS

# GIT_CONFIG redirects `git config` reads but not `git push`: a forced refspec
# in the repository config must still be seen with GIT_CONFIG at an empty file.
: >"$SCRATCH/empty.gitconfig"
check_rejected_forced "a '+' remote.<name>.push hidden behind GIT_CONFIG is still rejected" "'+' (forced) refspec" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.push "+refs/heads/*:refs/heads/*"; export GIT_CONFIG="$SCRATCH/empty.gitconfig"'
unset GIT_CONFIG
check_rejected_forced "remote.<name>.mirror=true hidden behind GIT_CONFIG is still rejected" "remote.<name>.mirror" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.mirror true; export GIT_CONFIG="$SCRATCH/empty.gitconfig"'
unset GIT_CONFIG
check_rejected_forced "a mirror remote whose name holds a space is rejected" "remote.<name>.mirror" \
	'"$REAL_GIT" -C "$WORK" config "remote.a b.url" "$REMOTE"; "$REAL_GIT" -C "$WORK" config "remote.a b.mirror" true'

# The push config table: remote name (plain, holding a space) x push value
# (forced, delete, plain) x how the push picks the remote (an explicit
# argument, remote.pushDefault, branch.<name>.pushRemote). A name holding a
# space cannot be an argument (whitespace is rejected), so it is reached only
# through the two config selections. Forced and delete values are rejected
# before ci-fast in every cell; a plain value pushes.
config_cell() {
	local rname="$1" value="$2" sel="$3" want="$4" label
	label="remote '$rname', push '$value', selected by $sel"
	new_case
	stub_ci_fast || return 0
	if [[ "$rname" != origin ]]; then "$REAL_GIT" -C "$WORK" config "remote.$rname.url" "$REMOTE"; fi
	"$REAL_GIT" -C "$WORK" config "remote.$rname.push" "$value"
	case "$sel" in
	argument) run_push "$rname" feat ;;
	pushDefault)
		"$REAL_GIT" -C "$WORK" config remote.pushDefault "$rname"
		run_push
		;;
	pushRemote)
		"$REAL_GIT" -C "$WORK" config branch.feat.pushRemote "$rname"
		run_push
		;;
	esac
	if [[ "$want" == accept ]]; then
		local want_log="git push"
		[[ "$sel" != argument ]] || want_log="git push $rname feat"
		if [[ "$RC" -eq 0 && "$(log)" == "$(printf 'ci-fast\n%s' "$want_log")" ]] &&
			"$REAL_GIT" -C "$REMOTE" rev-parse --verify -q refs/heads/feat >/dev/null; then
			pass "$label: pushed"
		else
			fail "$label: want a push; rc $RC, log [$(log | tr '\n' '|')], stderr [$ERR]"
		fi
	elif [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]] && grep -qF -- "$want" <<<"$ERR"; then
		pass "$label: rejected before ci-fast"
	else
		fail "$label: want rejection naming [$want]; rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')], stderr [$ERR]"
	fi
}
for rname in origin "a b"; do
	for sel in argument pushDefault pushRemote; do
		[[ "$rname" == origin || "$sel" != argument ]] || continue
		config_cell "$rname" "+refs/heads/*:refs/heads/*" "$sel" "'+' (forced) refspec"
		config_cell "$rname" ":old" "$sel" "delete refspec"
		config_cell "$rname" "refs/heads/feat:refs/heads/feat" "$sel" accept
	done
done

# JUST_* variables reach the nested `just ci-fast` (from the environment or
# from .env through dotenv-load) and can make it exit 0 without a check.
check_rejected_forced "JUST_NO_DEPS in the environment is rejected before ci-fast" "JUST_NO_DEPS" \
	'export JUST_NO_DEPS=true'
unset JUST_NO_DEPS
check_rejected_forced "JUST_ALLOW_MISSING in the environment is rejected before ci-fast" "JUST_ALLOW_MISSING" \
	'export JUST_ALLOW_MISSING=true'
unset JUST_ALLOW_MISSING
check_rejected_forced "JUST_NO_DEPS from .env is rejected before ci-fast" "JUST_NO_DEPS" \
	'printf "JUST_NO_DEPS=true\n" >"$WORK/.env"'

# A non-forcing push refspec and an explicit mirror=false stay accepted.
new_case
stub_ci_fast && {
	"$REAL_GIT" -C "$WORK" config remote.origin.push "refs/heads/feat:refs/heads/feat"
	"$REAL_GIT" -C "$WORK" config remote.origin.mirror false
	run_push origin feat
	if [[ "$RC" -eq 0 && "$(log)" == "$(printf 'ci-fast\ngit push origin feat')" ]]; then
		pass "a non-forcing remote.<name>.push and mirror=false are accepted"
	else
		fail "non-forcing config: rc $RC, log [$(log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# --- what the push would do: refspec source x selection x form x remote state

# remote_state STATE: the remote's feat before the push. new: absent; ff: at
# main, so the local feat is one commit ahead; diverged: a commit the local
# feat does not contain, pushed from another clone.
remote_state() {
	case "$1" in
	new) ;;
	ff) "$REAL_GIT" -C "$WORK" push -q origin main:refs/heads/feat ;;
	diverged)
		local other="$SCRATCH/other$n"
		"$REAL_GIT" clone -q --template= "$REMOTE" "$other"
		"$REAL_GIT" -C "$other" checkout -q -b feat
		printf 'diverged\n' >"$other/diverged.txt"
		"$REAL_GIT" -C "$other" add -- diverged.txt
		"$REAL_GIT" -C "$other" commit -q -m diverged
		"$REAL_GIT" -C "$other" push -q origin feat
		;;
	esac
}

# effect_cell SOURCE SEL FORM STATE WANT: SOURCE is where the push refspec
# comes from (cmdline: `origin feat`; config: remote.<r>.push; legacy: a
# $GIT_DIR/remotes/<r> file; branches: a $GIT_DIR/branches/<r> file), SEL how
# the remote is picked (argument, pushDefault, pushRemote), FORM plain or
# forced (`+`). WANT is accept (ci-fast, then the push, remote feat = local
# feat) or reject (before ci-fast, remote unchanged).
effect_cell() {
	local src="$1" sel="$2" form="$3" state="$4" want="$5" rname spec gitdir label
	label="effect: source $src, selected by $sel, $form refspec, remote $state"
	new_case
	stub_ci_fast || return 0
	remote_state "$state"
	spec="refs/heads/feat:refs/heads/feat"
	[[ "$form" == plain ]] || spec="+$spec"
	gitdir="$("$REAL_GIT" -C "$WORK" rev-parse --absolute-git-dir)"
	rname=origin
	case "$src" in
	config) "$REAL_GIT" -C "$WORK" config remote.origin.push "$spec" ;;
	legacy)
		rname=fp
		mkdir -p "$gitdir/remotes"
		printf 'URL: %s\nPush: %s\n' "$REMOTE" "$spec" >"$gitdir/remotes/fp"
		;;
	branches)
		rname=bp
		mkdir -p "$gitdir/branches"
		printf '%s#feat\n' "$REMOTE" >"$gitdir/branches/bp"
		;;
	esac
	local args=()
	case "$sel" in
	argument)
		args=("$rname")
		[[ "$src" != cmdline ]] || args=(origin feat)
		;;
	pushDefault) "$REAL_GIT" -C "$WORK" config remote.pushDefault "$rname" ;;
	pushRemote) "$REAL_GIT" -C "$WORK" config branch.feat.pushRemote "$rname" ;;
	esac
	run_push ${args[@]+"${args[@]}"}
	local want_log="git push${args[*]:+ ${args[*]}}"
	if [[ "$want" == accept ]]; then
		if [[ "$RC" -eq 0 && "$(log)" == "$(printf 'ci-fast\n%s' "$want_log")" &&
		"$("$REAL_GIT" -C "$REMOTE" rev-parse -q --verify refs/heads/feat || true)" == "$("$REAL_GIT" -C "$WORK" rev-parse feat)" ]]; then
			pass "$label: pushed"
		else
			fail "$label: want a push; rc $RC, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
		fi
	elif [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]] && grep -q 'before ci-fast' <<<"$ERR"; then
		pass "$label: rejected before ci-fast"
	else
		fail "$label: want rejection before ci-fast; rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}
# A plain refspec pushes a new or fast-forward ref and is refused (by git's
# dry run) when the remote diverged; a forced one is refused in every state,
# including the fast-forward ones where the dry run alone would see no force.
for state in new ff diverged; do
	plain_want=accept
	[[ "$state" != diverged ]] || plain_want=reject
	effect_cell cmdline argument plain "$state" "$plain_want"
	effect_cell branches argument plain "$state" "$plain_want"
	for src in config legacy; do
		for sel in argument pushDefault pushRemote; do
			effect_cell "$src" "$sel" plain "$state" "$plain_want"
			effect_cell "$src" "$sel" forced "$state" reject
		done
	done
done

# The dry run is the effect check, not the refspec scan: a legacy remotes/
# file whose line git reads but the scan does not (a forced spec behind a
# prefix the scan skips) is still refused when git would force. `Push:`
# matches exactly, so a line git ignores (`push:`) changes nothing and the
# diverged remote makes the push fail the dry run as non-fast-forward.
new_case
stub_ci_fast && {
	remote_state diverged
	gitdir="$("$REAL_GIT" -C "$WORK" rev-parse --absolute-git-dir)"
	mkdir -p "$gitdir/remotes"
	printf 'URL: %s\npush: +refs/heads/feat:refs/heads/feat\nPush: refs/heads/feat:refs/heads/feat\n' "$REMOTE" >"$gitdir/remotes/fp"
	run_push fp
	if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]]; then
		pass "a legacy remotes/ line git ignores neither passes a force nor blocks the dry-run refusal"
	else
		fail "legacy ignored line: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# Every accepted push is checked twice: a dry run before ci-fast and one right
# before the real push, both with the same arguments.
new_case
stub_ci_fast && {
	run_push origin feat
	want="$(printf '%s\n' "git push --porcelain --dry-run --no-verify origin feat" ci-fast \
		"git push --porcelain --dry-run --no-verify origin feat" "git push origin feat")"
	if [[ "$RC" -eq 0 && "$(full_log)" == "$want" ]]; then
		pass "the push is dry-run before ci-fast and again right before git push"
	else
		fail "check order: rc $RC, log [$(full_log | tr '\n' '|')]"
	fi
}

# --- timing: what changes while ci-fast runs is checked again -------------

# during_case LABEL SETUP DURING ARGS...: SETUP runs before `just push`,
# DURING (with @WORK@ and @REMOTE@ replaced by this case's paths) runs inside
# the stubbed ci-fast after another clone moves the remote's feat. The push
# must be refused after ci-fast with the remote's feat still where it moved.
during_case() {
	local label="$1" setup="$2" during="$3" other
	shift 3
	new_case
	stub_ci_fast || return 0
	eval "$setup"
	during="${during//@WORK@/$WORK}"
	during="${during//@REMOTE@/$REMOTE}"
	other="$SCRATCH/during$n"
	"$REAL_GIT" clone -q --template= "$REMOTE" "$other"
	"$REAL_GIT" -C "$other" checkout -q -b feat
	printf 'remote moved\n' >"$other/moved.txt"
	"$REAL_GIT" -C "$other" add -- moved.txt
	"$REAL_GIT" -C "$other" commit -q -m moved
	local moved
	moved="$("$REAL_GIT" -C "$other" rev-parse HEAD)"
	STUB_DURING="'$REAL_GIT' -C '$other' push -q origin feat; $during" run_push "$@"
	if [[ "$RC" -ne 0 && "$(log)" == ci-fast && "$("$REAL_GIT" -C "$REMOTE" rev-parse refs/heads/feat)" == "$moved" ]] &&
		grep -q 'after ci-fast' <<<"$ERR"; then
		pass "$label"
	else
		fail "$label: rc $RC, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}
during_case "a '+' remote.<name>.push written during ci-fast is refused after ci-fast" \
	'"$REAL_GIT" -C "$WORK" config remote.origin.push refs/heads/feat:refs/heads/feat' \
	"'$REAL_GIT' -C '@WORK@' config --replace-all remote.origin.push +refs/heads/feat:refs/heads/feat" \
	origin
during_case "a forced legacy remotes/ file written during ci-fast is refused after ci-fast" \
	'mkdir -p "$WORK/.git/remotes"; printf "URL: %s\nPush: refs/heads/feat:refs/heads/feat\n" "$REMOTE" >"$WORK/.git/remotes/fp"' \
	"printf 'URL: %s\nPush: +refs/heads/feat:refs/heads/feat\n' '@REMOTE@' >'@WORK@/.git/remotes/fp'" \
	fp
during_case "a remote that diverges during ci-fast is refused by the second dry run" ':' ':' origin feat

# --- environment: this script's and the one ci-fast will run with ---------

EVIL="$SCRATCH/evil.sh"
cat >"$EVIL" <<EVILEOF
: >"$SCRATCH/evil.ran"
git() { :; }
just() { :; }
EVILEOF

# BASH_ENV in the caller's environment: the recipe removes it before bash
# starts, so the push goes through the real checks and the file never runs.
rm -f "$SCRATCH/evil.ran"
new_case
stub_ci_fast && {
	BASH_ENV="$EVIL" run_push origin feat
	if [[ "$RC" -eq 0 && "$(log)" == "$(printf 'ci-fast\ngit push origin feat')" && ! -e "$SCRATCH/evil.ran" ]]; then
		pass "BASH_ENV in the environment never runs: the real ci-fast stub and push run"
	else
		fail "BASH_ENV in the environment: rc $RC, ran $([[ -e "$SCRATCH/evil.ran" ]] && echo yes || echo no), log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# env_rejected LABEL WANT_TEXT SETUP: rejected before ci-fast, the evil file
# never ran, and stderr names WANT_TEXT.
env_rejected() {
	local label="$1" want="$2" setup="$3"
	rm -f "$SCRATCH/evil.ran" "$SCRATCH/fn.ran"
	new_case
	stub_ci_fast || return 0
	eval "$setup"
	run_push origin feat
	PUSH_FLAGS="" PUSH_ENV=""
	if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" && ! -e "$SCRATCH/evil.ran" && ! -e "$SCRATCH/fn.ran" ]] &&
		grep -qF -- "$want" <<<"$ERR"; then
		pass "$label"
	else
		fail "$label: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}
env_rejected "BASH_ENV in .env is rejected before ci-fast and never runs" BASH_ENV \
	'printf "BASH_ENV=%s\n" "$EVIL" >"$WORK/.env"'
env_rejected "ENV in .env is rejected before ci-fast" "ENV" \
	'printf "ENV=%s\n" "$EVIL" >"$WORK/.env"'
env_rejected "SHELLOPTS in .env is rejected before ci-fast" SHELLOPTS \
	'printf "SHELLOPTS=xtrace\n" >"$WORK/.env"'
env_rejected "JUST_DRY_RUN in .env behind an outer --no-dotenv is rejected (ci-fast would load it)" JUST_DRY_RUN \
	'printf "JUST_DRY_RUN=true\n" >"$WORK/.env"; PUSH_FLAGS=--no-dotenv'
env_rejected "JUST_NO_DEPS in .env behind an outer --dotenv-path is rejected (ci-fast would load it)" JUST_NO_DEPS \
	'printf "JUST_NO_DEPS=true\n" >"$WORK/.env"; : >"$SCRATCH/empty.env"; PUSH_FLAGS="--dotenv-path $SCRATCH/empty.env"'
env_rejected "GIT_EXEC_PATH is rejected before ci-fast" GIT_EXEC_PATH \
	'PUSH_ENV="GIT_EXEC_PATH=$SCRATCH"'

# An exported function named git or just could replace them inside the guard
# or ci-fast. bash imports it before the script's first line, so the script
# refuses to start; run directly it is the same. It never runs either way.
FN_DEF="BASH_FUNC_just%%=() { : >\"$SCRATCH/fn.ran\"; }"
if [[ "$(env "$FN_DEF" "$BASH" -c 'type -t just' 2>/dev/null)" != function ]]; then
	fail "precondition: this bash does not import BASH_FUNC_name%% functions"
fi
rm -f "$SCRATCH/fn.ran"
new_case
stub_ci_fast && {
	set +e
	(cd "$WORK" && env "$FN_DEF" PATH="$STUB_BIN:$PATH" "$BASH" "$WORK/scripts/just-push.sh" origin feat) >"$SCRATCH/out" 2>"$SCRATCH/err"
	RC=$?
	set -e
	ERR="$(cat "$SCRATCH/err")"
	if [[ "$RC" -eq 2 && -z "$(log)" && ! -e "$SCRATCH/fn.ran" ]] && grep -qF 'exported shell functions' <<<"$ERR"; then
		pass "an exported function makes the script refuse to start"
	else
		fail "exported function, script run directly: rc $RC, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}
rm -f "$SCRATCH/fn.ran"
new_case
stub_ci_fast && {
	PUSH_ENV="$FN_DEF" run_push origin feat
	PUSH_ENV=""
	# On a host whose sh drops the odd-named variable (dash) the push goes
	# through the real checks; where it survives (bash as sh) it is refused.
	if [[ -e "$SCRATCH/fn.ran" ]]; then
		fail "an exported function ran under just push"
	elif [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]] && grep -qF 'exported shell functions' <<<"$ERR"; then
		pass "an exported function under just push is refused and never runs"
	elif [[ "$RC" -eq 0 && "$(log)" == "$(printf 'ci-fast\ngit push origin feat')" ]]; then
		pass "an exported function under just push never reaches the guard (sh dropped it); the real checks ran"
	else
		fail "exported function under just push: rc $RC, log [$(full_log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# --- failure and ordering ------------------------------------------------

new_case
stub_ci_fast && {
	STUB_FAIL=1 run_push origin feat
	if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && "$(log)" == "ci-fast" ]]; then
		pass "a failing ci-fast exits non-zero and never runs git push"
	else
		fail "failing ci-fast: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')]"
	fi
	if grep -q 'core' <<<"$ERR"; then
		pass "a failing ci-fast prints the failing group on stderr"
	else
		fail "failing ci-fast stderr does not name the group: [$ERR]"
	fi
}

new_case
stub_ci_fast && {
	other="$SCRATCH/other$n"
	"$REAL_GIT" clone -q --template= "$REMOTE" "$other"
	"$REAL_GIT" -C "$other" checkout -q -b feat
	printf 'diverged\n' >"$other/diverged.txt"
	"$REAL_GIT" -C "$other" add -- diverged.txt
	"$REAL_GIT" -C "$other" commit -q -m diverged
	"$REAL_GIT" -C "$other" push -q origin feat
	run_push origin feat
	if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]] && grep -qF 'would not go through' <<<"$ERR"; then
		pass "a non-fast-forward push is refused by the dry run before ci-fast and leaves the remote unchanged"
	else
		fail "non-fast-forward: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')], stderr [$ERR]"
	fi
}

# --- real ci-fast --------------------------------------------------------

new_case
printf 'import os\n' >"$WORK/zz_lint_error.py"
"$REAL_GIT" -C "$WORK" add -- zz_lint_error.py
"$REAL_GIT" -C "$WORK" commit -q -m "lint error"
run_push origin feat
if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]]; then
	pass "the real ci-fast fails on a lint error: non-zero, no git push, remote unchanged"
else
	fail "real ci-fast on a lint error: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')]"
fi
if grep -q 'core' <<<"$ERR"; then
	pass "the real ci-fast failure names the core group on stderr"
else
	fail "real ci-fast failure does not name the group on stderr: [$ERR]"
fi
# The lint error is the cause: ruff names the planted file and rule.
if grep -qF 'zz_lint_error.py' "$SCRATCH/out" "$SCRATCH/err" && grep -qE 'F401' "$SCRATCH/out" "$SCRATCH/err"; then
	pass "the real ci-fast failure is the planted lint error (ruff F401 on zz_lint_error.py)"
else
	fail "the real ci-fast failed without naming the planted lint error: [$(cat "$SCRATCH/out" "$SCRATCH/err" | tail -20)]"
fi

# The real ci-fast is `ci-fast: (ci-group "core")`, a dependency only: under
# an inherited JUST_NO_DEPS it would exit 0 without running a check and the
# lint error below would be pushed.
new_case
printf 'import os\n' >"$WORK/zz_lint_error.py"
"$REAL_GIT" -C "$WORK" add -- zz_lint_error.py
"$REAL_GIT" -C "$WORK" commit -q -m "lint error"
JUST_NO_DEPS=true run_push origin feat
if [[ "$RC" -ne 0 && "$REMOTE_UNCHANGED" -eq 1 && -z "$(log)" ]] && grep -qF JUST_NO_DEPS <<<"$ERR"; then
	pass "the real ci-fast under an inherited JUST_NO_DEPS: rejected, no git push, remote unchanged"
else
	fail "real ci-fast with JUST_NO_DEPS: rc $RC, remote unchanged $REMOTE_UNCHANGED, log [$(log | tr '\n' '|')], stderr [$ERR]"
fi

# --- no hook installed ---------------------------------------------------

for d in "$SCRATCH"/work*; do
	hook="$("$REAL_GIT" -C "$d" rev-parse --git-path hooks/pre-push)"
	case "$hook" in /*) ;; *) hook="$d/$hook" ;; esac
	if [[ -e "$hook" ]]; then
		fail "a pre-push hook exists after just push in $(basename "$d"): $hook"
		hook_found=1
	fi
done
if [[ -z "${hook_found:-}" ]]; then
	pass "no file exists at the pre-push hook path in any scratch clone after just push"
fi

if grep -qE 'pre-push' .pre-commit-config.yaml; then
	fail ".pre-commit-config.yaml mentions a pre-push stage"
else
	pass ".pre-commit-config.yaml has no pre-push stage"
fi

# Comment lines are skipped: just-push.sh names core.hooksPath among its known
# limits, and a comment configures nothing.
hook_hits="$(grep -rnE 'core\.hooksPath|--hook-type[ =]+pre-push|hooks/pre-push|install-hooks|pre-commit install' justfile scripts 2>/dev/null |
	grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
if [[ -z "$hook_hits" ]]; then
	pass "no recipe or script installs a hook (core.hooksPath, --hook-type pre-push, hooks/pre-push)"
else
	fail "recipe or script installs or configures a hook: $hook_hits"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
