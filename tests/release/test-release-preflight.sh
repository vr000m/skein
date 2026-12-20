#!/usr/bin/env bash
# Behaviour tests for lib/release-preflight.sh (Phase 2 of
# docs/dev_plans/20261206-feature-release-preflight.md).
#
# Git honours protected system and global config. The suite pins fixture config
# and runs under `env -i` with a fixed minimal PATH (a directory holding only
# the tools the reused section helpers launch: awk, cmp, tr, mktemp and rm, plus
# a `gh` deny-shim that records any call; Decision 9) and pinned RELEASE_GIT /
# RELEASE_JQ. Around each run the harness snapshots `git status --porcelain`,
# HEAD, `git for-each-ref` and a digest of files and directories in the repo (.git
# included), then asserts they are unchanged, that the shim saw no `gh` call and
# that the script left no scratch directory behind.
#
# Expected JSON lives in tests/release/fixtures/preflight/expected/ (outside
# golden/, so the frozen golden row_keys are untouched). A missing expected
# file fails the case; RELEASE_PREFLIGHT_WRITE_EXPECTED=1 writes missing files
# only (never overwrites), for a reviewed first capture of a new case.
#
# Groups (PF_GROUP runs one; the mutation children use it): base, cl, mf, lk,
# ar, ev, s4, verdict, git-env, so, diff. The setup group runs only scratch setup.
# The suite ends with one mutation per check (changelog,
# manifest, lockfile, notes-size) plus a write, an unpinned-tool and a `gh` mutation, each run
# against a scratch copy of lib/ to prove the cases above can fail.
#
# Overrides: RELEASE_LIB_DIR points at a scratch lib/ copy.

# `A && pass || bad` is the suite idiom; pass never fails. SC2016: the awk
# mutation programs are single-quoted on purpose.
# shellcheck disable=SC2015,SC2016
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LIB="${RELEASE_LIB_DIR:-$ROOT/plugins/skein-codex/skills/release/lib}"
FIX="$HERE/fixtures/preflight"
EXPECTED="$FIX/expected"
PF_GROUP="${PF_GROUP:-}"
case "$PF_GROUP" in
'' | base | cl | mf | lk | ar | ev | s4 | verdict | git-env | so | diff | setup) ;;
*)
	printf "test-release-preflight.sh: unknown group '%s'\n" "$PF_GROUP" >&2
	exit 2
	;;
esac
# shellcheck source=tests/release/lib.sh disable=SC1091
. "$HERE/lib.sh"
test_clean_git_env

fail=0 case_bad=0
pass() { echo "PASS: $1"; }
bad() {
	echo "FAIL: $1" >&2
	fail=1 case_bad=1
	# A mutation child only needs its first failure; stop there.
	[[ -z "${PF_FAIL_FAST:-}" ]] || exit 1
}
in_group() { [[ -z "$PF_GROUP" || "$PF_GROUP" == "$1" ]]; }

