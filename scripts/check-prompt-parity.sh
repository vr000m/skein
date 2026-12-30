#!/usr/bin/env bash
# check-prompt-parity.sh
#
# Verify that prompt-contract artefacts (`rubric.md`, `*-prompt.md`, and
# selected normalized `SKILL.md` workflow contracts) are
# byte-identical between `plugins/skein/skills/<skill>/` and
# `plugins/skein-codex/skills/<skill>/` for every entry in MANAGED_SKILLS.
#
# Scope: mirrored prompt/rubric artefacts plus the release skill's normalized
# workflow contract. Other prose and lens bodies embedded inside SKILL.md still
# require manual review per the relevant dev plan verification step.
#
# Inputs:
#   MANAGED_SKILLS  whitespace-separated list of skill names. Sourced
#                   from .env if present; falls back to the hardcoded
#                   default below. Comma-separated values are NOT split.
#
# Per-skill behaviour:
#   - neither side has rubric.md   skip (skill ships no rubric)
#   - exactly one side has it      fail (drift)
#   - both sides have it           diff; fail on mismatch
#
# Exit codes: 0 clean, 1 drift detected.

set -euo pipefail
# An inherited CDPATH makes `cd` resolve a relative directory elsewhere and print it.
unset CDPATH

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Split skills are read with their references expanded in place.
SKILL_VIEW="$("$ROOT_DIR/scripts/assemble-skill.py" --view "$ROOT_DIR")"

if [[ -f "$ROOT_DIR/.env" ]]; then
	# Safelist parser: `source .env` is unsafe (executes arbitrary shell), and
	# `eval` would execute embedded $(...) / backticks. Pull only the
	# MANAGED_SKILLS key, strip the prefix, strip surrounding quotes, and
	# export the literal value. The per-skill regex validator further down
	# remains the defence-in-depth check on the value's contents.
	raw="$(grep -E '^MANAGED_SKILLS=' "$ROOT_DIR/.env" | head -n1 || true)"
	if [[ -n "$raw" ]]; then
		val="${raw#MANAGED_SKILLS=}"
		# Strip surrounding double or single quotes if present.
		val="${val#\"}"
		val="${val%\"}"
		val="${val#\'}"
		val="${val%\'}"
		export MANAGED_SKILLS="$val"
	fi
fi

MANAGED_SKILLS="${MANAGED_SKILLS:-conduct content-draft content-review deep-review dev-plan fan-out grill in-your-own-words plan-view release review-gauntlet review-plan rfc-finder show-me spec-compliance update-docs}"

PARITY_DIFF=0

read -r -a managed_skills <<<"$MANAGED_SKILLS"
for skill in "${managed_skills[@]}"; do
	# Reject anything that isn't a plain skill name to block path traversal
	# via .env-supplied MANAGED_SKILLS (e.g. "../../etc/passwd").
	if [[ ! "$skill" =~ ^[A-Za-z0-9_-]+$ ]]; then
		echo "drift: invalid skill name in MANAGED_SKILLS: $skill"
		PARITY_DIFF=1
		continue
	fi

	claude_rubric="$ROOT_DIR/plugins/skein/skills/$skill/rubric.md"
	codex_rubric="$ROOT_DIR/plugins/skein-codex/skills/$skill/rubric.md"

	if [[ ! -f "$claude_rubric" && ! -f "$codex_rubric" ]]; then
		# Skill ships no rubric on either side — nothing to compare.
		continue
	fi

	if [[ -f "$claude_rubric" && ! -f "$codex_rubric" ]]; then
		echo "drift: $skill has a Claude rubric but no Codex rubric"
		PARITY_DIFF=1
		continue
	fi

	if [[ ! -f "$claude_rubric" && -f "$codex_rubric" ]]; then
		echo "drift: $skill has a Codex rubric but no Claude rubric"
		PARITY_DIFF=1
		continue
	fi

	if diff_output=$(diff -u "$claude_rubric" "$codex_rubric" 2>&1); then
		: # rubrics match
	else
		diff_rc=$?
		if [[ $diff_rc -eq 1 ]]; then
			echo "drift: $skill rubric.md differs between the Claude and Codex mirrors"
		else
			echo "error: diff failed for $skill rubric.md (exit $diff_rc)"
		fi
		echo "$diff_output"
		PARITY_DIFF=1
	fi
done

# --- *-prompt.md parity per managed skill ------------------------------
#
# Phase 3 (autonomous-mode plan) extension: for every skill in
# MANAGED_SKILLS, diff each *-prompt.md file between
# `plugins/skein/skills/<skill>/` and `plugins/skein-codex/skills/<skill>/`.
#
# Note (20260707-feature-conduct-phase-goal-field, Phase 3): the new
# `{{PHASE_GOAL}}` placeholder added to conduct's implementer-prompt.md and
# test-writer-prompt.md needs no dedicated assertion here — it is already
# within scope of the wholesale per-skill diff below. Until the Codex mirror
# phases (C1/C2) land, expect drift on conduct/implementer-prompt.md and
# conduct/test-writer-prompt.md; set CONDUCT_LAGGING_MIRROR_OK to acknowledge
# it during that lagging-mirror window.
#
# Lagging-mirror override: ``CONDUCT_LAGGING_MIRROR_OK`` is a comma- or
# whitespace-separated list of ``<skill>/<prompt-file>`` paths whose drift is
# known-in-flight (a mirror commit is expected to follow). When set:
#   * If ALL detected drift is enumerated in the override → exit zero AND
#     print ``expected lagging-mirror drift: <files> (CONDUCT_LAGGING_MIRROR_OK)``
#     to stderr for visibility.
#   * If ANY drift is NOT in the override → exit non-zero AND print
#     ``prompt parity drift: <file>`` for each unknown file (annotated
#     expected drift is still echoed alongside).
# Without the override, any drift exits non-zero with the generic message.

PROMPT_EXPECTED_DRIFT="${CONDUCT_LAGGING_MIRROR_OK:-}"
# Normalise commas to whitespace so users can write either separator.
PROMPT_EXPECTED_DRIFT="${PROMPT_EXPECTED_DRIFT//,/ }"

declare -a prompt_expected_drift_arr=()
if [[ -n "$PROMPT_EXPECTED_DRIFT" ]]; then
	read -r -a prompt_expected_drift_arr <<<"$PROMPT_EXPECTED_DRIFT"
fi

