<!-- reference: HTML report step, read only with --report -->

### 5.5. Render the HTML Report (`--report` only)

Before building the suppress-keys file, read `references/reconcile.md` if the audited envelope or its report capture rules are no longer visible. If Step 4.5 ran, read `references/auto-fix.md` if its manifest rules are no longer visible.

Run this step after the normal Step 5 output only when `--report` was passed. Without the flag,
do not create scratch files or call the hook.

Write each printed path as a single-quoted shell literal, using `'\''` for any embedded single quote.

1. Create a scratch suppress-keys file outside `.deep-review/`. For an anchored finding (non-empty
   `file` and line), add `file<TAB>line<TAB>category`. For an unanchored finding (empty `file` or
   line), add `file<TAB>line<TAB>category<TAB>summary`, using the finding's `summary` (else
   `finding`) with each tab, CR and LF replaced by one space. Append the summary the same way for an
   anchored finding that shares its `(file, line, category)` with another audited finding (Step 3.5
   item 2's output uniqueness rule), such as a set-aside decision candidate beside a same-line excuse, because
   a 3-field key drops every finding at that signature; the applied-fix keys in step 2 follow the
   same rule. Use an empty line field for null, absent, or `-1` lines. Do not interpolate finding text into shell code; write keys as file data.
2. If Step 4.5 applied trivial fixes, append tuples for those fixes by joining the applier's
   `.deep-review/auto-fix-<unix>-<pid>.json` manifest to the audited envelope. The manifest is an
   array of `{kind, file, line, status, commit_sha, before_sha}` objects and has no category. For
   each `status == "applied"` entry, match audited findings with an `auto_fix` block by `kind`,
   `file`, and `line`. Emit a suppress key only when exactly one finding matches; if multiple
   categories share that location and kind, leave them visible because the manifest cannot identify
   which category the applier fixed:

   ```bash
   report_envelope='<exact captured envelope path>'
   report_keys="$(mktemp "${TMPDIR:-/tmp}/skein-report-keys.XXXXXX")"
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

   A 3-field key suppresses only an anchored finding. An unanchored finding is suppressed only
   when all four fields match, so one missing-line key cannot hide every finding in a category.
   This report omits suppressed and applied-auto-fixed findings after review.
3. Call the bundled hook once with the audited envelope and suppress-keys file. Shell state does
   not span calls: set `REPO_ROOT` and the literal base/head commit values from Step 0 in this same
   call. If either commit value is unavailable, omit both flags. Pass `--cleanup`; the hook removes
   its own validated scratch inputs on every exit path. Keep the call in one shell command:

   ```bash
   report_envelope='<exact captured envelope path from Step 3.5>'
   report_keys='<exact path printed by mktemp in the preceding step>'
   REPO_ROOT="$(git rev-parse --show-toplevel)"
   BASE_COMMIT="<literal base commit from Step 0, or empty>"
   HEAD_COMMIT="<literal head commit from Step 0, or empty>"
   report_args=(--root "$REPO_ROOT" --out "$REPO_ROOT/.deep-review/report-codex.html"
     --envelope "$report_envelope" --suppress-keys "$report_keys")
   if [[ -n "$BASE_COMMIT" && -n "$HEAD_COMMIT" ]]; then
     report_args+=(--base "$BASE_COMMIT" --head "$HEAD_COMMIT")
   fi
   report_args+=(--cleanup)
   "$SKILL_DIR"/scripts/report-hook.sh "${report_args[@]}"
   ```

   If any command after the envelope capture fails before the hook runs, immediately remove the
   exact envelope path recorded from `mktemp`; if the suppress-keys file has already been created,
   remove its exact recorded path too. Then stop the report workflow. On the normal path, leave
   cleanup to the hook.

4. The hook deletes both scratch inputs when `--cleanup` is passed, including on renderer failure,
   guard refusal, or argument errors. It only removes `skein-report-*` regular files directly in
   the system temp directory; other paths remain with a warning. If the hook is absent, print a
   warning and run `rm -f "$report_envelope" "$report_keys"` on the exact paths recorded from
   `mktemp`.
5. Relay `report written: <path>` and any `report-hook: warning:` lines. The hook always exits 0;
   guard refusal, missing Python, git failure, or renderer failure warns and skips the report without
   changing findings, normal output, or the run's exit status.

If the bundled hook is absent or no audited envelope was captured, warn and skip report generation,
then remove any scratch file created. Never fail the review because of a report problem.
