#!/usr/bin/env bash
# root-cause-key.sh — derive review-gauntlet's root_cause_key.
#
# Usage:
#   scripts/root-cause-key.sh < root-cause.json
#
# Stdin: one JSON object {label, mechanism}; other fields are ignored.
# Stdout: the 64-hex sha256(label + NUL + normalized mechanism) and a newline.
#
# Normalization works on bytes: ASCII A-Z lowercased, every byte outside
# [a-z0-9] replaced by a space, space runs collapsed, the result trimmed.
# The raw mechanism may be at most 120 bytes.
#
# No data is taken on argv, so a mechanism starting with `-` is plain data.
#
# Exit codes:
#   0 — key printed
#   1 — malformed root cause; reason on stderr, nothing on stdout
#   2 — usage error, any argument, or jq / SHA-256 tool missing
#
# Dependencies: bash + jq + shasum|sha256sum.

set -euo pipefail
export LC_ALL=C

ROOT_CAUSE_LABELS="validation-gap contract-mismatch state-machine encoding ordering path-safety parity-drift error-handling spec-prose test-gap other"

die_usage() {
	echo "root-cause-key: $1" >&2
	exit 2
}

[[ $# -eq 0 ]] || die_usage "takes no arguments; pass the JSON object on stdin"
command -v jq >/dev/null 2>&1 || die_usage "jq is required"
if command -v shasum >/dev/null 2>&1; then
	sha_cmd=(shasum -a 256)
elif command -v sha256sum >/dev/null 2>&1; then
	sha_cmd=(sha256sum)
else
	die_usage "shasum or sha256sum is required"
fi

# jq does the whole check so that a NUL is seen before bash could drop it.
# The bytes of a multibyte character all become spaces and then collapse, so
# mapping codepoints gives the same result as mapping bytes.
# shellcheck disable=SC2016  # jq program: $labels is a jq variable, not shell.
filter='
	def nul: explode | any(. == 0);
	def bad($why): "error " + $why;
	if length != 1 or (.[0] | type != "object") then bad("expected one JSON object")
	else .[0]
	| if (.label | type) != "string" or (.mechanism | type) != "string" then
		bad("label and mechanism must be strings")
	  elif (.label | nul) or (.mechanism | nul) then bad("a field holds a NUL")
	  elif (.label as $l | $labels | split(" ") | index([$l])) == null then
		bad("label is not in the vocabulary")
	  elif (.mechanism | utf8bytelength) > 120 then bad("mechanism is longer than 120 bytes")
	  else
		(.mechanism | explode
		 | map(if . >= 65 and . <= 90 then . + 32
			   elif (. >= 97 and . <= 122) or (. >= 48 and . <= 57) then .
			   else 32 end)
		 | implode | split(" ") | map(select(. != "")) | join(" ")) as $mechanism
		| if $mechanism == "" then bad("normalized mechanism is empty")
		  else "ok " + .label + " " + $mechanism end
	  end
	end
'

verdict="$(jq -rs --arg labels "$ROOT_CAUSE_LABELS" "$filter" 2>/dev/null)" || {
	echo "root-cause-key: stdin is not valid JSON" >&2
	exit 1
}
if [[ "$verdict" != "ok "* ]]; then
	echo "root-cause-key: ${verdict#error }" >&2
	exit 1
fi
read -r _ label mechanism <<<"$verdict"

digest="$(printf '%s\0%s' "$label" "$mechanism" | "${sha_cmd[@]}")" || die_usage "the SHA-256 tool failed"
printf '%s\n' "${digest%% *}"