is_expected_drift() {
	local full_key="$1"
	local item
	# Guard against ``set -u`` aborting on empty-array expansion when no
	# CONDUCT_LAGGING_MIRROR_OK override is set.
	if [[ ${#prompt_expected_drift_arr[@]} -eq 0 ]]; then
		return 1
	fi
	for item in "${prompt_expected_drift_arr[@]}"; do
		if [[ "$item" == "$full_key" ]]; then
			return 0
		fi
	done
	return 1
}

# fan-out idiom-divergence normalizer.
#
# fan-out/agent-prompt.md and fan-out/test-writer-prompt.md diverge between the
# Claude and Codex mirrors ONLY inside two harness-divergent spans:
#   - the Phase-2 "If your task has an applicable test framework" directive, which
#     is single-context test authoring on the Codex worker (a non-interactive
#     `codex exec` worker has not been shown to spawn a nested `spawn_agent`
#     test-writer) versus a spawned clean-context test-writer subagent on the
#     Claude worker; and
#   - the anti-cheat-rule paragraph (same rule, harness-tuned wording).
# This divergence is sanctioned per CODEX_MIRROR_BACKLOG.md:15 (idiom, not
# drift). This normalizer excises exactly those spans between stable structural
# anchors and byte-compares the entire remainder, so any real (non-idiom) drift
# elsewhere in the files is still caught.
#
# The excised spans are NOT left unguarded: tests/parity/test-spawn-tiers.sh
# guards the test-writer *tier* annotation, the anti-cheat "contract wins" rule,
# and the presence of the excision anchors themselves (`### Phase 5`, `Filled by
# the fan-out worker`) in BOTH mirrors — so a dropped anchor or a weakened
# anti-cheat rule fails the census even though byte-parity here would still pass.
normalize_fanout_prompt() {
	sed \
		-e 's/spawned Claude agent/spawned Codex agent/g' \
		-e 's/{{CLAUDE_MD_CONTENT}}/{{AGENTS_MD_CONTENT}}/g' \
		"$1" |
		sed \
			-e '/^If your task has an applicable test framework/,/^If no relevant test framework exists/{/^If no relevant test framework exists/!d;}' \
			-e '/^\*\*Anti-cheat rule/,/^### Phase 5/{/^### Phase 5/!d;}' \
			-e '/^Anti-cheat rule/,/^### Phase 5/{/^### Phase 5/!d;}'
}

prompt_files_match() {
	local skill="$1"
	local prompt_file="$2"
	local claude_file="$3"
	local codex_file="$4"
	case "$skill/$prompt_file" in
	fan-out/agent-prompt.md | fan-out/test-writer-prompt.md)
		diff -q \
			<(normalize_fanout_prompt "$claude_file") \
			<(normalize_fanout_prompt "$codex_file") >/dev/null 2>&1
		return
		;;
	esac
	diff -q "$claude_file" "$codex_file" >/dev/null 2>&1
}

declare -a prompt_drift_expected_observed=()
declare -a prompt_drift_unknown_observed=()

for skill in "${managed_skills[@]}"; do
	if [[ ! "$skill" =~ ^[A-Za-z0-9_-]+$ ]]; then
		# Already reported in the rubric loop; skip silently here.
		continue
	fi
	claude_skill_dir="$ROOT_DIR/plugins/skein/skills/$skill"
	codex_skill_dir="$ROOT_DIR/plugins/skein-codex/skills/$skill"
	# Build the union of prompt files on either side. ``shopt -s nullglob``
	# would be cleaner but we keep the script POSIX-flexible.
	prompt_files=()
	if [[ -d "$claude_skill_dir" ]]; then
		while IFS= read -r f; do
			[[ -n "$f" ]] && prompt_files+=("$(basename "$f")")
		done < <(find "$claude_skill_dir" -maxdepth 1 -type f -name '*-prompt.md' 2>/dev/null)
	fi
	if [[ -d "$codex_skill_dir" ]]; then
		while IFS= read -r f; do
			[[ -n "$f" ]] && prompt_files+=("$(basename "$f")")
		done < <(find "$codex_skill_dir" -maxdepth 1 -type f -name '*-prompt.md' 2>/dev/null)
	fi
	# Dedupe.
	if [[ ${#prompt_files[@]} -gt 0 ]]; then
		IFS=$'\n' read -r -d '' -a prompt_files < <(printf '%s\n' "${prompt_files[@]}" | sort -u && printf '\0')
	fi
	if [[ ${#prompt_files[@]} -eq 0 ]]; then
		continue
	fi
	for pf in "${prompt_files[@]}"; do
		claude_pf="$claude_skill_dir/$pf"
		codex_pf="$codex_skill_dir/$pf"
		drifted=0
		drift_reason=""
		if [[ -f "$claude_pf" && ! -f "$codex_pf" ]]; then
			drifted=1
			drift_reason="$skill/$pf present on the Claude mirror, missing on the Codex mirror"
		elif [[ ! -f "$claude_pf" && -f "$codex_pf" ]]; then
			drifted=1
			drift_reason="$skill/$pf present on the Codex mirror, missing on the Claude mirror"
		elif [[ -f "$claude_pf" && -f "$codex_pf" ]]; then
			if ! prompt_files_match "$skill" "$pf" "$claude_pf" "$codex_pf"; then
				drifted=1
				drift_reason="$skill/$pf differs between the Claude and Codex mirrors"
			fi
		fi
		if [[ $drifted -eq 1 ]]; then
			full_key="$skill/$pf"
			if is_expected_drift "$full_key"; then
				prompt_drift_expected_observed+=("$full_key")
				echo "expected lagging-mirror drift: $drift_reason (CONDUCT_LAGGING_MIRROR_OK)" >&2
			else
				prompt_drift_unknown_observed+=("$full_key")
				echo "prompt parity drift: $drift_reason" >&2
			fi
		fi
	done
done

if [[ ${#prompt_drift_unknown_observed[@]} -gt 0 ]]; then
	PARITY_DIFF=1
elif [[ ${#prompt_drift_expected_observed[@]} -gt 0 ]]; then
	# All drift is expected → annotate on stderr (already emitted above) but
	# do not flip PARITY_DIFF. Print a summary line for human consumers.
	printf 'expected lagging-mirror drift: %s (CONDUCT_LAGGING_MIRROR_OK)\n' \
		"$(printf '%s ' "${prompt_drift_expected_observed[@]}" | sed 's/ $//')" >&2
fi

# --- release SKILL.md workflow parity ----------------------------------
#
# release has no rubric.md or *-prompt.md pair, so those wholesale checks do
# not cover its executable workflow. Compare the SKILL.md mirrors after
# normalizing only the documented harness differences:
#   - Claude's disable-model-invocation frontmatter versus Codex's explanatory
#     invocation-mode comment;
#   - the matching harness-specific invocation-safety paragraph; and
#   - the Execution Model paragraph's Agent/spawn_agent terminology.
# Trailing whitespace is ignored. Every sanctioned divergence is matched as one
# exact line; the one blank line paired with the Codex-only comment is skipped
# explicitly. Prefix matches and free-form substitutions are deliberately
# forbidden here: extra text appended inside a divergence paragraph must remain
# visible to diff and fail the gate.

# BEGIN release-codex-executable-policy (sourced by parity fixtures)
# shellcheck disable=SC2016
RELEASE_CODEX_EXECUTABLE_POLICY='   **Codex executable-preflight adapter (intentional harness divergence):** Step 1b bootstrap, Audit Step A1 and Preflight Mode apply this paragraph together with the invariant immediately above. On macOS, follow [native-launch.md](native-launch.md) using a verified runtime-native direct-argv launcher that supplies the child environment before process creation. A native Node REPL can use `node:child_process.spawn` with `shell:false` and an explicit `env:{}`; require these supported capabilities rather than inventing a tool API. Bootstrap the authored metadata adapter with fixed `/usr/bin/env -i /usr/bin/python3 -I -S "$SKILL_DIR"/executable_policy.py` argv; never discover bootstrap tools through PATH. This first metadata-only launch explicitly trusts the installed operating system and its system-interpreter loader before application-tool pinning; the installed adapter is trusted plugin code. The adapter performs only canonicalization, no-follow stat, system-admin-group lookup and content hashing: it never executes selected tools, changes permissions or contacts a network. Missing adapter, system bootstrap or verified native-launch support fails closed. An `exec_command` shell override or exit-zero probe is not launch-isolation proof; do not use an ambient shell fallback. Other hosts require verified native filesystem and launch primitives. Pass selected absolute paths from fixed trusted roots as separate `--candidate` argv values; record its JSON pins and use `--verify-stdin` with that trusted JSON immediately before each subsequent application-tool launch, then launch only the recorded canonical path through the same native launcher with its exact admitted environment. Preserve pin documents losslessly; device/inode identities are decimal strings. Exit 2 or identity drift stops the run. Entrypoint and transport-helper symlinks are resolved as data before pinning; every component of the final canonical path remains non-symlink and root/current-user-owned. The sole application-tool permission exception is for macOS directories at or below `/opt/homebrew` or `/usr/local`, with the executable inside the matching prefix'\''s `Cellar`, when the directory group is the system `admin` group with gid 80: those directories may be group-writable. Ancestors above the prefix retain the strict rule. World-writable components and group/other-writable executable files remain rejected. All other executable-identity, isolated-source/transport, conditional-jq and confirmation rules are unchanged. This trusts installation administrators and retains the verification-to-launch race; it changes no filesystem permissions.'
# END release-codex-executable-policy

RELEASE_CLAUDE_DISABLE_MODEL_LINE='disable-model-invocation: true'
RELEASE_CODEX_INVOCATION_DIVERGENCE='<!-- invocation-mode divergence: this skill is user-invoked-only on the Claude mirror (disable-model-invocation: true) — it pushes a git tag and publishes a public GitHub release, an externally-visible, hard-to-reverse action that should not fire off conversational context alone. Codex CLI has no equivalent front-matter suppression as of this writing, so it remains autonomously invocable here — a harness limitation, not an oversight. See docs/dev_plans/20260712-feature-release-skill.md. -->'
# Literal Markdown backticks are part of the exact paragraph contracts.
# shellcheck disable=SC2016
RELEASE_CLAUDE_INVOCATION_MODE='This skill is **user-invoked only** (`disable-model-invocation: true`): it pushes a git tag and publishes a public GitHub release — an externally-visible, hard-to-reverse action — and must never fire off conversational context alone.'
# shellcheck disable=SC2016
RELEASE_CODEX_INVOCATION_MODE='Tag pushes and release publishes are external, hard-to-reverse actions — always confirm the computed title and body with the user before running any mutating `git`/`gh` command, on both harnesses.'
# shellcheck disable=SC2016
RELEASE_CLAUDE_EXECUTION_MODEL='Unlike `rfc-finder`/`update-docs` (read-only, subagent-delegated fact-gathering), this skill runs entirely **inline in the main agent context** — no delegating subagent. It owns an irreversible external mutation (tag push, release publish) gated on an explicit user-confirmation step (Step 4); a subagent cannot hold that confirmation gate on the caller'\''s behalf.'
# shellcheck disable=SC2016
RELEASE_CODEX_EXECUTION_MODEL='Unlike `rfc-finder`/`update-docs` (read-only, delegated fact-gathering), this skill runs entirely inline in the main context — no delegating subagent, even on harnesses where `spawn_agent` is available. It owns an irreversible external mutation (tag push, release publish) gated on an explicit user-confirmation step (Step 4); a subagent cannot hold that confirmation gate on the caller'\''s behalf.'
# shellcheck disable=SC2016
RELEASE_CLAUDE_AI_SIGNS_PATH='${CLAUDE_PLUGIN_ROOT}/skills/content-review/references/ai-writing-signs.md'
# shellcheck disable=SC2016
RELEASE_CODEX_AI_SIGNS_PATH='"$SKILL_DIR"/../content-review/references/ai-writing-signs.md'

# Script-invocation call sites (docs/dev_plans/20260917-refactor-release-skill-structure.md,
# Phase 2, grilled decisions 6/15/23). Each site is ONE exact-full-line
# divergence pair: the Claude line carries `${CLAUDE_PLUGIN_ROOT}`, the Codex line
# `$SKILL_DIR`, and everything else is byte-identical. Both mirrors' lines are
# generated here from one template so the two sides cannot drift apart; each is
# gated to occur exactly once per mirror below. The Codex half of the mirror
# lands in Phase 3.5 (RELEASE_LAGGING_MIRROR_OK plane release-skill-md).
# BEGIN release-call-lines (sourced by tests/parity/test-prompt-parity-extended.sh)
RELEASE_CALL_SITES=(step1b-precondition step1b-validate step3-recovery step3-editorial step5-reverify step6-reverify a2-classify resync-summary resync-gate body-check preflight step4-manifest)
# shellcheck disable=SC2016
RELEASE_PREFLIGHT_JQ_TRIGGER='manifest discovery requires jq or the target commit holds `.release-template.json`'
RELEASE_STEP4_JQ_TRIGGER='the discovered manifest inputs require jq'
# shellcheck disable=SC2016
RELEASE_JQ_SITE_RULE='Pin `jq` at `preflight` when '"$RELEASE_PREFLIGHT_JQ_TRIGGER"', and at `step4-manifest` when '"$RELEASE_STEP4_JQ_TRIGGER"'.'

release_call_script() {
	case "$1" in
	step1b-* | step5-reverify | step6-reverify) echo "read-release-template" ;;
	step3-recovery | a2-classify | resync-summary | resync-gate | body-check) echo "resolve-template-marker" ;;
	step3-editorial) echo "editorial-preflight" ;;
	preflight | step4-manifest) echo "release-preflight" ;;
	esac
}

release_call_placeholder() {
	# bash 3.2 portability (repo floor): `${var^^}` is bash 4.0+ only.
	local up
	up="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
	echo "__RELEASE_CALL_${up//-/_}__"
}

# The two sites Step 3 AND Step A4 both run (resync-summary, resync-gate) take
# one neutral head placeholder, defined once here, so one generated line is
# true in both flows: Step 3 passes TEMPLATE_HEAD_COMMIT, A4 A2_HEAD_COMMIT.
# Step-3-only sites (step3-recovery, body-check) keep TEMPLATE_HEAD_COMMIT.
# shellcheck disable=SC2016
RELEASE_FLOW_HEAD_TAIL=' `<FLOW_HEAD_COMMIT>` is the HEAD commit already resolved for the calling flow — `TEMPLATE_HEAD_COMMIT` in Step 3 (the one `step3-recovery` uses), `A2_HEAD_COMMIT` in Step A4 — never a fresh resolution.'

# shellcheck disable=SC2016
release_call_line() {
	local harness="$1" site="$2" name guard call args tail
	local pins='`RELEASE_JQ`/`RELEASE_GIT` set to the pinned absolute paths'
	name="$(release_call_script "$site")"
	if [[ "$site" == step3-editorial ]]; then
		if [[ "$harness" == claude ]]; then
			printf '%s\n' 'Claude transport: require `[[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]]` or hard-stop with `CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md`; require `[ -x "${CLAUDE_PLUGIN_ROOT}/skills/release/lib/editorial-preflight.sh" ]` or hard-stop with `release lib script missing: reinstall the skein plugin`; then use the pinned `env` path with `-i` and the already-pinned Bash path in fixed trusted shell source to run `${CLAUDE_PLUGIN_ROOT}/skills/release/lib/editorial-preflight.sh` with stdin redirected from the locked body file and stdout redirected directly to the guarded raw-result file, then run its `--validate` mode with stdin from that locked raw result and stdout redirected directly to the guarded canonical-result file. Both checker launches must receive an empty environment before Bash starts, excluding `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`, and exported functions. Body/result bytes never enter model-authored shell source, argv, environment, or a heredoc.'
		else
			printf '%s\n' 'Codex transport: require `[ -x "${SKILL_DIR:?}/lib/editorial-preflight.sh" ]` or hard-stop with `release lib script missing: reinstall the skein plugin`; then use [native-launch.md](native-launch.md) and its `releaseRun` direct-argv Buffer transport to spawn the already-pinned Bash path with argv `["$SKILL_DIR/lib/editorial-preflight.sh"]` and `["$SKILL_DIR/lib/editorial-preflight.sh", "--validate"]`, empty environment, the source top-level as cwd, and the exact body/result Buffer as stdin. Before either stdin write, require the executable script and complete the existing pinned-executable identity verification even when input is oversized. At the checker caller, if `bodyBuffer.length > 65536`, record `Editorial preflight unavailable` without launching the checker; at the validator caller, if `resultBuffer.length > 65536`, record the same state without launching the validator. Otherwise launch with the exact Buffer; a native launch or transport error remains a hard stop. Never use an ambient shell fallback.'
		fi
		return
	fi
	if [[ "$harness" == claude ]]; then
		guard="[ -x \"\${CLAUDE_PLUGIN_ROOT}/skills/release/lib/$name.sh\" ] || { echo \"release lib script missing: reinstall the skein plugin\"; exit 1; }"
		call="\"\${CLAUDE_PLUGIN_ROOT}/skills/release/lib/$name.sh\""
	else
		guard="[ -x \"\${SKILL_DIR:?}/lib/$name.sh\" ] || { echo \"release lib script missing: reinstall the skein plugin\"; exit 1; }"
		call="\"\$SKILL_DIR\"/lib/$name.sh"
	fi
	tail=""
	case "$site" in
	step1b-precondition)
		args='--worktree <state> --head-commit <present|absent> [--mode <mode>] --head-sha <sha>'
		;;
	step1b-validate | step5-reverify | step6-reverify)
		args='--worktree <state> --head-commit <present|absent> [--mode <mode>] --head-sha <sha>'
		tail=" Pipe the committed template bytes on stdin from the direct \`git cat-file blob\` read (Step 1b item 4's transport rule)."
		;;
	step3-recovery)
		args='--repo <source top-level> --tag <vX.Y.Z> --body-file <file> --peeled <file> --head-sha <TEMPLATE_HEAD_COMMIT>'
		tail=" \`--head-sha\` is mandatory: the script never self-resolves \`HEAD\` (Step 1b's single-resolution rule), so pass this step's own \`TEMPLATE_HEAD_COMMIT\`, already resolved once in Step 1b — never a fresh resolution here."
		;;
	resync-summary)
		args='--repo <source top-level> --tag <vX.Y.Z> --body-file <file> --peeled <file> --head-sha <FLOW_HEAD_COMMIT> --changelog <file> [--headingless-summary <file>]'
		tail="$RELEASE_FLOW_HEAD_TAIL"
		;;
	resync-gate)
		args='--repo <source top-level> --head-sha <FLOW_HEAD_COMMIT> --changelog <file> --version X.Y.Z'
		tail="$RELEASE_FLOW_HEAD_TAIL"
		;;
	body-check)
		args='--repo <source top-level> --head-sha <TEMPLATE_HEAD_COMMIT> --changelog <file> --tag <vX.Y.Z> --body-file <file> --web-base-url <WEB_BASE_URL> [--prev <vPREV>]'
		tail=" \`--body-file\` holds the exact composed body; \`--prev\` is Step 2's PREV tag, omitted when there is none; \`--head-sha\` is the same already-resolved \`TEMPLATE_HEAD_COMMIT\`, never a fresh resolution."
		;;
	preflight)
		pins='`RELEASE_GIT` set to its pinned absolute path and `RELEASE_JQ` set to its pinned absolute path when '"$RELEASE_PREFLIGHT_JQ_TRIGGER"
		args='--repo <source top-level> --head-sha <PREFLIGHT_HEAD_COMMIT> --version X.Y.Z --changelog <file> [--section-out <file>]'
		tail=" \`--head-sha\` is mandatory: the script never self-resolves \`HEAD\`, so pass the HEAD commit this mode resolved once. \`--section-out\` takes a new \`mktemp\` path outside the repository; the script writes the filtered notes-size bytes there and nothing else."
		;;
	step4-manifest)
		pins='`RELEASE_GIT` set to its pinned absolute path and `RELEASE_JQ` set to its pinned absolute path when '"$RELEASE_STEP4_JQ_TRIGGER"
		args='--repo <source top-level> --head-sha <confirmed target SHA> --version X.Y.Z'
		tail=" \`--head-sha\` is the confirmed target SHA from Step 4's live-tip check, never a fresh resolution."
		;;
	a2-classify)
		args='--repo <source top-level> --release-list <file> --bodies-dir <dir> --peeled <file> --tags <file> --changelog <file> --web-base-url <url> --head-sha <A2_HEAD_COMMIT>'
		tail=" (\`<file>\` here is the release list already filtered per the paragraph above — never the raw, unfiltered list; \`--peeled <file>\` is Step A1's origin peeled-commit map serialized as a JSON object of bare \`{\"vX.Y.Z\": \"<40-hex sha>\"}\` entries — never \`refs/tags/vX.Y.Z^{}\` ls-remote-style keys; \`--tags <file>\` is Step A1.1's full origin-authoritative tag inventory serialized as a JSON array of the same bare \`vX.Y.Z\` strings — every strict-SemVer origin tag A1.1 recorded, independent of which of those tags also got a resolved \`--peeled\` entry, since A1.1 permits a tag's peeled identity to be recorded unavailable while the tag itself stays in the inventory; the script derives Audit PREV from this array, never from \`--peeled\`'s keys). \`--head-sha\` is mandatory: the script never self-resolves \`HEAD\`."
		;;
	esac
	printf 'Run `%s`, then `%s --site %s %s` with %s.%s Exit 0 = ok, 1 = validation failure (`failed_gate` in stdout), 2 = environment failure; stdout is one JSON object.\n' \
		"$guard" "$call" "$site" "$args" "$pins" "$tail"
}

# release_call_map <harness> <out-file> — `placeholder<TAB>line` per call site.
release_call_map() {
	local site
	: >"$2"
	for site in "${RELEASE_CALL_SITES[@]}"; do
		printf '%s\t%s\n' "$(release_call_placeholder "$site")" "$(release_call_line "$1" "$site")" >>"$2"
	done
}
# END release-call-lines

count_release_contract_line() {
	awk -v expected="$2" -v frontmatter_only="${3:-0}" '
		{
			line = $0
			sub(/[[:space:]]+$/, "", line)
			if (frontmatter_only) {
				if (NR == 1 && line == "---") {
					in_frontmatter = 1
					next
				}
				if (in_frontmatter && line == "---") exit
				if (in_frontmatter && line == expected) count++
			} else if (line == expected) {
				count++
			}
		}
		END { print count + 0 }
	' "$1"
}

count_release_frontmatter_line() {
	count_release_contract_line "$1" "$2" 1
}

normalize_release_workflow() {
	awk \
		-v harness="$2" \
		-v callmap="${3:-/dev/null}" \
		-v codex_invocation_divergence="$RELEASE_CODEX_INVOCATION_DIVERGENCE" \
		-v claude_invocation_mode="$RELEASE_CLAUDE_INVOCATION_MODE" \
		-v codex_invocation_mode="$RELEASE_CODEX_INVOCATION_MODE" \
		-v claude_execution_model="$RELEASE_CLAUDE_EXECUTION_MODEL" \
		-v codex_execution_model="$RELEASE_CODEX_EXECUTION_MODEL" \
		-v claude_ai_signs_path="$RELEASE_CLAUDE_AI_SIGNS_PATH" \
		-v codex_ai_signs_path="$RELEASE_CODEX_AI_SIGNS_PATH" \
		-v codex_executable_policy="$RELEASE_CODEX_EXECUTABLE_POLICY" '
		function emit(line) {
			print line
		}
		function replace_literal(value, needle, replacement, at) {
			at = index(value, needle)
			if (at == 0) return value
			return substr(value, 1, at - 1) replacement substr(value, at + length(needle))
		}
		BEGIN {
			while ((getline entry < callmap) > 0) {
				tab = index(entry, "\t")
				if (tab > 0) callline[substr(entry, tab + 1)] = substr(entry, 1, tab - 1)
			}
		}
		{
			line = $0
			sub(/[[:space:]]+$/, "", line)

			if (NR == 1 && line == "---") {
				in_frontmatter = 1
				emit(line)
				next
			}
			if (in_frontmatter && line == "---") {
				in_frontmatter = 0
				emit(line)
				next
			}
			# How a file is reloaded differs per harness; the wording of these
			# bullets is pinned by tests/parity/test_split_skills.py.
			if (line ~ /^- \*\*(Read before you act|After compaction, read again|Set the plugin root)\.\*\* /) next
			if (harness == "codex" && skip_codex_comment_blank) {
				skip_codex_comment_blank = 0
				if (line == "") next
			}
			if (harness == "codex" && line == codex_executable_policy) {
				skip_codex_comment_blank = 1
				next
			}
			if (harness == "claude" && in_frontmatter && line == "disable-model-invocation: true") next
			if (harness == "codex" && line == codex_invocation_divergence) {
				skip_codex_comment_blank = 1
				next
			}
			if (harness == "claude" && line == claude_invocation_mode) {
				emit("__HARNESS_INVOCATION_MODE__")
				next
			}
			if (harness == "codex" && line == codex_invocation_mode) {
				emit("__HARNESS_INVOCATION_MODE__")
				next
			}
			if (harness == "claude" && line == claude_execution_model) {
				emit("__HARNESS_EXECUTION_MODEL__")
				next
			}
			if (harness == "codex" && line == codex_execution_model) {
				emit("__HARNESS_EXECUTION_MODEL__")
				next
			}
			if (line in callline) {
				emit(callline[line])
				next
			}
			if (harness == "claude") {
				line = replace_literal(line, claude_ai_signs_path, "__AI_WRITING_SIGNS_PATH__")
			} else {
				line = replace_literal(line, codex_ai_signs_path, "__AI_WRITING_SIGNS_PATH__")
			}
			emit(line)
		}
	' "$1"
}

# Temporary lagging-mirror acknowledgment for the release-skill restructure
# (docs/dev_plans/20260917-refactor-release-skill-structure.md, grilled
# decision 23). ``RELEASE_LAGGING_MIRROR_OK`` is a comma- or whitespace-
# separated list of plane names whose drift is known-in-flight. Exactly three
# planes are recognised; an unrecognised name is itself an error so a typo
# cannot silently widen the window. Modelled on CONDUCT_LAGGING_MIRROR_OK:
# enumerated drift is annotated on stderr and does not flip PARITY_DIFF;
# unenumerated drift still fails. This variable is removed by Phase 4's
# post-merge sunset commit.
RELEASE_LAGGING_PLANES=(release-skill-md release-lib release-references)
RELEASE_LAGGING_RAW="${RELEASE_LAGGING_MIRROR_OK:-}"
RELEASE_LAGGING_RAW="${RELEASE_LAGGING_RAW//,/ }"
declare -a release_lagging_arr=()
if [[ -n "$RELEASE_LAGGING_RAW" ]]; then
	read -r -a release_lagging_arr <<<"$RELEASE_LAGGING_RAW"
fi
if [[ ${#release_lagging_arr[@]} -gt 0 ]]; then
	for release_lagging_item in "${release_lagging_arr[@]}"; do
		release_lagging_known=0
		for release_lagging_plane in "${RELEASE_LAGGING_PLANES[@]}"; do
			if [[ "$release_lagging_item" == "$release_lagging_plane" ]]; then
				release_lagging_known=1
				break
			fi
		done
		if [[ "$release_lagging_known" -eq 0 ]]; then
			echo "error: unrecognised RELEASE_LAGGING_MIRROR_OK plane: $release_lagging_item (expected one of: ${RELEASE_LAGGING_PLANES[*]})" >&2
			PARITY_DIFF=1
		fi
	done
fi

release_plane_acknowledged() {
	local item
	if [[ ${#release_lagging_arr[@]} -eq 0 ]]; then
		return 1
	fi
	for item in "${release_lagging_arr[@]}"; do
		[[ "$item" == "$1" ]] && return 0
	done
	return 1
}

release_is_managed=0
for skill in "${managed_skills[@]}"; do
	if [[ "$skill" == "release" ]]; then
		release_is_managed=1
		break
	fi
done

if [[ "$release_is_managed" -eq 1 ]]; then
	release_claude="$SKILL_VIEW/plugins/skein/skills/release/SKILL.md"
	release_codex="$SKILL_VIEW/plugins/skein-codex/skills/release/SKILL.md"
	if [[ ! -f "$release_claude" || ! -f "$release_codex" ]]; then
		echo "drift: release SKILL.md missing from Claude or Codex mirror"
		PARITY_DIFF=1
	else
		claude_disable_model_frontmatter_count="$(count_release_frontmatter_line \
			"$release_claude" "$RELEASE_CLAUDE_DISABLE_MODEL_LINE")"
		codex_disable_model_frontmatter_count="$(count_release_frontmatter_line \
			"$release_codex" "$RELEASE_CLAUDE_DISABLE_MODEL_LINE")"
		codex_divergence_count="$(count_release_contract_line \
			"$release_codex" "$RELEASE_CODEX_INVOCATION_DIVERGENCE")"
		claude_invocation_mode_count="$(count_release_contract_line \
			"$release_claude" "$RELEASE_CLAUDE_INVOCATION_MODE")"
		codex_invocation_mode_count="$(count_release_contract_line \
			"$release_codex" "$RELEASE_CODEX_INVOCATION_MODE")"
		claude_execution_model_count="$(count_release_contract_line \
			"$release_claude" "$RELEASE_CLAUDE_EXECUTION_MODEL")"
		codex_execution_model_count="$(count_release_contract_line \
			"$release_codex" "$RELEASE_CODEX_EXECUTION_MODEL")"
		claude_ai_signs_count="$(grep -Foc -- "$RELEASE_CLAUDE_AI_SIGNS_PATH" "$release_claude" || true)"
		codex_ai_signs_count="$(grep -Foc -- "$RELEASE_CODEX_AI_SIGNS_PATH" "$release_codex" || true)"
		claude_wrong_ai_signs_count="$(grep -Foc -- "$RELEASE_CODEX_AI_SIGNS_PATH" "$release_claude" || true)"
		codex_wrong_ai_signs_count="$(grep -Foc -- "$RELEASE_CLAUDE_AI_SIGNS_PATH" "$release_codex" || true)"
		release_divergence_contract_valid=1
		claude_policy_count="$(count_release_contract_line "$release_claude" "$RELEASE_CODEX_EXECUTABLE_POLICY")"
		codex_policy_count="$(count_release_contract_line "$release_codex" "$RELEASE_CODEX_EXECUTABLE_POLICY")"
		if [[ "$claude_policy_count" -ne 0 || "$codex_policy_count" -ne 1 ]]; then
			echo "drift: release Codex executable policy counts are Claude=$claude_policy_count Codex=$codex_policy_count (expected 0/1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if ! awk -v policy="$RELEASE_CODEX_EXECUTABLE_POLICY" '
			$0 == "<!-- skein:step-2 -->" { in_step2 = 1 }
			$0 == "<!-- skein:step-3 -->" { in_step2 = 0 }
			{ line=$0; sub(/[[:space:]]+$/, "", line) }
			line == policy { if (!in_step2 || previous !~ /^[[:space:]]*\*\*Pinned-executable and source-repository invariant:/) bad=1; found=1 }
			line != "" { previous=line }
			END { exit (!found || bad) }
		' "$release_codex"; then
			echo "drift: release Codex executable policy must immediately follow the invariant in Step 2"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		for release_workflow in "$release_claude" "$release_codex"; do
			if ! awk -v rule="$RELEASE_JQ_SITE_RULE" '
				index($0, "**Pinned-executable and source-repository invariant:**") && index($0, rule) { count++ }
				END { exit (count != 1) }
			' "$release_workflow"; then
				if [[ "$release_workflow" == "$release_codex" ]] && release_plane_acknowledged release-skill-md; then
					echo "expected lagging-mirror drift: release-skill-md Codex Step 2 jq pin triggers (RELEASE_LAGGING_MIRROR_OK)" >&2
				else
					echo "drift: release Step 2 jq pin triggers differ from the call sites in $release_workflow"
					PARITY_DIFF=1
				fi
			fi
		done
		if [[ "$claude_disable_model_frontmatter_count" -ne 1 ]]; then
			echo "drift: release Claude frontmatter disable-model-invocation line count is $claude_disable_model_frontmatter_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$codex_disable_model_frontmatter_count" -ne 0 ]]; then
			echo "drift: release Codex frontmatter disable-model-invocation line count is $codex_disable_model_frontmatter_count (expected 0)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$codex_divergence_count" -ne 1 ]]; then
			echo "drift: release Codex documented invocation-mode divergence count is $codex_divergence_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$claude_invocation_mode_count" -ne 1 ]]; then
			echo "drift: release Claude invocation-mode paragraph count is $claude_invocation_mode_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$codex_invocation_mode_count" -ne 1 ]]; then
			echo "drift: release Codex invocation-mode paragraph count is $codex_invocation_mode_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$claude_execution_model_count" -ne 1 ]]; then
			echo "drift: release Claude execution-model paragraph count is $claude_execution_model_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$codex_execution_model_count" -ne 1 ]]; then
			echo "drift: release Codex execution-model paragraph count is $codex_execution_model_count (expected exactly 1)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi
		if [[ "$claude_ai_signs_count" -ne 1 || "$codex_ai_signs_count" -ne 1 || "$claude_wrong_ai_signs_count" -ne 0 || "$codex_wrong_ai_signs_count" -ne 0 ]]; then
			echo "drift: release AI-writing-signs path counts are Claude=$claude_ai_signs_count Codex=$codex_ai_signs_count wrong-Claude=$claude_wrong_ai_signs_count wrong-Codex=$codex_wrong_ai_signs_count (expected 1/1/0/0)"
			PARITY_DIFF=1
			release_divergence_contract_valid=0
		fi

		# One exact-full-line pair per script-invocation call site: each mirror
		# must carry its own anchor form exactly once. Until Phase 3.5 the real
		# Codex mirror carries none, so a Codex-side miss is acknowledged via the
		# release-skill-md plane; a Claude-side miss never is.
		release_call_map_claude="$(mktemp "${TMPDIR:-/tmp}/release-call-claude.XXXXXX")"
		release_call_map_codex="$(mktemp "${TMPDIR:-/tmp}/release-call-codex.XXXXXX")"
		release_call_map claude "$release_call_map_claude"
		release_call_map codex "$release_call_map_codex"
		for call_site in "${RELEASE_CALL_SITES[@]}"; do
			claude_call_count="$(count_release_contract_line "$release_claude" "$(release_call_line claude "$call_site")")"
			codex_call_count="$(count_release_contract_line "$release_codex" "$(release_call_line codex "$call_site")")"
			if [[ "$claude_call_count" -ne 1 ]]; then
				echo "drift: release Claude script-call line for site $call_site count is $claude_call_count (expected exactly 1)"
				PARITY_DIFF=1
				release_divergence_contract_valid=0
			fi
			if [[ "$codex_call_count" -ne 1 ]]; then
				if release_plane_acknowledged release-skill-md; then
					echo "expected lagging-mirror drift: release-skill-md Codex script-call line for site $call_site (RELEASE_LAGGING_MIRROR_OK)" >&2
				else
					echo "drift: release Codex script-call line for site $call_site count is $codex_call_count (expected exactly 1)"
					PARITY_DIFF=1
					release_divergence_contract_valid=0
				fi
			fi
		done

		# Only substitute the sanctioned harness placeholders after their
		# one-to-one source lines have passed the cardinality contract above.
		if [[ "$release_divergence_contract_valid" -eq 1 ]]; then
			if diff_output=$(diff -u \
				<(normalize_release_workflow "$release_claude" claude "$release_call_map_claude") \
				<(normalize_release_workflow "$release_codex" codex "$release_call_map_codex") 2>&1); then
				: # normalized workflows match
			else
				diff_rc=$?
				if [[ $diff_rc -eq 1 ]] && release_plane_acknowledged release-skill-md; then
					echo "expected lagging-mirror drift: release-skill-md (RELEASE_LAGGING_MIRROR_OK)" >&2
				else
					if [[ $diff_rc -eq 1 ]]; then
						echo "drift: release SKILL.md normalized workflow differs between the Claude and Codex mirrors"
					else
						echo "error: normalized release SKILL.md diff failed (exit $diff_rc)"
					fi
					echo "$diff_output"
					PARITY_DIFF=1
				fi
			fi
		else
			echo "drift: release SKILL.md normalization skipped because the documented divergence contract is invalid"
		fi
		rm -f "$release_call_map_claude" "$release_call_map_codex"
	fi
