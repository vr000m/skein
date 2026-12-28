#!/usr/bin/env bash
# test-tool-pins.sh — ci-tools.env is the one source of every CI tool version.
# Pins that must stay literal (action `with:` inputs, pre-commit revs, the
# justfile UV_PYTHON, the runner) are compared with it; lint is hermetic
# (`uv tool run` at the pinned versions, never a host copy).
#
# Run as `/bin/bash tests/ci/test-tool-pins.sh`. Needs uv and just; a missing
# tool or an unresolvable pin FAILS, never skips.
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
out=""
rc=0

pass() {
	echo "PASS: $1"
	pass_count=$((pass_count + 1))
}

fail() {
	echo "FAIL: $1"
	fail_count=$((fail_count + 1))
}

for tool in just uv jq git; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

# shellcheck source=scripts/lib/ci-tools.sh
. "$ROOT/scripts/lib/ci-tools.sh"

ENVF="$ROOT/ci-tools.env"
WF="$ROOT/.github/workflows/ci.yml"
PRECOMMIT="$ROOT/.pre-commit-config.yaml"

# Key classes. read: a non-test reader exists. mirrored: no reader, one or
# more literal copies, every copy equal to the key. Every key is in exactly
# one class.
CLASS_TABLE='
SKEIN_CI_RUNNER mirrored
SKEIN_CI_PY mirrored
SKEIN_CI_PY_EXTRA read
SKEIN_CI_RUFF read
SKEIN_CI_SHELLCHECK_PY read
SKEIN_CI_SHFMT_PY read
SKEIN_CI_GITLEAKS mirrored
SKEIN_CI_UV mirrored
SKEIN_CI_JUST mirrored
SKEIN_CI_NODE mirrored
SKEIN_CI_PI read
SKEIN_CI_PYYAML read
'

# Action refs that float on major tags, outside the pin policy (AGENTS.md).
FLOATING_ACTIONS='
actions/checkout@v4
astral-sh/setup-uv@v6
extractions/setup-just@v3
actions/setup-node@v4
'

# env_get FILE KEY
env_get() {
	sed -n "s/^$2=//p" "$1" | head -1
}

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

# --- 1. ci-tools.env grammar and classes ---------------------------------

# check_grammar FILE: the $GITHUB_ENV grammar (unquoted KEY=value, no comments).
check_grammar() {
	local bad
	bad="$(grep -vE '^SKEIN_CI_[A-Z0-9_]+=[A-Za-z0-9._-]+$' "$1" || true)"
	[ -z "$bad" ] || {
		echo "bad lines: $bad"
		return 1
	}
}

if out="$(check_grammar "$ENVF")"; then
	pass "ci-tools.env obeys the \$GITHUB_ENV grammar"
else
	fail "ci-tools.env grammar: $out"
fi

printf 'SKEIN_CI_X="quoted"\n' >"$SCRATCH/bad.env"
if check_grammar "$SCRATCH/bad.env" >/dev/null; then
	fail "a quoted value must fail the grammar check"
else
	pass "a quoted value fails the grammar check"
fi

# The loaders enforce the same grammar. Both ci-tools.sh (sourced by every
# recipe that needs a pin) and its `github-env` mode (the ci.yml step that
# appends to $GITHUB_ENV) must refuse a file with any non-pin line, whole: a
# JUST_DRY_RUN=true line would make every nested `just` a no-op exiting 0.
run_capture out rc "$BASH" "$ROOT/scripts/lib/ci-tools.sh" github-env "$ENVF"
if [[ "$rc" -eq 0 && "$out" == "$(cat "$ENVF")" ]]; then
	pass "ci-tools.sh github-env prints the real ci-tools.env unchanged"
else
	fail "ci-tools.sh github-env on the real file: rc $rc, output differs: $out"
fi
PINROOT="$SCRATCH/pinroot"
mkdir -p "$PINROOT/scripts/lib"
cp "$ROOT/scripts/lib/ci-tools.sh" "$PINROOT/scripts/lib/"
# pin_load_case LABEL WANT(ok|refused) LINE: ci-tools.env is the real file plus
# LINE; both loaders must agree.
pin_load_case() {
	local label="$1" want="$2" line="$3" cli_out cli_rc src_out src_rc
	{
		cat "$ENVF"
		printf '%s\n' "$line"
	} >"$PINROOT/ci-tools.env"
	set +e
	cli_out="$("$BASH" "$PINROOT/scripts/lib/ci-tools.sh" github-env "$PINROOT/ci-tools.env" 2>/dev/null)"
	cli_rc=$?
	src_out="$(env -u JUST_DRY_RUN -u SKEIN_CI_EXTRA "$BASH" -c '. "$1" || exit 7; printf "%s|%s" "${JUST_DRY_RUN-unset}" "${SKEIN_CI_PI-unset}"' _ "$PINROOT/scripts/lib/ci-tools.sh" 2>/dev/null)"
	src_rc=$?
	set -e
	if [[ "$want" == ok ]]; then
		if [[ "$cli_rc" -eq 0 && "$cli_out" == "$(cat "$PINROOT/ci-tools.env")" && "$src_rc" -eq 0 && "$src_out" == "unset|$(env_get "$ENVF" SKEIN_CI_PI)" ]]; then
			pass "pin loaders accept $label"
		else
			fail "pin loaders on $label: github-env rc $cli_rc, source rc $src_rc ($src_out)"
		fi
	elif [[ "$cli_rc" -ne 0 && -z "$cli_out" && "$src_rc" -ne 0 && "$src_out" != *"|"* ]]; then
		pass "pin loaders refuse $label (github-env prints nothing, sourcing fails)"
	else
		fail "pin loaders on $label: github-env rc $cli_rc out [$cli_out], source rc $src_rc out [$src_out]"
	fi
}
pin_load_case "an extra SKEIN_CI_ pin" ok "SKEIN_CI_EXTRA=1.2.3"
pin_load_case "a JUST_DRY_RUN=true line" refused "JUST_DRY_RUN=true"
pin_load_case "an export-prefixed pin" refused "export SKEIN_CI_EXTRA=1"
pin_load_case "a quoted value" refused 'SKEIN_CI_EXTRA="1"'
pin_load_case "a value with a command substitution" refused "SKEIN_CI_EXTRA=\$(touch $PINROOT/ran)"
if [[ -e "$PINROOT/ran" ]]; then
	fail "a command substitution in ci-tools.env ran while loading"