real() { python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$(command -v "$1")"; }
JQ_REAL="$(real jq)"
GIT_REAL="$(real git)"
TMP="$(test_scratch "${TMPDIR:-/tmp}/skein-preflight.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT
physical_tmp="$(cd -P "$TMP" && pwd -P)" && [[ "$physical_tmp" == /* && -d "$physical_tmp" ]] || exit 2
TMP="$physical_tmp"

REPOS="$TMP/repos" CLD="$TMP/cl" SCR="$TMP/scratch" OUTD="$TMP/out" EXE="$TMP/exe" MINBIN="$TMP/minbin"
GH_LOG="$TMP/gh-calls.log"
mkdir -p "$REPOS" "$CLD" "$SCR" "$OUTD" "$EXE" "$MINBIN" "$TMP/home" || exit 2
[[ "$PF_GROUP" != setup ]] || exit 0

# --- the minimal PATH and the gh deny-shim -----------------------------------
for tool in awk cmp tr mktemp rm; do
	path="$(command -v "$tool")" || {
		bad "setup: $tool is not on PATH"
		continue
	}
	ln -s "$path" "$MINBIN/$tool"
done
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\nexit 99\n' "$GH_LOG" >"$MINBIN/gh"
chmod +x "$MINBIN/gh"

# --- pinned-executable stand-ins ---------------------------------------------
GIT_FIXTURE="$EXE/git-fixture"
# Stand in for Git's installed system config. Leave inherited Git overrides
# visible here so the tests can catch a regression in the product's scrubbing.
printf '#!/bin/sh\nGIT_CONFIG_SYSTEM="${GIT_CONFIG_SYSTEM:-${SYSTEM_CONFIG:-/dev/null}}" GIT_TEST_ASSUME_DIFFERENT_OWNER="${ASSUME_OTHER_OWNER:-0}" exec "%s" "$@"\n' \
	"$GIT_REAL" >"$GIT_FIXTURE"
chmod +x "$GIT_FIXTURE" || exit 2
printf '#!/bin/sh\nexit 0\n' >"$EXE/nonexec"
chmod 644 "$EXE/nonexec"
ln -s "$GIT_REAL" "$EXE/git-link"
ln -s "$JQ_REAL" "$EXE/jq-link"
printf '#!/bin/sh\nexit 127\n' >"$EXE/jq127"
chmod +x "$EXE/jq127"
cat >"$EXE/jq-read-prefix" <<'SH'
#!/bin/bash
IFS= read -r -n 1 byte || exit 2
[[ "$byte" == '{' ]] || exit 2
printf 'true\n'
SH
chmod +x "$EXE/jq-read-prefix" || exit 2

# --- harness -----------------------------------------------------------------
if command -v sha256sum >/dev/null 2>&1; then SHA256=(sha256sum); else SHA256=(shasum -a 256); fi
sum256() { "${SHA256[@]}" | awk '{print $1}'; }

# snapshot <repo> [extra-file...] includes Git state, file contents, symlink
# targets and entry modes under the repo (.git included).
snapshot() {
	local r="$1"
	shift
	{
		"$GIT_REAL" --no-optional-locks -C "$r" status --porcelain 2>&1
		"$GIT_REAL" --no-optional-locks -C "$r" rev-parse HEAD 2>&1
		"$GIT_REAL" --no-optional-locks -C "$r" for-each-ref 2>&1
		python3 - "$r" "$@" <<'PY'
import hashlib
import json
import os
import stat
import sys

root, *extra = sys.argv[1:]

def entry(path):
    mode = os.lstat(path).st_mode
    data = None
    if stat.S_ISLNK(mode):
        data = os.readlink(path)
    elif stat.S_ISREG(mode):
        digest = hashlib.sha256()
        with open(path, 'rb') as file:
            for block in iter(lambda: file.read(65536), b''):
                digest.update(block)
        data = digest.hexdigest()
    print(json.dumps((path, mode, data)))

def walk_error(error):
    raise error

entry(root)
for parent, dirs, files in os.walk(root, onerror=walk_error):
    dirs.sort()
    for name in sorted(dirs + files):
        entry(os.path.join(parent, name))
for path in extra:
    if os.path.lexists(path):
        entry(path)
PY
	} | sum256
}

# Per-call knobs. Scalars may be set with a command prefix (`VER=1.2.4 t ...`);
# the arrays and RAWSET are cleared by `t` after every case.
SITE=preflight VER=1.2.3 CL='' HEADSHA='' E_GIT="$GIT_FIXTURE" E_JQ="$JQ_REAL"
EXTRA=() RAW=() RAWSET=''
INJECT=() RUNNER=()
OUT='' ERR='' RC=0
CASES=0
STD_CHECKS='changelog-section manifest-versions lockfile-churn notes-size'

# raw <args...> / extra <args...> : set the next case's argv (RAW replaces the
# standard argv; EXTRA is appended to it).
raw() {
	RAWSET=1
	RAW=("$@")
}
extra() { EXTRA=("$@"); }

# run_script <args...> : the script under env -i. Sets OUT, ERR, RC.
run_script() {
	local -a envv=(PATH="$MINBIN" HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config" TMPDIR="$SCR" LC_ALL=C)
	[[ "$E_GIT" == UNSET ]] || envv+=(RELEASE_GIT="$E_GIT")
	[[ "$E_JQ" == UNSET ]] || envv+=(RELEASE_JQ="$E_JQ")
	OUT="$(env -i "${envv[@]}" ${INJECT[@]+"${INJECT[@]}"} ${RUNNER[@]+"${RUNNER[@]}"} "$LIB/release-preflight.sh" "$@" 2>"$TMP/stderr")"
	RC=$?
	ERR="$(cat "$TMP/stderr")"
}

jqc() {
	# A normal parse collapses duplicate keys. Require a lossless stream round trip.
	"$JQ_REAL" -ncSe --stream '
		[inputs] as $events
		| [$events | fromstream(.[])] as $docs
		| select(($docs | length) == 1 and ($docs[0] | type) == "object"
			and $events == ($docs[0] | [tostream]))
		| $docs[0]
	' 2>/dev/null
}

golden_matches() {
	local actual expected
	actual="$(jqc <<<"$1")" && expected="$(jqc <<<"$2")" && [[ "$actual" == "$expected" ]]
}

# t <name> <repo> <rc> <rows> [gate] [fixture] : run one case and assert the exit code,
# the row statuses ("-" for rows:null), failed_gate (default: the first failing
# check, else null), stderr shape, the expected JSON file, read-only state and
# zero gh calls.
t() {
	local name="$1" repo="$2" want_rc="$3" want_rows="$4" want_gate="${5-}"
	local -a args
	local before after cl got_rows got_names got_gate exp_names want_rc_row exp="$EXPECTED/${6:-$name}.json" aborted=''
	case_bad=0
	cl="${CL:-$repo/CHANGELOG.md}"
	if [[ -n "$RAWSET" ]]; then
		args=("${RAW[@]+"${RAW[@]}"}")
	else
		args=(--site "$SITE" --repo "${REPO_ARG:-$repo}" --head-sha "${HEADSHA:-$("$GIT_REAL" -C "$repo" rev-parse HEAD)}" --version "$VER")
		[[ "$SITE" != preflight ]] || args+=(--changelog "$cl")
		args+=("${EXTRA[@]+"${EXTRA[@]}"}")
	fi
	: >"$GH_LOG"
	rm -f -- "$TMP/stderr"
	before="$(snapshot "$repo" "$cl")" || {
		bad "$name: could not read the initial snapshot"
		return
	}
	run_script ${args[@]+"${args[@]}"}
	after="$(snapshot "$repo" "$cl")" || {
		bad "$name: could not read the final snapshot"
		return
	}
	EXTRA=() RAW=() RAWSET='' INJECT=() RUNNER=()
	CASES=$((CASES + 1))

	[[ "$RC" == "$want_rc" ]] || bad "$name: exit $RC, want $want_rc (stderr: $ERR)"
	if ! "$JQ_REAL" -e . >/dev/null 2>&1 <<<"$OUT" || [[ "$(wc -l <<<"$OUT" | tr -d ' ')" != 1 ]]; then
		bad "$name: stdout is not exactly one JSON object: $OUT"
		return
	fi
	[[ "$("$JQ_REAL" -r '.exit_code' <<<"$OUT")" == "$RC" && "$("$JQ_REAL" -r '.script' <<<"$OUT")" == release-preflight ]] ||
		bad "$name: exit_code/script fields disagree with the process"
	[[ "$("$JQ_REAL" -r 'keys_unsorted|join(",")' <<<"$OUT")" == case,decision,exit_code,failed_gate,rows,script,site ]] ||
		bad "$name: unexpected key set"

	if [[ "$want_rc" == 2 || "$want_gate" == bad-arguments ]]; then
		aborted=1
		[[ $'\n'"$ERR" == *$'\n'"release-preflight.sh: "* ]] || bad "${name}: abort must explain itself on stderr (got '$ERR')"
		[[ "$("$JQ_REAL" -r '.decision' <<<"$OUT")" != passed ]] || bad "${name}: an aborted run must not say passed"
	else
		[[ "$want_rows" == *fail* ]] && want_rc_row=1 || want_rc_row=0
		[[ "$want_rc_row" == "$RC" ]] || bad "${name}: a fail row must exit 1 and nothing else may (rc=$RC rows=$want_rows)"
		[[ -z "$ERR" ]] || bad "${name}: stderr must be empty on a normal verdict (got '$ERR')"
	fi
	if [[ "$want_rows" == "-" ]]; then
		got_rows="$("$JQ_REAL" -c '.rows' <<<"$OUT")"
		[[ "$got_rows" == null ]] || bad "$name: rows should be null, got $got_rows"
	else
		got_rows="$("$JQ_REAL" -r '[.rows[].status]|join(" ")' <<<"$OUT")"
		got_names="$("$JQ_REAL" -r '[.rows[].check]|join(" ")' <<<"$OUT")"
		if [[ "$SITE" == step4-manifest ]]; then
			exp_names=manifest-versions
		elif [[ -n "$aborted" && "$want_rows" != *deferred ]]; then
			exp_names=changelog-section
			[[ "$want_rows" != *' '* ]] || exp_names+=' manifest-versions'
		else
			exp_names="$STD_CHECKS"
		fi
		[[ "$got_rows" == "$want_rows" ]] || bad "$name: row statuses '$got_rows', want '$want_rows'"
		[[ "$got_names" == "$exp_names" ]] || bad "$name: check order '$got_names', want '$exp_names'"
		if [[ -z "$want_gate" ]]; then
			want_gate="$("$JQ_REAL" -r '[.rows[]|select(.status=="fail")|.check][0] // "null"' <<<"$OUT")"
		fi
	fi
	got_gate="$("$JQ_REAL" -r '.failed_gate // "null"' <<<"$OUT")"
	[[ "$got_gate" == "${want_gate:-null}" ]] || bad "${name}: failed_gate '$got_gate', want '${want_gate:-null}'"

	if [[ -f "$exp" ]]; then
		golden_matches "$OUT" "$(<"$exp")" || bad "$name: output differs from $exp: $OUT"
	elif [[ -n "${RELEASE_PREFLIGHT_WRITE_EXPECTED:-}" ]]; then
		"$JQ_REAL" -S . <<<"$OUT" >"$exp"
	else
		bad "$name: no expected file $exp"
	fi

	[[ "$before" == "$after" ]] || bad "$name: the repo (or the CHANGELOG) changed during the run"
	[[ ! -s "$GH_LOG" ]] || bad "$name: gh was called: $(cat "$GH_LOG")"
	if [[ -n "${EXPECT_SCRATCH_LEAK:-}" ]]; then
		[[ "$(ls -A "$SCR")" == release-preflight.* ]] || bad "$name: cleanup fault did not leave the allocated directory"
		rm -rf -- "$SCR"/release-preflight.*
	else
		[[ -z "$(ls -A "$SCR")" ]] || bad "$name: scratch space left behind in TMPDIR"
	fi
	[[ "$case_bad" == 0 ]] && pass "$name"
	return 0
}

# --- fixture builders --------------------------------------------------------
# mk <name> <profile> [<path> <content>]... : build a profile repo, apply the
# path/content overrides in one extra commit. Sets R.
mk() {
	local name="$1" profile="$2"
	shift 2
	R="$REPOS/$name"
	release_build_preflight_repo "$profile" "$R" || {
		bad "build $name"
		return 1
	}
	if (($#)); then
		while (($#)); do
			release_pf_write "$R" "$1" "$2"
			shift 2
		done
		release_pf_commit "$R" "variant $name" || bad "commit $name"
	fi
}

# cl <name> <printf-format> : write $CLD/<name>.md.
cl() {
	# shellcheck disable=SC2059
	printf -- "$2" >"$CLD/$1.md"
}

H='# Changelog\n\n'
NEW='## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing.\n\n'
OLD='## [1.2.2] - 2025-12-01\n\n- Old.\n'

cl missing-section "$H$OLD"
cl empty-section "$H"'## [1.2.3] - 2026-01-01\n\n'"$OLD"
cl en-dash "$H"'## [1.2.3] \xe2\x80\x93 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl spaces-in-brackets "$H"'## [ 1.2.3 ] - 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl three-space-indent "$H"'   ## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl compare-only "$H"'## [1.2.3] - 2026-01-01\n\n**Full diff:** https://x.invalid/a\n**Full changelog:** https://x.invalid/b\n\n'"$OLD"
cl nul "$H"'## [1.2.3] - 2026-01-01\n\n### Added\n\n- Th\000ing.\n\n'"$OLD"
cl invalid-utf8 "$H"'## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing \xff.\n\n'"$OLD"
cl four-space-indent "$H"'    ## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl link-heading "$H"'## [1.2.3](https://x.invalid/c) - 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl prefix-version "$H"'## [1.2.30] - 2026-01-01\n\n### Added\n\n- Thing.\n\n'"$OLD"
cl nul-in-other-release "$H$NEW"'## [1.2.2] - 2025-12-01\n\n- Ol\000d.\n'
cl crlf-src "$H$NEW$OLD"
awk '{printf "%s\r\n", $0}' "$CLD/crlf-src.md" >"$CLD/crlf.md" && mv "$CLD/crlf-src.md" "$TMP/crlf-src.md"
cl only-internal "$H"'## [1.2.3] - 2026-01-01\n\n### Internal\n\n- Plumbing.\n\n'"$OLD"
cl added-and-internal "$H"'## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing.\n\n### Internal\n\n- Plumbing.\n\n'"$OLD"
cl nul-in-excluded "$H"'## [1.2.3] - 2026-01-01\n\n### Added\n\n- Thing.\n\n### Internal\n\n- Plumb\000ing.\n\n'"$OLD"
cl compose "$H"'## [1.2.3] - 2026-01-01\n\nProse line.\n\n### Added\n\n- Thing.\n\n**Full diff:** https://x.invalid/a\n\n### Internal\n\n- Plumbing.\n\n'"$OLD"
cl v130 "$H"'## [1.3.0] - 2026-02-01\n\n### Added\n\n- Newer.\n\n'"$NEW$OLD"
cl ok "$H$NEW$OLD"

M() { printf '{"name":"demo","version":"%s"}\n' "$1"; }
CM=.claude-plugin/plugin.json PM=plugins/demo/.claude-plugin/plugin.json XM=plugins/demo/.codex-plugin/plugin.json

# --- base: the happy path, and the harness proving itself --------------------
mk ok ok
R_OK="$R"
mk bare bare
R_BARE="$R"
if in_group base; then
	canonical='{"rows":[{"check":"a"}]}'
	golden_matches "$canonical" '{ "rows": [ { "check": "a" } ] }' ||
		bad 'golden comparer: equivalent documents should match'
	for duplicate in '{"rows":[],"rows":[{"check":"a"}]}' '{"rows":[{"check":"b","che\u0063k":"a"}]}'; do
		! golden_matches "$duplicate" "$canonical" && ! golden_matches "$canonical" "$duplicate" ||
			bad "golden comparer: accepted a duplicate key on one side: $duplicate"
	done
	[[ "$case_bad" != 0 ]] || pass 'golden comparer: duplicate keys are rejected on either side'

	mkdir -p "$TMP/setup-bin" || exit 2
	cat >"$TMP/setup-bin/mktemp" <<'EOF'
#!/bin/sh
case "$SETUP_OUTCOME" in
ok | mkdir-fails) exec "$REAL_MKTEMP" "$@" ;;
exec-fails) exit 127 ;;
empty) exit 0 ;;
relative) printf 'relative\n' ;;
missing) printf '%s/missing\n' "$TMPDIR" ;;
root) printf '/\n' ;;
file) printf '%s/setup-bin/mktemp\n' "$TMPDIR" ;;
esac
EOF
	cat >"$TMP/setup-bin/mkdir" <<'EOF'
#!/bin/sh
: >"$TMPDIR/setup-mkdir-called"
[ "$SETUP_OUTCOME" = ok ] || exit 73
exec "$REAL_MKDIR" "$@"
EOF
	chmod +x "$TMP/setup-bin/"{mktemp,mkdir} || exit 2
	real_mktemp="$(command -v mktemp)" real_mkdir="$(command -v mkdir)"
	while read -r setup_outcome setup_want_rc setup_mkdir_called; do
		rm -f "$TMP/setup-mkdir-called"
		setup_log="$(PATH="$TMP/setup-bin:$PATH" TMPDIR="$TMP" PF_GROUP=setup SETUP_OUTCOME="$setup_outcome" \
			REAL_MKTEMP="$real_mktemp" REAL_MKDIR="$real_mkdir" bash "${BASH_SOURCE[0]}" 2>&1)"
		setup_rc=$?
		setup_called=no
		[[ ! -e "$TMP/setup-mkdir-called" ]] || setup_called=yes
		[[ "$setup_rc" == "$setup_want_rc" && "$setup_called" == "$setup_mkdir_called" ]] &&
			pass "setup-$setup_outcome" || bad "setup-$setup_outcome: exit=$setup_rc, mkdir-called=$setup_called: $setup_log"
	done <<'EOF'
ok 0 yes
exec-fails 2 no
empty 2 no
relative 2 no
missing 2 no
root 2 no
file 2 no
mkdir-fails 2 yes
EOF
	chmod 600 "$R_OK/.git/config" || exit 2
	t ok-all-pass "$R_OK" 0 "ok ok skip deferred"
	t ok-bare-repo "$R_BARE" 0 "ok skip skip deferred"
	unknown_out="$(PF_GROUP=unknown bash "${BASH_SOURCE[0]}" 2>&1)"
	unknown_rc=$?
	[[ "$unknown_rc" == 2 && "$unknown_out" == *"unknown group 'unknown'"* ]] &&
		pass "base: unknown group rejected" || bad "base: unknown group exited $unknown_rc: $unknown_out"
fi

# --- cl: CHANGELOG section ---------------------------------------------------
if in_group cl; then
	CL="$CLD/ok.md" t cl-ok "$R_OK" 0 "ok ok skip deferred"
	CL="$FIX/CHANGELOG.md" t cl-fixture "$R_OK" 0 "ok ok skip deferred"
	CL="$CLD/missing-section.md" t cl-missing-section "$R_OK" 1 "fail ok skip deferred"
	INJECT=(SECTION_SRC="$CLD/ok.md")
	CL="$CLD/missing-section.md" t cl-inherited-section-src "$R_OK" 1 "fail ok skip deferred" '' cl-missing-section
	CL="$CLD/no-such-file.md" t cl-missing-file "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/absent/nested/CHANGELOG.md" t cl-missing-parent "$R_OK" 1 "fail ok skip deferred" '' cl-missing-file
	CL="$CLD/empty-section.md" t cl-empty-section "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/en-dash.md" t cl-en-dash "$R_OK" 0 "ok ok skip deferred"
	CL="$CLD/spaces-in-brackets.md" t cl-spaces-in-brackets "$R_OK" 0 "ok ok skip deferred"
	CL="$CLD/three-space-indent.md" t cl-three-space-indent "$R_OK" 0 "ok ok skip deferred"
	CL="$CLD/crlf.md" t cl-crlf "$R_OK" 0 "ok ok skip deferred"
	CL="$CLD/compare-only.md" t cl-compare-only "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/nul.md" t cl-nul "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/invalid-utf8.md" t cl-invalid-utf8 "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/four-space-indent.md" t cl-four-space-indent "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/link-heading.md" t cl-link-heading "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/prefix-version.md" t cl-prefix-version "$R_OK" 1 "fail ok skip deferred"
	CL="$CLD/nul-in-other-release.md" t cl-nul-in-other-release "$R_OK" 0 "ok ok skip deferred"
	# The CHANGELOG is read from the working tree, not the commit: a worktree
	# edit that adds the section passes, even though HEAD's copy lacks it.
	mk cl-worktree-section ok
	cp "$CLD/missing-section.md" "$R/CHANGELOG.md"
	release_pf_commit "$R" "changelog without 1.2.3" || bad "commit cl-worktree-section"
	cp "$CLD/ok.md" "$R/CHANGELOG.md"
	t cl-worktree-section "$R" 0 "ok ok skip deferred"

	# Templates: committed .release-template.json (exclusions, validation).
	mk cl-tpl-exclude ok .release-template.json '{"excluded_sections":["### Internal"]}'
	R_EXCL="$R"
	CL="$CLD/only-internal.md" t cl-tpl-only-excluded "$R_EXCL" 1 "fail ok skip deferred"
	CL="$CLD/added-and-internal.md" t cl-tpl-excluded-with-other "$R_EXCL" 0 "ok ok skip deferred"
	CL="$CLD/nul-in-excluded.md" t cl-tpl-nul-in-excluded "$R_EXCL" 0 "ok ok skip deferred"
	CL="$CLD/nul.md" t cl-tpl-nul-published "$R_EXCL" 1 "fail ok skip deferred"
	mk cl-tpl-plain ok .release-template.json '{"title_format":"bare"}'
	t cl-tpl-valid-no-exclusions "$R" 0 "ok ok skip deferred"
	CL="$CLD/no-such-file.md" t cl-tpl-missing-file "$R" 1 "fail ok skip deferred"
	cl accented-heading "$H"'## [1.2.3] - 2026-01-01\n\n### Pr\xc3\xa9face\n\n- Thing.\n\n'"$OLD"
	for template_shape in exclusions plain; do
		while IFS='|' read -r sample bytes; do
			name="cl-tpl-bytes-$template_shape-$sample"
			mk "$name" ok || exit 2
			template="$R/.release-template.json"
			if [[ "$template_shape" == exclusions ]]; then
				printf '{"excluded_sections":["### Pr%bface"]}\n' "$bytes" >"$template"
			elif [[ "$sample" == multibyte ]]; then
				# The closed schema has no free-text value without exclusions. Use a UTF-8 BOM.
				printf '\xef\xbb\xbf{"title_format":"bare"}\n' >"$template"
			else
				printf '{"title_format":"bare"}%b\n' "$bytes" >"$template"
			fi
			release_pf_commit "$R" "template bytes $sample" || exit 2
			if [[ "$sample" != multibyte ]]; then
				t "$name" "$R" 1 "fail ok skip deferred" '' cl-tpl-invalid-bytes
			elif [[ "$template_shape" == exclusions ]]; then
				t "$name" "$R" 0 "ok ok skip deferred" '' cl-tpl-valid-no-exclusions
				CL="$CLD/accented-heading.md" t "$name-applied" "$R" 1 "fail ok skip deferred" '' cl-tpl-only-excluded
			else
				t "$name" "$R" 0 "ok ok skip deferred" '' cl-tpl-valid-no-exclusions
			fi
		done <<'EOF'
invalid-utf8|\xff
multibyte|\xc3\xa9
nul|\x00
lone-continuation|\x80
overlong|\xc0\xaf
truncated|\xe2\x82
EOF
	done
	cl replacement-heading "$H"'## [1.2.3] - 2026-01-01\n\n### \xef\xbf\xbd\n\n- Keep me.\n\n'"$OLD"
	cl paired-heading "$H"'## [1.2.3] - 2026-01-01\n\n### \xf0\x9f\x98\x80\n\n- Exclude me.\n\n'"$OLD"
	cl literal-escape-heading "$H"'## [1.2.3] - 2026-01-01\n\n### \\uDC00\n\n- Exclude me.\n\n'"$OLD"
	while IFS='|' read -r sample bytes heading fixture; do
		mk "cl-tpl-surrogate-$sample" ok .release-template.json "$bytes"
		CL="$CLD/$heading.md" t "cl-tpl-surrogate-$sample" "$R" 1 "fail ok skip deferred" '' "$fixture"
	done <<'EOF'
lone-low|{"excluded_sections":["### \uDC00"]}|replacement-heading|cl-tpl-invalid-bytes
lone-high|{"excluded_sections":["### \uD800"]}|replacement-heading|cl-tpl-invalid-bytes
high-with-non-low|{"excluded_sections":["### \uD800\u0041"]}|replacement-heading|cl-tpl-invalid-bytes
split-keys|{"title_format":"\uD800","compare_line_label":"\uDC00"}|replacement-heading|cl-tpl-invalid-bytes
pair|{"excluded_sections":["### \ud83d\uDE00"]}|paired-heading|cl-tpl-only-excluded
escaped-backslash|{"excluded_sections":["### \\uDC00"]}|literal-escape-heading|cl-tpl-only-excluded
EOF
	mk cl-tpl-jq-empty ok .release-template.json '{'
	t cl-tpl-invalid-jq-empty "$R" 1 "fail ok skip deferred"
	mk cl-tpl-unknown-key ok .release-template.json '{"bogus":1}'
	t cl-tpl-invalid-unknown-key "$R" 1 "fail ok skip deferred"
	mk cl-tpl-shape ok .release-template.json '{"excluded_sections":"### Internal"}'
	t cl-tpl-invalid-shape "$R" 1 "fail ok skip deferred"
	mk cl-tpl-dup ok .release-template.json '{"title_format":"bare","title_format":"canonical"}'
	t cl-tpl-invalid-duplicate-key "$R" 1 "fail ok skip deferred"
	mk cl-tpl-enum ok .release-template.json '{"title_format":"loud"}'
	t cl-tpl-invalid-enum "$R" 1 "fail ok skip deferred"
	# A committed template that is a symlink is not a regular-file blob.
	mk cl-tpl-symlink ok
	ln -s CHANGELOG.md "$R/.release-template.json"
	release_pf_commit "$R" "template symlink" || bad "commit cl-tpl-symlink"
	t cl-tpl-symlink "$R" 1 "fail ok skip deferred"
	mk cl-tpl-directory ok .release-template.json/inner '{}'
	t cl-tpl-directory "$R" 1 "fail ok skip deferred" '' cl-tpl-symlink
	mk cl-tpl-gitlink ok
	template_commit="$("$GIT_REAL" -C "$R" rev-parse HEAD)" || exit 2
	"$GIT_REAL" -C "$R" update-index --add --cacheinfo "160000,$template_commit,.release-template.json" || exit 2
	(
		release_git_env
		release_commit "$R" 'template gitlink' 2026-03-03T00:00:00Z
	) || exit 2
	t cl-tpl-gitlink "$R" 1 "fail ok skip deferred" '' cl-tpl-symlink
	# A worktree-only template is not seen (committed bytes only).
	mk cl-tpl-worktree-only ok
	printf '{"excluded_sections":["### Internal"]}' >"$R/.release-template.json"
	CL="$CLD/only-internal.md" t cl-tpl-worktree-only-ignored "$R" 0 "ok ok skip deferred"
	# An invalid template stops the changelog check without losing the other rows.
fi

# --- mf: manifest versions ---------------------------------------------------
if in_group mf; then
	mk mf-none bare
	t mf-both-absent "$R" 0 "ok skip skip deferred"
	mk mf-one-only bare "$CM" "$(M 1.2.3)"
	t mf-one-absent "$R" 0 "ok ok skip deferred"
	mk mf-one-behind ok "$XM" "$(M 1.2.2)"
	t mf-one-behind "$R" 1 "ok fail skip deferred"
	mk mf-disagree ok "$XM" "$(M 1.2.4)"
	t mf-disagreeing "$R" 1 "ok fail skip deferred"
	mk mf-all-behind ok "$CM" "$(M 1.2.2)" "$PM" "$(M 1.2.2)" "$XM" "$(M 1.2.2)"
	t mf-all-behind "$R" 1 "ok fail skip deferred"
	mk mf-malformed ok "$PM" '{"version": '
	t mf-malformed-json "$R" 1 "ok fail skip deferred"
	mk mf-unpaired-surrogate ok "$XM" '{"name":"\uD800","version":"1.2.3"}'
	t mf-unpaired-surrogate "$R" 1 "ok fail skip deferred"
	mk mf-trailing-garbage ok "$PM" '{"version":"1.2.3"} x'
	t mf-trailing-garbage "$R" 1 "ok fail skip deferred"
	mk mf-not-object ok "$PM" '["1.2.3"]'
	t mf-not-an-object "$R" 1 "ok fail skip deferred"
	mk mf-nul ok
	printf '{"version":"1.2.3"}\0' >"$R/$PM"
	release_pf_commit "$R" "nul manifest" || bad "commit mf-nul"
	t mf-nul-byte "$R" 1 "ok fail skip deferred"
	mk mf-invalid-utf8 ok
	printf '{"name":"\xff","version":"1.2.3"}\n' >"$R/$PM"
	release_pf_commit "$R" "invalid utf-8 manifest" || bad "commit mf-invalid-utf8"
	t mf-invalid-utf8 "$R" 1 "ok fail skip deferred"
	mk mf-version-missing ok "$PM" '{"name":"demo"}'
	t mf-version-missing "$R" 1 "ok fail skip deferred"
	mk mf-version-number ok "$PM" '{"version":123}'
	t mf-version-non-string "$R" 1 "ok fail skip deferred"
	mk mf-version-null ok "$PM" '{"version":null}'
	t mf-version-null "$R" 1 "ok fail skip deferred"
	mk mf-version-empty ok "$PM" '{"version":""}'
	t mf-version-empty "$R" 1 "ok fail skip deferred"
	mk mf-version-v ok "$PM" '{"version":"v1.2.3"}'
	t mf-version-v-prefixed "$R" 1 "ok fail skip deferred"
	mk mf-version-ws ok "$PM" '{"version":" 1.2.3"}'
	t mf-version-whitespace "$R" 1 "ok fail skip deferred"
	mk mf-dup ok "$PM" '{"version":"1.2.2","version":"1.2.3"}'
	t mf-duplicate-key "$R" 1 "ok fail skip deferred"
	mk mf-dup-same ok "$PM" '{"version":"1.2.3","version":"1.2.3"}'
	t mf-duplicate-key-same-value "$R" 1 "ok fail skip deferred"
	mk mf-dup-escaped ok "$PM" '{"version":"1.2.2","vers\u0069on":"1.2.3"}'
	t mf-duplicate-key-escaped "$R" 1 "ok fail skip deferred"
	mk mf-nested ok "$PM" '{"meta":{"version":"9.9.9"},"version":"1.2.3","list":[{"version":"0"}]}'
	t mf-nested-version-not-counted "$R" 0 "ok ok skip deferred"
	mk mf-unicode-escape ok "$PM" '{"\u0076ersion":"1.2.\u0033"}'
	t mf-escaped-version-value "$R" 0 "ok ok skip deferred"
	mk mf-ignored-path ok "vendor/x/.claude-plugin/plugin.json" "$(M 0.0.1)" "plugins/demo/nested/.claude-plugin/plugin.json" "$(M 0.0.1)"
	t mf-undiscoverable-paths-ignored "$R" 0 "ok ok skip deferred"
	# A manifest that is a symlink is not a regular-file blob.
	mk mf-symlink ok
	ln -sf ../../../CHANGELOG.md "$R/$PM"
	release_pf_commit "$R" "symlinked manifest" || bad "commit mf-symlink"
	t mf-symlink "$R" 1 "ok fail skip deferred"
	# Executable mode is still a regular file.
	mk mf-exec-bit ok
	chmod +x "$R/$PM"
	release_pf_commit "$R" "exec bit" || bad "commit mf-exec-bit"
	t mf-executable-manifest "$R" 0 "ok ok skip deferred"
	# Committed bytes only: a worktree bump is not seen, a worktree regression is not either.
	mk mf-wt-bump ok "$CM" "$(M 1.2.2)" "$PM" "$(M 1.2.2)" "$XM" "$(M 1.2.2)"
	printf '%s\n' "$(M 1.2.3)" >"$R/$CM"
	printf '%s\n' "$(M 1.2.3)" >"$R/$PM"
	printf '%s\n' "$(M 1.2.3)" >"$R/$XM"
	t mf-worktree-only-bump-not-seen "$R" 1 "ok fail skip deferred"
	mk mf-wt-stale ok
	printf '%s\n' "$(M 1.2.2)" >"$R/$CM"
	t mf-worktree-regression-not-seen "$R" 0 "ok ok skip deferred"
	# A local tag for the target version skips the check (standalone mode).
	mk mf-tag-exists ok "$PM" "$(M 1.2.2)"
	release_pf_tag "$R" v1.2.3
	t mf-tag-already-exists-skips "$R" 0 "ok skip skip deferred"
	mk mf-other-tag ok "$PM" "$(M 1.2.2)"
	release_pf_tag "$R" v1.2.4
	release_pf_tag "$R" v1.2.3-rc.1
	t mf-other-tags-do-not-skip "$R" 1 "ok fail skip deferred"
	# Root package.json: counted only with a version key.
	mk mf-pkg-versionless bare package.json '{"name":"x"}'
	t mf-root-package-versionless "$R" 0 "ok skip skip deferred"
	E_JQ=UNSET t mf-root-package-versionless-no-jq "$R" 0 "ok skip skip deferred"
	mk mf-pkg-ok bare package.json '{"name":"x","version":"1.2.3"}'
	t mf-root-package-version-ok "$R" 0 "ok ok skip deferred"
	mk mf-pkg-behind bare package.json '{"name":"x","version":"1.2.2"}'
	t mf-root-package-version-behind "$R" 0 "ok warn skip deferred"
	E_JQ=UNSET t mf-root-package-version-no-jq "$R" 2 "ok" jq-unresolvable
	mk mf-pkg-malformed bare package.json '{"name":'
	E_JQ=UNSET t mf-root-package-malformed-no-jq "$R" 1 "ok fail skip deferred"
	mk mf-pkg-symlink bare
	ln -s CHANGELOG.md "$R/package.json" || exit 2
	release_pf_commit "$R" "symlinked package.json" || bad "commit mf-pkg-symlink"
	E_JQ=UNSET t mf-root-package-symlink-no-jq "$R" 1 "ok fail skip deferred" '' mf-root-package-non-regular-no-jq
	mk mf-pkg-directory bare package.json/entry '{}'
	E_JQ=UNSET t mf-root-package-directory-no-jq "$R" 1 "ok fail skip deferred" '' mf-root-package-non-regular-no-jq
	manifest_body="$(M 1.2.3)"
	oversize_manifest="$(printf '%s%*s' "$manifest_body" "$((131073 - ${#manifest_body}))" '')"
	mk mf-plugin-oversize bare "$PM" "$oversize_manifest"
	E_JQ=UNSET t mf-plugin-oversize "$R" 1 "ok fail skip deferred"
	mk mf-pkg-oversize bare package.json "$oversize_manifest"
	E_JQ=UNSET t mf-root-package-oversize "$R" 0 "ok warn skip deferred"
	mk mf-pkg-at-limit bare package.json "${oversize_manifest% }"
	t mf-root-package-at-limit "$R" 0 "ok ok skip deferred" '' mf-root-package-version-ok
	# Leave more padding unread than a macOS or Linux CI pipe can buffer.
	E_JQ="$EXE/jq-read-prefix" t mf-root-package-jq-reads-prefix "$R" 0 "ok ok skip deferred" '' mf-root-package-version-ok
	mk mf-pkg-dup bare package.json '{"version":"1.2.2","version":"1.2.3"}'
	t mf-root-package-duplicate-key "$R" 1 "ok fail skip deferred"
	mk mf-pkg-non-string bare package.json '{"version":123}'
	t mf-root-package-version-non-string "$R" 1 "ok fail skip deferred"
	mk mf-pkg-and-plugin ok package.json "$(M 0.0.0-development)"
	t mf-root-package-disagrees-with-plugins "$R" 0 "ok warn skip deferred"
	mk mf-pkg-escaped ok package.json '{"vers\u0069on":"0.0.0\u0000\n"}'
	t mf-root-package-escaped-version-warning "$R" 0 "ok warn skip deferred"
	mk mf-pkg-match-plugin-behind ok package.json "$(M 1.2.3)" "$XM" "$(M 1.2.2)"
	t mf-root-package-matches-plugin-behind "$R" 1 "ok fail skip deferred"
	mk mf-pkg-and-plugin-behind ok package.json "$(M 0.0.0-development)" "$XM" "$(M 1.2.2)"
	t mf-root-package-warning-plugin-behind "$R" 1 "ok fail skip deferred"
fi

# --- lk: lockfile churn ------------------------------------------------------
if in_group lk; then
	mk lk-none ok
	t lk-no-lockfile "$R" 0 "ok ok skip deferred"
	mk lk-untracked ok
	printf 'version = 1\n' >"$R/uv.lock"
	t lk-untracked-lockfile "$R" 0 "ok ok skip deferred"
	mk lk-dir ok uv.lock/inner 'x'
	t lk-uv-lock-is-a-directory "$R" 0 "ok ok skip deferred"
	mk lk-no-prev ok uv.lock $'version = 1\n'
	t lk-no-prev-tag "$R" 0 "ok ok skip deferred"
	mk lk-unchanged lock
	t lk-unchanged "$R" 0 "ok ok ok deferred"
	REPO_ARG="$R/plugins/demo" t lk-subdir-unchanged "$R" 0 "ok ok ok deferred" '' lk-unchanged
	mk lk-changed-alone lock uv.lock $'version = 2\n'
	t lk-changed-alone-warns "$R" 0 "ok ok warn deferred"
	REPO_ARG="$R/plugins/demo" t lk-subdir-changed-alone "$R" 0 "ok ok warn deferred" '' lk-changed-alone-warns
	"$GIT_REAL" -C "$R" config diff.relative true || exit 2
	REPO_ARG="$R/plugins/demo" t lk-subdir-relative-config "$R" 0 "ok ok warn deferred" '' lk-changed-alone-warns
	# Git starts configured pagers only on a terminal. The harness captures stdout.
	# Check the global flag separately so the marker check cannot pass just because of that.
	pager_marker="$OUTD/pager-called"
	for command_name in for-each-ref diff-tree; do
		"$GIT_REAL" -C "$R" config "pager.$command_name" "touch '$pager_marker'" || exit 2
	done
	t lk-local-pagers "$R" 0 "ok ok warn deferred" '' lk-changed-alone-warns
	[[ ! -e "$pager_marker" ]] || bad 'lk-local-pagers: configured pager ran'
	grep -q '"\$RELEASE_GIT" --no-pager ' "$LIB/release-preflight.sh" ||
		bad 'lk-local-pagers: Git wrapper must pass --no-pager'
	mk lk-changed-with-pyproject lock uv.lock $'version = 2\n' pyproject.toml $'[project]\nname = "demo"\nversion = "1.2.3"\n'
	t lk-changed-with-pyproject "$R" 0 "ok ok ok deferred"
	REPO_ARG="$R/plugins/demo" t lk-subdir-changed-with-pyproject "$R" 0 "ok ok ok deferred" '' lk-changed-with-pyproject
	mk lk-pyproject-only lock pyproject.toml $'[project]\nname = "demo"\nversion = "1.2.3"\n'
	t lk-pyproject-only-changed "$R" 0 "ok ok ok deferred"
	REPO_ARG="$R/plugins/demo" t lk-subdir-pyproject-only "$R" 0 "ok ok ok deferred" '' lk-pyproject-only-changed
	mk lk-tag-on-head lock uv.lock $'version = 2\n'
	release_pf_tag "$R" v1.2.3
	t lk-target-tag-exists-still-checks-lockfile "$R" 0 "ok skip warn deferred"
	"$GIT_REAL" -C "$R" pack-refs --all || exit 2
	t lk-packed-target-tag "$R" 0 "ok skip warn deferred" '' lk-target-tag-exists-still-checks-lockfile
	mk lk-descendant-tag lock
	release_pf_tag "$R" v1.2.3/topic || exit 2
	t lk-target-tag-descendant-only "$R" 0 "ok ok ok deferred" '' lk-unchanged
	# A non-ancestor PREV cannot be verified: skip, never warn.
	mk lk-non-ancestor lock uv.lock $'version = 2\n'
	side="$(
		release_git_env
		GIT_AUTHOR_DATE=2026-04-01T00:00:00Z GIT_COMMITTER_DATE=2026-04-01T00:00:00Z \
			"$GIT_REAL" -C "$R" commit-tree "HEAD^{tree}" -m side
	)"
	(
		release_git_env
		test_git "$GIT_REAL" -C "$R" tag -f v1.2.2 "$side" >/dev/null
	)
	t lk-non-ancestor-prev "$R" 0 "ok ok skip deferred"
	while read -r sample object; do
		mk "lk-prev-$sample" lock
		if [[ "$sample" == annotated-tree ]]; then
			(
				release_git_env
				test_git "$GIT_REAL" -C "$R" tag -fa v1.2.2 "$object" -m 'tree tag' >/dev/null
			) || exit 2
		else
			(
				release_git_env
				test_git "$GIT_REAL" -C "$R" tag -f v1.2.2 "$object" >/dev/null
			) || exit 2
		fi
		t "lk-prev-$sample" "$R" 0 "ok ok skip deferred" '' lk-non-ancestor-prev
	done <<'EOF'
tree HEAD^{tree}
blob HEAD:CHANGELOG.md
annotated-tree HEAD^{tree}
EOF
	# The highest SemVer tag below the target wins, by number not by text. Tags
	# above the target, pre-releases and non-SemVer names are never PREV.
	mk lk-highest lock
	c1="$("$GIT_REAL" -C "$R" rev-parse v1.2.2)"
	(
		release_git_env
		"$GIT_REAL" -C "$R" tag -d v1.2.2 >/dev/null
	)
	for tg in v1.2.1 v0.9.9 v1.2.10 v1.2.3-rc.1 vnext v01.2.2; do release_pf_tag "$R" "$tg" "$c1"; done
	release_pf_write "$R" uv.lock $'version = 2\n'
	release_pf_commit "$R" "lock 2" || bad "commit lk-highest"
	release_pf_tag "$R" v1.2.2
	release_pf_write "$R" README.md $'readme\n'
	release_pf_commit "$R" "readme" || bad "commit lk-highest readme"
	t lk-highest-semver-prev "$R" 0 "ok ok ok deferred"
	[[ "$("$JQ_REAL" -r '.rows[2].detail' <<<"$OUT")" == *"since v1.2.2 (local tag"* ]] &&
		pass "lk-highest: PREV is v1.2.2" || bad "lk-highest: PREV is not v1.2.2: $OUT"
	mk lk-numeric lock uv.lock $'version = 2\n'
	c1="$("$GIT_REAL" -C "$R" rev-parse v1.2.2)"
	release_pf_set_versions "$R" 1.3.0
	release_pf_commit "$R" "bump 1.3.0" || bad "commit lk-numeric"
	for tg in v1.2.9 v1.2.10; do release_pf_tag "$R" "$tg" "$c1"; done
	CL="$CLD/v130.md" VER=1.3.0 t lk-numeric-not-lexical-prev "$R" 0 "ok ok warn deferred"
	[[ "$("$JQ_REAL" -r '.rows[2].detail' <<<"$OUT")" == *"since v1.2.10 (local tag"* ]] &&
		pass "lk-numeric: PREV is v1.2.10, not v1.2.9" || bad "lk-numeric: PREV is not v1.2.10: $OUT"
	# An annotated tag peels to its commit.
	mk lk-annotated lock uv.lock $'version = 2\n'
	(
		release_git_env
		"$GIT_REAL" -C "$R" tag -d v1.2.2 >/dev/null
		test_git "$GIT_REAL" -C "$R" tag -a -m annotated v1.2.2 "$("$GIT_REAL" -C "$R" rev-list --max-parents=0 HEAD)"
	)
	t lk-annotated-prev "$R" 0 "ok ok warn deferred"
fi

# --- ar: arguments -----------------------------------------------------------
if in_group ar; then
	ok_sha="$("$GIT_REAL" -C "$R_OK" rev-parse HEAD)"
	raw
	t ar-no-arguments "$R_OK" 1 - bad-arguments
	VER=latest t ar-latest "$R_OK" 1 - bad-arguments
	VER=01.2.3 t ar-leading-zero "$R_OK" 1 - bad-arguments
	VER=1.2.3-rc.1 t ar-prerelease "$R_OK" 1 - bad-arguments
	VER=v1.2.3 t ar-v-prefixed "$R_OK" 1 - bad-arguments
	VER=1.2 t ar-two-components "$R_OK" 1 - bad-arguments
	VER=1.2.3.4 t ar-four-components "$R_OK" 1 - bad-arguments
	VER='' t ar-empty-version "$R_OK" 1 - bad-arguments
	VER='1.2.3"' t ar-quote-in-version "$R_OK" 1 - bad-arguments
	VER=$'1.2.3\\' t ar-backslash-in-version "$R_OK" 1 - bad-arguments
	VER='1.2.3"},{"check":"x' t ar-json-injection-in-version "$R_OK" 1 - bad-arguments
	VER=$'1.2.3\n' t ar-trailing-newline-version "$R_OK" 1 - bad-arguments
	HEADSHA=abc123 t ar-short-head-sha "$R_OK" 1 - bad-arguments
	HEADSHA=zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz t ar-non-hex-head-sha "$R_OK" 1 - bad-arguments
	HEADSHA=HEAD t ar-head-ref-not-sha "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md"
	t ar-missing-head-sha "$R_OK" 1 - bad-arguments
	raw --site preflight --head-sha "$ok_sha" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md"
	t ar-missing-repo "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3
	t ar-preflight-needs-changelog "$R_OK" 1 - bad-arguments
	raw --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3
	t ar-missing-site "$R_OK" 1 - bad-arguments
	raw --site bogus --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3
	t ar-unknown-site "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md" --bogus x
	t ar-unknown-option "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3 --version 1.2.4 --changelog "$R_OK/CHANGELOG.md"
	t ar-repeated-option "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3 --changelog
	t ar-option-without-value "$R_OK" 1 - bad-arguments
	raw --site preflight --repo "$R_OK" --head-sha "$ok_sha" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md" --section-out ''
	t ar-empty-section-out "$R_OK" 1 - bad-arguments
	raw stray
	t ar-positional-argument "$R_OK" 1 - bad-arguments
	# Environment failures that are not a bad pinned exe.
	raw --site preflight --repo "$TMP/no-such-repo" --head-sha "$ok_sha" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md"
	t ar-repo-not-a-directory "$R_OK" 2 - repo-unreadable
	HEADSHA=0000000000000000000000000000000000000000 t ar-unknown-commit "$R_OK" 2 - target-unreadable
	sha256_repo="$REPOS/sha256"
	SHA256_SUPPORTED=no
	if "$GIT_REAL" init -q --object-format=sha256 -b main "$sha256_repo" 2>/dev/null; then
		SHA256_SUPPORTED=yes
		cp "$FIX/CHANGELOG.md" "$sha256_repo/CHANGELOG.md" || exit 2
		release_pf_commit "$sha256_repo" 'SHA-256 fixture' || exit 2
		sha256_head="$("$GIT_REAL" -C "$sha256_repo" rev-parse HEAD)" || exit 2
		[[ ${#sha256_head} == 64 ]] || exit 2
		while read -r target_site unknown_fixture usage_fixture; do
			SITE="$target_site" HEADSHA="${sha256_head:0:40}" t "ar-sha256-prefix-$target_site" "$sha256_repo" 2 - target-unreadable "$unknown_fixture"
			SITE="$target_site" HEADSHA="$sha256_head" t "ar-sha256-full-$target_site" "$sha256_repo" 1 - bad-arguments "$usage_fixture"
		done <<'EOF'
preflight ar-unknown-commit ar-short-head-sha
step4-manifest verdict-target-unreadable s4-rejects-section-out
EOF
	else
		printf 'SKIP: ar-sha256-prefix (Git does not support SHA-256 repositories)\n'
	fi
	raw --site preflight --repo "$TMP/home" --head-sha "$ok_sha" --version 1.2.3 --changelog "$R_OK/CHANGELOG.md"
	t ar-not-a-git-repo "$R_OK" 2 - target-unreadable
	# Uppercase hex is accepted as a SHA (case is not a usage error); the commit still resolves.
	HEADSHA="$(printf '%s' "$ok_sha" | tr 'a-f' 'A-F')" t ar-uppercase-head-sha "$R_OK" 0 "ok ok skip deferred"
fi

# --- ev: pinned executables --------------------------------------------------
if in_group ev; then
	E_GIT=UNSET t ev-git-unset "$R_OK" 2 - git-unresolvable
	E_GIT=git t ev-git-relative "$R_OK" 2 - git-unresolvable
	E_GIT="$TMP/no-such-dir/git" t ev-git-missing "$R_OK" 2 - git-unresolvable
	E_GIT="$EXE/nonexec" t ev-git-not-executable "$R_OK" 2 - git-unresolvable
	E_GIT="$EXE/git-link" t ev-git-symlink "$R_OK" 2 - git-unresolvable
	E_GIT="$EXE" t ev-git-directory "$R_OK" 2 - git-unresolvable
	# jq is resolved lazily: manifests discovered means a bad jq is exit 2.
	E_JQ=UNSET t ev-jq-unset-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	CL="$CLD/missing-section.md" E_JQ=UNSET t ev-jq-unset-after-changelog-failure "$R_OK" 2 "fail" jq-unresolvable
	E_JQ=jq t ev-jq-relative-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	E_JQ="$TMP/no-such-dir/jq" t ev-jq-missing-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	E_JQ="$EXE/nonexec" t ev-jq-not-executable-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	E_JQ="$EXE/jq-link" t ev-jq-symlink-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	E_JQ="$EXE/jq127" t ev-jq-exit-127-with-manifests "$R_OK" 2 "ok" jq-unresolvable
	newline_exe="$EXE/"$'pinned\n'
	mkdir -p "$newline_exe"
	printf '#!/bin/sh\nexec "%s" "$@"\n' "$JQ_REAL" >"$newline_exe/jq"
	chmod +x "$newline_exe/jq"
	E_JQ="$newline_exe/jq" SITE=step4-manifest t ev-jq-newline-parent "$R_OK" 0 ok '' s4-ok
	ln -s "$newline_exe" "$EXE/pinned"
	E_JQ="$EXE/pinned/jq" t ev-jq-symlinked-newline-parent "$R_OK" 2 ok jq-unresolvable ev-jq-symlink-with-manifests
	# No manifest and no template: jq is never needed, so a bad jq changes nothing.
	E_JQ=UNSET t ev-jq-unset-no-manifest "$R_BARE" 0 "ok skip skip deferred"
	E_JQ=jq t ev-jq-relative-no-manifest "$R_BARE" 0 "ok skip skip deferred"
	E_JQ="$EXE/jq-link" t ev-jq-symlink-no-manifest "$R_BARE" 0 "ok skip skip deferred"
	# A committed template needs jq too (validation, excluded_sections).
	mk ev-tpl bare .release-template.json '{"title_format":"bare"}'
	E_JQ=UNSET t ev-jq-unset-with-template "$R" 2 - jq-unresolvable
	template_only="$R"
	# The launcher's jq triggers are independent per site.
	while read -r pin_site input jq_pin rc rows gate fixture; do
		case "$input" in
		empty) input_repo="$R_BARE" ;;
		manifest) input_repo="$R_OK" ;;
		template) input_repo="$template_only" ;;
		esac
		[[ "$jq_pin" == UNSET ]] || jq_pin="$JQ_REAL"
		[[ "$gate" != - ]] || gate=''
		SITE="$pin_site" E_JQ="$jq_pin" t "ev-pin-$pin_site-$input-${jq_pin##*/}" "$input_repo" "$rc" "${rows//,/ }" "$gate" "$fixture"
	done <<'EOF'
preflight empty UNSET 0 ok,skip,skip,deferred - ev-jq-unset-no-manifest
preflight manifest UNSET 2 ok jq-unresolvable ev-jq-unset-with-manifests
preflight manifest pinned 0 ok,ok,skip,deferred - ok-all-pass
preflight template UNSET 2 - jq-unresolvable ev-jq-unset-with-template
preflight template pinned 0 ok,skip,skip,deferred - ev-jq-pinned-template-only
step4-manifest empty UNSET 0 skip - s4-bare-skips
step4-manifest manifest UNSET 2 - jq-unresolvable s4-jq-unset-with-manifests
step4-manifest manifest pinned 0 ok - s4-ok
step4-manifest template UNSET 0 skip - s4-template-case-without-jq
EOF
	# A manifest-bearing repo whose only manifest is a versionless package.json
	# discovers nothing, so it too needs no jq.
	mk ev-pkg bare package.json '{"name":"x"}'
	E_JQ=UNSET t ev-jq-unset-versionless-package "$R" 0 "ok skip skip deferred"
fi

# --- s4: the Step 4 manifest-only site ---------------------------------------
if in_group s4; then
	SITE=step4-manifest t s4-ok "$R_OK" 0 "ok"
	SITE=step4-manifest t s4-bare-skips "$R_BARE" 0 "skip"
	mk s4-behind ok "$PM" "$(M 1.2.2)"
	SITE=step4-manifest t s4-behind "$R" 1 "fail"
	mk s4-pkg-placeholder ok package.json "$(M 0.0.0-development)"
	SITE=step4-manifest t s4-root-package-version-warning "$R" 0 "warn"
	mk s4-pkg-match-plugin-behind ok package.json "$(M 1.2.3)" "$XM" "$(M 1.2.2)"
	SITE=step4-manifest t s4-root-package-matches-plugin-behind "$R" 1 "fail"
	mk s4-pkg-and-plugin-behind ok package.json "$(M 0.0.0-development)" "$XM" "$(M 1.2.2)"
	SITE=step4-manifest t s4-root-package-warning-plugin-behind "$R" 1 "fail"
	# The tag skip belongs to the standalone mode only; Step 4 still checks.
	mk s4-tag ok "$PM" "$(M 1.2.2)"
	release_pf_tag "$R" v1.2.3
	SITE=step4-manifest t s4-existing-tag-does-not-skip "$R" 1 "fail"
	SITE=step4-manifest E_JQ=UNSET t s4-jq-unset-with-manifests "$R_OK" 2 - jq-unresolvable
	SITE=step4-manifest E_JQ=UNSET t s4-jq-unset-no-manifest "$R_BARE" 0 "skip"
	# Step 4 never reads the CHANGELOG or the lockfile, and rejects the preflight-only options.
	extra --changelog "$R_OK/CHANGELOG.md"
	SITE=step4-manifest t s4-rejects-changelog "$R_OK" 1 - bad-arguments
	extra --section-out "$OUTD/s4-never.md"
	SITE=step4-manifest t s4-rejects-section-out "$R_OK" 1 - bad-arguments
	[[ ! -e "$OUTD/s4-never.md" ]] && pass "s4: no section file written" || bad "s4: section file written"
	mk s4-lock lock uv.lock $'version = 2\n'
	SITE=step4-manifest t s4-ignores-lockfile "$R" 0 "ok"
	mk s4-tpl bare .release-template.json '{"title_format":"bare"}'
	SITE=step4-manifest E_JQ=UNSET t s4-template-case-without-jq "$R" 0 "skip"
	while IFS='|' read -r sample bytes pkg_rc pkg_status; do
		mk "s4-package-$sample" bare package.json "$bytes"
		pkg_fixture=s4-package-fail
		[[ "$pkg_status" != skip ]] || pkg_fixture=s4-bare-skips
		for jq_exe in "$JQ_REAL" UNSET; do
			SITE=step4-manifest E_JQ="$jq_exe" t "s4-package-$sample (${jq_exe##*/})" "$R" \
				"$pkg_rc" "$pkg_status" '' "$pkg_fixture"
		done
		mk "s4-plugin-$sample" bare "$PM" "$bytes"
		plugin_fixture=s4-plugin-fail
		case "$sample" in versionless | surrogate-pair | escaped-backslash) plugin_fixture=s4-behind ;; esac
		SITE=step4-manifest t "s4-plugin-$sample" "$R" 1 fail '' "$plugin_fixture"
		SITE=step4-manifest E_JQ=UNSET t "s4-plugin-$sample-no-jq" "$R" 2 - jq-unresolvable s4-jq-unset-with-manifests
	done <<'EOF'
versionless|{"name":"x"}|0|skip
malformed-versionless|{"name":|1|fail
malformed-version-looking|{"version":"1.2.3",}|1|fail
empty-file||1|fail
trailing-garbage|{"name":"x"} x|1|fail
unpaired-high|{"name":"\uD800"}|1|fail
unpaired-low|{"name":"\udfff"}|1|fail
surrogate-pair|{"name":"\uD800\udfff"}|0|skip
escaped-backslash|{"name":"\\uD800"}|0|skip
EOF
fi

# --- verdict: tool results are distinct from content failures ----------------
if in_group verdict; then
	# Allow the raw copy to reach the file size limit. Normalizing the last line
	# adds a byte, so the write fails after the stdout redirection has succeeded.
	cat >"$TMP/limit-file.py" <<'EOF'
import os
import resource
import signal
import sys

limit = int(sys.argv[1])
resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
os.execv(sys.argv[2], sys.argv[2:])
EOF
	printf '## [1.2.3] - 2026-01-01\n\n- %04096d' 0 >"$CLD/write-limit.input"
	RUNNER=("$(real python3)" "$TMP/limit-file.py" "$(wc -c <"$CLD/write-limit.input")")
	CL="$CLD/write-limit.input" t verdict-changelog-normalization-write "$R_OK" 2 - scratch-unavailable verdict-scratch-not-created
	[[ "$ERR" == *'Could not prepare the normalized CHANGELOG'* ]] ||
		bad 'verdict-changelog-normalization-write: the raw write should succeed before normalization fails'
	INJECT=(TMPDIR="$R_OK" repo_root="$R_BARE" repo_git_dir="$R_BARE/.git" repo_common_dir="$R_BARE/.git")
	t verdict-scratch-ignores-inherited-repo-dirs "$R_OK" 2 - scratch-unavailable verdict-scratch-not-created

	for status in 0 1 4 5; do
		printf '#!/bin/sh\nexit %s\n' "$status" >"$EXE/jq$status"
		chmod +x "$EXE/jq$status"
	done
	printf '#!/bin/sh\nprintf "false\\n"\nexit 0\n' >"$EXE/jq-false-on-success"
	printf '#!/bin/sh\nprintf "true\\n"\nexit 1\n' >"$EXE/jq-true-on-failure"
	chmod +x "$EXE/"{jq-false-on-success,jq-true-on-failure}
	printf '#!/bin/sh\nif [ "$6:$7" = cat-file:blob ]; then printf "%%s" '\''{"version":"1.2.3"}'\''; exit 128; fi\nexec "%s" "$@"\n' "$GIT_FIXTURE" >"$EXE/git-blob-error"
	chmod +x "$EXE/git-blob-error"
	mk verdict-bad-manifest ok "$PM" "$(M 1.2.2)"
	bad_manifest="$R"
	# Exceed jq's parser limit with valid JSON and a matching version.
	deep_arrays="$(python3 -c 'print("[" * 10001 + "0" + "]" * 10001)')"
	mk verdict-deep-manifest bare "$PM" "{\"version\":\"1.2.3\",\"nested\":$deep_arrays}"
	deep_manifest="$R"
	mk verdict-good-template ok .release-template.json '{}'
	good_template="$R"
	mk verdict-bad-template ok .release-template.json '{"bogus":1}'
	bad_template="$R"
	REAL_AWK="$(command -v awk)"
	mkdir -p "$TMP/awk-fault-path" || exit 2
	ln -s "$MINBIN"/{tr,mktemp,rm,gh} "$TMP/awk-fault-path/"
	cat >"$TMP/awk-fault-path/awk" <<'EOF'
#!/bin/bash
case "$AWK_FAULT:$*" in
exact:*'want='* | tolerant:*'h=##'* | trim:*'l[NR]'* | filter:*'load_excl('* | content:*'f = 1'* | surrogates:*'escape = substr'*) exit 127 ;;
raw:*'want='*changelog-raw.txt) exit 127 ;;
partial:*'want='*) printf '%s\n' '- partial output'; exit 1 ;;
read:*'want='*) "$REAL_AWK" '{print}' "$TMPDIR/nonexistent"; exit $? ;;
esac
exec "$REAL_AWK" "$@"
EOF
	printf '#!/bin/sh\nif [ "$AWK_FAULT" = cmp ]; then exit 2; fi\nexec "%s" "$@"\n' "$MINBIN/cmp" >"$TMP/awk-fault-path/cmp"
	chmod +x "$TMP/awk-fault-path/"{awk,cmp}
	for fault in exact tolerant trim filter content raw cmp partial read; do
		CL_PATH="$CLD/ok.md"
		[[ "$fault" != tolerant ]] || CL_PATH="$CLD/en-dash.md"
		INJECT=(PATH="$TMP/awk-fault-path" REAL_AWK="$REAL_AWK" AWK_FAULT="$fault")
		CL="$CL_PATH" t "verdict-changelog-$fault" "$R_OK" 2 - changelog-unreadable verdict-changelog-unreadable
	done
	# shellcheck disable=SC2030,SC2329
	strict_section_without_pipefail() (
		set +o pipefail
		# shellcheck source=plugins/skein/skills/release/lib/release-common.sh
		. "$LIB/release-common.sh"
		section_exact() { return 127; }
		CHANGELOG_RAW="$CLD/ok.md" tmp="$TMP"
		EXCL_AWK='function load_excl(f) {} function trim(s) { return s } function is_h3(s) { return 0 }'
		COMPARE_SHAPED_RE='^$'
		"$1" 1.2.3 "$TMP/empty-exclusions" strict
	)
	for helper in section_publishable section_block; do
		helper_rc=0
		helper_out="$(strict_section_without_pipefail "$helper")" || helper_rc=$?
		[[ "$helper_rc" == 3 && -z "$helper_out" ]] &&
			pass "verdict-strict-$helper-without-pipefail" ||
			bad "verdict-strict-$helper-without-pipefail: exit $helper_rc, want 3, stdout '$helper_out'"
	done
	INJECT=(PATH="$TMP/awk-fault-path" AWK_FAULT=cmp)
	t verdict-template-byte-check-error "$good_template" 2 - template-unreadable verdict-template-unreadable-blob
	INJECT=(PATH="$TMP/awk-fault-path" REAL_AWK="$REAL_AWK" AWK_FAULT=surrogates)
	t verdict-template-surrogate-scan-error "$good_template" 2 - template-unreadable verdict-template-unreadable-blob
	printf '#!/bin/sh\nprintf "%%s\\n" "%s/missing"\n' "$TMP" >"$TMP/awk-fault-path/mktemp-stub"
	chmod +x "$TMP/awk-fault-path/mktemp-stub" || exit 2
	# Replace the symlink in the scratch PATH, never its host executable.
	mv -f "$TMP/awk-fault-path/mktemp-stub" "$TMP/awk-fault-path/mktemp" || exit 2
	INJECT=(PATH="$TMP/awk-fault-path")
	t verdict-scratch-not-created "$R_OK" 2 - scratch-unavailable
	# The dedicated TMPDIR must be empty after all three normal exit paths.
	t verdict-cleanup-success "$R_OK" 0 "ok ok skip deferred" '' ok-all-pass
	CL="$CLD/missing-section.md" t verdict-cleanup-validation-failure "$R_OK" 1 "fail ok skip deferred" '' cl-missing-section
	E_JQ="$EXE/jq127" t verdict-cleanup-environment-failure "$R_OK" 2 ok jq-unresolvable ev-jq-exit-127-with-manifests
	mkdir "$TMP/rm-fault-path" || exit 2
	ln -s "$MINBIN"/{awk,cmp,tr,mktemp,gh} "$TMP/rm-fault-path/" || exit 2
	printf '#!/bin/sh\nexit "$RM_STATUS"\n' >"$TMP/rm-fault-path/rm"
	chmod +x "$TMP/rm-fault-path/rm" || exit 2
	for rm_status in 1 0; do
		INJECT=(PATH="$TMP/rm-fault-path" RM_STATUS="$rm_status")
		EXPECT_SCRATCH_LEAK=1 t "verdict-cleanup-rm-$rm_status" "$R_OK" 2 "ok ok skip deferred" scratch-unavailable verdict-cleanup-rm
		INJECT=(PATH="$TMP/rm-fault-path" RM_STATUS="$rm_status")
		EXPECT_SCRATCH_LEAK=1 E_JQ="$EXE/jq127" t "verdict-abort-cleanup-rm-$rm_status" "$R_OK" 2 ok scratch-unavailable verdict-abort-cleanup-rm
	done
	mkdir "$TMP/signal-path" || exit 2
	ln -s "$MINBIN"/{awk,cmp,tr,gh} "$TMP/signal-path/" || exit 2
	cat >"$TMP/signal-path/rm" <<'EOF'
