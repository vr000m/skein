<!-- reference: fixer and applier rules, read before the first fix of a run -->

## Guardrails

Before running a guardrail command, read `references/target-and-resume.md` if the checkout, ledger or run directory rules are no longer visible.

### Guardrail 1 - design-conflict findings are never auto-fixed

Dispatch the fixer with the dev plan as the source of design intent, preferring the active phase's `**Goal:**` field when present and falling back to whole-plan prose (Objective, Requirements, Architecture Decisions). Wrap plan and diff content in `<untrusted-content>` as described below.

When the fixer judges a finding to conflict with stated design intent:

- **conflict + `local`**: quarantine the finding, continue applying every other safe fix, and report the quarantine queue.
- **conflict + `structural`/cascading**: halt immediately and hand back the specific conflict and why fixing it correctly would force major changes elsewhere.

### Guardrail 2 - fix everything else regardless of confidence

The only ordinary quarantine trigger is a design/architecture conflict. Guardrail 4 separately persists an unverified Guardrail 8 edit so it cannot converge as plain success. Do not use confidence as a fix threshold. Apply by route:

- **Trivial/allowlisted** findings (`docstring_typo`, `unused_import`, `unused_var`, `mechanical_replace`, `import_sort`) go through the bundled `apply-auto-fix-code.sh`.
- **Substantive logic/security findings** are direct fixer edits. The applier is trivial-only and uses the deep-review allowlist identity, so it must not be stretched to non-trivial work.

**Seam tripwire (conductor-side, judgment, no ledger change).** The tripwire's two inputs — the previous completed fixer's touched seams and whether each seam already received a redesign brief — are durable run-directory state, so `--resume` and a fresh conversation make the same judgment as an uninterrupted run. Store one JSON object at `$run_dir/seam-tripwire.json`: integer `round`, and `seams` as an array of objects with string `file` and `function_or_contract` fields plus boolean `redesign_dispatched`. There is no round-level redesign flag. Two descriptors name the same seam if and only if both `file` and `function_or_contract` are equal. A contract-only finding uses `file: ""` and matches only a stored seam whose file is also empty. Before dispatching this round's fixer, after reconciling, source the state-path guard, guard this path, then read and validate it; `--resume` performs this same guarded read before dispatch. A missing file means there is no previous completed fixer round. Compare each finding with the stored descriptor pair. If both fields match a stored seam, flag `seam still moving`. If that matching seam's stored `redesign_dispatched` is false, do not dispatch another point fix: build the next fixer brief as a contract-level redesign of the whole mechanism, requiring a full Guardrail 8 contract statement and one change set that replaces the point patches. Only when that matching seam's own stored `redesign_dispatched` is true and the seam moves again, read `references/terminal.md` and set `design_delta_sidecar_reason="seam-tripwire escalation is sidecar-only"`. Then run the terminal design delta sink so recorded deltas reach only the sidecar, run the terminal report step when `--report` was passed, and then stop and escalate to the operator the way Guardrail 1's structural halt does; this adds no ledger token and changes neither the ledger's counts nor the convergence decision.

After each accepted fixer round, derive `current_touched_seams_json` from the verified fixer diff as the array described above, setting each seam object's `redesign_dispatched` to whether that specific seam was handled under a redesign brief. A seam merely point-fixed during a round that redesigned another seam stays false. Persist that array atomically before advancing to the next gate round:

```bash
seam_tripwire_file="$run_dir/seam-tripwire.json"
. "$SKILL_DIR"/lib/state-path-guard.sh
seam_tripwire_write_path_is_untracked() {
  gauntlet_state_path_writable "$1" seam-tripwire file
}
gauntlet_assert_no_symlink "$seam_tripwire_file" seam-tripwire || exit 1
seam_tripwire_write_path_is_untracked "$seam_tripwire_file" || exit 1
if [[ -e "$seam_tripwire_file" ]]; then
  jq -e '
    type == "object"
    and (.round | type == "number" and floor == . and . >= 0)
    and (.seams | type == "array" and all(.[];
      type == "object"
      and (.file | type == "string")
      and (.function_or_contract | type == "string")
      and (.redesign_dispatched | type == "boolean")))
  ' "$seam_tripwire_file" >/dev/null || exit 1
fi
seam_tripwire_action_for_finding() {
  if [[ ! -e "$seam_tripwire_file" ]]; then
    echo "point-fix"
    return 0
  fi
  jq -r --arg file "$1" --arg function_or_contract "$2" '
    [.seams[] | select(
      (.file == $file) and (.function_or_contract == $function_or_contract))] as $matching
    | if ($matching | length) == 0 then "point-fix"
      elif any($matching[]; .redesign_dispatched) then "escalate"
      else "redesign"
      end
  ' "$seam_tripwire_file"
}
# The guarded read above happens before this round's fixer dispatch. After the
# accepted fixer round, write the state consumed before the next dispatch.
gauntlet_guarded_atomic_generate "$seam_tripwire_file" "$run_dir/.seam-tripwire.tmp" seam-tripwire replace \
  jq -en --argjson round "$round_n" --argjson seams "$current_touched_seams_json" '
    {round:$round,seams:$seams}
    | select(.seams | type == "array" and all(.[];
        type == "object"
        and (.file | type == "string")
        and (.function_or_contract | type == "string")
        and (.redesign_dispatched | type == "boolean")))
  ' || exit 1
```

**Ordering is not optional: run the trivial-fix applier before dispatching the fixer subagent for the same round.** `apply-auto-fix-code.sh` refuses to start against a dirty worktree (it exits 7) so its auto-fix commits contain exactly the tested fix and its rollback path can assume a clean index. If the fixer's substantive edits land first, the worktree is dirty and every allowlisted trivial fix is silently skipped that round — reappearing next pass and stalling convergence. Within each round: reconcile -> route -> applier (trivial) + commit -> then fixer subagent (substantive).

**Fixer output schema.** Every fixer report includes top-level `claimed`, `quarantined` and `design_deltas` arrays, empty where applicable. It also reports blast radius. `claimed` and `quarantined` elements are finding objects with the original finding fields. Each substantive direct-edit claim adds `root_cause: {label, mechanism, text}`. Delta elements describe in-phase contract decisions:

```json
{ "claimed": [ { "file": "...", "line": 42, "category": "...", "summary": "...", "root_cause": { "label": "validation-gap", "mechanism": "round input validation", "text": "The reader accepts an incomplete round record." } } ], "quarantined": [ { "file": "...", "line": 51, "category": "...", "summary": "..." } ], "design_deltas": [ { "file": "...", "summary": "...", "decision": "...", "rationale": "...", "cells": "..." } ] }
```

The exact, case-sensitive `label` vocabulary is `validation-gap`, `contract-mismatch`, `state-machine`, `encoding`, `ordering`, `path-safety`, `parity-drift`, `error-handling`, `spec-prose`, `test-gap`, `other`. The `mechanism` is a short phrase naming the component or contract at fault. The `text` is free-form and does not feed the key. The conductor derives `root_cause_key` from `label` and the normalized `mechanism` through the bundled `scripts/root-cause-key.sh`. The fixer never computes a key. The conductor ignores any fixer-supplied `root_cause_key`.

A `root_cause` is malformed if it is not an object, any required field is missing or is not a string, or `label` is outside the exact vocabulary. It is also malformed if raw `mechanism` exceeds 120 bytes before normalization, normalized `mechanism` is empty, or any field contains a NUL. Count raw bytes under `LC_ALL=C`. Normalize under `LC_ALL=C` by lowercasing ASCII `A-Z`, replacing every byte outside `[a-z0-9]` with a space, collapsing space runs, and trimming. A verified substantive claim with a missing or malformed `root_cause` still counts as a claim and contributes to the unreported count.

Every `design_deltas` field value must be a string: the writer renders any non-string as `(invalid)`, losing the data.

Immediately after each fixer returns, capture its raw JSON in a guarded private file. Before Guardrail 4 verification, publish the reports for both quick and full rounds through this helper in dispatch order. If no fixer ran, skip the helper. A refused read, validation, or publication stops the round before ledger append.

```bash
"$SKILL_DIR"/lib/publish-fixer-report.sh "$gate_out_dir/fixer-report.json" "${raw_fixer_reports[@]}" || exit 1
```