else
	pass "a command substitution in ci-tools.env never runs while loading"
fi
pin_load_case "a lowercase key" refused "SKEIN_CI_extra=1"
pin_load_case "an empty value" refused "SKEIN_CI_EXTRA="
pin_load_case "a comment line" refused "# note"
pin_load_case "a blank line" refused ""
# A repeated key: the loaders would export the last copy while env_get (and so
# the pre-commit parity check below) reads the first, so lint and pre-commit
# could run different versions. Refused whatever the second value.
pin_load_case "a repeated key with a different value" refused "SKEIN_CI_RUFF=9.9.9"
pin_load_case "a repeated key with the same value" refused "SKEIN_CI_PI=$(env_get "$ENVF" SKEIN_CI_PI)"
n_keys="$(sed -n 's/^\(SKEIN_CI_[A-Z0-9_]*\)=.*/\1/p' "$ENVF" | wc -l | tr -d ' ')"
n_unique="$(sed -n 's/^\(SKEIN_CI_[A-Z0-9_]*\)=.*/\1/p' "$ENVF" | sort -u | wc -l | tr -d ' ')"
if [[ "$n_keys" -eq "$n_unique" ]]; then
	pass "the real ci-tools.env names each key once"
else
	fail "ci-tools.env repeats a key ($n_keys keys, $n_unique distinct)"
fi

# check_classes ENVFILE: every key is in the table exactly once and every
# table row names a key in the file.
check_classes() {
	local envf="$1" key class n problems=""
	while read -r key; do
		[ -n "$key" ] || continue
		n="$(printf '%s\n' "$CLASS_TABLE" | awk -v k="$key" '$1 == k' | wc -l | tr -d ' ')"
		[ "$n" = 1 ] || problems="$problems $key(in $n classes)"
	done <<EOF
$(sed -n 's/^\(SKEIN_CI_[A-Z0-9_]*\)=.*/\1/p' "$envf")
EOF
	while read -r key class; do
		[ -n "$key" ] || continue
		grep -q "^$key=" "$envf" || problems="$problems $key(no such key)"
		case "$class" in read | mirrored) ;; *) problems="$problems $key(bad class $class)" ;; esac
	done <<EOF
$CLASS_TABLE
EOF
	[ -z "$problems" ] || {
		echo "$problems"
		return 1
	}
}

if out="$(check_classes "$ENVF")"; then
	pass "every ci-tools.env key is in exactly one class"
else
	fail "key classes:$out"
fi

{
	cat "$ENVF"
	echo "SKEIN_CI_UNUSED=1.0"
} >"$SCRATCH/extra.env"
if check_classes "$SCRATCH/extra.env" >/dev/null; then
	fail "an unclassified key must fail the one-class rule"
else
	pass "an unclassified key fails the one-class rule"
fi

# A reader is a non-comment line naming the key in the justfile, a helper or the
# workflow; a comment that mentions a key does not read it. Read keys must have
# one; mirrored keys (literal copies only) must have none.
# check_readers FILE...: reports "missing:<key>" and "unexpected:<key>".
check_readers() {
	local key class problems="" f body
	body="$(for f in "$@"; do grep -v '^[[:space:]]*#' "$f" 2>/dev/null || true; done)"
	while read -r key class; do
		[ -n "$key" ] || continue
		if printf '%s\n' "$body" | grep -qE "$key([^A-Z0-9_]|\$)"; then
			[ "$class" = read ] || problems="$problems unexpected:$key"
		else
			[ "$class" = mirrored ] || problems="$problems missing:$key"
		fi
	done <<EOF
$CLASS_TABLE
EOF
	[ -z "$problems" ] || {
		echo "$problems"
		return 1
	}
}

READER_FILES=("$ROOT/justfile" "$ROOT/scripts/lib/ci-tools.sh" "$ROOT/scripts/lib/ci-groups.sh" "$WF")
if out="$(check_readers "${READER_FILES[@]}")"; then
	pass "every read key has a non-comment reader and no mirrored key has one"
else
	fail "key readers:$out"
fi

# Negative fixtures run through check_readers itself: turning every line that
# names SKEIN_CI_RUFF into a comment leaves it without a reader.
sed -E 's/^(.*SKEIN_CI_RUFF.*)$/# \1/' "$ROOT/scripts/lib/ci-tools.sh" >"$SCRATCH/tools-ruff-commented.sh"
if cmp -s "$ROOT/scripts/lib/ci-tools.sh" "$SCRATCH/tools-ruff-commented.sh"; then
	fail "the commented-out reader fixture did not change ci-tools.sh"