#!/bin/sh
if [ "$SIGNAL_STAGE" = removal ] && [ ! -e "$CLEANUP_LOG" ]; then
	trap 'printf "%s\n" interrupted >>"$CLEANUP_LOG"; exit 143' TERM
	printf '%s\n' cleanup >>"$CLEANUP_LOG"
	"$REAL_SLEEP" 30 &
	: >"$SIGNAL_READY"
	wait "$!"
	exit 97
fi
printf '%s\n' cleanup >>"$CLEANUP_LOG"
exec "$REAL_RM" "$@"
EOF
	cat >"$EXE/git-signal" <<'EOF'
#!/bin/sh
if [ "$SIGNAL_STAGE" = tag ] && [ "$6" = for-each-ref ]; then
	: >"$SIGNAL_READY"
	read -r unblock
fi
exec "$REAL_GIT" "$@"
EOF
	cat >"$TMP/signal-path/mktemp" <<'EOF'
#!/bin/sh
if [ "$SIGNAL_STAGE" = allocation ]; then
	"$REAL_MKTEMP" "$@" || exit $?
	: >"$SIGNAL_READY"
	read -r unblock
	exit 0
fi
exec "$REAL_MKTEMP" "$@"
EOF
	chmod +x "$TMP/signal-path/"{rm,mktemp} "$EXE/git-signal" || exit 2
	# The rm shim above execs REAL_RM with its own directory first on PATH. If
	# $MINBIN/rm links to a PATH-searching wrapper (Claude Code's rm guard), that
	# wrapper finds the shim again and the two recurse until the guard gives up,
	# so the scratch dir is never removed. Use the system binary when it exists.
	signal_real_rm=/bin/rm
	[[ -x "$signal_real_rm" ]] || signal_real_rm="$MINBIN/rm"
	# Popen keeps SIGINT from inheriting the ignored disposition of a shell background job.
	while read -r signal_name signal_stage; do
		signal_tmp="$TMP/$signal_name-$signal_stage"
		signal_case="verdict-cleanup-signal-$signal_name-$signal_stage"
		mkdir "$signal_tmp" || exit 2
		signal_before="$(snapshot "$R_OK")"
		if python3 - "$signal_name" "$signal_stage" "$signal_tmp" "$LIB/release-preflight.sh" "$R_OK" \
			"$("$GIT_REAL" -C "$R_OK" rev-parse HEAD)" "$TMP/signal-path" "$EXE/git-signal" \
			"$GIT_FIXTURE" "$TMP/home" "$JQ_REAL" "$signal_real_rm" "$MINBIN/mktemp" "$(command -v sleep)" <<'EOF'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

