#!/usr/bin/env bash
# test-workflow-shape.sh — the shape of .github/workflows/ci.yml: triggers, the
# exact text of every permitted `${{ }}` expression, permissions, the plan /
# group / ci-complete jobs, token binding, setup order and the leg list. No
# decision lives in YAML expressions; the scripts own them (test-ci-plan.sh).
#
# Reads YAML through `uv run --with pyyaml==<pin>` (ci_pyyaml_python) and FAILS,
# never skips, when it is unavailable. PyYAML parses the key `on` as boolean
# True; the checker accounts for that.
#
# Run it as `/bin/bash tests/ci/test-workflow-shape.sh` (bash 3.2 on macOS); the
# scripts under test are called as "$BASH" <script>.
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

for tool in uv git jq; do
	command -v "$tool" >/dev/null 2>&1 || {
		echo "FAIL: $tool is required"
		exit 1
	}
done

# shellcheck source=scripts/lib/ci-tools.sh
. "$ROOT/scripts/lib/ci-tools.sh"
# shellcheck source=scripts/lib/ci-groups.sh
. "$ROOT/scripts/lib/ci-groups.sh"

WF="$ROOT/.github/workflows/ci.yml"
OUT="" RC=0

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

# --- the checker ----------------------------------------------------------

cat >"$SCRATCH/shape.py" <<'PY'
import re, sys, yaml

wf, runner = sys.argv[1:3]
text = open(wf).read()
doc = yaml.safe_load(text)
problems = []


def need(cond, msg):
    if not cond:
        problems.append(msg)


# The exact-text list of permitted expressions (Technical Specifications >
# Workflow expressions). Anything else in the file is a failure.
ALLOWED = {
    "${{ github.event.pull_request.head.sha || github.sha }}",
    "${{ github.event_name }}",
    "${{ github.event_name == 'pull_request' && github.ref || github.run_id }}",
    "${{ github.event_name == 'pull_request' }}",
    "${{ steps.plan.outputs.should_run }}",
    "${{ steps.plan.outputs.legs }}",
    "${{ needs.plan.outputs.should_run == 'true' }}",
    "${{ matrix.group }}",
    "${{ fromJSON(needs.plan.outputs.legs) }}",
    "${{ github.token }}",
    "${{ always() }}",
    "${{ needs.plan.result }}",
    "${{ needs.plan.outputs.should_run }}",
    "${{ needs.group.result }}",
}
for line in text.splitlines():
    if line.lstrip().startswith("#"):
        continue
    stripped = re.sub(r"\$\{\{.*?\}\}", lambda m: "" if m.group(0) in ALLOWED else "\0", line)
    if "\0" in stripped or ("${{" in stripped):
        need(False, f"expression outside the exact-text list: {line.strip()}")

# Triggers (PyYAML reads `on` as True).
on = doc.get(True, doc.get("on"))
need(isinstance(on, dict), "no triggers")
on = on or {}
need(set(on) == {"pull_request", "push", "schedule", "workflow_dispatch"}, f"triggers are {sorted(map(str, on))}")
need((on.get("pull_request") or {}).get("types") == ["opened", "synchronize", "reopened", "ready_for_review"],
     "pull_request types")
need((on.get("push") or {}).get("branches") == ["main"], "push branches")
sched = on.get("schedule")
need(isinstance(sched, list) and len(sched) == 1 and set(sched[0]) == {"cron"}, "schedule is not one cron entry")
if isinstance(sched, list) and sched:
    cron = str(sched[0].get("cron"))
    need(re.fullmatch(r"\d{1,2} \d{1,2} \* \* [0-6]", cron) is not None, f"cron '{cron}' is not a weekly literal")
need(not (on.get("workflow_dispatch") or {}).get("inputs"), "workflow_dispatch declares inputs")

need(doc.get("run-name") == "ci ${{ github.event.pull_request.head.sha || github.sha }} (${{ github.event_name }})",
     f"run-name is {doc.get('run-name')!r}")
need(doc.get("concurrency") == {
    "group": "ci-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}",
    "cancel-in-progress": "${{ github.event_name == 'pull_request' }}",
}, "concurrency text differs")
need(doc.get("permissions") == {"contents": "read", "actions": "read"}, f"permissions are {doc.get('permissions')!r}")