elif out="$(check_readers "$ROOT/justfile" "$SCRATCH/tools-ruff-commented.sh" "$ROOT/scripts/lib/ci-groups.sh" "$WF")"; then
	fail "a read key whose only mentions are comments must fail"
else
	case "$out" in *"missing:SKEIN_CI_RUFF"*) pass "a read key mentioned only in comments has no reader" ;; *) fail "wrong failure for a comment-only reader: $out" ;; esac
fi
{
	cat "$ROOT/justfile"
	echo '    echo "$SKEIN_CI_NODE"'
} >"$SCRATCH/justfile-reads-mirrored"
if out="$(check_readers "$SCRATCH/justfile-reads-mirrored" "$ROOT/scripts/lib/ci-tools.sh" "$ROOT/scripts/lib/ci-groups.sh" "$WF")"; then
	fail "a mirrored key with a reader must fail"
else
	case "$out" in *"unexpected:SKEIN_CI_NODE"*) pass "a mirrored key with a reader fails" ;; *) fail "wrong failure for a mirrored key with a reader: $out" ;; esac
fi

# --- 2. literal copies equal the keys ------------------------------------

# check_workflow_literals WF ENVFILE: runner, uv, just, node and python-version
# literals in the workflow equal the keys. Prints mismatches; fails on any, or
# when a mirrored key that must have a literal has none.
check_workflow_literals() {
	local wf="$1" envf="$2"
	ci_pyyaml_python - "$wf" "$(env_get "$envf" SKEIN_CI_RUNNER)" "$(env_get "$envf" SKEIN_CI_UV)" \
		"$(env_get "$envf" SKEIN_CI_JUST)" "$(env_get "$envf" SKEIN_CI_NODE)" \
		"$(env_get "$envf" SKEIN_CI_PY)" "$(env_get "$envf" SKEIN_CI_PY_EXTRA)" <<'PY'
import sys, yaml

wf, runner, uv, just, node, py, extra = sys.argv[1:8]
doc = yaml.safe_load(open(wf))
problems = []
seen = {"runner": 0, "uv": 0, "just": 0, "node": 0}
for name, job in doc["jobs"].items():
    ro = job.get("runs-on")
    if ro is not None:
        seen["runner"] += 1
        if ro != runner:
            problems.append(f"{name}: runs-on {ro!r} != {runner!r}")
    for step in job.get("steps", []):
        uses = step.get("uses", "")
        w = step.get("with", {}) or {}
        if uses.startswith("astral-sh/setup-uv@"):
            seen["uv"] += 1
            if "version" not in w:
                problems.append(f"{name}: setup-uv step has no version input (the action would install its default)")
            elif str(w["version"]) != uv:
                problems.append(f"{name}: setup-uv version {w['version']!r} != {uv!r}")
            if "python-version" in w:
                want = extra if "py313" in name else py
                if str(w["python-version"]) != want:
                    problems.append(f"{name}: python-version {w['python-version']!r} != {want!r}")
        elif uses.startswith("extractions/setup-just@"):
            seen["just"] += 1
            if str(w.get("just-version")) != just:
                problems.append(f"{name}: just-version {w.get('just-version')!r} != {just!r}")
        elif uses.startswith("actions/setup-node@"):
            seen["node"] += 1
            if str(w.get("node-version")) != node:
                problems.append(f"{name}: node-version {w.get('node-version')!r} != {node!r}")
for k, n in seen.items():
    if n == 0:
        problems.append(f"no {k} literal in the workflow")
print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
}

if out="$(check_workflow_literals "$WF" "$ENVF")"; then
	pass "runner, uv, just, node and python-version literals equal ci-tools.env"
else
	fail "workflow literals: $out"
fi

# A setup-uv step with no version input is counted and fails; a drifted one fails.
awk '/astral-sh\/setup-uv@/ {print; getline; print; getline; if ($0 ~ /version:/) next} 1' "$WF" >"$SCRATCH/uv-noversion.yml"
if cmp -s "$WF" "$SCRATCH/uv-noversion.yml"; then
	fail "the setup-uv negative fixture did not change the workflow"
elif out="$(check_workflow_literals "$SCRATCH/uv-noversion.yml" "$ENVF")"; then
	fail "a setup-uv step without a version input must fail"
else
	case "$out" in *"setup-uv step has no version input"*) pass "a setup-uv step without a version input fails" ;; *) fail "wrong failure for a missing setup-uv version: $out" ;; esac
fi
sed 's/version: "0.13.11"/version: "0.0.1"/' "$WF" >"$SCRATCH/uv-drift.yml"
if out="$(check_workflow_literals "$SCRATCH/uv-drift.yml" "$ENVF")"; then
	fail "a drifted setup-uv version literal must fail"
else
	case "$out" in *"setup-uv version"*) pass "a drifted setup-uv version literal fails" ;; *) fail "wrong failure for a drifted setup-uv version: $out" ;; esac
fi

# Two runs-on literals, one differing.
sed 's/^    runs-on: ubuntu-24.04$/&/' "$WF" >"$SCRATCH/two-runs.yml"
python3 - "$SCRATCH/two-runs.yml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
i = s.rindex("runs-on: ubuntu-24.04")
open(p, "w").write(s[:i] + "runs-on: ubuntu-22.04" + s[i + len("runs-on: ubuntu-24.04"):])
PY
if out="$(check_workflow_literals "$SCRATCH/two-runs.yml" "$ENVF")"; then
	fail "a differing second runs-on literal must fail"
else
	case "$out" in *"runs-on"*) pass "a differing second runs-on literal fails" ;; *) fail "wrong failure for a differing runs-on: $out" ;; esac
fi

