#!/usr/bin/env bash
# release-common.sh — shared helpers for the release skill's extracted lib/
# scripts (read-release-template.sh, resolve-template-marker.sh and
# release-preflight.sh). Sourcing this file loads function definitions only.
# Both mirrors use the same plugin-root-independent file (RELEASE_LIB_PARITY_FILES
# in tests/parity/test-applier-bundle-parity.sh).
#
# Section callers supply VH_AWK and VH_AWK_ARGS for version headings, EXCL_AWK
# (which includes their TRIM_AWK) for exclusions, COMPARE_SHAPED_RE for compare
# lines and UTF8_HIGH for UTF-8 checks. CHANGELOG_LF and CHANGELOG_RAW supply
# the section inputs, with optional SECTION_SRC overriding CHANGELOG_LF.
# The caller provides its scratch directory as tmp. Default section pipelines
# inherit the caller's pipefail setting. Strict section_block and
# section_publishable enable pipefail locally when the caller has it disabled.
#
# Script exit-code vocabulary: 0 ok, 1 validation failure,
# 2 environment failure. Strict helper return codes:
#   release_validate_gates: 0 all gates pass, 1 failed gate (name on stdout),
#     2 jq verdict unavailable, 3 byte-check I/O failure, 4 scratch directory unavailable.
#   section_publishable: 0 publishable, 1 missing or empty after filtering,
#     2 invalid UTF-8 or NUL bytes, 3 extraction, filter or byte-check failure.