fi

# --- GENERIC FINDING SCHEMA AND MERGE block parity ---------------------
#
# The reconciliation contract block (delimited by HTML-comment markers
# inside SKILL.md) is the single point of contact between SKILL.md prose
# and `scripts/reconcile-findings.sh`. The same block content MUST exist
# byte-identically in both deep-review and review-plan, on both the
# Claude and Codex sides. Modelled on
# `scripts/check-trunk-snippet-parity.sh`'s extraction approach.

# The GENERIC block is intentionally duplicated across deep-review and
# review-plan SKILL.md (Claude + Codex = 4 copies). The duplication is
# enforced byte-identical by this parity check rather than transcluded
# from a shared file. Future divergence between deep-review and
# review-plan would require breaking this check intentionally and
# replacing it with per-skill blocks.
GENERIC_TARGETS=(
	"$SKILL_VIEW/plugins/skein/skills/deep-review/SKILL.md"
	"$SKILL_VIEW/plugins/skein/skills/review-plan/SKILL.md"
	"$SKILL_VIEW/plugins/skein-codex/skills/deep-review/SKILL.md"
	"$SKILL_VIEW/plugins/skein-codex/skills/review-plan/SKILL.md"
)

extract_generic() {
	# Print the lines strictly between the BEGIN and END markers.
	awk '
		/<!-- BEGIN GENERIC FINDING SCHEMA AND MERGE -->/ { found=1; next }
		/<!-- END GENERIC FINDING SCHEMA AND MERGE -->/ { exit }
		found { print }
	' "$1"
}