sed 's/node-version: "22.23.5"/node-version: "21.0.0"/' "$WF" >"$SCRATCH/node-drift.yml"
if check_workflow_literals "$SCRATCH/node-drift.yml" "$ENVF" >/dev/null; then
	fail "a drifted node-version literal must fail"
else
	pass "a drifted node-version literal fails"
fi

# Pre-commit pins.
check_precommit() {
	local pc="$1" envf="$2"
	ci_pyyaml_python - "$pc" "$(env_get "$envf" SKEIN_CI_RUFF)" "$(env_get "$envf" SKEIN_CI_SHELLCHECK_PY)" \
		"$(env_get "$envf" SKEIN_CI_SHFMT_PY)" "$(env_get "$envf" SKEIN_CI_GITLEAKS)" <<'PY'
import sys, yaml

pc, ruff, shellcheck, shfmt, gitleaks = sys.argv[1:6]
doc = yaml.safe_load(open(pc))
problems = []
repos = {r["repo"]: r for r in doc["repos"]}
r = repos.get("https://github.com/astral-sh/ruff-pre-commit")
if not r or r["rev"] != "v" + ruff:
    problems.append(f"ruff-pre-commit rev {r and r['rev']!r} != v{ruff}")
s = repos.get("https://github.com/shellcheck-py/shellcheck-py")
if not s or s["rev"] != "v" + shellcheck:
    problems.append(f"shellcheck-py rev {s and s['rev']!r} != v{shellcheck}")
g = repos.get("https://github.com/gitleaks/gitleaks")
if not g or g["rev"] != "v" + gitleaks:
    problems.append(f"gitleaks rev {g and g['rev']!r} != v{gitleaks}")
elif [h["id"] for h in g.get("hooks", [])] != ["gitleaks"]:
    problems.append("the gitleaks repo does not run exactly the gitleaks hook")
loc = repos.get("local")
hook = None
for h in (loc or {}).get("hooks", []):
    if h["id"] == "shfmt":
        hook = h
if hook is None:
    problems.append("no local shfmt hook")
else:
    want = f"uv tool run --from shfmt-py=={shfmt} shfmt"
    if hook.get("entry") != want:
        problems.append(f"shfmt entry {hook.get('entry')!r} != {want!r}")
    if hook.get("language") != "system":
        problems.append("shfmt hook language is not system")
    if hook.get("types") != ["shell"]:
        problems.append("shfmt hook types is not [shell]")
    if hook.get("args") != ["--write"]:
        problems.append("shfmt hook args is not [--write]")
    if s and hook.get("files") != s["hooks"][0].get("files"):
        problems.append("shfmt hook files differs from the shellcheck hook files")
if repos.get("https://github.com/scop/pre-commit-shfmt"):
    problems.append("the scop shfmt hook repo is still present")
print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
}

if out="$(check_precommit "$PRECOMMIT" "$ENVF")"; then
	pass "pre-commit revs, shfmt entry, args, types and files equal ci-tools.env and the shellcheck hook"
else
	fail "pre-commit pins: $out"
fi

sed 's/rev: v0.16.6/rev: v0.0.1/' "$PRECOMMIT" >"$SCRATCH/pc-drift.yaml"
if check_precommit "$SCRATCH/pc-drift.yaml" "$ENVF" >/dev/null; then
	fail "a drifted ruff rev must fail"
else
	pass "a drifted ruff rev fails"
fi

sed 's/rev: v8.30.1/rev: v0.0.1/' "$PRECOMMIT" >"$SCRATCH/pc-gl-drift.yaml"
if check_precommit "$SCRATCH/pc-gl-drift.yaml" "$ENVF" >/dev/null; then
	fail "a drifted gitleaks rev must fail"
else
	pass "a drifted gitleaks rev fails"
fi

sed 's/shfmt-py==4.2.0/shfmt-py==3.12.0.2/' "$PRECOMMIT" >"$SCRATCH/pc-entry-drift.yaml"
if check_precommit "$SCRATCH/pc-entry-drift.yaml" "$ENVF" >/dev/null; then
	fail "a drifted shfmt entry pin must fail"
else
	pass "a drifted shfmt entry pin fails"
fi

# The hook's files regex selects the same files as the lint-scripts list.
hook_files_vs_list() {
	ci_pyyaml_python - "$1" "$2" "$ROOT" "$3" <<'PY'
import glob, os, re, subprocess, sys, yaml

pc, jf, root, hook_id = sys.argv[1:5]
doc = yaml.safe_load(open(pc))
rx = [h for r in doc["repos"] for h in r["hooks"] if h["id"] == hook_id][0]["files"]
tracked = subprocess.check_output(["git", "ls-files", "*.sh"], cwd=root, text=True).split()
by_regex = {f for f in tracked if re.search(rx, f)}
m = re.search(r"^    files=\((.*)\)$", open(jf).read(), re.M)
pats = m.group(1).split()
os.chdir(root)
by_list = {f for p in pats for f in glob.glob(p)} & set(tracked)
print("same" if by_regex == by_list and by_list else f"regex-only={sorted(by_regex - by_list)} list-only={sorted(by_list - by_regex)}")
PY
}

for hid in shellcheck shfmt; do
	sel="$(hook_files_vs_list "$PRECOMMIT" "$ROOT/justfile" "$hid")"
	if [ "$sel" = same ]; then
		pass "the $hid hook files regex and the lint-scripts list select the same tracked files"
	else
		fail "$hid hook regex vs lint-scripts list: $sel"
	fi
done

