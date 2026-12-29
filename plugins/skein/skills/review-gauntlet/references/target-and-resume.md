<!-- reference: target, scope and ledger setup, read once at loop entry -->

### Target and Resume Ledger

A review-gauntlet run requires `python3` 3.9 or newer on `PATH` because deep-review's renderer uses it.

**Reviewed-base contract.** The base OID passed to `resolve-plan.sh`, the terminal sink, and `review_scope.base_oid` is the merge base of the reviewed range for PR, bare-branch, and three-dot targets. A two-dot target keeps its literal left endpoint by definition. `resolve-plan.sh` always diffs that resolved base directly against the immutable head as `base..head`; it never recomputes a merge base.

Before entering a standalone/full loop, derive one canonical target string and reuse it for every ledger command in the run:

- `pr:<N>` for an invocation using `--pr <N>`
- `branch:<name-or-range>` for an explicit branch/commit-range argument
- `branch:<current-branch>` for the implicit current-branch-vs-merge-base mode

`--plan <path>` is not part of the target string. It supplies design intent and gives the design delta sink an explicit plan. Without it, the sink resolves the plan from the base diff and branch slug. The scheme guarantees repeated invocations through the same surface resolve to the same ledger (`--pr 42` resumes `pr:42`), but it deliberately does not unify `--pr 42` with an equivalent branch-name invocation of that PR's head.

The ledger also persists the `--cap`/`--k` values in force when it was created (or first appended to), so a `--last-decision` peek is always resolved against the same cap/k the run itself used — never against whatever `--cap`/`--k` defaults the peek call happens to pass (or omits). Never pass `--cap`/`--k` on a `--last-decision` call expecting to override a ledger's stored values; they are ignored once the ledger has recorded its own.

Resolve the immutable scope once for a fresh run or quick-mode preparation. On `--resume`, select the ledger first and run the stop routing in `references/resume.md` before resolving the live scope for comparison. A stop-answer path keeps the selected ledger and uses its stored reviewed scope for plan resolution and reporting. For a PR, `baseRefOid` is only the base branch tip. Both PR OIDs must exist as local commit objects, and `git merge-base --end-of-options <baseRefOid> <headRefOid>` must succeed when resolving the live scope. Otherwise leave `resolved_base_oid` empty and stop before ledger initialization or gates. The terminal sink uses that empty base to select the sidecar. A base branch advancing after the PR fork does not change the merge base, so an exact-scope resume remains stable. A moved head or changed merge base mismatches the stored scope. Auto-chain and quick mode select their existing scope-keyed generations, and ordinary explicit resume refuses a mismatch. Never rewrite a ledger's stored scope.

`gc_ledger_path` is a shell function from this skill's authored helpers, so source it before using it in shell snippets. Use the target-derived path below for ordinary standalone entry. For the stop-answer and last-round repair entries, bind the two values directly from the parsed arguments. Write each value as a single-quoted shell literal, using `'\''` for any embedded single quote: a branch name can hold `$` and backticks.

For either direct entry, run this guard before the ledger peek, with the supplied `ledger_path` and `canonical_target` already bound. For ordinary resume and implicit auto-chain resume, run the same guard on the selected existing ledger before routing any stop. Any failure refuses resume before a state write or gate, including for legacy stops. Retain the returned canonical ledger path for every subsequent helper, including `--prepare-round`. The directory identity comparison binds the fixer and gate checkout to the selected ledger without comparing `review_scope`.

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh
ledger_path="$(gauntlet_checkout_ledger_path "$ledger_path")" || exit 1
checkout_root="${ledger_path%/.gauntlet/*}"
```

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/gauntlet-common.sh
canonical_target='<pr:N-or-branch:name>'
ledger_path="$(gc_ledger_path "$canonical_target" claude)" || exit 1
checkout_root="${ledger_path%/.gauntlet/*}"

. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/steps/review-scope.sh # inlined: review-scope.sh
```

Run the following scope resolution at initial startup or when ordinary resume reaches the scope comparison. Source `steps/review-scope.sh` in the same Bash call.

```bash
resolve_review_scope || { echo "review-gauntlet: cannot resolve reviewed scope" >&2; return 1; }
if [[ -z "$resolved_base_oid" || -z "$resolved_head_oid" || -z "$review_branch" ]]; then
  echo "review-gauntlet: immutable reviewed scope is unavailable" >&2
  return 1
fi
review_scope_args=(--review-base "$resolved_base_oid" --review-head "$resolved_head_oid" --review-branch "$review_branch")
```

Bind those three reviewed-scope values during initial target resolution before initializing a fresh ledger or running a gate. A fresh ledger stores them atomically with its opaque run ID. A resume reads that stored scope; it never overwrites it with a newly resolved branch or PR head.

New convergence ledgers carry `schema_version: 2`, whether `--init` or an append that finds no ledger file creates them. An absent version reads as 1 and stays absent on append. Readers reject non-integer versions and warn once per invocation when reading known fields from a newer version. `fixed_keys` and `pending_claims` are added only when keys are first tracked. Tracked full passes that omit present-key evidence record `present_supplied: false` when that evidence could have evaluated claims.

**Standalone loop entry** (mode 1 — an operator is present to supply `--resume`/`--fresh`): for a non-`--resume` loop, initialize once before round 1:

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --init --ledger "$ledger_path" --target "$canonical_target" "${review_scope_args[@]}"
```