name, stage, tmp, script, repo, sha, path, git_shim, git, home, jq, rm, mktemp, sleep = sys.argv[1:]
control = Path(tmp)
scratch = control / "scratch"
scratch.mkdir()
ready = control / "ready"
cleanup = control / "cleanup"
sig = getattr(signal, name)
env = dict(
    PATH=path, TMPDIR=str(scratch), REAL_GIT=git, REAL_RM=rm, REAL_MKTEMP=mktemp, REAL_SLEEP=sleep,
    RELEASE_GIT=git_shim, RELEASE_JQ=jq, SIGNAL_READY=str(ready),
    SIGNAL_STAGE=stage, CLEANUP_LOG=str(cleanup), HOME=home, XDG_CONFIG_HOME=home + "/.config",
)
with subprocess.Popen(
    [script, "--site", "preflight", "--repo", repo, "--head-sha", sha,
     "--version", "1.2.3", "--changelog", f"{repo}/CHANGELOG.md"],
    env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    start_new_session=True,
) as child:
    try:
        deadline = time.monotonic() + 10
        while not ready.exists() and child.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert ready.exists() and any(scratch.iterdir()), "shim did not block with scratch allocated"
        if stage == "removal":
            os.killpg(child.pid, sig)
            child.wait(timeout=10)
            expected_cleanup = "cleanup\ninterrupted\ncleanup\n"
        else:
            child.send_signal(sig)
            # Closing stdin releases the shim so Bash can run its pending trap.
            expected_cleanup = "cleanup\n"
        stdout, stderr = child.communicate(timeout=10)
        assert stdout == b"", stdout
        assert not list(scratch.iterdir()), "scratch leaked after the signal"
        assert cleanup.read_text() == expected_cleanup, cleanup.read_text()
        assert child.returncode == 128 + sig, (child.returncode, stderr)
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGKILL)
EOF
		then
			[[ "$(snapshot "$R_OK")" == "$signal_before" && ! -s "$GH_LOG" ]] &&
				pass "$signal_case" || bad "$signal_case: repo changed or gh ran"
		else
			bad "$signal_case: interrupted run did not cleanly exit"
		fi
	done <<'EOF'