jobs = doc.get("jobs") or {}
need(set(jobs) == {"plan", "group", "ci-complete"}, f"jobs are {sorted(jobs)}")
plan, group, done = (jobs.get(n) or {} for n in ("plan", "group", "ci-complete"))

for name, job in jobs.items():
    need("permissions" not in job, f"{name}: declares its own permissions")
    need(isinstance(job.get("timeout-minutes"), int) and job["timeout-minutes"] > 0, f"{name}: no timeout-minutes")
    need(job.get("runs-on") == runner, f"{name}: runs-on {job.get('runs-on')!r} != {runner!r}")


def steps_of(job):
    return job.get("steps") or []


def find(job, pred):
    for i, s in enumerate(steps_of(job)):
        if pred(s):
            return i
    return None


def uses(prefix):
    return lambda s: str(s.get("uses", "")).startswith(prefix)


def runs(sub):
    return lambda s: sub in str(s.get("run", ""))


# No run: string carries an expression; no setup-uv step sets python-version;
# every action with: version is a literal.
for name, job in jobs.items():
    for s in steps_of(job):
        need("${{" not in str(s.get("run", "")), f"{name}: expression inside run: {s.get('run')!r}")
        w = s.get("with") or {}
        u = str(s.get("uses", ""))
        if u.startswith("astral-sh/setup-uv@"):
            need("python-version" not in w, f"{name}: setup-uv sets python-version (it exports UV_PYTHON)")
            need(isinstance(w.get("version"), str) and "${{" not in w["version"], f"{name}: setup-uv version is not a literal")
        if u.startswith("extractions/setup-just@"):
            need(isinstance(w.get("just-version"), str) and "${{" not in w["just-version"], f"{name}: just-version is not a literal")
        if u.startswith("actions/setup-node@"):
            need(isinstance(w.get("node-version"), str) and "${{" not in w["node-version"], f"{name}: node-version is not a literal")

# plan: always runs (no if, no needs); outputs; checkout before the ci-plan step.
need("if" not in plan, "plan has an if")
need("needs" not in plan, "plan has needs")
need(plan.get("outputs") == {
    "should_run": "${{ steps.plan.outputs.should_run }}",
    "legs": "${{ steps.plan.outputs.legs }}",
}, "plan outputs differ")
pi = find(plan, runs("ci-plan.sh"))
pc = find(plan, uses("actions/checkout@"))
need(pi is not None, "plan has no ci-plan.sh step")
need(pc is not None and pi is not None and pc < pi, "plan: no checkout before the ci-plan.sh step")
if pc is not None:
    need((steps_of(plan)[pc].get("with") or {}).get("fetch-depth") == 0, "plan: checkout lacks fetch-depth: 0")
if pi is not None:
    need(steps_of(plan)[pi].get("id") == "plan", "the ci-plan.sh step has no id: plan")

# group: matrix job.
need(group.get("needs") in ("plan", ["plan"]), "group needs is not plan")
need(group.get("if") == "${{ needs.plan.outputs.should_run == 'true' }}", f"group if is {group.get('if')!r}")
need(group.get("name") == "group (${{ matrix.group }})", f"group name is {group.get('name')!r}")
need((group.get("strategy") or {}).get("fail-fast") is False, "group strategy.fail-fast is not false")
need((group.get("strategy") or {}).get("matrix") == "${{ fromJSON(needs.plan.outputs.legs) }}", "group matrix text differs")
need((group.get("env") or {}).get("PYTEST_ADDOPTS") == "-p no:cacheprovider", "group job lost PYTEST_ADDOPTS")
gc = find(group, uses("actions/checkout@"))
need(gc is not None and (steps_of(group)[gc].get("with") or {}).get("fetch-depth") == 0, "group: checkout lacks fetch-depth: 0")
gi = find(group, lambda s: str(s.get("run", "")).strip() == 'just ci-group "$SKEIN_GROUP"')
need(gi is not None, 'group has no `just ci-group "$SKEIN_GROUP"` step')
if gi is not None:
    need((steps_of(group)[gi].get("env") or {}).get("SKEIN_GROUP") == "${{ matrix.group }}", "SKEIN_GROUP env differs")