Every write path into the ledger first runs `ledger_assert_no_symlink`: it **refuses — it never redirects, and never falls back to another path** — when the ledger path, or any directory component of it strictly inside the worktree, is a symlink, exiting 1 with `refusing to operate on symlink: <path>`. The threat is a **tracked symlink** committed into the repository: `.gauntlet/` is gitignored, but a tracked symlink at that exact path still materialises on checkout, and `mkdir -p` follows it — so a malicious clone could point `.gauntlet/` outside the repo and have every ledger write land on an arbitrary user-writable file. Components that do not exist yet are checked too, since those are precisely the ones `mkdir -p` is about to create. Treat that refusal as a finding about the checkout, not as a bug to route around: **do not** retarget `--ledger` at another path to get past it.

If that exits because the ledger already exists (exit 6), stop and tell the operator a prior run's ledger exists for this target. They must pass `--resume` to continue it or `--fresh` to discard it. `--fresh` maps to:

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --init --force --ledger "$ledger_path" --target "$canonical_target" "${review_scope_args[@]}"
```

For `--resume`, reuse the selected ledger without initializing it. Use the supplied path and target in the stop-answer and last-round repair entries. Derive them from the target for ordinary resume. Run the read-only peek against that target:

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --last-decision --ledger "$ledger_path" --target "$canonical_target"
```

If the ledger is missing (exit 4), stop with a clear error instead of silently starting fresh.

After a successful peek (exit 0 or 5), apply the checkout guard above to the selected ledger, including on ordinary and implicit auto-chain resume. Retain its canonical path, then guard and read `$run_dir/root-cause-stop.json` before comparing the ledger's `review_scope` and before any gate. Derive `$run_dir` from the selected ledger as described below. Use `gauntlet_assert_no_symlink` on the stop path before checking for absence. If the record exists, Read the stop record contract in `references/root-cause-stop.md` before routing it. An existing record must be readable, regular and valid for that contract, including the positive integer round rule and the equality of `triage_round` and `stop_round` on closed stops. Use `"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/root-cause-stop.sh --clusters --ledger "$ledger_path"` to enforce the helper's record validator before routing from the guarded record. Surface a refusal or invalid state and stop before any gate. Completed rounds can move HEAD beyond `review_scope.head_oid`. An open stop takes the stop-answer path, which skips the scope comparison. After a stop is triaged or waived through that path, keep the same ledger and full target for the next round and skip the scope comparison there too. The direct last-round repair entry also skips the scope comparison. For an ordinary resume, Read the stop recovery rows in `references/resume.md` and use them to select the resume path before applying any scope comparison.

On a non-terminal `--resume`, rebuild the findings file from completed rounds with `"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/findings-ledger.sh --ledger "$ledger_path"` before preparing the next round. Surface any rebuild error and proceed with the ledger's resume decision. Terminal resume uses the same rebuild as the terminal summary.