# A list or regex that selects a different set is reported, both ways.
sed 's# tests/\*/\*\.sh)#)#' "$ROOT/justfile" >"$SCRATCH/jf-short"
sel="$(hook_files_vs_list "$PRECOMMIT" "$SCRATCH/jf-short" shfmt)"
case "$sel" in
*"regex-only=['tests/"*) pass "a lint-scripts list missing tests/*/*.sh is reported as regex-only" ;;
*) fail "a shortened lint-scripts list was not reported: $sel" ;;
esac
sed -E 's#\|tests/\[\^/\]\+/\[\^/\]\+\\\.sh\)\$#)$#' "$PRECOMMIT" >"$SCRATCH/pc-short.yaml"
sel="$(hook_files_vs_list "$SCRATCH/pc-short.yaml" "$ROOT/justfile" shfmt)"
case "$sel" in
*"list-only=['tests/"*) pass "a hook regex missing tests/ is reported as list-only" ;;
*) fail "a shortened hook regex was not reported: $sel" ;;
esac
sed '/id: shfmt/,$ s#files: ^(scripts/#files: ^(bin/#' "$PRECOMMIT" >"$SCRATCH/pc-files-drift.yaml"
if check_precommit "$SCRATCH/pc-files-drift.yaml" "$ENVF" >/dev/null; then
	fail "a shfmt hook files regex that differs from shellcheck's must fail"
else
	pass "a shfmt hook files regex that differs from shellcheck's fails"
fi

# The shfmt hook entry rejects a misformatted file with the real pinned shfmt.
printf 'if true;then\necho  hi\nfi\n' >"$SCRATCH/misformatted.sh"
entry="$(
	ci_pyyaml_python - "$PRECOMMIT" <<'PY'
import sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
for r in doc["repos"]:
    for h in r["hooks"]:
        if h["id"] == "shfmt":
            print(h["entry"])
PY
)"
# shellcheck disable=SC2086  # the entry is a command line, word-split on purpose
run_capture out rc $entry -d "$SCRATCH/misformatted.sh"
if [ "$rc" != 0 ]; then
	pass "the shfmt hook entry fails on a misformatted file"
else
	fail "the shfmt hook entry accepted a misformatted file: $out"
fi

# The hook's own args (--write) rewrite the file, which is what makes
# pre-commit fail the hook: the entry is not a no-op.
cp "$SCRATCH/misformatted.sh" "$SCRATCH/rewritten.sh"
hook_args="$(
	ci_pyyaml_python - "$PRECOMMIT" <<'PY'
import sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
for r in doc["repos"]:
    for h in r["hooks"]:
        if h["id"] == "shfmt":
            print(" ".join(h["args"]))
PY
)"
# shellcheck disable=SC2086  # the entry and args are command lines, word-split on purpose
run_capture out rc $entry $hook_args "$SCRATCH/rewritten.sh"
if ! cmp -s "$SCRATCH/misformatted.sh" "$SCRATCH/rewritten.sh"; then
	pass "the shfmt hook entry with its own args reformats a misformatted file"
else
	fail "the shfmt hook entry left a misformatted file unchanged ($rc): $out"
fi

# --- 3. justfile UV_PYTHON ----------------------------------------------

py_pin="$(env_get "$ENVF" SKEIN_CI_PY)"
uvline="$(grep -E '^export UV_PYTHON' "$ROOT/justfile" || true)"
if [ "$uvline" = "export UV_PYTHON := env(\"UV_PYTHON\", \"$py_pin\")" ]; then
	pass "the justfile UV_PYTHON line is the env() form and its literal equals SKEIN_CI_PY"
else
	fail "justfile UV_PYTHON line is '$uvline'"
fi

# ruff_target_ok RUFF_TOML PY: ruff.toml's target-version is py<PY without the dot>.
ruff_target_ok() {
	[ "$(sed -n 's/^target-version = "\(.*\)"$/\1/p' "$1")" = "py$(printf '%s' "$2" | tr -d .)" ]
}
if ruff_target_ok "$ROOT/ruff.toml" "$py_pin"; then
	pass "ruff.toml target-version follows SKEIN_CI_PY ($py_pin)"
else
	fail "ruff.toml target-version is not py${py_pin//./} (SKEIN_CI_PY)"
fi
sed 's/^target-version = .*/target-version = "py311"/' "$ROOT/ruff.toml" >"$SCRATCH/ruff-drift.toml"
if ruff_target_ok "$SCRATCH/ruff-drift.toml" "$py_pin"; then
	fail "a ruff.toml target-version that differs from SKEIN_CI_PY was accepted"
else
	pass "a ruff.toml target-version that differs from SKEIN_CI_PY fails"
fi

mkdir -p "$SCRATCH/prec"
{
	printf '%s\n' "$uvline"
	printf 'show:\n    @printf "%%s" "$UV_PYTHON"\n\nouter:\n    @just show\n'
} >"$SCRATCH/prec/justfile"
run_capture out rc just --justfile "$SCRATCH/prec/justfile" --working-directory "$SCRATCH/prec" outer
if [ "$out" = "$py_pin" ]; then
	pass "with no UV_PYTHON set the nested recipe sees the pin"
else
	fail "default UV_PYTHON was '$out'"
fi
extra_pin="$(env_get "$ENVF" SKEIN_CI_PY_EXTRA)"
run_capture out rc env UV_PYTHON="$extra_pin" just --justfile "$SCRATCH/prec/justfile" --working-directory "$SCRATCH/prec" outer
if [ "$out" = "$extra_pin" ]; then
	pass "an inherited UV_PYTHON wins in a nested just call"