setup = {
    "checkout": gc,
    "uv": find(group, uses("astral-sh/setup-uv@")),
    "just": find(group, uses("extractions/setup-just@")),
    "node": find(group, uses("actions/setup-node@")),
    "pi cli": find(group, runs("pi-coding-agent")),
    "version print": find(group, lambda s: all(t in str(s.get("run", "")) for t in ("uv --version", "just --version", "node --version"))),
}
for label, idx in setup.items():
    need(idx is not None, f"group has no {label} step")
    need(idx is None or gi is None or idx < gi, f"group: {label} step is not before just ci-group")
vp = setup["version print"]
if vp is not None:
    need("SKEIN_CI_" not in str(steps_of(group)[vp].get("run", "")), "the version-print step reads a pin")

# ci-complete.
need(done.get("if") == "${{ always() }}", f"ci-complete if is {done.get('if')!r}")
need(done.get("needs") == ["plan", "group"], f"ci-complete needs is {done.get('needs')!r}")
need((done.get("env") or {}) == {
    "PLAN_RESULT": "${{ needs.plan.result }}",
    "SHOULD_RUN": "${{ needs.plan.outputs.should_run }}",
    "GROUP_RESULT": "${{ needs.group.result }}",
}, f"ci-complete env is {done.get('env')!r}")
# The whole run block is the verdict command: a substring match would accept
# it commented out, behind `|| true`, or followed by a line that masks it.
di = find(done, lambda s: str(s.get("run", "")).strip() == "scripts/ci-plan.sh verdict")
dc = find(done, uses("actions/checkout@"))
need(di is not None, "ci-complete has no `scripts/ci-plan.sh verdict` step")
need(dc is not None and di is not None and dc < di, "ci-complete: no checkout before the verdict step")

# Failure must reach ci-complete: no job or step may swallow it, and the step
# that runs a group or the verdict carries no `if` that could skip it (a
# skipped step is a green step).
for name, job in jobs.items():
    need("continue-on-error" not in job, f"{name}: job sets continue-on-error")
    for i, s in enumerate(steps_of(job)):
        need("continue-on-error" not in s, f"{name}: step {i} ({s.get('name') or s.get('uses') or s.get('run')!r}) sets continue-on-error")
if gi is not None:
    need("if" not in steps_of(group)[gi], f"group: the just ci-group step has an if: {steps_of(group)[gi].get('if')!r}")
if di is not None:
    need("if" not in steps_of(done)[di], f"ci-complete: the verdict step has an if: {steps_of(done)[di].get('if')!r}")

# Every checkout in every job drops the persisted token: no later step needs
# git credentials, and a leaked .git/config token would outlive the checkout.
for name, job in jobs.items():
    for i, s in enumerate(steps_of(job)):
        if str(s.get("uses", "")).startswith("actions/checkout@"):
            need((s.get("with") or {}).get("persist-credentials") is False, f"{name}: checkout step {i} lacks persist-credentials: false")

# GH_TOKEN: bound in exactly one step, the plan job's ci-plan.sh step.
bound = []


def scan_env(where, env):
    for k in (env or {}):
        if k in ("GH_TOKEN", "GITHUB_TOKEN"):
            bound.append(where)


scan_env("workflow", doc.get("env"))
for name, job in jobs.items():
    scan_env(f"{name} job", job.get("env"))
    for i, s in enumerate(steps_of(job)):
        scan_env(f"{name} step {i}", s.get("env"))
need(len(bound) == 1, f"GH_TOKEN/GITHUB_TOKEN bound in {bound}")
if pi is not None:
    need(bound == [f"plan step {pi}"], f"GH_TOKEN is not bound only in the plan ci-plan.sh step: {bound}")
    need((steps_of(plan)[pi].get("env") or {}).get("GH_TOKEN") == "${{ github.token }}", "plan GH_TOKEN text differs")
need(text.count("github.token") == 1, "github.token appears more than once")

# Pins: a job reading SKEIN_CI_* in a run: appends ci-tools.env to $GITHUB_ENV
# earlier and reads each pin as ${SKEIN_CI_X:?}.
for name, job in jobs.items():
    for i, s in enumerate(steps_of(job)):
        run = str(s.get("run", ""))
        names = re.findall(r"SKEIN_CI_[A-Z0-9_]+", run)
        if not names:
            continue
        safe = re.findall(r"\$\{SKEIN_CI_[A-Z0-9_]+:\?\}", run)
        need(len(names) == len(safe), f"{name}: a pin is read without ${{SKEIN_CI_X:?}}: {run!r}")
        loaded = any("ci-tools.env" in str(p.get("run", "")) and "$GITHUB_ENV" in str(p.get("run", "")) for p in steps_of(job)[:i])
        need(loaded, f"{name}: step {i} reads a pin before ci-tools.env is appended to $GITHUB_ENV")

