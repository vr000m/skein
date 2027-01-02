#!/usr/bin/env bash
# test-fanout-permission-mode.sh: the permission mode fan-out.sh gives a worker.
# A stub `claude` records its arguments; no real worker starts.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
FANOUT="$ROOT_DIR/plugins/skein/skills/fan-out/fan-out.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fanout-mode.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/bin" "$WORK/tree"
printf 'do the task\n' >"$WORK/prompt"
fail_count=0

cat >"$WORK/bin/claude" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == --help ]]; then
	printf '  --effort <level>\n'
	[[ "${STUB_AUTO:-1}" == 1 ]] && auto='"auto", ' || auto=''
	printf '  --permission-mode <mode>  Permission mode to use for the session\n'
	printf '                            (choices: "acceptEdits",\n            %s"plan")\n' "$auto"
	printf '  --other <x>  Something else (choices: "auto")\n'
	exit 0
fi
if [[ " $* " == *' stream-json '* ]]; then
	echo "$$" >"$STUB_ARGS.probe"
	printf '%s\n' "$@" >"$STUB_ARGS.probe-args"
	[[ -z "${STUB_MODE-auto}" ]] || printf '{"type":"system","subtype":"init","model":"m","permissionMode":"%s","tools":[]}\n' "${STUB_MODE-auto}"
	# A real session goes on after this event; the check must stop it.
	[[ -z "${STUB_MODE-auto}" ]] || exec sleep 60
	exit 0
fi
printf '%s\n' "$@" >"$STUB_ARGS.part"
mv "$STUB_ARGS.part" "$STUB_ARGS"
STUB
chmod +x "$WORK/bin/claude"
export PATH="$WORK/bin:$PATH" STUB_ARGS="$WORK/args"
unset FANOUT_PERMISSION_MODE FANOUT_MODEL FANOUT_EFFORT

check() {
	if [[ "$2" == "$3" ]]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1 (expected: $2, got: $3)"
		fail_count=$((fail_count + 1))
	fi
}

# mode_of [spawn args...]: the mode the worker got, or "refused".
mode_of() {
	local pid tries=0
	rm -f "$STUB_ARGS"
	pid="$("$FANOUT" spawn "$WORK/tree" "$WORK/prompt" "$WORK/log" "$@" 2>"$WORK/err")" || {
		echo refused
		return
	}
	[[ "$pid" =~ ^[0-9]+$ ]] || {
		echo "no pid: $pid"
		return
	}
	until [[ -s "$STUB_ARGS" ]] || ((++tries > 100)); do sleep 0.05; done
	if grep -q -- '--dangerously-skip-permissions' "$STUB_ARGS"; then
		echo "still skips permissions"
		return
	fi
	awk 'found { print; exit } $0 == "--permission-mode" { found = 1 }' "$STUB_ARGS"
}

check "the default is auto" auto "$(mode_of)"
check "the flag selects bypass" bypassPermissions "$(mode_of --permission-mode bypassPermissions)"
check "the environment selects bypass" bypassPermissions \
	"$(FANOUT_PERMISSION_MODE=bypassPermissions mode_of)"
check "the flag wins over the environment" auto \
	"$(FANOUT_PERMISSION_MODE=bypassPermissions mode_of --permission-mode auto)"
check "a mode that would wait for approval is refused" refused "$(mode_of --permission-mode plan)"
check "the = form of the flag works" auto \
	"$(FANOUT_PERMISSION_MODE=bypassPermissions mode_of --permission-mode=auto)"
check "an unknown argument is refused" refused "$(mode_of --permision-mode auto)"
check "a session that does not get auto is refused" refused "$(STUB_MODE=default mode_of)"
check "that error names the mode it got" 1 "$(grep -c "started in 'default' mode" "$WORK/err")"
check "the check stops the session it started" stopped \
	"$(kill -0 "$(cat "$STUB_ARGS.probe")" 2>/dev/null && echo running || echo stopped)"
check "an unreadable session start only warns" auto "$(STUB_MODE='' mode_of)"
check "that warning is printed" 1 "$(grep -c 'could not confirm that auto mode' "$WORK/err")"
check "the mode in use is printed" 1 "$(grep -c 'permission mode: auto' "$WORK/err")"
echo old >"$WORK/tree/.fan-out-result.md"
check "a refused rerun keeps the earlier report" refused "$(STUB_MODE=default mode_of)"
check "the report is still there" old "$(cat "$WORK/tree/.fan-out-result.md")"
check "a rerun starts" auto "$(mode_of)"
check "a rerun removes the earlier report" gone \
	"$([[ -e "$WORK/tree/.fan-out-result.md" ]] && echo kept || echo gone)"
check "the check runs no hooks" 1 "$(grep -c '"disableAllHooks":true' "$STUB_ARGS.probe-args")"
check "a missing value is refused" refused "$(mode_of --permission-mode)"
check "a Claude Code without auto mode is refused, not bypassed" refused "$(STUB_AUTO=0 mode_of)"
check "that error names the way out" 1 "$(grep -c 'pass --permission-mode bypassPermissions' "$WORK/err")"
check "bypass still works there" bypassPermissions \
	"$(STUB_AUTO=0 mode_of --permission-mode bypassPermissions)"

[[ "$fail_count" -eq 0 ]]