generic_canonical=""
generic_canonical_path=""

for path in "${GENERIC_TARGETS[@]}"; do
	if [[ ! -f "$path" ]]; then
		echo "drift: GENERIC block target missing: $path"
		PARITY_DIFF=1
		continue
	fi
	block="$(extract_generic "$path")"
	if [[ -z "$block" ]]; then
		echo "drift: GENERIC FINDING SCHEMA AND MERGE block not found in $path"
		PARITY_DIFF=1
		continue
	fi
	if [[ -z "$generic_canonical" ]]; then
		generic_canonical="$block"
		generic_canonical_path="$path"
		continue
	fi
	if [[ "$block" != "$generic_canonical" ]]; then
		echo "drift: GENERIC block in $path differs from $generic_canonical_path"
		diff <(printf '%s\n' "$generic_canonical") <(printf '%s\n' "$block") || true
		PARITY_DIFF=1
	fi
done

# --- auto-fix allowlist citations -------------------------------------
#
# scripts/auto-fix-allowlist.json is the single source of truth for
# trivial auto-fix kinds. The compact JSON arrays must be cited verbatim
# inside every SKILL.md mirror that shares the GENERIC finding contract.

allowlist_json="$ROOT_DIR/scripts/auto-fix-allowlist.json"
if [[ ! -f "$allowlist_json" ]]; then
	echo "drift: scripts/auto-fix-allowlist.json missing"
	PARITY_DIFF=1