# Every step that appends to $GITHUB_ENV writes only the validated pin lines
# (scripts/lib/ci-tools.sh github-env): appending the raw file would let a
# non-pin line such as JUST_DRY_RUN=true into every later step's environment.
PIN_LOAD = 'scripts/lib/ci-tools.sh github-env ci-tools.env >> "$GITHUB_ENV"'
for name, job in jobs.items():
    for i, s in enumerate(steps_of(job)):
        run = str(s.get("run", ""))
        if "GITHUB_ENV" in run:
            need(run.strip() == PIN_LOAD, f"{name}: step {i} appends to $GITHUB_ENV without the pin validator: {run!r}")

print("\n".join(problems))
sys.exit(1 if problems else 0)
PY

RUNNER="$(sed -n 's/^SKEIN_CI_RUNNER=//p' "$ROOT/ci-tools.env")"

# shape WF: the checker; non-zero with the problems on stdout.
shape() {
	ci_pyyaml_python "$SCRATCH/shape.py" "$1" "$RUNNER"
}

run_capture OUT RC shape "$WF"
if [[ "$RC" -eq 0 ]]; then
	pass "ci.yml has the plan / group / ci-complete shape, triggers, permissions and exact expressions"
else
	fail "ci.yml shape:
$OUT"
fi

# --- the parser is required: fail, never skip ----------------------------

mkdir -p "$SCRATCH/stubbin"
printf '#!/bin/sh\nexit 1\n' >"$SCRATCH/stubbin/uv"
chmod +x "$SCRATCH/stubbin/uv"
set +e
OUT="$(PATH="$SCRATCH/stubbin:$PATH" ci_pyyaml_python "$SCRATCH/shape.py" "$WF" "$RUNNER" 2>&1)"
RC=$?
set -e
if [[ "$RC" -ne 0 ]]; then
	pass "with a failing uv the YAML shape check fails instead of skipping"
else
	fail "the shape check passed with uv stubbed to fail"
fi

# --- negative cases: each mutation of ci.yml must fail, naming its cause --

# mutate NAME AWK_PROGRAM: a copy of ci.yml through awk.
mutate() {
	awk "$2" "$WF" >"$SCRATCH/$1.yml"
}

# negative LABEL FILE KEYWORD
negative() {
	run_capture OUT RC shape "$2"
	if [[ "$RC" -ne 0 ]] && printf '%s' "$OUT" | grep -qi -- "$3"; then
		pass "$1"
	else
		fail "$1 (exit $RC, wanted '$3'): $OUT"
	fi
}

mutate extra-expr '{print} /SKEIN_GROUP: \$\{\{ matrix.group \}\}/{print "          EXTRA: ${{ github.actor }}"}'
negative "one extra expression in a step env fails" "$SCRATCH/extra-expr.yml" "outside the exact-text list"

mutate pyver '{print} /version: "[0-9.]+"$/ && !/just|node/ {print "          python-version: \"3.12\""}'
negative "a python-version input on setup-uv fails" "$SCRATCH/pyver.yml" "python-version"

mutate expr-in-run '{sub(/just ci-group "\$SKEIN_GROUP"/, "just ci-group \"${{ matrix.group }}\"")} 1'
negative "an expression inside a run: string fails" "$SCRATCH/expr-in-run.yml" "inside run"

mutate perms '{print} /^  actions: read$/{print "  packages: write"}'
negative "an extra permission fails" "$SCRATCH/perms.yml" "permissions"

mutate job-perms '{print} /^    timeout-minutes: 5$/{print "    permissions:"; print "      contents: write"}'
negative "a job-level permissions block fails" "$SCRATCH/job-perms.yml" "own permissions"

mutate token-complete '{print} /^      GROUP_RESULT:/{print "      GH_TOKEN: ${{ github.token }}"}'
negative "GH_TOKEN bound in ci-complete fails" "$SCRATCH/token-complete.yml" "GH_TOKEN"

