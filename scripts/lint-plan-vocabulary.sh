#!/usr/bin/env bash
# lint-plan-vocabulary.sh — plan header vocabulary and layout lint.
#
# Usage: scripts/lint-plan-vocabulary.sh [plans-dir]   (default docs/dev_plans)
#
# Strictness is keyed on the header field `**Plan format**: N` (absent means 1):
#
#   format 1  legacy lexicon by leading word (Not Started, In Progress, In Review,
#             Blocked, Paused, Shipped, Complete, Completed, Done, any suffix) in
#             the `**Status**:`, `**Status:**` or table-row form. An unmatched
#             leading word, or no Status line, is a NOTE on stderr and does not
#             fail. No old plan is edited.
#   format 2  `**Status**:` bold-line form, exactly one of Not Started | In
#             Progress | In Review | Blocked | Paused | Shipped, and the
#             `**Completed**:` rules below. `**Status:**` and table rows fail.
#   other     a non-integer fails as `invalid Plan format`; 0 or a number above
#             2 fails as `unknown Plan format`; two `**Plan format**` header
#             lines fail as `duplicate Plan format`.
#
# Format-2 `**Completed**:` (class: absent, empty, placeholder
# `YYYY-MM-DD (fill when done)`, date `YYYY-MM-DD`, other):
#
#   Status        absent  empty  placeholder  date  other
#   Shipped       fail    fail   fail         pass  fail
#   non-final     pass    fail   pass         fail  fail
#
# Exit 0 when clean, 1 with `FAIL: <file>: <reason>` lines. Skipped plans are
# `NOTE:` lines on stderr. A plan file is `[0-9]{8}-*.md`.
set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/plan-header.sh
source "$ROOT/scripts/lib/plan-header.sh"

PLANS_DIR="${1:-docs/dev_plans}"
LEGACY_WORDS=("Not Started" "In Progress" "In Review" "Blocked" "Paused" "Shipped" "Complete" "Completed" "Done")
FORMAT2_WORDS=("Not Started" "In Progress" "In Review" "Blocked" "Paused" "Shipped")
PLACEHOLDER='YYYY-MM-DD (fill when done)'

failures=0
fail() {
	printf 'FAIL: %s: %s\n' "$1" "$2"
	failures=$((failures + 1))
}
note() { printf 'NOTE: %s: %s\n' "$1" "$2" >&2; }

# leading_word_matches <status> <word...>: rc 0 when the status starts with a word
# and the word ends at the end of the value or at a non-letter.
leading_word_matches() {
	local status="$1" word rest
	shift
	for word in "$@"; do
		if [[ "$status" == "$word" ]]; then return 0; fi
		if [[ "$status" == "$word"* ]]; then
			rest="${status#"$word"}"
			if [[ ! "${rest:0:1}" =~ [A-Za-z] ]]; then return 0; fi
		fi
	done
	return 1
}

in_list() {
	local value="$1" item
	shift
	for item in "$@"; do
		[[ "$value" == "$item" ]] && return 0
	done
	return 1
}

completed_class() { # <present 0|1> <value>
	if [[ "$1" == 0 ]]; then
		echo absent
	elif [[ -z "$2" ]]; then
		echo empty
	elif [[ "$2" == "$PLACEHOLDER" ]]; then
		echo placeholder
	elif [[ "$2" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
		echo date
	else
		echo other
	fi
}

check_format2() {
	local file="$1" name="$2" status form cform completed present class final
	form="$(plan_header_field "$file" status-form)" || {
		fail "$name" "cannot read the Status line"
		return
	}
	case "$form" in
	bold) ;;
	none)
		fail "$name" "missing Status line (format 2 needs a bold-line **Status**: header)"
		return
		;;
	*)
		fail "$name" "Status must use the bold-line **Status**: form in format 2 (found the $form form)"
		return
		;;
	esac
	status="$(plan_header_field "$file" status)" || {
		fail "$name" "cannot read the Status line"
		return
	}
	if ! in_list "$status" "${FORMAT2_WORDS[@]}"; then
		fail "$name" "Status '$status' is not one of: ${FORMAT2_WORDS[*]}"
		return
	fi
	cform="$(plan_header_field "$file" completed-form)" || {
		fail "$name" "cannot read the Completed line"
		return
	}
	case "$cform" in
	bold | none) ;;
	*)
		fail "$name" "Completed must use the bold-line **Completed**: form in format 2 (found the $cform form)"
		return
		;;
	esac
	present=0
	completed=""
	if [[ "$cform" == bold ]]; then
		present=1
		completed="$(plan_header_field "$file" completed)" || {
			fail "$name" "cannot read the Completed line"
			return
		}
	fi
	class="$(completed_class "$present" "$completed")"
	final=0
	[[ "$status" == Shipped ]] && final=1
	if [[ "$final" == 1 ]]; then
		[[ "$class" == date ]] || fail "$name" "Shipped plan needs **Completed**: YYYY-MM-DD (found: $class)"
	else
		case "$class" in
		absent | placeholder) ;;
		*) fail "$name" "non-final Status '$status' needs no Completed date or the placeholder (found: $class)" ;;
		esac
	fi
}

check_format1() {
	local file="$1" name="$2" status rc=0
	status="$(plan_header_field "$file" status)" || rc=$?
	if [[ "$rc" -gt 1 ]]; then
		fail "$name" "cannot read the Status line"
		return
	fi
	if [[ "$rc" -eq 1 ]]; then
		note "$name" "format 1, no Status line; skipped"
		return
	fi
	if ! leading_word_matches "$status" "${LEGACY_WORDS[@]}"; then
		note "$name" "format 1, Status leading word not in the legacy lexicon: $status"
	fi
}

shopt -s nullglob
plans=("$PLANS_DIR"/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-*.md)
if [[ "${#plans[@]}" -eq 0 ]]; then
	echo "lint-plan-vocabulary: no plans under $PLANS_DIR" >&2
	exit 1
fi

for file in "${plans[@]}"; do
	name="$(basename "$file")"
	count="$(plan_header_field "$file" format-count)"
	if [[ "$count" -gt 1 ]]; then
		fail "$name" "duplicate Plan format"
		continue
	fi
	if [[ "$count" -eq 0 ]]; then
		format=1
	else
		raw="$(plan_header_field "$file" format)"
		if [[ ! "$raw" =~ ^[0-9]+$ ]]; then
			fail "$name" "invalid Plan format: '$raw'"
			continue
		fi
		format="$(plan_header_format_int "$raw")"
	fi
	case "$format" in
	1) check_format1 "$file" "$name" ;;
	2) check_format2 "$file" "$name" ;;
	*) fail "$name" "unknown Plan format: $raw" ;;
	esac
done

if [[ "$failures" -gt 0 ]]; then
	exit 1
fi