else
	# Use jq for structural extraction (compact, sorted-key-stable). The
	# previous sed approach silently truncated if any kind string ever
	# contained a `]` and created a second parser for the same JSON file
	# (the tests/parity/test-allowlist-byte-identity.sh check uses Python's
	# json.load — having jq here keeps both parsers semantic).
	if ! command -v jq >/dev/null 2>&1; then
		echo "warn: jq not available — skipping allowlist byte-identity citation check"
		deep_review_allowlist=""
		review_plan_allowlist=""
	else
		deep_review_allowlist="$(jq -c '."deep-review"' "$allowlist_json")"
		review_plan_allowlist="$(jq -c '."review-plan"' "$allowlist_json")"
	fi
	if [[ -n "$deep_review_allowlist" && ("$deep_review_allowlist" == "null" || "$review_plan_allowlist" == "null") ]]; then
		echo "drift: scripts/auto-fix-allowlist.json missing deep-review or review-plan key"
		PARITY_DIFF=1
	elif [[ -z "$deep_review_allowlist" ]]; then
		: # jq unavailable; citation check skipped above
	else
		for path in "${GENERIC_TARGETS[@]}"; do
			if [[ ! -f "$path" ]]; then
				continue
			fi
			if ! grep -Fq "$deep_review_allowlist" "$path"; then
				echo "drift: deep-review auto-fix allowlist not cited verbatim in $path"
				PARITY_DIFF=1
			fi
			if ! grep -Fq "$review_plan_allowlist" "$path"; then
				echo "drift: review-plan auto-fix allowlist not cited verbatim in $path"
				PARITY_DIFF=1
			fi
		done
	fi
