#!/usr/bin/env bash
# test-ci-groups.sh — the CI group map, the coverage check, `just ci-group`,
# the registration helper and the portability floors (bash 3.2, jq 1.7.1).
#
# Run it as `/bin/bash tests/ci/test-ci-groups.sh` (bash 3.2 on macOS); every
# script under test is called as "$BASH" <script>, never directly or through a
# `bash` found on PATH, so the interpreter that runs this suite runs them too.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # single-quoted text that must stay literal (jq programs, planted constructs)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FIX="$ROOT/tests/ci/fixtures"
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

for tool in just jq; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

# shellcheck source=scripts/lib/ci-groups.sh
. "$ROOT/scripts/lib/ci-groups.sh"
# shellcheck source=scripts/lib/ci-reachable.sh
. "$ROOT/scripts/lib/ci-reachable.sh"

# run_capture VAR_OUT VAR_RC cmd... : run without tripping set -e.
run_capture() {
	local _ov="$1" _rv="$2" _o _r
	shift 2
	set +e
	_o="$("$@" 2>&1)"
	_r=$?
	set -e
	printf -v "$_ov" '%s' "$_o"
	printf -v "$_rv" '%s' "$_r"
}

# --- scratch trees -------------------------------------------------------

# mk_tree DIR: a repo-shaped scratch root holding the real scripts under test.
mk_tree() {
	mkdir -p "$1/scripts/lib"
	cp "$ROOT/scripts/check-ci-coverage.sh" "$1/scripts/"
	cp "$ROOT/scripts/lib/ci-reachable.sh" "$ROOT/scripts/lib/ci-tools.sh" "$1/scripts/lib/"
	cp "$ROOT/ci-tools.env" "$1/"
}

# write_groups FILE < spec lines "name|extra(0 or 1)|recipe recipe ..."
# Writes a ci-groups.sh with the same function names as the real map.
write_groups() {
	local file="$1" name extra recipes legs="" recipe_cases="" extra_pat=""
	while IFS='|' read -r name extra recipes; do
		[[ -n "$name" ]] || continue
		legs="$legs $name"
		recipe_cases="$recipe_cases	$name) printf '%s\\n' $recipes ;;
"
		if [[ "$extra" == 1 ]]; then extra_pat="${extra_pat:+$extra_pat|}$name"; fi
	done
	{
		printf '%s\n' "ci_legs() { printf '%s\\n'$legs; }"
		cat <<'EOF'
ci_group_exists() {
	local leg
	[ -n "${1:-}" ] || return 1
	for leg in $(ci_legs); do
		[ "$leg" = "$1" ] && return 0
	done
	return 1
}
EOF
		echo "ci_group_recipes() {"
		echo '	case "${1:-}" in'
		printf '%s' "$recipe_cases"
		echo '	*) return 1 ;;'
		echo '	esac'
		echo '}'
		echo "ci_group_extra() {"
		echo '	case "${1:-}" in'
		if [[ -n "$extra_pat" ]]; then
			echo "	$extra_pat) return 0 ;;"
		fi
		echo '	*) return 1 ;;'
		echo '	esac'
		echo '}'
		cat <<'EOF'
ci_group_always_on() { return 1; }
ci_group_owning() {
	local leg recipe
	for leg in $(ci_legs); do
		for recipe in $(ci_group_recipes "$leg"); do
			if [ "$recipe" = "${1:-}" ]; then
				printf '%s\n' "$leg"
				return 0
			fi
		done
	done
	return 1
}
ci_sharded_aggregates() { :; }
EOF
	} >"$file"
}

# cov_case LABEL EXPECT(pass|fail) NEEDLE GROUPS_SPEC JUSTFILE_TEXT
cov_case() {
	local label="$1" expect="$2" needle="$3" spec="$4" jf="$5" d out rc
	d="$(mktemp -d "$SCRATCH/cov.XXXXXX")"
	mk_tree "$d"
	printf '%s\n' "$spec" | write_groups "$d/scripts/lib/ci-groups.sh"
	printf '%s\n' "$jf" >"$d/justfile"
	run_capture out rc "$BASH" "$d/scripts/check-ci-coverage.sh"
	if [[ "$expect" == pass ]]; then
		if [[ "$rc" -eq 0 ]]; then pass "coverage: $label"; else fail "coverage: $label (rc=$rc: $out)"; fi
	elif [[ "$rc" -ne 0 && "$out" == *"$needle"* ]]; then
		pass "coverage: $label"
	else
		fail "coverage: $label (expected non-zero naming '$needle'; rc=$rc: $out)"
	fi
}

# --- 1. the real repo ----------------------------------------------------

out=""
rc=0
run_capture out rc "$BASH" "$ROOT/scripts/check-ci-coverage.sh"
if [[ "$rc" -eq 0 ]]; then
	pass "the real group map covers exactly the leaves reachable from ci"
else
	fail "the real group map and ci: disagree: $out"
fi

if diff <(ci_legs) "$FIX/groups/names.txt" >/dev/null; then
	pass "group names match tests/ci/fixtures/groups/names.txt (a removed group fails)"
else
	fail "group names changed: update tests/ci/fixtures/groups/names.txt deliberately"
fi

if diff <(ci_direct_deps ci) "$FIX/groups/ci-deps.txt" >/dev/null; then
	pass "ci: direct dependencies match tests/ci/fixtures/groups/ci-deps.txt"
else
	fail "ci: dependencies changed: update tests/ci/fixtures/groups/ci-deps.txt deliberately"
fi

owner="$(ci_group_owning ci-tests || true)"
if [[ -n "$owner" && "$owner" != core ]]; then
	pass "ci-tests is in group $owner, never in core"
else
	fail "ci-tests must belong to a group other than core (got '$owner')"
fi
if ci_group_recipes core | grep -qx 'ci-tests'; then
	fail "core must not list ci-tests (the pre-push check must not recurse into the suite)"
else
	pass "core does not list ci-tests"
fi

if ci_group_always_on core && ! ci_group_always_on parity; then
	pass "core is the always-on group"
else
	fail "only core is always on"
fi

# The leg list and owner lookup are pure bash: no just, no jq, nothing on PATH.
empty_path="$(mktemp -d "$SCRATCH/nopath.XXXXXX")"
legs_out="$(env -i PATH="$empty_path" "$BASH" -c ". '$ROOT/scripts/lib/ci-groups.sh'; ci_legs; ci_group_owning pytest-tests" 2>&1 || true)"
if [[ "$(env -i PATH="$empty_path" "$BASH" -c 'command -v just || true')" == "" && "$legs_out" == *py313* && "$legs_out" == *pytest ]]; then
	pass "ci_legs and ci_group_owning run with no just on PATH"
else
	fail "ci_legs / ci_group_owning need a tool from PATH: $legs_out"
fi

# py313 is an extra group: outside ci:, three pinned commands, interpreter assertion.
if ci_group_extra py313 && ! ci_group_extra core; then
	pass "py313 is the extra group"
else
	fail "py313 must be the only extra group"
fi
if ci_reachable_from_ci | grep -qx 'pytest-py313-tests'; then
	fail "pytest-py313-tests must not be reachable from ci:"
else
	pass "pytest-py313-tests is outside the coverage rule (not reachable from ci:)"
fi
py313_cmds="$(ci_model | jq -r '.["pytest-py313-tests"].code[]' | grep -E '^(uv run --with pytest|just pytest-tests)' || true)"
# The pytest lines are derived from gauntlet-tests-a, not a third copy: a new
# gauntlet pytest file there that the 3.13 leg lacks fails this check.
gauntlet_a_pytest="$(ci_model | jq -r '.["gauntlet-tests-a"].code[]' | grep -E '^uv run --with pytest' || true)"
expected_py313="$gauntlet_a_pytest
just pytest-tests"
# shellcheck disable=SC2016  # the recipe text keeps `$SKEIN_CI_PY_EXTRA` literal
if [[ "$py313_cmds" == "$expected_py313" ]] && ci_model | jq -e '.["pytest-py313-tests"].code[] | select(test("SKEIN_CI_PY_EXTRA"))' >/dev/null; then
	pass "py313 holds gauntlet-tests-a's pytest lines, just pytest-tests and the interpreter assertion"
else
	fail "pytest-py313-tests commands differ from gauntlet-tests-a's pytest lines plus just pytest-tests: $py313_cmds"
fi
if [[ "$(printf '%s\n' "$gauntlet_a_pytest" | grep -c .)" -ge 2 ]]; then
	pass "gauntlet-tests-a holds the pytest lines the py313 check derives from"
else
	fail "gauntlet-tests-a has fewer than two pytest lines: $gauntlet_a_pytest"
fi

# --- 2. coverage check on scratch justfiles ------------------------------

BASE_JF='ci: a agg
a:
    echo a
agg: s1 s2
s1:
    echo s1
s2:
    echo s2
zz:
    echo zz'