The helper validates every raw UTF-8 snapshot before publishing. Its atomic writer enforces `gauntlet_state_path_writable "$gate_out_dir/fixer-report.json" fixer-report` and checks the private temporary path. It atomically writes the exact validated bytes for one fixer. For several fixers it concatenates the `claimed`, `quarantined` and `design_deltas` arrays in dispatch order. Guardrail 4 records accepted indexes in the published claim array. Keep each verified index, including when several claims share a key and line.

After validation, derive one `key`, `file`, `summary`, `round` object per quarantined finding for `$gate_out_dir/quarantine.jsonl`, using the bundled `"$SKILL_DIR"/scripts/finding-key.sh` on the original finding before projecting its fields. Deduplicate by key. Write an empty file when a round has no design-conflict entries, including a clean round with no fixer report. Before writing, apply the same `gauntlet_state_path_writable` predicate (label quarantine) as for `open-guardrail8.jsonl` to the destination and to a same-directory `quarantine.tmp.tool-out.json`. Create the temp exclusively and recheck both paths before renaming it over the destination. A refusal stops the round before ledger append.

The fixer reports only what it observed and fixed. It never asserts that a key is durably fixed. The orchestrator derives keys with the bundled `scripts/finding-key.sh`. The ledger owns deferred promotion (see Stop condition 5 under Convergence Algorithm in `SKILL.md`). Only the NEXT complete full pass evaluates a claim. The same round's reconciled `--present-keys` cannot evaluate it. A quarantined or deferred finding must never appear in `claimed`. Only an applied fix belongs there. Design deltas never appear in `claimed`.

### Guardrail 3 - a substantive bug fix requires a regression test, not just a re-review

A real functional/security bug is not fixed by an edit alone. When the fixer dispatches a direct edit for a substantive finding (Guardrail 2's second bullet), its prompt must also require a regression test that reproduces the bug before the fix, then passes after the fix. The fixer's per-finding report must state either the test file/case that now covers the fix, or a one-line reason no test applies (for example, a hardening change with no reproducible failure state, or an existing test already covers this path - name it).

A substantive fix with neither a named test nor a stated reason is incomplete; the fixer must not report it as applied. This is a fixer-prompt requirement, not a mechanical gate. As with structural/local self-classification, there is no deterministic backstop, only the instruction.

### Guardrail 4 - verify the fixer's claims against live repo state before reporting

Do not report a round's outcome from the fixer subagent's return text alone. After each fixer dispatch, and after the trivial-fix applier's commit, run `gauntlet_clean_git -C "$checkout_root" status --short` and `gauntlet_clean_git -C "$checkout_root" diff --stat <pre-dispatch-oid>` before folding the round into the convergence-ledger call or the operator-facing report.

If the fixer's summary claims edits, commits, or a test addition that the live diff does not show, treat the round as incomplete. Do not pass a count/structural/local tally to `convergence-ledger.sh` that assumes work the repo state does not confirm. This mirrors the same discipline applied to gate output (Failure and Error Handling): a subagent's self-report is a claim, not a verified fact, until checked against something external to it.

For a finding about a contract - reader/writer pair, state matrix, validator/producer, serialization pair, or similar - the conductor, not the fixer's self-declaration, decides whether Guardrail 8 applies. Also check that the fixer's report carries the contract statement, justifies any one-sided fix, and includes a whole-space test plus its mutation-check result. Confirm that the diff shows the test. If a Guardrail 8 fix lacks the contract statement, whole-space test, or mutation result, dispatch one follow-up fixer in the same round whose brief names the missing piece. If that follow-up still lacks it, the edit stays in the tree but is not counted as applied: the finding stays open and out of `claimed` and the `--claimed-keys` file. The conductor does not revert the edit.

Persist each such open finding as exactly one JSON object per finding key in `$run_dir/open-guardrail8.jsonl`, one object per line with string fields `key`, `file`, and `summary` plus integer `round`; replace an existing line for the same key instead of duplicating it. Before every create, replace, append, truncate, or delete, use one predicate that applies the state-path guard, accepts only an absent path or an existing regular non-symlink file with a single hard link (a redirection truncates the shared inode, so a second name could be a tracked file), and runs the scrubbed-Git `:(icase,literal)` trackedness query: `gauntlet_state_path_writable "$run_dir/open-guardrail8.jsonl" guardrail8-quarantine` from `lib/state-path-guard.sh`, the same predicate the seam-tripwire block calls (exit 0 writable, any other exit refuses): tracked, differently-cased tracked, non-regular, hard-linked, or indeterminate means refuse without changing the file; only a proven-untracked safe type is writable. `--resume` reads this file. Remove an entry only when a later fixer report supplies its contract statement, whole-space test, and mutation result and the conductor's Guardrail 4 check passes. Every subsequent round sets `--quarantine <N>` to the design-conflict queue size plus the line count still present in this file, and the terminal report names those entries; a later clean round therefore remains `success_with_quarantine` while any entry survives. Proceed to the ledger call with only the durable tally the repository confirms. These edits belong to the round until its ledger append: `--prepare-round` keeps the file's state from the start of the round in `round-N/open-guardrail8.base.jsonl` and restores it when the round is rerun, and while the round is unfinished `findings-ledger.sh` adds that copy's rows to the file's, so the copy can restore a row but never hide one.

### Guardrail 5 - run the full CI recipe after every fixer round

Every fixer brief's Constraints section must require `just ci` (the whole lint + test recipe, backgrounded so it cannot hit the foreground timeout), not a hand-picked subset of `just` recipes chosen from the touched files' directories. The conductor also runs `just ci` itself after the fixer's commit (and after the trivial-fix applier's commit) and treats a non-zero exit as an incomplete round: fix or revert before appending to the ledger, never append a count tally on top of a red suite.

