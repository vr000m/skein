#!/usr/bin/env bash
# test-ci-select.sh — scripts/ci-select.sh (path selection) and the
# `just ci-normal` recipe. Selection is a pure function of the changed paths:
# table-driven, offline, and anything it cannot place selects every group with
# the reason on stderr. Stdout carries group names only.
#
# Run it as `/bin/bash tests/ci/test-ci-select.sh` (bash 3.2 on macOS); the
# script under test is called as "$BASH" <script>.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted text that must stay literal
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FIX="$ROOT/tests/ci/fixtures/select"
SELECT="$ROOT/scripts/ci-select.sh"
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

for tool in git just; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

# shellcheck source=scripts/lib/ci-groups.sh
. "$ROOT/scripts/lib/ci-groups.sh"

# The expected sets come from the map, so a rebalance does not break the table.
norm() { sort -u | tr '\n' ' ' | sed 's/ $//'; }
ALL="$(ci_legs | norm)"
always_groups() {
	local g
	for g in $(ci_legs); do
		if ci_group_always_on "$g"; then printf '%s\n' "$g"; fi
	done
}
SITE_OWNER="$(ci_group_owning site-tests)"
SITE="$({
	printf '%s\n' "$SITE_OWNER"
	always_groups
} | norm)"
DOCS="$({
	ci_group_owning docs-tests
	always_groups
} | norm)"
ALWAYS="$(always_groups | norm)"
LIGHT="$(ci_legs | grep -vxE 'parity-release|gauntlet-c' | norm)"

expand() {
	case "$1" in
	all) printf '%s' "$ALL" ;;
	site) printf '%s' "$SITE" ;;
	core | always) printf '%s' "$ALWAYS" ;;
	docs) printf '%s' "$DOCS" ;;
	light) printf '%s' "$LIGHT" ;;
	+release) printf '%s\nparity-release\n' "$(tr ' ' '\n' <<<"$LIGHT")" | norm ;;
	+gauntlet) printf '%s\ngauntlet-c\n' "$(tr ' ' '\n' <<<"$LIGHT")" | norm ;;
	*) printf '%s' "$1" ;;
	esac
}

if [[ ! -f "$SELECT" ]]; then
	fail "scripts/ci-select.sh does not exist"
	echo "---"
	echo "Passed: $pass_count  Failed: $fail_count"
	exit 1
fi

# OUT / ERR / RC hold the last run_split result.
OUT="" ERR="" RC=0
run_split() {
	set +e
	"$@" >"$SCRATCH/out" 2>"$SCRATCH/err"
	RC=$?
	set -e
	OUT="$(cat "$SCRATCH/out")"
	ERR="$(cat "$SCRATCH/err")"
}

# --- scratch repo --------------------------------------------------------

SEED_FILES="site/a.txt site/b.txt README.md AGENTS.md CHANGELOG.md LICENSE docs/d.md docs/state-schema.md docs/decisions/README.md scripts/s.sh plugins/skein/skills/x/SKILL.md tests/t.sh justfile ci-tools.env .pre-commit-config.yaml ruff.toml .github/workflows/ci.yml top.txt"

mk_repo() {
	local dir="$1" f
	mkdir -p "$dir"
	git -C "$dir" init -q
	git -C "$dir" symbolic-ref HEAD refs/heads/main
	git -C "$dir" config user.name t
	git -C "$dir" config user.email t@example.invalid
	git -C "$dir" config commit.gpgsign false
	for f in $SEED_FILES; do
		mkdir -p "$dir/$(dirname "$f")"
		printf 'seed %s\nsecond line of %s\nthird line of %s keeps rename detection stable\n' "$f" "$f" "$f" >"$dir/$f"
	done
	# shellcheck disable=SC2086  # SEED_FILES is a space-separated path list
	git -C "$dir" add -- $SEED_FILES
	git -C "$dir" commit -q -m seed
}

# reset_repo DIR: detached at BASE, clean tree.
reset_repo() {
	git -C "$1" checkout -q -f --detach "$BASE"
	git -C "$1" clean -fdq
}

