# Release Preflight

Release preflight reports on an explicit version in the current checkout. It reads the working-tree `CHANGELOG.md` and uses the resolved HEAD commit for manifests, the release template and the lockfile. The report identifies that commit. Uncommitted edits to committed-input files are ignored. The mode writes no repository files, drafts no section and prints no Git or GitHub mutation commands. Temporary section bytes live outside the repository and are cleaned up.

## Checks

| Check | What the row means |
| --- | --- |
| `changelog-section` | Checks that the target section has publishable content after the committed template's exclusions and removal of compare-shaped lines. It uses the same section rules as the re-sync gate. A missing or empty section, or filtered section bytes containing a NUL or invalid UTF-8, yields `fail` with a detail naming `/update-docs`. A committed `.release-template.json` that is a symlink, directory or gitlink yields `fail`. Template bytes containing a NUL, invalid UTF-8 or an unpaired Unicode surrogate escape also yield `fail`. |
| `manifest-versions` | Discovers tracked `.claude-plugin/plugin.json`, `plugins/*/.claude-plugin/plugin.json`, `plugins/*/.codex-plugin/plugin.json` and root `package.json`. A valid root `package.json` without a top-level `version` key is skipped. A discovered path must be a regular-file blob. A symlink, directory or gitlink yields `fail`. Plugin manifests must have a string `version` equal to `X.Y.Z`, with no `v` prefix. A differing string version in root `package.json` yields `warn` with its path, actual version and expected version. Malformed JSON, an unpaired Unicode surrogate, an invalid version field or a plugin mismatch yields `fail`, including when root `package.json` also differs. No version manifests yields `skip`. An existing local `vX.Y.Z` also yields `skip` in standalone mode. |
| `lockfile-churn` | Reports `warn` when tracked `uv.lock` changed from PREV to the target commit while `pyproject.toml` did not. PREV is the highest strict SemVer local `vX.Y.Z` tag below the target version. The row describes it as “local tag, unverified against origin”. A missing tracked `uv.lock`, an empty set of earlier tags, a PREV tag that resolves to a tree or blob, or a PREV commit outside the target's ancestry gives `skip`. |
| `notes-size` | The script returns `deferred` and supplies the filtered section bytes when available. The skill measures those bytes using Step 3's editorial transport and reports the result as an advisory `warn`. Release composition can condense the section and add a summary, compare line or template marker. Step 4's editorial verdict uses the exact release body confirmed for Step 6. If the checker is unavailable, the detail reads `Editorial preflight unavailable`. |

Standalone preflight requires Git 2.31 or later for its absolute Git-directory lookup. Pass the repository root as `--repo` and the full 40-hex commit ID as `--head-sha`. If `--repo` points to a subdirectory, the script still reads committed paths relative to the repository root. Pin jq when manifest discovery requires it or the target commit holds `.release-template.json`. A valid root `package.json` without a version key needs no jq of its own. `pyproject.toml` only participates in the lockfile comparison.

Single-Version Mode runs only `manifest-versions` through this script. Pin jq when the discovered manifest inputs require it. A committed release template alone has no effect on this check. The check runs at Step 4 for a new tag on the verified live tip, using the recorded target SHA. A validation or environment failure stops the run before tag confirmation. A warning is shown before confirmation.

## Read the report

Read the status with its detail for each check.

- `ok` means the check passed.
- `fail` means a validation check failed. `failed_gate` names the first failed check.
- `warn` means an advisory result.
- `skip` means the check did not apply or lacked a usable comparison.
- `deferred` means the script left the editorial measurement to the skill.

Exit `0` covers completed checks with any mix of `ok`, `warn`, `skip` and `deferred`. Exit `1` means a check failed or the request was invalid. Exit `2` means an environment failure. Causes include an unresolved repository path, an unreadable target commit, tree or required blob, a failed local target-tag lookup, an unusable required executable or tool verdict, an unreadable CHANGELOG or unresolvable CHANGELOG path, a CHANGELOG normalization or extraction failure, an I/O error checking the template bytes or reading its exclusions, and failure to resolve, allocate or remove section scratch space. If jq cannot evaluate a manifest that passed the script's JSON syntax check (for example, at jq's nesting limit), the script reports `jq-unresolvable`.

Failed local tag lookups, inventory reads and ancestry checks report `tags-unreadable`. Failed tracked-file comparisons report `lockfile-unreadable`. A scratch directory that is unavailable during template validation reports `scratch-unavailable`.

The script validates `--section-out` before checking the CHANGELOG. An unresolvable parent yields exit `2` with `rows: null`. An existing destination or a destination inside the repository is an invalid request and yields exit `1`. If writing the filtered section fails after validation, the script exits `2` with the row it already collected. On exit `2`, `failed_gate` and the diagnostic identify the environment failure. The report includes rows collected before the failure and uses `rows: null` when none were collected.