fi

# --- content-review references parity ---------------------------------
#
# The content-review skill ships shared style guidelines under
# `references/`. Pre-migration, `check-sync.sh` axis (a) compared the
# `.codex` canonical against the `.claude` mirror; that axis was deleted
# when the install flow moved to plugin marketplaces. Keep the cross-
# mirror byte-identity guard here so a future edit to one side cannot
# silently drift without tripping `just check-prompt-parity`.

cr_claude="$ROOT_DIR/plugins/skein/skills/content-review/references"
cr_codex="$ROOT_DIR/plugins/skein-codex/skills/content-review/references"
if [[ -d "$cr_claude" || -d "$cr_codex" ]]; then
	if ! diff -r "$cr_claude" "$cr_codex" >/dev/null 2>&1; then
		echo "drift: content-review/references differs between Claude and Codex mirrors"
		diff -r "$cr_claude" "$cr_codex" || true
		PARITY_DIFF=1
	fi
fi

# --- release references parity (Phase 3 of the release-skill restructure) --
#
# The release skill's progressive-disclosure `references/` files must be
# byte-identical across mirrors: one arm per file (template-subsystem.md,
# audit-inference.md and preflight.md), each modeled on the content-review block above. Neither
# file carries a path anchor, so plain byte identity suffices and no normalizer
# is needed. A file missing on either side (or any extra file) is drift too. Acknowledgeable via the
# `release-references` plane of RELEASE_LAGGING_MIRROR_OK until the Codex copies
# land (Phase 3.5). A step file split out of SKILL.md (its first line starts with
# `<!-- reference:`) is compared above, as part of the assembled and normalized
# SKILL.md, because its wording may differ per harness.
rr_claude="$ROOT_DIR/plugins/skein/skills/release/references"
rr_codex="$ROOT_DIR/plugins/skein-codex/skills/release/references"
if [[ -d "$rr_claude" || -d "$rr_codex" ]]; then
	if [[ "$(ls -1 "$rr_claude" 2>/dev/null)" != "$(ls -1 "$rr_codex" 2>/dev/null)" ]]; then
		if release_plane_acknowledged release-references; then
			echo "expected lagging-mirror drift: release-references (RELEASE_LAGGING_MIRROR_OK)" >&2
		else
			echo "drift: release/references file set differs between Claude and Codex mirrors"
			PARITY_DIFF=1
		fi
	fi