apply_ops() {
	local dir="$1" ops="$2" op kind arg old new
	local -a list=()
	[[ -n "$ops" ]] || return 0
	IFS=';' read -r -a list <<<"$ops"
	for op in "${list[@]}"; do
		kind="${op%%:*}"
		arg="${op#*:}"
		case "$kind" in
		M) printf 'edit\n' >>"$dir/$arg" ;;
		A | U)
			mkdir -p "$dir/$(dirname "$arg")"
			printf 'new %s\n' "$arg" >"$dir/$arg"
			;;
		D) rm -f "$dir/$arg" ;;
		R | C)
			old="${arg%%>*}"
			new="${arg#*>}"
			mkdir -p "$dir/$(dirname "$new")"
			if [[ "$kind" == R ]]; then mv "$dir/$old" "$dir/$new"; else cp "$dir/$old" "$dir/$new"; fi
			;;
		T)
			rm -f "$dir/$arg"
			ln -s target "$dir/$arg"
			;;
		S) git -C "$dir" add -- "$arg" ;;
		esac
	done
}

R="$SCRATCH/repo"
mk_repo "$R"
BASE="$(git -C "$R" rev-parse HEAD)"

# check NAME EXPECT: rc 0, stdout is exactly the expected group set, one name
# per line with no duplicates and no reason text; selecting everything or
# anything fail-safe must explain itself on stderr.
check() {
	local name="$1" expect got want bad=""
	want="$(expand "$2")"
	got="$(printf '%s\n' "$OUT" | norm)"
	if [[ "$RC" -ne 0 ]]; then
		fail "$name: exit $RC (stderr: $ERR)"
		return
	fi
	if [[ "$got" != "$want" ]]; then
		fail "$name: selected [$got], expected [$want]"
		return
	fi
	if [[ -n "$OUT" ]]; then
		if [[ -n "$(printf '%s\n' "$OUT" | sort | uniq -d)" ]]; then bad="duplicate group names"; fi
		while IFS= read -r line; do
			ci_group_exists "$line" || bad="stdout line '$line' is not a group name"
		done <<<"$OUT"
	fi
	if [[ -n "$bad" ]]; then
		fail "$name: $bad"
		return
	fi
	if [[ "$2" == all && -z "$ERR" ]]; then
		fail "$name: selected everything without a stderr reason"
		return
	fi
	pass "$name: [$got]"
}

# --- committed diffs (--base BASE --head HEAD) --------------------------

while IFS='|' read -r name expect ops; do
	case "$name" in '' | '#'*) continue ;; esac
	reset_repo "$R"
	apply_ops "$R" "$ops"
	if [[ -n "$ops" ]]; then
		git -C "$R" add -A
		git -C "$R" commit -q -m case
	fi
	run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
	check "committed $name" "$expect"
done <"$FIX/cases.txt"

# diff.relative=true makes a diff run from site/ list only site/ changes, with
# the site/ prefix cut off: a change outside site/ would vanish (an empty diff,
# the always-on groups only) and a site/ change would read as an unclaimed path.
# Both diff modes must see repository-relative paths.
git -C "$R" config diff.relative true
for mode in committed working-tree; do
	for row in "top.txt|all" "site/a.txt|site"; do
		path="${row%%|*}"
		want="${row#*|}"
		reset_repo "$R"
		printf 'edit\n' >>"$R/$path"
		args=(--base "$BASE")
		if [[ "$mode" == committed ]]; then
			git -C "$R" commit -q -am relative
			args+=(--head HEAD)
		fi
		run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R/site" "$BASH" "$SELECT" "${args[@]}"
		check "diff.relative=true, run from site/, $mode change to $path" "$want"
	done
done
git -C "$R" config --unset diff.relative

# Paths git cannot show raw: a space, and a newline inside one path name.
reset_repo "$R"
mkdir -p "$R/site"
printf 'x\n' >"$R/site/my file.txt"
git -C "$R" add -A
git -C "$R" commit -q -m space
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "path with a space under site/" site

reset_repo "$R"
printf 'x\n' >"$R/my file.txt"
git -C "$R" add -A
git -C "$R" commit -q -m space2
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "unclaimed path with a space" all

# One site/ path whose name embeds a newline then a doc-looking segment: a
# newline-splitting reader would see the unclaimed "top-new.txt" and select all.
reset_repo "$R"
nl_name=$'site/ok\ntop-new.txt'
printf 'x\n' >"$R/$nl_name"
git -C "$R" add -A
git -C "$R" commit -q -m newline
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "one site/ path containing a newline (NUL-delimited read)" site