# The sentinel preserves trailing newlines in physical paths through $(...).
release_physical_dir() {
	local dir="$1"
	# Bash treats a literal "-" as OLDPWD even after --.
	[[ "$dir" == /* ]] || dir="./$dir"
	CDPATH='' cd -P -- "$dir" 2>/dev/null && printf '%s\001' "$PWD"
}

# release_require_exe <VAR_NAME> — the pinned-executable re-check:
# the env var must hold an absolute path to an existing,
# executable, non-symlink regular file **whose parent components are also
# symlink-free**. A non-symlink leaf under a symlinked directory is still a
# redirectable path (SKILL.md's "require every executable and path component to
# be ... non-symlink"), so the physical resolution of the containing directory
# must equal the spelling given. Returns 2 otherwise.
release_require_exe() {
	local value="${!1-}" dir resolved
	[[ -n "$value" ]] || return 2
	[[ "$value" == /* ]] || return 2
	[[ ! -L "$value" ]] || return 2
	[[ -f "$value" && -x "$value" ]] || return 2
	dir="${value%/*}"
	[[ -n "$dir" ]] || dir="/"
	resolved="$(release_physical_dir "$dir")" || return 2
	[[ "${resolved%$'\001'}" == "$dir" ]] || return 2
	return 0
}

# release_json_escape <string> — minimal RFC 8259 string-body escaping, without
# jq (jq may be unset on the untemplated path). Free-form values (notes, gate
# text, git mode strings) reach release_emit, so every interpolated string is
# escaped here rather than trusted to be a controlled token.
release_json_escape() {
	local s="${1-}" out="" ch
	s="${s//\\/\\\\}"
	s="${s//\"/\\\"}"
	s="${s//$'\n'/\\n}"
	s="${s//$'\r'/\\r}"
	s="${s//$'\t'/\\t}"
	if [[ "$s" == *[$'\001'-$'\037\177']* ]]; then
		while [[ -n "$s" ]]; do
			ch="${s:0:1}"
			[[ "$ch" == [$'\001'-$'\037\177'] ]] && printf -v ch '\\u%04x' "'$ch"
			out+="$ch"
			s="${s:1}"
		done
		s="$out"
	fi
	printf '%s' "$s"
}

# release_emit <script> <site> <decision> <exit-code> <failed-gate|""> [rows-json]
# Prints the decision JSON to stdout WITHOUT needing jq (jq may be unset on the
# untemplated path). Every interpolated string goes through
# release_json_escape, because `failed_gate` carries free-form note text at
# some call sites; `rows` is already-valid JSON and is spliced verbatim.
# `case` is "untemplated" only for the absent-noop / canonical-only decisions.
release_emit() {
	local script="$1" site="$2" decision="$3" code="$4" gate="${5-}" rows="${6-null}" case_name="${7-templated}"
	local gate_json="null"
	[[ -n "$gate" ]] && gate_json="\"$(release_json_escape "$gate")\""
	# `code` and `rows` are hand-spliced (unquoted) into the JSON below, not
	# through release_json_escape — a string escaper doesn't make an invalid
	# NUMBER or a malformed/empty ARRAY into valid JSON at those two positions.
	# A caller can hand this an empty `rows` when an upstream `jq` pipeline
	# failed under `set -uo pipefail` (no `-e`): resolve-template-marker.sh's
	# `"$JQ" -c 'sort_by(.version)' <<<"$rows"` would leave `$rows` empty on a
	# failure that this function's own exit code never sees, producing invalid
	# JSON `"rows":,` on a nominally-zero exit. Gate both here, once, so every
	# call site is protected without needing jq itself (deliberately absent on
	# the untemplated path). The `rows` gate below is a FIRST-BYTE SHAPE HINT
	# only, not structural JSON validation: it inspects the first non-space
	# character and falls back to `[]` when that character isn't `[`/`{`, which
	# is sufficient to catch the empty-pipeline-failure case above, but it does
	# not parse or otherwise validate what follows — a value such as
	# `[] ,"decision":"bogus"` passes this gate and is spliced verbatim.
	# Callers must supply structured JSON, never free-form text.
	[[ "$code" =~ ^-?[0-9]+$ ]] || code=1
	[[ -n "$rows" && ("$rows" == null || "$rows" =~ ^[[:space:]]*[\[{]) ]] || rows="[]"
	printf '{"case":"%s","decision":"%s","exit_code":%s,"failed_gate":%s,"rows":%s,"script":"%s","site":"%s"}\n' \
		"$(release_json_escape "$case_name")" "$(release_json_escape "$decision")" \
		"$code" "$gate_json" "$rows" \
		"$(release_json_escape "$script")" "$(release_json_escape "$site")"
}

release_template_gate() {
	local mode="$1" jq="$2" file="$3" gate="$4" verdict rc=0
	shift 4
	if [[ "$mode" == strict ]]; then
		verdict="$("$jq" "$@" <"$file" 2>/dev/null)" || rc=$?
		case "$rc:$verdict" in
		0:true) return 0 ;;
		1:false) ;;
		*) return 2 ;;
		esac
	elif "$jq" "$@" <"$file" >/dev/null 2>&1; then
		return 0
	fi
	printf '%s\n' "$gate"
	return 1
}

template_surrogates_safe() {
	local verdict
	# jq can replace a lone low surrogate before the exclusion gate sees it.
	# Consume each escape once so an escaped backslash cannot start an escape.
	verdict="$(awk '
		{
			n = length($0)
			for (i = 1; i < n; i++) {
				if (substr($0, i, 1) != "\\") continue
				escape = substr($0, i + 1, 5)
				if (escape ~ /^u[dD][89aAbB][0-9a-fA-F][0-9a-fA-F]$/) {
					if (substr($0, i + 6, 6) !~ /^\\u[dD][c-fC-F][0-9a-fA-F][0-9a-fA-F]$/) {
						invalid = 1
						exit
					}
					i += 11
				} else if (escape ~ /^u[dD][c-fC-F][0-9a-fA-F][0-9a-fA-F]$/) {
					invalid = 1
					exit
				} else i++
			}
		}
		END { print invalid + 0 }
	' <"$1")" || return 3
	case "$verdict" in
	0) return 0 ;;
	1) return 1 ;;
	*) return 3 ;;
	esac
}

# jq programs are single-quoted on purpose (they contain $vars for jq).
# The excluded_sections bound is 200 characters: jq's `length` on a string
# counts counts codepoints, not bytes (a byte bound would
# require `utf8bytelength`).
# shellcheck disable=SC2016
# release_validate_gates <jq> <file> [strict] — the Step 1b item 4 jq gate sequence,
# each gate reading the template bytes on stdin only (redirect from <file>, no
# file operand, nothing spliced into a command line). Prints the failing gate
# name on stdout and returns 1; prints nothing and returns 0 when every gate
# passes. Strict mode requires the caller's `tmp` to name an existing scratch
# directory for the byte check. Regular-file scratch paths are valid for callers
# using the default mode, which does not use this directory.
release_validate_gates() {
	local rc
	local -a probe=("${3-}" "$1" "$2")
	if [[ "${3-}" == strict ]]; then
		[[ -d "${tmp:-}" ]] || return 4
		# jq can repair invalid UTF-8 before the JSON gates inspect it.
		bytes_safe "$2" strict || {
			rc=$?
			[[ "$rc" != 3 ]] || return 3
			printf '%s\n' template-bytes
			return 1
		}
		template_surrogates_safe "$2" || {
			rc=$?
			[[ "$rc" != 3 ]] || return 3
			printf '%s\n' template-bytes
			return 1
		}
		# Catch JSON parse errors inside jq so a failed launch cannot imitate invalid JSON.
		release_template_gate "${probe[@]}" jq-empty -ne 'try (reduce inputs as $doc (true; .)) catch false' || return $?
	else
		release_template_gate "${probe[@]}" jq-empty empty || return $?
	fi
	release_template_gate "${probe[@]}" single-document -se 'length == 1' || return $?
	release_template_gate "${probe[@]}" object-type -e 'type == "object"' || return $?
	release_template_gate "${probe[@]}" duplicate-key -n --stream -e '[inputs] as $raw | ($raw | fromstream(.[])) as $obj | ($obj | [tostream]) as $canon | ($raw|length) == ($canon|length)' || return $?
	release_template_gate "${probe[@]}" unknown-key -e '(keys - ["title_format","compare_line_label","excluded_sections","whats_new"]) == []' || return $?
	release_template_gate "${probe[@]}" enum -e '((has("title_format")|not) or (.title_format == "bare" or .title_format == "canonical")) and ((has("compare_line_label")|not) or (.compare_line_label == "Full diff" or .compare_line_label == "Full changelog" or .compare_line_label == "none"))' || return $?
	release_template_gate "${probe[@]}" whats-new-type -e '(has("whats_new")|not) or (.whats_new | type == "boolean")' || return $?
	release_template_gate "${probe[@]}" excluded-sections-shape -e '(has("excluded_sections")|not) or (.excluded_sections as $es | ($es|type) == "array" and ($es|length) <= 20 and ($es|all(.[]; (type == "string") and (length >= 1) and (length <= 200) and test("^### [^\\n]+$") and ((test("[\\x00-\\x1F\\x7F]"))|not))) and (($es|unique|length) == ($es|length)))'
}

# excluded_headings <jq> <template-json> — one non-empty heading per line.
# Use the caller's TRIM_AWK so extraction and heading matching trim identically.
excluded_headings() {
	"$1" -r '(.excluded_sections // [])[]' <"$2" |
		awk "$TRIM_AWK"' { t = trim($0); if (t != "") print t }'
}

# section <version> [strict] — the CHANGELOG section body (header stripped), edges
# trimmed. SKILL.md's A2 `ok`/`drifted` bullet extracts with "Step 1's exact
# extraction+tolerant-matching logic", so a strict miss retries tolerating
# whitespace/punctuation drift in the header (Step 1 item 5) before giving up.
section() {
	local out
	out="$(section_exact "$1")" || { [[ "${2-}" != strict ]] || return 3; }
	if [[ -z "$out" ]]; then
		out="$(section_tolerant "$1")" || { [[ "${2-}" != strict ]] || return 3; }
	fi
	if [[ -n "$out" ]]; then
		printf '%s\n' "$out" || { [[ "${2-}" != strict ]] || return 3; }
	fi
	return 0
}
# Complete-header-shape match: require the exact
# canonical `## [X.Y.Z] - ` prefix (with its single trailing space before the
# date), never a bare `## [X.Y.Z]` prefix. A bare prefix let a malformed line
# such as `## [0.1.0]bogus` — not even whitespace/punctuation drift, just
# unrelated trailing text — match here and start extraction from the wrong
# place; the documented tolerant retry below (whitespace/punctuation drift
# only, SKILL.md Step 1 item 5) is the sole sanctioned fallback for anything
# looser than this exact shape. The section ENDS at any section boundary
# (is_boundary, the one predicate section_tolerant also uses), not only a
# single-space `## [`: a strict start with a narrower end let an empty section
# swallow a following `##  [1.0.0]  –  date` release's header and notes.
section_exact() {
	awk -v want="## [$1] - " "${VH_AWK_ARGS[@]}" "$VH_AWK"'
		index($0, want) == 1 { on = 1; next }
		is_boundary($0) { on = 0 }
		on { print }
	' "${SECTION_SRC:-$CHANGELOG_LF}" | trim_edges
}
# Tolerant retry: compare the header with all whitespace removed, so `##  [1.0.0]`
# and `## [ 1.0.0 ] – date` match `## [1.0.0]` the way Step 1 item 5 requires.
# Still requires a hyphen or en dash immediately after the squashed brackets
# (the documented drift is whitespace/punctuation-style ONLY — hyphen vs. en
# dash — never arbitrary trailing content): a bare prefix match here would
# reopen the same "## [0.1.0]bogus" hole section_exact's fix above closes,
# just one fallback stage later.
section_tolerant() {
	awk -v h="##[$1]-" -v e="##[$1]$(printf '\xe2\x80\x93')" "${VH_AWK_ARGS[@]}" "$VH_AWK"'
		is_boundary($0) {
			s = squash($0)
			on = (index(s, h) == 1) || (index(s, e) == 1)
			next
		}
		on { print }
	' "${SECTION_SRC:-$CHANGELOG_LF}" | trim_edges
}
trim_edges() {
	awk '{ l[NR] = $0 } END {
		s = 1; while (s <= NR && l[s] ~ /^[[:space:]]*$/) s++
		e = NR; while (e >= s && l[e] ~ /^[[:space:]]*$/) e--
		for (i = s; i <= e; i++) print l[i]
	}'
}

# drop_excluded <excluded-headings-file> — filters the section on stdin by the
# list excluded_headings built: a `###` heading (is_h3) whose trimmed text
# equals an entry starts a skipped subsection (Step 3 item 3's cut-time rule).
drop_excluded() {
	RELEASE_EXCLUSIONS="$1" awk "$EXCL_AWK"'
		BEGIN { load_excl(ENVIRON["RELEASE_EXCLUSIONS"]) }
		{ t = trim($0) }
		is_h3(t) { skip = (t in ex) }
		!skip { print }
	' | trim_edges
}

# has_content <file> [strict] — does the file carry a non-whitespace line other than a
# compare-shaped one? Clause (a) (composition drops compare-shaped CHANGELOG
# lines, so a section of only those has nothing to publish) and clause (b) (a
# stale trailer must not mask an empty body). Single awk pass: no SIGPIPE.
has_content() {
	# shellcheck disable=SC2016 # $0 belongs to awk.
	local mode="${2-}" verdict program='
		$0 ~ cre { next }
		/[^[:space:]]/ { f = 1; if (!strict) exit }
		END { if (strict) print f + 0; else exit !f }'
	if [[ "$mode" == strict ]]; then
		verdict="$(awk -v cre="$COMPARE_SHAPED_RE" -v strict=1 "$program" "$1")" || return 3
		case "$verdict" in
		1) return 0 ;;
		0) return 1 ;;
		*) return 3 ;;
		esac
	else
		awk -v cre="$COMPARE_SHAPED_RE" "$program" "$1"
	fi
}

utf8_line_ok() {
	local v="$1"
	# shellcheck disable=SC2053
	[[ "$v" == *$UTF8_HIGH* ]] || return 0
	v=${v//$'\xe0'[$'\xa0'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//$'\xed'[$'\x80'-$'\x9f'][$'\x80'-$'\xbf']/x}
	v=${v//[$'\xe1'-$'\xec'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//[$'\xee'-$'\xef'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//$'\xf0'[$'\x90'-$'\xbf'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//$'\xf4'[$'\x80'-$'\x8f'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//[$'\xf1'-$'\xf3'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf'][$'\x80'-$'\xbf']/x}
	v=${v//[$'\xc2'-$'\xdf'][$'\x80'-$'\xbf']/x}
	# shellcheck disable=SC2053
	[[ "$v" != *$UTF8_HIGH* ]]
}
# bytes_safe <file> [strict] — THE byte-safety predicate for bytes this skill
# PUBLISHES: NUL-free, valid UTF-8 (the scalar ranges editorial-preflight.sh,
# Step 4's checker, accepts: no overlong form, no surrogate, nothing past
# U+10FFFF). jq-free on purpose: resync-gate and body-check run in an
# untemplated repo without jq. Every step reads a file (tr/cmp, then bash
# `read` only after NUL is ruled out), never a pipe into an early-exiting
# reader. A file of only ASCII bytes takes the tr/cmp fast path.
# shellcheck disable=SC2154 # tmp is initialized by the caller.
bytes_safe() {
	local line mode="${2-}" rc
	tr -d '\000' <"$1" >"$tmp/safe-nonul" || { [[ "$mode" != strict ]] || return 3; }
	cmp -s "$tmp/safe-nonul" "$1" || {
		rc=$?
		[[ "$mode" != strict || "$rc" == 1 ]] || return 3
		return 1
	}
	tr -d '\200-\377' <"$1" >"$tmp/safe-ascii" || { [[ "$mode" != strict ]] || return 3; }
	cmp -s "$tmp/safe-ascii" "$1" && return 0
	rc=$?
	[[ "$mode" != strict || "$rc" == 1 ]] || return 3
	while IFS= read -r line || [[ -n "$line" ]]; do
		utf8_line_ok "$line" || return 1
	done <"$1" || { [[ "$mode" != strict ]] || return 3; }
	return 0
}
# section_block <version> <excluded-headings-file> [strict] — THE bytes Step 3 item 3
# publishes from the section: the RAW section bytes (SECTION_SRC=CHANGELOG_RAW,
# CRs kept, NUL as \377), the exclusions dropped (drop_excluded, the cut-time
# rule), every compare-shaped line dropped, edges trimmed. regen_block and
# section_publishable's byte test both read it, so the bytes validated are the
# bytes published.
section_block() {
	if [[ "${3-}" == strict && ! -o pipefail ]]; then
		(
			set -o pipefail
			section_block "$@"
		)
		return $?
	fi
	SECTION_SRC="$CHANGELOG_RAW" section "$1" "${3-}" | drop_excluded "$2" |
		awk -v cre="$COMPARE_SHAPED_RE" '$0 !~ cre' | trim_edges
}
# section_publishable <version> <excluded-headings-file> [strict] — Canonical Format
# item 2 clause (a), the skill's ONE publishable-content test: the CHANGELOG
# section (Step 1's exact+tolerant extraction) after drop_excluded, ignoring
# compare-shaped lines (has_content), is non-empty (else returns 1), AND the
# bytes Step 3 would publish from it (section_block) are NUL-free valid UTF-8
# (bytes_safe; else returns 2). A missing section and one emptied by
# exclusions both return 1. The byte test reads the publishable bytes only: a
# NUL in an excluded subsection, a dropped compare-shaped line, a header line
# or another release's section never reaches it. Contrast the OLD release
# body, which is classified with NUL mapped (normalise_body) and is never
# republished verbatim from a NUL-carrying copy. The single function behind
# the decisions that must agree: a2-classify's clause (a) (via
# body_invalid_reason), the resync-gate site (Step A4's offer gate and Step 3
# item 3's hard stop), resync-summary's both branches and body-check (again via
# body_invalid_reason).
# Strict callers also get 3 when evaluation fails before a content verdict.
section_publishable() {
	local f="$tmp/section-after-excl.txt" mode="${3-}" rc
	if [[ "$mode" == strict && ! -o pipefail ]]; then
		(
			set -o pipefail
			section_publishable "$@"
		)
		return $?
	fi
	section "$1" "$mode" | drop_excluded "$2" >"$f" || { [[ "$mode" != strict ]] || return 3; }
	has_content "$f" "$mode" || {
		rc=$?
		[[ "$mode" == strict ]] && return "$rc"
		return 1
	}
	section_block "$1" "$2" "$mode" >"$f.bytes" || { [[ "$mode" != strict ]] || return 3; }
	bytes_safe "$f.bytes" "$mode" || {
		rc=$?
		[[ "$rc" == 3 ]] && return 3
		return 2
	}
	return 0
}
