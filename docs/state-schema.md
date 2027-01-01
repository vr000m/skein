# State schema

This page is the contract for outside tools that read skein's state files. It covers the review-gauntlet ledger, the derived `findings.json`, the conduct state file, the Pi gauntlet ledger and the Pi derived findings file. `tests/plugin/test-state-schema-doc.sh` fails when the field and status lists below drift from what the code writes.

## How to read the lists

Every field or status list is also a fenced block whose info string is `list <id>`, one entry per line, nothing else. The test parses those blocks.

The rule for each list: **it is the exact set of keys the writer emits in the described shape, with optional keys included once they apply.** Concretely:

- Ledger root and round lists are what a ledger built by `convergence-ledger.sh --init` plus one keyed append (one call with `--present-keys` and `--claimed-keys`) contains. `fixed_keys`, `pending_claims`, `present_keys` and `claimed_keys` appear only once key-tracking is active, which that first keyed append activates.
- Keys emitted only under another condition are named in prose and kept out of the lists (the root `review_scope`, written only when `--init` gets `--review-base`).
- Conduct lists are the module-level exports of each `conductor.py` (`STATE_FIELDS`, `PERSISTED_STATUSES`, `RESULT_ONLY_STATUSES`), sorted. A nested key is written `parent[].key`. The one exception is `conduct-phase-entry-fields`, which no code exports: it is the sorted set of keys each conductor writes into a `completed_phases[]` entry.
- Findings and Pi lists are the constants or the `--schema` output of the code that writes the file.

An absent field means "unknown", not a default. A reader must not treat a missing optional key as a value.

## Version summary

| File | Current `schema_version` | History |
| --- | --- | --- |
| Gauntlet ledger | 2 | 1 (field absent) to 2: the field itself |
| `<stem>.findings.json` | 1 | none |
| Conduct state (Claude and Codex) | 3 | 1 (absent), 2 CI-parity gate, 3 `last_updated`, `session_id`, `completed_phases[].reviewer_findings` |
| Pi ledger | 1 | none; one optional key added without a bump |
| Pi `<stem>.findings.json` | 1 | none |

All changes are additive. A version bump never removes or renames a key.

## Gauntlet ledger

Written by `lib/convergence-ledger.sh` (byte-identical in the Claude and Codex review-gauntlet skills) to `.gauntlet/<target>.json`.

Root fields:

```list gauntlet-ledger-root-fields
schema_version
target
run_id
cap
k
loop_counter
rounds
fixed_keys
pending_claims
```

| Field | Meaning |
| --- | --- |
| `schema_version` | 2 on every ledger a write creates: `--init`, or an append that finds no ledger file. Absent reads as 1. A read, or an append to an existing ledger, never stamps an unstamped one. |
| `target` | The review target the ledger belongs to. |
| `run_id` | 20 hex characters, fixed at creation. |
| `cap`, `k` | Round cap and convergence window. |
| `loop_counter` | Non-negative integer, incremented per appended round. |
| `rounds` | Array of round objects, oldest first. |
| `fixed_keys` | Finding keys confirmed absent on a later full pass. Only grows. Key-tracking ledgers only. |
| `pending_claims` | Finding keys claimed and not yet confirmed. Key-tracking ledgers only. |
| `review_scope` | Optional object `{base_oid, head_oid, branch}`. Written by `--init` when it gets the scope flags, or later by `--bind-review-scope`, which also backfills a missing `target`. Not in the list above. |

Round fields:

```list gauntlet-ledger-round-fields
count
structural_tally
local_tally
pass_type
quarantine_size
unresolved_gates
present_keys
claimed_keys
```

| Field | Meaning |
| --- | --- |
| `count` | Findings counted this round. |
| `structural_tally`, `local_tally` | Convergence tallies. |
| `pass_type` | `full` or `confirm`. Only a full pass with no unresolved gates promotes pending claims. |
| `quarantine_size` | Quarantined findings counted this round, including Guardrail 8 open findings. |
| `unresolved_gates` | Gates that did not produce a verdict. |
| `present_keys`, `claimed_keys` | Finding-key hashes seen and claimed this round. Key-tracking ledgers only. A ledger that never received `--present-keys` or `--claimed-keys` has the six fields before them and no root `fixed_keys` / `pending_claims`. |

`present_supplied` is a conditionally stored round key, kept out of the list above under the list rule (the list is what `--init` plus one keyed append emits, and that append supplied `--present-keys`). It is written, only as `false`, on a round recorded with key-tracking active as a full pass with no unresolved gates but without `--present-keys`; it is never stored as `true`. It means the round could have evaluated claims but supplied no present-keys evidence, so promotion did not run. It is absent from every other round. 0.16.1 never wrote it, so in an unstamped ledger an empty `present_keys` does not say whether evidence was supplied (see `round_fixed` below).

`epoch_floor` is an optional root key, kept out of the root list above because only `convergence-ledger.sh --mark-epoch` writes it, after a root-cause triage. It is the first round index the non-convergence epoch may count: the epoch starts at the later of the last structural round + 1 and `epoch_floor`. It follows the integer rule below and must be from 1 to the round count + 1; any other value makes the ledger invalid. An absent key leaves the epoch rule unchanged.