reset_repo "$R"
nl_name2=$'unclaimed/a\nb.md'
mkdir -p "$R/unclaimed"
printf 'x\n' >"$R/$nl_name2"
git -C "$R" add -A
git -C "$R" commit -q -m newline2
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "unclaimed path with a newline" all

# --- fail-safe paths ----------------------------------------------------

reset_repo "$R"
printf 'edit\n' >>"$R/site/a.txt"
git -C "$R" add -A
git -C "$R" commit -q -m site
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base no-such-ref --head HEAD
check "missing base ref selects everything" all
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head no-such-ref
check "missing head ref selects everything" all
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base 0000000000000000000000000000000000000000 --head HEAD
check "all-zero before (new branch) selects everything" all
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base 0000000000000000000000000000000000000000
check "all-zero base in local mode selects everything" all

mkdir -p "$SCRATCH/norepo"
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$SCRATCH/norepo" env GIT_DIR="$SCRATCH/norepo/nogit" "$BASH" "$SELECT" --base HEAD --head HEAD
check "git diff error (no repository) selects everything" all

# A base that resolves but is not a commit (a blob id) makes git diff fail.
blob="$(git -C "$R" rev-parse HEAD:README.md)"
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$blob" --head HEAD
check "a diff error from a non-commit base selects everything" all

# Both refs resolve and `git diff` itself fails after writing a partial,
# site-only record: the diff's own exit status must select everything.
GW="$SCRATCH/gitwrap"
mkdir -p "$GW"
cat >"$GW/git" <<GITEOF
#!/bin/sh
if [ "\$1" = diff ]; then
	printf 'M\\000site/a.txt\\000'
	exit 1
fi
exec "$(command -v git)" "\$@"
GITEOF
chmod +x "$GW/git"
reset_repo "$R"
printf 'edit\n' >>"$R/site/a.txt"
git -C "$R" add -A
git -C "$R" commit -q -m site-diff-fail
run_split "$BASH" -c 'cd "$1" && shift && PATH="$1:$PATH" && shift && "$@"' _ "$R" "$GW" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "a failing git diff between two resolved commits selects everything" all
if printf '%s\n' "$ERR" | grep -q "git diff .* failed"; then
	pass "the two-commit git diff failure is named on stderr"
else
	fail "two-commit git diff failure reason missing: [$ERR]"
fi
reset_repo "$R"
printf 'edit\n' >>"$R/site/a.txt"
run_split "$BASH" -c 'cd "$1" && shift && PATH="$1:$PATH" && shift && "$@"' _ "$R" "$GW" "$BASH" "$SELECT" --base "$BASE"
check "a failing git diff against the working tree selects everything" all
if printf '%s\n' "$ERR" | grep -q "git diff against the working tree failed"; then
	pass "the working-tree git diff failure is named on stderr"
else
	fail "working-tree git diff failure reason missing: [$ERR]"
fi

# A path name carrying a newline and a workflow command: the reason that names
# it must not put `::` at the start of a stderr line (the plan job replays
# stderr into the Actions log, where such a line is a command).
reset_repo "$R"
cmd_name=$'other/x\n::error::forged'
mkdir -p "$R/other"
printf 'x\n' >"$R/$cmd_name"
git -C "$R" add -A
git -C "$R" commit -q -m cmd-name
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "a path holding a workflow command selects everything" all
if printf '%s\n' "$ERR" | grep -q '^::'; then
	fail "a path name started a stderr line with '::': [$ERR]"
elif printf '%s\n' "$ERR" | grep -qF 'other/x?:?error:?forged'; then
	pass "the path is echoed on one line, its newline shown as '?' and each '::' as ':?'"
else
	fail "the path's reason is missing or not neutralised: [$ERR]"
fi

# The runner also finds a workflow command inside a line (`::name::`, the
# legacy `##[name]`), and `%0A`/`%0D`/`%25` are its escapes for command data:
# no `::`, `##[` or `%` from a path may reach stderr, whatever the form.
# Each row: a path with no rule (so it selects everything and is echoed).
INJECT_ROWS=$'other/a::set-output name=x::y
other/b::add-mask::secret
other/c ::error file=x::forged
other/d##[error]forged
other/e##[set-output name=x;]y
other/f%0A::warning::y
other/g%25%0D%3A
other/h:::::i'
inject_bad=""
while IFS= read -r inject; do
	reset_repo "$R"
	mkdir -p "$R/other"
	printf 'x\n' >"$R/$inject"
	git -C "$R" add -A
	git -C "$R" commit -q -m inject
	run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
	if [[ "$ERR" == *"::"* || "$ERR" == *"##["* || "$ERR" == *"%"* || "$ERR" != *"other/"* ]]; then
		inject_bad="$inject_bad [$inject => $ERR]"
	fi
