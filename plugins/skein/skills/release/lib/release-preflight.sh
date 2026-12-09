#!/bin/bash
# Use system Bash directly because the fixed minimal PATH need not contain bash.
# Check an explicit release target without changing the checkout or its refs.
set -uo pipefail
export LC_ALL=C

lib_dir=${BASH_SOURCE[0]%/*}
[[ "$lib_dir" != "${BASH_SOURCE[0]}" ]] || lib_dir=.
# shellcheck source=plugins/skein/skills/release/lib/release-common.sh
. "$lib_dir/release-common.sh"

script=release-preflight
site='' repo='' head_sha='' version='' changelog='' section_out=''
case_name=untemplated rows='' failed_gate='' jq_path=''
repo_root='' repo_git_dir='' repo_common_dir=''
tmp='' cleanup_failed=''

cleanup_section() {
	local scratch="$tmp"
	[[ -n "$scratch" ]] || return 0
	trap - EXIT
	if rm -rf -- "$scratch" && [[ ! -e "$scratch" && ! -L "$scratch" ]]; then
		tmp=''
		return 0
	fi
	cleanup_failed=1
	return 1
}

interrupt_cleanup() {
	# The foreground rm may have received the same signal. Retry with the
	# retained path and suppress re-entry until this final attempt exits.
	trap '' HUP INT TERM
	cleanup_section
	exit "$1"
}

abort() {
	local code="$1" decision="$2" gate="$3" detail="$4" report_rows=null
	if [[ -z "$cleanup_failed" ]] && ! cleanup_section; then
		printf '%s.sh: %s\n' "$script" "$detail" >&2
		code=2 decision=environment-failure gate=scratch-unavailable detail='Could not remove the section scratch directory'
	fi
	case "$site" in preflight | step4-manifest) ;; *) site=unknown ;; esac
	if [[ "$decision" == environment-failure ]]; then
		[[ -z "$rows" ]] || report_rows="[$rows]"
	else
		gate="${failed_gate:-$gate}"
	fi
	printf '%s.sh: %s\n' "$script" "$detail" >&2
	release_emit "$script" "${site:-unknown}" "$decision" "$code" "$gate" "$report_rows" "$case_name"
	exit "$code"
}

usage() {
	abort 1 gate-failed bad-arguments "$1"
}

environment_failure() {
	abort 2 environment-failure "$1" "$2"
}

add_row() {
	local check="$1" status="$2" detail="$3" row
	[[ "$status" != fail || -n "$failed_gate" ]] || failed_gate="$check"
	printf -v row '{"check":"%s","status":"%s","detail":"%s"}' \
		"$(release_json_escape "$check")" "$(release_json_escape "$status")" "$(release_json_escape "$detail")"
	rows+="${rows:+,}$row"
}

seen=' '
while (($#)); do
	[[ $# -ge 2 && "$seen" != *" $1 "* ]] || usage 'Missing argument value or repeated option'
	case "$1" in
	--site) site="$2" ;;
	--repo) repo="$2" ;;
	--head-sha) head_sha="$2" ;;
	--version) version="$2" ;;
	--changelog) changelog="$2" ;;
	--section-out) section_out="$2" ;;
	*) usage 'Unknown option' ;;
	esac
	seen+="$1 "
	shift 2
done
case "$site" in
preflight) [[ -n "$changelog" ]] || usage '--changelog is required at preflight' ;;
step4-manifest)
	[[ "$seen" != *' --changelog '* && "$seen" != *' --section-out '* ]] || usage 'Section options require --site preflight'
	;;
*)
	site=unknown
	usage '--site must be preflight or step4-manifest'
	;;
esac
[[ "$seen" != *' --section-out '* || -n "$section_out" ]] || usage '--section-out requires a path'
semver='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$version" =~ $semver ]] || usage '--version must be a strict X.Y.Z'
[[ "$head_sha" =~ ^[0-9a-fA-F]{40}$ ]] || usage '--head-sha must be a full 40-hex commit SHA'
[[ -n "$repo" ]] || usage '--repo is required'
[[ -d "$repo" ]] || environment_failure repo-unreadable '--repo must be a directory'
release_require_exe RELEASE_GIT || environment_failure git-unresolvable 'RELEASE_GIT must be an absolute, non-symlink executable path'

need_jq() {
	[[ -z "$jq_path" ]] || return 0
	release_require_exe RELEASE_JQ || environment_failure jq-unresolvable 'RELEASE_JQ must be an absolute, non-symlink executable path'
	jq_path="$RELEASE_JQ"
}

# Git settings can override both repository discovery and read commands.
while IFS= read -r git_setting; do
	unset "$git_setting"
done < <(compgen -e GIT_)
unset SECTION_SRC

g() {
	# Keep protected safe.directory settings. Git 2.31's tr2_sysenv.c gives
	# nonempty environment values precedence over config; Trace2 ignores -c.
	GIT_TRACE2=0 GIT_TRACE2_PERF=0 GIT_TRACE2_EVENT=0 GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 \
		"$RELEASE_GIT" --no-pager --no-replace-objects --no-optional-locks -C "$repo" "$@"
}

list_tag_refs() {
	local diagnostics
	# Git can exit 0 after omitting a broken ref. Promote any diagnostic to
	# failure without mixing stderr into the ref names or parsing its wording.
	# The sentinel preserves trailing blank records through command substitution.
	{
		diagnostics="$(
			g for-each-ref --format='%(refname)' -- "$1" 2>&1 >&3 &&
				printf '\001'
		)" || return 1
	} 3>&1
	[[ "$diagnostics" == $'\001' ]] && printf '\001'
}

read_target_oid() {
	local diagnostics
	{
		diagnostics="$(g rev-parse --verify --end-of-options "${head_sha}^{commit}" 2>&1 >&3)"
	} 3>&1 && return 0
	case $'\n'"$diagnostics" in
	*$'\n''fatal: detected dubious ownership in repository '* | *$'\n''fatal: unsafe repository ('*)
		printf '%s.sh: Git rejected repository ownership. Check safe.directory.\n' "$script" >&2
		;;
	esac
	return 1
}

if ! target_oid="$(read_target_oid)" || ! (
	shopt -s nocasematch
	[[ "$target_oid" == "$head_sha" ]]
); then
	environment_failure target-unreadable 'Could not read the target commit'
fi
head_sha="$target_oid"

plugin_path='^plugins/[^/]+/\.(claude|codex)-plugin/plugin\.json$'
manifest_entries=()
template_entry='' lock_entry='' tree_complete=''
while IFS= read -r -d '' entry; do
	if [[ -z "$entry" ]]; then
		tree_complete=1
		break
	fi
	path="${entry#*$'\t'}"
	case "$path" in
	.claude-plugin/plugin.json | package.json) manifest_entries+=("$entry") ;;
	.release-template.json)
		template_entry="$entry"
		case_name=templated
		;;
	uv.lock) lock_entry="$entry" ;;
	*)
		if [[ "$path" =~ $plugin_path ]]; then
			manifest_entries+=("$entry")
		fi
		;;
	esac
done < <(g ls-tree -rtz --full-tree "$head_sha" -- .claude-plugin plugins package.json .release-template.json uv.lock 2>/dev/null && printf '\0')
[[ -n "$tree_complete" ]] || environment_failure target-unreadable 'Could not list the target commit tree'

read_entry() {
	local metadata="${1%%$'\t'*}"
	entry_mode="${metadata%% *}"
	entry_blob="${metadata##* }"
	entry_path="${1#*$'\t'}"
}

# The same parser context supplied to the section helpers by resync-gate.
VH_AWK_ARGS=(-v 'vhs=^ ? ? ?##[[:space:]]*[[]' -v $'vhed=\xe2\x80\x93')
VH_AWK='function squash(s) { gsub(/[[:space:]]/, "", s); return s }
function is_vh(l,   s, rest) {
	if (l !~ vhs) return 0
	s = squash(l)
	if (!match(s, /^##\[([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?|Unreleased)\]/)) return 0
	rest = substr(s, RLENGTH + 1)
	return rest == "" || substr(rest, 1, 1) == "-" || index(rest, vhed) == 1
}
function is_boundary(l,   s, j, rest) {
	if (is_vh(l)) return 1
	if (l !~ vhs) return 0
	s = substr(squash(l), 4)
	j = index(s, "]")
	if (j < 2) return 0
	rest = substr(s, j + 1)
	return substr(rest, 1, 1) == "-" || index(rest, vhed) == 1
}'
TRIM_AWK='function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }'
# Unlike the resolver, preflight's EXCL_AWK propagates exclusion-list read errors.
EXCL_AWK="$TRIM_AWK"'
function load_excl(f, l, rc) { while ((rc = getline l < f) > 0) ex[l] = 1; if (rc < 0) exit 2 }
function is_h3(t) { return t ~ /^###([[:space:]]|$)/ }'
COMPARE_SHAPED_RE='^[*][*]Full (diff|changelog):[*][*]'
UTF8_HIGH=$'[\x80-\xff]'

outside_repo() {
	local dir="$1"
	while :; do
		[[ ! "$dir" -ef "$repo_root" && ! "$dir" -ef "$repo_git_dir" && ! "$dir" -ef "$repo_common_dir" ]] || return 1
		[[ "$dir" != / ]] || return 0
		dir="${dir%/*}"
		dir="${dir:-/}"
	done
}

resolve_repo_dirs() {
	local bare
	if repo_root="$(g rev-parse --show-toplevel 2>/dev/null && printf '\001')"; then
		repo_root="${repo_root%$'\n\001'}"
		[[ "$repo_root" == /* && -d "$repo_root" ]] ||
			environment_failure repo-unreadable 'Could not resolve the repository worktree'
	else
		bare="$(g rev-parse --is-bare-repository 2>/dev/null)" && [[ "$bare" == true ]] ||
			environment_failure repo-unreadable 'Could not resolve the repository worktree'
		repo_root="$repo"
	fi
	repo_git_dir="$(g rev-parse --absolute-git-dir 2>/dev/null && printf '\001')" ||
		environment_failure repo-unreadable 'Could not resolve the repository metadata directory'
	repo_git_dir="${repo_git_dir%$'\n\001'}"
	[[ "$repo_git_dir" == /* && -d "$repo_git_dir" ]] ||
		environment_failure repo-unreadable 'Could not resolve the repository metadata directory'
	repo_common_dir="$(g rev-parse --path-format=absolute --git-common-dir 2>/dev/null && printf '\001')" ||
		environment_failure repo-unreadable 'Could not resolve the common Git directory'
	repo_common_dir="${repo_common_dir%$'\n\001'}"
	[[ "$repo_common_dir" == /* && -d "$repo_common_dir" ]] ||
		environment_failure repo-unreadable 'Could not resolve the common Git directory'
}

prepare_section() {
	local scratch_parent scratch_path line
	[[ -n "${repo_root:-}" ]] || resolve_repo_dirs
	scratch_parent="$(release_physical_dir "${TMPDIR:-/tmp}")" ||
		environment_failure scratch-unavailable 'Could not resolve the section scratch parent'
	scratch_parent="${scratch_parent%$'\001'}"
	outside_repo "$scratch_parent" || environment_failure scratch-unavailable 'Section scratch space must be outside the repository'
	# Bash can deliver a pending trap as soon as the command substitution returns.
	# Assign the cleanup path only after the substitution has verified it.
	trap cleanup_section EXIT
	trap 'interrupt_cleanup 129' HUP
	trap 'interrupt_cleanup 130' INT
	trap 'interrupt_cleanup 143' TERM
	tmp="$(
		scratch_path="$(mktemp -d "$scratch_parent/release-preflight.XXXXXX")" &&
			[[ "$scratch_path" == "$scratch_parent"/release-preflight.* && -d "$scratch_path" ]] &&
			printf '%s' "$scratch_path"
	)" || environment_failure scratch-unavailable 'Could not allocate section scratch space'
	CHANGELOG_LF="$tmp/changelog-lf.txt"
	CHANGELOG_RAW="$tmp/changelog-raw.txt"
	exclusions="$tmp/exclusions.txt"
	# Both section views avoid NUL truncation in awk. The raw view preserves CRs
	# and marks NULs with an invalid UTF-8 byte, as resync-gate does.
	tr '\000' '\377' <"$changelog" >"$CHANGELOG_RAW" ||
		environment_failure changelog-unreadable 'Could not read the CHANGELOG'
	(
		while IFS= read -r line || [[ -n "$line" ]]; do
			printf '%s\n' "${line%$'\r'}" || exit 1
		done
	) <"$CHANGELOG_RAW" >"$CHANGELOG_LF" ||
		environment_failure scratch-unavailable 'Could not prepare the normalized CHANGELOG'
	: >"$exclusions" || environment_failure scratch-unavailable 'Could not initialize the exclusion list'
}

read_exclusions() {
	local template_file="$tmp/template.json" gate rc=0
	[[ -n "$template_entry" ]] || return 0
	need_jq
	read_entry "$template_entry"
	if [[ "$entry_mode" != 100644 && "$entry_mode" != 100755 ]]; then
		add_row changelog-section fail 'Committed .release-template.json is not a regular-file blob'
		return 1
	fi
	g cat-file blob "$entry_blob" >"$template_file" 2>/dev/null ||
		environment_failure template-unreadable 'Could not read the committed template'
	gate="$(release_validate_gates "$jq_path" "$template_file" strict)" || rc=$?
	case "$rc" in
	0) ;;
	1)
		add_row changelog-section fail "Committed .release-template.json failed validation ($gate)"
		return 1
		;;
	3) environment_failure template-unreadable 'Could not check the committed template bytes' ;;
	4) environment_failure scratch-unavailable 'Section scratch directory is unavailable for template validation' ;;
	*) environment_failure jq-unresolvable 'RELEASE_JQ did not return a valid template verdict' ;;
	esac
	excluded_headings "$jq_path" "$template_file" >"$exclusions" ||
		environment_failure template-unreadable 'Could not read committed excluded_sections'
}

validate_section_out() {
	local dir leaf
	case "$section_out" in
	*/*)
		dir="${section_out%/*}"
		leaf="${section_out##*/}"
		;;
	*)
		dir=.
		leaf="$section_out"
		;;
	esac
	dir="$(release_physical_dir "${dir:-/}")" ||
		environment_failure section-out-unavailable 'Could not resolve the --section-out parent'
	dir="${dir%$'\001'}"
	outside_repo "$dir" || usage '--section-out must be outside the repository'
	section_out="$dir/$leaf"
	[[ -n "$leaf" && ! -e "$section_out" && ! -L "$section_out" ]] ||
		usage '--section-out requires a new file path'
}

