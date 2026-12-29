# Task: split the six largest skills into a short core plus step files

**Status**: In Progress
**Component**: review-skills, conduct, deep-review, release, review-gauntlet, review-plan, update-docs
**Plan format**: 2
**Assigned to**: Claude (Claude mirror, scripts, tests, docs); Codex (Codex mirror fixes from the review)
**Priority**: Medium
**Branch**: claude/project-thread-qhq632
**Created**: 2026-12-28
**Completed**: YYYY-MM-DD (fill when done)
**Review Gates**: none

## Objective

Each of the six largest skills loads a short core and reads the detail of a step when it reaches that step. The split moves the rules without rewriting them. Decisions 3, 5 to 11 and 14 to 19 list the behaviour that does change.

## Context

The six skills loaded 10,000 to 61,000 tokens per invocation. After auto-compaction Claude Code keeps only the first 5,000 tokens of a skill, so a long run lost most of its rules. The commits `ae4654fe` to `f89458ab` landed before this plan existed. This plan records the decisions and the fixes from the review of PR #91.

## Requirements

### Decisions

1. **Move, do not rewrite.** `scripts/assemble-skill.py` puts a split skill back together, and the contract tests read that text.
2. **Render lens prompts with a script.** `scripts/render-lens-prompts.py` is the only owner of escaping and placeholder substitution. The orchestrator supplies inputs only. `deep-review`, `review-plan` and `review-gauntlet` (Claude and Codex) therefore need `python3` 3.9 or newer.
3. **Fail on a wrong input.** The renderer refuses an unknown revision, a missing plan file, an unused value and a missing preamble. An absent section gives the documented default and a stderr note.
4. **Check the pointer text itself.** The assembler drops it, so `tests/parity/test_split_skills.py` pins its safety rules and compares the two mirrors.
5. **Guard on a directory, not on a non-empty value.** A core read again with the Read tool shows the literal `${CLAUDE_PLUGIN_ROOT}`. A copied literal is not empty, so a `:?` guard let it through.
6. **Refuse unsafe plan paths once.** `deep-review` and `review-plan` check the path before any command, so every double-quoted use is safe.
7. **Pi is not split.** Its skills are short. It takes only the corrected closing-tag rule.
8. **Read the Review Checklist at the merge base.** `review-plan` now does this, as `deep-review` did, so a branch cannot dismiss findings about its own plan. Without a merge base it applies no checklist and says so. It never falls back to `HEAD`.
9. **Name the `/code-review` level.** Claude can start `/code-review` in current versions, so the skills no longer say it cannot. It is still not a gauntlet gate. The default level is `high`.
10. **Correct the Agent tool's `effort` claim.** `fan-out` (Claude) no longer says that the tool has no per-call `effort`.
11. **Ask before the plan is edited.** `review-plan` asks the acceptance question before `--auto-fix=trivial` applies its edits, also with `--batch`. The old text asked after them, although the applier's own precondition is an accepted plan.
12. **A step loads the rules it borrows.** Before a step uses a rule from another step file, its pointer block or its own text says to read that file. `PREREQUISITES` in `tests/parity/test_split_skills.py` lists every such pair, and an unlisted mention of a step file fails. Decision 16 covers a step that needs a rule and does not say so. "Above" and "below" point only into the same file. A bare "Step 5" is not checked. `release` reads `step-5-tag.md` at Step 3 for its scratch-file rules only, and runs no Step 5 command before the confirmation. An untemplated release still never reads `template-subsystem.md`.
13. **Keep three forms of the trunk snippet.** `update-docs` and `deep-review` need the trunk's branch name. `review-plan` needs only a commit, so its loop never puts a branch name in a shell word. The `deep-review` checklist loop is the same, but takes the merge base with the reviewed head. `scripts/check-trunk-snippet-parity.sh` compares each form across its copies.
14. **One contract for lens templates and sections.** A template is one header line, a blank line and a body that is not empty, with LF or CRLF line endings. A file that another template opens with is not a lens, and an unknown lens name is a usage error (exit 2). One parser for CommonMark `#` headings and code fences finds the start and the end of a section. Only a space and a tab are blank. An underlined (setext) heading is plain text, because its underline looks like a rule or a table row.
15. **Keep the decision selection file until every lens is terminal.** A retry of any lens passes the same file. A `--continue` run selects again. The printed path goes into each command in single quotes.
16. **Each way into a skill loads the shared rules it applies.** A rule that more than one path needs has one home: the core when it fits, else a file that all those paths read. `ENTRY_POINTS` and `SHARED_RULES` in `tests/parity/test_split_skills.py` list the ways in, the files each one loads, and each rule's home. A subagent's rules are in its own prompt. The tables are written by hand, so they cannot detect a shared rule or a way in that nobody listed, a load that comes after the step that needs it, or a rule whose words are present but wrong.
17. **One plan revision per run.** `review-plan` copies the plan to `plan.snapshot.md` in the run directory before the first render. Every prompt of the run reads the copy, and `plan_hash` is its hash. Audit, edit and signing use the live plan. The report says when the two differ. The contradiction pass gets the whole plan and no separate Review Focus block, as before the split.
18. **No checklist without a merge base.** `deep-review` now follows decision 8 for an explicit range too. It takes the merge base of trunk and the reviewed head, never `HEAD` or the range's own base, and every retry reuses the choice.
19. **One contract for the units file.** The renderer refuses every units file that `collect-lens-results.sh` refuses, and text that is not UTF-8. It is a listed owner of the mapping from skill to state directory. It prepares every prompt before it writes the first one, and a failed write leaves no temporary file.

### Constraints

- No `SKILL.md` exceeds 32,000 bytes. When one reaches the cap, move detail out.
- No version bump or tag in this PR.

## Implementation Checklist

- [x] Split the six skills in the Claude and Codex mirrors
- [x] Add the assembler, the renderer and their tests
- [x] Fix the findings of the PR #91 deep review
- [x] Fix the findings of `review-gauntlet` rounds 1 to 3
- [ ] One live `review-gauntlet` run

## Review Focus

- A rule that is needed before its step file is read.
- Text that only the pointer blocks hold.
- Renderer behaviour on wrong or hostile input.