done <<<"$INJECT_ROWS"
reset_repo "$R"
cr_name=$'other/j\r::error::forged'
mkdir -p "$R/other"
printf 'x\n' >"$R/$cr_name"
git -C "$R" add -A
git -C "$R" commit -q -m cr-name
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
if [[ "$ERR" == *"::"* || "$ERR" == *$'\r'* ]]; then
	inject_bad="$inject_bad [CR row => $ERR]"
fi
if [[ -z "$inject_bad" ]]; then
	pass "no path puts '::', '##[', '%' or a CR into the stderr reason"
else
	fail "workflow command text reached stderr:$inject_bad"
fi

# --- the skip rules follow what the heavy suites read ----------------------

# Every skill a heavy suite names as a path must select that suite's group, for
# both mirrors, so a suite that starts reading another skill fails here until
# heavy_groups_for places it. The suites of one group are its recipes' tests/ paths.
for heavy in parity-release gauntlet-c; do
	named=""
	missed=""
	for recipe in $(ci_group_recipes "$heavy"); do
		for suite in $(just --justfile "$ROOT/justfile" --show "$recipe" | grep -oE 'tests/[^ ]+\.sh'); do
			named="$named $(grep -oE 'skills/[a-z][a-z-]*' "$ROOT/$suite" | sort -u | sed 's#^skills/##' | tr '\n' ' ' || true)"
		done
	done
	for skill in $(tr ' ' '\n' <<<"$named" | sort -u); do
		for plugin in skein skein-codex; do
			reset_repo "$R"
			mkdir -p "$R/plugins/$plugin/skills/$skill"
			printf 'x\n' >"$R/plugins/$plugin/skills/$skill/f"
			run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE"
			grep -qx "$heavy" <<<"$OUT" || missed="$missed $plugin/$skill"
		done
	done
	if [[ -n "${named// /}" && -z "$missed" ]]; then
		pass "$heavy is selected by every skill its suites name:$(tr ' ' '\n' <<<"$named" | sort -u | tr '\n' ' ')"
	else
		fail "$heavy reads skills [$named] but a change to these would skip it:$missed"
	fi
done