cov_case "baseline passes" pass "" 'g1|0|a s1
g2|0|s2' "$BASE_JF"
cov_case "a leaf in no group fails naming it" fail "s2" 'g1|0|a s1' "$BASE_JF"
cov_case "a group recipe not reachable from ci fails" fail "zz" 'g1|0|a s1 zz
g2|0|s2' "$BASE_JF"
cov_case "a recipe in two groups is a duplicate" fail "s1 is covered more than once" 'g1|0|a s1
g2|0|s2 s1' "$BASE_JF"
cov_case "an aggregate plus its leaf fails" fail "s1 is covered more than once" 'g1|0|a agg s1
g2|0|s2' "$BASE_JF"
cov_case "an aggregate listed instead of its leaves passes" pass "" 'g1|0|a agg' "$BASE_JF"
cov_case "an unknown recipe fails" fail "nope" 'g1|0|a s1 nope
g2|0|s2' "$BASE_JF"
cov_case "an empty group fails" fail "lists no recipe" 'g1|0|a s1 s2
g3|0|' "$BASE_JF"
cov_case "a group listing ci fails" fail "lists ci itself" 'g1|0|ci' "$BASE_JF"

AGG_BODY_JF='ci: a agg
a:
    echo a
agg: s1 s2
    echo body that no leg would run
s1:
    echo s1
s2:
    echo s2'
cov_case "an aggregate with a body that no group lists fails" fail "agg has dependencies and a non-empty body" 'g1|0|a s1 s2' "$AGG_BODY_JF"
cov_case "an aggregate with a body passes when a group lists it" pass "" 'g1|0|a agg' "$AGG_BODY_JF"
cov_case "ci with a body fails" fail "ci has dependencies and a non-empty body" 'g1|0|a' 'ci: a
    echo body
a:
    echo a'

DROPPED_JF='ci: a agg
a:
    echo a
agg: s1
s1:
    echo s1
s2:
    echo s2'
cov_case "a dropped shard (listed but no longer under the aggregate) fails" fail "s2" 'g1|0|a s1 s2' "$DROPPED_JF"

CALL_JF='ci: a caller
a:
    echo a
caller:
    just callee
callee:
    echo callee'
cov_case "a just NAME body call is covered by the caller's group" pass "" 'g1|0|a caller' "$CALL_JF"
cov_case "a callee listed beside its caller is a duplicate" fail "callee is covered more than once" 'g1|0|a caller callee' "$CALL_JF"
cov_case "a callee listed alone leaves the caller with a body no group lists" fail "caller has dependencies and a non-empty body" 'g1|0|a callee' "$CALL_JF"

# A recipe name inside an echoed argument is text, not a call: the leaf ci
# reaches directly stays uncovered.
ECHO_JF='ci: a grouped leaf
a:
    echo a
grouped:
    echo "now run: just leaf"
    echo just leaf
    printf '"'"'%s\n'"'"' "then just leaf"
leaf:
    echo leaf'
cov_case "a just NAME inside an echo argument is not a call (the leaf stays uncovered)" fail "leaf" 'g1|0|a grouped' "$ECHO_JF"

# The call matcher over every body-line form: CALL rows must be edges from
# `caller` to the named recipe, TEXT rows must not. `caller` is a shebang
# recipe so one row can carry extra indentation. t35-t37 pin the documented
# crediting of every `if`/`case`/function body; x37, x38, x40 and x41 pin that a
# word holding an interpolation, a space or a backslash is never a call, even
# where bash would make it one (the model may miss a call, never invent one).
CALLS_FORMS='CALL|t01|just t01
CALL|t02|@just t02
CALL|t03|-just t03
CALL|t04|    just t04 "$x"
CALL|t05|true && just t05
CALL|t06|true; just t06
TEXT|t07|true || just t07
CALL|t08|true | just t08
CALL|t09|if ! just t09; then :; fi
CALL|t10|out="$(just t10)"
CALL|t11|out=`just t11`
CALL|t12|X=1 Y=2 just t12
CALL|t13|env X=1 just t13
CALL|t14|for r in a; do just t14; done
CALL|t15|exec just t15
TEXT|x01|echo just x01
TEXT|x02|echo "run just x02"
TEXT|x03|echo '"'"'x; just x03'"'"'
TEXT|x04|echo "then just x04"
TEXT|x05|printf "%s\n" "a | just x05"
TEXT|x06|echo adjust x06
TEXT|x07|echo $(date) just x07
TEXT|x08|# just x08
TEXT|x09|echo ok # ignored; just x09
TEXT|x10|true # just x10
TEXT|x11|echo "a \$(just x11)"
TEXT|x12|: just x12
TEXT|x13|echo '"'"'it'"'"''"'"'s; just x13'"'"'
TEXT|x14|echo "a"'"'"'; just x14'"'"'
CALL|t16|echo "a $(just t16) b"
CALL|t17|diff <(just t17) /dev/null
CALL|t18|{ just t18; }
CALL|t19|(just t19)
CALL|t20|cmd 2>&1 | just t20
CALL|t21|echo ok; just t21 # trailing comment
TEXT|x15|false && just x15
TEXT|x16|a ||
TEXT|y16|  just x16
TEXT|x17|a || { just a17; just x17; }
TEXT|x18|a || (just a18; just x18)
TEXT|x19|a || b || just x19
CALL|t22|a || b && just t22
CALL|t23|a || b; just t23
CALL|t24|a || { b; }; just t24
CALL|t25|a || (b); just t25
CALL|t26|{ a || b; just t26; }
CALL|t27|x="$(a | { b || true; } | c)"; just t27
TEXT|x20|true || echo "$(just x20)"
TEXT|x21|true || echo `just x21`
TEXT|x22|true || diff <(just x22) /dev/null
TEXT|x23|true || echo "$(echo "$(just x23)")"
TEXT|x24|a || b | just x24
TEXT|x25|a || b |'"&"' just x25
TEXT|x26|false && b | just x26
TEXT|x27|a || b | c | just x27
CALL|t28|a || b | c; just t28
CALL|t29|true || x; echo "$(just t29)"
CALL|t30|a || b & just t30
CALL|t31|echo "$(a || b)" "$(just t31)"
CALL|t32|a && just t32
CALL|t33|a |'"&"' just t33
CALL|t34|! false && just t34
TEXT|x28|! true && just x28
TEXT|x29|! : && just x29
TEXT|x30|a || (b) | just x30
TEXT|x31|(false) && just x31
TEXT|x32|{ false; } && just x32
TEXT|x33|true && false && just x33
TEXT|x34|false || just x34
CALL|t35|if false; then just t35; fi
CALL|t36|case x in y) just t36 ;; esac
CALL|t37|f() { just t37; }
CALL|t38|echo "$(echo "$(just t38)")"
CALL|t39|echo `just t39`
CALL|t40|diff <(cat <(just t40)) /dev/null
TEXT|x35|true || diff <(cat <(just x35)) /dev/null
TEXT|x36|false && echo "$(echo `just x36`)"
TEXT|x37|just {{"x37"}}
TEXT|x38|just x38{{""}}
CALL|t41|just t41 # a comment
TEXT|x39|echo # ; just x39
CALL|t42|just \
TEXT|y42|  t42
CALL|t43|export V="$(just t43)"
TEXT|x40|just "x40 "
TEXT|x41|just x\41
TEXT|y43|cat <<EOF
TEXT|x43|just x43 "$(just y44)"
TEXT|y44|EOF
CALL|t44|cat <<'"'"'Q'"'"'; just t44
TEXT|x44|just x44
TEXT|y45|Q
CALL|t45|(just t45) | cat
CALL|t46|time just t46
CALL|t47|while just t47; do :; done
CALL|t48|VAR=x just t48
CALL|t49|env FOO=1 just t49'
forms_jf="$SCRATCH/forms.justfile"
{
	echo 'ci: caller'
	echo 'caller:'
	echo '    #!/usr/bin/env bash'
	while IFS='|' read -r _ _ line; do printf '    %s\n' "$line"; done <<<"$CALLS_FORMS"
	while IFS='|' read -r _ name _; do printf '%s:\n    echo %s\n' "$name" "$name"; done <<<"$CALLS_FORMS"
} >"$forms_jf"
forms_calls="$(CI_JUSTFILE="$forms_jf" ci_model | jq -r '.caller.calls[]' 2>&1 || true)"
forms_bad=""
while IFS='|' read -r kind name line; do
	if grep -qx -- "$name" <<<"$forms_calls"; then got=CALL; else got=TEXT; fi
	[[ "$got" == "$kind" ]] || forms_bad="$forms_bad [$kind wanted, $got got: $line]"
done <<<"$CALLS_FORMS"
if [[ -z "$forms_bad" ]]; then
	pass "the just NAME matcher takes every command-position form and no echoed, quoted or commented text"
else
	fail "just NAME matcher:$forms_bad"
fi

cov_case "a required parameter reachable from ci fails" fail "p: required parameter" 'g1|0|caller' 'ci: caller
caller:
    just p
p x:
    echo {{x}}'