**Round directory (`$run_dir`).** Every round's gate files live under one per-run directory derived from the ledger path: `.gauntlet/<ledger-stem>/`, where `<ledger-stem>` is the ledger file's basename without `.json`. `convergence-ledger.sh --run-dir` derives, guards and creates it, and prints it on stdout. On resume, derive `$run_dir` by stripping `.json` from the validated ledger path for read-only stop routing. Run the directory helper only after the resume checks pass. Then set the round number from the ledger and call `--prepare-round "$round_n" --ledger "$ledger_path"` before writing gate artifacts. This guarded operation clears only that unfinished round's directory and preserves completed prior-round directories. It first proves with `gauntlet_state_path_writable` that Git tracks nothing at or below `round-$round_n`, including an index entry whose file is missing. Gate intermediates written before the applier commits, and scratch copies nothing reads after the round, rely on that proof and their symlink guard. Every state file written after a commit and read back later (`oids.json`, `fixer-report.json`, `quarantine.jsonl`, `present-findings.jsonl`, the key files, `open-guardrail8.jsonl`, `seam-tripwire.json`) calls `gauntlet_state_path_writable` itself before each write. `--prepare-round` also copies `open-guardrail8.jsonl` to `round-$round_n/open-guardrail8.base.jsonl`. When an interrupted attempt at the same round left that copy, it restores the copy first, so the attempt's Guardrail 8 edits never outlive it. A refusal stops the round; never retarget the ledger. Plain `--init` and `--init --force` clear the writer-owned run state inside `$run_dir` (`round-*`, `open-guardrail8.jsonl`, `seam-tripwire.json`, and the conductor's exact `.seam-tripwire.tmp` atomic-write name). The same cleanup removes `root-cause-stop.json` and `.root-cause-stop.tmp`. Unknown entries are preserved with a warning; symlinks and wrong file types fail non-zero. Target/run-keyed `design-deltas-*.scope.json` files live beside the ledger, not inside `$run_dir`, and are intentionally retained as immutable sink evidence:

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
run_dir="$("${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --run-dir --ledger "$ledger_path")"
round_n="$(( $(jq -r '.rounds | length' "$ledger_path") + 1 ))"
"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/convergence-ledger.sh --prepare-round "$round_n" --ledger "$ledger_path"
```

**Round OIDs.** Immediately after `--prepare-round` succeeds, capture `start_oid` using `gauntlet_clean_git -C "$checkout_root" rev-parse --verify HEAD` and write `{"start_oid":…}` to `$run_dir/round-$round_n/oids.json`. Use that checkout's HEAD for PR and explicit-branch targets too. Source `"${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/lib/state-path-guard.sh` and require `gauntlet_state_path_writable "<path>" round-oids` to exit 0 for the destination and for a same-directory `oids.tmp.tool-out.json`; any other exit refuses. Publish the JSON with `gauntlet_guarded_atomic_write` and that sibling temp path. Any refusal stops the round before recording it.

After the applier and fixer finish and the conductor verifies the accepted edits, use the same guarded atomic write to add `end_oid` before appending the round. Use the verified live HEAD if both the source tree is clean and the claim batch is committed. Use the same checkout-bound Git invocation for the end OID and for the clean-tree check. Use `end_oid: null` if the source tree is dirty or any claimed fix is uncommitted. The fixer brief requires verification and full CI, and leaves committing implicit. An unchanged HEAD also yields a null `fix_oid`, even when there is a claim. A round with no fixer still records its end state. `--fresh` removes the writer-owned round files and the ledger's sibling `<ledger-stem>.findings.json` using the same guard as for the HTML report.

It runs the same `gauntlet_assert_no_symlink` guard as every other ledger write, on the directory **and** on the sibling report path `<ledger-stem>.report.html`. A refusal exits non-zero (exit 1, `refusing to operate on symlink: <path>`): stop before round 1 exactly as for a ledger refusal, and treat it as a finding about the checkout, never as a reason to retarget. The round number is read from the ledger, not from memory: a fresh loop is round 1, and `--resume` takes `round_n` from the ledger's `rounds` array as `round_n = <length of .rounds> + 1` (`jq -r '.rounds | length' "$ledger_path"`), so a resumed run never overwrites a finished round's files. `--fresh` (`--init --force`) and a plain `--init` both clear a stale `<ledger-stem>/` inside the ledger script under that same guard (a fresh ledger has zero rounds, so any existing round dir is a prior run's); there is no `rm -rf` in this skill's prose.

#### Stop Locks and Recovery

Stop mutators and ledger writers share a per-ledger lock at `.root-cause-stop.lock/<ledger-basename>` beside the ledger. The `.root-cause-stop.lock` directory and its contents, and the ledger name `.root-cause-stop.lock.json`, are reserved in every letter case. If either refuses because that lock exists, a stop mutator refuses because `.root-cause-stop.tmp` or `round-N/.triage-report-<12hex>.tmp` exists, or a seam reset refuses because `.seam-tripwire.tmp` exists, the operator confirms that no gauntlet or helper process is running and that the exact path is untracked in the ledger checkout, then removes the stale lock directory and its holder token, or the stale temporary file, and resumes.

**Auto-chain loop entry** (modes 2/3 — `conduct`/`fan-out` invoke this skill with no operator present to supply `--resume`/`--fresh`): select the ledger for the resolved scope before routing any decision.

To select the ledger for a new auto-chain invocation, compare the ledger's stored `review_scope` with the currently resolved base, head, and branch. An exact match may resume or return its terminal result. A mismatch, including a legacy ledger without scope, selects `canonical_target:auto-scope:<scope-sha1>` and peeks or initializes that generation instead. Auto-chain never rewrites, resumes, or returns terminal state from a different scope. Standalone full and ordinary `--resume` keep the target-keyed behavior above. For a stop handed back by an auto-chain, use the direct stop-answer entry to reach the already selected generation. Keep the selected ledger path and full canonical target available for direct repair if triage is interrupted after `--mark-triaged`.

Run `prepare_auto_chain_full_state` in the same Bash call that first sources `lib/gauntlet-common.sh` and binds `canonical_target`, `resolved_base_oid`, `resolved_head_oid`, and `review_branch` as above.

```bash
[ -d "${CLAUDE_PLUGIN_ROOT}/skills" ] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
. "${CLAUDE_PLUGIN_ROOT}"/skills/review-gauntlet/steps/auto-chain-state.sh # inlined: auto-chain-state.sh
prepare_auto_chain_full_state || exit 1
```

After the function succeeds, retain its selected `ledger_path` and `canonical_target` for all later calls and route on `auto_chain_ledger_rc`. For the decision token, run `--last-decision` on that selected path and target.

- **`0`** — the selected ledger is non-terminal or was just initialized. A `no-rounds` token starts at gate 1. For an existing ledger, first Read and follow the [Resume Decision Table](resume.md#resume-decision-table).
- **`5`** — the selected ledger is terminal. Read `references/resume.md` and apply the same resume guards and report its terminal status to the caller without running another gate round.
