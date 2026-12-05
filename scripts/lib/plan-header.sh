#!/usr/bin/env bash
# plan-header.sh — shared plan header reader for the plan lints. Source it.
#
# A plan's header block is the text above the first unfenced `## ` heading (or
# above the review marker line when there is no heading). Fenced lines are
# skipped. The bold-line `**Status**:` and `**Completed**:` line numbers come
# from the one locator in scripts/marker.py (`lifecycle_line_numbers`); this
# file adds no second locator for those lines. The forms the locator does not
# match (`**Status:**`, a table row) are read here for the lints only, with the
# precedence bold-line, then `**Status:**`, then table row.
#
#   plan_header_field <file> <field>
#     status | completed        value of the field (any form); rc 1 when absent
#     status-form | completed-form   bold | colon | table | none
#     format                    the first `**Plan format**` value; rc 1 when absent
#     format-count              how many `**Plan format**` lines the header holds
#
# Values are trimmed of surrounding blanks and any trailing CR.

_PLAN_HEADER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_PLAN_HEADER_MARKER_PY="$_PLAN_HEADER_DIR/../marker.py"

# _plan_header_block <file>: unfenced header lines as "<line-no><TAB><line>".
_plan_header_block() {
	awk '
		/^ ? ? ?(```|~~~)/ { fence = !fence; next }
		fence { next }
		/^## / { exit }
		/^<!-- reviewed:/ { exit }
		{ printf "%d\t%s\n", NR, $0 }
	' "$1"
}

# _plan_header_trim: trim blanks and a trailing CR from each stdin line.
_plan_header_trim() {
	sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# _plan_header_locator <file>: "<status-line> <completed-line>", 0 for none.
_plan_header_locator() {
	python3 -I -B -S - "$1" "$_PLAN_HEADER_DIR/.." <<'PY'
import sys

sys.path.insert(0, sys.argv[2])
import marker

status, completed = marker.lifecycle_line_numbers(sys.argv[1])
print(status or 0, completed or 0)
PY
}

# _plan_header_bold_value <file> <line-no> <name>: the value on a located line.
_plan_header_bold_value() {
	sed -n "${2}p" "$1" | sed -e "s/^\\*\\*${3}\\*\\*://" | _plan_header_trim
}

# _plan_header_form_value <file> <name> colon|table: value in a non-bold form.
_plan_header_form_value() {
	local block
	block="$(_plan_header_block "$1")"
	case "$3" in
	colon)
		printf '%s\n' "$block" | cut -f2- |
			sed -n -e "s/^\\*\\*${2}:\\*\\*//p" | head -n 1 | _plan_header_trim
		;;
	table)
		printf '%s\n' "$block" | cut -f2- |
			awk -F'|' -v name="$2" '
				$0 ~ "^\\|[ \t]*\\*\\*" name "\\*\\*[ \t]*\\|" { print $3; exit }
			' | _plan_header_trim
		;;
	esac
}

# _plan_header_form_present <file> <name> colon|table: rc 0 when the form is there.
_plan_header_form_present() {
	local block
	block="$(_plan_header_block "$1" | cut -f2-)"
	case "$3" in
	colon) printf '%s\n' "$block" | grep -q "^\\*\\*${2}:\\*\\*" ;;
	table) printf '%s\n' "$block" | grep -q "^|[[:space:]]*\\*\\*${2}\\*\\*[[:space:]]*|" ;;
	esac
}

# _plan_header_lifecycle <file> Status|Completed <value|form>
_plan_header_lifecycle() {
	local file="$1" name="$2" want="$3" lines n
	# rc 3 when the locator cannot run (Python older than 3.11, a plan that is
	# not UTF-8): the lints must not read a Status from an empty answer, which
	# would hand back the whole file and let a Shipped plan with open boxes pass.
	if ! lines="$(_plan_header_locator "$file")" || [[ ! "$lines" =~ ^[0-9]+\ [0-9]+$ ]]; then
		echo "plan-header: cannot locate the Status and Completed lines in $file (marker.py needs Python 3.11+ and a UTF-8 plan)" >&2
		return 3
	fi
	if [[ "$name" == Status ]]; then n="${lines%% *}"; else n="${lines##* }"; fi
	if [[ "$n" != 0 ]]; then
		[[ "$want" == form ]] && echo bold && return 0
		_plan_header_bold_value "$file" "$n" "$name"
		return 0
	fi
	if _plan_header_form_present "$file" "$name" colon; then
		[[ "$want" == form ]] && echo colon && return 0
		_plan_header_form_value "$file" "$name" colon
		return 0
	fi
	if _plan_header_form_present "$file" "$name" table; then
		[[ "$want" == form ]] && echo table && return 0
		_plan_header_form_value "$file" "$name" table
		return 0
	fi
	[[ "$want" == form ]] && echo none && return 0
	return 1
}

# plan_header_format_int <digits>: the integer value of a digits-only
# `**Plan format**` value. More than 9 significant digits cannot be a real format
# and would wrap bash's 64-bit arithmetic (18446744073709551618 reads as 2), so
# those map to 999999999, an unknown format.
plan_header_format_int() {
	local digits="$1"
	digits="${digits#"${digits%%[!0]*}"}"
	if [[ "${#digits}" -gt 9 ]]; then
		echo 999999999
	else
		echo $((10#${digits:-0}))
	fi
}

# plan_header_field returns 0 with the value, 1 when the field is absent, 2 for
# an unknown field and 3 when the Status/Completed locator cannot run.
plan_header_field() {
	local file="$1" field="$2"
	case "$field" in
	status) _plan_header_lifecycle "$file" Status value ;;
	completed) _plan_header_lifecycle "$file" Completed value ;;
	status-form) _plan_header_lifecycle "$file" Status form ;;
	completed-form) _plan_header_lifecycle "$file" Completed form ;;
	format)
		local values
		values="$(_plan_header_block "$file" | cut -f2- |
			sed -n -e 's/^\*\*Plan format\*\*:\(.*\)$/\1/p' -e 's/^\*\*Plan format:\*\*\(.*\)$/\1/p')"
		[[ -n "$values" ]] || return 1
		printf '%s\n' "$values" | head -n 1 | _plan_header_trim
		;;
	format-count)
		_plan_header_block "$file" | cut -f2- |
			grep -c -e '^\*\*Plan format\*\*:' -e '^\*\*Plan format:\*\*' || true
		;;
	*)
		echo "plan_header_field: unknown field: $field" >&2
		return 2
		;;
	esac
}