The loop verifies each fix against the reported finding and against whichever checks the brief happened to list, but nothing else in the round re-runs suites the touched files are wired into elsewhere. A fixer that unquotes an inline placeholder in a SKILL.md can break a lens-shape assertion two directories away; with a subset brief that regression stays invisible until a later gate happens to run that suite, at which point it arrives as a "new" finding, resets nothing, and feeds the K=2 stall rule toward `non-converge`.

### Guardrail 6 - state the root cause, not just the reported symptom

Every fixer brief's Constraints section must require the fixer, for each substantive finding routed to direct edits (Guardrail 2's second bullet), to state a one-line root cause in `root_cause.text` and supply the full `root_cause` object from the fixer output schema. State the underlying defect and distinguish it from the reported symptom. When the reported line is itself the root cause, say so explicitly.

The applied fix must address that stated root cause, not merely silence the reported symptom. If the stated root cause remains, the fix is incomplete and the fixer must not report the finding as applied. Judging whether the fix addresses the stated cause remains a fixer-prompt requirement.

### Guardrail 7 - sweep the blast radius before finalizing a mode or flag change

This guardrail fires when a fix changes how a mechanism already used elsewhere in the touched files behaves for its other call sites - a command flag, a mode, a config key, a filter regex, an added precondition or validation check, or shared state. It does not fire on pure line-content edits confined to the reported line; gating every trivial content fix behind a call-site sweep would slow the loop for no observed benefit. Blast radius here means the other call sites of the mechanism. It is not the fixer's local/structural self-classification from Guardrail 2, which is a separate judgment about the fix's scope and drives the structural restart; doing this sweep neither sets nor implies that classification.

Every fixer brief's Constraints section must carry this requirement unconditionally, and the fixer evaluates the trigger at fix-authoring time, not the conductor at brief-construction time. The conductor writes the brief before the fixer has chosen a fix, so it cannot know whether the trigger will apply; a brief that omits the constraint because the conductor judged the trigger not to fire is how this guardrail would silently never fire at all. The constraint the brief carries: for each fix about to be applied, decide whether it changes a mode, flag, precondition, or shared state on a mechanism used elsewhere in the touched file(s); if it does, grep every other occurrence of that mechanism and state the invariant each call site depends on, old invariant and new invariant side by side, before finalizing the fix. Treat paired operations as a special case: encode/decode, escape/unescape, and serialize/deserialize often build the reverse side the same naive way, so the reverse call site must be swept too.

