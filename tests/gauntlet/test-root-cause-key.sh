#!/usr/bin/env bash
# test-root-cause-key.sh — scripts/root-cause-key.sh: the conductor-derived
# root_cause_key, its stdin interface, the malformed rule and the label
# vocabulary shared with both review-gauntlet SKILL.md mirrors.
#
# Plan: docs/dev_plans/20261220-feature-root-cause-stop-rule.md, Phase 1.
#
# Exit codes: 0 all assertions pass, 1 any assertion fails.

# shellcheck disable=SC2016  # literal backticked text
set -euo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"
SCRIPT="$ROOT_DIR/scripts/root-cause-key.sh"
CLAUDE_DIR="$ROOT_DIR/plugins/skein/skills/review-gauntlet"
CODEX_DIR="$ROOT_DIR/plugins/skein-codex/skills/review-gauntlet"
LABELS="validation-gap contract-mismatch state-machine encoding ordering path-safety parity-drift error-handling spec-prose test-gap other"
GOLDEN="5e4a50d54bd924496091a8530742e6aefd6a671e21c76133d91427e9975a57b7"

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
assert_eq() {
	if [[ "$1" == "$2" ]]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK:?}"' EXIT

obj() {
	jq -cn --arg label "$1" --arg mechanism "$2" '{label: $label, mechanism: $mechanism}'
}

# run JSON — sets OUT, ERR and RC.
run() {
	RC=0
	OUT="$(printf '%s\n' "$1" | "$SCRIPT" 2>"$WORK/err")" || RC=$?
	ERR="$(cat "$WORK/err")"
}

key_of() {
	run "$(obj "$1" "$2")"
	printf '%s' "$OUT"
}

repeat() {
	local i out=""
	for ((i = 0; i < $2; i++)); do out+="$1"; done
	printf '%s' "$out"
}

assert_malformed() {
	run "$1"
	if [[ "$RC" -eq 1 && -z "$OUT" && -n "$ERR" ]]; then
		pass "$2 exits 1 with a reason and no stdout"
	else
		fail "$2 (rc=$RC, stdout='$OUT', stderr='$ERR')"
	fi
}

# --- golden vector and SHA tool selection -----------------------------------
run "$(obj encoding "json escaping layer")"
assert_eq "$RC:$OUT" "0:$GOLDEN" "golden vector"

jq_bin="$(command -v jq)"
for tool in shasum sha256sum none; do
	bin="$WORK/bin-$tool"
	mkdir -p "$bin"
	ln -s "$jq_bin" "$bin/jq"
	case "$tool" in
	shasum) printf '#!/bin/sh\nexec %s "$@"\n' "$(command -v shasum)" >"$bin/shasum" ;;
	sha256sum)
		if real="$(command -v sha256sum)"; then
			printf '#!/bin/sh\nexec %s "$@"\n' "$real" >"$bin/sha256sum"
		else
			printf '#!/bin/sh\nPATH=/usr/bin:/bin exec shasum -a 256 "$@"\n' >"$bin/sha256sum"
		fi
		;;
	esac
	[[ "$tool" == none ]] || chmod +x "$bin/$tool"
	rc=0
	out="$(obj encoding "json escaping layer" | PATH="$bin" "$BASH" "$SCRIPT" 2>/dev/null)" || rc=$?
	if [[ "$tool" == none ]]; then
		assert_eq "$rc:$out" "2:" "no SHA-256 tool exits 2"
	else
		assert_eq "$rc:$out" "0:$GOLDEN" "golden vector with only $tool on PATH"
	fi
done

# --- what does and does not change the key -----------------------------------
run '{"label":"encoding","mechanism":"json escaping layer","text":"one","root_cause_key":"deadbeef"}'
assert_eq "$OUT" "$GOLDEN" "text and a supplied root_cause_key do not feed the key"
for variant in "JSON Escaping LAYER" "  json   escaping  layer  " "json-escaping_layer!" $'json\tescaping\nlayer.'; do
	assert_eq "$(key_of encoding "$variant")" "$GOLDEN" "variant '${variant//[$'\t\n']/ }' gives the same key"
done
if [[ "$(key_of ordering "json escaping layer")" != "$GOLDEN" ]]; then
	pass "a different label gives a different key"
else
	fail "label does not feed the key"
fi
if [[ "$(key_of encoding "yaml escaping layer")" != "$GOLDEN" ]]; then
	pass "a different mechanism gives a different key"
else
	fail "mechanism does not feed the key"
fi