mutate plan-if '{print} /^  plan:$/{print "    if: ${{ always() }}"}'
negative "an if on the plan job fails" "$SCRATCH/plan-if.yml" "plan has an if"

mutate no-timeout '!/^    timeout-minutes: 5$/'
negative "a job without timeout-minutes fails" "$SCRATCH/no-timeout.yml" "timeout-minutes"

mutate failfast '{sub(/fail-fast: false/, "fail-fast: true")} 1'
negative "fail-fast true fails" "$SCRATCH/failfast.yml" "fail-fast"

mutate no-fetch '/fetch-depth: 0/ && n++ == 0 {next} 1'
negative "a plan checkout without fetch-depth: 0 fails" "$SCRATCH/no-fetch.yml" "fetch-depth"

mutate no-persist '/persist-credentials: false/ && n++ == 0 {next} 1'
negative "a checkout without persist-credentials: false fails" "$SCRATCH/no-persist.yml" "persist-credentials"

mutate persist-true '{sub(/persist-credentials: false/, "persist-credentials: true")} 1'
negative "persist-credentials: true on a checkout fails" "$SCRATCH/persist-true.yml" "persist-credentials"

mutate no-vprint '!/uv --version/'
negative "a group job without the version-print step fails" "$SCRATCH/no-vprint.yml" "version print"

mutate no-addopts '!/PYTEST_ADDOPTS/'
negative "a group job without PYTEST_ADDOPTS fails" "$SCRATCH/no-addopts.yml" "PYTEST_ADDOPTS"

mutate not-always '{sub(/\$\{\{ always\(\) \}\}/, "${{ success() }}")} 1'
negative "ci-complete without if: always() fails" "$SCRATCH/not-always.yml" "ci-complete if"

mutate bare-pin '{sub(/\$\{SKEIN_CI_PI:\?\}/, "$SKEIN_CI_PI")} 1'
negative "a pin read without \${SKEIN_CI_X:?} fails" "$SCRATCH/bare-pin.yml" "without"

mutate no-load '!/ci-tools.env >> "\$GITHUB_ENV"/'
negative "a pin read before ci-tools.env is loaded fails" "$SCRATCH/no-load.yml" "before ci-tools.env"

mutate raw-load '{sub(/scripts\/lib\/ci-tools.sh github-env ci-tools.env/, "cat ci-tools.env")} 1'
negative "appending the raw ci-tools.env to \$GITHUB_ENV fails" "$SCRATCH/raw-load.yml" "pin validator"

mutate no-pi '!/pi-coding-agent/'
negative "a group job without the Pi CLI step fails" "$SCRATCH/no-pi.yml" "pi cli"

mutate bad-cron '{sub(/cron: "17 5 \* \* 1"/, "cron: \"*/5 * * * *\"")} 1'
negative "a non-weekly cron fails" "$SCRATCH/bad-cron.yml" "cron"

mutate bad-runner '{sub(/runs-on: ubuntu-24.04/, "runs-on: ubuntu-latest")} 1'
negative "a drifted runs-on literal fails" "$SCRATCH/bad-runner.yml" "runs-on"

mutate group-step-coe '{print} /^      - name: Run group$/{print "        continue-on-error: true"}'
negative "continue-on-error on the Run group step fails" "$SCRATCH/group-step-coe.yml" "continue-on-error"

mutate group-job-coe '{print} /^  group:$/{print "    continue-on-error: true"}'
negative "continue-on-error on the group job fails" "$SCRATCH/group-job-coe.yml" "job sets continue-on-error"

mutate verdict-coe '{print} /^      - name: Verdict$/{print "        continue-on-error: true"}'
negative "continue-on-error on the Verdict step fails" "$SCRATCH/verdict-coe.yml" "continue-on-error"

mutate verdict-if '{print} /^      - name: Verdict$/{print "        if: false"}'
negative "an if: false on the Verdict step fails" "$SCRATCH/verdict-if.yml" "verdict step has an if"