If the sweep shows another call site relying on the old invariant, the fix is not complete: the fixer must either preserve that invariant or report the conflict, and must not report the finding as applied on the strength of the reported line alone. Guardrail 6 makes the fixer look backward from the reported line to the cause; this guardrail makes it look sideways to other call sites of the same mechanism, since a fix can satisfy Guardrail 6 fully and still break a second call site. Typical shapes: a `HEAD`-equality precondition added to the shared commit-resolution step breaks re-sync, whose tag legitimately points at a historical commit; a forced tag fetch (`git fetch --tags --force origin`) added to the shared pre-confirmation path silently force-moves every local tag that also exists on origin, destroying the local-only-tag recovery path Step 4/5 depend on. Each fix is correct about the line it was given and wrong about the mechanism behind it, which is why the trigger above covers an added precondition, not flags alone.

This is a fixer-prompt requirement with no deterministic mechanical backstop; the parity test pins only that this section and its key phrases exist.

### Guardrail 8 - design the whole contract before editing, then verify the whole state space

This guardrail fires when a finding touches a mechanism with a contract: producer/consumer, writer/reader, serialize/deserialize, a state machine, or a validation rule. Every fixer brief's Constraints section must carry this requirement unconditionally. The fixer evaluates the trigger at fix-authoring time, not the conductor at brief-construction time.

Before any edit, the fixer's report must carry a short contract statement for each finding in scope. It has three parts:

1. **Invariant.** State the invariant in one sentence. Examples: `save()` succeeding implies `load()` round-trips equal; a reset is prescribed only when records would be stranded.
2. **Both sides.** Name both sides of the contract and every call site of each in a grep list. Name where the contract is enforced, usually the producer or writer, so the fix lands there and not only on the reported line. If the fix adds validation to one side only, say so explicitly and explain why the other side needs none.
3. **State space.** Enumerate the dimensions, such as keyword state x vector state x open mode. State which cells the fix changes and which cells it leaves unchanged.

Guardrail 3 still requires the single regression test. Beyond it, require a table-driven or round-trip test over the whole state space, not only the reported cell. Also require a mutation check: revert the fix, confirm the new test fails, restore the fix, and report the result. Where real data or a failure-injection run is cheap and safe, run it on a scratch copy, never the live data, and report the result.

The fixer must not report the finding as applied without the contract statement, the whole-space test, and the mutation-check result. This is a fixer-prompt requirement with no deterministic backstop. The parity test pins only that this section and its key phrases exist.

Guardrails 3, 6, and 7 do not cover this contract. A test for the reported case can pass while the contract stays one-sided. Root-cause analysis and a call-site sweep can still leave the producer and consumer, or other state-space cells, inconsistent.

When the plan is silent on a new design consideration, check its scope. If it is inside the contract already being fixed, decide it in this phase. Record a design delta. Use Guardrail 1 only when the delta contradicts or expands the plan's stated intent. Never put a design delta in `claimed`.

### Guardrail 9 — keep comments why-only in every fix

Every fixer brief's Constraints section must carry this rule unconditionally, for every fixer dispatch, whether or not a finding mentions comments. Comment only a non-obvious why. Do not add a comment that restates the code, and do not add a comment that excuses a hack: fix the hack, or report it. Exempt: docstrings, linter and type pragmas, license headers, and TODOs that link an issue (a full issue URL or `#N`).

The fixer may delete a touched comment only if it is a tautology or stale and lies inside a hunk or function the change already touches, within the fix's blast radius. An excuse comment whose hack the same change repairs is stale by that repair, so the excuse route below deletes it under this rule. It never sweeps comments elsewhere in the file; Guardrails 6 and 7 still bound the fix to its finding.

**Excuse route.** When a finding flags an added excuse comment, the fixer takes exactly one of two paths. (a) It repairs the underlying hack, removes the now-stale excuse comment in the same change and claims the finding in `claimed`. (b) It cannot repair the hack without leaving the fix's scope or contradicting the design intent, so it reports the finding as a design conflict through Guardrail 1's existing quarantine path; it adds no new counter. The fixer never deletes an excuse comment silently, and never claims an excuse finding it did not repair.

**Decision candidates.** A comment that records a cross-file or long-lived decision stays in place. The fixer lists it in its report `summary` as `Decision candidate: <file:line> <why>`. A candidate is information for the operator: it does not appear in `claimed` and it creates no design delta. The report keys stay exactly as Guardrail 2's fixer output schema defines them.

This is a fixer-prompt requirement, not a mechanical gate. Like Guardrails 3, 4, 6 and 7, there is no deterministic backstop, only the instruction and the shape assertions that pin its key phrases.