# A suite that reads a docs-only file of this checkout must run in the docs or an
# always-on group, or a docs-only change could break it unseen. This finds paths
# built from a root variable on one line; a path built another way needs care.
# In shell suites $REPO is a scratch repository, not this checkout.
DOCS_RECIPES="$(for g in $(ci_group_owning docs-tests) $(always_groups); do ci_group_recipes "$g"; done)"
docs_suites="$(for recipe in $DOCS_RECIPES; do just --justfile "$ROOT/justfile" --show "$recipe"; done | grep -oE 'tests/[^ :]+')"
reader_re='(ROOT|REPO|ROOT_DIR|REPO_ROOT)[])}"/ ]*(README\.md|AGENTS\.md|CHANGELOG\.md|docs/)'
readers=""
unlisted=""
while IFS= read -r suite; do
	grep -E "$reader_re" "$ROOT/$suite" | grep -qvE 'docs/(state-schema|decisions/README)\.md|\$REPO/' || continue
	# A suite no recipe runs cannot be missed.
	grep -qF "$suite" "$ROOT/justfile" || [[ "$suite" == tests/pi/* ]] || continue
	readers="$readers $suite"
	case "$suite" in tests/site/*) suite=tests/site ;; esac
	grep -qxF "$suite" <<<"$docs_suites" || unlisted="$unlisted $suite"
done < <(cd "$ROOT" && find tests -type f \( -name 'test*.sh' -o -name 'test*.py' \) ! -path '*/fixtures/*' | sort)
if [[ -n "$readers" && -z "$unlisted" ]]; then
	pass "every suite that reads a docs-only file runs on a docs-only change"
else
	fail "these suites read a docs-only file but a docs-only change skips them (add them to docs-tests):${unlisted:- none found at all}"
fi

# --- recorded reasons ---------------------------------------------------

reset_repo "$R"
printf 'edit\n' >>"$R/top.txt"
git -C "$R" add -A
git -C "$R" commit -q -m unclaimed
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE" --head HEAD
check "unclaimed change" all
if [[ -n "$ERR" ]] && ! printf '%s\n' "$OUT" | grep -qE '[^a-z0-9-]'; then
	pass "stdout is group names only; the reason is on stderr"
else
	fail "stdout must hold group names only and stderr the reason (stdout: [$OUT] stderr: [$ERR])"
fi

# --- no just / uv on PATH (the plan job has neither) --------------------

reset_repo "$R"
printf 'edit\n' >>"$R/site/a.txt"
git -C "$R" add -A
git -C "$R" commit -q -m sitepath
# A scratch PATH of symlinks to the tools the script needs, so the case runs
# wherever just or uv sit (a host with either in /usr/bin included).
MINI="$SCRATCH/mini"
mkdir -p "$MINI"
for t in git sed awk grep tr sort uniq head tail wc cut dirname basename cat date mktemp rm mkdir env sh expr test printf ls find xargs diff; do
	p="$(command -v "$t" 2>/dev/null || true)"
	if [[ -n "$p" && "$p" = /* ]]; then ln -sf "$p" "$MINI/$t"; fi
done
ln -sf "$BASH" "$MINI/bash"
if PATH="$MINI" command -v just >/dev/null 2>&1 || PATH="$MINI" command -v uv >/dev/null 2>&1; then
	fail "the scratch PATH still resolves just or uv"
else
	run_split "$BASH" -c 'cd "$1" && shift && PATH="$1" && shift && "$@"' _ "$R" "$MINI" "$BASH" "$SELECT" --base "$BASE" --head HEAD
	check "just and uv off PATH: narrowed result, not the fail-safe one" site
fi

# --- local mode (--base only): merge-base to working tree + untracked ---

while IFS='|' read -r name expect ops; do
	case "$name" in '' | '#'*) continue ;; esac
	reset_repo "$R"
	apply_ops "$R" "$ops"
	run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE"
	check "local $name" "$expect"
done <"$FIX/local-cases.txt"

# Local mode diffs against the merge-base: a doc landed on the base branch
# after the work branched is not part of this developer's change.
M="$SCRATCH/mb"
mk_repo "$M"
MB_BASE="$(git -C "$M" rev-parse HEAD)"
git -C "$M" checkout -q -b work
printf 'edit\n' >>"$M/site/a.txt"
git -C "$M" commit -q -am work-site
git -C "$M" checkout -q main
printf 'edit\n' >>"$M/README.md"
git -C "$M" commit -q -am main-doc
git -C "$M" checkout -q work
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$M" "$BASH" "$SELECT" --base main
check "local mode uses the merge-base, not the base tip" site
run_split "$BASH" -c 'cd "$1" && shift && "$@"' _ "$M" "$BASH" "$SELECT" --base main --head HEAD
if [[ "$RC" -eq 0 ]]; then
	pass "--base with --head runs a direct two-commit diff (exit 0)"
else
	fail "--base with --head exited $RC"
fi
got="$(printf '%s\n' "$OUT" | norm)"
if [[ "$got" == "$DOCS" ]]; then
	pass "two-commit mode diffs main..work directly, so main's doc change counts"
else
	fail "two-commit mode: selected [$got], expected [$DOCS]"
fi
: "$MB_BASE"

# Local mode run from a subdirectory: an untracked file outside the current
# directory still counts, so a site-only tracked edit plus an untracked doc
# above it (one with no rule) selects every group.
reset_repo "$R"
printf 'edit\n' >>"$R/site/a.txt"
printf 'new\n' >"$R/untracked-doc.md"
run_split "$BASH" -c 'cd "$1/site" && shift && "$@"' _ "$R" "$BASH" "$SELECT" --base "$BASE"
check "local mode from a subdirectory sees an untracked file outside it" all

# --- just ci-select passes its arguments through -------------------------

# The real ci-select recipe text with a stub script that records its argv.
P="$SCRATCH/passthru"
mkdir -p "$P/scripts"
cat >"$P/scripts/ci-select.sh" <<'PASSEOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$SELECT_ARGS"
printf 'core\n'
PASSEOF
chmod +x "$P/scripts/ci-select.sh"
just --justfile "$ROOT/justfile" --show ci-select >"$P/justfile"
: >"$SCRATCH/select-args"
run_split "$BASH" -c 'cd "$1" && SELECT_ARGS="$2" just ci-select --base origin/main --head "HEAD~1"' _ "$P" "$SCRATCH/select-args"
if [[ "$RC" -eq 0 && "$OUT" == core && "$(tr '\n' '|' <"$SCRATCH/select-args")" == "--base|origin/main|--head|HEAD~1|" ]]; then
	pass "just ci-select passes its arguments to ci-select.sh unchanged"
else
	fail "just ci-select arguments: rc $RC, out [$OUT], argv [$(tr '\n' '|' <"$SCRATCH/select-args")], stderr [$ERR]"
fi

# --- just ci-normal ------------------------------------------------------

# A scratch repo holding the real ci-normal recipe text, the real group map
# and a stub ci-select.sh; `ci-group` is a stub recipe that records its name.
mk_normal() {
	local dir="$1"
	mk_repo "$dir"
	mkdir -p "$dir/scripts/lib"
	cp "$ROOT/scripts/lib/ci-groups.sh" "$ROOT/scripts/lib/ci-tools.sh" "$dir/scripts/lib/"
	cp "$ROOT/scripts/ci-parallel.sh" "$dir/scripts/"
	cp "$ROOT/ci-tools.env" "$dir/" 2>/dev/null || true
	cat >"$dir/scripts/ci-select.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SELECT_ARGS"
printf '%b' "${STUB_OUT:-}"
printf '%b' "${STUB_ERR:-}" >&2
exit "${STUB_RC:-0}"
EOF
	chmod +x "$dir/scripts/ci-select.sh"
	{
		just --justfile "$ROOT/justfile" --show ci-normal
		printf '\nci-group $NAME:\n    #!/usr/bin/env bash\n    printf "%%s\\n" "$NAME" >> "$CALLS"\n    if [ -n "${STUB_HANG:-}" ]; then echo "$$" >> "$STUB_HANG"; exec sleep 300; fi\n    [ "$NAME" != "${STUB_FAIL:-}" ]\n'
	} >"$dir/justfile"
}

# normal_run DIR: runs ci-normal in DIR; CALLS / SELECT_ARGS files are reset.
normal_run() {
	local dir="$1"
	: >"$SCRATCH/calls"
	: >"$SCRATCH/select-args"
	run_split "$BASH" -c 'cd "$1" && CALLS="$2" SELECT_ARGS="$3" just ci-normal' _ "$dir" "$SCRATCH/calls" "$SCRATCH/select-args"
}

# The groups run side by side, so their order is not part of the contract.
calls() { norm <"$SCRATCH/calls"; }

if ! just --justfile "$ROOT/justfile" --show ci-normal >/dev/null 2>&1; then
	fail "justfile has no ci-normal recipe"
else
	N="$SCRATCH/normal"
	mk_normal "$N"
	git -C "$N" update-ref refs/remotes/origin/main HEAD
	export STUB_OUT="" STUB_ERR="" STUB_RC=0 STUB_FAIL=""

	STUB_OUT='core\nparity\ngauntlet-b\n' normal_run "$N"
	if [[ "$RC" -eq 0 && "$(calls)" == "core gauntlet-b parity" ]]; then
		pass "ci-normal runs exactly the groups ci-select.sh printed, through ci-group"
	else
		fail "ci-normal: rc $RC, ran [$(calls)] (stderr: $ERR)"
	fi
	if grep -q -- 'origin/main' "$SCRATCH/select-args" && printf '%s\n' "$ERR" | grep -q 'origin/main'; then
		pass "ci-normal bases on origin/main and prints the resolved base to stderr"
	else
		fail "ci-normal origin/main base: select args [$(cat "$SCRATCH/select-args")] stderr [$ERR]"
	fi

	STUB_OUT="$(ci_legs | tr '\n' ' ' | sed 's/ /\\n/g')" normal_run "$N"
	want_calls="$(for g in $(ci_legs); do if ! ci_group_extra "$g"; then printf '%s\n' "$g"; fi; done | norm)"
	if [[ "$RC" -eq 0 && "$(calls)" == "$want_calls" ]]; then
		pass "ci-normal drops every extra group locally"
	else
		fail "ci-normal extra groups: rc $RC, ran [$(calls)], expected [$want_calls]"
	fi

	STUB_OUT='core\nparity\n' STUB_ERR='py313 selected because everything changed\nparity\ncore: reason\n' normal_run "$N"
	if [[ "$RC" -eq 0 && "$(calls)" == "core parity" ]]; then
		pass "ci-normal never reads stderr reasons as group names"
	else
		fail "ci-normal stderr isolation: rc $RC, ran [$(calls)]"
	fi

	STUB_OUT='core\nparity\ngauntlet-a\n' STUB_FAIL=parity normal_run "$N"
	if [[ "$RC" -ne 0 ]]; then
		pass "ci-normal propagates a failing group"
	else
		fail "ci-normal swallowed a failing group (ran [$(calls)])"
	fi

	: >"$SCRATCH/hang"
	STUB_OUT='core\nparity\n' STUB_HANG="$SCRATCH/hang" CALLS="$SCRATCH/calls" SELECT_ARGS="$SCRATCH/select-args" \
		"$BASH" -c 'cd "$1" && exec just ci-normal' _ "$N" >"$SCRATCH/out" 2>&1 &
	normal_pid=$!
	tries=0
	while [[ "$(grep -c . "$SCRATCH/hang" || true)" -lt 2 && "$tries" -lt 300 ]]; do
		tries=$((tries + 1))
		sleep 0.1
	done
	kill -TERM "$normal_pid"
	wait "$normal_pid" 2>/dev/null || true
	alive=""
	while IFS= read -r child; do
		tries=0
		while kill -0 "$child" 2>/dev/null && [[ "$tries" -lt 50 ]]; do
			tries=$((tries + 1))
			sleep 0.1
		done
		if kill "$child" 2>/dev/null; then alive="$alive $child"; fi
	done <"$SCRATCH/hang"
	if [[ -z "$alive" && "$(grep -c . "$SCRATCH/hang")" -eq 2 ]]; then
		pass "a TERM to just ci-normal stops the groups it started"
	else
		fail "TERM to just ci-normal: still running [$alive] out=$(cat "$SCRATCH/out")"
	fi

	STUB_OUT='core\n' STUB_RC=3 normal_run "$N"
	if [[ "$RC" -ne 0 && -z "$(calls)" ]]; then
		pass "a non-zero ci-select.sh exit fails the recipe before any group runs"
	else
		fail "ci-select.sh failure: rc $RC, ran [$(calls)]"
	fi

	STUB_OUT='py313\n' normal_run "$N"
	if [[ "$RC" -ne 0 && -z "$(calls)" ]]; then
		pass "a selection of CI-only groups alone fails instead of running every group"
	else
		fail "CI-only selection: rc $RC, ran [$(calls)]"
	fi

	STUB_OUT='' normal_run "$N"
	if [[ "$RC" -ne 0 && -z "$(calls)" ]]; then
		pass "an empty ci-select.sh stdout fails the recipe"
	else
		fail "empty selection: rc $RC, ran [$(calls)]"
	fi

	git -C "$N" update-ref -d refs/remotes/origin/main
	STUB_OUT='core\n' normal_run "$N"
	if [[ "$RC" -eq 0 ]] && grep -q -- 'main' "$SCRATCH/select-args" && ! grep -q -- 'origin/main' "$SCRATCH/select-args" &&
		printf '%s\n' "$ERR" | grep -q 'main'; then
		pass "ci-normal falls back to main when origin/main is absent"
	else
		fail "ci-normal main fallback: rc $RC, args [$(cat "$SCRATCH/select-args")] stderr [$ERR]"
	fi

	# No base at all: every non-extra group runs (through the real selector).
	U="$SCRATCH/unres"
	mk_normal "$U"
	git -C "$U" branch -q -m main trunk
	cp "$SELECT" "$U/scripts/ci-select.sh"
	normal_run "$U"
	if [[ "$RC" -eq 0 && "$(calls)" == "$want_calls" ]]; then
		pass "an unresolvable base runs every group except the extra ones"
	else
		fail "unresolvable base: rc $RC, ran [$(calls)], expected [$want_calls] (stderr: $ERR)"
	fi
	unset STUB_OUT STUB_ERR STUB_RC STUB_FAIL
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