cov_case "an argument-carrying dependency fails" fail "dependency with arguments" 'g1|0|q' 'ci: (q "1")
q x="d":
    echo {{x}}'
cov_case "a confirm recipe reachable from ci fails" fail "c: confirm attribute" 'g1|0|c' 'ci: c
[confirm]
c:
    echo c'

cov_case "an extra group listing an unreachable recipe passes" pass "" 'g1|0|a s1
g2|0|s2
gx|1|zz' "$BASE_JF"
cov_case "an extra group listing a recipe ci reaches fails" fail "extra group gx lists s1" 'g1|0|a s1
g2|0|s2
gx|1|s1' "$BASE_JF"

# --- 3. the registration helper ------------------------------------------

REG_JF='ci: a call
a: b
b:
    bash tests/x/one.sh
    # bash tests/x/commented.sh
    bash tests/x/prefix-two.sh "tests/x/quoted.sh"
c:
    bash tests/x/unreachable.sh
call:
    just via
via:
    bash tests/x/via.sh'
reg_jf="$SCRATCH/reg.justfile"
printf '%s\n' "$REG_JF" >"$reg_jf"
reg_case() {
	local label="$1" want="$2" path="$3" rc=0
	CI_JUSTFILE="$reg_jf" ci_recipe_registered "$path" 2>/dev/null || rc=$?
	if [[ "$rc" -eq "$want" ]]; then pass "registered: $label"; else fail "registered: $label (rc=$rc, want $want)"; fi
}
reg_case "a path in a recipe reached through a dependency chain" 0 tests/x/one.sh
reg_case "a path in a recipe reached through a just NAME body call" 0 tests/x/via.sh
reg_case "a quoted path is a whole token" 0 tests/x/quoted.sh
reg_case "an unreachable recipe's path fails" 1 tests/x/unreachable.sh
reg_case "a comment-only mention fails" 1 tests/x/commented.sh
reg_case "a substring of a longer path fails" 1 tests/x/two.sh
reg_case "a path with a longer prefix fails" 1 x/one.sh
reg_case "an empty path is a usage error" 2 ""
reg_case "a path with a space is a usage error" 2 "tests/x/a b.sh"

# Registration over every body-line form: REG rows run the path (as the
# command word or an argument of a command that runs something), TEXT rows only
# print, test, quote, comment on or redirect to it.
REG_FORMS='REG|tests/r/a01.sh|bash tests/r/a01.sh
REG|tests/r/a02.sh|/bin/bash tests/r/a02.sh
REG|tests/r/a03.sh|uv run python -m pytest tests/r/a03.sh -q
REG|tests/r/a04.sh|bash "tests/r/a04.sh"
REG|tests/r/a05.sh|tests/r/a05.sh
REG|tests/r/a06.sh|X=1 bash tests/r/a06.sh
REG|tests/r/a07.sh|true && bash tests/r/a07.sh
REG|tests/r/a08.sh|if ! bash tests/r/a08.sh; then exit 1; fi
REG|tests/r/a09.sh|echo start; bash tests/r/a09.sh
REG|tests/r/a10.sh|out="$(bash tests/r/a10.sh)"
REG|tests/r/a11.sh|a || b; bash tests/r/a11.sh
TEXT|tests/r/b01.sh|echo tests/r/b01.sh
TEXT|tests/r/b02.sh|printf "%s\n" tests/r/b02.sh
TEXT|tests/r/b03.sh|echo ok # bash tests/r/b03.sh
TEXT|tests/r/b04.sh|echo "bash tests/r/b04.sh"
TEXT|tests/r/b05.sh|: tests/r/b05.sh
TEXT|tests/r/b06.sh|bash tests/r/a01.sh > tests/r/b06.sh
TEXT|tests/r/b07.sh|test -f tests/r/b07.sh
TEXT|tests/r/b08.sh|[ -f tests/r/b08.sh ]
TEXT|tests/r/b09.sh|bash "tests/r/b09.sh x"
TEXT|tests/r/b10.sh|echo "$(date) tests/r/b10.sh"
TEXT|tests/r/b11.sh|true || bash tests/r/b11.sh
TEXT|tests/r/b12.sh|false && bash tests/r/b12.sh
TEXT|tests/r/b13.sh|true || echo "$(bash tests/r/b13.sh)"
TEXT|tests/r/b14.sh|a || b | bash tests/r/b14.sh
REG|tests/r/a12.sh|true || x; echo "$(bash tests/r/a12.sh)"
REG|tests/r/a13.sh|! false && bash tests/r/a13.sh
TEXT|tests/r/b15.sh|! true && bash tests/r/b15.sh
TEXT|tests/r/b16.sh|a || (bash tests/r/b16.sh; x)
TEXT|tests/r/b17.sh|a || { x; bash tests/r/b17.sh; }
REG|tests/r/a14.sh|a |'"&"' bash tests/r/a14.sh
REG|tests/r/a15.sh|env FOO=1 bash tests/r/a15.sh
REG|tests/r/a16.sh|exec bash tests/r/a16.sh
REG|tests/r/a17.sh|bash tests/r/a17.sh # trailing comment
REG|tests/r/a18.sh|bash \
TEXT|tests/r/b18.sh|  tests/r/a18.sh
REG|tests/r/a19.sh|echo "$(echo "$(bash tests/r/a19.sh)")"
TEXT|tests/r/b19.sh|true || echo "$(echo "$(bash tests/r/b19.sh)")"
REG|tests/r/a20.sh|x=`bash tests/r/a20.sh`
TEXT|tests/r/b20.sh|true || x=`bash tests/r/b20.sh`
REG|tests/r/a21.sh|diff <(bash tests/r/a21.sh) /dev/null
TEXT|tests/r/b21.sh|false && diff <(bash tests/r/b21.sh) /dev/null
TEXT|tests/r/b22.sh|bash tests/r/b22.sh{{""}}
TEXT|tests/r/b23.sh|bash tests/r\/b23.sh
TEXT|tests/r/b24.sh|cat <<EOF
TEXT|tests/r/b25.sh|bash tests/r/b24.sh
TEXT|tests/r/b26.sh|EOF
REG|tests/r/a22.sh|if false; then bash tests/r/a22.sh; fi
REG|tests/r/a23.sh|VAR=x bash tests/r/a23.sh'
regf_jf="$SCRATCH/reg-forms.justfile"
{
	echo 'ci: regs'
	echo 'regs:'
	echo '    #!/usr/bin/env bash'
	while IFS='|' read -r _ _ line; do printf '    %s\n' "$line"; done <<<"$REG_FORMS"
} >"$regf_jf"
regf_bad=""
while IFS='|' read -r kind path line; do
	rc=0
	CI_JUSTFILE="$regf_jf" ci_recipe_registered "$path" 2>/dev/null || rc=$?
	case "$rc" in 0) got=REG ;; 1) got=TEXT ;; *) got="rc$rc" ;; esac
	[[ "$got" == "$kind" ]] || regf_bad="$regf_bad [$kind wanted, $got got: $line]"
done <<<"$REG_FORMS"
if [[ -z "$regf_bad" ]]; then
	pass "registration takes every running form and no printed, tested, quoted, commented or redirected path"
else
	fail "registration forms:$regf_bad"
fi

# Here-document bodies are text, not commands: `just NAME` and a test path in
# a body (every delimiter form) are neither a call nor a registration, and the
# commands after the closing line still count. A here-string is not one.
hd_jf="$SCRATCH/heredoc.justfile"
{
	echo 'ci: hd'
	echo 'hd:'
	echo '    #!/usr/bin/env bash'
	echo '    cat <<EOF'
	echo '    just ghost1'
	echo '    bash tests/h/plain.sh'
	echo '    EOF'
	printf '    cat <<-%s\n' "'END'"
	printf '    \tjust ghost2\n'
	printf '    \tbash tests/h/dash.sh\n'
	printf '    \tEND\n'
	echo '    cat <<"Q" <<R > out.txt'
	echo '    bash tests/h/dq.sh'
	echo '    Q'
	echo '    just ghost3'
	echo '    R'
	echo '    cat <<\B'
	echo '    just ghost5'
	echo '    B'
	echo '    just real'
	echo '    bash tests/h/after.sh'
	echo '    cat <<<"x"; just ghost4'
	echo '    cat <<-EOF'
	printf '    \tjust ghost6 "$(just ghost7)"\n'
	printf '    \tEOF\n'
	for n in real ghost1 ghost2 ghost3 ghost4 ghost5 ghost6 ghost7; do printf '%s:\n    echo %s\n' "$n" "$n"; done
} >"$hd_jf"
hd_reach="$(CI_JUSTFILE="$hd_jf" ci_reachable_from_ci 2>&1 || true)"
hd_bad=""
for n in ghost1 ghost2 ghost3 ghost5 ghost6 ghost7; do
	if grep -qx "$n" <<<"$hd_reach"; then hd_bad="$hd_bad [$n reachable]"; fi
done
for n in real ghost4; do
	grep -qx "$n" <<<"$hd_reach" || hd_bad="$hd_bad [$n not reachable]"