SIGTERM allocation
SIGTERM removal
SIGTERM tag
SIGINT tag
SIGHUP tag
EOF
	CL="$CLD" t verdict-changelog-directory "$R_OK" 2 - changelog-unreadable verdict-changelog-unreadable
	mkdir "$CLD/unsearchable"
	chmod 000 "$CLD/unsearchable"
	if [[ ! -x "$CLD/unsearchable" ]]; then
		CL="$CLD/unsearchable/nested/CHANGELOG.md" t verdict-changelog-unsearchable-parent "$R_OK" 2 - changelog-unreadable verdict-changelog-unreadable
	fi
	chmod 700 "$CLD/unsearchable"
	INJECT=(GIT_DIR="$R_BARE/.git")
	t verdict-git-dir-keeps-requested-repo "$R_OK" 0 "ok ok skip deferred" '' ok-all-pass
	for git_status in 0 127; do
		printf '#!/bin/sh\nexit %s\n' "$git_status" >"$EXE/git$git_status"
		chmod +x "$EXE/git$git_status"
		SITE=step4-manifest E_GIT="$EXE/git$git_status" t "verdict-target-git-$git_status" "$R_OK" 2 - target-unreadable verdict-target-unreadable
	done
	cat >"$EXE/git-target-diagnostic" <<'EOF'
#!/bin/sh
if [ "$6:$7:$8" = rev-parse:--verify:--end-of-options ]; then
	printf '%s\n' 'fatal: detected dubious ownership in repository fake-path' >&2