else
	fail "inherited UV_PYTHON gave '$out'"
fi

# The py313 group and recipe names follow the extra pin.
want_name="py$(printf '%s' "$extra_pin" | tr -d .)"
if ci_group_exists_probe="$(bash -c ". '$ROOT/scripts/lib/ci-groups.sh'; ci_group_exists '$want_name' && ci_group_extra '$want_name' && echo ok")" &&
	[ "$ci_group_exists_probe" = ok ] &&
	just --dump --dump-format json | jq -e --arg r "pytest-$want_name-tests" '.recipes[$r]' >/dev/null; then
	pass "the extra group and its recipe are named from SKEIN_CI_PY_EXTRA ($want_name)"
else
	fail "group/recipe names do not match py plus SKEIN_CI_PY_EXTRA ($want_name)"
fi

# --- 4. no drifted version literal in docs/config ------------------------

# scan_drift DIR: AGENTS.md, README.md and ruff.toml in DIR carry no
# ruff / shellcheck-py / shfmt-py version literal that differs from its key.
scan_drift() {
	local dir="$1" key v pat f hit drift=""
	for key in RUFF SHELLCHECK_PY SHFMT_PY; do
		v="$(env_get "$ENVF" "SKEIN_CI_$key")"
		case "$key" in
		RUFF) pat='ruff[ =v]*[0-9]+\.[0-9]+\.[0-9]+' ;;
		SHELLCHECK_PY) pat='shellcheck-py[ =v]*[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' ;;
		SHFMT_PY) pat='shfmt-py[ =v]*[0-9]+\.[0-9]+\.[0-9]+' ;;
		esac
		for f in AGENTS.md README.md ruff.toml; do
			while IFS= read -r hit; do
				[ -n "$hit" ] || continue
				# the whole trailing version token, so 10.16.6 is not accepted for 0.16.6
				[ "${hit##*[!0-9.]}" = "$v" ] || drift="$drift $f:$hit"
			done <<EOF
$(grep -oE "$pat" "$dir/$f" || true)
EOF
		done
	done
	[ -z "$drift" ] || {
		echo "$drift"
		return 1
	}
}

if out="$(scan_drift "$ROOT")"; then
	pass "no AGENTS.md, README.md or ruff.toml version literal differs from ci-tools.env"
else
	fail "drifted literals:$out"
fi

# A planted literal in each file fails naming that file; an equal one passes.
for f in AGENTS.md README.md ruff.toml; do
	mkdir -p "$SCRATCH/drift-$f"
	for g in AGENTS.md README.md ruff.toml; do : >"$SCRATCH/drift-$f/$g"; done
	printf 'lint uses ruff 0.1.2 and shfmt-py==3.0.0 and shellcheck-py 0.0.1.1 here\n' >"$SCRATCH/drift-$f/$f"
	if out="$(scan_drift "$SCRATCH/drift-$f")"; then
		fail "a planted drifted literal in $f went unnoticed"
	else
		case "$out" in
		*"$f:ruff 0.1.2"*"$f:shellcheck-py 0.0.1.1"*"$f:shfmt-py==3.0.0"*) pass "planted drifted ruff, shellcheck-py and shfmt-py literals in $f fail" ;;
		*) fail "planted drift in $f reported wrongly: $out" ;;
		esac
	fi
done
mkdir -p "$SCRATCH/drift-prefix"
for g in AGENTS.md README.md ruff.toml; do : >"$SCRATCH/drift-prefix/$g"; done
printf 'ruff 1%s\n' "$(env_get "$ENVF" SKEIN_CI_RUFF)" >"$SCRATCH/drift-prefix/AGENTS.md"
if scan_drift "$SCRATCH/drift-prefix" >/dev/null; then
	fail "a literal that only ends with the pinned version (1${SKEIN_CI_RUFF}) was accepted as equal"
else
	pass "a literal that only ends with the pinned version is drift"
fi
mkdir -p "$SCRATCH/drift-ok"
for g in AGENTS.md README.md ruff.toml; do : >"$SCRATCH/drift-ok/$g"; done
printf 'ruff %s and shfmt-py==%s\n' "$(env_get "$ENVF" SKEIN_CI_RUFF)" "$(env_get "$ENVF" SKEIN_CI_SHFMT_PY)" >"$SCRATCH/drift-ok/AGENTS.md"
if scan_drift "$SCRATCH/drift-ok" >/dev/null; then
	pass "a literal equal to its ci-tools.env key is not drift"
else
	fail "an equal literal was flagged as drift"
fi

# --- 5. workflow installs only pinned tools ------------------------------

check_installs() {
	ci_pyyaml_python - "$1" <<'PY'
import re, sys, yaml

doc = yaml.safe_load(open(sys.argv[1]))
allow = {"git", "gh", "jq", "bash"}
problems = []
for jname, job in doc["jobs"].items():
    for step in job.get("steps", []):
        run = step.get("run")
        if not run:
            continue
        if "${{" in run:
            problems.append(f"{jname}: expression in run: {run!r}")
        text = run.replace("\\\n", " ")
        for line in text.splitlines():
            m = re.search(r"\b(pip3? install|uv tool install|npm (?:install|i)\b|apt-get install|apt install)(.*)", line)
            if m:
                rest = m.group(2)
                toks = [t for t in rest.split() if not t.startswith("-")]
                pinned = re.search(r"==|@(?:\$\{SKEIN_CI_[A-Z_]+|v?\d)", rest)
                if not pinned and not (toks and all(t in allow for t in toks)):
                    problems.append(f"{jname}: unpinned install: {line.strip()}")
            if re.search(r"\b(curl|wget)\b", line) and re.search(r"-o\b|-O\b|>\s*\S|/usr/local/bin", line):
                if not re.search(r"v?\d+\.\d+\.\d+", line):
                    problems.append(f"{jname}: unversioned download: {line.strip()}")
print("\n".join(problems))
sys.exit(1 if problems else 0)
PY
}