done
for path in tests/h/plain.sh tests/h/dash.sh tests/h/dq.sh; do
	rc=0
	CI_JUSTFILE="$hd_jf" ci_recipe_registered "$path" 2>/dev/null || rc=$?
	[[ "$rc" -eq 1 ]] || hd_bad="$hd_bad [$path rc $rc, want 1]"
done
rc=0
CI_JUSTFILE="$hd_jf" ci_recipe_registered tests/h/after.sh 2>/dev/null || rc=$?
[[ "$rc" -eq 0 ]] || hd_bad="$hd_bad [tests/h/after.sh rc $rc, want 0]"
if [[ -z "$hd_bad" ]]; then
	pass "here-document bodies are neither calls nor registrations; commands after them still count"
else
	fail "here-documents:$hd_bad (reachable: $(tr '\n' ' ' <<<"$hd_reach"))"
fi

# The whole contract as one table: every construct, behind every context bash
# runs it in and every context it never runs it in, once as a call (`just
# gNNNc`) and once as a registration (`bash tests/g/gNNN.sh`). A kept cell must
# be credited both ways and a dropped cell neither way. One model serves the
# table; the registration side applies ci_recipe_registered's own filter.
G8_CONSTRUCTS='CMD
echo "$(CMD)"
echo `CMD`
diff <(CMD) /dev/null
echo "$(echo "$(CMD)")"
echo "$(echo `CMD`)"
v="$(CMD)"
{ CMD; }
(CMD)
(a; CMD)
a | CMD
a |'"&"' CMD
env FOO=1 CMD
X=1 CMD'
G8_CONTEXTS='kept|true &&
kept|! false &&
kept|a || b;
kept|a || b &&
dropped|true ||
dropped|false &&
dropped|! true &&
dropped|a || b ||'
g8_jf="$SCRATCH/g8.justfile"
g8_cells="$SCRATCH/g8.cells"
: >"$g8_cells"
g8_n=0
{
	echo 'ci: g8'
	echo 'g8:'
	echo '    #!/usr/bin/env bash'
	while IFS='|' read -r g8_keep g8_ctx; do
		while IFS= read -r g8_con; do
			g8_n=$((g8_n + 1))
			g8_id="g$(printf '%03d' "$g8_n")"
			printf '    %s %s\n' "$g8_ctx" "${g8_con//CMD/just ${g8_id}c}"
			printf '    %s %s\n' "$g8_ctx" "${g8_con//CMD/bash tests/g/$g8_id.sh}"
			printf '%s|%s|%s %s\n' "$g8_id" "$g8_keep" "$g8_ctx" "$g8_con" >>"$g8_cells"
		done <<<"$G8_CONSTRUCTS"
	done <<<"$G8_CONTEXTS"
	while IFS='|' read -r g8_id _ _; do printf '%sc:\n    echo %s\n' "$g8_id" "$g8_id"; done <"$g8_cells"
} >"$g8_jf"
g8_model="$(CI_JUSTFILE="$g8_jf" ci_model 2>&1 || true)"
g8_calls="$(jq -r '.g8.calls[]' <<<"$g8_model" 2>&1 || true)"
g8_regs="$(jq -r "$_CI_REACH_JQ_DEFS"'. as $m | [reach($m; "ci")[] | $m[.].cmds[] | select(_ci_runs) | .[]] | unique[]' <<<"$g8_model" 2>&1 || true)"
g8_bad=""
g8_count=0
while IFS='|' read -r g8_id g8_keep g8_line; do
	g8_count=$((g8_count + 1))
	if grep -qx -- "${g8_id}c" <<<"$g8_calls"; then g8_c=kept; else g8_c=dropped; fi
	if grep -qx -- "tests/g/$g8_id.sh" <<<"$g8_regs"; then g8_r=kept; else g8_r=dropped; fi
	[[ "$g8_c" == "$g8_keep" ]] || g8_bad="$g8_bad [call $g8_keep wanted, $g8_c got: $g8_line]"
	[[ "$g8_r" == "$g8_keep" ]] || g8_bad="$g8_bad [registration $g8_keep wanted, $g8_r got: $g8_line]"
done <"$g8_cells"
if [[ -z "$g8_bad" && "$g8_count" -eq 112 ]]; then
	pass "the whole-contract table: $g8_count cells, each credited exactly when bash runs it, as a call and as a registration"
else
	fail "whole-contract table ($g8_count cells, want 112):$g8_bad"
fi
# The table's registration filter is ci_recipe_registered's: one kept and one
# dropped cell through the public predicate.
rc=0
CI_JUSTFILE="$g8_jf" ci_recipe_registered tests/g/g001.sh 2>/dev/null || rc=$?
rc2=0
CI_JUSTFILE="$g8_jf" ci_recipe_registered tests/g/g057.sh 2>/dev/null || rc2=$?
if [[ "$rc" -eq 0 && "$rc2" -eq 1 ]]; then
	pass "ci_recipe_registered agrees with the table on a kept and a dropped cell"
else
	fail "ci_recipe_registered on table cells: kept rc=$rc (want 0), dropped rc=$rc2 (want 1)"
fi

out=""
rc=0
(cd "$ROOT" && python3 - <<'PY') || rc=$?
import sys
from pathlib import Path

sys.path.insert(0, "plugins/skein/skills/conduct")
import repo_probes

sys.exit(0 if repo_probes.justfile_has_recipe(Path("."), "ci") else 1)
PY
if [[ "$rc" -eq 0 ]]; then
	pass "conduct's justfile_has_recipe still finds ci"
else
	fail "conduct's justfile_has_recipe no longer finds ci"
fi

# ci_unsupported_reachable is deliberately stricter than conduct's probe: on
# scratch justfiles, every one the probe rejects is also reported here, and the
# documented extra cells (a required parameter below the root, a dependency
# with arguments) are reported here while the probe accepts them.
# probe_case LABEL PROBE_WANT(0 accept, 1 reject) OURS_WANT(clean|reported) JUSTFILE_TEXT
probe_case() {
	local label="$1" want_probe="$2" want_ours="$3" jf="$4" d prc=0 ours
	d="$(mktemp -d "$SCRATCH/probe.XXXXXX")"
	printf '%s\n' "$jf" >"$d/justfile"
	(cd "$d" && PYTHONPATH="$ROOT/plugins/skein/skills/conduct" python3 -c \
		'import sys; from pathlib import Path; import repo_probes; sys.exit(0 if repo_probes.justfile_has_recipe(Path("."), "ci") else 1)') || prc=$?
	ours="$(CI_JUSTFILE="$d/justfile" ci_unsupported_reachable 2>&1 || true)"
	local got_ours=clean
	[[ -z "$ours" ]] || got_ours=reported
	if [[ "$prc" -eq "$want_probe" && "$got_ours" == "$want_ours" ]]; then
		pass "probe relation: $label (probe exit $prc, ours $got_ours)"
	else
		fail "probe relation: $label (probe exit $prc want $want_probe; ours $got_ours want $want_ours: $ours)"
	fi
}
probe_case "a clean justfile passes both" 0 clean 'ci: a
a:
    echo a'
probe_case "a required parameter on ci fails both" 1 reported 'ci x:
    echo {{x}}'
probe_case "a confirm recipe under ci fails both" 1 reported 'ci: c
[confirm]
c:
    echo c'
probe_case "a required parameter below the root: probe accepts, ours reports" 0 reported 'ci: p
p x="d": (q x)
q y:
    echo {{y}}'
probe_case "a dependency with arguments: probe accepts, ours reports" 0 reported 'ci: (q "1")
q x="d":
    echo {{x}}'

# --- 4. ci-group ---------------------------------------------------------

GROUP_DIR="$SCRATCH/group"
mk_tree "$GROUP_DIR"
{
	grep '^set dotenv-load' "$ROOT/justfile"
	grep '^export UV_PYTHON' "$ROOT/justfile"
	echo
	just --justfile "$ROOT/justfile" --show ci-group
	echo
	just --justfile "$ROOT/justfile" --show pytest-py313-tests
	cat <<'EOF'

r1:
    echo r1 >> "$STUB_LOG"
r2:
    echo r2 >> "$STUB_LOG"
r3:
    echo r3 >> "$STUB_LOG"
bad:
    exit 7
outer:
    just inner
inner:
    echo "py=$UV_PYTHON" >> "$STUB_LOG"
pytest-tests:
    echo "pytest-tests py=$UV_PYTHON" >> "$STUB_LOG"
EOF
} >"$GROUP_DIR/justfile"
write_groups "$GROUP_DIR/scripts/lib/ci-groups.sh" <<'EOF'
g3|0|r1 r2 r3
gfail|0|r1 bad r3
gout|0|outer
gx|1|outer
py313|1|pytest-py313-tests
gempty|0|
gmiss|0|r1
EOF
# gmiss stays a leg but loses its recipe entry, so ci_group_recipes fails for it.
sed -i.bak '/^	gmiss) /d' "$GROUP_DIR/scripts/lib/ci-groups.sh"
rm -f "$GROUP_DIR/scripts/lib/ci-groups.sh.bak"
STUB_BIN="$SCRATCH/stub-bin"
mkdir -p "$STUB_BIN"
cat >"$STUB_BIN/uv" <<'EOF'
#!/bin/sh
echo "uv UV_PYTHON=${UV_PYTHON-unset} $*" >>"$STUB_LOG"
if [ "$*" = "run python --version" ]; then
	echo "Python ${STUB_PY:-${UV_PYTHON:-0}.1}"
