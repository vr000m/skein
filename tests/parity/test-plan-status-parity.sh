#!/usr/bin/env bash
# Three relations between the shipped plan template, the index lint's Status
# table and plan-view's STATUS_LEXICON:
#   1. every format-2 template word is a row of the lint table;
#   2. the lint table is exactly the template words plus the named format-1-only
#      words (FORMAT1_ONLY);
#   3. STATUS_LEXICON puts each lint-table word in the bucket its section implies,
#      except the named words the lexicon does not carry (LEXICON_UNKNOWN), which
#      must still classify as unknown so a change to that list fails here.
#
# The lint's table is read from `# table: <Status word> => <Section>` comment
# lines in scripts/lint-plan-index.sh, so this test and the lint share one source.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LINT="$ROOT_DIR/scripts/lint-plan-index.sh"
TEMPLATE="$ROOT_DIR/plugins/skein/skills/dev-plan/template.md"
GENERATE="$ROOT_DIR/plugins/skein/skills/plan-view/generate.py"

FORMAT1_ONLY=("Complete" "Completed" "Done")
LEXICON_UNKNOWN=("Completed" "Done")

pass_count=0
fail_count=0
pass() {
	echo "PASS: $*"
	pass_count=$((pass_count + 1))
}
fail() {
	echo "FAIL: $*" >&2
	fail_count=$((fail_count + 1))
}

in_list() { # <word> <list...>
	local w="$1" x
	shift
	for x in "$@"; do [[ "$x" == "$w" ]] && return 0; done
	return 1
}

# Template words: the `|`-separated list on the template's **Status** line.
template_words=()
tline="$(grep -m1 '^\*\*Status\*\*:' "$TEMPLATE" || true)"
while IFS= read -r w; do
	[[ -n "$w" ]] && template_words+=("$w")
done < <(printf '%s\n' "${tline#*:}" | tr '|' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')

# Lint table: parallel arrays of word and section.
table_words=()
table_sections=()
while IFS= read -r line; do
	body="${line#*# table:}"
	word="${body%%=>*}"
	section="${body#*=>}"
	word="$(printf '%s' "$word" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
	section="$(printf '%s' "$section" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
	table_words+=("$word")
	table_sections+=("$section")
done < <(grep '^# table:' "$LINT" 2>/dev/null || true)

if [[ "${#template_words[@]}" -eq 0 ]]; then
	fail "no words parsed from the template **Status** line"
fi
if [[ "${#table_words[@]}" -eq 0 ]]; then
	fail "no '# table: <word> => <Section>' lines found in scripts/lint-plan-index.sh"
fi

# Relation 1.
for w in ${template_words[@]+"${template_words[@]}"}; do
	if in_list "$w" ${table_words[@]+"${table_words[@]}"}; then
		pass "template word '$w' is a lint-table row"
	else
		fail "template word '$w' is not a lint-table row"
	fi
done

# Relation 2: table == template + FORMAT1_ONLY, in both directions.
for w in ${table_words[@]+"${table_words[@]}"}; do
	if in_list "$w" ${template_words[@]+"${template_words[@]}"} || in_list "$w" "${FORMAT1_ONLY[@]}"; then
		pass "lint-table word '$w' is a template word or a named format-1-only word"
	else
		fail "lint-table word '$w' is neither a template word nor in the format-1-only list"
	fi
done
for w in "${FORMAT1_ONLY[@]}"; do
	if in_list "$w" ${table_words[@]+"${table_words[@]}"}; then
		pass "format-1-only word '$w' is a lint-table row"
	else
		fail "format-1-only word '$w' is missing from the lint table"
	fi
done

# Relation 3: ask generate.py's own classifier, one word per line.
expected_buckets() { # <section> -> space-separated acceptable buckets
	case "$1" in
	"Planned") echo "planned" ;;
	"In Progress / Partially Shipped") echo "in-progress blocked partial" ;;
	"Shipped") echo "shipped" ;;
	"Paused / Abandoned") echo "paused" ;;
	*) echo "" ;;
	esac
}
classify() { # <word>
	python3 -I -B - "$GENERATE" "$1" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("plan_view_generate", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
sys.modules["plan_view_generate"] = mod
spec.loader.exec_module(mod)
print(mod._classify_status(sys.argv[2])[0])
PY
}
i=0
while [[ "$i" -lt "${#table_words[@]}" ]]; do
	w="${table_words[$i]}"
	section="${table_sections[$i]}"
	i=$((i + 1))
	got="$(classify "$w")"
	if in_list "$w" "${LEXICON_UNKNOWN[@]}"; then
		if [[ "$got" == unknown ]]; then
			pass "named exception '$w' classifies as unknown"
		else
			fail "named exception '$w' now classifies as '$got'; the exception list is stale"
		fi
		continue
	fi
	want="$(expected_buckets "$section")"
	if [[ -z "$want" ]]; then
		fail "'$w' maps to unrecognised section '$section'"
	elif [[ " $want " == *" $got "* ]]; then
		pass "'$w' ($section) classifies as '$got'"
	else
		fail "'$w' ($section) classifies as '$got', want one of: $want"
	fi
done

echo ""
echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$pass_count" -eq 0 ]]; then
	echo "FAIL: vacuous pass: no assertions ran" >&2
	exit 1
fi
[[ "$fail_count" -eq 0 ]]