if out="$(check_installs "$WF")"; then
	pass "the workflow installs only pinned tools"
else
	fail "workflow installs: $out"
fi

cat >"$SCRATCH/unpinned.yml" <<'EOF'
name: x
on: push
jobs:
  a:
    runs-on: ubuntu-24.04
    steps:
      - run: uv tool install ruff
      - run: sudo apt-get install -y shellcheck
EOF
if out="$(check_installs "$SCRATCH/unpinned.yml")"; then
	fail "unpinned installs must fail"
else
	case "$out" in *"uv tool install ruff"*"apt-get install"*) pass "unpinned uv tool and apt installs fail" ;; *) fail "wrong failure: $out" ;; esac
fi

# Floating action refs are exactly the table (outside the pin policy).
refs="$(grep -oE 'uses: [^ ]+' "$WF" | sed 's/uses: //' | sort -u)"
want_refs="$(printf '%s\n' "$FLOATING_ACTIONS" | sed '/^$/d' | sort -u)"
if [ "$refs" = "$want_refs" ]; then
	pass "the workflow's action refs are exactly the floating-actions table"
else
	fail "action refs differ from the table: $refs"
fi

# --- 6. hermetic lint -----------------------------------------------------

# mk_lint_tree DIR [ENVFILE]: a scratch root with the real justfile, the pin
# file, the helper, a clean Python file and a clean shell script.
mk_lint_tree() {
	local d="$1" envf="${2:-$ROOT/ci-tools.env}"
	mkdir -p "$d/scripts/lib" "$d/tests/x" "$d/plugins/skein/skills/review-gauntlet/lib" \
		"$d/plugins/skein/skills/review-gauntlet/steps" "$d/plugins/skein-codex/skills/review-gauntlet/steps" \
		"$d/plugins/skein/skills/release/lib" "$d/plugins/skein/skills/fan-out" "$d/plugins/skein-codex/skills/fan-out"
	for f in plugins/skein/skills/review-gauntlet/steps/ok.sh plugins/skein-codex/skills/review-gauntlet/steps/ok.sh \
		plugins/skein/skills/review-gauntlet/lib/ok.sh plugins/skein/skills/release/lib/ok.sh \
		plugins/skein/skills/fan-out/fan-out.sh plugins/skein-codex/skills/fan-out/fan-out.sh; do
		printf '#!/usr/bin/env bash\necho ok\n' >"$d/$f"
	done
	cp "$ROOT/justfile" "$d/justfile"
	cp "$envf" "$d/ci-tools.env"
	cp "$ROOT/scripts/lib/ci-tools.sh" "$d/scripts/lib/ci-tools.sh"
	cp "$ROOT/scripts/lib/ci-groups.sh" "$d/scripts/lib/ci-groups.sh"
	cp "$ROOT/scripts/lint-temp-paths.sh" "$d/scripts/lint-temp-paths.sh"
	cp "$ROOT/ruff.toml" "$d/ruff.toml"
	printf 'x = 1\n' >"$d/ok.py"
	printf '#!/usr/bin/env bash\necho ok\n' >"$d/tests/x/ok.sh"
	printf '#!/usr/bin/env bash\necho ok\n' >"$d/scripts/ok.sh"
	printf '#!/usr/bin/env bash\necho ok\n' >"$d/scripts/lib/ok.sh"
}

mk_lint_tree "$SCRATCH/lint1"
run_capture out rc just --justfile "$SCRATCH/lint1/justfile" --working-directory "$SCRATCH/lint1" lint-python lint-scripts
if [ "$rc" = 0 ]; then
	pass "lint-python and lint-scripts pass on a clean scratch tree under the pinned tools"
else
	fail "pinned lint on a clean tree failed ($rc): $out"
fi

# Fake failing ruff, shellcheck and shfmt first on PATH change nothing.
mkdir -p "$SCRATCH/fakebin"
for t in ruff shellcheck shfmt; do
	printf '#!/bin/sh\necho "fake %s ran" >&2\nexit 1\n' "$t" >"$SCRATCH/fakebin/$t"
	chmod +x "$SCRATCH/fakebin/$t"
done
run_capture out rc env PATH="$SCRATCH/fakebin:$PATH" just --justfile "$SCRATCH/lint1/justfile" --working-directory "$SCRATCH/lint1" lint-python lint-scripts
if [ "$rc" = 0 ]; then
	pass "fake host ruff, shellcheck and shfmt on PATH do not change lint"
else
	fail "a fake host tool changed lint ($rc): $out"
fi

# An exported conflicting pin does not change the pinned run.
run_capture out rc env SKEIN_CI_RUFF=0.0.0.bogus just --justfile "$SCRATCH/lint1/justfile" --working-directory "$SCRATCH/lint1" lint-python
if [ "$rc" = 0 ]; then
	pass "an exported conflicting SKEIN_CI_RUFF does not change the pinned run"
else
	fail "an exported SKEIN_CI_RUFF changed lint ($rc): $out"
fi