write_section() {
	local content
	content="$(section_block "$version" "$exclusions" strict && printf '\001')" ||
		environment_failure section-out-unavailable 'Could not extract the filtered section'
	(
		set -o noclobber
		printf '%s' "${content%$'\001'}" >"$section_out"
	) ||
		environment_failure section-out-unavailable 'Could not write the filtered section'
}

check_changelog() {
	local section_rc=0 parent="$changelog"
	if [[ -n "$template_entry" ]]; then
		need_jq
	fi
	if [[ ! -e "$changelog" && ! -L "$changelog" ]]; then
		# A failed existence test also covers paths hidden by an unsearchable directory.
		while [[ "$parent" != . && "$parent" != / && ! -e "$parent" && ! -L "$parent" ]]; do
			case "$parent" in
			*/*)
				parent="${parent%/*}"
				parent="${parent:-/}"
				;;
			*) parent=. ;;
			esac
		done
		[[ -d "$parent" && -x "$parent" ]] ||
			environment_failure changelog-unreadable 'Could not resolve the CHANGELOG path'
		add_row changelog-section fail "Missing CHANGELOG section for $version. Run /update-docs."
		return 0
	fi
	[[ -f "$changelog" && -r "$changelog" ]] ||
		environment_failure changelog-unreadable 'Could not read the CHANGELOG'
	prepare_section
	read_exclusions || return 0
	section_publishable "$version" "$exclusions" strict || section_rc=$?
	case "$section_rc" in
	0)
		add_row changelog-section ok "Publishable CHANGELOG section for $version"
		if [[ -n "$section_out" ]]; then
			write_section
		fi
		;;
	1) add_row changelog-section fail "Missing or empty CHANGELOG section for $version. Run /update-docs." ;;
	2) add_row changelog-section fail "CHANGELOG section for $version is not NUL-free UTF-8. Run /update-docs." ;;
	*) environment_failure changelog-unreadable 'Could not evaluate the CHANGELOG section' ;;
	esac
}

# Count top-level version keys before jq can collapse duplicates. This also
# lets a versionless package.json stay outside the pinned jq dependency.
scan_manifest() {
	local text="$1" token state=value stack=''
	local space=$'^[ \t\r\n]*'
	# Validate surrogate pairs before the versionless package path can skip jq.
	local unicode='u([0-9a-cA-Ce-fE-F][0-9a-fA-F]{3}|[dD][0-7][0-9a-fA-F]{2}|[dD][89aAbB][0-9a-fA-F]{2}\\u[dD][c-fC-F][0-9a-fA-F]{2})'
	local string='"([^"\\]|\\(["\\/bfnrt]|'"$unicode"'))*"'
	local number='-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?'
	local token_pattern="$space($string|$number|true|false|null|[][{},:])"
	local version_key='^"(v|\\u0076)(e|\\u0065)(r|\\u0072)(s|\\u0073)(i|\\u0069)(o|\\u006[fF])(n|\\u006[eE])"$'
	version_count=0
	[[ "$text" =~ ${space}[{] ]] || return 1
	utf8_line_ok "$text" || return 1
	while [[ "$text" =~ $token_pattern ]]; do
		token="${BASH_REMATCH[1]}"
		text="${text:${#BASH_REMATCH[0]}}"
		[[ "$token" != *[$'\001'-$'\037']* ]] || return 1
		case "$state:$token" in
		object-first:\"* | object-key:\"*)
			if [[ "$stack" == o && "$token" =~ $version_key ]]; then
				version_count=$((version_count + 1))
			fi
			state='colon'
			;;
		colon:: | array-next:,) state=value ;;
		object-next:,) state=object-key ;;
		object-first:\} | object-next:\} | array-first:\] | array-next:\])
			stack="${stack%?}"
			state=after
			;;
		value:\{ | array-first:\{)
			stack+=o
			state=object-first
			;;
		value:\[ | array-first:\[)
			stack+=a
			state=array-first
			;;
		value:\"* | value:[0-9-]* | value:true | value:false | value:null | \
			array-first:\"* | array-first:[0-9-]* | array-first:true | array-first:false | array-first:null)
			state=after
			;;
		*) return 1 ;;
		esac
		if [[ "$state" == after ]]; then
			case "$stack" in
			*o) state=object-next ;;
			*a) state=array-next ;;
			'') state='done' ;;
			esac
		fi
	done
	[[ "$state" == 'done' && "$text" =~ $space$ ]]
}

check_manifests() {
	local entry bytes path_display verdict package_detail='' package_warning='' problems='' count=0 rc
	local blob_size too_large manifest_limit=131072
	local target_ref="refs/tags/v${version}" found_refs ref found_ref='' target_oid
	local scope='Only committed files were checked.'
	if [[ "$site" == preflight ]]; then
		found_refs="$(list_tag_refs "$target_ref")" ||
			environment_failure tags-unreadable 'Could not check the local target tag'
		if [[ "$found_refs" != $'\001' ]]; then
			# A literal for-each-ref pattern lists descendants as well as the exact ref.
			while IFS= read -r ref; do
				case "$ref" in
				"$target_ref")
					[[ -z "$found_ref" ]] || environment_failure tags-unreadable 'Could not check the local target tag'
					found_ref="$ref"
					;;
				"$target_ref"/*)
					[[ "$ref" != *[[:cntrl:]]* ]] || environment_failure tags-unreadable 'Could not check the local target tag'
					;;
				*) environment_failure tags-unreadable 'Could not check the local target tag' ;;
				esac
			done <<<"${found_refs%$'\n\001'}"
		fi
		if [[ -n "$found_ref" ]]; then
			target_oid="$(g rev-parse --verify --quiet "${found_ref}^{object}" 2>/dev/null)" &&
				[[ "$target_oid" =~ ^[0-9a-fA-F]{40}$ ]] ||
				environment_failure tags-unreadable 'Could not check the local target tag'
			add_row manifest-versions skip "Local tag v$version already exists. $scope"
			return 0
		fi
	fi
	for entry in ${manifest_entries[@]+"${manifest_entries[@]}"}; do
		read_entry "$entry"
		printf -v path_display '%q' "$entry_path"
		if [[ "$entry_mode" != 100644 && "$entry_mode" != 100755 ]]; then
			problems+="${problems:+; }$path_display is not a regular-file blob"
			continue
		fi
		blob_size="$(g cat-file -s "$entry_blob" 2>/dev/null)" &&
			[[ "$blob_size" =~ ^(0|[1-9][0-9]*)$ ]] ||
			environment_failure manifest-unreadable "Could not read the committed manifest $path_display"
		if ((${#blob_size} > ${#manifest_limit} || blob_size > manifest_limit)); then
			too_large="$path_display is too large to scan ($blob_size bytes, limit $manifest_limit)"
			if [[ "$entry_path" == package.json ]]; then
				package_warning="$too_large"
				package_detail="$package_warning"
			else
				problems+="${problems:+; }$too_large"
			fi
			continue
		fi
		if [[ "$entry_path" != package.json ]]; then
			need_jq
		fi
		bytes="$(
			g cat-file blob "$entry_blob" 2>/dev/null | (
				if IFS= read -r -d '' raw; then
					# Drain after a NUL so SIGPIPE cannot mask a malformed blob as a Git failure.
					while IFS= read -r -d '' raw; do :; done
					exit 1
				fi
				printf '%s' "$raw"
			)
			read_status=("${PIPESTATUS[@]}")
			((read_status[0] == 0)) || exit 2
			exit "${read_status[1]}"
		)"
		rc=$?
		((rc != 2)) || environment_failure manifest-unreadable "Could not read the committed manifest $path_display"
		if ((rc != 0)) || ! scan_manifest "$bytes"; then
			problems+="${problems:+; }$path_display is not a readable JSON object"
			continue
		fi
		if [[ "$entry_path" == package.json && "$version_count" == 0 ]]; then
			continue
		fi
		need_jq
		count=$((count + 1))
		if ((version_count > 1)); then
			problems+="${problems:+; }$path_display has a duplicate version key"
			continue
		fi
		# Keep a differing package version JSON-quoted so control bytes survive the shell.
		# The scanner has already checked the JSON syntax. A jq parser error
		# here (e.g. its nesting limit) must not stand in for a version verdict.
		# jq can stop before draining trailing whitespace. Its status alone determines the verdict.
		# shellcheck disable=SC2016 # $want and $path are jq variables.
		verdict="$("$jq_path" -nce --arg want "$version" --arg path "$entry_path" '
			input | if .version == $want then true
			elif $path == "package.json" and (.version | type) == "string" then .version
			else false end
		' 2>/dev/null < <(printf '%s' "$bytes" 2>/dev/null))"
		rc=$?
		case "$rc:$verdict" in
		0:true)
			if [[ "$entry_path" == package.json ]]; then
				package_detail="${path_display} has version \"$version\""
			fi
			;;
		0:\"*\")
			[[ "$entry_path" == package.json && "$verdict" != *$'\n'* ]] ||
				environment_failure jq-unresolvable 'RELEASE_JQ did not return a valid manifest verdict'
			package_warning="${path_display} has version $verdict, expected \"$version\""
			package_detail="$package_warning"
			;;
		1:false) problems+="${problems:+; }$path_display must have a version string equal to $version" ;;
		*) environment_failure jq-unresolvable 'RELEASE_JQ did not return a valid manifest verdict' ;;
		esac
	done
	if [[ -n "$problems" ]]; then
		problems+="${package_detail:+; $package_detail}"
		add_row manifest-versions fail "$problems. $scope"
	elif [[ -n "$package_warning" ]]; then
		add_row manifest-versions warn "$package_warning. $scope"
	elif ((count == 0)); then
		add_row manifest-versions skip "No version manifests found. $scope"
	else
		add_row manifest-versions ok "All $count version manifests match $version. $scope"
	fi
}

semver_less() {
	local -a left right
	local IFS=. i a b
	read -r -a left < <(printf '%s\n' "$1")
	read -r -a right < <(printf '%s\n' "$2")
	# Compare equal-length digit strings lexically to avoid integer overflow.
	for i in 0 1 2; do
		a="${left[i]}" b="${right[i]}"
		((${#a} == ${#b})) || {
			((${#a} < ${#b}))
			return
		}
		[[ "$a" == "$b" ]] || {
			[[ "$a" < "$b" ]]
			return
		}
	done
	return 1
}

check_lockfile() {
	local tags ref tag_prefix=refs/tags/v candidate prev='' prev_ref prev_type prev_sha label ancestor_rc lock_rc project_rc
	if [[ -z "$lock_entry" || "$lock_entry" == '040000 '* ]]; then
		add_row lockfile-churn skip 'No tracked uv.lock at the target commit'
		return 0
	fi
	tags="$(list_tag_refs refs/tags)" ||
		environment_failure tags-unreadable 'Could not list local tags'
	if [[ "$tags" != $'\001' ]]; then
		while IFS= read -r ref; do
			[[ "$ref" == refs/tags/* && "$ref" != *[[:cntrl:]]* ]] ||
				environment_failure tags-unreadable 'Could not list local tags'
			[[ "$ref" == "$tag_prefix"* ]] || continue
			candidate="${ref#"$tag_prefix"}"
			[[ "$candidate" =~ $semver ]] || continue
			semver_less "$candidate" "$version" || continue
			if [[ -z "$prev" ]] || semver_less "$prev" "$candidate"; then
				prev="$candidate"
			fi
		done <<<"${tags%$'\n\001'}"
	fi
	if [[ -z "$prev" ]]; then
		add_row lockfile-churn skip 'No earlier local release tag'
		return 0
	fi
	label="v$prev (local tag, unverified against origin)"
	prev_ref="$tag_prefix$prev"
	prev_type="$(g cat-file -t "${prev_ref}^{}" 2>/dev/null)" ||
		environment_failure tags-unreadable "Could not resolve $label to a commit"
	case "$prev_type" in
	commit)
		prev_sha="$(g rev-parse --verify "${prev_ref}^{commit}" 2>/dev/null)" &&
			[[ "$prev_sha" =~ ^[0-9a-fA-F]{40}$ ]] ||
			environment_failure tags-unreadable "Could not resolve $label to a commit"
		g merge-base --is-ancestor "$prev_sha" "$head_sha" >/dev/null 2>&1
		ancestor_rc=$?
		;;
	tree | blob) ancestor_rc=1 ;;
	*) environment_failure tags-unreadable "Could not resolve $label to a commit" ;;
	esac
	case "$ancestor_rc" in
	0) ;;
	1)
		add_row lockfile-churn skip "$label could not be verified as an ancestor of the target commit"
		return 0
		;;
	*) environment_failure tags-unreadable "Could not check the ancestry of $label" ;;
	esac
	g diff-tree --quiet --no-ext-diff --no-textconv --ignore-submodules=none "$prev_sha" "$head_sha" -- ':(top,literal)uv.lock' >/dev/null 2>&1
	lock_rc=$?
	g diff-tree --quiet --no-ext-diff --no-textconv --ignore-submodules=none "$prev_sha" "$head_sha" -- ':(top,literal)pyproject.toml' >/dev/null 2>&1
	project_rc=$?
	((lock_rc <= 1 && project_rc <= 1)) ||
		environment_failure lockfile-unreadable "Could not compare tracked files with $label"
	if ((lock_rc == 1 && project_rc == 0)); then
		add_row lockfile-churn warn "uv.lock changed without a pyproject.toml change since $label"
	else
		add_row lockfile-churn ok "No unrelated uv.lock churn since $label"
	fi
}

if [[ "$site" == preflight ]]; then
	if [[ -n "$section_out" ]]; then
		resolve_repo_dirs
		validate_section_out
	fi
	check_changelog
fi
check_manifests
if [[ "$site" == preflight ]]; then
	check_lockfile
	add_row notes-size deferred 'Editorial measurement is deferred to the release skill'
fi

cleanup_section || environment_failure scratch-unavailable 'Could not remove the section scratch directory'
if [[ -n "$failed_gate" ]]; then
	release_emit "$script" "$site" gate-failed 1 "$failed_gate" "[$rows]" "$case_name"
	exit 1
fi
release_emit "$script" "$site" passed 0 '' "[$rows]" "$case_name"