fi
exec "$REAL_GIT" "$@"
EOF
	chmod +x "$EXE/git-target-diagnostic" || exit 2
	INJECT=(REAL_GIT="$GIT_FIXTURE")
	SITE=step4-manifest E_GIT="$EXE/git-target-diagnostic" t verdict-target-stderr-is-diagnostic-only "$R_OK" 0 ok '' s4-ok
	printf '#!/bin/sh\nif [ "$6" = ls-tree ]; then exit 128; fi\nexec "%s" "$@"\n' "$GIT_FIXTURE" >"$EXE/git-tree-error"
	chmod +x "$EXE/git-tree-error"
	SITE=step4-manifest E_GIT="$EXE/git-tree-error" t verdict-target-tree-error "$R_OK" 2 - target-unreadable verdict-target-unreadable

	cat >"$EXE/git-tag-fault" <<'EOF'
#!/bin/bash
fault() {
	case "${PF_GIT_OUTPUT:-}" in
	blank-line) printf '\n' ;;
	unexpected) printf '%s\n' 'unexpected ref output' ;;
	warning) printf '%s\n' 'a ref was omitted' >&2 ;;
	*)
		if ((PF_GIT_STATUS >= 127)); then
		printf '%s\n' 'partial output before Git failed'
		fi
		;;
	esac
	exit "$PF_GIT_STATUS"
}
if [[ "$6:${7-}" == show-ref:--exists ]]; then
	exit 129
fi
case "$PF_GIT_PROBE:$6:${7-}" in
target*:for-each-ref:*)
	if [[ "${!#}" != refs/tags ]]; then
		[[ "$PF_GIT_PROBE" != target-verify ]] || { printf '%s\n' refs/tags/v1.2.3; exit 0; }
		fault
	fi
	;;
