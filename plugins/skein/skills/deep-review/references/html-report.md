<!-- reference: HTML report step, read only with --report -->

### 5.5. Render the HTML Report (`--report` only)

Before building the suppress-keys file, Read `references/reconcile.md` if the audited envelope or its report capture rules are no longer visible. If Step 4.5 ran, Read `references/auto-fix.md` if its manifest rules are no longer visible.

Runs only when `--report` was passed, after Step 5 (and therefore after both Step 4 and Step 4.5). Without the flag this step does not exist: do not create scratch files and do not call the hook.

**Shell state does not span Bash tool calls.** Set every variable the hook call uses in that same call, as the fence in step 2 does. Substitute the literal paths `mktemp` printed (the envelope path was noted in Step 3.5; note the keys path when you create it) and the literal `base_commit`/`head_commit` values from Step 0. In the `jq` call in step 1, substitute the literal paths for `$report_envelope` and `$report_keys` as well. Write each printed path as a single-quoted shell literal, using `'\''` for any embedded single quote.

1. **Build the suppress-keys file.** Create a second scratch file with `mktemp`, outside `.deep-review/`: `report_keys="$(mktemp "${TMPDIR:-/tmp}/skein-report-keys.XXXXXX")"`. Write one key per line, `file<TAB>line<TAB>category`, with an empty `line` field for a finding with no line (null, absent, or the reconciler's `-1`), and `file` spelled as in the audited envelope. For an **unanchored** finding (empty `file` or empty `line`), append a fourth field, `file<TAB>line<TAB>category<TAB>summary`: the finding's `summary` (else `finding`) copied verbatim, with each tab, CR and LF replaced by one space. A 3-field key never drops an unanchored finding, so without the summary one key would otherwise cover every unanchored finding of that category. Append the summary the same way for an anchored finding that shares its `(file, line, category)` with another audited finding (Step 3.5 item 2's output uniqueness rule), such as a set-aside decision candidate beside a same-line excuse, because a 3-field key drops every finding at that signature; this holds for (a) and (b) alike. Include a key for (a) each finding that Step 4 suppression dropped, and (b) each finding an applied auto-fix fixed, when `--auto-fix=trivial` ran. For (b), read the manifest the applier reported (`apply-auto-fix-code: manifest written to <path>` on stderr; `.deep-review/auto-fix-<unix>-<pid>.json`, a JSON array of `{kind, file, line, status, commit_sha, before_sha}`) and take every entry whose `status` is `applied`. The manifest has no category, so match audited findings by `kind`, `file`, and `line`, and emit a suppress key only when exactly one finding matches. If multiple categories share that location and kind, leave them visible because the manifest cannot identify which category the applier fixed:

   ```
   jq -r --slurpfile env "$report_envelope" '
     .[] | select(.status == "applied") as $m
     | [$env[0].findings[] | select(has("auto_fix") and .auto_fix.kind == $m.kind and .file == $m.file and (.line | tostring) == ($m.line | tostring))] as $matches
     | select($matches | length == 1)
     | $matches[]
     | . as $f
     | (if .line == null or .line == -1 then "" else (.line | tostring) end) as $ln
     | ([$env[0].findings[] | select(.file == $f.file and (.line | tostring) == ($f.line | tostring) and .category == $f.category)] | length > 1) as $shared
     | [(.file // ""), $ln, .category]
       + (if (.file // "") == "" or $ln == "" or $shared then [((.summary // .finding // "") | gsub("[\t\r\n]"; " "))] else [] end)
     | join("\t")
   ' '<manifest path>' >> "$report_keys"
   ```

   The renderer drops an anchored finding when all three fields match exactly, and an unanchored finding only when all four fields match. It is a filter, never a dedup.
2. **Call the bundled hook once**, passing both scratch files by path, with `--cleanup`. `--base`/`--head` are the `BASE_COMMIT`/`HEAD_COMMIT` already resolved in Step 0 and persisted as `base_commit`/`head_commit`; the `if` guard drops both when either is empty (the report then says the diff scope is unavailable). Build the flags as an array, as below: a `:+` word-list expansion is split into separate arguments by bash but passed as one argument by zsh (the shell Claude Code's Bash tool uses on macOS), which the hook rejects as an unknown argument. The output is the latest-run view for this harness, like `latest-claude.json`:

   ```
   [[ "${CLAUDE_PLUGIN_ROOT}" == /* && -d "${CLAUDE_PLUGIN_ROOT}/skills" ]] || { echo "CLAUDE_PLUGIN_ROOT: not set to the plugin root; see SKILL.md" >&2; exit 1; }
   REPO_ROOT="$(git rev-parse --show-toplevel)"
   report_envelope='<literal envelope path from Step 3.5>'
   report_keys='<literal keys path from step 1>'
   BASE_COMMIT="<base_commit from Step 0, or empty if unknown>"
   HEAD_COMMIT="<head_commit from Step 0, or empty if unknown>"
   report_args=(--root "$REPO_ROOT" --out "$REPO_ROOT/.deep-review/report-claude.html"
     --envelope "$report_envelope" --suppress-keys "$report_keys")
   if [[ -n "$BASE_COMMIT" && -n "$HEAD_COMMIT" ]]; then
     report_args+=(--base "$BASE_COMMIT" --head "$HEAD_COMMIT")
   fi
   "${CLAUDE_PLUGIN_ROOT}"/skills/deep-review/scripts/report-hook.sh "${report_args[@]}" --cleanup
   ```

3. **`--cleanup` deletes both scratch files when the hook returns, success or failure.** The hook removes its own `--envelope` and `--suppress-keys` inputs on every exit path, and only `skein-report-*` regular files directly inside the system temp dir; anything else stays with a warning. If any command after the envelope capture fails before the hook runs, immediately remove the exact envelope path recorded from `mktemp`; if the suppress-keys file has already been created, remove its exact recorded path too, then stop the report workflow. On the normal path, the hook owns cleanup.
4. Relay the hook's `report written: <path>` line and any `report-hook: warning:` lines. The report is labelled "as reviewed; suppressed and auto-fixed findings omitted". The hook always exits 0: a guard refusal, a missing `python3`, a failing `git` or a failing renderer each warn and skip the report. None of them changes the findings, the Step 5 output, or the exit status.

If `${CLAUDE_PLUGIN_ROOT}/skills/deep-review/scripts/report-hook.sh` is absent, or no audited envelope file was captured (a run that did not reach Step 3.5), warn and skip the report, then still delete any scratch file created: when the hook is present but the envelope is missing, call it with `--cleanup` and only `--suppress-keys "$report_keys"` (it skips the render and removes the file); when the hook itself is absent, name the scratch paths in the warning so the user can remove them. Never abort the review for a report problem.