fi
EOF
chmod +x "$STUB_BIN/uv"

# group_run LOG_FILE [env ...] -- just args...
group_run() {
	local log="$1"
	shift
	: >"$log"
	(cd "$GROUP_DIR" && env -u UV_PYTHON -u STUB_PY PATH="$STUB_BIN:$PATH" STUB_LOG="$log" "$@")
}

out=""
rc=0
log="$SCRATCH/g3.log"
run_capture out rc group_run "$log" just ci-group g3
if [[ "$rc" -eq 0 && "$(sed 1d "$log")" == "r1
r2
r3" ]]; then
	pass "ci-group runs each recipe once, in map order, and no other recipe"
else
	fail "ci-group g3: rc=$rc log=$(cat "$log") out=$out"
fi
if [[ "$(sed -n 1p "$log")" == "uv UV_PYTHON=3.12 run python --version" ]]; then
	pass "ci-group prints 'uv run python --version' first, under the justfile default"
else
	fail "ci-group must print the interpreter first: $(sed -n 1p "$log")"
fi

run_capture out rc group_run "$log" just ci-group gfail
if [[ "$rc" -ne 0 && "$(sed 1d "$log")" == "r1" ]]; then
	pass "a failing middle recipe fails the group and stops it"
else
	fail "ci-group gfail: rc=$rc log=$(cat "$log")"
fi

run_capture out rc group_run "$log" just ci-group nope
if [[ "$rc" -ne 0 && "$out" == *"unknown group 'nope'"* ]]; then
	pass "ci-group fails on an unknown group"
else
	fail "ci-group nope: rc=$rc out=$out"
fi
for g in gempty gmiss; do
	run_capture out rc group_run "$log" just ci-group "$g"
	if [[ "$rc" -eq 2 && "$out" == *"group '$g' has no recipes"* && ! -s "$log" ]]; then
		pass "ci-group fails closed, before running anything, on known group $g with no recipes"
	else
		fail "ci-group $g: rc=$rc log=$(cat "$log") out=$out"
	fi
done
run_capture out rc group_run "$log" just ci-group ''
if [[ "$rc" -ne 0 && "$out" == *"group name is required"* ]]; then
	pass "ci-group fails on an empty name"
else
	fail "ci-group '': rc=$rc out=$out"
fi

run_capture out rc group_run "$log" just ci-group gout
if [[ "$rc" -eq 0 && "$(grep -c '^py=3.12$' "$log")" -eq 1 ]]; then
	pass "a regular group runs under the justfile UV_PYTHON default two just levels deep"
else
	fail "regular group UV_PYTHON: rc=$rc log=$(cat "$log")"
fi
run_capture out rc group_run "$log" env UV_PYTHON=3.99 just ci-group gout
if [[ "$rc" -eq 0 && "$(grep -c '^py=3.99$' "$log")" -eq 1 ]]; then
	pass "a host UV_PYTHON wins over the default in nested just calls"
else
	fail "host UV_PYTHON precedence: rc=$rc log=$(cat "$log")"
fi
run_capture out rc group_run "$log" just ci-group gx
if [[ "$rc" -eq 0 && "$(grep -c '^py=3.13$' "$log")" -eq 1 ]]; then
	pass "an extra group reports SKEIN_CI_PY_EXTRA two just levels deep"
else
	fail "extra group UV_PYTHON: rc=$rc log=$(cat "$log")"
fi

run_capture out rc group_run "$log" just ci-group py313
if [[ "$rc" -eq 0 && "$(grep -c 'pytest-tests py=3.13' "$log")" -eq 1 && "$(grep -c 'python -m pytest tests/gauntlet' "$log")" -eq "$(grep -c . <<<"$gauntlet_a_pytest")" ]]; then
	pass "pytest-py313-tests runs its commands on 3.13, nested pytest-tests included"
else
	fail "py313 group: rc=$rc log=$(cat "$log") out=$out"
fi
for wrong in 3.12.9 3.130.0; do
	run_capture out rc group_run "$log" env STUB_PY="$wrong" just pytest-py313-tests
	if [[ "$rc" -ne 0 && "$out" == *"expected 3.13.x"* && "$(grep -c 'pytest' "$log")" -eq 0 ]]; then
		pass "pytest-py313-tests fails before pytest on interpreter $wrong"
	else
		fail "pytest-py313-tests accepted interpreter $wrong: rc=$rc log=$(cat "$log")"
	fi
done
run_capture out rc group_run "$log" env STUB_PY=3.13.1 just pytest-py313-tests
if [[ "$rc" -eq 0 ]]; then
	pass "pytest-py313-tests accepts Python 3.13.1"
else
	fail "pytest-py313-tests rejected 3.13.1: $out"
fi

# A JUST_* variable from .env (dotenv-load exports it to the recipe) would make
# every nested `just` a no-op that exits 0; the recipes that nest refuse it
# before running anything. Each row: a .env line and the recipe it is run with.
dotenv_bad=""
for row in "JUST_DRY_RUN=true|ci-group g3" "JUST_NO_DEPS=true|ci-group g3" "JUST_UNSTABLE=1|ci-group g3" \
	"JUST_DRY_RUN=true|pytest-py313-tests"; do
	printf '%s\n' "${row%%|*}" >"$GROUP_DIR/.env"
	# shellcheck disable=SC2086  # the recipe and its argument are two words
	run_capture out rc group_run "$log" env STUB_PY=3.13.1 just ${row#*|}
	if [[ "$rc" -eq 0 || "$out" != *"${row%%=*}"* || -n "$(sed '/^uv UV_PYTHON=[^ ]* run python --version$/d' "$log")" ]]; then
		dotenv_bad="$dotenv_bad [$row: rc $rc log $(tr '\n' ' ' <"$log") out $out]"
	fi
done
rm -f "$GROUP_DIR/.env"
if [[ -z "$dotenv_bad" ]]; then
	pass "ci-group and pytest-py313-tests refuse a JUST_* variable from .env before running a recipe"
else
	fail "JUST_* refusal:$dotenv_bad"
fi
run_capture out rc group_run "$log" just ci-group g3
if [[ "$rc" -eq 0 && "$(sed 1d "$log")" == "r1
r2
r3" ]]; then
	pass "with the .env removed the group runs again"
else
	fail "ci-group g3 after removing .env: rc=$rc log=$(cat "$log")"
fi
# ci-normal sources the same helper; its recipe text must call it.
if just --justfile "$ROOT/justfile" --show ci-normal | grep -q 'ci_refuse_just_env ci-normal || exit 2'; then
	pass "ci-normal refuses JUST_* variables through ci_refuse_just_env"
else
	fail "ci-normal does not call ci_refuse_just_env"
fi

# --- 5. ci-tests lists every suite ---------------------------------------

# unlisted_suites DIR JUSTFILE: suites under DIR/tests/ci that the justfile's
# ci-tests recipe does not name as a whole token.
unlisted_suites() {
	local dir="$1" jf="$2" suite rel body
	body="$(CI_JUSTFILE="$jf" ci_model | jq -r '.["ci-tests"].code[]')"
	for suite in "$dir"/tests/ci/test-*.sh; do
		[[ -e "$suite" ]] || continue
		rel="tests/ci/$(basename "$suite")"
		if ! grep -qxF "/bin/bash $rel" <<<"$body"; then
			echo "$rel"
		fi
	done
}
unlisted="$(unlisted_suites "$ROOT" "$ROOT/justfile")"
if [[ -z "$unlisted" ]]; then
	pass "ci-tests lists every tests/ci/test-*.sh suite as '/bin/bash tests/ci/<suite>'"
else
	fail "ci-tests does not list: $unlisted"
fi
unl_dir="$SCRATCH/unl"
mkdir -p "$unl_dir/tests/ci"
touch "$unl_dir/tests/ci/test-new-suite.sh"
unlisted="$(unlisted_suites "$unl_dir" "$ROOT/justfile")"
if [[ "$unlisted" == "tests/ci/test-new-suite.sh" ]]; then
	pass "an unlisted tests/ci suite is reported"
else
	fail "an unlisted tests/ci suite went unnoticed: '$unlisted'"
fi
if CI_JUSTFILE="$ROOT/justfile" ci_recipe_registered tests/ci/test-ci-groups.sh; then
	pass "tests/ci/test-ci-groups.sh is registered through ci-tests"
else
	fail "tests/ci/test-ci-groups.sh must be reachable from ci:"
fi

# --- 6. shards ------------------------------------------------------------

# shard_union_ok FIXTURE UNION: every fixture line present, no command twice.
shard_union_ok() {
	local fixture="$1" union="$2" missing dup
	missing="$(grep -vxFf "$union" "$fixture" || true)"
	dup="$(sort "$union" | uniq -d)"
	if [[ -n "$missing" ]]; then
		echo "missing: $missing"
		return 1
	fi
	if [[ -n "$dup" ]]; then
		echo "duplicated: $dup"
		return 1
	fi
	return 0
}
for aggregate in $(ci_sharded_aggregates); do
	fixture="$FIX/pre-split-$aggregate.txt"
	union="$SCRATCH/union-$aggregate.txt"
	: >"$union"
	for shard in $(ci_direct_deps "$aggregate"); do
		ci_model | jq -r --arg s "$shard" '.[$s].code[]' >>"$union"
	done
	verdict=""
	rc=0
	run_capture verdict rc shard_union_ok "$fixture" "$union"
	if [[ "$rc" -eq 0 ]]; then
		pass "$aggregate: the shard union holds every pre-split command, none twice"
	else
		fail "$aggregate: $verdict"
	fi
	sed '1d' "$union" >"$SCRATCH/union-dropped.txt"
	run_capture verdict rc shard_union_ok "$fixture" "$SCRATCH/union-dropped.txt"
	if [[ "$rc" -ne 0 && "$verdict" == missing:* ]]; then
		pass "$aggregate: a dropped command fails the union check"
	else
		fail "$aggregate: a dropped command went unnoticed"
	fi
	{
		cat "$union"
		sed -n 1p "$union"
	} >"$SCRATCH/union-dup.txt"
	run_capture verdict rc shard_union_ok "$fixture" "$SCRATCH/union-dup.txt"
	if [[ "$rc" -ne 0 && "$verdict" == duplicated:* ]]; then
		pass "$aggregate: a duplicated command fails the union check"
	else
		fail "$aggregate: a duplicated command went unnoticed"
	fi
done
first_shard="$(ci_direct_deps parity-tests | sed -n 1p)"
if [[ "$(ci_model | jq -r --arg s "$first_shard" '.[$s].code[0]')" == "./scripts/check-prompt-parity.sh" ]]; then
	pass "check-prompt-parity.sh is the first command of the first parity shard"
else
	fail "check-prompt-parity.sh must stay the first command of $first_shard"
fi

# --- 7. AGENTS.md registration (scratch AGENTS.md and justfile) ----------

manifest_case() {
	local label="$1" want="$2" agents="$3" jf="$4" needle="${5:-}" out rc
	run_capture out rc env SKEIN_AGENTS_MD="$agents" CI_JUSTFILE="$jf" "$BASH" "$ROOT/tests/plugin/test_manifests.sh"
	if [[ "$want" == pass ]]; then
		if [[ "$rc" -eq 0 ]]; then pass "AGENTS.md registration: $label"; else fail "AGENTS.md registration: $label ($out)"; fi
	elif [[ "$rc" -ne 0 && "$out" == *"$needle"* ]]; then
		pass "AGENTS.md registration: $label"
	else
		fail "AGENTS.md registration: $label (rc=$rc: $out)"
	fi
}
manifest_case "the real files pass" pass "$ROOT/AGENTS.md" "$ROOT/justfile"

grep -v '^just parity-tests ' "$ROOT/AGENTS.md" >"$SCRATCH/AGENTS-no-parity.md"
manifest_case "a missing 'just parity-tests' line fails" fail "$SCRATCH/AGENTS-no-parity.md" "$ROOT/justfile" "no 'just parity-tests' line"

cp "$ROOT/justfile" "$SCRATCH/justfile-unlisted"
printf '\nunlisted-tests:\n    bash tests/x/unlisted.sh\n' >>"$SCRATCH/justfile-unlisted"
manifest_case "an unlisted non-shard test recipe fails" fail "$ROOT/AGENTS.md" "$SCRATCH/justfile-unlisted" "unlisted-tests"

awk '{ sub(/^parity-tests: parity-tests-scripts parity-tests-release parity-tests-pytest parity-tests-release-preflight$/, "parity-tests: parity-tests-scripts parity-tests-release parity-tests-release-preflight") } { print }' "$ROOT/justfile" >"$SCRATCH/justfile-orphan-shard"
manifest_case "a shard that is no longer a direct dependency of an aggregate fails" fail "$ROOT/AGENTS.md" "$SCRATCH/justfile-orphan-shard" "parity-tests-pytest"

# --- 7b. tool-failure paths and the ci-reachable.sh subcommands ------------

REACH="$ROOT/scripts/lib/ci-reachable.sh"

# A justfile `just --dump` rejects (unknown dependency) is a tool failure: exit 2.
d="$(mktemp -d "$SCRATCH/dump.XXXXXX")"
mk_tree "$d"
cp "$ROOT/scripts/lib/ci-groups.sh" "$d/scripts/lib/"
printf 'ci: nosuchdep\n' >"$d/justfile"
run_capture out rc "$BASH" "$d/scripts/check-ci-coverage.sh"
if [[ "$rc" -eq 2 && "$out" == *"just --dump failed"* ]]; then
	pass "check-ci-coverage exits 2 when just --dump fails"
else
	fail "check-ci-coverage on an undumpable justfile: rc=$rc out=$out"
fi

# A justfile with no ci recipe fails and names it; it must never pass.
printf 'a:\n    echo a\n' >"$d/justfile"
run_capture out rc "$BASH" "$d/scripts/check-ci-coverage.sh"
if [[ "$rc" -ne 0 && "$out" == *"no ci recipe"* ]]; then
	pass "check-ci-coverage fails naming the missing ci recipe"
else
	fail "check-ci-coverage on a justfile without ci: rc=$rc out=$out"
fi
run_capture out rc env CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" reachable
if [[ "$rc" -eq 2 && "$out" == *"no \`ci\` recipe"* ]]; then
	pass "ci-reachable.sh reachable exits 2 on a justfile without ci"
else
	fail "ci-reachable.sh reachable without ci: rc=$rc out=$out"
fi
run_capture out rc env CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" registered tests/x/a.sh
if [[ "$rc" -eq 2 && "$out" == *"no ci recipe"* ]]; then
	pass "ci-reachable.sh registered exits 2 on a justfile without ci"
else
	fail "ci-reachable.sh registered without ci: rc=$rc out=$out"
fi
printf 'ci: nosuchdep\n' >"$d/justfile"
run_capture out rc env CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" model
if [[ "$rc" -eq 2 ]]; then
	pass "ci-reachable.sh model exits 2 when just --dump fails"
else
	fail "ci-reachable.sh model on an undumpable justfile: rc=$rc out=$out"
fi
# A jq failure after a good dump is a tool failure too (exit 2), whatever status
# jq returns. The fake jq exits 3 when its arguments contain FAKEJQ_FAIL and
# runs the real jq otherwise, so each subcommand's own jq step can fail alone.
fakejq_dir="$SCRATCH/fakejq"
mkdir -p "$fakejq_dir"
cat >"$fakejq_dir/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *"\$FAKEJQ_FAIL"*) exit 3 ;; esac
exec $(command -v jq) "\$@"
EOF
chmod +x "$fakejq_dir/jq"
printf 'ci: a\na: b\nb:\n    echo b\n' >"$d/justfile"
for row in "model|with_entries|" "deps|deps[]?|a" "unsupported|confirm attribute|" "reachable|no \`ci\` recipe|"; do
	IFS='|' read -r sub needle arg <<<"$row"
	run_capture out rc env PATH="$fakejq_dir:$PATH" FAKEJQ_FAIL="$needle" CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" "$sub" ${arg:+"$arg"}
	if [[ "$rc" -eq 2 ]]; then
		pass "ci-reachable.sh $sub exits 2 when its jq step exits 3"
	else
		fail "ci-reachable.sh $sub with a failing jq: rc=$rc out=$out"
	fi
done

# The parser fails closed: when the pinned shfmt cannot run (a uv that fails
# stands in for a broken pin), or a body does not parse, the model, the
# predicate and the coverage check exit 2; no body is ever read as empty.
fakeuv_dir="$SCRATCH/fakeuv"
mkdir -p "$fakeuv_dir"
printf '#!/usr/bin/env bash\nexit 1\n' >"$fakeuv_dir/uv"
chmod +x "$fakeuv_dir/uv"
for sub in model "registered tests/x/a.sh" reachable; do
	# shellcheck disable=SC2086  # $sub is a subcommand plus its argument
	run_capture out rc env -u _CI_REACH_SHFMT -u _CI_REACH_SHFMT_PIN PATH="$fakeuv_dir:$PATH" CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" $sub
	if [[ "$rc" -eq 2 && "$out" == *"cannot run the pinned shfmt"* ]]; then
		pass "ci-reachable.sh $sub exits 2 when the pinned shfmt cannot run"
	else
		fail "ci-reachable.sh $sub without a runnable shfmt: rc=$rc out=$out"
	fi
done
run_capture out rc env -u _CI_REACH_SHFMT -u _CI_REACH_SHFMT_PIN PATH="$fakeuv_dir:$PATH" "$BASH" "$d/scripts/check-ci-coverage.sh"
if [[ "$rc" -eq 2 ]]; then
	pass "check-ci-coverage exits 2 when the pinned shfmt cannot run"
else
	fail "check-ci-coverage without a runnable shfmt: rc=$rc out=$out"
fi
# An inherited shfmt path is reused only under the same pin and name: a planted
# path under another pin is resolved again, and the model still works.
run_capture out rc env _CI_REACH_SHFMT="$fakeuv_dir/uv" _CI_REACH_SHFMT_PIN=0.0.0 CI_JUSTFILE="$d/justfile" "$BASH" "$REACH" reachable
if [[ "$rc" -eq 0 && "$out" == *b* ]]; then
	pass "an inherited shfmt path under another pin is resolved again"
else
	fail "inherited shfmt path under another pin: rc=$rc out=$out"
fi
pf_jf="$SCRATCH/parsefail.justfile"
printf 'ci: a bad\na:\n    echo a\nbad:\n    if true; then\n' >"$pf_jf"
for sub in model "registered tests/x/a.sh" reachable unsupported; do
	# shellcheck disable=SC2086  # $sub is a subcommand plus its argument
	run_capture out rc env CI_JUSTFILE="$pf_jf" "$BASH" "$REACH" $sub
	if [[ "$rc" -eq 2 && "$out" == *"cannot parse the body of recipe bad"* ]]; then
		pass "ci-reachable.sh $sub exits 2 naming a recipe whose body does not parse"
	else
		fail "ci-reachable.sh $sub on an unparsable body: rc=$rc out=$out"
	fi
done
# A quote left open in one body that closes in the next parses, but swallows
# the next recipe's marker: that fails too.
printf "ci: a b\na:\n    echo 'x\nb:\n    echo y'\n" >"$pf_jf"
run_capture out rc env CI_JUSTFILE="$pf_jf" "$BASH" "$REACH" model
if [[ "$rc" -eq 2 && "$out" == *"recipe a runs on into the marker of recipe b"* ]]; then
	pass "a body that runs on into the next recipe fails the model"
else
	fail "a body that swallows the next marker: rc=$rc out=$out"
fi
# A shebang or [script] recipe in another language is not shell: no commands,
# no failure.
printf 'ci: py py2\npy:\n    #!/usr/bin/env python3\n    print("just x"); x = (\n    1)\n[script("python3")]\npy2:\n    print("just x"); x = (\n    1)\nx:\n    echo x\n' >"$pf_jf"
run_capture out rc env CI_JUSTFILE="$pf_jf" "$BASH" "$REACH" reachable
if [[ "$rc" -eq 0 && "$out" == "ci
py
py2" ]]; then
	pass "a non-shell shebang or script recipe has no commands and does not fail the model"
else
	fail "non-shell shebang recipe: rc=$rc out=$out"
fi

# ci_direct_deps and ci_unsupported_reachable, as functions and as subcommands.
SUB_JF="$SCRATCH/sub.justfile"
cat >"$SUB_JF" <<'EOF'
ci: b a (q "1")
a:
    echo a
b: a
    echo b
q x="d":
    echo {{x}}
[confirm]
c:
    echo c
EOF
if [[ "$(CI_JUSTFILE="$SUB_JF" ci_direct_deps ci)" == "b
a
q" ]]; then
	pass "ci_direct_deps lists declared dependencies in order"
else
	fail "ci_direct_deps ci: $(CI_JUSTFILE="$SUB_JF" ci_direct_deps ci)"
fi
if [[ -z "$(CI_JUSTFILE="$SUB_JF" ci_direct_deps a)" && -z "$(CI_JUSTFILE="$SUB_JF" ci_direct_deps nosuch)" ]]; then
	pass "ci_direct_deps is empty for a leaf and for an unknown recipe"
else
	fail "ci_direct_deps must print nothing for a leaf or an unknown recipe"
fi
rc=0
ci_direct_deps '' >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 2 ]]; then pass "ci_direct_deps with no name is a usage error"; else fail "ci_direct_deps '' rc=$rc, want 2"; fi
run_capture out rc env CI_JUSTFILE="$SUB_JF" "$BASH" "$REACH" deps ci
if [[ "$rc" -eq 0 && "$out" == "b
a
q" ]]; then
	pass "ci-reachable.sh deps prints a recipe's direct dependencies"
else
	fail "ci-reachable.sh deps ci: rc=$rc out=$out"
fi
run_capture out rc env CI_JUSTFILE="$SUB_JF" "$BASH" "$REACH" deps
if [[ "$rc" -eq 2 ]]; then pass "ci-reachable.sh deps with no name exits 2"; else fail "ci-reachable.sh deps: rc=$rc"; fi
run_capture out rc env CI_JUSTFILE="$SUB_JF" "$BASH" "$REACH" bogus
if [[ "$rc" -eq 2 && "$out" == *usage:* ]]; then pass "ci-reachable.sh rejects an unknown subcommand with usage"; else fail "ci-reachable.sh bogus: rc=$rc out=$out"; fi

run_capture out rc env CI_JUSTFILE="$SUB_JF" "$BASH" "$REACH" unsupported
if [[ "$rc" -eq 0 && "$out" == *"ci: dependency with arguments on q"* && "$out" != *"c: confirm"* ]]; then
	pass "ci_unsupported_reachable reports an argument-carrying dependency and skips unreachable c"
else
	fail "unsupported (reachable only): rc=$rc out=$out"
fi
printf 'ci: a c caller\na:\n    echo a\n[confirm]\nc:\n    echo c\ncaller:\n    just p\np x:\n    echo {{x}}\n' >"$SUB_JF"
unsup="$(CI_JUSTFILE="$SUB_JF" ci_unsupported_reachable)"
if [[ "$unsup" == *"c: confirm attribute"* && "$unsup" == *"p: required parameter x"* && "$unsup" != *"a:"* ]]; then
	pass "ci_unsupported_reachable reports confirm and required parameters, not a clean recipe"
else
	fail "ci_unsupported_reachable: $unsup"
fi
printf 'ci: a\na:\n    echo a\n' >"$SUB_JF"
if [[ -z "$(CI_JUSTFILE="$SUB_JF" ci_unsupported_reachable)" ]]; then
	pass "ci_unsupported_reachable is silent for a clean ci"
else
	fail "ci_unsupported_reachable must print nothing for a clean ci"
fi

# The runner's jq is 1.7.1 upstream; the host /usr/bin/jq (1.7.1-apple) proves
# only the filters it runs, so run every ci-reachable filter through it.
if [[ -x /usr/bin/jq ]]; then
	apple_bin="$(mktemp -d "$SCRATCH/applejq.XXXXXX")"
	ln -s "$(command -v just)" "$apple_bin/just"
	ln -s /usr/bin/jq "$apple_bin/jq"
	ln -s "$(command -v uv)" "$apple_bin/uv"
	apple_run() {
		env -i PATH="$apple_bin:/usr/bin:/bin" HOME="$HOME" "$BASH" -c ". '$REACH'; $1"
	}
	echo "jq under test: $(PATH="$apple_bin:/usr/bin:/bin" jq --version)"
	apple_reach="$(apple_run ci_reachable_from_ci 2>&1 || true)"
	if [[ "$apple_reach" == "$(ci_reachable_from_ci)" && "$apple_reach" == *pytest-tests* ]]; then
		pass "ci_reachable_from_ci gives the same answer under /usr/bin/jq"
	else
		fail "ci_reachable_from_ci under /usr/bin/jq differs: $apple_reach"
	fi
	if [[ "$(apple_run 'ci_direct_deps ci' 2>&1)" == "$(ci_direct_deps ci)" ]]; then
		pass "ci_direct_deps gives the same answer under /usr/bin/jq"
	else
		fail "ci_direct_deps under /usr/bin/jq differs"
	fi
	if apple_run 'ci_unsupported_reachable' >/dev/null 2>&1 && apple_run 'ci_recipe_registered tests/ci/test-ci-groups.sh' >/dev/null 2>&1; then
		pass "ci_unsupported_reachable and ci_recipe_registered run under /usr/bin/jq"
	else
		fail "ci_unsupported_reachable / ci_recipe_registered fail under /usr/bin/jq"
	fi
	run_capture out rc env PATH="$apple_bin:/usr/bin:/bin" "$BASH" "$ROOT/scripts/check-ci-coverage.sh"
	if [[ "$rc" -eq 0 ]]; then
		pass "check-ci-coverage passes under /usr/bin/jq"
	else
		fail "check-ci-coverage under /usr/bin/jq: rc=$rc out=$out"
	fi
else
	echo "SKIP: /usr/bin/jq is not present on this host"
fi

# --- 8. recipes that source the ci libs are bash shebang recipes ----------

bad_shebang="$(ci_model | jq -r 'to_entries[] | select(.value.code | any(test("scripts/lib/ci-"))) | select(.value.shebang | not) | .key')"
if [[ -z "$bad_shebang" ]]; then
	pass "every recipe that sources scripts/lib/ci-*.sh is a shebang recipe"
else
	fail "linewise recipes (sh -cu) must not source the bash libs: $bad_shebang"
fi

# --- 9. portability: bash 3.2 and jq 1.7.1 --------------------------------

# Patterns are assembled from pieces so this file does not match itself.
# Builtin names are split so the pattern text does not match itself.
JQ_NEW="ab""s|to""array|tr""im|ltr""im|rtr""im|tobool""ean|have_dec""num|have_literal_""numbers"
BASH_DENY=(
	"(declare|typeset|local)[[:space:]]+-[a-zA-Z]*A"
	"(declare|typeset|local)[[:space:]]+-[a-zA-Z]*n[[:space:]]"
	"(^|[^A-Za-z0-9_-])map""file([^A-Za-z0-9_]|\$)"
	"(^|[^A-Za-z0-9_-])read""array([^A-Za-z0-9_]|\$)"
	"\\\$\\{[A-Za-z_][A-Za-z0-9_]*(,,|\\^\\^|,|\\^)[^}]*\\}"
	"(^|[[:space:]\"{(\$])[A-Za-z_][A-Za-z0-9_]*\\[-[0-9]+\\]"
	"[|]&"
	"&>"">"
	"(^|[^A-Za-z0-9_-])co""proc([^A-Za-z0-9_]|\$)"
)
JQ_DENY=(
	"(^|[^A-Za-z0-9_.\$@])($JQ_NEW)([^A-Za-z0-9_]|\$)[^#]*\\|"
	"[|(']+[[:space:]]*($JQ_NEW)[[:space:]]*([|)';]|\$)"
	"(^|[^A-Za-z0-9_])(ad""d|ski""p|trim""str)\\("
	"lim""it\\([[:space:]]*-"
)

# scan_text FILE -> prints offending lines; non-zero when any matched.
scan_text() {
	local file="$1" pattern hit=0
	for pattern in "${BASH_DENY[@]}" "${JQ_DENY[@]}"; do
		if grep -nE -- "$pattern" "$file"; then hit=1; fi
	done
	[[ "$hit" -eq 1 ]]
}

port_files=()
while IFS= read -r f; do
	port_files+=("$f")
done < <(cd "$ROOT" && {
	find scripts -name 'ci-*.sh'
	echo scripts/check-ci-coverage.sh
	echo scripts/just-push.sh
	find tests/ci -maxdepth 1 -name '*.sh'
} | sort -u)
if [[ "${#port_files[@]}" -gt 0 ]]; then
	pass "the portability file list is non-empty (${#port_files[@]} files)"
else
	fail "the portability file list is empty"
fi
for required in scripts/lib/ci-groups.sh scripts/lib/ci-reachable.sh scripts/lib/ci-tools.sh scripts/check-ci-coverage.sh scripts/just-push.sh tests/ci/test-ci-groups.sh; do
	found=0
	for f in "${port_files[@]}"; do
		[[ "$f" == "$required" ]] && found=1
	done
	if [[ "$found" -eq 1 ]]; then pass "portability list holds $required"; else fail "portability list misses $required"; fi
done

# One planted fixture per denylist class: the scan must reject each.
planted_case() {
	local label="$1" text="$2" f
	f="$(mktemp "$SCRATCH/planted.XXXXXX")"
	printf '%s\n' "$text" >"$f"
	if scan_text "$f" >/dev/null; then pass "planted $label is rejected"; else fail "planted $label slipped through the scan"; fi
}
planted_case "associative array" "declare"" -A table"
planted_case "array-slurp builtin" "map""file -t lines < input"
planted_case "array-read builtin" "read""array -t lines < input"
planted_case "lowercase expansion" 'v=${name'",,}"
planted_case "uppercase expansion" 'v=${name'"^^}"
planted_case "negative array subscript" 'last=${items[-'"1]}"
planted_case "namref" "local"" -n ref=name"
planted_case "pipe-ampersand" "cmd |""& tee log"
planted_case "append-both redirect" "cmd &"">> log"
planted_case "co-process keyword" "co""proc worker { :; }"
planted_case "jq abs" "jq 'ab""s'"
planted_case "jq 1.8 zero-arity builtin 1" "jq '.x | to""array'"
planted_case "jq 1.8 zero-arity builtin 2" "jq '.x | tr""im'"
planted_case "jq 1.8 zero-arity builtin 3" "jq '.x | ltr""im'"
planted_case "jq 1.8 zero-arity builtin 4" "jq '.x | rtr""im'"
planted_case "jq 1.8 zero-arity builtin 5" "jq '.x | tobool""ean'"
planted_case "jq trimstr" "jq '.x | trim""str(\"a\")'"
planted_case "jq add/1" "jq 'ad""d(.[].n)'"
planted_case "jq skip/2" "jq '[ski""p(1; .[])]'"
planted_case "jq have_decnum" "jq 'have_dec""num'"
planted_case "jq have_literal_numbers" "jq 'have_literal_""numbers'"
planted_case "jq limit with a negative count" "jq '[lim""it(-1; .[])]'"

for f in "${port_files[@]}"; do
	if hits="$(scan_text "$ROOT/$f")"; then
		fail "$f uses a construct outside bash 3.2 / jq 1.7.1: $hits"
	else
		pass "$f: no bash 3.2 or jq 1.7.1 violations"
	fi
	if /bin/bash -n "$ROOT/$f" 2>/dev/null; then
		pass "$f parses under /bin/bash -n"
	else
		fail "$f does not parse under /bin/bash -n"
	fi
done

# The same denylists over the recipe bodies the plan names; all five must
# exist and each must have been scanned (a missing recipe fails, never skips).
scanned_recipes=""
for recipe in ci-group ci-tests ci-normal push pytest-py313-tests; do
	body="$SCRATCH/body-$recipe.txt"
	if ci_model | jq -e --arg r "$recipe" 'has($r)' >/dev/null 2>&1; then
		pass "recipe $recipe exists in the justfile"
	else
		fail "recipe $recipe is not in the justfile"
		continue
	fi
	if ci_model | jq -r --arg r "$recipe" '.[$r].code[]?' >"$body" && [[ -s "$body" ]]; then
		scanned_recipes="$scanned_recipes $recipe"
		if hits="$(scan_text "$body")"; then
			fail "recipe $recipe uses a construct outside bash 3.2 / jq 1.7.1: $hits"
		else
			pass "recipe $recipe: no bash 3.2 or jq 1.7.1 violations"
		fi
	else
		fail "recipe $recipe has no body to scan"
	fi
done
if [[ "$scanned_recipes" == " ci-group ci-tests ci-normal push pytest-py313-tests" ]]; then
	pass "the denylist scan covered all five recipes"
else
	fail "the denylist scan covered only:$scanned_recipes"
fi

# Suites call the scripts under test as "$BASH" <script>, never directly or
# through whatever `bash` PATH finds.
call_pat="(^|[^\"A-Za-z0-9_\$])(/bin/)?bash[[:space:]]+[^[:space:]]*scripts/(ci-|check-ci-|lib/ci-)"
direct_pat="^[[:space:]]*(\"?\\\$(ROOT|root|ROOT_DIR)\"?/|\\./)?scripts/(ci-|check-ci-)[a-z-]*\\.sh"
suite_hits=""
for f in "$ROOT"/tests/ci/*.sh; do
	h="$(grep -nE -- "$call_pat|$direct_pat" "$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
	if [[ -n "$h" ]]; then suite_hits="$suite_hits$f: $h
"; fi
done
if [[ -z "$suite_hits" ]]; then
	pass "tests/ci suites call scripts through \"\$BASH\" only"
else
	fail "tests/ci suites must call scripts as \"\$BASH\" <script>: $suite_hits"
fi

# `just ci-fast` is the `core` group: the real recipe text runs against a stub
# `ci-group` that records the group it is asked for.
if just --justfile "$ROOT/justfile" --show ci-fast >"$SCRATCH/ci-fast.just" 2>/dev/null; then
	printf '\nci-group $NAME:\n    #!/usr/bin/env bash\n    printf "%%s\\n" "$NAME" >> "$CALLS"\n' >>"$SCRATCH/ci-fast.just"
	: >"$SCRATCH/ci-fast.calls"
	if CALLS="$SCRATCH/ci-fast.calls" just --justfile "$SCRATCH/ci-fast.just" --working-directory "$ROOT" ci-fast >/dev/null 2>&1 &&
		[[ "$(cat "$SCRATCH/ci-fast.calls")" == "core" ]]; then
		pass "ci-fast runs exactly the core group"
	else
		fail "ci-fast must run exactly ci-group core (ran: $(tr '\n' ' ' <"$SCRATCH/ci-fast.calls"))"
	fi
else
	fail "justfile has no ci-fast recipe"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