target-verify:rev-parse:--verify | type:cat-file:-t | peel:rev-parse:--verify)
	[[ "${!#}" != refs/tags/* ]] || fault
	;;
list:for-each-ref:*)
	[[ "${!#}" != refs/tags ]] || fault
	;;
ancestry:merge-base:--is-ancestor)
	fault
	;;
lock:diff-tree:*)
	[[ "${!#}" != ':(top,literal)uv.lock' ]] || fault
	;;
project:diff-tree:*)
	[[ "${!#}" != ':(top,literal)pyproject.toml' ]] || fault
	;;
esac
exec "$REAL_GIT" "$@"
EOF
	chmod +x "$EXE/git-tag-fault" || exit 2
	mk verdict-tags lock
	tag_repo="$R"
	while read -r probe status rc rows gate fixture output; do
		[[ "$gate" != - ]] || gate=''
		probe_repos=("$tag_repo")
		case "$probe" in lock | project) probe_repos+=("$tag_repo/plugins/demo") ;; esac
		for probe_repo in "${probe_repos[@]}"; do
			probe_case="verdict-git-$probe-$status${output:+-$output}"
			[[ "$probe_repo" == "$tag_repo" ]] || probe_case+=-subdir
			INJECT=(REAL_GIT="$GIT_FIXTURE" PF_GIT_PROBE="$probe" PF_GIT_STATUS="$status" PF_GIT_OUTPUT="$output")
			REPO_ARG="$probe_repo" E_GIT="$EXE/git-tag-fault" t "$probe_case" "$tag_repo" "$rc" "${rows//,/ }" "$gate" "$fixture"
		done
	done <<'EOF'
target 0 0 ok,ok,ok,deferred - lk-unchanged
target 0 2 ok tags-unreadable verdict-target-tag-unreadable blank-line
target 0 2 ok tags-unreadable verdict-target-tag-unreadable unexpected
target 0 2 ok tags-unreadable verdict-target-tag-unreadable warning
target 1 2 ok tags-unreadable verdict-target-tag-unreadable
target 2 2 ok tags-unreadable verdict-target-tag-unreadable
target 127 2 ok tags-unreadable verdict-target-tag-unreadable
target 128 2 ok tags-unreadable verdict-target-tag-unreadable
target-verify 0 2 ok tags-unreadable verdict-target-tag-unreadable
target-verify 1 2 ok tags-unreadable verdict-target-tag-unreadable
target-verify 127 2 ok tags-unreadable verdict-target-tag-unreadable
list 0 0 ok,ok,skip,deferred - lk-no-prev-tag
list 0 2 ok,ok tags-unreadable verdict-tag-list-unreadable blank-line
list 0 2 ok,ok tags-unreadable verdict-tag-list-unreadable unexpected
list 0 2 ok,ok tags-unreadable verdict-tag-list-unreadable warning
list 1 2 ok,ok tags-unreadable verdict-tag-list-unreadable
list 127 2 ok,ok tags-unreadable verdict-tag-list-unreadable
list 128 2 ok,ok tags-unreadable verdict-tag-list-unreadable
type 0 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
type 127 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
peel 0 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
peel 1 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
peel 127 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
peel 128 2 ok,ok tags-unreadable verdict-prev-tag-unreadable
ancestry 0 0 ok,ok,ok,deferred - lk-unchanged
ancestry 1 0 ok,ok,skip,deferred - lk-non-ancestor-prev
ancestry 127 2 ok,ok tags-unreadable verdict-tag-ancestry-unreadable
ancestry 128 2 ok,ok tags-unreadable verdict-tag-ancestry-unreadable
lock 0 0 ok,ok,ok,deferred - lk-unchanged
lock 1 0 ok,ok,warn,deferred - lk-changed-alone-warns
lock 127 2 ok,ok lockfile-unreadable verdict-lockfile-unreadable
lock 128 2 ok,ok lockfile-unreadable verdict-lockfile-unreadable
project 0 0 ok,ok,ok,deferred - lk-unchanged
project 1 0 ok,ok,ok,deferred - lk-unchanged
project 127 2 ok,ok lockfile-unreadable verdict-lockfile-unreadable
project 128 2 ok,ok lockfile-unreadable verdict-lockfile-unreadable
EOF
	trace_file="$OUTD/git-trace.log"
	INJECT=(GIT_TRACE=1 GIT_TRACE2=1 GIT_TRACE2_EVENT=1 GIT_TRACE_PERFORMANCE=1 GIT_TRACE_SETUP=1 GIT_TRACE2_PERF="$trace_file")
	t verdict-git-trace "$tag_repo" 0 "ok ok ok deferred" '' lk-unchanged
	[[ ! -e "$trace_file" ]] || bad 'verdict-git-trace: Git wrote inherited trace output'
	mk verdict-corrupt-target ok
	mkdir -p "$R/.git/refs/tags"
	printf 'invalid loose ref\n' >"$R/.git/refs/tags/v1.2.3"
	t verdict-corrupt-target-tag "$R" 2 ok tags-unreadable verdict-target-tag-unreadable
	printf '%040d\n' 1 >"$R/.git/refs/tags/v1.2.3"
	t verdict-dangling-target-tag "$R" 2 ok tags-unreadable verdict-target-tag-unreadable
	printf 'invalid loose ref\n' >"$tag_repo/.git/refs/tags/v1.2.2"
	t verdict-corrupt-earlier-tag "$tag_repo" 2 "ok ok" tags-unreadable verdict-tag-list-unreadable
	printf '%040d\n' 1 >"$tag_repo/.git/refs/tags/v1.2.2"
	t verdict-dangling-earlier-tag "$tag_repo" 2 "ok ok" tags-unreadable verdict-prev-tag-unreadable

	cat >"$EXE/git-scratch-lost" <<'EOF'
#!/bin/bash
if [[ "$6:${7-}" == cat-file:blob ]]; then
	rm -rf -- "$TMPDIR"/release-preflight.*
fi
exec "$REAL_GIT" "$@"
EOF
	chmod +x "$EXE/git-scratch-lost" || exit 2
	INJECT=(REAL_GIT="$GIT_FIXTURE")
	E_GIT="$EXE/git-scratch-lost" t verdict-strict-template-scratch-lost "$good_template" 2 - scratch-unavailable
	# Both manifest sites and the standalone template check need readable blobs
	# and matching jq status/output pairs. Empty output, tool errors and
	# unreadable blobs exit 2 even when a tool emitted a partial result.
	while read -r outcome manifest_rc manifest_rows template_rc template_rows template_fixture jq_exe git_exe; do
		manifest_repo="$R_OK" template_repo="$good_template"
		if [[ "$jq_exe" == - ]]; then jq_exe="$JQ_REAL"; else jq_exe="$EXE/$jq_exe"; fi
		if [[ "$git_exe" == - ]]; then git_exe="$GIT_FIXTURE"; else git_exe="$EXE/$git_exe"; fi
		manifest_gate='' manifest_fixture="s4-$outcome" template_gate=''
		case "$outcome" in
		ok) ;;
		bad) manifest_repo="$bad_manifest" template_repo="$bad_template" manifest_fixture=s4-behind ;;
		depth-limit)
			manifest_repo="$deep_manifest"
			manifest_gate='jq-unresolvable'
			manifest_fixture='verdict-manifest-jq-abort'
			;;
		unreadable-blob)
			manifest_gate=manifest-unreadable
			template_gate='template-unreadable'
			;;
		*)
			manifest_gate='jq-unresolvable'
			manifest_fixture='verdict-manifest-jq-abort'
			template_gate='jq-unresolvable'
			;;
		esac
		INJECT=(GIT_ICASE_PATHSPECS=1)
		SITE=step4-manifest E_JQ="$jq_exe" E_GIT="$git_exe" t "verdict-manifest-$outcome" "$manifest_repo" "$manifest_rc" "$manifest_rows" "$manifest_gate" "$manifest_fixture"
		case "$outcome" in
		ok) standalone_rows='ok ok skip deferred' standalone_fixture=ok-all-pass ;;
		bad) standalone_rows='ok fail skip deferred' standalone_fixture=verdict-manifest-mismatch-preflight ;;
		unreadable-blob) standalone_rows=ok standalone_fixture=verdict-manifest-unreadable-blob-preflight ;;
		*) standalone_rows=ok standalone_fixture=ev-jq-unset-with-manifests ;;
		esac
		INJECT=(GIT_ICASE_PATHSPECS=1)
		E_JQ="$jq_exe" E_GIT="$git_exe" t "verdict-manifest-preflight-$outcome" "$manifest_repo" "$manifest_rc" "$standalone_rows" "$manifest_gate" "$standalone_fixture"
		if [[ "$template_rc" != - ]]; then
			INJECT=(GIT_ICASE_PATHSPECS=1)
			E_JQ="$jq_exe" E_GIT="$git_exe" t "verdict-template-$outcome" "$template_repo" "$template_rc" "${template_rows//,/ }" "$template_gate" "$template_fixture"
		fi
	done <<'EOF'
ok 0 ok 0 ok,ok,skip,deferred cl-tpl-valid-no-exclusions - -
bad 1 fail 1 fail,ok,skip,deferred cl-tpl-invalid-unknown-key - -
empty 2 - 2 - verdict-template-jq-abort jq0 -
failure-without-verdict 2 - 2 - verdict-template-jq-abort jq1 -
no-result 2 - 2 - verdict-template-jq-abort jq4 -
false-on-success 2 - 2 - verdict-template-jq-abort jq-false-on-success -
true-on-failure 2 - 2 - verdict-template-jq-abort jq-true-on-failure -
exec-failure 2 - 2 - verdict-template-jq-abort jq127 -
unexpected-exit 2 - 2 - verdict-template-jq-abort jq5 -
unreadable-blob 2 - 2 - verdict-template-unreadable-blob - git-blob-error
depth-limit 2 - - - - - -
EOF

	printf '{}\n' >"$TMP/valid-template.json"
	mkdir "$TMP/gate-scratch" || exit 2
	strict_template_with_scratch() {
		# shellcheck source=plugins/skein/skills/release/lib/release-common.sh
		. "$LIB/release-common.sh"
		unset tmp
		case "$1" in
		empty) tmp='' ;;
		missing) tmp="$TMP/missing-gate-scratch" ;;
		regular) tmp="$TMP/valid-template.json" ;;
		directory) tmp="$TMP/gate-scratch" ;;
		esac
		# A missing scratch directory must be rejected before any byte checks.
		if [[ "$1" != directory ]]; then
			bytes_safe() { return 3; }
		fi
		release_validate_gates "$JQ_REAL" "$TMP/valid-template.json" strict
	}
	for scratch in unset empty missing regular directory; do
		helper_rc=0
		helper_out="$(strict_template_with_scratch "$scratch")" || helper_rc=$?
		helper_expected=4
		[[ "$scratch" != directory ]] || helper_expected=0
		[[ "$helper_rc" == "$helper_expected" && -z "$helper_out" ]] &&
			pass "verdict-strict-template-scratch-$scratch" ||
			bad "verdict-strict-template-scratch-$scratch: exit $helper_rc, want $helper_expected, stdout '$helper_out'"
	done

fi

# --- git-env: ambient Git settings cannot change the verdict or write -------
if in_group git-env; then
	mk git-env lock
	for pathspec in GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS; do
		INJECT=("$pathspec=1")
		SITE=step4-manifest t "git-env-pathspec-step4-$pathspec" "$R" 0 ok '' s4-ok
		INJECT=("$pathspec=1")
		t "git-env-pathspec-preflight-$pathspec" "$R" 0 'ok ok ok deferred' '' lk-unchanged
	done

	trace_home="$TMP/trace-home"
	mkdir -p "$trace_home" || exit 2
	for trace_target in normal perf event; do
		"$GIT_REAL" config --file "$trace_home/.gitconfig" "trace2.${trace_target}Target" "$R/trace-$trace_target" || exit 2
	done
	INJECT=(HOME="$trace_home")
	t git-env-trace2-home "$R" 0 'ok ok ok deferred' '' lk-unchanged
	INJECT=(GIT_CONFIG_GLOBAL="$trace_home/.gitconfig")
	SITE=step4-manifest t git-env-trace2-global-override "$R" 0 ok '' s4-ok
	INJECT=(GIT_CONFIG_SYSTEM="$trace_home/.gitconfig" GIT_CONFIG_NOSYSTEM=0)
	SITE=step4-manifest t git-env-trace2-system-override "$R" 0 ok '' s4-ok
	INJECT=(SYSTEM_CONFIG="$trace_home/.gitconfig")
	t git-env-trace2-system "$R" 0 'ok ok ok deferred' '' lk-unchanged

	for trace_target in normal perf event; do
		[[ ! -e "$R/trace-$trace_target" ]] || bad "git-env-trace2: Git created the $trace_target trace file"
	done
	mkdir "$TMP/global-owner-home" || exit 2
	"$GIT_REAL" config --file "$TMP/global-owner-home/.gitconfig" --add safe.directory "$R" || exit 2
	"$GIT_REAL" config --file "$TMP/owner-system-config" --add safe.directory "$R" || exit 2
	for owner_scope in global system none inherited; do
		owner_config=/dev/null owner_home="$TMP/home"
		owner_rc=0 preflight_rows='ok ok ok deferred' step4_rows=ok owner_gate=''
		preflight_fixture=lk-unchanged step4_fixture=s4-ok
		case "$owner_scope" in
		global) owner_home="$TMP/global-owner-home" ;;
		system) owner_config="$TMP/owner-system-config" ;;
		none | inherited)
			owner_rc=2 preflight_rows=- step4_rows=- owner_gate=target-unreadable
			preflight_fixture=git-env-owner-untrusted step4_fixture=verdict-target-unreadable
			;;
		esac
		for owner_site in preflight step4-manifest; do
			INJECT=(HOME="$owner_home" SYSTEM_CONFIG="$owner_config" ASSUME_OTHER_OWNER=1)
			if [[ "$owner_scope" == inherited ]]; then
				INJECT+=(GIT_CONFIG_GLOBAL="$TMP/global-owner-home/.gitconfig" GIT_CONFIG_SYSTEM="$TMP/owner-system-config"
					GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$R")
			fi
			owner_rows="$preflight_rows" owner_fixture="$preflight_fixture"
			if [[ "$owner_site" == step4-manifest ]]; then
				owner_rows="$step4_rows" owner_fixture="$step4_fixture"
			fi
			owner_case="git-env-owner-$owner_scope-$owner_site"
			SITE="$owner_site" t "$owner_case" "$R" "$owner_rc" "$owner_rows" "$owner_gate" "$owner_fixture"
			if [[ "$owner_rc" == 2 && "$ERR" != *ownership*safe.directory* ]]; then
				bad "$owner_case: missing ownership/safe.directory diagnostic (stderr: $ERR)"
			fi
		done
	done

	cat >"$EXE/git-env-probe" <<'EOF'
#!/bin/bash
for name in $TEST_GIT_SETTINGS; do
	[[ -z "${!name+x}" ]] || exit 91
done
exec "$REAL_GIT" "$@"
EOF
	chmod +x "$EXE/git-env-probe" || exit 2
	git_settings=(GIT_DIR GIT_PREFIX GIT_INDEX_FILE GIT_CEILING_DIRECTORIES GIT_NAMESPACE
		GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
		GIT_SHALLOW_FILE GIT_ATTR_SOURCE GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
		GIT_SSH_COMMAND GIT_ASKPASS GIT_FUTURE_READ_SETTING)
	trace_file="$OUTD/product-env-trace"
	INJECT=(REAL_GIT="$GIT_FIXTURE" TEST_GIT_SETTINGS="${git_settings[*]}" GIT_TRACE2_EVENT="$trace_file")
	for setting in "${git_settings[@]}"; do
		INJECT+=("$setting=inherited")
	done
	SITE=step4-manifest E_GIT="$EXE/git-env-probe" t git-env-pinned-executable "$R_BARE" 0 skip '' s4-bare-skips
	[[ ! -e "$trace_file" ]] || bad 'git-env-pinned-executable: Git wrote inherited trace output'
fi

# --- so: --section-out -------------------------------------------------------
if in_group so; then
	so_bytes() { # <file> <expected-bytes-printf-format>
		# shellcheck disable=SC2059
		printf -- "$2" >"$TMP/so-want"
		cmp -s "$1" "$TMP/so-want"
	}
	extra --section-out "$OUTD/plain.md"
	CL="$FIX/CHANGELOG.md" t so-plain "$R_OK" 0 "ok ok skip deferred"
	so_bytes "$OUTD/plain.md" '### Added\n\n- Thing.\n' && pass "so-plain: exact bytes" || bad "so-plain: section bytes differ"
	mkdir "$OUTD/-"
	(
		# exit "$fail" below must report only this subshell's cases, not earlier ones;
		# the reset is meant to stay local to the subshell.
		# shellcheck disable=SC2030
		fail=0
		cd "$OUTD" || exit 2
		INJECT=(OLDPWD="$R_OK")
		extra --section-out -/notes.md
		CL="$FIX/CHANGELOG.md" t so-dash-section-parent "$R_OK" 0 "ok ok skip deferred" '' so-plain
		so_bytes "$OUTD/-/notes.md" '### Added\n\n- Thing.\n' ||
			bad 'so-dash-section-parent: section bytes written to the wrong path'
		rm -f "$OUTD/-/notes.md"
		INJECT=(TMPDIR=- OLDPWD="$R_OK")
		t so-dash-scratch-parent "$R_OK" 0 "ok ok skip deferred" '' ok-all-pass
		[[ -z "$(ls -A "$OUTD/-")" ]] || bad 'so-dash-scratch-parent: scratch space was left behind'
		exit "$fail"
	) || bad 'so-dash-relative-paths: a dash directory case failed'
	extra --section-out "$OUTD/crlf.md"
	CL="$CLD/crlf.md" t so-crlf "$R_OK" 0 "ok ok skip deferred"
	so_bytes "$OUTD/crlf.md" '### Added\r\n\r\n- Thing.\r\n' && pass "so-crlf: CRs preserved" || bad "so-crlf: section bytes differ"
	extra --section-out "$OUTD/compose.md"
	CL="$CLD/compose.md" t so-compose-no-template "$R_OK" 0 "ok ok skip deferred"
	so_bytes "$OUTD/compose.md" 'Prose line.\n\n### Added\n\n- Thing.\n\n\n### Internal\n\n- Plumbing.\n' &&
		pass "so-compose: compare line dropped, exclusions absent without a template" || bad "so-compose: section bytes differ"
	mk so-tpl ok .release-template.json '{"excluded_sections":["### Internal"]}'
	extra --section-out "$OUTD/excl.md"
	CL="$CLD/compose.md" t so-templated-exclusions "$R" 0 "ok ok skip deferred"
	so_bytes "$OUTD/excl.md" 'Prose line.\n\n### Added\n\n- Thing.\n' && pass "so-templated: exclusions and compare line dropped" || bad "so-templated: section bytes differ"
	backslash_scratch="$SCR/"'scratch\t'
	mkdir -p "$backslash_scratch"
	extra --section-out "$OUTD/excl-backslash.md"
	SCR="$backslash_scratch" CL="$CLD/compose.md" t so-backslash-scratch-exclusions "$R" 0 "ok ok skip deferred" '' so-templated-exclusions
	so_bytes "$OUTD/excl-backslash.md" 'Prose line.\n\n### Added\n\n- Thing.\n' || bad 'so-backslash-scratch-exclusions: excluded bytes escaped the filter'
	rmdir "$backslash_scratch"
	# NUL and invalid bytes never reach the output: the verdict is fail, nothing is written.
	extra --section-out "$OUTD/nul.md"
	CL="$CLD/nul.md" t so-nul-writes-nothing "$R_OK" 1 "fail ok skip deferred"
	[[ ! -e "$OUTD/nul.md" ]] && pass "so-nul: no file" || bad "so-nul: a file was written"
	extra --section-out "$OUTD/missing.md"
	CL="$CLD/missing-section.md" t so-missing-section-writes-nothing "$R_OK" 1 "fail ok skip deferred"
	[[ ! -e "$OUTD/missing.md" ]] && pass "so-missing: no file" || bad "so-missing: a file was written"
	# Invalid destinations have the same verdict with and without section content.
	printf 'keep' >"$OUTD/existing.md"
	mkdir -p "$R_OK/subdir" || exit 2
	ln -s "$OUTD/dangling-target.md" "$OUTD/link.md" || exit 2
	ln -s "$R_OK" "$OUTD/repo-link" || exit 2
	while IFS='|' read -r name destination want_rc gate; do
		fixture="$name"
		[[ "$name" != so-refuses-empty-leaf && "$name" != so-refuses-empty-argument ]] || fixture=so-refuses-existing-file
		for section in ok missing-section no-such-file; do
			extra --section-out "$destination"
			CL="$CLD/$section.md" t "$name ($section)" "$R_OK" "$want_rc" - "$gate" "$fixture"
		done
	done <<EOF
so-refuses-existing-file|$OUTD/existing.md|1|bad-arguments
so-refuses-repo-local-path|$R_OK/section.md|1|bad-arguments
so-refuses-git-dir-path|$R_OK/.git/section.md|1|bad-arguments
so-refuses-repo-subdir-path|$R_OK/subdir/section.md|1|bad-arguments
so-refuses-symlink-destination|$OUTD/link.md|1|bad-arguments
so-refuses-symlinked-parent-into-repo|$OUTD/repo-link/via-link.md|1|bad-arguments
so-refuses-empty-leaf|$OUTD/|1|bad-arguments
so-refuses-empty-argument||1|bad-arguments
so-missing-parent-dir|$OUTD/no-such-dir/x.md|2|section-out-unavailable
EOF
	[[ "$(cat "$OUTD/existing.md")" == keep ]] || bad 'so-existing: file was modified'
	[[ ! -e "$OUTD/dangling-target.md" && ! -e "$OUTD/no-such-dir" ]] || bad 'so-invalid-destination: a path was created'
	cat >"$EXE/git-dir-fault" <<'EOF'
#!/bin/sh
if [ "$6" = rev-parse ] && { [ "$7" = "$PF_GIT_DIR_PROBE" ] || [ "${8-}" = "$PF_GIT_DIR_PROBE" ]; }; then
	[ "$PF_GIT_DIR_PROBE" != --is-bare-repository ] || printf 'true\n'
	exit "$PF_GIT_PROBE_RC"
fi
exec "$REAL_GIT" "$@"
EOF
	chmod +x "$EXE/git-dir-fault" || exit 2
	for probe in --show-toplevel --absolute-git-dir --git-common-dir; do
		for git_probe_rc in 0 128; do
			INJECT=(PF_GIT_DIR_PROBE="$probe" PF_GIT_PROBE_RC="$git_probe_rc" REAL_GIT="$GIT_FIXTURE")
			extra --section-out "$OUTD/unresolved-repo.md"
			E_GIT="$EXE/git-dir-fault" t "so-unresolved-repo ($probe, $git_probe_rc)" "$R_OK" 2 - repo-unreadable ar-repo-not-a-directory
		done
	done
	[[ ! -e "$OUTD/unresolved-repo.md" ]] || bad 'so-unresolved-repo: output path was created'
	"$GIT_REAL" clone -q --bare --no-hardlinks "$R_OK" "$REPOS/bare-git" || exit 2
	extra --section-out "$OUTD/bare-git.md"
	CL="$CLD/ok.md" t so-bare-git-repo "$REPOS/bare-git" 0 "ok ok skip deferred" '' so-plain
	bare_system_config="$TMP/bare-system-config"
	"$GIT_REAL" config --file "$bare_system_config" safe.bareRepository explicit || exit 2
	BARE_POLICY_SUPPORTED=no
	if bare_probe="$(SYSTEM_CONFIG="$bare_system_config" GIT_CONFIG_SYSTEM='' GIT_CONFIG_NOSYSTEM=0 \
		"$GIT_FIXTURE" -C "$REPOS/bare-git" rev-parse HEAD 2>&1)"; then
		printf 'SKIP: so-bare-system-config (Git does not enforce safe.bareRepository)\n'
	else
		[[ "$bare_probe" == *safe.bareRepository* ]] || {
			bad "so-bare-system-config: $bare_probe"
			exit 1
		}
		BARE_POLICY_SUPPORTED=yes
		INJECT=(GIT_CONFIG_SYSTEM="$bare_system_config")
		CL="$CLD/ok.md" t so-bare-ignores-system-override "$REPOS/bare-git" 0 "ok ok skip deferred" '' so-plain
		INJECT=(SYSTEM_CONFIG="$bare_system_config")
		CL="$CLD/ok.md" t so-bare-honours-protected-system-config "$REPOS/bare-git" 2 - target-unreadable ar-unknown-commit
	fi

	INJECT=(PF_GIT_DIR_PROBE=--is-bare-repository PF_GIT_PROBE_RC=128 REAL_GIT="$GIT_FIXTURE")
	extra --section-out "$OUTD/unresolved-repo.md"
	CL="$CLD/ok.md" E_GIT="$EXE/git-dir-fault" t so-bare-git-probe-failed "$REPOS/bare-git" 2 - repo-unreadable ar-repo-not-a-directory
	[[ ! -e "$OUTD/unresolved-repo.md" ]] || bad 'so-bare-git-probe-failed: output path was created'
	mk $'so-newline-checkout\n' ok
	mkdir -p "$R/subdir" || exit 2
	for section in ok missing-section; do
		extra --section-out "$R/subdir/section.md"
		CL="$CLD/$section.md" t "so-refuses-newline-checkout ($section)" "$R" 1 - bad-arguments so-refuses-repo-local-path
	done
	[[ ! -e "$R/subdir/section.md" ]] || bad 'so-refuses-newline-checkout: file created in the repo'
	newline_parent="$OUTD/"$'parent\n'
	mkdir -p "$newline_parent" "$OUTD/parent"
	extra --section-out "$newline_parent/section.md"
	CL="$FIX/CHANGELOG.md" t so-preserves-newline-parent "$R_OK" 0 "ok ok skip deferred" '' so-plain
	so_bytes "$newline_parent/section.md" '### Added\n\n- Thing.\n' && [[ ! -e "$OUTD/parent/section.md" ]] ||
		bad 'so-preserves-newline-parent: section bytes written to the wrong path'
	newline_scratch="$SCR/"$'scratch\n'
	mkdir -p "$newline_scratch"
	SCR="$newline_scratch" t so-newline-scratch-parent "$R_OK" 0 "ok ok skip deferred" '' so-plain
	rmdir "$newline_scratch"
fi

# --- diff: the changelog-section verdict equals resync-gate's ----------------
if in_group diff; then
	for definition in VH_AWK VH_AWK_ARGS TRIM_AWK COMPARE_SHAPED_RE UTF8_HIGH; do
		case "$definition" in
		VH_AWK) extract="/^VH_AWK=/,/^}'\$/p" ;;
		*) extract="/^$definition=/p" ;;
		esac
		sed -n "$extract" "$LIB/release-preflight.sh" >"$TMP/parser-preflight" || exit 2
		sed -n "$extract" "$LIB/resolve-template-marker.sh" >"$TMP/parser-resolver" || exit 2
		[[ -s "$TMP/parser-preflight" ]] && cmp -s "$TMP/parser-preflight" "$TMP/parser-resolver" &&
			pass "diff: $definition matches the resolver byte-for-byte" ||
			bad "diff: $definition missing or differs between preflight and the resolver"
	done
	mk diff-tpl ok .release-template.json '{"excluded_sections":["### Internal"]}'
	R_DT="$R"
	mk diff-tpl-bad ok .release-template.json '{"bogus":1}'
	R_DB="$R"
	n_cmp=0 n_ok=0 n_fail=0
	for repo in "$R_OK" "$R_DT" "$R_DB"; do
		before_diff="$(snapshot "$repo")" || exit 2
		: >"$GH_LOG"
		for f in "$CLD"/*.md; do
			base="${f##*/}"
			# The invalid-template repo only needs a handful: every verdict there is a stop.
			[[ "$repo" != "$R_DB" || "$base" == ok.md || "$base" == missing-section.md || "$base" == nul.md ]] || continue
			sha="$("$GIT_REAL" -C "$repo" rev-parse HEAD)"
			run_script --site preflight --repo "$repo" --head-sha "$sha" --version 1.2.3 --changelog "$f"
			gate="$(RELEASE_JQ="$JQ_REAL" RELEASE_GIT="$GIT_REAL" "$LIB/resolve-template-marker.sh" --site resync-gate \
				--repo "$repo" --head-sha "$sha" --changelog "$f" --version 1.2.3 2>/dev/null)"
			gate_rc=$?
			if [[ "$RC" != [01] || "$gate_rc" != [01] ]] ||
				! pf_status="$("$JQ_REAL" -er '.rows[0].status | select(. == "ok" or . == "fail")' <<<"$OUT")" ||
				! stops="$("$JQ_REAL" -er '.rows.stops | booleans | tostring' <<<"$gate")"; then
				bad "diff: ${repo##*/} x $base: missing comparison verdict (preflight exit $RC, resync-gate exit $gate_rc)"
				continue
			fi
			reason="$("$JQ_REAL" -r '.rows.reason // ""' <<<"$gate")"
			# resync-gate also stops on template drift of the composed body; only
			# its section and template reasons are the changelog-section verdict.
			gate_fail=false
			if [[ "$stops" == true ]]; then
				case "$reason" in
				"body (missing CHANGELOG section)" | "body (CHANGELOG section not valid UTF-8 text)" | "template ("*) gate_fail=true ;;
				esac
			fi
			pf_fail=false
			[[ "$pf_status" == fail ]] && pf_fail=true
			n_cmp=$((n_cmp + 1))
			[[ "$pf_fail" == true ]] && n_fail=$((n_fail + 1)) || n_ok=$((n_ok + 1))
			[[ "$pf_fail" == "$gate_fail" ]] ||
				bad "diff: ${repo##*/} x $base: preflight fail=$pf_fail but resync-gate stops=$stops reason='$reason'"
		done
		[[ "$(snapshot "$repo")" == "$before_diff" && ! -s "$GH_LOG" && -z "$(ls -A "$SCR")" ]] ||
			bad "diff: ${repo##*/}: preflight changed the repo, called gh or left scratch space"
	done
	[[ "$n_cmp" -ge 40 && "$n_ok" -ge 10 && "$n_fail" -ge 10 ]] &&
		pass "diff: preflight changelog-section equals resync-gate on $n_cmp pairs ($n_ok ok, $n_fail fail)" ||
		bad "diff: too few comparisons to be meaningful ($n_cmp pairs, $n_ok ok, $n_fail fail)"