utf8_locale="$(locale -a | grep -iE '^(en_US|C)\.utf-?8$' | head -1 || true)"
utf8_locale="${utf8_locale:-en_US.UTF-8}"
c_key="$(obj encoding "Écriture json" | LANG=C LC_ALL=C "$SCRIPT")"
u_key="$(obj encoding "Écriture json" | LANG="$utf8_locale" LC_ALL="$utf8_locale" "$SCRIPT")"
assert_eq "$u_key" "$c_key" "a non-ASCII mechanism keys the same under C and UTF-8"
assert_eq "$c_key" "$(key_of encoding "criture json")" "non-ASCII bytes normalize to spaces"

run "$(obj encoding "--help")"
assert_eq "$RC:$OUT" "0:$(key_of encoding help)" "a mechanism starting with - is data"

# --- length limit is in bytes ------------------------------------------------
run "$(obj encoding "$(repeat a 120)")"
assert_eq "$RC" "0" "a 120-byte mechanism is accepted"
assert_malformed "$(obj encoding "$(repeat a 121)")" "a 121-byte mechanism"
assert_malformed "$(obj encoding "a$(repeat ' ' 119)b")" "a 121-byte mechanism that normalizes shorter"
for count in 39 40; do
	rc=0
	obj encoding "abc$(repeat '€' "$count")" | LANG="$utf8_locale" LC_ALL="$utf8_locale" "$SCRIPT" >/dev/null 2>&1 || rc=$?
	if [[ "$count" -eq 39 ]]; then
		assert_eq "$rc" "0" "39 three-byte characters plus 3 bytes (120 bytes) are accepted"
	else
		assert_eq "$rc" "1" "40 three-byte characters plus 3 bytes (123 bytes) are rejected"
	fi
done

# --- malformed input ----------------------------------------------------------
assert_malformed "$(obj Encoding "json layer")" "a label case variant"
assert_malformed "$(obj typo "json layer")" "an unknown label"
assert_malformed "$(obj "encoding ordering" "json layer")" "two vocabulary entries as one label"
assert_malformed "$(obj "" "json layer")" "an empty label"
assert_malformed "$(obj encoding "")" "an empty mechanism"
assert_malformed "$(obj encoding '-- !! --')" "a punctuation-only mechanism"
assert_malformed "$(obj encoding "ééé")" "a non-ASCII-only mechanism"
assert_malformed '{"mechanism":"m"}' "a missing label"
assert_malformed '{"label":"other"}' "a missing mechanism"
assert_malformed '{"label":1,"mechanism":"m"}' "a non-string label"
assert_malformed '{"label":"other","mechanism":["m"]}' "a non-string mechanism"
assert_malformed '{"label":"other","mechanism":"a\u0000b"}' "a NUL in the mechanism"
assert_malformed '{"label":"other\u0000","mechanism":"m"}' "a NUL in the label"
assert_malformed '"text"' "a non-object"
assert_malformed '[{"label":"other","mechanism":"m"}]' "an array"
assert_malformed '{"label":"other","mechanism":"m"} {}' "two JSON values"
assert_malformed '{not json' "invalid JSON"
assert_malformed '' "empty stdin"

for arg in --help "encoding" ""; do
	rc=0
	out="$(obj other m | "$SCRIPT" "$arg" 2>/dev/null)" || rc=$?
	assert_eq "$rc:$out" "2:" "argument '$arg' is a usage error"
done

# --- every label, and one vocabulary in three places --------------------------
bad=""
for label in $LABELS; do
	run "$(obj "$label" "m")"
	[[ "$RC" -eq 0 && "$OUT" =~ ^[0-9a-f]{64}$ ]] || bad="$bad $label"
done
assert_eq "$bad" "" "every vocabulary label yields a 64-hex key"

want="$(tr ' ' '\n' <<<"$LABELS")"
script_labels="$(sed -n 's/^ROOT_CAUSE_LABELS="\(.*\)"$/\1/p' "$SCRIPT" | tr ' ' '\n')"
assert_eq "$script_labels" "$want" "script vocabulary"
for dir in "$CLAUDE_DIR" "$CODEX_DIR"; do
	mirror="${dir#"$ROOT_DIR/plugins/"}"
	doc_labels="$(grep -F 'vocabulary is `validation-gap`' "$SKILL_VIEW/${dir#"$ROOT_DIR"/}/SKILL.md" |
		sed -e 's/.*vocabulary is //' -e 's/\. .*//' | grep -o '`[^`]*`' | tr -d '`' || true)"
	assert_eq "$doc_labels" "$want" "$mirror SKILL.md vocabulary"
	if cmp -s "$SCRIPT" "$dir/scripts/root-cause-key.sh" && [[ -x "$dir/scripts/root-cause-key.sh" ]]; then
		pass "$mirror bundles the canonical script, executable"
	else
		fail "$mirror bundled root-cause-key.sh differs or is not executable"
	fi
done

echo ""
echo "Results: $pass_count passed, $fail_count failed"
[[ "$fail_count" -eq 0 ]]