# A real finding still fails (the pinned tools are not a no-op).
mk_lint_tree "$SCRATCH/lint2"
printf 'import os\n' >"$SCRATCH/lint2/bad.py"
run_capture out rc just --justfile "$SCRATCH/lint2/justfile" --working-directory "$SCRATCH/lint2" lint-python
if [ "$rc" != 0 ]; then
	pass "lint-python fails on an unused import"
else
	fail "lint-python accepted an unused import"
fi
printf '#!/usr/bin/env bash\nif true;then\necho  hi\nfi\n' >"$SCRATCH/lint2/tests/x/bad.sh"
run_capture out rc just --justfile "$SCRATCH/lint2/justfile" --working-directory "$SCRATCH/lint2" lint-scripts
if [ "$rc" != 0 ]; then
	pass "lint-scripts fails on a misformatted script"
else
	fail "lint-scripts accepted a misformatted script"
fi

# A bogus pin with uv offline fails naming the pin.
sed 's/^SKEIN_CI_RUFF=.*/SKEIN_CI_RUFF=0.0.0.bogus/' "$ENVF" >"$SCRATCH/bogus.env"
mk_lint_tree "$SCRATCH/lint3" "$SCRATCH/bogus.env"
run_capture out rc env UV_OFFLINE=1 just --justfile "$SCRATCH/lint3/justfile" --working-directory "$SCRATCH/lint3" lint-python
case "$out" in
*"ruff==0.0.0.bogus"*)
	if [ "$rc" != 0 ]; then
		pass "a bogus pin with uv offline fails naming the pin"
	else
		fail "bogus pin exited 0"
	fi
	;;
*) fail "bogus pin failure did not name the pin ($rc): $out" ;;
esac

# The probe message names the package pin and its ci-tools.env key for every
# pinned lint tool; shellcheck and shfmt go through lint-scripts.
for spec in SKEIN_CI_SHELLCHECK_PY:shellcheck-py SKEIN_CI_SHFMT_PY:shfmt-py; do
	key="${spec%%:*}"
	pkg="${spec#*:}"
	sed "s/^$key=.*/$key=0.0.0.bogus/" "$ENVF" >"$SCRATCH/bogus-$key.env"
	mk_lint_tree "$SCRATCH/lint-$key" "$SCRATCH/bogus-$key.env"
	run_capture out rc env UV_OFFLINE=1 just --justfile "$SCRATCH/lint-$key/justfile" --working-directory "$SCRATCH/lint-$key" lint-scripts
	case "$out" in
	*"cannot run pinned $pkg==0.0.0.bogus ($key in ci-tools.env)"*)
		if [ "$rc" != 0 ]; then
			pass "an unresolvable $pkg pin fails naming the pin and $key"
		else
			fail "bogus $pkg pin exited 0"
		fi
		;;
	*) fail "bogus $pkg pin failure did not name pin and key ($rc): $out" ;;
	esac
done

run_capture out rc env UV_OFFLINE=1 bash -c ". '$SCRATCH/lint3/scripts/lib/ci-tools.sh'; ci_ruff --version"
case "$out" in
*"cannot run pinned ruff==0.0.0.bogus (SKEIN_CI_RUFF in ci-tools.env)"*) pass "ci_pinned_tool prints the package pin and the ci-tools.env key" ;;
*) fail "ci_pinned_tool probe message format changed: $out" ;;
esac

# ci_pyyaml_python runs a Python with exactly the pinned PyYAML.
yv="$(ci_pyyaml_python -c 'import yaml; print(yaml.__version__)' 2>&1 || true)"
if [ "$yv" = "$(env_get "$ENVF" SKEIN_CI_PYYAML)" ]; then
	pass "ci_pyyaml_python provides the pinned PyYAML"
else
	fail "ci_pyyaml_python gave PyYAML '$yv', want $(env_get "$ENVF" SKEIN_CI_PYYAML)"
fi
if (SKEIN_CI_PYYAML='' ci_pyyaml_python -c 'pass') >/dev/null 2>&1; then
	fail "ci_pyyaml_python must fail when the PyYAML pin is unset"
else
	pass "ci_pyyaml_python fails when the PyYAML pin is unset"
fi

# A stubbed uv that fails makes lint fail, not skip.
mkdir -p "$SCRATCH/stubbin"
printf '#!/bin/sh\nexit 1\n' >"$SCRATCH/stubbin/uv"
chmod +x "$SCRATCH/stubbin/uv"
run_capture out rc env PATH="$SCRATCH/stubbin:$PATH" just --justfile "$SCRATCH/lint1/justfile" --working-directory "$SCRATCH/lint1" lint-python
if [ "$rc" != 0 ]; then
	pass "a failing uv makes lint-python fail rather than skip"
else
	fail "a failing uv stub let lint-python pass"
fi

# --- 7. dotenv still reaches a recipe ------------------------------------

if grep -q '^set dotenv-load := true$' "$ROOT/justfile"; then
	pass "the justfile keeps dotenv-load"
else
	fail "the justfile lost dotenv-load"
fi
mkdir -p "$SCRATCH/dot"
printf 'set dotenv-load := true\nshow:\n    @printf "%%s" "$SKEIN_PROBE_VALUE"\n' >"$SCRATCH/dot/justfile"
printf 'SKEIN_PROBE_VALUE=from-dotenv\n' >"$SCRATCH/dot/.env"
run_capture out rc just --justfile "$SCRATCH/dot/justfile" --working-directory "$SCRATCH/dot" show
if [ "$out" = from-dotenv ]; then
	pass "a .env value still reaches a recipe"
else
	fail "dotenv value not seen: '$out'"
fi

echo
echo "Summary: $pass_count passed, $fail_count failed"
[ "$fail_count" -eq 0 ]