fi

# --- mutations: one per check, each must be caught ---------------------------
# Each mutation edits a scratch copy of lib/ and re-runs one group of this suite
# against it (RELEASE_LIB_DIR); the child must exit non-zero with a FAIL line.
# A mutation that does not change the script (a sed that no longer matches) is
# itself a failure, so the proof cannot silently go vacuous.
if [[ -z "$PF_GROUP" && -z "${PF_NO_MUTATION:-}" ]]; then
	mutate() { # <label> <group> <awk-program> <expected-FAIL-text> [lib-script]
		local label="$1" group="$2" prog="$3" want="$4" mdir="$TMP/mut-$1" out rc target="${5:-release-preflight.sh}"
		mkdir -p "$mdir"
		cp "$LIB"/*.sh "$mdir/"
		awk "$prog" "$LIB/$target" >"$mdir/$target.new" && mv "$mdir/$target.new" "$mdir/$target"
		chmod +x "$mdir/$target"
		if cmp -s "$LIB/$target" "$mdir/$target"; then
			bad "mutation $label: the edit did not change the script"
			return
		fi
		out="$(RELEASE_LIB_DIR="$mdir" PF_GROUP="$group" PF_NO_MUTATION=1 PF_FAIL_FAST=1 bash "${BASH_SOURCE[0]}" 2>&1)"
		rc=$?
		# The failure must be the one this mutation should cause, not an accident.
		if [[ "$rc" -ne 0 && "$out" == *"$want"* ]]; then
			pass "mutation $label: the $group group detects it ($(grep -m1 'FAIL: ' <<<"$out" | cut -c1-90))"
		else
			bad "mutation $label: the $group group did not fail as expected (rc=$rc, wanted FAIL text '$want'): $out"
		fi
	}
	# changelog-section: a missing or empty section stops being a failure.
	mutate changelog cl '{ sub(/1\) add_row changelog-section fail/, "1) add_row changelog-section ok") } { print }' 'FAIL: cl-'
	mutate template-bytes cl '/bytes_safe "\$2" strict \|\| \{/ { skip=1 } skip && /^\t\t\}/ { skip=0; next } !skip' 'FAIL: cl-tpl-bytes-' release-common.sh
	mutate template-surrogates cl '/template_surrogates_safe "\$2" \|\| \{/ { skip=1 } skip && /^\t\t\}/ { skip=0; next } !skip' 'FAIL: cl-tpl-surrogate-lone-low:' release-common.sh
	mutate scratch-path verdict '/\[\[ "\$scratch_path" == .*release-preflight\.\*/ { sub(/\[\[ .* \]\]/, ":") } { print }' 'FAIL: verdict-scratch-not-created:'
	mutate cleanup-result verdict '/rm -rf -- "\$scratch" &&/ { sub(/ && .*/, " || :; then") } { print }' 'FAIL: verdict-cleanup-rm-1:'
	mutate cleanup-postcondition verdict '/rm -rf -- "\$scratch" &&/ { sub(/ && .*; then/, "; then") } { print }' 'FAIL: verdict-cleanup-rm-0:'
	mutate abort-cleanup verdict '/&& ! cleanup_section; then/ { sub(/! cleanup_section/, "false") } { print }' 'FAIL: verdict-abort-cleanup-rm-1:'
	mutate signal-cleanup verdict '!/trap .*interrupt_cleanup 143.* TERM/' 'FAIL: verdict-cleanup-signal-SIGTERM-allocation:'
	mutate forget-cleanup-path verdict '/rm -rf -- "\$scratch" &&/ { print "\ttmp=\047\047" } { print }' 'FAIL: verdict-cleanup-signal-SIGTERM-removal:'
	mutate inherited-repo-dirs verdict '!/^repo_root=.*repo_git_dir=.*repo_common_dir=/' 'FAIL: verdict-scratch-ignores-inherited-repo-dirs:'
	mutate normalized-changelog-write verdict '
		/^prepare_section\(\)/ { normalize = 1 }
		/^read_exclusions\(\)/ { normalize = 0 }
		normalize && /^\t\($/ { next }
		normalize && /^\t\twhile / { sub(/^\t/, "") }
		normalize && /\|\| exit 1$/ {
			sub(/^\t/, "")
			sub(/exit 1$/, "environment_failure scratch-unavailable \047Could not write the normalized CHANGELOG\047")
		}
		normalize && /^\t\tdone$/ { next }
		normalize && /^\t\) </ { sub(/\)/, "done") }
		{ print }
	' 'FAIL: verdict-changelog-normalization-write: stdout is not exactly one JSON object:'
	mutate dash-relative-directory so '!/^\t\[\[ "\$dir" == \/\* \]\] \|\| dir="\.\/\$dir"$/' 'FAIL: so-dash-section-parent:' release-common.sh
	mutate inherited-section-src cl '!/^unset SECTION_SRC$/' 'FAIL: cl-inherited-section-src:'
	mutate section-out-validation so '!/^[[:space:]]+validate_section_out$/; /^write_section\(\) \{/ { print "\tvalidate_section_out" }' 'FAIL: so-refuses-existing-file (missing-section):'
	# manifest-versions: any version string, not the target, is accepted.
	mutate manifest mf '{ sub(/\.version == \$want/, ".version != null") } { print }' 'FAIL: mf-'
	mutate empty-manifest-verdict verdict '/case "\$rc:\$verdict" in/ { print "\t\t[[ -n \"$verdict\" || \"$rc\" != 0 ]] || verdict=true" } { print }' 'FAIL: verdict-manifest-empty:'
	mutate manifest-parser-error verdict '
		/input \| if \.version/ { sub(/input \|/, "try (input |") }
		/else false end/ { sub(/else false end/, "else false end) catch false") }
		{ print }
	' 'FAIL: verdict-manifest-depth-limit:'
	mutate template-tool-failure verdict '/gate=.*release_validate_gates/ { print; print "\tif ((rc == 2)); then rc=1; gate=jq-empty; fi"; next } { print }' 'FAIL: verdict-template-empty:'
	mutate strict-template-scratch verdict '/\[\[ -d "\$\{tmp:-\}" \]\] \|\| return 4/ { sub(/return 4/, "return 2") } { print }' 'FAIL: verdict-strict-template-scratch-lost:' release-common.sh
	mutate strict-template-scratch-mapping verdict '!/4\) environment_failure scratch-unavailable/' 'FAIL: verdict-strict-template-scratch-lost:'
	mutate manifest-blob-failure verdict '!/environment_failure manifest-unreadable/' 'FAIL: verdict-manifest-unreadable-blob:'
	mutate changelog-extractor-failure verdict '/out="\$\(section_exact/ { sub(/ \|\| .*/, "") } { print }' 'FAIL: verdict-changelog-exact:' release-common.sh
	mutate strict-section-pipefail verdict '/&& ! -o pipefail/ { sub(/\[\[ .* \]\]/, "false") } { print }' 'FAIL: verdict-strict-section_publishable-without-pipefail:' release-common.sh
	mutate manifest-unpaired-surrogate s4 '/local unicode=/ { $0 = "\tlocal unicode=\047u[0-9a-fA-F]{4}\047" } { print }' 'FAIL: s4-package-unpaired-high ('
	mutate inherited-git-dir verdict '{ sub(/compgen -e GIT_/, "compgen -e GIT_TRACE") } { print }' 'FAIL: verdict-git-dir-keeps-requested-repo:'
	mutate target-tag-portability verdict '
		/found_refs=.*list_tag_refs/ {
			print "\t\tfound_refs=\"$(list_tag_refs \"$target_ref\" && { g show-ref --exists \"$target_ref\" >/dev/null 2>&1; status=$?; ((status == 0 || status == 2)); })\" ||"
			next
		}
		{ print }
	' 'FAIL: verdict-git-target-0:'
	mutate tag-list-warning verdict '/^\t\[\[ "\$diagnostics"/ { sub(/\[\[ .* \]\] && /, "") } { print }' 'FAIL: verdict-git-target-0-warning:'
	mutate git-trace verdict '{ sub(/compgen -e GIT_/, "compgen -e GIT_DIR") } { print }' 'FAIL: verdict-git-trace:'
	mutate git-pathspecs git-env '{ sub(/compgen -e GIT_/, "compgen -e GIT_DIR") } { print }' 'FAIL: git-env-pathspec-step4-'
	mutate git-protected-config git-env '
		/GIT_TRACE2=0/ { print "\tGIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 \\" }
		{ print }
	' 'FAIL: git-env-owner-global-preflight:'
	mutate git-protected-system-config git-env '
		/GIT_TRACE2=0/ { print "\tGIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 \\" }
		{ print }
	' 'FAIL: git-env-owner-system-preflight:'
	mutate git-ownership-diagnostic git-env '!/printf .*Git rejected repository ownership/' 'FAIL: git-env-owner-none-preflight: missing ownership/safe.directory diagnostic'
	mutate git-trace2-config git-env '
		/GIT_TRACE2=0/ { sub(/GIT_TRACE2=0 GIT_TRACE2_PERF=0 GIT_TRACE2_EVENT=0 /, "") }
		{ print }
	' 'FAIL: git-env-trace2-home: the repo (or the CHANGELOG) changed during the run'
	mutate inherited-git-selector git-env '/unset "\$git_setting"/ { sub(/unset/, "[[ \"$git_setting\" == GIT_FUTURE_READ_SETTING ]] || unset") } { print }' 'FAIL: git-env-pinned-executable:'
	if [[ "$BARE_POLICY_SUPPORTED" == yes ]]; then
		mutate inherited-system-config so '/unset "\$git_setting"/ { sub(/unset/, "[[ \"$git_setting\" == GIT_CONFIG_SYSTEM ]] || unset") } { print }' 'FAIL: so-bare-ignores-system-override:'
	fi
	mutate tag-ancestry-status verdict '/case "\$ancestor_rc" in/ { print "\t((ancestor_rc == 0)) || ancestor_rc=1" } { print }' 'FAIL: verdict-git-ancestry-127:'
	mutate previous-tag-type lk '/tree \| blob\) ancestor_rc=1/ { sub(/ancestor_rc=1/, "environment_failure tags-unreadable non-commit") } { print }' 'FAIL: lk-prev-tree:'
	# lockfile-churn: the unrelated-churn warning is never raised.
	mutate lockfile lk '{ sub(/\(\(lock_rc == 1 && project_rc == 0\)\)/, "((lock_rc == 9))") } { print }' 'FAIL: lk-'
	mutate relative-lockfile-pathspec lk '/g diff-tree/ { gsub(/\047:\(top,literal\)|\047/, "") } { print }' 'FAIL: lk-subdir-changed-alone:'
	mutate relative-project-pathspec lk '/g diff-tree.*pyproject/ { gsub(/\047:\(top,literal\)|\047/, "") } { print }' 'FAIL: lk-subdir-'
	if [[ "$SHA256_SUPPORTED" == yes ]]; then
		mutate abbreviated-target ar '/\[\[ "\$target_oid" == "\$head_sha" \]\]/ { $0="\t:" } { print }' 'FAIL: ar-sha256-prefix-preflight:'
	fi
	mutate pager lk '{ sub(/ --no-pager /, " ") } { print }' 'FAIL: lk-local-pagers: Git wrapper must pass --no-pager'
	# notes-size: the check stops reporting deferred.
	mutate notes-size base '{ sub(/add_row notes-size deferred/, "add_row notes-size ok") } { print }' 'FAIL: ok-all-pass'
	# read-only: the script writes into the checkout.
	mutate writes-repo base '$0 == "check_manifests" { print ": >\"$repo/stray\"" } { print }' 'FAIL: ok-all-pass: the repo (or the CHANGELOG) changed during the run'
	mutate creates-empty-dir base '$0 == "check_manifests" { print "/bin/mkdir -- \"$repo/.git/stray-empty\"" } { print }' 'FAIL: ok-all-pass: the repo (or the CHANGELOG) changed during the run'
	mutate changes-dir-mode base '$0 == "check_manifests" { print "/bin/chmod +t \"$repo/.git\"" } { print }' 'FAIL: ok-all-pass: the repo (or the CHANGELOG) changed during the run'
	mutate changes-file-mode base '$0 == "check_manifests" { print "/bin/chmod 0644 \"$repo/.git/config\"" } { print }' 'FAIL: ok-all-pass: the repo (or the CHANGELOG) changed during the run'
	# unpinned tools: the script launches something outside the minimal PATH.
	mutate calls-unpinned base '$0 == "check_manifests" { print "sort </dev/null >/dev/null" } { print }' 'FAIL: ok-all-pass: stderr must be empty'
	# gh-free: the script shells out to gh.
	mutate calls-gh base '$0 == "check_manifests" { print "gh release list >/dev/null 2>&1" } { print }' 'FAIL: ok-all-pass: gh was called'
fi

# shellcheck disable=SC2031 # only the so-dash subshell resets fail, on purpose
exit "$fail"