Forward-compat rule: a missing `schema_version` reads as 1. A non-integer value is an error. Here and for every numeric ledger field the readers check (`loop_counter`, `cap`, `k` and the last round's counts), an integer is canonical decimal of at most 15 digits as jq prints it, the text bash then compares: `Infinity`, `NaN`, `1e400`, `1E+2`, `1.0` and a 16-digit value are not integers. The writer's integer arguments follow the same rule. A value above 2 prints one warning on stderr per call (each script call is a new process) and reads the known fields. Unknown root and round keys are accepted. `findings-ledger.sh` applies the same rule, and first asks `convergence-ledger.sh --last-decision` for its verdict: a ledger that reader refuses (for example one without an integer `loop_counter`, or whose last round lacks its decision fields) fails the derivation and leaves an existing findings file unchanged.

## Per-round root causes

`lib/write-root-causes.sh` writes `.gauntlet/<ledger-stem>/round-N/root-causes.jsonl` once per round, after the fixer's claims are verified. One row per verified substantive claim with a well-formed `root_cause`; quarantined, open Guardrail 8 and applier-applied claims get no row. The file is empty when no claim qualifies. A missing file means the round recorded no root cause. Readers go through `lib/root-causes-common.sh`, which skips blank lines, warns on and skips malformed rows, and does not read a symlinked or non-regular file.

Row keys:

```list gauntlet-root-cause-row-fields
v
finding_key
file
root_cause_key
label
mechanism
text
round
```

| Field | Meaning |
| --- | --- |
| `v` | Row version, 1. `lib/root-causes-common.sh` refuses a row with any other value, and a row whose `round` differs from the round of the directory it sits in. |
| `finding_key` | The claim's `scripts/finding-key.sh` hash. |
| `file` | The claim's file. |
| `root_cause_key` | SHA-256 of `label`, a NUL and the normalized `mechanism`, from `scripts/root-cause-key.sh`. A key the fixer supplies is ignored. |
| `label` | One of `validation-gap`, `contract-mismatch`, `state-machine`, `encoding`, `ordering`, `path-safety`, `parity-drift`, `error-handling`, `spec-prose`, `test-gap`, `other`. |
| `mechanism` | The fixer's phrase as written, at most 120 bytes. |
| `text` | The fixer's free-form statement; never part of the key. |
| `round` | Round number. |

## Root-cause stop record

`lib/root-cause-stop.sh` writes `.gauntlet/<ledger-stem>/root-cause-stop.json`. It holds the stops the root-cause rule fired: one key in two ledger-listed rounds, or a retired key in one round after its `triage_round`. A terminal ledger decision takes precedence, so such a recurrence is never recorded. Every write goes through `gauntlet_guarded_atomic_write` in `state-path-guard.sh`: the state-path guard on the record and a noclobber `.root-cause-stop.tmp`, the whole payload written by the helper, both paths rechecked, then a rename, so a failed write leaves the record unchanged. `convergence-ledger.sh --init` clears both files. Every reader, including resume routing and the design delta sink, applies the helper's record validator (`--clusters`) before using the record; a record that fails it is refused, never routed.

Root keys:

```list gauntlet-root-cause-stop-root-fields
v
stops
```

`v` is 1. `stops` holds one entry per recorded stop, oldest first. Entry keys:

```list gauntlet-root-cause-stop-entry-fields
key
cluster
status
stop_round
stop_head_oid
stop_branch
triage_start_oid
reopened
escalation_reason
triage_round
triage_commit
triage_path
```

| Field | Meaning |
| --- | --- |
| `key` | The `root_cause_key` that fired. |
| `cluster` | `{key, label, mechanism, rounds, findings: [{finding_key, file, round}], files}`, taken from the counted rounds' rows. |
| `status` | One of the four below. |
| `stop_round`, `stop_head_oid` | Ledger round count and HEAD when the stop was recorded. `stop_round` is a positive integer of at most 15 digits no greater than the ledger's round count. `--record` refuses a `--head-oid` other than `git rev-parse --verify HEAD` in the ledger's checkout. |
| `stop_branch` | `git symbolic-ref --short HEAD` in the ledger's checkout at `--record`, which refuses a detached HEAD. `--begin-triage`, `--reopen`, `--write-triage-report`, `--commit-triage`, `--mark-triaged --path redesign`, stop recovery on resume and the conductor's pre-commit check require the current symbolic HEAD to equal it. Entries written before this field have none and skip the branch check. The stop-answer path never compares the ledger's `review_scope`. |
| `triage_start_oid` | HEAD when triage began. Absent before `--begin-triage` and after `--reopen`. |
| `reopened` | `true` once the user approved a fix for an escalated stop. A reopened stop closes only through `--commit-triage` or a later escalation and waiver; `--mark-triaged --path redesign` refuses it. |
| `escalation_reason` | Set on escalation: `needs_input`, `stop_round_uncommitted`, `dirty_tree`, `retired_key`, `interrupted_triage`, `missing_evidence` or `redesign_ci_unverified`. Triage records `needs_input` when it cannot establish complete active-decision coverage for the cluster's concrete paths and the fix's paths (a selector exit other than 0, or an unreadable selection). |
| `triage_round` | Set on `triaged` and `waived`: the stop round. Every `triaged` or `waived` entry must carry it as an integer equal to its `stop_round`; any other value fails the record validator. The key is retired up to that round; the latest value governs. |
| `triage_commit_intent` | Transient, so it is not in the key list above. `--commit-triage` writes `{tree, ref, report_sha256}` under the stop lock before it runs `git commit`, and removes it when the stop closes. `tree` is the approved tree, `ref` is `refs/heads/<stop_branch>`, and `report_sha256` is 64 lowercase hex characters of the stop's triage report. While it is present, `--write-triage-report` refuses a replacement. `--commit-triage` and `--resume-triage` close only when the commit matches `tree` and `ref` and the report still hashes to `report_sha256`. An intent written before the digest field has none; resuming one after HEAD moved exits 4 and leaves the stop pending. |
| `triage_commit`, `triage_path` | Set on `triaged`: the commit of the fix, and `fixer` or `redesign`. Last-round repair on resume refuses unless `triage_commit` still names a commit object reachable from HEAD. |

Statuses:

```list gauntlet-root-cause-stop-statuses
pending_triage
escalated
triaged
waived
```

`pending_triage` and `escalated` are open, and at most one stop is open. Every resume route, direct or ordinary, first binds the ledger to the current physical checkout with `gauntlet_checkout_ledger_path`, which refuses a ledger outside that checkout's `.gauntlet/` and returns the canonical path later helpers, `--prepare-round` included, use. `--begin-triage` and `--reopen` refuse a dirty tree: any tracked change, or an untracked file outside `.gauntlet/` and `.deep-review/`, whose untracked runtime state is exempt. Their Git checks run under `gauntlet_clean_git`, so no inherited `GIT_*` variable, config override or excludes file changes the answer. The allowed transitions are `--record` to `pending_triage` (`escalated` for a retired key), `--begin-triage` within `pending_triage`, `--escalate`, `--mark-triaged --path redesign` and `--commit-triage` from `pending_triage`, `--reopen` and `--resolve --as waived` from `escalated`. `--commit-triage` is the only way to close a stop with `triage_path: fixer`. It refuses to start unless the index equals HEAD and every changed path outside `.gauntlet/` and `.deep-review/` is on the path list. It also requires the stop round's triage report to pass `lib/strict-report.jq`, and refuses an ignored file or a skip-worktree or assume-unchanged index entry on the path list; `--begin-triage` runs the same check over the cluster's paths, and unrelated ignored files and sparse-checkout entries pass. Under the stop lock it rechecks `stop_branch` and `triage_start_oid` just before `git commit`, so hooks run, then reads the new commit's tree and parent from its raw headers and checks the branch ref names it. It then checks that the approved paths in the working tree equal the new commit and no other tracked file changed, so a hook that edits a file exits 4 with the stop open. Only when the staged and committed trees equal `--expected-tree` and the changed paths equal the path list does it reset `seam-tripwire.json`, mark the ledger epoch and mark the stop `triaged`. It exits 3 when HEAD moved and 4 when the commit does not match, leaving the stop open and the index as it found it; it never restores the index. When an earlier attempt recorded `triage_commit_intent` and HEAD has since moved, it exits 3 and names `--resume-triage`, which closes the stop on a HEAD whose tree, sole parent and branch match the recorded intent. Every stop mutator and every ledger write (`--init`, `--append`, `--mark-epoch`, `--bind-review-scope`) takes the ledger's own stop lock, the directory `<ledger dir>/.root-cause-stop.lock/<ledger file name>`, made with `mkdir`, which fails fast when another process holds it; a nested call that carries the holder's `GAUNTLET_STOP_LOCK_TOKEN` runs without taking it again. Separate ledgers in one directory never contend, and no ledger may be named `.root-cause-stop.lock` or `.root-cause-stop.lock.json`. Any other call leaves the file unchanged.

## Triage report

`root-cause-stop.sh --write-triage-report --round N` writes the post-stop fixer's report to `.gauntlet/<ledger-stem>/round-N/triage-report-<12hex>.json` through the noclobber temp `round-N/.triage-report-<12hex>.tmp`. It acts only on the one open `pending_triage` stop whose triage has begun, on that stop's branch. N must equal the stop's `stop_round`, and `<12hex>` is the first 12 hex characters of the stop's `root_cause_key`, so two stops at one round keep separate reports. Stdin must be exactly one strict JSON object, checked by `lib/strict-report.jq`: a second value, a duplicate key, `NaN`, `Infinity`, a non-finite number such as `1e400`, an integer token longer than 308 digits, an unpaired Unicode surrogate escape in any key or value, invalid UTF-8, or a present `design_deltas` that is not an array is refused and an existing report is kept. A valid surrogate pair is kept. Its claims are not added to the ledger.

The design delta sink selects triage reports from the stop record, never from file presence. For each ledger round it reads one report per stop with `status: triaged`, `triage_path: fixer` and `stop_round` equal to that round, preferring the keyed name. The legacy `round-N/triage-report.json`, written before keyed names, stands in only when exactly one stop qualifies for that round and its keyed report is absent. The sink checks each selected report, and every ordinary fixer report before any merge, with the same `lib/strict-report.jq`, so a report the writer publishes is always collectable. A selected report that is missing, unsafe, not one strict JSON object under that parser, or whose `design_deltas` is present and not an array makes the collection incomplete, so the sink reports `Design deltas: unknown`; an absent `design_deltas` is an empty array. A missing ordinary `fixer-report.json` stays a known empty contribution, but a missing prepared quick-mode fixer report (Codex) is incomplete collection.

A killed writer can leave `.root-cause-stop.tmp` or a `round-N/.triage-report-<12hex>.tmp`, and every later write to that file refuses. Nothing removes it automatically: the operator confirms no gauntlet or helper process is running and the exact file is untracked, removes it, and resumes.

## Mixed skein versions

Resuming a run with an older skein build after a root-cause stop or triage is unsupported: an older build ignores `epoch_floor` and the stop record. The ledger stays at schema 2.

## Derived findings file

`lib/findings-ledger.sh` reads the ledger and the per-round files read-only and writes `.gauntlet/<ledger-stem>.findings.json`. The Pi gauntlet writes a file of the same name and `schema_version` beside its own ledger ([Pi derived findings](#pi-derived-findings)). The record keys are equal; the top-level keys differ only in `skipped_rounds` here and `skipped_rows` in the Pi file, so a reader tells the two writers apart by that key. It is rebuilt at every terminal summary and on `--resume`; it is never a second source of truth, and `--fresh` removes it. No ledger may be named `*.findings.json` in any letter case: `convergence-ledger.sh` (every mode), `findings-ledger.sh` and the Pi ledger refuse a name that equals the suffix under case folding (ASCII case, plus U+FB01 for `fi` and U+017F for `s`, which a case-insensitive volume such as APFS also folds), so the derived file never replaces or removes another ledger. `findings-ledger.sh` refuses a path that Git tracks, or whose trackedness Git cannot establish, and leaves it unchanged; it also refuses an existing output with more than one hard link. The Pi writer goes through `_guard` and `_write` only (plan Resolved decision 6): it refuses a symlink or `..` component but does not ask Git, so it replaces a tracked file at that path. `findings-ledger.sh --schema` prints the lists below.

Top-level keys:

```list findings-top-fields
schema_version
tracking
skipped_rounds
findings
```

`schema_version` is 1. `tracking` is `false` when the ledger has no key-tracking, in which case only `open` and `deferred` can appear and `--table` says so in a footnote, printed only when the ledger has rounds and the file has findings. `skipped_rounds` counts rounds without `present-findings.jsonl` or `reconciled.json` (legacy or errored rounds), whose display fields are null.

Record keys (one record per distinct finding key):

```list findings-record-fields
id
key
status
file
line
category
summary
round_found
round_claimed
round_fixed
found_at_oid
fix_oid
root_cause_key
```

| Field | Meaning |
| --- | --- |
| `id` | `F-` plus the first 6 hex characters of `key`. When the key shares its first 6 or more characters with another key in the run, the id takes 8 characters, or one more than the longest shared prefix when that is longer, so ids stay unique. |
| `key` | The full hash from `scripts/finding-key.sh`; the identity. |
| `file`, `line`, `category`, `summary` | Display fields from the first round whose `present-findings.jsonl` has the key. Null when no round file has it. `file`, `category` and `summary` are a string or null: a row holding any other type fails the rebuild, which leaves the previous file in place, because `finding-key.sh` keys no such row and `--table` renders them as text. |
| `round_found`, `round_claimed`, `round_fixed` | Round numbers. `round_claimed` is the latest claiming round; `round_fixed` is the round whose full pass promoted the key, replayed from the ledger promotion rule. Null when not applicable. Also null when the replay cannot name one round: a version 1 ledger (unstamped, or stamped 1) can hold 0.16.1 rounds that stored an omitted `--present-keys` as an empty `present_keys` without `present_supplied`, so such a round is replayed both ways and a key keeps a round only when every replay consistent with `fixed_keys` and `pending_claims` agrees. |
| `found_at_oid` | HEAD at the start of the round that first found the finding, from `oids.json`. |
| `fix_oid` | HEAD after the fixer and applier commits of the latest claiming round. Set only for `claimed`, `fixed` and `regressed`, and null when that round committed nothing. |
| `root_cause_key` | The key on this finding's row in the `round_claimed` round's [`root-causes.jsonl`](#per-round-root-causes). Nullable: null for a trivial or unreported claim, for an unclaimed finding, and whenever that round has no row for the key. The Pi writer always writes null. |

Statuses, in precedence order (first match wins):

```list findings-statuses
regressed
fixed
deferred
claimed
open
```

| Status | Rule |
| --- | --- |
| `regressed` | Key is in `fixed_keys` and present in the last round. |
| `fixed` | Key is in `fixed_keys`, confirmed absent on a later full pass. |
| `deferred` | Key is in any completed round's `quarantine.jsonl`, or in an `open-guardrail8.jsonl` row whose integer `round` is a completed round (1 to the ledger's round count). The quarantine queue is cumulative and each round's file lists only that round's quarantined findings, so the reader takes their union. A round directory or Guardrail 8 row from a round the ledger never appended (an interrupted run) defers nothing. `--prepare-round N` copies `open-guardrail8.jsonl` to `round-N/open-guardrail8.base.jsonl`, and restores that copy before a rerun of round N clears the directory. While round N is unfinished the reader takes the union of the copy's rows and the file's, so an interrupted round's replaced or removed rows never erase a completed round's deferral and a stale copy never hides a row. The reader checks `round-N` with `gauntlet_state_path_writable`, expecting a directory, the check `--prepare-round` applies. When `round-N` is absent, or is an untracked directory, it reads the copy if one exists; a copy that is a symlink, is not a regular file, cannot be read or holds a malformed row fails the whole read. A `round-N` path the symlink guard refuses (a symlink at it or at an ancestor inside the checkout, or a `..` component) fails the whole read. Anything other than a directory at `round-N` is ignored silently. A `round-N` that Git tracks, or whose tracked state Git cannot determine, is ignored with a warning on stderr. |
| `claimed` | Key is in `pending_claims`: claimed, not yet confirmed. |
| `open` | Everything else, including a claimed finding that reappeared. |

`key`, `round_found`, `round_claimed` and every status except `deferred` come from the ledger alone. Round files supply display fields, oids and the `deferred` inputs. `fixer-report.json` supplies nothing: one that is a symlink, is not a regular file, cannot be read or is not one JSON object prints a warning on stderr naming its round and changes no output. A deleted round directory nulls the display fields and oids it held and drops its quarantine rows, so a finding deferred only by that round prints `open`; no other status changes. A key-tracking file also lists a deferred key the ledger never recorded, with null `round_found`. A blank line in `present-findings.jsonl`, `quarantine.jsonl` or `open-guardrail8.jsonl` is skipped; any other line that is not a JSON object with a non-empty string `key` fails the rebuild. When a completed round has no `quarantine.jsonl` (an older run or a deleted round directory) and the last round's `quarantine_size` is above 0, `--table` adds a footnote with that count.

## Conduct state

Written by the conductor to a repo-local, gitignored state file. Claude and Codex runtimes never share a file: the filename prefix (`state-claude-` or `state-codex-`) and `state_author` record the author.

Version history:

| Version | Added |
| --- | --- |
| 1 | Phase progress and resume metadata. An absent `schema_version` is v1. |
| 2 | The CI-parity gate fields: `ci_parity_request`, `ci_parity_request_written_at`, `ci_parity_result`, `ci_parity_dispatched`, `ci_parity_missing_resume_count`. `ci_parity_result` is the worker's report, stored whole; a report holding NaN, an infinite number or a lone surrogate, or one larger than 64 KiB as indented state JSON, is treated as malformed (`schema_error`, the result file kept) instead of being stored. So is a report whose `request_written_at_unix` is a bool or a number no finite float holds, such as an integer past the float range: the request stores `time.time()` and a resume binds the report to it by float equality. A stored request timestamp of that kind matches no report, which leaves the result file in place as stale. |
| 3 | `last_updated`, `session_id`, `completed_phases[].reviewer_findings`. All optional, none defaulted on load. |

Both runtimes stamp the current version (3) on save unless the state already carries a newer integer version. A Claude save writes a temporary file in the same directory and renames it over the state file, so a short or failed write raises and leaves the previous file whole. Both runtimes create a new file with requested mode 0600 (owner read and write only) on every save, replacing the previous file's mode. Loading differs by runtime. The Claude loader saves during a non-resume load, and so stamps 3, whenever v1 backfill fires (a missing `plan_content_hash`, `last_summary`, `plan_id`, `state_author` or `schema_version`). On `--resume` the Claude conductor writes nothing until it has confirmed that the stored `plan_path` matches, so a file that belongs to another plan stays as it was. When the plan matches but the completed phases no longer match it, the conductor saves the file once as `blocked` with its `blocker`, which stamps 3 and also writes any v1 backfill and `resume_base_sha`; a file whose status is `awaiting_ci_parity` or `ci_failed` is not saved, so its pending gate survives until the prefix is restored. Before loading, the Claude conductor copies a matching pre-partition legacy file (`state-<stem>-<digest>.json` or `state-<stem>.json`) to its own path as a save, so the copy carries version 3 and a fresh `last_updated`; the legacy file is never changed. The copy is bound to this plan: an absent, null or empty `plan_path` is set to the active plan path, so `--resume` accepts it. A legacy path is skipped only when nothing is there, or when it parses as a JSON object proven to belong elsewhere: its `state_author` names the other known runtime (`codex`; the known runtimes are `claude` and `codex`), or its `plan_path` resolves to another plan or names a path that does not exist. An absent, null or empty `plan_path` or `state_author` carries no owner, as in files written before the field existed. Any other entry at a legacy path is either copied or makes the conductor return `blocked` (`legacy conduct state cannot be migrated`) instead of starting over, because it may record completed phases: a file that cannot be opened or read, a symlink or other non-regular file, a file that is not a JSON object, has a non-string `plan_path` or `state_author`, an unknown `state_author` string or a `plan_path` whose strict resolution fails for any reason other than a missing component (one holding a NUL, an over-long name or a symlink loop, for example), a file over the 1 MiB read cap (its owner is unknown without reading it, so it blocks even if it belongs to another plan), or a matching file that cannot be saved as strict JSON within the cap. The Codex conductor takes only `base_sha` from a legacy file and starts its phase progress over by design. The Codex loader never writes on load. Otherwise a loaded file keeps its version until its next save. Claude 0.16.1 stamped 2 only when a `ci_parity_*` field existed; from the version that ships v3, both stamp on every save.

The new v3 fields:

- `last_updated`: UTC `YYYY-MM-DDTHH:MM:SSZ`, refreshed on every save.
- `session_id`: best-effort and optional. The Claude conductor copies the `CLAUDE_CODE_SESSION_ID` environment variable on a save when it is set and non-empty, and does not touch the field otherwise. It never removes the field, so it is the last session that saved with the variable set and may be stale. The variable name was observed in a Claude Code process; it is not a documented contract. The Codex conductor never writes the field.
- `completed_phases[].reviewer_findings`: the mid-phase reviewer's validated findings (`category`, `severity`, `finding`, `suggestion`, unkeyed). Absent means no data was recorded (an old file, or no reviewer ran). `[]` means a reviewer ran and found nothing. `null` is stored for a phase whose `commit_sha` is null. Entries are keyed by document position (`index`) and phase `label`: a resumed run replaces the entry for the same phase rather than appending, and two phases that share a label or a sha keep separate entries. A run that accepts a plan edit moving recorded phases (a Progress-complete phase added or removed before them) first sets each recorded entry's `index` to its phase's current position, so the next phase never replaces a finished one. Each row is validated before it is stored: a list with a row that is not an object with string `category`, `severity` and `finding` and a `suggestion` that is a string, null or absent is treated as no validated review, and the key stays absent. So is a list that nests more than 32 levels deep, holds a value strict JSON cannot carry (NaN or an infinite number, such as `1e309`, which Python's parser accepts, or a lone surrogate such as `\ud800`, whose escape jq rejects), or whose JSON encoding exceeds 64 KiB, and so is a report the JSON parser rejects, such as one with an over-long integer or nesting past the parser's recursion limit; the phase still completes. Every save writes strict JSON. A loaded file's `reviewer_findings` that strict JSON cannot carry are dropped on the next save; any other such value makes the save fail and the previous file stays. A save that would make the file larger than the loader's 1 MiB read cap drops `reviewer_findings` from every phase; if the file is still too large the save fails and the previous file stays. The findings are raised against the phase; they carry no fixed or open status.

The two runtimes export different `STATE_FIELDS`. Each list below is that runtime's export, unmodified.

Claude `STATE_FIELDS` is exactly the set of fields the Claude conductor writes. It does not include `autonomous`, which only the Codex conductor persists:

```list conduct-state-fields-claude
app_check
base_sha
blocker
ci_parity_dispatched
ci_parity_missing_resume_count
ci_parity_owed
ci_parity_request
ci_parity_request_written_at
ci_parity_result
ci_parity_skipped
completed_phases
completed_phases[].reviewer_findings
current_phase_title
iteration_count
last_summary
last_updated
phase_index
plan_content_hash
plan_id
plan_path
resume_base_sha
schema_version
session_id
stall_count
stall_signatures
state_author
status
```

The Claude conductor writes every field in its list, so the page has no `conduct-unwritten-fields-claude` list; the test fails when a write disappears.

Codex `STATE_FIELDS` lists the fields the Codex conductor writes, including `autonomous` and `paused_stash_rev`.

```list conduct-state-fields-codex
app_check
autonomous
base_sha
blocker
ci_parity_dispatched
ci_parity_missing_resume_count
ci_parity_owed
ci_parity_request
ci_parity_request_written_at
ci_parity_result
ci_parity_skipped
completed_phases
completed_phases[].reviewer_findings
current_phase_title
iteration_count
last_summary
last_updated
paused_stash_rev
phase_index
plan_content_hash
plan_id
plan_path
resume_base_sha
schema_version
stall_count
stall_signatures
state_author
status
```

Each `completed_phases[]` entry carries `index`, `label`, `title`, `commit_sha`, `tests` and `iterations`, plus `rogue_commit_sha` for a rogue-commit phase, `no_op: true` for a phase that staged nothing and so made no commit, and `reviewer_findings` as described above. Neither runtime exports these entry fields, so this list is the contract, and the test checks every phase-entry write in both conductors against it in both directions:

```list conduct-phase-entry-fields
commit_sha
index
iterations
label
no_op
reviewer_findings
rogue_commit_sha
tests
title
```

`commit_sha` is null for a rogue-commit phase. A no-op phase records the unchanged `HEAD` as its `commit_sha`, so no-op phases can share one sha. `tests` is `passed` or `skipped`, with a `-but-rogue` suffix when a worker committed. In both runtimes `phase_index` is the number of `completed_phases` entries after every save that records a phase.

Statuses a state file can carry on disk (`PERSISTED_STATUSES`, identical in both runtimes):

```list conduct-persisted-statuses
awaiting_ci_parity
awaiting_user
blocked
ci_failed
complete
paused
running
schema_error
```

`app_check` is optional and was added without a version bump. It is an object that exists while a plan's reviewed header says `**App Check:** required`. Its keys:

- `result`: `pending`, `passed`, `failed: <reason>` or `could not run: <reason>`. Any value but `passed` means that the run is not finished, whatever `blocker` says. Readers test `result` and `head_sha` alone and ignore keys they do not know. A run also needs an absent `ci_parity_owed` to finish.
- `head_sha`: the commit that the check was offered for, started on and passed on. Absent until conduct first offers the check. A `passed` record whose `head_sha` is absent or is not HEAD does not finish a run: the check starts again. The lock covers the state file, not Git, so HEAD can move after the last comparison. The record still names the commit that was checked, and the next `--resume` opens the check again.
- `attempt_id`: an ID of 32 hex digits, present while conduct offers the check or a session runs it. Starting the check replaces it, and a new offer replaces it again. Only the session that holds the current ID can record a result, under the state lock, so an aborted, restarted or resumed run refuses an old session's result. Each attempt has its own result file, `.conduct/app-check/result-<attempt_id>.json`, and conduct reads only the file of the ID it is given.
- `started`: `true` between the start of the check and its result.

A new phase, a new HEAD or a failed CI-parity gate turns a `passed` record back to `pending`.

`ci_parity_skipped` is optional and was added without a version bump. It is `true` after `--skip-ci-parity` resolved the CI-parity gate. A new CI request or a phase start removes it. In a file from before this field, a requested gate with no valid pass counts as owed when the plan requires the App Check.

`ci_parity_owed` is optional and was added without a version bump. It is an object that exists while a CI-parity gate still has to run: its `ci_cmd` is the `--ci-cmd` value, or null when conduct detects the command. A plan without a required App Check gets it only when a resume would otherwise lose a gate that it asked for.

- Set: in the first state save of a run that asks for the gate, before any phase runs. A `--resume` also sets it when the last request is outstanding, failed or malformed, or passed for an older HEAD or a different command. A run that blocks on changed finished phases also sets it when it asked for the gate. These three rules need a required App Check. For every plan, a run that finds no CI command sets it, and so does a `--resume` without `--skip-ci-parity` that has a phase to run while the last request has no pass, or that follows a phase cap after a failed gate.
- Kept: by a phase start, a failed, missing or malformed result, and a header that no longer requires the App Check. A plain `--resume` with every phase done then runs the gate.
- Cleared: by an accepted pass for HEAD, or by `--skip-ci-parity` once every phase is done.

A phase start clears `ci_parity_request`, `ci_parity_request_written_at`, `ci_parity_result` and `ci_parity_skipped`, and leaves `ci_parity_dispatched` false or absent.

The report in `ci_parity_result` names the tested commit in `head_sha`. Conduct accepts a report only when that commit is the request's `head_sha`. A report without the key, from an older runner, is accepted only when the plan requires no App Check and has no CI debt. A `head_sha` that is not a string is malformed.

Statuses only a `ConductResult` carries, never written to state (`RESULT_ONLY_STATUSES`):

```list conduct-result-only-statuses
aborted
preflight_fail
```

Forward-compat rule: an absent version reads as 1. A non-integer `schema_version` differs by runtime: Codex refuses the file (`schema_version must be an int`) and treats an integer below 1 as 1; the Claude loader ignores a non-integer value and reads on, and its next save stamps 3. A version is an integer from 1 to 999999999999999 (15 digits, the gauntlet ledger's bound); a larger integer is not a version: neither runtime warns for it, and the next save stamps 3. A version of 1 or more outside the known set `{1, 2, 3}` warns once per process (`state file written by newer schema_version=<n>; reading known fields only`) and reads the known fields; a fresh `--resume` is a new process and warns again. Both runtimes preserve versions above 3 on save, so a later process warns again. A file carrying `incompatible_with_pre_vN` set truthy is refused by loaders that know the marker. Future versions add only optional fields or fields with documented safe defaults for older readers. `app_check` and `ci_parity_owed` are named exceptions: their meaning is required, but they are opt-in and mid-run downgrades are unsupported, so they do not write `incompatible_with_pre_vN`. An older conductor ignores an open check and an owed CI gate, and can end the run `complete` without either.

Downgrade: switching to an older conductor in the middle of a run is unsupported. A 0.16.1 writer that saves a v3 file does not reliably re-stamp the version: Claude 0.16.1 stamps `2` only when a `ci_parity_*` field exists, and neither 0.16.1 runtime drops unknown keys. A `schema_version` of 3 therefore does not guarantee `last_updated` is fresh.

## Pi gauntlet ledger

Written by `plugins/skein-pi/lib/pi_ledger.py` to the Pi ledger path. Its shape differs from the gauntlet ledger. `tests/plugin/test-state-schema-doc.sh` checks the root fields against a new ledger and the round statuses, gate statuses and decisions against the `pi_ledger.py` constants the reader validates with. The round and gate fields in the table are prose only.

Root fields:

```list pi-ledger-root-fields
schema_version
target
rounds
decision
```

| Field | Meaning |
| --- | --- |
| `schema_version` | 1. |
| `target` | The review target. Must equal the target the reader passes. |
| `rounds` | Array of round outcomes with `round` (1-based, sequential), `status`, `gates` (non-empty array of `{gate, status, findings}`), an optional `findings_count`, and an optional `claimed`. |
| `decision` | One of the decisions below. |

Round statuses:

```list pi-ledger-round-statuses
continue
success
partial
degraded
zero_runnable
```

Gate statuses:

```list pi-ledger-gate-statuses
passed
findings
skipped
degraded
```

Decisions:

```list pi-ledger-decisions
no-rounds
continue
success
partial
degraded
zero_runnable
cap
```

`claimed` is an optional list of finding objects per round, the only source of the derived `claimed` status. The Pi skill persists only the claims whose patches it applied and verified (`review_gauntlet.landed_claims`): each fixer patch names the claims it fixes, and a claim is recorded only when a patch names it and every patch that names it was verified. A claim with no patch, or with a declined or unverified patch, is not recorded, even when another claim's patch in the same file landed, so its finding stays `open`. It was added without a version bump. This differs from the gauntlet ledger and conduct state, which bump `schema_version` for new fields: the Pi reader ignores unknown round keys, so a 0.16.1 Pi reader still reads a ledger that carries `claimed`, and `schema_version` stays 1.

Forward-compat rule: Pi rejects any `schema_version` other than 1 (`PiLedger.read()` raises). There is no warn-and-read mode.

## Pi derived findings

`plugins/skein-pi/lib/pi_findings.py` derives `<ledger-stem>.findings.json` beside the Pi ledger from `rounds[].gates[].findings`, deduplicated by key across gates, plus each round's optional `claimed`. The key is a Python port of `finding-key.sh` in `plugins/skein-pi/lib/pi_finding_key.py`; a test pins that the two produce equal keys on shared fixtures. The `id` follows the gauntlet rule, and a test pins equal ids for the same key set. The Pi skill runs it only after an invocation that appended at least one round, so a `zero_runnable_gates` preflight stop writes no findings file, even when an earlier run's ledger exists; on a first run it creates no ledger. The file is strict JSON: a lone surrogate in any string is written as U+FFFD, and a record that would hold NaN or an infinite number (a `line` of `1e309`, which Python's parser accepts, for example) makes the write fail and leaves any previous file in place.

Top-level keys (`schema_version` is 1; `skipped_rows` counts `rounds[].gates[].findings` rows that are not objects or have no usable key, and replaces the gauntlet's `skipped_rounds`. A row has no usable key when `file`, `category` or `summary` is present and not a string or null, when any string in the row (a key or a value at any depth, `line` and `evidence` included) holds a lone high surrogate, since jq then rejects the row's whole JSONL line in `finding-key.sh`, or when all three are empty after normalisation. A missing or null field counts as an empty string, so a row with a null `file` and a non-empty `summary` is kept. Rows in a round's `claimed` list are never counted):

```list pi-findings-top-fields
schema_version
tracking
skipped_rows
findings
```

Record keys equal the gauntlet record keys. The oids and `round_fixed` are always null, and `root_cause_key` is always null:

```list pi-findings-record-fields
id
key
status
file
line
category
summary
round_found
round_claimed
round_fixed
found_at_oid
fix_oid
root_cause_key
```

The Pi gauntlet records no root causes, so its `root_cause_key` stays null. The root-cause stop rule and its triage are Claude and Codex only, pending a follow-up plan.

Pi has no later-pass confirmation, no regression terminal and no persisted quarantine record, so it emits two statuses, in precedence order:

```list pi-findings-statuses
claimed
open
```

`claimed` means a round claimed the key and no later round shows it. `open` is everything else, including a claimed key that reappears in a later round.

## What is not promised

- `deferred` sees only quarantine that a `quarantine.jsonl` file or `open-guardrail8.jsonl` still records. A finding quarantined only in a round without `quarantine.jsonl` (a run older than that file, or a deleted round directory) prints `open`.
- A Pi `root_cause_key` is always null.
- A ledger without key-tracking cannot tell `claimed` or `fixed` from `open`; the findings file records `tracking: false`.
- The gauntlet's `fix_oid` assumes the fixer commits its fixes. An uncommitted fix records null.
- Conduct attribution of reviewer findings is approximate. The reviewer reads the staged diff before the boundary commit, and nothing in conduct pins the tree between the review and the commit, so a finding is "raised against" the phase and its `commit_sha`, not proven to be in it.
- Pi `tracking` is always `true`, even for a 0.16.1 ledger that never recorded claims; such a ledger derives all `open`. Pi `claimed` records a claim, not evidence that the fix applied and validated, so a run that ends before a later round can print `claimed` for a patch that did not land.
- A Pi `claimed` record can be an orphan with a null `round_found` when Pi's own claim matching and the ported key disagree on a summary.
- `session_id` is best-effort and Claude-only.
- A mid-run downgrade of a conductor, and resuming one runtime's state file with the other, are unsupported.
- Round files under `.gauntlet/<run>/round-N/` are run state. Only the files named on this page are a contract, and only through the derived findings file.
