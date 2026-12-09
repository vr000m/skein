# skein — project instructions

Global preferences live in `~/.claude/CLAUDE.md` (owned by sync-computer). This file holds only what is specific to skein. Read [AGENTS.md](../AGENTS.md) before editing skills. See the [contributor reference](../docs/contributor-reference.md) for architecture, mirror conventions, and release details.

## Releases
- **Cut and re-sync releases through `skein:release`.** Use `/release X.Y.Z` after the release-bearing PR is merged and local `main` is current; do not hand-run `git tag` + `gh release create`. Bump the version in both plugin manifests (see the [release procedure](../docs/contributor-reference.md#cutting-a-release)).

## Review gates
- When the skein plugin is available, run `skein:review-gauntlet` (or set a dev-plan's **Review Gates:** field) rather than hand-running the gates. Otherwise hand-run `/code-review` and `/security-review` before merging (`/deep-review` is a skein skill and is not available either).
- `/code-review` cannot be chained by review-gauntlet (harness blocks model invocation); run `/code-review xhigh --fix` yourself before merging.
- If a `conduct` or `review-gauntlet` run is interrupted, resume via `--resume` (state lives in `.conduct/` and `.gauntlet/`); do not restart from scratch.
- Once reviews have converged, run `/update-docs` — review-gauntlet only chains the review gates.
- Every fixer brief and every fixer commit must run `just ci`; partial recipes have hidden lens-test regressions across rounds.

## Mirrors
- Claude and Codex skill mirrors use different path anchors (`${CLAUDE_PLUGIN_ROOT}` vs `"$SKILL_DIR"`); never collapse them. Codex-mirror edits go through `codex:rescue`, Codex half first, then align the Claude half in the same commit. Details in AGENTS.md.
- Release `lib/*.sh` scripts carry no path anchor and are byte-identical across the Claude and Codex mirrors (`RELEASE_LIB_PARITY_FILES`): after the Codex half is edited, `cp` it over the Claude copy rather than re-editing.

## Testing
- Background `just ci` (`run_in_background` + Monitor); a full run can exceed the foreground Bash timeout.
- Fast tier between edits: `just ci-fast` (the `core` group). One group: `just ci-group NAME` (`core`, `parity-release`, `parity`, `gauntlet-a`, `gauntlet-b`, `pytest`; `py313` is CI-only). `just check-ci-coverage` proves the groups cover the same recipes as `just ci`.