# A verdict step whose run block no longer is just the verdict command: the
# command commented out with an echo left, made unable to fail, or followed by
# a line that decides the exit status instead.
mutate verdict-commented '{if ($0 ~ /^        run: scripts\/ci-plan.sh verdict$/) {print "        run: |"; print "          # scripts/ci-plan.sh verdict"; print "          echo verdict skipped"} else print}'
negative "a commented-out verdict command with an echo fails" "$SCRATCH/verdict-commented.yml" "verdict\` step"
mutate verdict-or-true '{sub(/run: scripts\/ci-plan.sh verdict$/, "run: scripts/ci-plan.sh verdict || true")} 1'
negative "a verdict command behind || true fails" "$SCRATCH/verdict-or-true.yml" "verdict\` step"
mutate verdict-trailer '{if ($0 ~ /^        run: scripts\/ci-plan.sh verdict$/) {print "        run: |"; print "          scripts/ci-plan.sh verdict"; print "          exit 0"} else print}'
negative "a verdict command followed by another line fails" "$SCRATCH/verdict-trailer.yml" "verdict\` step"

mutate group-step-if '{print} /^      - name: Run group$/{print "        if: false"}'
negative "an if: false on the Run group step fails" "$SCRATCH/group-step-if.yml" "ci-group step has an if"

mutate dispatch-input '{print} /^  workflow_dispatch:$/{print "    inputs:"; print "      x:"; print "        type: string"}'
negative "a workflow_dispatch input fails" "$SCRATCH/dispatch-input.yml" "inputs"

# --- the cron period exceeds the age limit -------------------------------

default_age="$(sed -n 's/^max_age=\([0-9][0-9]*\)$/\1/p' "$ROOT/scripts/ci-last-full-run.sh" | head -1)"
if [[ "$default_age" = 6 ]]; then
	pass "the default --max-age-days is 6, below the weekly cron period of 7 days"
else
	fail "could not read a default max age of 6 from ci-last-full-run.sh (got '$default_age')"
fi

# --- the full-tier leg list equals the map -------------------------------

# A workflow_dispatch plan run (gh stubbed to fail: the lookup is report-only)
# emits the full-tier leg list; it must equal the map, and removing a group
# from either side must fail the comparison.
mkdir -p "$SCRATCH/gh"
printf '#!/bin/sh\nexit 1\n' >"$SCRATCH/gh/gh"
chmod +x "$SCRATCH/gh/gh"
printf '{}\n' >"$SCRATCH/dispatch.json"
rm -f "$SCRATCH/gho"
run_capture OUT RC env GITHUB_EVENT_NAME=workflow_dispatch GITHUB_EVENT_PATH="$SCRATCH/dispatch.json" \
	GITHUB_SHA="$(git rev-parse HEAD)" GITHUB_OUTPUT="$SCRATCH/gho" PATH="$SCRATCH/gh:$PATH" "$BASH" "$ROOT/scripts/ci-plan.sh"
plan_legs="$(sed -n 's/^legs=//p' "$SCRATCH/gho" 2>/dev/null | jq -c '.group' 2>/dev/null || true)"
map_legs="$(ci_legs | jq -R . | jq -sc .)"

# legs_match PLAN MAP: equal, in order.
legs_match() {
	[[ -n "$1" && "$1" = "$2" ]]
}

if [[ "$RC" -eq 0 ]] && legs_match "$plan_legs" "$map_legs"; then
	pass "the dispatch (full-tier) leg list equals the group map: $map_legs"
else
	fail "dispatch legs '$plan_legs' differ from the map '$map_legs' (exit $RC): $OUT"
fi
if legs_match "$(printf '%s' "$plan_legs" | jq -c '.[:-1]')" "$map_legs"; then
	fail "a leg list missing a group must not match the map"
else
	pass "a matrix leg list missing a group fails the comparison"
fi
if legs_match "$plan_legs" "$(printf '%s' "$map_legs" | jq -c '.[:-1]')"; then
	fail "a map missing a group must not match the matrix leg list"
else
	pass "a map missing a group fails the comparison"
fi

# Every leg's job name is `group (<name>)`: ci-last-full-run.sh matches on it.
if grep -q 'name: group (\${{ matrix.group }})' "$WF"; then
	pass "the group job name format is group (<name>)"
else
	fail "the group job name is not 'group (\${{ matrix.group }})'"
fi

echo "---"
echo "Passed: $pass_count  Failed: $fail_count"
[[ "$fail_count" -eq 0 ]]