fi
for rr_name in template-subsystem.md audit-inference.md preflight.md; do
	if [[ -f "$rr_claude/$rr_name" || -f "$rr_codex/$rr_name" ]]; then
		if ! cmp -s "$rr_claude/$rr_name" "$rr_codex/$rr_name" 2>/dev/null; then
			if release_plane_acknowledged release-references; then
				echo "expected lagging-mirror drift: release-references $rr_name (RELEASE_LAGGING_MIRROR_OK)" >&2
			else
				echo "drift: release/references/$rr_name differs (or is missing) between Claude and Codex mirrors"
				diff -u "$rr_claude/$rr_name" "$rr_codex/$rr_name" || true
				PARITY_DIFF=1
			fi
		fi
	fi
done

# --- scripts/reconcile-findings.sh existence + executable bit ----------
#
# The GENERIC FINDING SCHEMA AND MERGE block in every SKILL.md cites
# `scripts/reconcile-findings.sh` as the single source of truth for the
# merge rule. If the script is missing or non-executable, the prose
# contract is broken. Surface it here rather than waiting for a runtime
# failure inside `/deep-review` or `/review-plan`.

reconciler="$ROOT_DIR/scripts/reconcile-findings.sh"
if [[ ! -f "$reconciler" || ! -x "$reconciler" ]]; then
	echo "drift: scripts/reconcile-findings.sh missing or non-executable"
	PARITY_DIFF=1
fi

if [[ "$PARITY_DIFF" -eq 1 ]]; then
	echo "check-prompt-parity failed"
	exit 1
fi

echo "check-prompt-parity passed"
